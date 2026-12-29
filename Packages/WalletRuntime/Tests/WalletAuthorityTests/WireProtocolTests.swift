import Foundation
import XCTest
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletAuthority

final class WireProtocolTests: XCTestCase {
    private struct DecodedObject: Decodable {
        static let contractKey = CodingUserInfoKey(rawValue: "wireContract")!
        let value: WireProtocol.ValidatedObject

        init(from decoder: Decoder) throws {
            guard let contract = decoder.userInfo[Self.contractKey] as? WireProtocol.Message else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: "Missing test contract"
                ))
            }
            value = try WireProtocol.object(contract, from: decoder)
        }
    }

    private struct Fixture {
        let name: String
        let message: WireProtocol.Message
        let valid: Bool
        let value: Any
    }

    private func fixtures() throws -> [Fixture] {
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: RuntimeTestResources.wireProtocolFixture()) as? [[String: Any]])
        return try values.map { value in
            let name = try XCTUnwrap(value["name"] as? String)
            let type = try XCTUnwrap(value["type"] as? String, name)
            return Fixture(
                name: name,
                message: try XCTUnwrap(WireProtocol.Message(rawValue: type), name),
                valid: try XCTUnwrap(value["valid"] as? Bool, name),
                value: try XCTUnwrap(value["value"], name)
            )
        }
    }

    func testIndependentContractFixturesMatchJavaScript() throws {
        for fixture in try fixtures() {
            let decoded = WireProtocol.decode(fixture.message, value: fixture.value)
            XCTAssertEqual(decoded != nil, fixture.valid, fixture.name)
            XCTAssertEqual(WireProtocol.validate(fixture.message, value: fixture.value), fixture.valid, fixture.name)
            let object = WireProtocol.object(fixture.message, value: fixture.value)
            XCTAssertEqual(object != nil, fixture.valid && fixture.value is [String: Any], fixture.name)
            if let object {
                XCTAssertEqual(object.contract, fixture.message, fixture.name)
            }
            if let decoded, fixture.valid {
                let expected = try JSONSerialization.data(withJSONObject: fixture.value, options: [.fragmentsAllowed, .sortedKeys])
                let actual = try JSONSerialization.data(withJSONObject: decoded, options: [.fragmentsAllowed, .sortedKeys])
                XCTAssertEqual(actual, expected, fixture.name)
            }
        }
    }

    func testEveryContractHasAnIndependentPositiveExample() throws {
        let valid = try fixtures().filter(\.valid)
        XCTAssertEqual(Set(valid.map(\.message)), Set(WireProtocol.Message.allCases))
        let subjects = valid.filter { $0.message == .nativeCommand }.compactMap {
            ($0.value as? [String: Any])?["subject"] as? String
        }
        XCTAssertEqual(Set(subjects), Set(WireProtocol.NativeCommandSubject.allCases.map(\.rawValue)))
    }

    func testBroadcastClassificationUsesProviderAndExactMethod() {
        let methods = ["signTransaction", "signAndSendTransaction", "signAllTransactions",
                       "signMessage", "switchAccount", "SignTransaction", "signTransaction "]
        for provider in InpageProvider.allCases {
            for method in methods {
                let expected = (provider == .ethereum && method == "signTransaction") ||
                    (provider == .solana && method == "signAndSendTransaction")
                XCTAssertEqual(WireProtocol.isBroadcastRequest(provider: provider.rawValue, method: method),
                               expected, "\(provider).\(method)")
            }
        }
    }

    func testValidatedObjectDetachesMutableFoundationContainersAcrossTasks() async throws {
        let item = NSMutableDictionary(dictionary: ["value": "original"])
        let items = NSMutableArray(object: item)
        let source = NSMutableDictionary(dictionary: ["id": 91, "result": ["items": items]])
        let snapshot = try XCTUnwrap(WireProtocol.object(.rpcResponse, value: source))
        let transfer = Task.detached { snapshot }

        source["id"] = 92
        item["value"] = "changed"
        items.add("later")

        let object = await transfer.value
        XCTAssertEqual(object.contract, .rpcResponse)
        XCTAssertEqual(object.json["id"] as? Int, 91)
        let result = try XCTUnwrap(object.json["result"] as? [String: Any])
        XCTAssertEqual(result["items"] as? [[String: String]], [["value": "original"]])
    }

    func testNativeContextDetachesBrowserMetadataAndKeepsTheOSProfile() throws {
        let profile = UUID()
        let site = NSMutableDictionary(dictionary: ["host": "wallet.example", "configurationKey": "https://wallet.example"])
        let document = NSMutableDictionary(dictionary: ["tabId": 9, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef", "documentId": "browser-document"])
        let context = NSMutableDictionary(dictionary: [
            "source": "site", "privateBrowsing": false, "site": site, "document": document,
        ])
        let source = NSMutableDictionary(dictionary: [
            "id": 1, "subject": "rpc", "workflowVersion": WireProtocol.workflowVersion,
            "chainId": "0x1", "body": "{}", WireProtocol.nativeContextKey: context,
        ])
        let ingress = try XCTUnwrap(NativeRequestContext.extract(from: source, profileIdentifier: profile))
        context["privateBrowsing"] = true
        site["configurationKey"] = "https://other.example"
        document["documentId"] = "different-document"
        document["documentSession"] = String(repeating: "f", count: 32)
        source["body"] = "changed"

        XCTAssertFalse(ingress.context.privateBrowsing)
        XCTAssertEqual(ingress.context.profileIdentifier, profile)
        guard case .site(let identity, let browserDocument) = ingress.context.source else {
            return XCTFail("Expected browser site context")
        }
        XCTAssertEqual(identity.host, "wallet.example")
        XCTAssertEqual(identity.configurationKey, "https://wallet.example")
        XCTAssertEqual(browserDocument.tabID, 9)
        XCTAssertEqual(browserDocument.frameID, 0)
        XCTAssertEqual(browserDocument.documentID, "browser-document")
        XCTAssertEqual(browserDocument.documentSession, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(ingress.message["body"] as? String, "{}")
        XCTAssertNil(ingress.message[WireProtocol.nativeContextKey])
        XCTAssertNotNil(WireProtocol.object(.nativeCommand, value: ingress.message.json))
    }

    func testNativeContextRejectsUnknownPrivacyAndWireProfileOverrides() throws {
        XCTAssertNil(NativeRequestContext.extract(from: ["id": 1], profileIdentifier: nil))
        for source in ["popup", "worker"] {
            let missing: [String: Any] = ["source": source]
            XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: missing], profileIdentifier: nil))
            for invalid in [1, 0, "false", "unknown", NSNull()] as [Any] {
                let context: [String: Any] = ["source": source, "privateBrowsing": invalid]
                XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: context], profileIdentifier: nil))
            }
            for privacy in [true, false] {
                let context: [String: Any] = ["source": source, "privateBrowsing": privacy]
                let ingress = try XCTUnwrap(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: context], profileIdentifier: nil))
                XCTAssertEqual(ingress.context.privateBrowsing, privacy)
                XCTAssertEqual(ingress.context.source, source == "popup" ? .popup : .worker)
                XCTAssertNil(ingress.context.profileIdentifier)
                for field in ["profileIdentifier", "site", "document", "unexpected"] {
                    var injected = context
                    injected[field] = "untrusted"
                    XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: injected], profileIdentifier: UUID()))
                }
            }
        }
    }

    func testNativeSiteContextRequiresAConsistentSiteAndTopLevelDocument() throws {
        let site: [String: Any] = ["host": "wallet.example", "configurationKey": "https://wallet.example"]
        let context: [String: Any] = [
            "source": "site", "privateBrowsing": false, "site": site,
            "document": ["tabId": 9_007_199_254_740_991, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef", "documentId": String(repeating: "a", count: 128)],
        ]
        XCTAssertNotNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: context], profileIdentifier: nil))
        for field in ["site", "document", "privateBrowsing"] {
            var missing = context
            missing.removeValue(forKey: field)
            XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: missing], profileIdentifier: nil))
        }
        for document: [String: Any] in [
            ["tabId": -1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"], ["tabId": true, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"],
            ["tabId": 1.5, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"], ["tabId": 9_007_199_254_740_992, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"],
            ["tabId": 1, "frameId": 1, "documentSession": "0123456789abcdef0123456789abcdef"], ["tabId": 1, "frameId": false, "documentSession": "0123456789abcdef0123456789abcdef"],
            ["tabId": 1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef", "documentId": ""],
            ["tabId": 1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef", "documentId": NSNull()],
            ["tabId": 1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef", "documentId": String(repeating: "a", count: 129)],
        ] {
            var invalid = context
            invalid["document"] = document
            XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: invalid], profileIdentifier: nil))
        }
        for session in [nil, NSNull(), "", String(repeating: "a", count: 31), String(repeating: "A", count: 32)] as [Any?] {
            var invalid = context
            var document: [String: Any] = ["tabId": 1, "frameId": 0]
            document["documentSession"] = session
            invalid["document"] = document
            XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: invalid], profileIdentifier: nil))
        }
        for site: [String: Any] in [
            ["host": "other.example", "configurationKey": "https://wallet.example"],
            ["host": "wallet.example", "configurationKey": "https://wallet.example/path"],
            ["host": "wallet.example", "configurationKey": "javascript:wallet.example"],
        ] {
            var invalid = context
            invalid["site"] = site
            XCTAssertNil(NativeRequestContext.extract(from: [WireProtocol.nativeContextKey: invalid], profileIdentifier: nil))
        }
    }

    func testNativeContextExtractionPreservesOriginalFoundationKeyValidation() throws {
        for fields in [
            "\"configurationKey\":\"https://wallet.example\",\"configurationKey\":\"https://other.example\"",
            "\"configurationKey\":\"https://other.example\",\"configurationKey\":\"https://wallet.example\"",
        ] {
            let data = Data("{\"__bwContext\":{\"source\":\"site\",\"privateBrowsing\":false,\"site\":{\"host\":\"wallet.example\",\(fields)},\"document\":{\"tabId\":1,\"frameId\":0}}}".utf8)
            let source = try JSONSerialization.jsonObject(with: data)
            XCTAssertNil(NativeRequestContext.extract(from: source, profileIdentifier: nil))
        }
    }

    func testFlatNativeContextPreservesThePayloadDepthBudget() throws {
        for depth in [WireProtocol.maximumJSONDepth, WireProtocol.maximumJSONDepth + 1] {
            let payload = String(repeating: "[", count: depth - 1) + "null" + String(repeating: "]", count: depth - 1)
            let data = Data("{\"__bwContext\":{\"source\":\"worker\",\"privateBrowsing\":false},\"payload\":\(payload)}".utf8)
            let source = try JSONSerialization.jsonObject(with: data)
            XCTAssertEqual(NativeRequestContext.extract(from: source, profileIdentifier: nil) != nil,
                           depth <= WireProtocol.maximumJSONDepth)
        }
    }

    func testEveryNativeCommandFixtureAdaptsToItsDomainRequest() throws {
        for fixture in try fixtures() where fixture.message == .nativeCommand {
            let data = try JSONSerialization.data(withJSONObject: fixture.value)
            if !fixture.valid {
                XCTAssertThrowsError(try JSONDecoder().decode(InternalSafariRequest.self, from: data), fixture.name)
                continue
            }
            let request = try JSONDecoder().decode(InternalSafariRequest.self, from: data)
            let json = try XCTUnwrap(fixture.value as? [String: Any])
            try assertNativeCommand(request, matches: json, name: fixture.name)
            let snapshot = try XCTUnwrap(WireProtocol.object(.nativeCommand, value: fixture.value), fixture.name)
            try assertNativeCommand(InternalSafariRequest(wire: snapshot), matches: json, name: fixture.name)
            let wire = try Self.decodeObject(.nativeCommand, from: data)
            XCTAssertEqual(wire.json as NSDictionary, json as NSDictionary, fixture.name)
            let roundTrip = try Self.decodeObject(.nativeCommand, from: canonicalJSON(wire.json))
            XCTAssertEqual(roundTrip.json as NSDictionary, json as NSDictionary, fixture.name)
        }
    }

    private func assertNativeCommand(_ request: InternalSafariRequest, matches json: [String: Any], name: String) throws {
        XCTAssertEqual(request.id, json["id"] as? Int, name)
        XCTAssertEqual(request.workflowVersion, WireProtocol.workflowVersion, name)
        let subject = try XCTUnwrap(json["subject"] as? String, name)
        if case .popup(let popup) = request.command {
            XCTAssertEqual(popup.identity?.token.rawValue, json["requestToken"] as? String, name)
            XCTAssertEqual(popup.identity?.reviewToken?.uuidString.lowercased(), json["reviewToken"] as? String, name)
        }
        switch (subject, request.command) {
        case ("openApp", .openApp), ("getRecoveryRequests", .worker(.getRecoveryRequests)),
             ("maintainProfile", .worker(.maintainProfile)), ("retryApproval", .popup(.retryApproval)),
             ("rejectRequest", .popup(.rejectRequest)), ("approveRequest", .popup(.approveRequest)),
             ("applyTransactionEdits", .popup(.applyTransactionEdits)), ("setTransactionSpeed", .popup(.setTransactionSpeed)),
             ("retryTransaction", .popup(.retryTransaction)):
            break
        case ("rpc", .page(.rpc(let body, let chainId))):
            XCTAssertEqual(body, json["body"] as? String, name)
            XCTAssertEqual(chainId, json["chainId"] as? String, name)
        case ("getLatestConfiguration", .page(.getLatestConfiguration(let key))):
            XCTAssertEqual(key, json["configurationKey"] as? String, name)
        case ("disconnect", .page(.disconnect(let identity))):
            XCTAssertEqual(identity.configurationKey, json["configurationKey"] as? String, name)
            XCTAssertEqual(identity.provider.rawValue, json["provider"] as? String, name)
            XCTAssertEqual(identity.attempt, json["attempt"] as? String, name)
            XCTAssertEqual(identity.authority, RequestAuthorityVersion(rawValue: json["authority"]), name)
        case ("acknowledgeResponse", .page(.acknowledgeResponse(let response))),
             ("releaseResponse", .page(.releaseResponse(let response))),
             ("showApproval", .page(.showApproval(let response))),
             ("confirmResponse", .worker(.confirmResponse(let response))):
            XCTAssertEqual(response.configurationKey, json["configurationKey"] as? String, name)
            XCTAssertEqual(response.token.rawValue, json["requestToken"] as? String, name)
        case ("pollResponse", .worker(.pollResponse(let poll))):
            XCTAssertEqual(poll.response.configurationKey, json["configurationKey"] as? String, name)
            XCTAssertEqual(poll.response.token.rawValue, json["requestToken"] as? String, name)
            XCTAssertEqual(poll.maintenance.rawValue, json["maintenance"] as? String, name)
        case ("applyCompletedResponses", .worker(.applyCompletedResponses(let items))):
            let expected = try XCTUnwrap(json["items"] as? [[String: Any]], name)
            XCTAssertEqual(items.count, expected.count, name)
            for (item, identity) in zip(items, expected) {
                XCTAssertEqual(item.id, identity["id"] as? Int, name)
                XCTAssertEqual(item.configurationKey, identity["configurationKey"] as? String, name)
                XCTAssertEqual(item.token.rawValue, identity["requestToken"] as? String, name)
            }
        case ("takeConfigurationNotifications", .worker(.takeConfigurationNotifications(let retries, let cycle))):
            XCTAssertEqual(retries, json["includeRetries"] as? Bool, name)
            XCTAssertEqual(cycle, json["cycleToken"] as? String, name)
        case ("acknowledgeConfigurationNotifications", .worker(.acknowledgeConfigurationNotifications(let tokens))):
            XCTAssertEqual(tokens.map { $0.uuidString.lowercased() }, json["tokens"] as? [String], name)
        case ("getPendingRequests", .popup(.getPendingRequests(let current))):
            let payload = json["payload"] as? [String: Any]
            XCTAssertEqual(current?.id, payload?["id"] as? Int, name)
            XCTAssertEqual(current?.token.rawValue, payload?["requestToken"] as? String, name)
        case ("getApprovalState", .popup(.getApprovalState(_, let account, let network, let message))):
            let pages = json["payload"] as? [String: Int]
            XCTAssertEqual(account, pages?["accountPage"] ?? 0, name)
            XCTAssertEqual(network, pages?["networkPage"] ?? 0, name)
            XCTAssertEqual(message, pages?["messagePage"] ?? 0, name)
        default:
            XCTFail("Unexpected command mapping for \(name)")
        }
    }

    func testPopupCommandsPreserveIndependentIdentifiersAndPageNumbers() throws {
        let pending = try decodeJSON(InternalSafariRequest.self, [
            "subject": "getPendingRequests", "id": 91, "workflowVersion": WireProtocol.workflowVersion,
            "payload": ["id": 42, "requestToken": "00000000-0000-4000-8000-000000000042"] as [String: Any],
        ] as [String: Any])
        guard case .popup(.getPendingRequests(let current)) = pending.command else {
            return XCTFail("Expected pending requests")
        }
        XCTAssertEqual(pending.id, 91)
        XCTAssertEqual(current?.id, 42)

        let pages = ["accountPage": 4, "networkPage": 9_007_199_254_740_990, "messagePage": 7]
        let request = try popupCommand("getApprovalState", payload: pages)
        guard case .popup(.getApprovalState(_, let account, let network, let message)) = request.command else {
            return XCTFail("Expected approval state")
        }
        XCTAssertEqual([account, network, message], [4, 9_007_199_254_740_990, 7])
    }

    func testRecoverySummaryAndStatusContractsExcludeDeliveryFields() throws {
        let origin = "https://wallet.example"
        let item = PopupQueueItem(id: 17, requestToken: UUID().uuidString.lowercased(), configurationKey: origin)
        let encoded = try JSONEncoder().encode(item)
        let reference = try Self.decodeObject(.popupQueueItem, from: encoded).json
        XCTAssertEqual(Set(reference.keys), ["id", "requestToken", "configurationKey"])
        let summary: [String: Any] = [
            "id": 1, "active": true, "completedOrigins": [origin], "manual": [reference], "hasDeferredRequests": true,
        ]
        XCTAssertTrue(WireProtocol.validate(.nativeRecoveryReply, value: summary))
        let hint: [String: Any] = ["subject": "responsesReady", "configurationKey": origin,
                                   "workflowVersion": WireProtocol.workflowVersion]
        XCTAssertTrue(WireProtocol.validate(.responsesReady, value: hint))
        XCTAssertTrue(WireProtocol.validate(.workerToContent, value: hint))
        XCTAssertFalse(WireProtocol.validate(.configurationInvalidated, value: hint))
        XCTAssertFalse(WireProtocol.validate(.popupToContent, value: hint))
        let ready: [String: Any] = ["id": 17, "ready": true]
        XCTAssertTrue(WireProtocol.validate(.nativeStatus, value: ready))
        XCTAssertFalse(WireProtocol.validate(.nativeResponsePollReply, value: ready))
        for field in ["response", "state", "authority", "requestToken"] {
            var extendedHint = hint
            extendedHint[field] = item.requestToken
            XCTAssertFalse(WireProtocol.validate(.workerToContent, value: extendedHint), field)
            var invalid = summary
            invalid[field] = item.requestToken
            XCTAssertFalse(WireProtocol.validate(.nativeRecoveryReply, value: invalid), field)
            var status = ready
            status[field] = item.requestToken
            XCTAssertFalse(WireProtocol.validate(.nativeStatus, value: status), field)
        }
        for field in ["host", "provider", "enqueueAttempt", "response"] {
            var invalid = reference
            invalid[field] = "unrelated"
            XCTAssertFalse(WireProtocol.validate(.popupQueueItem, value: invalid), field)
            var modified = summary
            modified["manual"] = [invalid]
            XCTAssertFalse(WireProtocol.validate(.nativeRecoveryReply, value: modified), field)
        }
        var oversized = summary
        oversized["manual"] = Array(repeating: reference, count: WireProtocol.maximumRequests + 1)
        XCTAssertFalse(WireProtocol.validate(.nativeRecoveryReply, value: oversized))
        oversized = summary
        oversized["completedOrigins"] = Array(repeating: origin, count: WireProtocol.maximumRetainedRequests + 1)
        XCTAssertFalse(WireProtocol.validate(.nativeRecoveryReply, value: oversized))
    }

    func testWorkerConfigurationNotificationsUseDistinctBoundedTokens() throws {
        let cycle = String(repeating: "0123456789abcdef", count: 2)
        var command: [String: Any] = ["id": 1, "workflowVersion": WireProtocol.workflowVersion,
                                     "subject": "takeConfigurationNotifications", "cycleToken": cycle]
        for includeRetries in [true, false] {
            command["includeRetries"] = includeRetries
            let take = try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: command)))
            guard case .worker(.takeConfigurationNotifications(let received, let cycleToken)) = take.command else {
                return XCTFail("Expected a notification batch request")
            }
            XCTAssertEqual(received, includeRetries)
            XCTAssertEqual(cycleToken, cycle)
        }
        command.removeValue(forKey: "cycleToken")
        XCTAssertNil(WireProtocol.object(.nativeCommand, value: command))
        command.removeValue(forKey: "includeRetries")
        command["subject"] = "acknowledgeConfigurationNotifications"
        let ids = (0..<WireProtocol.maximumRetainedRequests).map { _ in UUID() }
        let tokens = ids.map { $0.uuidString.lowercased() }
        command["tokens"] = tokens
        let ack = try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: command)))
        guard case .worker(.acknowledgeConfigurationNotifications(let received)) = ack.command else {
            return XCTFail("Expected a notification acknowledgement")
        }
        XCTAssertEqual(received, ids)
        command["tokens"] = [tokens[0], tokens[0]]
        let duplicate = try XCTUnwrap(WireProtocol.object(.nativeCommand, value: command))
        XCTAssertThrowsError(try InternalSafariRequest(wire: duplicate))
        command["tokens"] = tokens + [UUID().uuidString.lowercased()]
        XCTAssertNil(WireProtocol.object(.nativeCommand, value: command))
    }

    func testApprovalMappingPreservesSelectionAndAbsentOptionals() throws {
        let accounts = [41, 0]
        let body: [String: Any] = ["selectedAccounts": accounts, "chainId": "0xA", "cluster": "devnet"]
        guard case .popup(.approveRequest(_, let payload)) = try popupCommand("approveRequest", payload: body).command else {
            return XCTFail("Expected approval")
        }
        let mapped = try XCTUnwrap(payload.selectedAccounts)
        XCTAssertEqual(mapped, accounts)
        XCTAssertEqual(payload.chainId, "0xA")
        XCTAssertEqual(payload.cluster, .devnet)

        for body: [String: Any] in [[:], ["selectedAccounts": []]] {
            guard case .popup(.approveRequest(_, let empty)) = try popupCommand("approveRequest", payload: body).command else {
                return XCTFail("Expected approval")
            }
            XCTAssertEqual(empty.selectedAccounts?.count, body["selectedAccounts"] == nil ? nil : 0)
            XCTAssertNil(empty.chainId)
            XCTAssertNil(empty.cluster)
        }
    }

    func testTransactionPayloadMappingPreservesNumbersAndEnums() throws {
        for (interaction, value): (String, Any) in [("cancelled", 200), ("ended", 137.5)] {
            let body: [String: Any] = ["interaction": interaction, "value": value]
            guard case .popup(.setTransactionSpeed(_, let payload)) = try popupCommand("setTransactionSpeed", payload: body).command else {
                return XCTFail("Expected speed change")
            }
            XCTAssertEqual(payload.interaction.rawValue, interaction)
            XCTAssertEqual(payload.value, (value as? NSNumber)?.doubleValue)
        }
        let custom: [String: Any] = [
            "mode": "custom", "nonce": "001", "maxPriorityFeePerGasGwei": "0.123456789",
            "maxFeePerGasGwei": "2.000000001",
        ]
        guard case .popup(.applyTransactionEdits(_, .custom(let edits))) = try popupCommand("applyTransactionEdits", payload: custom).command,
              case .popup(.applyTransactionEdits(_, .suggested)) = try popupCommand("applyTransactionEdits", payload: ["mode": "suggested"]).command,
              case .popup(.applyTransactionEdits(_, .resetNonce)) = try popupCommand("applyTransactionEdits", payload: ["mode": "resetNonce"]).command,
              case .popup(.retryTransaction(let retryIdentity)) = try popupCommand("retryTransaction").command else {
            return XCTFail("Expected mapped transaction commands")
        }
        for field in ["nonce", "gasPriceGwei", "maxPriorityFeePerGasGwei", "maxFeePerGasGwei"] {
            XCTAssertThrowsError(try popupCommand("applyTransactionEdits", payload: ["mode": "resetNonce", field: "1"]), field)
        }
        XCTAssertEqual(edits.nonce, "001")
        guard case .popup(.applyTransactionEdits(_, .custom(let feeOnly))) = try popupCommand(
            "applyTransactionEdits", payload: ["mode": "custom", "gasPriceGwei": "2"]
        ).command else { return XCTFail("Expected fee-only edits") }
        XCTAssertNil(feeOnly.nonce)
        XCTAssertEqual(feeOnly.gasPriceGwei, "2")
        XCTAssertEqual(edits.maxPriorityFeePerGasGwei, "0.123456789")
        XCTAssertEqual(edits.maxFeePerGasGwei, "2.000000001")
        XCTAssertNil(edits.gasPriceGwei)
        XCTAssertEqual(retryIdentity.reviewToken?.uuidString.lowercased(), "00000000-0000-4000-8000-000000000002")
    }

    func testAuthorityMappingRetainsIntegerBoundsAcrossEntryPoints() throws {
        let revisions: [String: Any] = ["ethereum": 0, "solana": 9_007_199_254_740_991]
        let epoch = String(repeating: "c", count: 64)
        let authority: [String: Any] = [
            "context": String(repeating: "a", count: 64), "revisions": revisions, "ethereumNonceEpoch": epoch,
        ]
        let command: [String: Any] = [
            "id": 1, "workflowVersion": WireProtocol.workflowVersion, "subject": "disconnect",
            "configurationKey": "https://wallet.example", "provider": "solana",
            "attempt": String(repeating: "b", count: 32), "authority": authority,
        ]
        guard case .page(.disconnect(let disconnect)) = try decodeJSON(InternalSafariRequest.self, command).command else {
            return XCTFail("Expected disconnect")
        }
        let decoded = try decodeJSON(RequestAuthorityVersion.self, authority)
        let raw = try XCTUnwrap(RequestAuthorityVersion(rawValue: authority))
        XCTAssertEqual(disconnect.provider, .solana)
        XCTAssertEqual(disconnect.authority, decoded)
        XCTAssertEqual(raw, decoded)
        XCTAssertEqual(decoded.context, authority["context"] as? String)
        XCTAssertEqual(decoded.ethereumNonceEpoch, epoch)
        XCTAssertEqual(decoded.revisions.ethereum, 0)
        XCTAssertEqual(decoded.revisions.solana, 9_007_199_254_740_991)
        XCTAssertEqual(try decodeJSON(ProviderRevisions.self, revisions), decoded.revisions)
        XCTAssertEqual(ProviderRevisions(rawValue: revisions), decoded.revisions)

        for invalid: Any in [true, -1, 1.5, 9_007_199_254_740_992] {
            let invalidRevisions: [String: Any] = ["ethereum": invalid, "solana": 0]
            let invalidAuthority: [String: Any] = ["context": authority["context"]!, "revisions": invalidRevisions]
            var invalidCommand = command
            invalidCommand["authority"] = invalidAuthority
            XCTAssertThrowsError(try decodeJSON(InternalSafariRequest.self, invalidCommand))
            XCTAssertThrowsError(try decodeJSON(RequestAuthorityVersion.self, invalidAuthority))
            XCTAssertThrowsError(try decodeJSON(ProviderRevisions.self, invalidRevisions))
            XCTAssertNil(RequestAuthorityVersion(rawValue: invalidAuthority))
            XCTAssertNil(ProviderRevisions(rawValue: invalidRevisions))
        }
    }

    func testStandalonePayloadDecodersRetainTheirStrictBoundaries() throws {
        let allFixtures = try fixtures()
        func check<Value: Decodable>(_ type: Value.Type, message: WireProtocol.Message, invalid: [[String: Any]] = []) throws {
            for fixture in allFixtures where fixture.message == message {
                if fixture.valid {
                    XCTAssertNoThrow(try decodeJSON(type, fixture.value), fixture.name)
                    var extra = try XCTUnwrap(fixture.value as? [String: Any])
                    extra["unexpected"] = true
                    XCTAssertThrowsError(try decodeJSON(type, extra), fixture.name)
                } else {
                    XCTAssertThrowsError(try decodeJSON(type, fixture.value), fixture.name)
                }
            }
            for value in invalid { XCTAssertThrowsError(try decodeJSON(type, value), message.rawValue) }
        }
        try check(InternalSafariRequest.ApprovalPayload.self, message: .approvalPayload, invalid: [["cluster": "mainnet"]])
        try check(InternalSafariRequest.TransactionSpeedPayload.self, message: .transactionSpeedPayload, invalid: [
            ["interaction": "ended", "value": true], ["interaction": "ended", "value": NSNull()],
            ["interaction": "unknown", "value": 100],
        ])
        try check(InternalSafariRequest.TransactionEditsPayload.self, message: .transactionEditsPayload, invalid: [["mode": "unknown"]])
        try check(ProviderRevisions.self, message: .revisions)
        try check(RequestAuthorityVersion.self, message: .authorityVersion)
    }

    func testEveryDappFixtureAdaptsWithoutLosingOpaquePayloads() throws {
        for fixture in try fixtures() where fixture.message == .dappRequest && fixture.valid {
            let json = try XCTUnwrap(fixture.value as? [String: Any])
            let wire = try XCTUnwrap(WireProtocol.object(.dappRequest, value: json), fixture.name)
            let request = try XCTUnwrap(SafariRequest(wire: wire), fixture.name)
            XCTAssertEqual(request.id, json["id"] as? Int, fixture.name)
            XCTAssertEqual(request.name, json["name"] as? String, fixture.name)
            XCTAssertNil(request.accountSelectionContext, fixture.name)
            XCTAssertEqual(wire.json as NSDictionary, json as NSDictionary, fixture.name)
            for raw in [
                try XCTUnwrap(SafariRequest(json: json), fixture.name),
                try XCTUnwrap(SafariRequest(data: canonicalJSON(json)), fixture.name),
            ] {
                XCTAssertEqual(request.id, raw.id, fixture.name)
                XCTAssertEqual(request.name, raw.name, fixture.name)
                XCTAssertEqual(request.provider, raw.provider, fixture.name)
                XCTAssertEqual(request.host, raw.host, fixture.name)
                XCTAssertEqual(request.configurationKey, raw.configurationKey, fixture.name)
                XCTAssertEqual(request.enqueueAttempt, raw.enqueueAttempt, fixture.name)
                XCTAssertEqual(request.admissionDeadlineMilliseconds, raw.admissionDeadlineMilliseconds, fixture.name)
                XCTAssertEqual(request.workflowVersion, raw.workflowVersion, fixture.name)
                XCTAssertEqual(request.authority, raw.authority, fixture.name)
                XCTAssertNil(raw.accountSelectionContext, fixture.name)
                switch (request.body, raw.body) {
                case (.ethereum(let mapped), .ethereum(let original)):
                    XCTAssertEqual(mapped.method, original.method, fixture.name)
                    XCTAssertEqual(mapped.address, original.address, fixture.name)
                    XCTAssertEqual(mapped.currentChainId, original.currentChainId, fixture.name)
                    XCTAssertEqual(mapped.switchToChainId, original.switchToChainId, fixture.name)
                    XCTAssertEqual(try mapped.parameters.map { try canonicalJSON($0) },
                                   try original.parameters.map { try canonicalJSON($0) }, fixture.name)
                case (.solana(let mapped), .solana(let original)):
                    XCTAssertEqual(mapped.method, original.method, fixture.name)
                    XCTAssertEqual(mapped.publicKey, original.publicKey, fixture.name)
                    XCTAssertEqual(mapped.message, original.message, fixture.name)
                    XCTAssertEqual(mapped.transaction, original.transaction, fixture.name)
                    XCTAssertEqual(mapped.messages, original.messages, fixture.name)
                    XCTAssertEqual(mapped.displayHex, original.displayHex, fixture.name)
                    XCTAssertEqual(mapped.signMessageEncoding, original.signMessageEncoding, fixture.name)
                    XCTAssertEqual(mapped.onlyIfTrusted, original.onlyIfTrusted, fixture.name)
                    XCTAssertEqual(try mapped.sendOptions.map { try canonicalJSON($0) },
                                   try original.sendOptions.map { try canonicalJSON($0) }, fixture.name)
                case (.unknown(let mapped), .unknown(let original)):
                    XCTAssertEqual(mapped.method, original.method, fixture.name)
                default:
                    XCTFail("Request body changed provider: \(fixture.name)")
                }
            }
        }
    }

    func testRawDappAdaptersRetainOptionalAuthorityAndScalarValidation() throws {
        let fixture = try XCTUnwrap(fixtures().first {
            $0.message == .dappRequest && $0.valid && ($0.value as? [String: Any])?["provider"] as? String == "ethereum"
        })
        var json = try XCTUnwrap(fixture.value as? [String: Any])
        json.removeValue(forKey: "authority")
        XCTAssertNil(try XCTUnwrap(SafariRequest(json: json)).authority)
        XCTAssertNil(try XCTUnwrap(SafariRequest(data: canonicalJSON(json))).authority)
        XCTAssertNil(WireProtocol.object(.dappRequest, value: json))
        for field in ["id", "admissionDeadline"] {
            let invalidValues: [Any] = [true, 1.5, "1", 9_007_199_254_740_992]
                + (field == "admissionDeadline" ? [-1, 0] : [])
            for value in invalidValues {
                var invalid = json
                invalid[field] = value
                XCTAssertNil(SafariRequest(json: invalid), "\(field): \(value)")
                XCTAssertNil(SafariRequest(data: try canonicalJSON(invalid)), "\(field): \(value)")
            }
        }
    }

    func testValidatedSolanaPayloadRetainsBooleanDomainValidation() throws {
        let fixture = try XCTUnwrap(fixtures().first {
            $0.message == .dappRequest && $0.valid && ($0.value as? [String: Any])?["name"] as? String == "connect"
        })
        let source = try XCTUnwrap(fixture.value as? [String: Any])
        let values: [Any?] = [nil, true, false, 1, 0, "true", NSNull()]
        for value in values {
            var json = source
            var body = try XCTUnwrap(json["body"] as? [String: Any])
            var object = try XCTUnwrap(body["object"] as? [String: Any])
            var params = object["params"] as? [String: Any] ?? [:]
            params["onlyIfTrusted"] = value
            object["params"] = params
            body["object"] = object
            json["body"] = body
            let wire = try XCTUnwrap(WireProtocol.object(.dappRequest, value: json))
            let requests = [SafariRequest(wire: wire), SafariRequest(json: json), SafariRequest(data: try canonicalJSON(json))]
            let valid = value.map { CFGetTypeID($0 as CFTypeRef) == CFBooleanGetTypeID() } ?? true
            for request in requests {
                if valid {
                    guard case .solana(let mapped) = try XCTUnwrap(request).body else {
                        return XCTFail("Expected Solana request")
                    }
                    XCTAssertEqual(mapped.onlyIfTrusted, value as? Bool ?? false)
                } else {
                    XCTAssertNil(request, "Invalid onlyIfTrusted: \(String(describing: value))")
                }
            }
        }
    }

    func testValidatedObjectsRetainStrictDecoding() throws {
        let command: [String: Any] = [
            "id": 1, "workflowVersion": WireProtocol.workflowVersion, "subject": "getRecoveryRequests",
        ]
        for field in ["profileIdentifier", "authority", "unexpected"] {
            var invalid = command
            invalid[field] = "untrusted"
            let data = try JSONSerialization.data(withJSONObject: invalid)
            XCTAssertThrowsError(try Self.decodeObject(.nativeCommand, from: data), field)
            XCTAssertThrowsError(try JSONDecoder().decode(InternalSafariRequest.self, from: data), field)
        }
    }

    func testOpaqueRPCNumbersSurviveNativeAndDecoderAdapters() throws {
        for literal in [
            "0.023359359010151733", "0.00033461068556032595", "0.1234567890123456789",
            "5e-324", "1e-300", "1e300", "1.7976931348623157e308",
        ] {
            for payload in [literal, "{\"nested\":[\(literal),{\"value\":\(literal)}]}"] {
                for field in ["\"result\":\(payload)", "\"error\":{\"code\":-32603,\"message\":\"Upstream error\",\"data\":\(payload)}"] {
                    let data = Data("{\"id\":91,\"jsonrpc\":\"2.0\",\(field)}".utf8)
                    let source = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let expected = try canonicalJSON(source)
                    let wire = try XCTUnwrap(WireProtocol.object(.rpcResponse, value: source), literal)
                    let relay = try XCTUnwrap(RPCResponseToExtension(upstream: source, expectedResponseID: 91), literal)
                    let decoded = try Self.decodeObject(.rpcResponse, from: data)
                    for value in [wire.json, relay.json, decoded.json] {
                        XCTAssertEqual(try canonicalJSON(value), expected, field)
                    }
                }
            }
        }
    }

    func testPropertyListDecimalObjectsRemainObjects() throws {
        let decimalData = try PropertyListEncoder().encode(Decimal(1))
        let decimalObject = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: decimalData, format: nil) as? [String: Any]
        )
        for extraFields in [false, true] {
            var object = decimalObject
            if extraFields { object["unexpected"] = ["grants": "ignored"] }
            let revisions: [String: Any] = ["ethereum": object, "solana": 0]
            let data = try PropertyListSerialization.data(fromPropertyList: revisions, format: .binary, options: 0)
            XCTAssertFalse(WireProtocol.validate(.revisions, value: revisions))
            XCTAssertNil(WireProtocol.object(.revisions, value: revisions))
            XCTAssertThrowsError(try PropertyListDecoder().decode(ProviderRevisions.self, from: data))

            let response: [String: Any] = ["id": 1, "result": object]
            let decoded = try XCTUnwrap(WireProtocol.object(.rpcResponse, value: response))
            XCTAssertEqual(try canonicalJSON(decoded.json), try canonicalJSON(response))
        }
    }

    func testRawJSONRejectsCanonicallyEquivalentKeysBeforeDictionaryConversion() throws {
        for (first, second) in [("é", "e\u{301}"), ("가", "가"), ("K", "K")] {
            for object in ["{\"\(first)\":1,\"\(second)\":2}", "{\"\(second)\":1,\"\(first)\":2}"] {
                for payload in [object, "[\(object)]", "{\"nested\":\(object)}"] {
                    let data = Data("{\"id\":1,\"result\":\(payload)}".utf8)
                    let source = try JSONSerialization.jsonObject(with: data)
                    XCTAssertNil(WireProtocol.JSONObject(source))
                    XCTAssertFalse(WireProtocol.validate(.rpcResponse, value: source))
                    XCTAssertNil(WireProtocol.decode(.rpcResponse, value: source))
                    XCTAssertNil(WireProtocol.object(.rpcResponse, value: source))
                    XCTAssertNil(WireProtocol.decode(.rpcResponse, from: data))
                    XCTAssertNil(WireProtocol.object(.rpcResponse, from: data))
                }
                let root = try JSONSerialization.jsonObject(with: Data(object.utf8))
                XCTAssertNil(WireProtocol.JSONObject(root))
            }
        }
    }

    func testRawJSONPreservesUnambiguousNoncanonicalKeys() throws {
        for key in ["e\u{301}", "가", "K", "__proto__", "constructor"] {
            let data = Data("{\"id\":1,\"result\":{\"\(key)\":1,\"other\":2}}".utf8)
            let source = try JSONSerialization.jsonObject(with: data)
            let decoded = try XCTUnwrap(WireProtocol.decode(.rpcResponse, from: data))
            let wire = try XCTUnwrap(WireProtocol.object(.rpcResponse, from: data))
            XCTAssertEqual(try canonicalJSON(decoded), try canonicalJSON(source))
            XCTAssertEqual(try canonicalJSON(wire.json), try canonicalJSON(source))
        }
    }

    func testNativeCommandUsesExactKeysAndValidatedContractAtIngress() throws {
        let ordinary = "\"configurationKey\":\"https://example.com\""
        let alternative = "\"configurationKey\":\"https://other.example\""
        for fields in [alternative, "\(ordinary),\(alternative)", "\(alternative),\(ordinary)"] {
            let data = Data("{\"id\":1,\"workflowVersion\":\(WireProtocol.workflowVersion),\"subject\":\"getLatestConfiguration\",\(fields)}".utf8)
            let source = try JSONSerialization.jsonObject(with: data)
            XCTAssertNil(WireProtocol.object(.nativeCommand, value: source))
            XCTAssertNil(WireProtocol.object(.nativeCommand, from: data))
        }
        let data = Data("{\"id\":1,\"workflowVersion\":\(WireProtocol.workflowVersion),\"subject\":\"getLatestConfiguration\",\(ordinary)}".utf8)
        let wire = try XCTUnwrap(WireProtocol.object(.nativeCommand, from: data))
        let request = try InternalSafariRequest(wire: wire)
        guard case .page(.getLatestConfiguration(let key)) = request.command else {
            return XCTFail("Expected configuration request")
        }
        XCTAssertEqual(key, "https://example.com")
        let wrongContract = try XCTUnwrap(WireProtocol.object(.rpcResponse, value: ["id": 1, "result": NSNull()]))
        XCTAssertThrowsError(try InternalSafariRequest(wire: wrongContract))
        XCTAssertNil(SafariRequest(wire: wrongContract))
    }

    func testRPCContainerDepthLimitIncludesTheEnvelope() throws {
        XCTAssertEqual(WireProtocol.maximumJSONDepth, 64)
        let limit = WireProtocol.maximumJSONDepth(for: .rpcResponse)
        XCTAssertEqual(limit, 63)
        XCTAssertEqual(WireProtocol.maximumJSONDepth(for: .nativeResponse), 63)
        XCTAssertEqual(WireProtocol.maximumJSONDepth(for: .pageResponse), 63)
        XCTAssertEqual(WireProtocol.maximumJSONDepth(for: .nativeDelivery), 64)
        XCTAssertEqual(WireProtocol.maximumJSONDepth(for: .nativeResponsePollReply), 64)
        XCTAssertEqual(WireProtocol.maximumJSONDepth(for: .contentToPage), 64)
        for arrays in [false, true] {
            for depth in [limit, limit + 1] {
                let opening = arrays ? "[" : "{\"value\":"
                let closing = arrays ? "]" : "}"
                let payload = String(repeating: opening, count: depth - 1) + "null" +
                    String(repeating: closing, count: depth - 1)
                let data = Data("{\"id\":91,\"result\":\(payload)}".utf8)
                let source = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let valid = depth <= limit
                XCTAssertEqual(WireProtocol.validate(.rpcResponse, value: source), valid)
                XCTAssertEqual(WireProtocol.decode(.rpcResponse, value: source) != nil, valid)
                XCTAssertEqual(WireProtocol.object(.rpcResponse, value: source) != nil, valid)
                XCTAssertEqual(RPCResponseToExtension(upstream: source, expectedResponseID: 91) != nil, valid)
                if valid {
                    let decoded = try Self.decodeObject(.rpcResponse, from: data)
                    XCTAssertEqual(try canonicalJSON(decoded.json), try canonicalJSON(source))
                } else {
                    XCTAssertThrowsError(try Self.decodeObject(.rpcResponse, from: data))
                }
            }
        }
    }

    func testDeepRPCResponseIsRejectedOnTaskExecutor() async throws {
        let rejected = try await Task.detached {
            let payload = String(repeating: "{\"value\":", count: 300) + "null" +
                String(repeating: "}", count: 300)
            let data = Data("{\"id\":91,\"result\":\(payload)}".utf8)
            let source = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return !WireProtocol.validate(.rpcResponse, value: source) &&
                WireProtocol.decode(.rpcResponse, value: source) == nil &&
                WireProtocol.object(.rpcResponse, value: source) == nil &&
                RPCResponseToExtension(upstream: source, expectedResponseID: 91) == nil &&
                (try? Self.decodeObject(.rpcResponse, from: data)) == nil
        }.value
        XCTAssertTrue(rejected)
    }

    private func canonicalJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }

    private static func decodeObject(_ contract: WireProtocol.Message, from data: Data) throws -> WireProtocol.ValidatedObject {
        let decoder = JSONDecoder()
        decoder.userInfo[DecodedObject.contractKey] = contract
        return try decoder.decode(DecodedObject.self, from: data).value
    }

    private func decodeJSON<Value: Decodable>(_ type: Value.Type, _ value: Any) throws -> Value {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }

    private func popupCommand(_ subject: String, payload: [String: Any]? = nil) throws -> InternalSafariRequest {
        var message: [String: Any] = [
            "id": 1, "workflowVersion": WireProtocol.workflowVersion, "subject": subject,
            "requestToken": "00000000-0000-4000-8000-000000000001",
            "reviewToken": "00000000-0000-4000-8000-000000000002",
        ]
        message["payload"] = payload
        return try decodeJSON(InternalSafariRequest.self, message)
    }
}

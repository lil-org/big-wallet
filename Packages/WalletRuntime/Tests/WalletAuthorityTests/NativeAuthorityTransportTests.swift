import WalletDomain
import Foundation
import XCTest
@testable import WalletAuthority
import WalletRuntimeTestSupport

final class NativeAuthorityTransportTests: XCTestCase {
    private let context = String(repeating: "a", count: 64)
    private let requestToken = "00000000-0000-4000-8000-000000000001"

    private var authority: [String: Any] {
        ["context": context, "revisions": ["ethereum": 2, "solana": 3]]
    }

    private func decode(_ body: [String: Any]) throws -> InternalSafariRequest {
        var body = body
        body["id"] = 1
        body["workflowVersion"] = ExtensionBridge.workflowVersion
        return try JSONDecoder().decode(
            InternalSafariRequest.self,
            from: JSONSerialization.data(withJSONObject: body)
        )
    }

    func testRawEthereumSigningIsRejectedBeforeNativeAdmission() throws {
        var request: [String: Any] = [
            "id": 91, "name": "signPersonalMessage", "provider": "ethereum",
            "body": [
                "address": "0x" + String(repeating: "12", count: 20), "chainId": "0x1",
                "object": ["data": "0x" + String(repeating: "ff", count: 32)],
            ],
            "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "a", count: 32),
            "admissionDeadline": 2_000_000_900_000,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": authority,
        ]
        XCTAssertNotNil(WireProtocol.object(.dappRequest, value: request))
        XCTAssertNotNil(SafariRequest(json: request))

        request["name"] = "signMessage"
        XCTAssertNil(WireProtocol.object(.dappRequest, value: request))
        XCTAssertNil(SafariRequest(json: request))
        XCTAssertNil(SafariRequest(data: try JSONSerialization.data(withJSONObject: request)))

        request["provider"] = "solana"
        request["body"] = [
            "publicKey": String(repeating: "1", count: 32),
            "object": ["params": ["message": "ff", "messageEncoding": "hex"]],
        ]
        XCTAssertNotNil(WireProtocol.object(.dappRequest, value: request))
        XCTAssertNotNil(SafariRequest(json: request))
    }

    func testSnapshotReadCannotChooseItsNativeProfile() throws {
        let body: [String: Any] = [
            "subject": "getLatestConfiguration",
            "configurationKey": "https://wallet.example",
        ]
        guard case .page(.getLatestConfiguration(let origin)) = try decode(body).command else {
            return XCTFail("Expected snapshot read")
        }
        XCTAssertEqual(origin, "https://wallet.example")
        for field in ["profileIdentifier", "state", "revisions", "host"] {
            var invalid = body
            invalid[field] = "untrusted"
            XCTAssertThrowsError(try decode(invalid), field)
        }
    }

    func testResponsePollingCannotChooseItsNativeAuthority() throws {
        for mode in ["none", "interactive"] {
            let body: [String: Any] = [
                "subject": "pollResponse",
                "configurationKey": "https://wallet.example",
                "requestToken": requestToken,
                "maintenance": mode,
            ]
            guard case .worker(.pollResponse(let identity)) = try decode(body).command else {
                return XCTFail("Expected worker response poll")
            }
            XCTAssertEqual(identity.response.configurationKey, "https://wallet.example")
            XCTAssertEqual(identity.response.token.rawValue, requestToken)
            XCTAssertEqual(identity.maintenance.rawValue, mode)
            for field in ["profileIdentifier", "authority", "revisions", "host", "allowDelivery"] {
                var invalid = body
                invalid[field] = "untrusted"
                XCTAssertThrowsError(try decode(invalid), field)
            }
        }
    }

    func testRevocationRequiresAnExactNativeVersionAndAttempt() throws {
        let body: [String: Any] = [
            "subject": "disconnect",
            "configurationKey": "https://wallet.example",
            "provider": "ethereum",
            "attempt": String(repeating: "b", count: 32),
            "authority": authority,
        ]
        guard case .page(.disconnect(let identity)) = try decode(body).command else {
            return XCTFail("Expected revocation")
        }
        XCTAssertEqual(identity.authority.context, context)
        XCTAssertEqual(identity.authority.revisions.ethereum, 2)
        for badProvider in ["unknown", "multiple", ""] {
            var invalid = body
            invalid["provider"] = badProvider
            XCTAssertThrowsError(try decode(invalid))
        }
        for badContext in ["", String(repeating: "A", count: 64), String(repeating: "a", count: 63)] {
            var invalid = body
            var version = authority
            version["context"] = badContext
            invalid["authority"] = version
            XCTAssertThrowsError(try decode(invalid))
        }
        var invalid = body
        var version = authority
        version["permission"] = true
        invalid["authority"] = version
        XCTAssertThrowsError(try decode(invalid))
        invalid = body
        invalid["attempt"] = "not-an-attempt"
        XCTAssertThrowsError(try decode(invalid))
    }

    func testApprovalCannotSupplyAuthorityOrExtendItsDeadline() throws {
        let body: [String: Any] = [
            "subject": "approveRequest",
            "requestToken": requestToken,
            "reviewToken": requestToken,
            "payload": [:],
        ]
        guard case .popup(.approveRequest) = try decode(body).command else {
            return XCTFail("Expected approval")
        }
        for (field, value): (String, Any) in [
            ("executionDeadline", 9_000_000_000_000),
            ("revisions", ["ethereum": 2, "solana": 3]),
            ("authority", authority),
        ] {
            var invalid = body
            invalid["payload"] = [field: value]
            XCTAssertThrowsError(try decode(invalid), field)
        }
        XCTAssertThrowsError(try decode([
            "subject": "executeNativeApproval",
            "requestToken": requestToken,
            "configurationKey": "https://wallet.example",
            "claimID": requestToken,
            "executionDeadline": 9_000_000_000_000,
            "revisions": ["ethereum": 2, "solana": 3],
        ]))
    }

    func testAccountSelectionUsesBoundedReviewIndices() throws {
        func approval(_ choices: [Any]) throws -> InternalSafariRequest {
            try decode([
                "subject": "approveRequest",
                "requestToken": requestToken,
                "reviewToken": requestToken,
                "payload": ["selectedAccounts": choices],
            ])
        }
        guard case .popup(.approveRequest(_, let payload)) = try approval([15, 128]).command else {
            return XCTFail("Expected the popup account selection")
        }
        XCTAssertEqual(payload.selectedAccounts, [15, 128])
        for invalid: [Any] in [[true], [-1], [1.5], [16_384], [0, 1, 2], [["index": 1]], ["1"]] {
            XCTAssertThrowsError(try approval(invalid))
        }
    }

    func testInternalCommandRejectsMalformedNumbersAndExplicitNullOptionals() throws {
        let valid: [String: Any] = [
            "id": 1,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "subject": "approveRequest",
            "requestToken": requestToken,
            "reviewToken": requestToken,
            "payload": [:],
        ]
        func parse(_ json: [String: Any]) throws -> InternalSafariRequest {
            try JSONDecoder().decode(InternalSafariRequest.self, from: JSONSerialization.data(withJSONObject: json))
        }
        for invalidID: Any in [true, 1.5, 9_007_199_254_740_992] {
            var invalid = valid
            invalid["id"] = invalidID
            XCTAssertThrowsError(try parse(invalid))
        }
        for field in ["selectedAccounts", "chainId", "cluster"] {
            var invalid = valid
            invalid["payload"] = [field: NSNull()]
            XCTAssertThrowsError(try parse(invalid), field)
        }
        var invalidVersion = valid
        invalidVersion["workflowVersion"] = true
        XCTAssertThrowsError(try parse(invalidVersion))
    }

    func testRPCRelayProjectsMetadataAndPreservesOpaquePayloads() throws {
        let payload: [String: Any] = [
            "vendor": ["unknown": [1, NSNull(), true], "__proto__": "literal"],
            "data": ["nested": ["customTransactionField": "preserved"]],
        ]
        for field in ["result", "error"] {
            let upstream: [String: Any] = [
                "id": 91, "jsonrpc": "2.0", field: payload,
                "providerMetadata": ["requestID": "vendor-id"],
            ]
            let response = try XCTUnwrap(RPCResponseToExtension(upstream: upstream, expectedResponseID: 91))
            XCTAssertEqual(response.json as NSDictionary, [
                "id": 91, "jsonrpc": "2.0", field: payload,
            ] as NSDictionary)
            XCTAssertNotNil(upstream["providerMetadata"])
        }
        let nullResult = try XCTUnwrap(RPCResponseToExtension(
            upstream: ["id": 91, "result": NSNull(), "providerMetadata": true],
            expectedResponseID: 91
        ))
        XCTAssertTrue(nullResult.json["result"] is NSNull)
    }

    func testRPCRelayRejectsMalformedCorrelationAndAmbiguousPayloads() {
        let valid: [String: Any] = ["id": 91, "jsonrpc": "2.0", "result": [:]]
        for invalidID: Any in [true, 91.5, "91", NSNull(), 92] {
            var invalid = valid
            invalid["id"] = invalidID
            XCTAssertNil(RPCResponseToExtension(upstream: invalid, expectedResponseID: 91))
        }
        for invalidVersion: Any in ["1.0", 2, true, NSNull()] {
            var invalid = valid
            invalid["jsonrpc"] = invalidVersion
            XCTAssertNil(RPCResponseToExtension(upstream: invalid, expectedResponseID: 91))
        }
        var ambiguous = valid
        ambiguous["error"] = ["code": -32603, "data": ["custom": true]]
        XCTAssertNil(RPCResponseToExtension(upstream: ambiguous, expectedResponseID: 91))
        XCTAssertNil(RPCResponseToExtension(upstream: ["id": 91], expectedResponseID: 91))
    }

    func testNativeErrorCodeRetainsTheLargestSwiftInteger() throws {
        let request = try XCTUnwrap(SafariRequest(json: [
            "id": 91, "name": "signPersonalMessage", "provider": "ethereum",
            "body": ["address": "", "chainId": "0x1"],
            "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "a", count: 32),
            "admissionDeadline": 2_000_000_900_000,
            "workflowVersion": ExtensionBridge.workflowVersion,
        ]))
        let produced = ResponseToExtension(for: request, payload: .error(.init(
            message: "Upstream code", code: Int.max
        )))
        XCTAssertTrue(WireProtocol.validate(.nativeResponse, value: produced.json(messages: .testingEnglish)))
        let decoded = try XCTUnwrap(ResponseToExtension(json: produced.json(messages: .testingEnglish)))
        guard case .error(let error) = decoded.payload else { return XCTFail("Expected native error") }
        XCTAssertEqual(error.code, Int.max)
    }

    func testRecoveryAndMaintenanceCannotSupplyAProfileOrGrant() throws {
        guard case .worker(.getRecoveryRequests) = try decode([
            "subject": "getRecoveryRequests",
        ]).command, case .worker(.maintainProfile) = try decode([
            "subject": "maintainProfile",
        ]).command else {
            return XCTFail("Expected distinct discovery and maintenance commands")
        }
        for subject in ["getRecoveryRequests", "maintainProfile"] {
            for key in ["profileIdentifier", "configurationKey", "authority", "requestToken", "maintenance", "allowDelivery"] {
                XCTAssertThrowsError(try decode(["subject": subject, key: "untrusted"]))
            }
        }
    }

    func testPublicSnapshotDoesNotRevealNativeWalletIdentity() throws {
        let descriptor = WalletAccountDescriptor(
            walletID: "private-wallet-id", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40),
            derivationPath: "m/44'/60'/0'/0/0"
        )
        let version = try XCTUnwrap(RequestAuthorityVersion(rawValue: authority))
        let snapshot = RequestAuthoritySnapshot(
            version: version, ethereumAccount: descriptor,
            ethereumChainId: "0x1", solanaAccount: nil
        )
        let json = snapshot.json
        XCTAssertEqual(Set(json.keys), ["context", "revisions", "ethereum", "solana"])
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        XCTAssertFalse(encoded.contains(descriptor.walletID))
        XCTAssertFalse(encoded.contains("derivationPath"))
        XCTAssertFalse(encoded.contains("profileIdentifier"))
    }

    @MainActor
    func testPersonalRecoverySurvivesUnrelatedOriginPermissionChanges() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recovery-authority-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writes = LockedTestValue(0)
        let io = approvalStoreIO(directoryBoundary: directory) { io in
            let replace = io.replace
            io.replace = { data, url in
                writes.withValue { $0 += 1 }
                try replace(data, url)
            }
        }
        let bridge = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: directory, directoryBoundary: directory, dependencies: .init(messages: .testingEnglish, fileIO: io)))
        let origin = "https://wallet.example"
        guard case .snapshot(let initial) = await bridge.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ), case .snapshot(let other) = await bridge.configurationSnapshot(
            configurationKey: "https://other.example", profileIdentifier: nil
        ), case .revoked = await bridge.revoke(
            configurationKey: "https://other.example", provider: .ethereum,
            attempt: String(repeating: "1", count: 32), expected: other.version,
            profileIdentifier: nil
        ) else { return XCTFail("Expected independent native snapshots and revocation") }

        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let message = Data("recover without a connected account".utf8)
        let signature = try EthereumSigner.signPersonalMessage(data: message, privateKey: key)
        let deadline = Int(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000)
        let object: [String: Any] = [
            "id": 42, "name": "ecRecover", "provider": "ethereum",
            "host": "wallet.example", "configurationKey": origin,
            "authority": initial.version.json,
            "enqueueAttempt": String(repeating: "2", count: 32),
            "admissionDeadline": deadline,
            "approvalWindow": ["deadline": deadline, "remaining": 60_000],
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": ["address": "", "chainId": "0x1", "object": [
                "signature": signature,
                "message": WalletCrypto.hexString(data: message).withHexPrefix,
            ]],
        ]
        let wire = try XCTUnwrap(WireProtocol.object(.dappRequest, value: object))
        var transport = object
        transport[WireProtocol.nativeContextKey] = [
            "source": "site", "privateBrowsing": false,
            "site": ["host": "wallet.example", "configurationKey": origin],
            "document": ["tabId": 1, "frameId": 0, "documentSession": String(repeating: "f", count: 32)],
        ]
        let context = try XCTUnwrap(NativeRequestContext.extract(from: transport, profileIdentifier: nil)).context
        guard case .invalid = ExtensionBridge.admittedIngress(wire: wire, context: context) else {
            return XCTFail("Address recovery must not enter durable admission")
        }
        let clock = TestClock(date: Date())
        let recovery = try XCTUnwrap(EthereumAddressRecovery(wire: wire, context: context,
            receivedAt: .init(clock: { clock.date }, monotonicClock: { clock.instant })))
        writes.value = 0
        guard let (response, authority) = await recovery.resolve(using: bridge) else { return XCTFail("Expected direct recovery") }
        let terminal = response.json(messages: .testingEnglish)
        let expectedAddress = WalletCrypto.addressFromPublicKeyData(key.publicKeyData(coin: .ethereum), coin: .ethereum)
        XCTAssertEqual((terminal["result"] as? String)?.lowercased(), expectedAddress.lowercased())
        let state = try XCTUnwrap(authority).json
        XCTAssertEqual((state["ethereum"] as? [String: String])?["address"], "")
        XCTAssertNil(state["ethereumNonceEpoch"])
        XCTAssertEqual(writes.value, 0)
        clock.advanceUptime(by: 60_000_000_000)
        guard let (expired, expiredAuthority) = await recovery.resolve(using: bridge) else { return XCTFail("Expected elapsed expiry") }
        XCTAssertNil(expiredAuthority)
        XCTAssertEqual((expired.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4001)
        XCTAssertEqual(writes.value, 0)
        guard case .available(let pending) = await bridge.list(profileIdentifier: nil) else { return XCTFail("Expected an empty queue") }
        XCTAssertTrue(pending.isEmpty)
    }
}

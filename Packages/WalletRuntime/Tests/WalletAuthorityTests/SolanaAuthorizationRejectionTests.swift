import Foundation
import XCTest
import WalletDomain
@testable import WalletAuthority

final class SolanaAuthorizationRejectionTests: XCTestCase {
    private let encoder = ExtensionResponseEncoder(messages: .testingEnglish)
    private let signature = "expected-signature"

    func testAuthorizationDiagnosticLargerThanFourKiBIsPreservedWhenResponseFits() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request)
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        let message = String(repeating: "a", count: 5_120)
        for code in [401, -32_600] {
            let response = authorizationResponse(to: request, recovery: recovery, message: message, code: code)
                .markingApprovalCommitted()
            let exact = try XCTUnwrap(encoder.exactResponseData(response))
            let bounded = try XCTUnwrap(encoder.boundedResponseData(
                response, request: request, recoveryResponseData: recoveryData
            ))
            XCTAssertEqual(bounded, exact)
            let json = try responseJSON(bounded)
            let error = try XCTUnwrap(json["error"] as? [String: Any])
            XCTAssertEqual(error["message"] as? String, message)
            XCTAssertEqual(error["code"] as? Int, code)
            XCTAssertEqual(json["approvalCommitted"] as? Bool, true)
            XCTAssertNil(error["data"])
        }
    }

    func testOversizedAuthorizationRejectionPreservesCodeWithoutRecoverySignature() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request)
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        let messages = [
            String(repeating: "a", count: 300_000),
            String(repeating: "\u{0000}", count: 50_000),
            String(repeating: "a", count: 16 * 1_024 * 1_024 - 1_024),
        ]
        for code in [401, -32_600] {
            for message in messages {
                let response = authorizationResponse(to: request, recovery: recovery, message: message, code: code)
                    .markingApprovalCommitted()
                XCTAssertNil(encoder.exactResponseData(response))
                let data = try XCTUnwrap(encoder.boundedResponseData(
                    response, request: request, recoveryResponseData: recoveryData
                ))
                XCTAssertLessThanOrEqual(data.count, ExtensionBridge.maximumPayloadBytes)
                XCTAssertNotEqual(data, recoveryData)
                let json = try responseJSON(data)
                var expected = response.json(messages: .testingEnglish)
                var expectedError = try XCTUnwrap(expected["error"] as? [String: Any])
                XCTAssertEqual(expectedError["message"] as? String, message)
                expectedError["message"] = AuthorityMessages.testingEnglish[.failedToSend]
                expected["error"] = expectedError
                XCTAssertEqual(json as NSDictionary, expected as NSDictionary)
                let error = try XCTUnwrap(json["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, code)
                XCTAssertNil(error["data"])
                XCTAssertNil(json["result"])
            }
        }
    }

    func testAuthorizationDiagnosticUsesExactEncodedResponseBudget() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request)
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        for code in [401, -32_600] {
            let emptyResponse = authorizationResponse(to: request, recovery: recovery, message: "", code: code)
                .markingApprovalCommitted()
            let overhead = try XCTUnwrap(ExtensionBridge.payloadData(
                emptyResponse.json(messages: .testingEnglish), options: [.sortedKeys]
            )).count
            let messageBudget = ExtensionBridge.maximumPayloadBytes - overhead
            let messages = [
                String(repeating: "a", count: messageBudget),
                String(repeating: "\u{0000}", count: messageBudget / 6) + String(repeating: "a", count: messageBudget % 6),
            ]
            for message in messages {
                for excess in 0...1 {
                    let response = authorizationResponse(
                        to: request, recovery: recovery, message: message + String(repeating: "a", count: excess), code: code
                    ).markingApprovalCommitted()
                    let raw = try XCTUnwrap(ExtensionBridge.payloadData(
                        response.json(messages: .testingEnglish), options: [.sortedKeys]
                    ))
                    XCTAssertEqual(raw.count, ExtensionBridge.maximumPayloadBytes + excess)
                    let bounded = try XCTUnwrap(encoder.boundedResponseData(
                        response, request: request, recoveryResponseData: recoveryData
                    ))
                    if excess == 0 {
                        XCTAssertEqual(bounded, raw)
                    } else {
                        XCTAssertNil(encoder.exactResponseData(response))
                        let json = try responseJSON(bounded)
                        let error = try XCTUnwrap(json["error"] as? [String: Any])
                        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
                        XCTAssertEqual(error["code"] as? Int, code)
                        XCTAssertEqual(json["approvalCommitted"] as? Bool, true)
                        XCTAssertNil(error["data"])
                    }
                }
            }
        }
    }

    func testOversizedRPCRejectionPreservesCodeWithoutRecoverySignature() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request)
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        let messages = [String(repeating: "a", count: 300_000), String(repeating: "\u{0000}", count: 50_000)]
        for code in [-32_602, -32_002] {
            for message in messages {
                let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
                    to: request, expectedSignature: signature, recoveryResponse: recovery,
                    result: .rejected(.solana(.rpcError(message: message, code: code)))
                ).markingApprovalCommitted()
                XCTAssertNil(encoder.exactResponseData(response))
                let data = try XCTUnwrap(encoder.boundedResponseData(
                    response, request: request, recoveryResponseData: recoveryData
                ))
                XCTAssertLessThanOrEqual(data.count, ExtensionBridge.maximumPayloadBytes)
                let json = try responseJSON(data)
                let error = try XCTUnwrap(json["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, code)
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
                XCTAssertEqual(json["approvalCommitted"] as? Bool, true)
                XCTAssertNil(error["data"])
                XCTAssertNil(json["result"])
            }
        }
    }

    func testOversizedConfirmationFailureKeepsAcceptedSignatureAndErrorCode() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request).markingApprovalCommitted()
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        for code: Int? in [nil, -32_002] {
            for message in ["status failed", String(repeating: "a", count: 300_000), String(repeating: "\u{0000}", count: 50_000)] {
                let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
                    to: request, expectedSignature: signature, recoveryResponse: recovery,
                    result: .confirmationFailed(transactionID: signature, failure: .solana(
                        .confirmationFailed(signature: signature, message: message, code: code)
                    ))
                ).markingApprovalCommitted()
                let data = try XCTUnwrap(encoder.boundedResponseData(
                    response, request: request, recoveryResponseData: recoveryData
                ))
                let json = try responseJSON(data)
                let error = try XCTUnwrap(json["error"] as? [String: Any])
                XCTAssertEqual(json["approvalCommitted"] as? Bool, true)
                XCTAssertEqual(error["code"] as? Int, code ?? -32_005)
                XCTAssertEqual((error["data"] as? [String: String])?["signature"], signature)
                XCTAssertEqual(error["message"] as? String, message == "status failed" ? message :
                    AuthorityMessages.testingEnglish[.solanaConfirmationFailed])
            }
        }
    }

    func testAmbiguousAndDecodedErrorsKeepRecoveryResponse() throws {
        let request = try makeRequest()
        let recovery = recoveryResponse(to: request)
        let recoveryData = try XCTUnwrap(encoder.exactResponseData(recovery))
        let message = String(repeating: "a", count: 300_000)
        for code in [401, -32_600] {
            let ambiguousRPCError = SolanaDappRequestProcessor.transactionBroadcastResponse(
                to: request, expectedSignature: signature, recoveryResponse: recovery,
                result: .submissionUnknown(.solana(.rpcError(message: message, code: code)))
            )
            XCTAssertNil(ambiguousRPCError.usingOversizedErrorFallback)
            XCTAssertEqual(encoder.boundedResponseData(
                ambiguousRPCError, request: request, recoveryResponseData: recoveryData
            ), recoveryData)
            let verified = authorizationResponse(to: request, recovery: recovery, message: message, code: code)
            let decoded = try XCTUnwrap(ResponseToExtension(json: verified.json(messages: .testingEnglish)))
            XCTAssertNil(encoder.exactResponseData(decoded))
            XCTAssertNil(decoded.usingOversizedErrorFallback)
            XCTAssertEqual(encoder.boundedResponseData(
                decoded, request: request, recoveryResponseData: recoveryData
            ), recoveryData)
        }
    }

    private func makeRequest() throws -> SafariRequest {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": 2,
            "name": "signAndSendTransaction",
            "provider": "solana",
            "host": "example.com",
            "configurationKey": "example.com",
            "enqueueAttempt": "00000000000000000000000000000002",
            "admissionDeadline": 2_000_000_900_000,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": ["publicKey": "public-key", "object": ["params": [:]]],
        ])
        return try XCTUnwrap(SafariRequest(data: data))
    }

    private func recoveryResponse(to request: SafariRequest) -> ResponseToExtension {
        SolanaDappRequestProcessor.transactionSubmissionUnknownResponse(to: request, signature: signature)
    }

    private func authorizationResponse(
        to request: SafariRequest, recovery: ResponseToExtension, message: String, code: Int
    ) -> ResponseToExtension {
        SolanaDappRequestProcessor.transactionBroadcastResponse(
            to: request, expectedSignature: signature, recoveryResponse: recovery,
            result: .rejected(.solana(.authorizationRejected(message: message, code: code)))
        )
    }

    private func responseJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking
import XCTest

@MainActor
final class NativeRPCClientPolicyTests: XCTestCase {
    func testBroadcastClassifiesAlreadyKnownAndProcessedResponses() async throws {
        let cases: [(NativeChain, Int, String, Bool)] = [
            (.ethereum, 1000, "Already known transaction", true),
            (.ethereum, 1001, "Invalid sender", false),
            (.ethereum, -32_603, "already known", true),
            (.ethereum, -32_603, "Internal error", true),
            (.ethereum, -32_000, "ALREADY Known", true),
            (.ethereum, -32_000, "AlreadyKnown", true),
            (.ethereum, -32_000, "Known transaction", true),
            (.ethereum, -32_000, "Known transaction: \(NativeChain.ethereum.transactionID)", true),
            (.ethereum, -32_000, "known transaction: \(NativeChain.ethereum.transactionID.cleanHex)", true),
            (.ethereum, -32_000, "Known transaction: 0x\(String(repeating: "0", count: 64))", true),
            (.ethereum, -32_000, "known transaction: \(String(repeating: "0", count: 64))", true),
            (.ethereum, -32_010, "AlreadyKnown", true),
            (.ethereum, -32_010, "Transaction with the same hash was already imported.", true),
            (.ethereum, -32_010, "Transaction nonce is too low. Try incrementing the nonce.", true),
            (.ethereum, -32_003, "transaction already imported", true),
            (.ethereum, -32_003, "replacement transaction underpriced", false),
            (.ethereum, -32_000, "Unknown transaction type", false),
            (.ethereum, -32_001, "already known", true),
            (.ethereum, -32_000, "transaction rejected", false),
            (.ethereum, -32_000, "invalid signature", false),
            (.ethereum, -32_000, "intrinsic gas too low", false),
            (.ethereum, -32_000, "insufficient funds", false),
            (.ethereum, -32_000, "insufficient funds for transfer", false),
            (.ethereum, -32_000, "insufficient funds for gas * price + value", false),
            (.ethereum, -32_700, "Parse error", false),
            (.ethereum, -32_600, "Invalid request", false),
            (.ethereum, -32_601, "Method not found", false),
            (.ethereum, -32_602, "Invalid params", false),
            (.solana, -32_002, "Transaction ALREADY PROCESSED", true),
            (.solana, -32_003, "already processed", false),
            (.solana, -32_002, "transaction rejected", false),
            (.solana, -32_002, "Transaction simulation failed: insufficient funds", false),
            (.solana, -32_003, "Transaction signature verification failure", false),
            (.solana, -32_700, "Parse error", false),
            (.solana, -32_600, "Invalid request", false),
            (.solana, -32_601, "Method not found", false),
            (.solana, -32_602, "Invalid params", false),
        ]
        for (chain, code, message, isUnknown) in cases {
            let body = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
            ])
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, _ in .init(chunks: [body]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(chain))
            let failure: BroadcastFailure = switch chain {
            case .ethereum: .ethereum(.rpc(.serverError(code, message)))
            case .solana: .solana(isUnknown ? .alreadyProcessed(message: message, code: code) : .rpcError(message: message, code: code))
            }
            XCTAssertEqual(result, isUnknown ? .submissionUnknown(failure) : .rejected(failure))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), [chain.sendMethod])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testEthereumRPCInfrastructureErrorsKeepSubmissionUnknownWithoutReplay() async throws {
        let errors = [
            (-32_603, "all upstream attempts failed"),
            (-32_000, "request timed out"),
            (-32_003, "upstream request timeout"),
            (-32_000, "nonce too low"),
            (1002, "unrecognized vendor failure"),
            (-32_000, "transaction rejected by gateway after upstream timeout"),
            (-32_000, "intrinsic gas too low: gas 1, minimum needed 21000"),
            (-32_000, "insufficient funds for gas * price + value: balance 0, tx cost 21000, overshot 21000"),
        ]
        for status in [200, 504] {
            for (code, message) in errors {
                let body = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
                ])
                let authorization = NativeClientAuthorization()
                let session = makeSession { _, _ in .init(status: status, chunks: [body]) }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.ethereum))
                XCTAssertEqual(result, .submissionUnknown(.ethereum(.rpc(.serverError(code, message)))))
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["eth_sendRawTransaction"])
                XCTAssertEqual(authorization.replacementCount, 0)
            }
        }
    }

    func testSolanaStructuredAlreadyProcessedPreservesSubmissionUncertainty() async throws {
        let cases: [(Int, [String: Any], Bool)] = [
            (-32_002, ["err": "AlreadyProcessed"], true),
            (-32_002, ["err": "InsufficientFundsForFee"], false),
            (-32_002, ["err": "InsufficientFundsForFee", "logs": ["AlreadyProcessed"]], false),
            (-32_003, ["err": "AlreadyProcessed"], false),
        ]
        let message = "Transaction simulation failed"
        for (code, data, alreadyProcessed) in cases {
            let body = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1,
                "error": ["code": code, "message": message, "data": data],
            ])
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, _ in .init(chunks: [body]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
            if alreadyProcessed {
                XCTAssertEqual(result, .submissionUnknown(.solana(.alreadyProcessed(message: message, code: code))))
            } else {
                XCTAssertEqual(result, .rejected(.solana(.rpcError(message: message, code: code))))
            }
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testSolanaStructuredAlreadyProcessedConfirmsExpectedSignatureWithoutResubmission() async throws {
        for commitment in [Solana.Commitment.confirmed, .finalized] {
            for status in [200, 401] {
                let authorization = NativeClientAuthorization()
                let sleeps = NativeClientCounter()
                let pendingCommitment = commitment == .finalized ? "confirmed" : "processed"
                let pending = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":[{\"err\":null,\"confirmations\":1,\"confirmationStatus\":\"\(pendingCommitment)\"}]}}".utf8)
                let confirmed = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":[{\"err\":null,\"confirmations\":null,\"confirmationStatus\":\"\(commitment.rawValue)\"}]}}".utf8)
                let session = makeSession { request, index in
                    if request.rpcMethod == "sendTransaction" {
                        return .init(status: status, chunks: [Self.alreadyProcessedPreflightFailure])
                    }
                    return .init(chunks: [index == 1 ? pending : confirmed])
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let clock = MetadataTestClock()
                let client = broadcaster(session, authorization: authorization, timing: clock.solanaTiming { delay in
                    sleeps.increment()
                    clock.advance(by: delay)
                })
                let result = await client.broadcast(broadcastRequest(.solana, confirmation: commitment))
                XCTAssertEqual(result, .accepted(NativeChain.solana.transactionID))
                let requests = NativeClientURLProtocol.requests
                XCTAssertEqual(requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses", "getSignatureStatuses"])
                for request in requests.dropFirst() {
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
                    let parameters = try XCTUnwrap(body["params"] as? [Any])
                    XCTAssertEqual(parameters.first as? [String], [NativeChain.solana.transactionID])
                }
                XCTAssertEqual(sleeps.value, 1)
                XCTAssertEqual(authorization.replacementCount, 0)
                XCTAssertEqual(authorization.invalidatedTokens, status == 401 ? ["initial-token"] : [])
            }
        }
    }

    func testSolanaStructuredAlreadyProcessedRetainsSignatureWhenConfirmationFails() async throws {
        let cases: [(Solana.Commitment, String)] = [
            (.confirmed, "confirmed"), (.finalized, "confirmed"), (.confirmed, "unexpected")
        ]
        for (commitment, status) in cases {
            let authorization = NativeClientAuthorization()
            let session = makeSession { request, _ in
                if request.rpcMethod == "sendTransaction" {
                    return .init(chunks: [Self.alreadyProcessedPreflightFailure])
                }
                return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[{"err":"AccountNotFound","confirmations":1,"confirmationStatus":"\#(status)"}]}}"#.utf8)])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana, confirmation: commitment))
            XCTAssertEqual(result, .confirmationFailed(
                transactionID: NativeChain.solana.transactionID,
                failure: .solana(.confirmationFailed(signature: NativeChain.solana.transactionID, message: "AccountNotFound", code: nil))
            ))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testSolanaStructuredAlreadyProcessedRetainsSignatureWhenConfirmationTimesOut() async throws {
        let cases: [(Solana.Commitment, String)] = [
            (.confirmed, "null"), (.finalized, "null"), (.processed, "{}"),
            (.processed, #"{"err":null}"#),
            (.processed, #"{"confirmationStatus":"processed"}"#),
            (.confirmed, #"{"confirmations":1}"#),
            (.finalized, #"{"confirmationStatus":"finalized"}"#),
            (.finalized, #"{"err":null,"confirmations":null,"confirmationStatus":"invalid"}"#),
            (.processed, #"{"err":null,"confirmationStatus":"processed"},null"#)
        ]
        for (commitment, statuses) in cases {
            let authorization = NativeClientAuthorization()
            let sleeps = NativeClientCounter()
            let session = makeSession { request, _ in
                if request.rpcMethod == "sendTransaction" {
                    return .init(chunks: [Self.alreadyProcessedPreflightFailure])
                }
                return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[\#(statuses)]}}"#.utf8)])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let clock = MetadataTestClock()
            let client = broadcaster(session, authorization: authorization, timing: clock.solanaTiming { _ in
                sleeps.increment()
                clock.advance(by: .seconds(45))
            })
            let result = await client.broadcast(broadcastRequest(.solana, confirmation: commitment))
            XCTAssertEqual(result, .confirmationFailed(
                transactionID: NativeChain.solana.transactionID,
                failure: .solana(.confirmationTimedOut(signature: NativeChain.solana.transactionID))
            ), statuses)
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
            XCTAssertEqual(sleeps.value, 1)
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testSolanaConfirmationClampsFinalBackoffToDeadlineWithoutAnotherPoll() async {
        let clock = MetadataTestClock()
        let start = clock.timing.now()
        let signature = NativeChain.solana.transactionID
        let session = makeSession { request, _ in
            if request.rpcMethod == "sendTransaction" { return .init(chunks: [Self.success(signature)]) }
            return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[null]}}"#.utf8)])
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let lastBackoff = Mutex(Duration.zero)
        let timing = clock.solanaTiming { delay in
            lastBackoff.withLock { $0 = delay }
            clock.advance(by: delay)
        }
        let client = broadcaster(session, authorization: NativeClientAuthorization(), timing: timing)
        let request = keylessSolanaRequest(confirmation: .finalized)
        var result: BroadcastResult?
        let pending = Task { result = await client.broadcast(request) }
        defer { pending.cancel() }

        guard await expectEventually(timeout: 5, { result != nil }) else { return }
        XCTAssertEqual(result, .confirmationFailed(transactionID: signature,
            failure: .solana(.confirmationTimedOut(signature: signature))))
        XCTAssertEqual(lastBackoff.withLock { $0 }, .microseconds(937_500))
        XCTAssertEqual(clock.timing.now(), start + .seconds(45))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod),
            ["sendTransaction"] + Array(repeating: "getSignatureStatuses", count: 25))
    }

    func testSolanaConfirmationDeadlineIncludesInFlightStatusRead() async {
        let clock = MetadataTestClock()
        let confirmations = NativeClientCounter()
        let signature = NativeChain.solana.transactionID
        let session = makeSession { request, _ in
            if request.rpcMethod == "sendTransaction" { return .init(chunks: [Self.success(signature)]) }
            return .init(chunks: [], finishes: false)
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: NativeClientAuthorization(), timing: clock.timing)
        let request = BroadcastRequest.solana(signedTransaction: "AQID", expectedSignature: signature,
            cluster: .testnet, endpoint: keylessSolanaEndpoint, options: .init(confirmationCommitment: .finalized),
            onConfirmationStart: { confirmations.increment() })
        var result: BroadcastResult?
        let pending = Task { result = await client.broadcast(request) }
        defer { pending.cancel() }
        guard await expectEventually({ NativeClientURLProtocol.requests.count == 2 }) else { return }
        XCTAssertEqual(confirmations.value, 1)
        clock.advance(by: .seconds(45))
        guard await expectEventually({ result != nil }) else { return }
        XCTAssertEqual(result, .confirmationFailed(transactionID: signature,
            failure: .solana(.confirmationTimedOut(signature: signature))))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
    }

    func testSolanaConfirmationTimeoutInvalidatesObserved401WithoutRetry() async {
        let clock = MetadataTestClock()
        let authorization = NativeClientAuthorization()
        let signature = NativeChain.solana.transactionID
        let session = makeSession { request, _ in
            if request.rpcMethod == "sendTransaction" { return .init(chunks: [Self.success(signature)]) }
            return .init(status: 401, chunks: [Data("{".utf8)], finishes: false)
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: authorization, timing: clock.timing)
        let request = broadcastRequest(.solana, confirmation: .finalized)
        var result: BroadcastResult?
        let pending = Task { result = await client.broadcast(request) }
        defer { pending.cancel() }
        guard await waitForUnauthorizedHeaders(in: session, method: "getSignatureStatuses") else { return }
        clock.advance(by: .seconds(45))
        guard await expectEventually({ result != nil && !authorization.invalidatedTokens.isEmpty }) else { return }
        XCTAssertEqual(result, .confirmationFailed(transactionID: signature,
            failure: .solana(.confirmationTimedOut(signature: signature))))
        XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
        XCTAssertEqual(authorization.replacementCount, 0)
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
    }

    func testSolanaConfirmationChecksDeadlineBefore401RecoveryAndReplayWhenTimerIsLate() async {
        for expiresDuringReplacement in [false, true] {
            let clock = MetadataTestClock()
            let authorization = NativeClientAuthorization(onReplace: {
                if expiresDuringReplacement { clock.advance(by: .seconds(45)) }
            })
            let signature = NativeChain.solana.transactionID
            let session = makeSession { request, index in
                if request.rpcMethod == "sendTransaction" { return .init(chunks: [Self.success(signature)]) }
                if index > 1 { return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[null]}}"#.utf8)]) }
                if !expiresDuringReplacement { clock.advance(by: .seconds(45)) }
                return .init(status: 401, chunks: [Self.unauthorized])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let client = broadcaster(session, authorization: authorization, timing: clock.timingWithLateTimer)
            let request = broadcastRequest(.solana, confirmation: .finalized)
            var result: BroadcastResult?
            let pending = Task { result = await client.broadcast(request) }
            defer { pending.cancel() }

            guard await expectEventually({ result != nil }) else { return }
            XCTAssertEqual(result, .confirmationFailed(transactionID: signature,
                failure: .solana(.confirmationTimedOut(signature: signature))))
            XCTAssertEqual(authorization.replacementCount, expiresDuringReplacement ? 1 : 0)
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
            if !expiresDuringReplacement {
                guard await expectEventually({ !authorization.invalidatedTokens.isEmpty }) else { return }
                XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
            }
        }
    }

    func testSolanaProcessedAcceptsExplicitStatusOrLegacyConfirmationCount() async {
        for status in [#"{"err":null,"confirmationStatus":"processed"}"#, #"{"err":null,"confirmations":0}"#] {
            let session = makeSession { request, _ in
                if request.rpcMethod == "sendTransaction" {
                    return .init(chunks: [Self.alreadyProcessedPreflightFailure])
                }
                return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[\#(status)]}}"#.utf8)])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: NativeClientAuthorization()).broadcast(
                broadcastRequest(.solana, confirmation: .processed)
            )
            XCTAssertEqual(result, .accepted(NativeChain.solana.transactionID))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
        }
    }

    func testSolanaTextOnlyAlreadyProcessedDoesNotStartConfirmation() async throws {
        let message = "Transaction already processed"
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "error": ["code": -32_002, "message": message],
        ])
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, _ in .init(chunks: [body]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana, confirmation: .finalized))
        XCTAssertEqual(result, .submissionUnknown(.solana(.alreadyProcessed(message: message, code: -32_002))))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
        XCTAssertEqual(authorization.replacementCount, 0)
    }

    func testSolanaTextOnlyAlreadyProcessedAfter401PreservesUncertainSubmissionWithoutReplay() async throws {
        let message = "Transaction already processed"
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "error": ["code": -32_002, "message": message],
        ])
        let laterRejection = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32002,"message":"Simulation failed","data":{"err":"BlockhashNotFound"}}}"#.utf8)
        for commitment in [nil, Solana.Commitment.confirmed, .finalized] {
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, index in
                index == 0 ? .init(status: 401, chunks: [body]) : .init(chunks: [laterRejection])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(
                broadcastRequest(.solana, confirmation: commitment))

            XCTAssertEqual(result, .submissionUnknown(.solana(.alreadyProcessed(message: message, code: -32_002))))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
            XCTAssertEqual(authorization.replacementCount, 0)
            XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
        }
    }

    func testSolanaGatewayBlockhashDiagnosticsKeepSubmissionUnknown() async throws {
        let errors: [(Int, String, [String: Any])] = [
            (-32_603, "upstream blockhash not found lookup failed", [:]),
            (-32_000, "upstream BlockhashNotFound lookup failed", [:]),
            (1002, "upstream timed out", ["BlockhashNotFound": false]),
            (-32_603, "upstream timed out", ["err": "BlockhashNotFound"]),
            (-32_603, "upstream timed out", ["logs": ["BlockhashNotFound"]]),
            (-32_603, "upstream timed out", ["diagnostics": ["message": "blockhash not found"]]),
        ]
        for status in [200, 504] {
            for (code, message, data) in errors {
                let body = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message, "data": data],
                ])
                let authorization = NativeClientAuthorization()
                let session = makeSession { _, _ in .init(status: status, chunks: [body]) }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
                XCTAssertEqual(result, .submissionUnknown(.solana(.rpcError(message: message, code: code))))
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
                XCTAssertEqual(authorization.replacementCount, 0)
            }
        }
    }

    func testSolanaAmbiguousSubmissionAfter401DoesNotReplayOrLoseUncertainty() async throws {
        let errors = [
            (-32_603, "all upstream attempts failed"),
            (-32_000, "request timed out"),
            (1002, "unrecognized vendor failure"),
        ]
        let laterRejection = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32002,"message":"Simulation failed","data":{"err":"BlockhashNotFound"}}}"#.utf8)
        for (code, message) in errors {
            let body = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
            ])
            for commitment in [nil, Solana.Commitment.confirmed, .finalized] {
                let authorization = NativeClientAuthorization()
                let session = makeSession { _, index in
                    index == 0 ? .init(status: 401, chunks: [body]) : .init(chunks: [laterRejection])
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(
                    broadcastRequest(.solana, confirmation: commitment))

                XCTAssertEqual(result, .submissionUnknown(.solana(.rpcError(message: message, code: code))))
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
                XCTAssertEqual(authorization.authorizationCount, 1)
                XCTAssertEqual(authorization.replacementCount, 0)
                XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
            }
        }
    }

    func testSolanaStructuredPreflightBlockhashFailureIsRejected() async throws {
        let cases: [([String: Any], Bool)] = [
            (["err": "BlockhashNotFound"], true),
            (["err": "InsufficientFundsForFee", "logs": ["BlockhashNotFound"]], false),
            (["BlockhashNotFound": true], false),
        ]
        let message = "Transaction simulation failed"
        for (data, isBlockhashFailure) in cases {
            let body = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "error": ["code": -32_002, "message": message, "data": data],
            ])
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, _ in .init(chunks: [body]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
            let failure: Solana.SendTransactionError = isBlockhashFailure ? .blockhashNotFound : .rpcError(message: message, code: -32_002)
            XCTAssertEqual(result, .rejected(.solana(failure)))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testSolanaMismatchedSignatureNeverStartsConfirmationOrSleeps() async throws {
        for commitment in [Solana.Commitment.confirmed, .finalized] {
            let authorization = NativeClientAuthorization()
            let sleeps = NativeClientCounter()
            let session = makeSession { _, _ in .init(chunks: [Self.success("different-signature")]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let clock = MetadataTestClock()
            let client = broadcaster(session, authorization: authorization, timing: clock.solanaTiming { _ in
                sleeps.increment()
                clock.advance(by: .seconds(45))
            })
            let result = await client.broadcast(broadcastRequest(.solana, confirmation: commitment))
            XCTAssertEqual(result, .submissionUnknown(.solana(.unknown)))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
            XCTAssertEqual(sleeps.value, 0)
        }
    }

    func testSolanaRPCInfrastructureErrorsKeepSubmissionUnknownWithoutReplay() async throws {
        let errors = [
            (-32_603, "all upstream attempts failed"),
            (-32_000, "request timed out"),
            (1002, "unrecognized vendor failure"),
        ]
        for status in [200, 504] {
            for (code, message) in errors {
                let body = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
                ])
                let authorization = NativeClientAuthorization()
                let session = makeSession { _, _ in .init(status: status, chunks: [body]) }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
                XCTAssertEqual(result, .submissionUnknown(.solana(.rpcError(message: message, code: code))))
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
                XCTAssertEqual(authorization.replacementCount, 0)
            }
        }
    }

    func testSolanaMinimumContextSlotFailureIsRejectedWithoutReplay() async throws {
        let minContextSlot = 123_456
        let code = -32_016
        let message = "Minimum context slot has not been reached"
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
        ])
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, _ in .init(chunks: [body]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let result = await broadcaster(session, authorization: authorization).broadcast(.solana(
            signedTransaction: "AQID", expectedSignature: NativeChain.solana.transactionID, cluster: .mainnetBeta,
            endpoint: solanaEndpoint, options: .init(minContextSlot: minContextSlot)
        ))
        XCTAssertEqual(result, .rejected(.solana(.rpcError(message: message, code: code))))
        let requests = NativeClientURLProtocol.requests
        XCTAssertEqual(requests.map(\.rpcMethod), ["sendTransaction"])
        XCTAssertEqual(authorization.replacementCount, 0)
        let request = try XCTUnwrap(requests.first)
        let payload = try JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        let params = try XCTUnwrap(payload?["params"] as? [Any])
        let options = try XCTUnwrap(params.last as? [String: Any])
        XCTAssertEqual(options["minContextSlot"] as? Int, minContextSlot)
    }

    func testBroadcastValidatesReturnedTransactionIdentity() async throws {
        let cases: [(NativeChain, String, Bool)] = [
            (.ethereum, NativeChain.ethereum.transactionID.uppercased(), true),
            (.ethereum, "0xdifferent", false),
            (.solana, NativeChain.solana.transactionID, true),
            (.solana, "different-signature", false),
        ]
        for (chain, returnedID, matches) in cases {
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, _ in .init(chunks: [Self.success(returnedID)]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(chain))
            let failure: BroadcastFailure = chain == .ethereum ? .ethereum(.transport) : .solana(.unknown)
            XCTAssertEqual(result, matches ? .accepted(chain.transactionID) : .submissionUnknown(failure))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), [chain.sendMethod])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testCancellationAfterEthereumRawSendResponsePreservesOnlyVerifiedOutcomes() async {
        let hash = NativeChain.ethereum.transactionID
        let cases: [(Data, BroadcastResult)] = [
            (Self.success(hash), .accepted(hash)),
            (Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"invalid sender"}}"#.utf8),
             .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender"))))),
            (Self.success("0xdifferent"), .submissionUnknown(.ethereum(.transport))),
            (Data(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"invalid sender"}}"#.utf8),
             .submissionUnknown(.ethereum(.rpc(.unknown)))),
        ]
        for (bytes, expected) in cases {
            let authorization = NativeClientAuthorization(onInvalidate: { withUnsafeCurrentTask { $0?.cancel() } })
            let session = makeSession { _, _ in .init(status: 401, chunks: [bytes]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let client = broadcaster(session, authorization: authorization)
            let request = broadcastRequest(.ethereum)
            let task = Task { await client.broadcast(request) }
            let result = await task.value
            XCTAssertTrue(task.isCancelled)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["eth_sendRawTransaction"])
            XCTAssertEqual(authorization.replacementCount, 0)
        }
    }

    func testAlreadyCancelledEthereumBroadcastDoesNotSend() async {
        let session = makeSession { _, _ in .init(chunks: [Self.success(NativeChain.ethereum.transactionID)]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: NativeClientAuthorization())
        let request = broadcastRequest(.ethereum)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await client.broadcast(request)
        }
        let result = await task.value
        XCTAssertEqual(result, .notSubmitted(.ethereum(.rpc(.notSubmitted))))
        XCTAssertTrue(NativeClientURLProtocol.requests.isEmpty)
    }

    func testCancellationAfterRawSendStartsKeepsTheRPCReceipt() async throws {
        let started = expectation(description: "Ethereum request dispatched")
        let session = makeSession { _, _ in .init(chunks: [], finishes: false, started: { started.fulfill() }) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: NativeClientAuthorization())
        let request = broadcastRequest(.ethereum)
        let pending = Task { await client.broadcast(request) }
        await fulfillment(of: [started], timeout: 2)
        let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        let task = try XCTUnwrap(tasks.first as? URLSessionDataTask)
        let delegate = try XCTUnwrap(task.delegate as? any URLSessionDataDelegate)
        pending.cancel()
        let response = try XCTUnwrap(HTTPURLResponse(url: endpointURL(.ethereum), statusCode: 200, httpVersion: nil, headerFields: nil))
        delegate.urlSession?(session, dataTask: task, didReceive: response) { disposition in XCTAssertEqual(disposition, .allow) }
        delegate.urlSession?(session, dataTask: task, didReceive: Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"invalid sender"}}"#.utf8))
        delegate.urlSession?(session, task: task, didCompleteWithError: nil)
        let result = await pending.value
        XCTAssertEqual(result, .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["eth_sendRawTransaction"])
    }

    func testCancellationDuringEthereumRequestPreparationDoesNotSend() async {
        let session = makeSession { _, _ in .init(chunks: []) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let rpc = EthereumSubmissionRPC(urlSession: session, authorizationProvider: NativeClientAuthorization(),
                                        authorizeRequest: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        let task = Task {
            try await rpc.sendRawTransaction(endpoint: .unauthenticated(endpointURL(.ethereum)), signedTxData: "0x01")
        }
        do { _ = try await task.value; XCTFail("Expected the undispatched send to fail") }
        catch { XCTAssertEqual(error as? EthereumRPCError, .notSubmitted) }
        XCTAssertTrue(NativeClientURLProtocol.requests.isEmpty)
    }

    func testEthereumSubmissionRoutingFailureIsNotSubmitted() async {
        let session = makeSession { _, _ in .init(chunks: [Self.success(NativeChain.ethereum.transactionID)]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let routes = NativeClientCounter()
        let rpc = EthereumSubmissionRPC(urlSession: session, authorizationProvider: NativeClientAuthorization()) { _ in
            routes.increment()
            throw URLError(.cannotConnectToHost)
        }
        do {
            _ = try await rpc.sendRawTransaction(endpoint: ethereumEndpoint, signedTxData: "0x01")
            XCTFail("A failed route must stop submission")
        } catch {
            XCTAssertEqual(error as? EthereumRPCError, .notSubmitted)
        }
        XCTAssertEqual(routes.value, 1)
        XCTAssertTrue(NativeClientURLProtocol.requests.isEmpty)
    }

    func testOnlyEthereumReadsRetryTransientErrorsOnASharedSession() async throws {
        let busy = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"busy","data":{"gateway":"unavailable"}}}"#.utf8)
        let session = makeSession { _, index in
            index == 1 ? .init(chunks: [Self.success("0x1")]) : .init(status: 503, chunks: [busy])
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let authorization = NativeClientAuthorization()
        let retries = NativeClientCounter()
        let reads = EthereumRPC(urlSession: session, authorizationProvider: authorization, waitForRetry: { retries.increment() })
        let chainID = try await reads.fetchChainID(endpoint: ethereumEndpoint)
        XCTAssertEqual(chainID, "0x1")

        let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.ethereum))
        let error = EthereumRPCError.serverError(-32_000, "busy", dataJSON: #"{"gateway":"unavailable"}"#)
        XCTAssertEqual(result, .submissionUnknown(.ethereum(.rpc(error))))
        let requests = NativeClientURLProtocol.requests
        XCTAssertEqual(requests.map(\.rpcMethod), ["eth_chainId", "eth_chainId", "eth_sendRawTransaction"])
        let submission = try XCTUnwrap(requests.last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: submission.body) as? [String: Any])
        XCTAssertEqual(body["params"] as? [String], ["0x0102"])
        XCTAssertEqual(retries.value, 1)
        XCTAssertEqual(authorization.replacementCount, 0)
    }

    func testSolanaConfirmationOutcomesValidateSubmittedIdentity() async throws {
        for timesOut in [false, true] {
            for returnedSignature in [NativeChain.solana.transactionID, "different-signature"] {
                let authorization = NativeClientAuthorization()
                let clock = MetadataTestClock()
                let session = makeSession { request, _ in
                    if request.rpcMethod == "sendTransaction" {
                        return .init(chunks: [Self.success(returnedSignature)])
                    }
                    return timesOut
                        ? .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[null]}}"#.utf8)])
                        : ResponsePolicyCase.depth.plan(status: 200)
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let client = broadcaster(session, authorization: authorization, timing: clock.solanaTiming { _ in
                    clock.advance(by: .seconds(45))
                })
                let result = await client.broadcast(broadcastRequest(.solana, confirmation: .confirmed))
                if returnedSignature != NativeChain.solana.transactionID {
                    XCTAssertEqual(result, .submissionUnknown(.solana(.unknown)))
                } else if timesOut {
                    XCTAssertEqual(result, .confirmationFailed(transactionID: returnedSignature,
                        failure: .solana(.confirmationTimedOut(signature: returnedSignature))))
                } else {
                    guard case .confirmationFailed(let transactionID, .solana(.confirmationFailed(let signature, _, _))) = result else {
                        XCTFail("Expected confirmation failure, got \(result)")
                        continue
                    }
                    XCTAssertEqual(transactionID, returnedSignature)
                    XCTAssertEqual(signature, returnedSignature)
                }
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), returnedSignature == NativeChain.solana.transactionID
                    ? ["sendTransaction", "getSignatureStatuses"] : ["sendTransaction"])
                XCTAssertEqual(authorization.replacementCount, 0)
            }
        }
    }

    func testEthereumGasEstimationTimeoutInvalidatesObserved401WithoutRetry() async {
        await assertGasEstimationTimeoutOn401(delayedTimer: false)
    }

    func testEthereumGasEstimationChecksDeadlineBefore401RecoveryWhenTimerIsLate() async {
        await assertGasEstimationTimeoutOn401(delayedTimer: true)
    }

    private func assertGasEstimationTimeoutOn401(delayedTimer: Bool) async {
        let clock = MetadataTestClock()
        let timing = delayedTimer ? clock.timingWithLateTimer : clock.timing
        let authorization = NativeClientAuthorization()
        let session = makeSession { request, _ in
            switch request.rpcMethod {
            case "eth_chainId": return .init(chunks: [Self.success("0x1")])
            case "eth_getBlockByNumber":
                return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"number":"0x1","baseFeePerGas":"0x64"}}"#.utf8)])
            case "eth_feeHistory":
                return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"baseFeePerGas":["0x64","0x6e"],"reward":[["0x2","0x4"]]}}"#.utf8)])
            case "eth_estimateGas":
                guard delayedTimer else { return .init(status: 401, chunks: [Data("{".utf8)], finishes: false) }
                if request.authorization == "Bearer replacement-token" { return .init(chunks: [Self.success("0x5208")]) }
                clock.advance(by: .seconds(30))
                return .init(status: 401, chunks: [Self.unauthorized])
            default: return .init(chunks: [])
            }
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: authorization,
                              waitForRetry: { XCTFail("A timed-out gas estimate cannot retry") })
        let preparation = EthereumTransactionPreparation(rpc: rpc, now: timing.now,
            sleepUntil: timing.sleepUntil, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", value: nil, data: "0x")
        transaction.setSuggestedNonce("0x1")
        let events = preparation.prepareTransaction(transaction, forceGasCheck: true, network: ethereumNetwork)
        var failure: (any Error)?
        let pending = Task {
            do {
                for try await event in events {
                    if case .ready = event { XCTFail("An expired gas estimate cannot enable approval") }
                }
            } catch { failure = error }
        }
        defer { pending.cancel() }
        if !delayedTimer {
            guard await waitForUnauthorizedHeaders(in: session, method: "eth_estimateGas") else { return }
            clock.advance(by: .seconds(30))
        }
        guard await expectEventually({ failure != nil }) else { return }
        XCTAssertEqual(failure as? TransactionPreparationFailure, .gasEstimationFailed)
        XCTAssertEqual(authorization.replacementCount, 0)
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod),
                       ["eth_chainId", "eth_getBlockByNumber", "eth_feeHistory", "eth_estimateGas"])
        guard await expectEventually({ !authorization.invalidatedTokens.isEmpty }) else { return }
        XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
    }

    func testEthereumReadPolicyFailuresDoNotRetryOrReplaceAuthorization() async throws {
        for policy in ResponsePolicyCase.allCases {
            for status in [200, 401] {
                let authorization = NativeClientAuthorization()
                let retries = NativeClientCounter()
                let session = makeSession { _, _ in policy.plan(status: status) }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let client = EthereumRPC(urlSession: session, authorizationProvider: authorization, waitForRetry: {
                    retries.increment()
                })
                do {
                    _ = try await client.fetchChainID(endpoint: ethereumEndpoint)
                    XCTFail("Expected terminal \(policy) rejection for HTTP \(status)")
                } catch {}
                let requests = NativeClientURLProtocol.requests
                XCTAssertEqual(requests.count, 1, "\(policy), HTTP \(status)")
                XCTAssertEqual(requests.first?.rpcMethod, "eth_chainId")
                XCTAssertEqual(requests.first?.url, ethereumEndpoint.url)
                XCTAssertEqual(requests.first?.method, "POST")
                XCTAssertEqual(authorization.authorizationCount, 1)
                XCTAssertEqual(authorization.replacementCount, 0)
                XCTAssertEqual(authorization.invalidatedTokens, status == 401 ? ["initial-token"] : [])
                XCTAssertEqual(retries.value, 0)
            }
        }
    }

    func testBroadcastPolicyFailuresRemainUnknownWithoutResubmission() async throws {
        for chain in NativeChain.allCases {
            for policy in ResponsePolicyCase.allCases {
                for status in [200, 401] {
                    let authorization = NativeClientAuthorization()
                    let session = makeSession { _, _ in policy.plan(status: status) }
                    defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                    let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(chain))
                    guard case .submissionUnknown = result else {
                        XCTFail("Expected uncertain \(chain) submission for \(policy), HTTP \(status); got \(result)")
                        continue
                    }
                    let requests = NativeClientURLProtocol.requests
                    XCTAssertEqual(requests.count, 1, "\(chain), \(policy), HTTP \(status)")
                    XCTAssertEqual(requests.first?.rpcMethod, chain.sendMethod)
                    XCTAssertEqual(requests.first?.method, "POST")
                    XCTAssertEqual(requests.first?.url, endpointURL(chain))
                    XCTAssertEqual(authorization.authorizationCount, 1)
                    XCTAssertEqual(authorization.replacementCount, 0)
                    XCTAssertEqual(authorization.invalidatedTokens, status == 401 ? ["initial-token"] : [])
                }
            }
        }
    }

    func testFailedTransfersDiscardValidJSONPrefixesWithoutResubmitting() async throws {
        for chain in NativeChain.allCases {
            for status in [200, 401] {
                for (kind, body) in [("success", Self.success(chain.transactionID)), ("error", Self.unauthorized)] {
                    let context = "\(chain), HTTP \(status), \(kind) prefix"
                    let started = expectation(description: "Started \(context)")
                    let authorization = NativeClientAuthorization()
                    let session = makeSession { _, index in
                        if index == 0 {
                            return .init(status: status, chunks: [], finishes: false, started: { started.fulfill() })
                        }
                        return .init(chunks: [Self.success(chain.transactionID)])
                    }
                    defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                    let client = broadcaster(session, authorization: authorization)
                    let request = broadcastRequest(chain)
                    let pending = Task { await client.broadcast(request) }
                    await fulfillment(of: [started], timeout: 2)
                    let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
                        session.getAllTasks { continuation.resume(returning: $0) }
                    }
                    let task = try XCTUnwrap(tasks.first as? URLSessionDataTask)
                    let delegate = try XCTUnwrap(task.delegate as? any URLSessionDataDelegate)
                    let response = try XCTUnwrap(HTTPURLResponse(
                        url: endpointURL(chain), statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json", "Content-Length": String(body.count + 1)]
                    ))
                    let headers = expectation(description: "Delivered headers for \(context)")
                    delegate.urlSession?(session, dataTask: task, didReceive: response) { disposition in
                        XCTAssertEqual(disposition, .allow)
                        headers.fulfill()
                    }
                    await fulfillment(of: [headers], timeout: 2)
                    delegate.urlSession?(session, dataTask: task, didReceive: body)
                    delegate.urlSession?(session, task: task, didCompleteWithError: URLError(.networkConnectionLost))
                    let result = await pending.value
                    switch result {
                    case .submissionUnknown: break
                    default: XCTFail("Expected uncertain submission for \(context); got \(result)")
                    }
                    XCTAssertEqual(NativeClientURLProtocol.requests.count, 1, context)
                    XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), [chain.sendMethod], context)
                    XCTAssertEqual(authorization.authorizationCount, 1, context)
                    XCTAssertEqual(authorization.replacementCount, 0, context)
                    XCTAssertEqual(authorization.invalidatedTokens, status == 401 ? ["initial-token"] : [], context)
                }
            }
        }
    }

    func testSolanaConfirmationPolicyFailuresPreserveSubmittedSignature() async throws {
        for policy in ResponsePolicyCase.allCases {
            for status in [200, 401] {
                let authorization = NativeClientAuthorization()
                let session = makeSession { request, _ in
                    if request.rpcMethod == "sendTransaction" {
                        return .init(chunks: [Self.success("known-signature")])
                    }
                    return policy.plan(status: status)
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(
                    broadcastRequest(.solana, confirmation: .confirmed)
                )
                guard case .confirmationFailed(let transactionID, .solana(let failure)) = result,
                      case .confirmationFailed(let signature, _, _) = failure else {
                    XCTFail("Expected confirmation failure for \(policy), HTTP \(status); got \(result)")
                    continue
                }
                XCTAssertEqual(transactionID, "known-signature")
                XCTAssertEqual(signature, "known-signature")
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
                XCTAssertTrue(NativeClientURLProtocol.requests.allSatisfy { $0.url == solanaEndpoint.url && $0.method == "POST" })
                XCTAssertEqual(authorization.authorizationCount, 2)
                XCTAssertEqual(authorization.replacementCount, 0)
                XCTAssertEqual(authorization.invalidatedTokens, status == 401 ? ["initial-token"] : [])
            }
        }
    }

    func testEthereumReadStillRecoversFromValidUnauthorizedResponseOnce() async throws {
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, index in
            index == 0 ? .init(status: 401, chunks: [Self.unauthorized]) : .init(chunks: [Self.success("0x1")])
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = EthereumRPC(urlSession: session, authorizationProvider: authorization, waitForRetry: {})
        let result = try await client.fetchChainID(endpoint: ethereumEndpoint)
        XCTAssertEqual(result, "0x1")
        assertAuthorizedReplay(method: "eth_chainId", url: ethereumEndpoint.url, authorization: authorization)
    }

    func testSolanaSendStillRecoversFromValidUnauthorizedResponseOnce() async throws {
        for (code, message) in [(401, "unauthorized"), (-32_600, "Must be authenticated!")] {
            let unauthorized = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
            ])
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, index in
                index == 0 ? .init(status: 401, chunks: [unauthorized]) : .init(chunks: [Self.success("known-signature")])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
            XCTAssertEqual(result, .accepted("known-signature"))
            assertAuthorizedReplay(method: "sendTransaction", url: solanaEndpoint.url, authorization: authorization)
        }
    }

    func testEthereumSubmissionStillDoesNotReplayValidUnauthorizedResponse() async throws {
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, _ in .init(status: 401, chunks: [Self.unauthorized]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.ethereum))
        guard case .submissionUnknown(.ethereum(.rpc(.serverError(let code, _, _)))) = result else {
            XCTFail("Expected unknown submission without an authorization replay; got \(result)")
            return
        }
        XCTAssertEqual(code, 401)
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["eth_sendRawTransaction"])
        XCTAssertEqual(authorization.authorizationCount, 1)
        XCTAssertEqual(authorization.replacementCount, 0)
        XCTAssertEqual(authorization.invalidatedTokens, ["initial-token"])
    }

    func testSolanaVerifiedAuthorizationRejectionsRemainDefinitive() async throws {
        for (code, message) in [(401, "unauthorized"), (-32_600, "Must be authenticated!")] {
            for replacementFails in [false, true] {
                let body = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message],
                ])
                let authorization = NativeClientAuthorization(replacementFails: replacementFails)
                let session = makeSession { _, _ in .init(status: 401, chunks: [body]) }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
                XCTAssertEqual(result, .rejected(.solana(.authorizationRejected(message: message, code: code))))
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod),
                               Array(repeating: "sendTransaction", count: replacementFails ? 1 : 2))
                XCTAssertEqual(authorization.replacementCount, 1)
                XCTAssertEqual(authorization.invalidatedTokens, replacementFails ? [] : ["replacement-token"])
            }
        }
    }

    func testSolanaRPC401WithoutHTTPRejectionRemainsUncertain() async throws {
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, _ in .init(chunks: [Self.unauthorized]) }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
        XCTAssertEqual(result, .submissionUnknown(.solana(.rpcError(message: "unauthorized", code: 401))))
        XCTAssertEqual(NativeClientURLProtocol.requests.count, 1)
        XCTAssertEqual(authorization.replacementCount, 0)
    }

    func testSolanaAuthorizationRecoveryDoesNotHideAnAmbiguousRetry() async throws {
        for malformed in [false, true] {
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, index in
                if index == 0 { return .init(status: 401, chunks: [Self.unauthorized]) }
                return malformed ? .init(status: 401, chunks: [Data("{".utf8)]) : .init(chunks: [Self.unauthorized])
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(.solana))
            let failure: Solana.SendTransactionError = malformed ? .unknown : .rpcError(message: "unauthorized", code: 401)
            XCTAssertEqual(result, .submissionUnknown(.solana(failure)))
            XCTAssertEqual(NativeClientURLProtocol.requests.count, 2)
            XCTAssertEqual(authorization.replacementCount, 1)
        }
    }

    func testSolanaKeylessSubmissionUsesVerifiedHTTPAuthorizationStatus() async throws {
        let oversizedMessage = String(repeating: "a", count: 300_000)
        let oversizedResponse = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "error": ["code": 401, "message": oversizedMessage],
        ])
        let invalidRequest = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Must be authenticated!"}}"#.utf8)
        let wrongID = Data(#"{"jsonrpc":"2.0","id":2,"error":{"code":401,"message":"unauthorized"}}"#.utf8)
        let cases: [(Int, Data, BroadcastResult)] = [
            (401, Self.unauthorized, .rejected(.solana(.authorizationRejected(message: "unauthorized", code: 401)))),
            (401, invalidRequest, .rejected(.solana(.authorizationRejected(message: "Must be authenticated!", code: -32_600)))),
            (401, oversizedResponse, .rejected(.solana(.authorizationRejected(message: oversizedMessage, code: 401)))),
            (200, Self.unauthorized, .submissionUnknown(.solana(.rpcError(message: "unauthorized", code: 401)))),
            (401, Data("{".utf8), .submissionUnknown(.solana(.unknown))),
            (401, wrongID, .submissionUnknown(.solana(.unknown))),
            (401, Self.success(NativeChain.solana.transactionID), .accepted(NativeChain.solana.transactionID)),
        ]
        for (status, body, expected) in cases {
            let authorization = NativeClientAuthorization()
            let session = makeSession { _, _ in .init(status: status, chunks: [body]) }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let result = await broadcaster(session, authorization: authorization).broadcast(keylessSolanaRequest())
            XCTAssertEqual(result, expected)
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
            XCTAssertTrue(NativeClientURLProtocol.requests.allSatisfy { $0.url == keylessSolanaEndpoint.url && $0.authorization == nil })
            XCTAssertEqual(authorization.authorizationCount, 0)
            XCTAssertEqual(authorization.replacementCount, 0)
            XCTAssertTrue(authorization.invalidatedTokens.isEmpty)
        }
    }

    func testSolanaKeylessTimedOutTransferKeepsSubmissionUnknown() async throws {
        let started = expectation(description: "Started keyless submission")
        let authorization = NativeClientAuthorization()
        let session = makeSession { _, _ in
            .init(status: 401, chunks: [], finishes: false, started: { started.fulfill() })
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: authorization)
        let request = keylessSolanaRequest()
        let pending = Task { await client.broadcast(request) }
        await fulfillment(of: [started], timeout: 2)
        let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        let task = try XCTUnwrap(tasks.first as? URLSessionDataTask)
        let delegate = try XCTUnwrap(task.delegate as? any URLSessionDataDelegate)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: keylessSolanaEndpoint.url, statusCode: 401, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Content-Length": String(Self.unauthorized.count + 1)]
        ))
        let headers = expectation(description: "Delivered keyless rejection headers")
        delegate.urlSession?(session, dataTask: task, didReceive: response) { disposition in
            XCTAssertEqual(disposition, .allow)
            headers.fulfill()
        }
        await fulfillment(of: [headers], timeout: 2)
        delegate.urlSession?(session, dataTask: task, didReceive: Self.unauthorized)
        delegate.urlSession?(session, task: task, didCompleteWithError: URLError(.timedOut))
        let result = await pending.value
        XCTAssertEqual(result, .submissionUnknown(.solana(.unknown)))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction"])
        XCTAssertEqual(authorization.authorizationCount, 0)
        XCTAssertEqual(authorization.replacementCount, 0)
    }

    func testSolanaKeylessConfirmation401KeepsSubmittedSignature() async throws {
        let authorization = NativeClientAuthorization()
        let clock = MetadataTestClock()
        let session = makeSession { request, _ in
            request.rpcMethod == "sendTransaction"
                ? .init(chunks: [Self.success(NativeChain.solana.transactionID)])
                : .init(status: 401, chunks: [Self.unauthorized])
        }
        defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
        let client = broadcaster(session, authorization: authorization, timing: clock.solanaTiming { _ in
            clock.advance(by: .seconds(45))
        })
        let result = await client.broadcast(keylessSolanaRequest(confirmation: .confirmed))
        XCTAssertEqual(result, .confirmationFailed(
            transactionID: NativeChain.solana.transactionID,
            failure: .solana(.confirmationFailed(signature: NativeChain.solana.transactionID, message: "unauthorized", code: 401))
        ))
        XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
        XCTAssertEqual(authorization.authorizationCount, 0)
        XCTAssertEqual(authorization.replacementCount, 0)
    }

    func testSolanaConfirmationRetainsLastRPCErrorWhenNextReadStalls() async {
        for receivedPendingStatus in [false, true] {
            let clock = MetadataTestClock()
            let start = clock.timing.now()
            let signature = NativeChain.solana.transactionID
            let stalledIndex = receivedPendingStatus ? 3 : 2
            let session = makeSession { _, index in
                switch index {
                case 0: return .init(chunks: [Self.success(signature)])
                case 1: return .init(status: 401, chunks: [Self.unauthorized])
                case 2 where receivedPendingStatus:
                    return .init(chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[null]}}"#.utf8)])
                default: return .init(chunks: [], finishes: false)
                }
            }
            defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
            let client = broadcaster(session, authorization: NativeClientAuthorization(), timing: clock.timing)
            let request = keylessSolanaRequest(confirmation: .confirmed)
            var result: BroadcastResult?
            let pending = Task { result = await client.broadcast(request) }
            defer { pending.cancel() }

            guard await expectEventually({ clock.deadlines.contains(start + .milliseconds(500)) }) else { return }
            clock.advance(by: .milliseconds(500))
            if receivedPendingStatus {
                guard await expectEventually({ clock.deadlines.contains(start + .milliseconds(1250)) }) else { return }
                clock.advance(by: .milliseconds(750))
            }
            guard await expectEventually({ NativeClientURLProtocol.requests.count == stalledIndex + 1 }) else { return }
            clock.advance(by: (start + .seconds(45)) - clock.timing.now())
            guard await expectEventually({ result != nil }) else { return }
            let failure: Solana.SendTransactionError = receivedPendingStatus
                ? .confirmationTimedOut(signature: signature)
                : .confirmationFailed(signature: signature, message: "unauthorized", code: 401)
            XCTAssertEqual(result, .confirmationFailed(transactionID: signature, failure: .solana(failure)))
            XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod),
                ["sendTransaction"] + Array(repeating: "getSignatureStatuses", count: stalledIndex))
        }
    }

    func testEthereumReadRejectsEveryRedirectWithoutRetrying() async throws {
        for status in Self.redirectStatuses {
            for sameOrigin in [true, false] {
                let source = ethereumEndpoint.url
                let target = redirectTarget(source, sameOrigin: sameOrigin)
                let authorization = NativeClientAuthorization()
                let retries = NativeClientCounter()
                let session = makeSession { request, _ in
                    .init(status: request.url == source ? status : 200,
                          chunks: [Self.success("0x1")], redirect: request.url == source ? target : nil)
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let client = EthereumRPC(urlSession: session, authorizationProvider: authorization, waitForRetry: {
                    retries.increment()
                })
                do {
                    _ = try await client.fetchChainID(endpoint: ethereumEndpoint)
                    XCTFail("Expected HTTP \(status) redirect rejection")
                } catch {}
                assertNoRedirectDispatch(source: source, target: target, method: "eth_chainId", authorization: authorization)
                XCTAssertEqual(retries.value, 0)
            }
        }
    }

    func testBroadcastRejectsEveryRedirectWithoutTargetDispatchOrResubmission() async throws {
        for chain in NativeChain.allCases {
            for status in Self.redirectStatuses {
                for sameOrigin in [true, false] {
                    let source = endpointURL(chain)
                    let target = redirectTarget(source, sameOrigin: sameOrigin)
                    let authorization = NativeClientAuthorization()
                    let session = makeSession { request, _ in
                        .init(status: request.url == source ? status : 200,
                              chunks: [Self.success(chain.transactionID)], redirect: request.url == source ? target : nil)
                    }
                    defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                    let result = await broadcaster(session, authorization: authorization).broadcast(broadcastRequest(chain))
                    guard case .submissionUnknown = result else {
                        XCTFail("Expected uncertain \(chain) submission for HTTP \(status); got \(result)")
                        continue
                    }
                    assertNoRedirectDispatch(source: source, target: target, method: chain.sendMethod, authorization: authorization)
                }
            }
        }
    }

    func testSolanaConfirmationRedirectsPreserveSignatureWithoutAnotherPoll() async throws {
        for status in Self.redirectStatuses {
            for sameOrigin in [true, false] {
                let source = solanaEndpoint.url
                let target = redirectTarget(source, sameOrigin: sameOrigin)
                let authorization = NativeClientAuthorization()
                let session = makeSession { request, _ in
                    if request.rpcMethod == "sendTransaction" {
                        return .init(chunks: [Self.success("known-signature")])
                    }
                    return .init(status: request.url == source ? status : 200,
                                 chunks: [Data(#"{"jsonrpc":"2.0","id":1,"result":{"value":[{"confirmationStatus":"finalized","err":null}]}}"#.utf8)],
                                 redirect: request.url == source ? target : nil)
                }
                defer { session.invalidateAndCancel(); NativeClientURLProtocol.reset() }
                let result = await broadcaster(session, authorization: authorization).broadcast(
                    broadcastRequest(.solana, confirmation: .confirmed)
                )
                guard case .confirmationFailed(let transactionID, .solana(let failure)) = result,
                      case .confirmationFailed(let signature, _, _) = failure else {
                    XCTFail("Expected confirmation failure for HTTP \(status); got \(result)")
                    continue
                }
                XCTAssertEqual(transactionID, "known-signature")
                XCTAssertEqual(signature, "known-signature")
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.rpcMethod), ["sendTransaction", "getSignatureStatuses"])
                XCTAssertEqual(NativeClientURLProtocol.requests.map(\.url), [source, source])
                XCTAssertEqual(authorization.authorizationCount, 2)
                XCTAssertEqual(authorization.replacementCount, 0)
            }
        }
    }

    private static let redirectStatuses = [301, 302, 303, 307, 308]
    private nonisolated static let unauthorized = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":401,"message":"unauthorized"}}"#.utf8)
    private nonisolated static let alreadyProcessedPreflightFailure = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32002,"message":"Transaction simulation failed","data":{"err":"AlreadyProcessed"}}}"#.utf8)

    private nonisolated static func success(_ result: String) -> Data {
        Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"\(result)\"}".utf8)
    }

    private var ethereumEndpoint: EthereumRPCEndpoint {
        .catalog(URL(string: "https://eth-mainnet.g.alchemy.com/v2")!, alchemyNetwork: "eth-mainnet")
    }

    private var ethereumNetwork: EthereumNetwork {
        .init(chainId: 1, name: "Ethereum", symbol: "ETH", nativeCurrencyDecimals: 18, rpcEndpoint: ethereumEndpoint,
              isTestnet: false, mightShowPrice: true, explorer: nil)
    }

    private var solanaEndpoint: SolanaRPCEndpoint {
        .init(url: URL(string: "https://solana-mainnet.g.alchemy.com/v2")!, allowsAlchemyAuthorization: true)
    }

    private var keylessSolanaEndpoint: SolanaRPCEndpoint {
        .init(url: URL(string: "https://api.testnet.solana.com")!, allowsAlchemyAuthorization: false)
    }

    private func keylessSolanaRequest(confirmation: Solana.Commitment? = nil) -> BroadcastRequest {
        .solana(signedTransaction: "AQID", expectedSignature: NativeChain.solana.transactionID, cluster: .testnet,
                endpoint: keylessSolanaEndpoint, options: .init(confirmationCommitment: confirmation))
    }

    private func endpointURL(_ chain: NativeChain) -> URL {
        chain == .ethereum ? ethereumEndpoint.url : solanaEndpoint.url
    }

    private func redirectTarget(_ source: URL, sameOrigin: Bool) -> URL {
        sameOrigin ? source.appendingPathComponent("redirected") : URL(string: "https://untrusted.example/rpc")!
    }

    private func broadcastRequest(_ chain: NativeChain, confirmation: Solana.Commitment? = nil) -> BroadcastRequest {
        switch chain {
        case .ethereum:
            .ethereum(signedTransaction: "0x0102", expectedHash: chain.transactionID,
                      network: .init(network: ethereumNetwork, source: .alchemy))
        case .solana:
            .solana(signedTransaction: "AQID", expectedSignature: chain.transactionID, cluster: .mainnetBeta,
                    endpoint: solanaEndpoint, options: .init(confirmationCommitment: confirmation))
        }
    }

    private func broadcaster(
        _ session: URLSession,
        authorization: NativeClientAuthorization,
        timing: HTTPResponseTiming = MetadataTestClock().solanaTiming { _ in throw UnexpectedNativeClientPoll() }
    ) -> SignedBroadcastClient {
        SignedBroadcastClient(
            ethereum: EthereumBroadcastClient(rpc: EthereumSubmissionRPC(urlSession: session, authorizationProvider: authorization)),
            solana: SolanaRPCClient(urlSession: session, authorizationProvider: authorization,
                                   timing: timing,
                                   messages: .init(failedToSend: "Failed to send", blockhashNotFound: "Blockhash not found"))
        )
    }

    private func makeSession(_ handler: @escaping NativeClientURLProtocol.Handler) -> URLSession {
        NativeClientURLProtocol.configure(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeClientURLProtocol.self]
        configuration.timeoutIntervalForRequest = 3
        return URLSession(configuration: configuration)
    }

    private func waitForUnauthorizedHeaders(in session: URLSession, method: String) async -> Bool {
        guard await expectEventually({ NativeClientURLProtocol.requests.last?.rpcMethod == method }) else { return false }
        let transfers = Mutex([HTTPResponseTransfer]())
        session.getAllTasks { tasks in
            transfers.withLock { $0 = tasks.compactMap { $0.delegate as? HTTPResponseTransfer } }
        }
        return await expectEventually({ transfers.withLock { $0.contains(where: \.receivedUnauthorized) } })
    }

    private func assertAuthorizedReplay(method: String, url: URL, authorization: NativeClientAuthorization,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let requests = NativeClientURLProtocol.requests
        XCTAssertEqual(requests.count, 2, file: file, line: line)
        XCTAssertEqual(requests.map(\.rpcMethod), [method, method], file: file, line: line)
        XCTAssertEqual(requests.map(\.method), ["POST", "POST"], file: file, line: line)
        XCTAssertEqual(requests.map(\.url), [url, url], file: file, line: line)
        XCTAssertEqual(requests.map(\.authorization), ["Bearer initial-token", "Bearer replacement-token"], file: file, line: line)
        if requests.count == 2 { XCTAssertEqual(requests[0].body, requests[1].body, file: file, line: line) }
        XCTAssertEqual(authorization.authorizationCount, 1, file: file, line: line)
        XCTAssertEqual(authorization.replacementCount, 1, file: file, line: line)
    }

    private func assertNoRedirectDispatch(source: URL, target: URL, method: String, authorization: NativeClientAuthorization,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let requests = NativeClientURLProtocol.requests
        XCTAssertEqual(requests.map(\.url), [source], file: file, line: line)
        XCTAssertFalse(requests.contains { $0.url == target }, file: file, line: line)
        XCTAssertEqual(requests.map(\.rpcMethod), [method], file: file, line: line)
        XCTAssertEqual(requests.map(\.method), ["POST"], file: file, line: line)
        XCTAssertEqual(authorization.authorizationCount, 1, file: file, line: line)
        XCTAssertEqual(authorization.replacementCount, 0, file: file, line: line)
    }
}

private struct UnexpectedNativeClientPoll: Error {}

private extension MetadataTestClock {
    var timingWithLateTimer: HTTPResponseTiming {
        let clock = timing
        return HTTPResponseTiming(now: clock.now, sleepUntil: { try await clock.sleepUntil($0 + .seconds(1)) })
    }
}

private final class NativeClientCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
}

private enum NativeChain: CaseIterable, Sendable {
    case ethereum, solana

    var sendMethod: String { self == .ethereum ? "eth_sendRawTransaction" : "sendTransaction" }
    var transactionID: String { self == .ethereum ? "0x" + String(repeating: "ab", count: 32) : "known-signature" }
}

private enum ResponsePolicyCase: CaseIterable, Sendable {
    case declaredBytes, streamedBytes, depth, tokens

    func plan(status: Int) -> NativeClientURLProtocol.Plan {
        let limits = NativeRPCResponseLimits.live
        switch self {
        case .declaredBytes:
            return .init(status: status, headers: ["Content-Length": String(limits.maximumResponseBytes + 1)], chunks: [], finishes: false)
        case .streamedBytes:
            let prefix = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":401,"message":""#.utf8)
            let body = Data(repeating: 0x61, count: limits.maximumResponseBytes)
            return .init(status: status, chunks: [prefix, body, Data(#""}}"#.utf8)])
        case .depth:
            let nested = String(repeating: "[", count: limits.maximumJSONDepth) + "0" + String(repeating: "]", count: limits.maximumJSONDepth)
            return .init(status: status, chunks: [Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":401,\"message\":\"unauthorized\",\"data\":\(nested)}}".utf8)])
        case .tokens:
            let array = "[" + String(repeating: "0,", count: limits.maximumJSONTokens) + "0]"
            return .init(status: status, chunks: [Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":401,\"message\":\"unauthorized\",\"data\":\(array)}}".utf8)])
        }
    }
}

private final class NativeClientAuthorization: AlchemyAuthorizationProviding {
    private struct State {
        var authorizations = 0
        var replacements = 0
        var invalidatedTokens = [String]()
    }
    private let state = Mutex(State())
    private let replacementFails: Bool
    private let onReplace: @Sendable () -> Void
    private let onInvalidate: @Sendable () -> Void

    init(replacementFails: Bool = false, onReplace: @escaping @Sendable () -> Void = {},
         onInvalidate: @escaping @Sendable () -> Void = {}) {
        self.replacementFails = replacementFails
        self.onReplace = onReplace
        self.onInvalidate = onInvalidate
    }

    var authorizationCount: Int { state.withLock { $0.authorizations } }
    var replacementCount: Int { state.withLock { $0.replacements } }
    var invalidatedTokens: [String] { state.withLock { $0.invalidatedTokens } }

    func authorization(for url: URL) async throws -> AlchemyAuthorization? {
        state.withLock { $0.authorizations += 1 }
        return .init(token: "initial-token")
    }

    func replacementAuthorization(afterUnauthorized rejected: AlchemyAuthorization, for url: URL) async throws -> AlchemyAuthorization? {
        state.withLock { $0.replacements += 1 }
        onReplace()
        if replacementFails { throw URLError(.userAuthenticationRequired) }
        return .init(token: "replacement-token")
    }

    func invalidateAuthorization(afterUnauthorized rejected: AlchemyAuthorization, for url: URL) async {
        state.withLock { $0.invalidatedTokens.append(rejected.token) }
        onInvalidate()
    }
}

private final class NativeClientURLProtocol: URLProtocol {
    struct Request: Sendable {
        let url: URL
        let method: String?
        let rpcMethod: String?
        let body: Data
        let authorization: String?

        init(_ request: URLRequest) throws {
            guard let url = request.url else { throw URLError(.badURL) }
            self.url = url
            method = request.httpMethod
            authorization = request.value(forHTTPHeaderField: "Authorization")
            if let data = request.httpBody { body = data }
            else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                body = data
            } else { body = Data() }
            rpcMethod = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
        }
    }

    struct Plan: Sendable {
        var status = 200
        var headers = [String: String]()
        var chunks: [Data]
        var finishes = true
        var redirect: URL?
        var started: @Sendable () -> Void = {}
    }

    typealias Handler = @Sendable (Request, Int) -> Plan
    private struct Registry {
        var handler: Handler?
        var requests = [Request]()
    }
    private static let registry = Mutex(Registry())
    private let stopped = Mutex(false)

    static var requests: [Request] { registry.withLock { $0.requests } }
    static func configure(_ handler: @escaping Handler) { registry.withLock { $0 = Registry(handler: handler) } }
    static func reset() { registry.withLock { $0 = Registry() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let recorded = try Request(request)
            let (handler, index) = Self.registry.withLock { registry in
                let index = registry.requests.count
                registry.requests.append(recorded)
                return (registry.handler, index)
            }
            guard let plan = handler?(recorded, index) else { throw URLError(.badServerResponse) }
            var headers = plan.headers
            headers["Content-Type"] = "application/json"
            if let redirect = plan.redirect { headers["Location"] = redirect.absoluteString }
            guard let response = HTTPURLResponse(url: recorded.url, statusCode: plan.status, httpVersion: "HTTP/1.1", headerFields: headers) else {
                throw URLError(.badServerResponse)
            }
            if let redirect = plan.redirect {
                var redirectedRequest = request
                redirectedRequest.url = redirect
                client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in plan.chunks {
                guard !stopped.withLock({ $0 }) else { return }
                client?.urlProtocol(self, didLoad: chunk)
            }
            plan.started()
            if plan.finishes { client?.urlProtocolDidFinishLoading(self) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() { stopped.withLock { $0 = true } }
}

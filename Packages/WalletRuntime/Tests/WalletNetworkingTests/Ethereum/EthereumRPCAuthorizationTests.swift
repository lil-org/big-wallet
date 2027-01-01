import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumRPCAuthorizationTests: EthereumNetworkingTestCase {
    func testEthereumRPCRawSendRejectsInvalidEnvelopesWithoutReplay() async throws {
        let bodies = [
            #"{"id":1,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"1.0","id":1,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":2,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":"1","result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":true,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":1.0000000000000001,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":1.0000000000000001,"error":{"code":401,"message":"unauthorized"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":401.00000000000001,"message":"unauthorized"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":-32601.000000000001,"message":"failed"}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted","error":null}"#,
            #"{"jsonrpc":"2.0","id":1,"result":null}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"message":"Missing code"}}"#,
        ]
        for statusCode in [200, 401] {
            for body in bodies {
                let requestCount = LockedCounter()
                let session = makeRPCSession()
                let authorization = EthereumAuthorizationProviderStub(
                    token: "current-token", replacementToken: "unused-token"
                )
                defer {
                    GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
                    session.invalidateAndCancel()
                }
                GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
                    _ = requestCount.increment()
                    return (try Self.httpResponse(for: request, statusCode: statusCode), Data(body.utf8))
                }

                let result = await asyncResult {
                    try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: authorization)
                        .sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
                }
                switch result {
                case .success(let hash):
                    XCTFail("Accepted invalid HTTP \(statusCode) reply: \(body), hash: \(hash)")
                case .failure(let error):
                    XCTAssertEqual(error as? EthereumRPCError, .unknown, body)
                }
                XCTAssertEqual(requestCount.value, 1, body)
                XCTAssertEqual(authorization.authorizationCallCount, 1, body)
                XCTAssertEqual(authorization.replacementCallCount, 0, body)
                XCTAssertEqual(authorization.invalidatedTokens, statusCode == 401 ? ["current-token"] : [], body)
            }
        }
    }

    func testEthereumRPCRetriesTransientAuthorizationAcquisitionFailure()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after authorization recovery"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .failure(StubError.expected),
                    .success("fresh-token"),
                ]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer fresh-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
    }

    func testEthereumRPCBoundsRepeatedAuthorizationAcquisitionFailures()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "bounded authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: Array(
                    repeating: Result<String?, Error>.failure(
                        StubError.expected
                    ),
                    count: 5
                )
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 0)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 5)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
    }

    func testEthereumRPCRetriesReadAfterReplacementAuthorizationFailure()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after replacement recovery"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .success("rejected-token"),
                    .success("fresh-token"),
                ],
                replacements: [.failure(StubError.expected)]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                attempt == 1
                    ? "Bearer rejected-token"
                    : "Bearer fresh-token"
            )
            if attempt == 1 {
                return (
                    try Self.httpResponse(for: request, statusCode: 401),
                    Data(#"{"error":"unauthorized"}"#.utf8)
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 2)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 1)
    }

    func testEthereumRPCSecond401IsTerminalAfterThrownReplacementFailure()
        async throws
    {
        try await assertSecond401IsTerminalAfterReplacementRecoveryFailure(
            .failure(StubError.expected)
        )
    }

    func testEthereumRPCSecond401IsTerminalAfterMissingReplacement()
        async throws
    {
        try await assertSecond401IsTerminalAfterReplacementRecoveryFailure(
            .success(nil)
        )
    }

    func testEthereumRPCCancelledNilReplacementAtRetryLimitRemainsCancellation() async throws {
        let requestCount = LockedCounter()
        let replacementStarted = expectation(description: "Final unauthorized replacement started")
        let gate = TestGate<Void>()
        func releaseReplacement() { gate.resolve(()) }
        let provider = SequencedEthereumAuthorizationProviderStub(
            authorizations: Array(repeating: .success("rejected-token"), count: 5),
            replacements: [.success(nil)],
            replacementPause: {
                replacementStarted.fulfill()
                await gate.wait()
            }
        )
        let session = makeRPCSession()
        defer {
            releaseReplacement()
            session.invalidateAndCancel()
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
        }
        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: attempt < 5 ? 503 : 401),
                Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"unavailable"}}"#.utf8)
            )
        }
        let endpoint = alchemyEndpoint
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: provider, waitForRetry: {})
        let task = Task { try await rpc.fetchGasPrice(endpoint: endpoint) }
        defer { task.cancel() }
        await fulfillment(of: [replacementStarted], timeout: 5)
        task.cancel()
        releaseReplacement()
        switch await task.result {
        case .success:
            XCTFail("Canceled replacement must not succeed")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Unexpected retry-limit error: \(error)")
        }
        XCTAssertEqual(requestCount.value, 5)
        XCTAssertEqual(provider.authorizationCallCount, 5)
        XCTAssertEqual(provider.replacementCallCount, 1)
        XCTAssertEqual(provider.invalidationCallCount, 0)
    }

    func testEthereumRPCInitialAuthorizationFailureDoesNotConsume401Recovery()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after both recovery stages"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .failure(StubError.expected),
                    .success("rejected-token"),
                ],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                attempt == 1
                    ? "Bearer rejected-token"
                    : "Bearer replacement-token"
            )
            if attempt == 1 {
                return (
                    try Self.httpResponse(for: request, statusCode: 401),
                    Data(#"{"error":"unauthorized"}"#.utf8)
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 2)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 1)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    func testEthereumRPCDoesNotSubmitWhenRawSendAuthorizationFails() async {
        let session = makeRPCSession()
        let unexpectedRequest = expectation(description: "raw transaction was not submitted")
        unexpectedRequest.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            unexpectedRequest.fulfill()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0xtransaction"}"#.utf8)
            )
        }

        let failures: [Result<String?, Error>] = [.failure(StubError.expected), .success(nil)]
        for failure in failures {
            let provider = SequencedEthereumAuthorizationProviderStub(authorizations: [failure])
            let client = EthereumSubmissionRPC(urlSession: session, authorizationProvider: provider)
            do {
                _ = try await client.sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
                XCTFail("Expected authorization failure")
            } catch {
                XCTAssertEqual(error as? EthereumRPCError, .notSubmitted)
            }
            XCTAssertEqual(provider.authorizationCallCount, 1)
            XCTAssertEqual(provider.replacementCallCount, 0)
        }
        await fulfillment(of: [unexpectedRequest], timeout: 1)
    }

    func testEthereumRPCClassifiesInvalidEndpointAsNotSubmitted() async {
        let completionReceived = expectation(
            description: "Invalid endpoint rejected before submission"
        )
        let invalidEndpoint = endpoint("rpc.example")
        XCTAssertNil(invalidEndpoint.url.scheme)

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(authorizationProvider: RejectingRPCAuth()).sendRawTransaction(endpoint: invalidEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(error as? EthereumRPCError, .notSubmitted)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 1)
    }

    func testEthereumRPCReturnsParsedRawSendResultFrom401WithoutReplay()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "accepted raw transaction result returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("unused-replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted"}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTAssertEqual(hash, "0xaccepted")
            case .failure(let error):
                XCTFail("Unexpected raw-send failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["rejected-token"]
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL]
        )
    }

    func testEthereumRPCNeverReplaysRawSendAfter401()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "raw transaction authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"FeeTooLow","data":null}}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(
                    error as? EthereumRPCError,
                    .serverError(
                        -32_000,
                        "FeeTooLow",
                        dataJSON: "null"
                    )
                )
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCNeverReplaysRawSendWhen401AlsoHasTransferError()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "HTTP 401 took precedence over transfer error"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setResponseErrorHandler(
            for: alchemyRPCURL
        ) { response in
            response.statusCode == 401
                ? URLError(.networkConnectionLost)
                : nil
        }
        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(error as? EthereumRPCError, .unknown)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCInvalidatesFirstRejectedRawSendAuthorizationWithoutReplay()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "persistent authorization failure returned"
        )
        completionReceived.assertForOverFulfill = true
        let authorizationProvider = EthereumAuthorizationProviderStub(
            token: "rejected-token",
            replacementToken: "replacement-token"
        )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(attempt, 1)
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                guard case .unknown = error as? EthereumRPCError else {
                    XCTFail("Unexpected failure: \(error)")
                    completionReceived.fulfill()
                    return
                }
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["rejected-token"]
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL]
        )
    }

    func testEthereumRPCDoesNotRequestReplacementAuthorizationForRawSend()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "replacement authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.failure(StubError.expected)]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            _ = try Self.bodyData(from: request)
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCDoesNotRefreshAuthorizationAfter403() async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "forbidden response returned")
        completionReceived.assertForOverFulfill = true
        let authorizationProvider = EthereumAuthorizationProviderStub(
            token: "current-token",
            replacementToken: "unused-token"
        )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer current-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 403),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"error":{"code":403,"message":"forbidden"}}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    func testEthereumRPCNeverAttachesAuthorizationToCustomOrKeyedURLs() async throws {
        let urls = [
            "https://rpc.example/custom",
            alchemyRPCURL,
            "https://eth-mainnet.g.alchemy.com/v2/embedded-key",
        ]
        let session = makeRPCSession()
        let authorizationProvider = EthereumAuthorizationProviderStub(token: "alchemy-only-token")
        defer {
            for url in urls {
                GasServiceURLProtocol.removeRequestHandler(for: url)
            }
            session.invalidateAndCancel()
        }

        for url in urls {
            let completionReceived = expectation(description: "request completed for \(url)")
            GasServiceURLProtocol.setRequestHandler(for: url) { request in
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (
                    try Self.httpResponse(for: request, statusCode: 200),
                    Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
                )
            }

            Task { @MainActor in
                let result = await asyncResult {
                    try await EthereumRPC(
                        urlSession: session,
                        authorizationProvider: authorizationProvider
                    ).fetchGasPrice(endpoint: endpoint(url))
                }
                if case .failure(let error) = result {
                    XCTFail("Unexpected failure: \(error)")
                }
                completionReceived.fulfill()
            }
            await fulfillment(of: [completionReceived], timeout: 2)
        }

        XCTAssertEqual(authorizationProvider.authorizationCallCount, 0)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    private func assertSecond401IsTerminalAfterReplacementRecoveryFailure(
        _ firstReplacement: Result<String?, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "second unauthorized response returned"
        )
        completionReceived.assertForOverFulfill = true
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .success("rejected-token"),
                    .success("newer-token"),
                ],
                replacements: [
                    firstReplacement,
                    .success("unexpected-third-token"),
                ]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            let expectedAuthorization: String
            switch attempt {
            case 1:
                expectedAuthorization = "Bearer rejected-token"
            case 2:
                expectedAuthorization = "Bearer newer-token"
            default:
                expectedAuthorization = "Bearer unexpected-third-token"
            }
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                expectedAuthorization,
                file: file,
                line: line
            )
            guard attempt <= 2 else {
                return (
                    try Self.httpResponse(for: request, statusCode: 200),
                    Data(
                        #"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8
                    )
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTFail(
                    "Unexpected gas price: \(gasPrice)",
                    file: file,
                    line: line
                )
            case .failure(let error):
                guard case .unknown = error as? EthereumRPCError else {
                    XCTFail(
                        "Unexpected failure: \(error)",
                        file: file,
                        line: line
                    )
                    completionReceived.fulfill()
                    return
                }
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 2, file: file, line: line)
        XCTAssertEqual(
            authorizationProvider.authorizationCallCount,
            2,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.replacementCallCount,
            1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidationCallCount,
            1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["newer-token"],
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL],
            file: file,
            line: line
        )
    }
}

private final class EthereumAuthorizationProviderStub: WalletNetworking.AlchemyAuthorizationProviding {
    private struct State: Sendable {
        var authorizationCallCount = 0
        var replacementCallCount = 0
        var invalidatedTokens = [String]()
        var invalidationURLs = [URL]()
    }
    private let state = Mutex(State())
    private let token: String?
    private let replacementToken: String?

    init(token: String? = nil, replacementToken: String? = nil) {
        self.token = token
        self.replacementToken = replacementToken
    }

    var authorizationCallCount: Int { state.withLock { $0.authorizationCallCount } }
    var replacementCallCount: Int { state.withLock { $0.replacementCallCount } }
    var invalidationCallCount: Int { state.withLock { $0.invalidatedTokens.count } }
    var invalidatedTokens: [String] { state.withLock { $0.invalidatedTokens } }
    var invalidationURLs: [URL] { state.withLock { $0.invalidationURLs } }

    func authorization(for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        state.withLock { $0.authorizationCallCount += 1 }
        guard WalletNetworking.AlchemyJWTProvider.isAlchemyRPCURL(url) else { return nil }
        return token.map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func replacementAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        state.withLock { $0.replacementCallCount += 1 }
        guard WalletNetworking.AlchemyJWTProvider.isAlchemyRPCURL(url) else { return nil }
        return replacementToken.map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func invalidateAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async {
        state.withLock { state in
            state.invalidatedTokens.append(rejected.token)
            state.invalidationURLs.append(url)
        }
    }
}

private final class SequencedEthereumAuthorizationProviderStub: WalletNetworking.AlchemyAuthorizationProviding {
    private struct State: Sendable {
        var authorizationResults: [Result<String?, Error>]
        var replacementResults: [Result<String?, Error>]
        var authorizationCallCount = 0
        var replacementCallCount = 0
        var invalidatedTokens = [String]()
        var invalidationURLs = [URL]()
    }
    private let state: Mutex<State>
    private let replacementPause: @Sendable () async -> Void

    init(
        authorizations: [Result<String?, Error>],
        replacements: [Result<String?, Error>] = [],
        replacementPause: @escaping @Sendable () async -> Void = {}
    ) {
        state = Mutex(State(authorizationResults: authorizations, replacementResults: replacements))
        self.replacementPause = replacementPause
    }

    var authorizationCallCount: Int { state.withLock { $0.authorizationCallCount } }
    var replacementCallCount: Int { state.withLock { $0.replacementCallCount } }
    var invalidationCallCount: Int { state.withLock { $0.invalidatedTokens.count } }
    var invalidatedTokens: [String] { state.withLock { $0.invalidatedTokens } }
    var invalidationURLs: [URL] { state.withLock { $0.invalidationURLs } }

    func authorization(for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        let result = state.withLock { state in
            state.authorizationCallCount += 1
            return state.authorizationResults.isEmpty ? .success(nil) : state.authorizationResults.removeFirst()
        }
        return try result.get().map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func replacementAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        let result = state.withLock { state in
            state.replacementCallCount += 1
            return state.replacementResults.isEmpty ? .success(nil) : state.replacementResults.removeFirst()
        }
        await replacementPause()
        return try result.get().map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func invalidateAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async {
        state.withLock { state in
            state.invalidatedTokens.append(rejected.token)
            state.invalidationURLs.append(url)
        }
    }
}

private final class LockedDataRecorder: Sendable {
    private let data = Mutex([Data]())
    var values: [Data] { data.withLock { $0 } }
    func append(_ value: Data) { data.withLock { $0.append(value) } }
}

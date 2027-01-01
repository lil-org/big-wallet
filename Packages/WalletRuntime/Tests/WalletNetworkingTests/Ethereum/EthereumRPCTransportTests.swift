import Foundation
import Synchronization
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumRPCTransportTests: EthereumNetworkingTestCase {
    func testEthereumRPCCancellationStopsActiveTaskWithoutRetry() async {
        let requestStarted = expectation(description: "RPC request started")
        let requestStopped = expectation(description: "RPC request stopped")
        let session = makeHangingRPCSession(onStart: { requestStarted.fulfill() }, onStop: { requestStopped.fulfill() })
        defer {
            session.invalidateAndCancel()
            HangingGasServiceURLProtocol.reset()
        }
        let endpoint = endpoint(rpcURL)
        let task = Task { try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint) }
        await fulfillment(of: [requestStarted], timeout: 2)
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("Expected task cancellation") }
        XCTAssertTrue(error is CancellationError)
        await fulfillment(of: [requestStopped], timeout: 2)
        XCTAssertEqual(HangingGasServiceURLProtocol.requestCount, 1)
    }

    func testEthereumRPCCancellationAfterCompletionDoesNotReplay() async throws {
        let session = makeRPCSession()
        let requestCount = LockedCounter()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }
        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            _ = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }
        let endpoint = endpoint(rpcURL)
        let task = Task { try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint) }
        let value = try await task.value
        task.cancel()
        XCTAssertEqual(value, "0x64")
        XCTAssertEqual(requestCount.value, 1)
    }

    func testEthereumRPCRetriesStructuredTransientHTTPFailuresThenSucceeds() async throws {
        try await assertStructuredTransientHTTPFailureRetries(statusCode: 429)
        try await assertStructuredTransientHTTPFailureRetries(statusCode: 503)
    }

    func testEthereumRPCDoesNotRetryPermanentClientHTTPFailure() async throws {
        let permanentFailureRPCURL = rpcURL + "/permanent-http"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry permanent HTTP failure")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: permanentFailureRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: permanentFailureRPCURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            let response = try Self.httpResponse(for: request, statusCode: 400)
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "error": ["code": -32_000, "message": "Permanent client error"]
            ])
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(permanentFailureRPCURL))
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1)
    }

    func testEthereumRPCDoesNotRetryTransientHTTPFailureWhenSendingTransaction() async {
        let sendRPCURL = rpcURL + "/send-transaction"
        await assertSendDoesNotRetry(rpcURL: sendRPCURL) { request in
            (try Self.httpResponse(for: request, statusCode: 503), Data())
        }
    }

    func testEthereumRPCDoesNotRetryTransportFailureWhenSendingTransaction() async {
        await assertSendDoesNotRetry(rpcURL: rpcURL + "/send-transport-error") { _ in
            throw StubError.expected
        }
    }

    func testEthereumRPCDoesNotRetryMalformedResponseWhenSendingTransaction() async {
        await assertSendDoesNotRetry(rpcURL: rpcURL + "/send-malformed-response") { request in
            (try Self.httpResponse(for: request, statusCode: 200), Data("{".utf8))
        }
    }

    func testEthereumRPCReadRetriesUncorrelatedErrorBeforeAcceptingValidReply() async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }
        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            let first = requestCount.increment() == 1
            let body = first
                ? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}"#
                : #"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#
            return (try Self.httpResponse(for: request, statusCode: first ? 500 : 200), Data(body.utf8))
        }

        let value = try await EthereumRPC(
            urlSession: session, authorizationProvider: RejectingRPCAuth(), waitForRetry: {}
        ).fetchGasPrice(endpoint: endpoint(rpcURL))

        XCTAssertEqual(value, "0x64")
        XCTAssertEqual(requestCount.value, 2)
    }

    func testEthereumRPCBlocksRawSendRedirectOnInjectedSession() async {
        let sourceURL = rpcURL + "/raw-send-redirect"
        let targetURL = rpcURL + "/raw-send-redirect-target"
        RedirectingGasServiceURLProtocol.configure(
            sourceURL: sourceURL,
            targetURL: targetURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            RedirectingGasServiceURLProtocol.self
        ]
        let session = URLSession(configuration: configuration)
        let completionReceived = expectation(
            description: "blocked raw-send redirect completed"
        )
        defer {
            session.invalidateAndCancel()
            RedirectingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(sourceURL), signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected redirected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestCount,
            1
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.targetRequestCount,
            0
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestBodies.count,
            1
        )
    }

    func testEthereumRPCBlocksReadRedirectOnInjectedSession() async {
        let sourceURL = rpcURL + "/read-redirect"
        let targetURL = rpcURL + "/read-redirect-target"
        RedirectingGasServiceURLProtocol.configure(
            sourceURL: sourceURL,
            targetURL: targetURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            RedirectingGasServiceURLProtocol.self
        ]
        let session = URLSession(configuration: configuration)
        let completionReceived = expectation(
            description: "blocked read redirect completed"
        )
        defer {
            session.invalidateAndCancel()
            RedirectingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(sourceURL))
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected redirected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestCount,
            1
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.targetRequestCount,
            0
        )
    }

    func testEthereumRPCRawSendPreservesInjectedSessionDelegateCallbacks()
        async throws
    {
        let sendRPCURL = rpcURL + "/raw-send-session-delegate"
        let completionReceived = expectation(
            description: "raw-send completion received"
        )
        let sessionDelegate = RecordingRPCSessionDelegate()
        ChallengingGasServiceURLProtocol.configure(
            expectedURL: sendRPCURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            ChallengingGasServiceURLProtocol.self
        ]
        let session = URLSession(
            configuration: configuration,
            delegate: sessionDelegate,
            delegateQueue: nil
        )
        defer {
            session.invalidateAndCancel()
            ChallengingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(sendRPCURL), signedTxData: "0x01")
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
        XCTAssertEqual(
            ChallengingGasServiceURLProtocol.requestCount,
            1
        )
        XCTAssertEqual(sessionDelegate.challengeCount, 1)
    }

    func testEthereumRPCPreservesRPCErrorFromNonSuccessHTTPResponse() async throws {
        let errorRPCURL = rpcURL + "/rpc-error"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry a valid RPC error")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: errorRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: errorRPCURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            let response = try Self.httpResponse(for: request, statusCode: 500)
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "error": [
                    "code": -32_601,
                    "message": "Method not found",
                    "data": [
                        "minimumPriorityFeePerGas": "0x1",
                        "baseFeePerGas": "0x132",
                    ],
                ],
            ])
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(errorRPCURL))
            }
            switch result {
            case .success(let gasPrice):
                XCTFail("Unexpected gas price: \(gasPrice)")
            case .failure(let error):
                guard let rpcError = error as? EthereumRPCError else {
                    XCTFail("Unexpected error: \(error)")
                    completionReceived.fulfill()
                    return
                }
                guard
                    case let .serverError(
                        code,
                        message,
                        dataJSON
                    ) = rpcError
                else {
                    XCTFail("Unexpected RPC error: \(rpcError)")
                    completionReceived.fulfill()
                    return
                }
                XCTAssertEqual(code, -32_601)
                XCTAssertEqual(message, "Method not found")
                XCTAssertEqual(
                    dataJSON,
                    #"{"baseFeePerGas":"0x132","minimumPriorityFeePerGas":"0x1"}"#
                )
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1)
    }

    private func assertStructuredTransientHTTPFailureRetries(
        statusCode: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let transientRPCURL = rpcURL + "/transient-\(statusCode)"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completed after retrying HTTP \(statusCode)")
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: transientRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: transientRPCURL) { request in
            let attempt = requestCount.increment()
            let response = try Self.httpResponse(for: request, statusCode: attempt == 1 ? statusCode : 200)
            let data: Data
            if attempt == 1 {
                data = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0",
                    "id": 1,
                    "error": ["code": -32_000, "message": "Temporarily unavailable"]
                ])
            } else {
                data = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0",
                    "id": 1,
                    "result": "0x64"
                ])
            }
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(transientRPCURL))
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64", file: file, line: line)
            case .failure(let error):
                XCTFail("Unexpected error after retry: \(error)", file: file, line: line)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 2, file: file, line: line)
    }

    private func assertSendDoesNotRetry(
        rpcURL: String,
        response: @escaping GasServiceURLProtocol.RequestHandler,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry transaction submission")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            return try response(request)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(rpcURL), signedTxData: "0x01")
            }
            if case .success(let transactionHash) = result {
                XCTFail("Unexpected transaction hash: \(transactionHash)", file: file, line: line)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1, file: file, line: line)
    }

    private func makeHangingRPCSession(
        onStart: @escaping @Sendable () -> Void,
        onStop: @escaping @Sendable () -> Void
    ) -> URLSession {
        HangingGasServiceURLProtocol.configure(
            onStart: onStart,
            onStop: onStop
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingGasServiceURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class RecordingRPCSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let count = Mutex(0)
    var challengeCount: Int { count.withLock { $0 } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        count.withLock { $0 += 1 }
        completionHandler(.performDefaultHandling, nil)
    }
}

private final class RPCAuthenticationChallengeSender:
    NSObject,
    URLAuthenticationChallengeSender, Sendable
{

    private let resolution: Mutex<(@Sendable (Bool) -> Void)?>

    init(resolution: @escaping @Sendable (Bool) -> Void) {
        self.resolution = Mutex(resolution)
    }

    func use(
        _ credential: URLCredential,
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func continueWithoutCredential(
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func cancel(_ challenge: URLAuthenticationChallenge) {
        resolve(success: false)
    }

    func performDefaultHandling(
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func rejectProtectionSpaceAndContinue(
        with challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    private func resolve(success: Bool) {
        let callback = resolution.withLock { value in
            let callback = value
            value = nil
            return callback
        }
        callback?(success)
    }
}

private final class ChallengingGasServiceURLProtocol: URLProtocol {
    // Foundation owns the loading object; its terminal callbacks share the mutex-protected completion gate.
    private final class ChallengeResolutionEndpoint: @unchecked Sendable {
        private weak var owner: ChallengingGasServiceURLProtocol?

        init(_ owner: ChallengingGasServiceURLProtocol) { self.owner = owner }

        func resolve(success: Bool) {
            guard let owner else { return }
            success ? owner.finishSuccessfully() : owner.fail()
        }
    }

    private struct Configuration: Sendable {
        var expectedURL: String?
        var requestCount = 0
    }
    private static let configuration = Mutex(Configuration())

    private struct LoadingState: Sendable {
        var challengeSender: RPCAuthenticationChallengeSender?
        var isFinished = false
    }
    private let loading = Mutex(LoadingState())

    static var requestCount: Int { configuration.withLock { $0.requestCount } }
    static func configure(expectedURL: String) { configuration.withLock { $0 = Configuration(expectedURL: expectedURL) } }
    static func reset() { configuration.withLock { $0 = Configuration() } }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(
        for request: URLRequest
    ) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            fail()
            return
        }

        let isExpected = Self.configuration.withLock { configuration in
            guard url.absoluteString == configuration.expectedURL else { return false }
            configuration.requestCount += 1
            return true
        }
        guard isExpected else {
            fail()
            return
        }

        let endpoint = ChallengeResolutionEndpoint(self)
        let sender = RPCAuthenticationChallengeSender { success in
            endpoint.resolve(success: success)
        }
        let canStart = loading.withLock { state in
            guard !state.isFinished else { return false }
            state.challengeSender = sender
            return true
        }
        guard canStart else { return }
        let protectionSpace = URLProtectionSpace(
            host: url.host ?? "rpc.example",
            port: url.port ?? 443,
            protocol: url.scheme,
            realm: "test",
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic
        )
        let challenge = URLAuthenticationChallenge(
            protectionSpace: protectionSpace,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: sender
        )
        client?.urlProtocol(
            self,
            didReceive: challenge
        )
    }

    override func stopLoading() {
        _ = claimCompletion()
    }

    private func finishSuccessfully() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            fail()
            return
        }
        guard claimCompletion() else { return }
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(
            self,
            didLoad: Data(
                #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted"}"#.utf8
            )
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail() {
        guard claimCompletion() else { return }
        client?.urlProtocol(
            self,
            didFailWithError: URLError(.userAuthenticationRequired)
        )
    }
    private func claimCompletion() -> Bool {
        loading.withLock { state in
            guard !state.isFinished else { return false }
            state.isFinished = true
            state.challengeSender = nil
            return true
        }
    }

}

private final class RedirectingGasServiceURLProtocol: URLProtocol {

    private struct Configuration: Sendable {
        var sourceURL: String?
        var targetURL: String?
        var sourceRequestCount = 0
        var targetRequestCount = 0
        var sourceRequestBodies = [Data]()
    }
    private static let configuration = Mutex(Configuration())

    static var sourceRequestCount: Int { configuration.withLock { $0.sourceRequestCount } }
    static var targetRequestCount: Int { configuration.withLock { $0.targetRequestCount } }
    static var sourceRequestBodies: [Data] { configuration.withLock { $0.sourceRequestBodies } }

    static func configure(sourceURL: String, targetURL: String) {
        configuration.withLock { $0 = Configuration(sourceURL: sourceURL, targetURL: targetURL) }
    }

    static func reset() { configuration.withLock { $0 = Configuration() } }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(
        for request: URLRequest
    ) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestURL = request.url else {
            client?.urlProtocol(
                self,
                didFailWithError: StubError.expected
            )
            return
        }

        let body = request.httpBody ?? Data()
        let (sourceURL, targetURL) = Self.configuration.withLock { configuration in
            if requestURL.absoluteString == configuration.sourceURL {
                configuration.sourceRequestCount += 1
                configuration.sourceRequestBodies.append(body)
            } else if requestURL.absoluteString == configuration.targetURL {
                configuration.targetRequestCount += 1
            }
            return (configuration.sourceURL, configuration.targetURL)
        }

        if requestURL.absoluteString == sourceURL,
           let targetURL,
           let redirectURL = URL(string: targetURL),
           let response = HTTPURLResponse(
               url: requestURL,
               statusCode: 307,
               httpVersion: "HTTP/1.1",
               headerFields: ["Location": targetURL]
           ) {
            var redirectedRequest = request
            redirectedRequest.url = redirectURL
            client?.urlProtocol(
                self,
                wasRedirectedTo: redirectedRequest,
                redirectResponse: response
            )
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if requestURL.absoluteString == targetURL,
           let response = HTTPURLResponse(
               url: requestURL,
               statusCode: 200,
               httpVersion: "HTTP/1.1",
               headerFields: ["Content-Type": "application/json"]
           ) {
            client?.urlProtocol(
                self,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            client?.urlProtocol(
                self,
                didLoad: Data(
                    #"{"jsonrpc":"2.0","id":1,"result":"0xredirected"}"#.utf8
                )
            )
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        client?.urlProtocol(
            self,
            didFailWithError: StubError.expected
        )
    }

    override func stopLoading() {}
}

private final class HangingGasServiceURLProtocol: URLProtocol {
    private struct State: Sendable {
        var onStart: (@Sendable () -> Void)?
        var onStop: (@Sendable () -> Void)?
        var requestCount = 0
    }
    private static let state = Mutex(State())
    static var requestCount: Int { state.withLock { $0.requestCount } }

    static func configure(onStart: @escaping @Sendable () -> Void, onStop: @escaping @Sendable () -> Void) {
        state.withLock { $0 = State(onStart: onStart, onStop: onStop) }
    }
    static func reset() { state.withLock { $0 = State() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let onStart = Self.state.withLock { state in
            state.requestCount += 1
            return state.onStart
        }
        onStart?()
    }

    override func stopLoading() { Self.state.withLock { $0.onStop }?() }
}

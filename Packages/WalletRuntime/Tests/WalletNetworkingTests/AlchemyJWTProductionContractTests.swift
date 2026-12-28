// ∅ 2026 lil org

import Foundation
import XCTest
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking

final class AlchemyJWTProductionContractTests: XCTestCase {

    private let proofKey = Data((0...31).map(UInt8.init))
    private let proofNonce = Data((0...15).map(UInt8.init))
    private let proofTimestamp: TimeInterval = 1_784_558_400

    func testProductionBrokerRequestAndSuccessfulResponseContract()
        async throws {
        let session = makeSession { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://api.lil.org/v1/alchemy/jwt"
            )
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Accept"),
                "application/json"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Content-Type"),
                "application/json"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Lil-Alchemy-Proof"),
                "ctfhJTYThhT35Q05ptrHCn16ylcrBkNb5c5unj1u1Jk"
            )
            XCTAssertEqual(
                try Self.bodyData(from: request),
                Data(
                    """
                    {"timestamp":1784558400,"nonce":"AAECAwQFBgcICQoLDA0ODw"}
                    """.utf8
                )
            )

            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(
                    """
                    {
                      "token": "test-token",
                      "issuedAt": 2000000000,
                      "expiresAt": 2000021600
                    }
                    """.utf8
                )
            )
        }
        defer {
            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
        let client = try makeClient(urlSession: session)

        let record = try await client.fetchToken()

        XCTAssertEqual(record.token, "test-token")
        XCTAssertEqual(record.issuedAt, 2_000_000_000)
        XCTAssertEqual(record.expiresAt, 2_000_021_600)
    }

    func testProductionBrokerMapsRateLimitAndRetryAfter() async throws {
        let session = makeSession { request in
            return (
                try Self.httpResponse(
                    for: request,
                    statusCode: 429,
                    headers: ["Retry-After": "42"]
                ),
                Data(repeating: 0, count: 16_385)
            )
        }
        defer {
            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
        let client = try makeClient(urlSession: session)

        do {
            _ = try await client.fetchToken()
            XCTFail("Expected rate limit error")
        } catch {
            XCTAssertEqual(
                error as? WalletNetworking.AlchemyJWTBrokerError,
                .rateLimited(retryAfterSeconds: 42)
            )
        }
    }

    func testProductionBrokerDefaultsMissingAndMalformedRetryAfter()
        async throws {
        let retryAfterHeaders: [[String: String]] = [
            [:],
            ["Retry-After": "not-a-delay"],
        ]

        for headers in retryAfterHeaders {
            let session = makeSession { request in
                return (
                    try Self.httpResponse(
                        for: request,
                        statusCode: 429,
                        headers: headers
                    ),
                    Data()
                )
            }
            let client = try makeClient(urlSession: session)

            do {
                _ = try await client.fetchToken()
                XCTFail("Expected rate limit error")
            } catch {
                XCTAssertEqual(
                    error as? WalletNetworking.AlchemyJWTBrokerError,
                    .rateLimited(retryAfterSeconds: 60)
                )
            }

            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
    }

    func testProductionBrokerRejectsNonSuccessMalformedAndOversizedResponses()
        async throws {
        let invalidResponses: [(statusCode: Int, data: Data)] = [
            (
                500,
                Data(
                    """
                    {"token":"ignored","issuedAt":1,"expiresAt":61}
                    """.utf8
                )
            ),
            (200, Data("{".utf8)),
            (200, Data(repeating: 0, count: 16_385)),
        ]

        for invalidResponse in invalidResponses {
            let session = makeSession { request in
                return (
                    try Self.httpResponse(
                        for: request,
                        statusCode: invalidResponse.statusCode
                    ),
                    invalidResponse.data
                )
            }
            let client = try makeClient(urlSession: session)

            do {
                _ = try await client.fetchToken()
                XCTFail(
                    "Expected invalid response for status "
                        + "\(invalidResponse.statusCode)"
                )
            } catch {
                XCTAssertEqual(
                    error as? WalletNetworking.AlchemyJWTBrokerError,
                    .invalidResponse
                )
            }

            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
    }

    func testProductionBrokerAllowsExactlyMaximumResponseSize()
        async throws {
        var body = Data(
            """
            {"token":"test-token","issuedAt":2000000000,"expiresAt":2000021600}
            """.utf8
        )
        body.append(
            Data(repeating: 0x20, count: 16_384 - body.count)
        )
        let session = makeSession { [body] request in
            return (
                try Self.httpResponse(
                    for: request,
                    statusCode: 200,
                    headers: ["Content-Length": "16384"]
                ),
                body
            )
        }
        defer {
            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
        let client = try makeClient(urlSession: session)

        let record = try await client.fetchToken()

        XCTAssertEqual(record.token, "test-token")
    }

    func testProductionBrokerRejectsDeclaredOversizeBeforeDecoding()
        async throws {
        let session = makeSession { request in
            return (
                try Self.httpResponse(
                    for: request,
                    statusCode: 200,
                    headers: ["Content-Length": "16385"]
                ),
                Data(
                    """
                    {"token":"ignored","issuedAt":1,"expiresAt":3601}
                    """.utf8
                )
            )
        }
        defer {
            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
        let client = try makeClient(urlSession: session)

        do {
            _ = try await client.fetchToken()
            XCTFail("Expected invalid response")
        } catch {
            XCTAssertEqual(
                error as? WalletNetworking.AlchemyJWTBrokerError,
                .invalidResponse
            )
        }
    }

    func testProductionBrokerRejectsNonHTTPResponse() async throws {
        let session = makeSession { request in
            return (
                URLResponse(
                    url: try XCTUnwrap(request.url),
                    mimeType: "application/json",
                    expectedContentLength: 0,
                    textEncodingName: nil
                ),
                Data()
            )
        }
        defer {
            session.invalidateAndCancel()
            ProductionAlchemyJWTURLProtocol.removeRequestHandler()
        }
        let client = try makeClient(urlSession: session)

        do {
            _ = try await client.fetchToken()
            XCTFail("Expected invalid response")
        } catch {
            XCTAssertEqual(
                error as? WalletNetworking.AlchemyJWTBrokerError,
                .invalidResponse
            )
        }
    }

    func testProofSignerUsesFreshNonceForEachRequest() throws {
        let nonceSource = TestAlchemyJWTNonceSource(
            values: [
                Data(repeating: 0x11, count: 16),
                Data(repeating: 0x22, count: 16),
            ]
        )
        let timestamp = proofTimestamp
        let signer = try WalletNetworking.AlchemyJWTRequestProofSigner(
            keyData: proofKey,
            now: {
                Date(timeIntervalSince1970: timestamp)
            },
            nonceSource: {
                try nonceSource.next()
            }
        )

        let first = try signer.signedRequest()
        let second = try signer.signedRequest()

        XCTAssertNotEqual(first.body, second.body)
        XCTAssertNotEqual(first.headerValue, second.headerValue)
        XCTAssertEqual(nonceSource.requestCount, 2)
    }

    private static let productionTargets = [
        "Big Wallet iOS",
        "Safari iOS",
        "Big Wallet visionOS",
        "Safari visionOS",
        "Big Wallet",
        "Safari macOS",
        "Big Wallet Ambient",
    ]
    private static let proofPhaseName = "Bundle Alchemy JWT Request Proof Key"
    private static let proofOutput = "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/AlchemyJWTRequestProofKey"

    func testProductionTargetsOwnExactlySevenFingerprintPinnedBundlePhases()
        throws {
        let (project, text) = try Self.readProject()
        let requiredInputPaths = [
            "$(SRCROOT)/Scripts/alchemy_jwt_request_proof_key_common.sh",
            "$(SRCROOT)/Scripts/alchemy_login_keychain_supervisor.pl",
            "$(SRCROOT)/Scripts/bundle_alchemy_jwt_request_proof_key.sh",
            "$(SRCROOT)/Scripts/validate_alchemy_jwt_request_proof_key.sh",
            "$(SRCROOT)/Scripts/alchemy_jwt_request_proof_key.sha256",
        ]

        XCTAssertFalse(
            text.contains("ALCHEMY_JWT_REQUEST_PROOF_KEY_FILE"),
            "The project must not retain the legacy proof-key file setting"
        )
        XCTAssertEqual(
            project.targets.flatMap { $0.phases(named: Self.proofPhaseName) }.count,
            7
        )

        for targetName in Self.productionTargets {
            let target = try project.target(named: targetName)
            let phase = try XCTUnwrap(
                target.phases(named: Self.proofPhaseName).only,
                "\(targetName) must own exactly one proof-key bundle phase"
            )
            XCTAssertEqual(phase.kind, "script")
            XCTAssertTrue(
                phase.script.contains("Scripts/bundle_alchemy_jwt_request_proof_key.sh"),
                "\(targetName) must run the proof-key bundling script"
            )
            for inputPath in requiredInputPaths {
                XCTAssertEqual(
                    phase.inputPaths.filter { $0 == inputPath }.count,
                    1,
                    "\(targetName) must automatically depend on \(inputPath)"
                )
            }
            XCTAssertTrue(
                phase.runOnEveryBuild,
                "\(targetName) must rebundle credentials on every build"
            )
            XCTAssertFalse(
                phase.logEnvironmentVariables,
                "\(targetName) must hide the build-phase environment"
            )
            XCTAssertEqual(
                phase.outputPaths,
                [Self.proofOutput],
                "\(targetName) must produce exactly one proof-key resource"
            )
        }
    }

    func testTestTargetsCannotReceiveRequestProofResource() throws {
        let (project, text) = try Self.readProject()
        for targetName in [
            "Tests iOS",
            "Tests visionOS",
            "Tests macOS",
            "Safari UI Tests iOS",
            "Safari UI Tests macOS",
        ] {
            let target = try project.target(named: targetName)
            XCTAssertTrue(
                target.phases(named: Self.proofPhaseName).isEmpty,
                "\(targetName) must not run the proof-key bundle phase"
            )
            XCTAssertFalse(
                target.phases.contains { $0.script.contains("bundle_alchemy_jwt_request_proof_key.sh") },
                "\(targetName) must not bundle the production proof key"
            )
            XCTAssertEqual(target.phases.filter { $0.kind == "resources" }.count, 1)
        }

        for targetName in Self.productionTargets {
            let target = try project.target(named: targetName)
            XCTAssertEqual(target.phases(named: Self.proofPhaseName).only?.outputPaths, [Self.proofOutput])
        }
        XCTAssertEqual(
            text.components(separatedBy: "AlchemyJWTRequestProofKey").count - 1,
            Self.productionTargets.count,
            "The proof resource must exist only as seven production outputs"
        )
    }

    func testAmbientHelperBuildPhasesAreAssignedToExpectedTargets() throws {
        let (project, _) = try Self.readProject()
        let extensionTarget = try project.target(named: "Safari macOS")
        let appTarget = try project.target(named: "Big Wallet")
        let copyName = "Copy Embedded Ambient Agent"
        let phase = try XCTUnwrap(extensionTarget.phases(named: copyName).only)
        XCTAssertEqual(phase.kind, "script")
        XCTAssertEqual(phase.script, "/bin/sh \"$PROJECT_DIR/Scripts/embed_ambient_helper.sh\"\n")
        XCTAssertTrue(appTarget.phases(named: copyName).isEmpty)

        let cleanup = try XCTUnwrap(appTarget.phases(named: "Clean Legacy Ambient Helpers").only)
        XCTAssertEqual(cleanup.kind, "script")
        XCTAssertTrue(cleanup.script.contains("cleanup-legacy"))
    }

    func testCommittedProofKeyFingerprintIsCanonical() throws {
        let fingerprintURL = Self.repositoryRoot.appendingPathComponent(
            "Scripts/alchemy_jwt_request_proof_key.sha256"
        )
        let bytes = try Data(contentsOf: fingerprintURL)
        let fingerprintBytes: Data

        switch bytes.count {
        case 64:
            fingerprintBytes = bytes
        case 65:
            XCTAssertEqual(
                bytes.last,
                0x0A,
                "The fingerprint may end with one LF only"
            )
            fingerprintBytes = Data(bytes.dropLast())
        default:
            XCTFail("The fingerprint must contain exactly 64 lowercase hex bytes")
            return
        }

        let fingerprint = try XCTUnwrap(
            String(data: fingerprintBytes, encoding: .utf8)
        )
        XCTAssertEqual(fingerprint.utf8.count, 64)
        XCTAssertTrue(
            fingerprint.utf8.allSatisfy {
                (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
            },
            "The committed fingerprint must be lowercase SHA-256 hex"
        )
    }

    func testRolloutRunbookHasNoLegacyIssuerOrRollbackEscapeHatch() throws {
        let readme = try Self.repositoryText(
            at: "Workers/alchemy-jwt/README.md"
        )
        let initialHeading = "## First HMAC production rollout"
        let futureHeading = "## Future HMAC-compatible Worker updates"
        let initialStart = try XCTUnwrap(readme.range(of: initialHeading))
        let futureStart = try XCTUnwrap(
            readme.range(
                of: futureHeading,
                range: initialStart.upperBound..<readme.endIndex
            )
        )
        let initialRollout = String(
            readme[initialStart.lowerBound..<futureStart.lowerBound]
        )
        let futureRollout = String(readme[futureStart.lowerBound...])

        XCTAssertTrue(
            initialRollout.contains(
                "Add the HMAC candidate at 0% while retaining that anchor at 100%"
            )
        )
        XCTAssertTrue(
            initialRollout.contains(
                "\"$PRELAUNCH_ANCHOR_VERSION_ID@100\""
            )
        )
        XCTAssertTrue(
            initialRollout.contains(
                "\"$HMAC_INITIAL_VERSION_ID@0\""
            )
        )
        XCTAssertTrue(initialRollout.contains("--version-override"))
        XCTAssertTrue(
            initialRollout.contains("Promote only the validated candidate")
        )
        XCTAssertTrue(futureRollout.contains("--version-override"))
        XCTAssertTrue(futureRollout.contains("@0"))

        let lowercasedRunbook = readme.lowercased()
        for removedProcedure in [
            "old_version_id",
            "installationid",
            "canonical installation uuid",
            "legacy client",
            "old-client",
            "old clients",
            "legacy embedded api key and old clients",
            "for that one legacy rollback only",
            "a missing version header is acceptable",
            "pre-metadata version",
            "pre-jwt wallet version",
            "installation uuid",
        ] {
            XCTAssertFalse(
                lowercasedRunbook.contains(removedProcedure),
                "Removed rollout procedure returned: \(removedProcedure)"
            )
        }
    }

    private func makeClient(
        urlSession: URLSession
    ) throws -> WalletNetworking.AlchemyJWTBrokerClient {
        let timestamp = proofTimestamp
        let nonce = proofNonce
        let signer = try WalletNetworking.AlchemyJWTRequestProofSigner(
            keyData: proofKey,
            now: {
                Date(timeIntervalSince1970: timestamp)
            },
            nonceSource: {
                nonce
            }
        )
        return WalletNetworking.AlchemyJWTBrokerClient(
            urlSession: urlSession,
            proofSigner: signer
        )
    }

    private func makeSession(
        requestHandler:
            @escaping ProductionAlchemyJWTURLProtocol.RequestHandler
    ) -> URLSession {
        ProductionAlchemyJWTURLProtocol.setRequestHandler(requestHandler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            ProductionAlchemyJWTURLProtocol.self,
        ]
        return URLSession(configuration: configuration)
    }

    private static func bodyData(from request: URLRequest) throws -> Data {
        if let body = request.httpBody {
            return body
        }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 {
                return body
            }
            if count < 0 {
                throw try XCTUnwrap(stream.streamError)
            }
            body.append(buffer, count: count)
        }
    }

    private static func httpResponse(
        for request: URLRequest,
        statusCode: Int,
        headers: [String: String] = [:]
    ) throws -> HTTPURLResponse {
        return try XCTUnwrap(
            HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )
        )
    }

    private static var repositoryRoot: URL {
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func repositoryText(at relativePath: String) throws
        -> String {
        return try String(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private static func readProject() throws -> (Project, String) {
        let text = try repositoryText(at: "Wallet.xcodeproj/project.xcproj")
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        return try (decoder.decode(Project.self, from: Data(text.utf8)), text)
    }

    private struct Project: Decodable {
        let targets: [Target]

        func target(named name: String) throws -> Target {
            try XCTUnwrap(targets.filter { $0.name == name }.only, "Expected one target named \(name)")
        }

        struct Target: Decodable {
            let name: String
            let phases: [Phase]

            enum CodingKeys: String, CodingKey {
                case name
                case phases = "build-phases"
            }

            func phases(named name: String) -> [Phase] {
                phases.filter { $0.name == name }
            }
        }

        struct Phase: Decodable {
            let kind: String
            var name: String?
            var inputPaths: [String] = []
            var outputPaths: [String] = []
            var runOnEveryBuild = false
            var logEnvironmentVariables = false
            var script = ""

            enum CodingKeys: String, CodingKey {
                case kind, name, script
                case inputPaths = "input-paths"
                case outputPaths = "output-paths"
                case runOnEveryBuild = "run-on-every-build"
                case logEnvironmentVariables = "log-environment-variables"
            }

            init(from decoder: Decoder) throws {
                if let kind = try? decoder.singleValueContainer().decode(String.self) {
                    self.kind = kind
                    return
                }

                let values = try decoder.container(keyedBy: CodingKeys.self)
                kind = try values.decode(String.self, forKey: .kind)
                name = try values.decodeIfPresent(String.self, forKey: .name)
                guard kind == "script" else { return }
                inputPaths = try values.decodeIfPresent([String].self, forKey: .inputPaths) ?? []
                outputPaths = try values.decodeIfPresent([String].self, forKey: .outputPaths) ?? []
                runOnEveryBuild = try values.decodeIfPresent(Bool.self, forKey: .runOnEveryBuild) ?? false
                logEnvironmentVariables = try values.decodeIfPresent(Bool.self, forKey: .logEnvironmentVariables) ?? false
                if let lines = try? values.decode([String].self, forKey: .script) {
                    script = lines.joined(separator: "\n")
                } else {
                    script = try values.decode(String.self, forKey: .script)
                }
            }
        }
    }
}

private extension Collection {

    var only: Element? {
        return count == 1 ? first : nil
    }

}

private final class TestAlchemyJWTNonceSource: Sendable {
    private struct State {
        var values: [Data]
        var requests = 0
    }
    private let state: Mutex<State>

    init(values: [Data]) { state = Mutex(State(values: values)) }
    var requestCount: Int { state.withLock { $0.requests } }

    func next() throws -> Data {
        try state.withLock { state in
            state.requests += 1
            guard !state.values.isEmpty else { throw AlchemyJWTRequestProofError.invalidNonce }
            return state.values.removeFirst()
        }
    }
}

private final class ProductionAlchemyJWTURLProtocol: URLProtocol {

    typealias RequestHandler = @Sendable (URLRequest) throws -> (URLResponse, Data)
    private static let requestHandler = Mutex<RequestHandler?>(nil)

    static func setRequestHandler(_ requestHandler: @escaping RequestHandler) {
        Self.requestHandler.withLock { $0 = requestHandler }
    }

    static func removeRequestHandler() {
        requestHandler.withLock { $0 = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(
        for request: URLRequest
    ) -> URLRequest {
        return request
    }

    override func startLoading() {
        let requestHandler = Self.requestHandler.withLock { $0 }

        guard let requestHandler else {
            client?.urlProtocol(
                self,
                didFailWithError: URLError(.resourceUnavailable)
            )
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(
                self,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

}

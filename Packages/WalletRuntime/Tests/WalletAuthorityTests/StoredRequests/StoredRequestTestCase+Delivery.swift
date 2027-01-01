import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

extension StoredRequestTestCase {
    func grantAuthority(
        _ account: WalletAccountDescriptor, id: Int, profileIdentifier: UUID? = nil,
        host: String = "wallet.example", chainId: String = "0x1"
    ) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let fixture = try makeFixture(id: id, host: host, configurationKey: host.hasPrefix("file:") ? host : nil)
        var raw = fixture.ingress.canonicalPayload.json
        raw["authority"] = try authorityVersion(fixture.request.configurationKey, profileIdentifier: profileIdentifier).json
        raw["name"] = account.coin == .ethereum ? "requestAccounts" : "connect"
        raw["provider"] = account.coin == .ethereum ? "ethereum" : "solana"
        raw["body"] = account.coin == .ethereum ? ["address": "", "chainId": chainId] : ["publicKey": "", "object": [:]]
        let connection = try authorityFixture(raw)
        let handle = try accepted(await bridge.enqueue(ingress: connection.ingress, profileIdentifier: profileIdentifier)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let resolved = try await resolvedApprovalForTesting(
            snapshot: snapshot,
            action: .selectAccount(.init(coinType: account.coin, selectedAccounts: [], initiallyConnectedProviders: [], network: AuthorityTestNetworks.withChainIdHex(chainId))),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: AuthorityTestNetworks.withChainIdHex(chainId))),
            accounts: [account.specificAccount], approvedAt: clock.date
        )
        guard case .authorized(let authorized) = await bridge.authorize(claim: claim, approval: resolved),
              authorized.consumeExecution(),
              let result = ApprovedCompletion.accountSelection(permit: authorized) else { throw Failure.expectedValue }
        let completion = await bridge.complete(permit: authorized, result: result)
        XCTAssertEqual(completion, .persisted)
        return (connection.request, handle)
    }

    func admittedBroadcast(_ account: WalletAccountDescriptor, id: Int) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let fixture: Fixture
        if account.coin == .ethereum {
            fixture = try makeTransactionFixture(id: id)
        } else {
            let template = try makeFixture(id: id)
            var raw = template.ingress.canonicalPayload.json
            let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: account.normalizedAddress))
            let message = Data([1, 0, 0, 1]) + publicKey + Data(repeating: 0, count: 32) + Data([0])
            raw["provider"] = "solana"
            raw["name"] = "signAndSendTransaction"
            raw["body"] = ["publicKey": account.normalizedAddress, "object": ["params": ["message": WalletCrypto.base58Encode(data: message)]]]
            fixture = try authorityFixture(raw)
        }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        return (fixture.request, handle)
    }

    func admittedSigning(_ account: WalletAccountDescriptor, id: Int) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let signing: Fixture
        if account.coin == .ethereum {
            signing = try makeFixture(id: id, name: "signPersonalMessage")
        } else {
            let fixture = try makeFixture(id: id)
            var raw = fixture.ingress.canonicalPayload.json
            raw["provider"] = "solana"
            raw["name"] = "signMessage"
            raw["body"] = ["publicKey": account.normalizedAddress, "object": ["params": ["message": "1111"]]]
            signing = try authorityFixture(raw)
        }
        let handle = try accepted(await bridge.enqueue(ingress: signing.ingress, profileIdentifier: nil)).handle
        guard case .found(let stored) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(stored.request?.authorizedAccount, account)
        return (signing.request, handle)
    }

    func deliveredAuthority(_ handle: RequestHandle) async throws -> (response: [String: Any], state: [String: Any]) {
        guard case .found(let snapshot) = await bridge.load(handle: handle),
              case .response(let envelope) = await bridge.prepareResponseDelivery(
                  handle: handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
              ) else {
            throw Failure.expectedValue
        }
        return (envelope.response.json, envelope.state.json)
    }

    func notSubmittedResponse(for request: SafariRequest) -> ResponseToExtension {
        ResponseToExtension(for: request, error: .init(messageKey: .failedToSend, code: ProviderResponseError.internalErrorCode))
            .markingApprovalCommitted()
    }

    func pollerForMissingTransfer(_ bridge: ExtensionBridge) -> ResponseDeliveryPoller {
        ResponseDeliveryPoller(bridge: bridge) { _, _ in
            XCTFail("A missing profile record must not open an approval")
            return .unavailable
        }
    }

    func unavailableLedgerPoller() -> (ExtensionRequestFileStore, ResponseDeliveryPoller) {
        let writer = removalStore { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                url.lastPathComponent == "wallet-authority-revocations.state" ? .unavailable : read(url, limit)
            }
        }
        let poller = ResponseDeliveryPoller(bridge: ExtensionBridge(store: writer))
        return (writer, poller)
    }

    func maintenancePoller(_ store: ExtensionRequestFileStore? = nil) -> ResponseDeliveryPoller {
        let store = store ?? removalStore()
        return ResponseDeliveryPoller(bridge: ExtensionBridge(store: store))
    }

    @MainActor
    func assertUnknownReceiptAfterProfileRestore(
        execution: ReviewedExecution, document: NativeRequestContext.DocumentIdentity, checkpoint: Data, pending: Data,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (_, poller) = unavailableLedgerPoller()
        let unknown = EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: execution.request)
        for (profile, expected) in [(checkpoint, execution.recoveryResponse), (pending, unknown)] {
            try profile.write(to: profileURL(execution.handle.profileIdentifier), options: .atomic)
            let error = try XCTUnwrap(expected.json(messages: .testingEnglish)["error"] as? NSDictionary, file: file, line: line)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: execution.handle,
                    configurationKey: execution.request.configurationKey, maintenance: mode, document: document)
                else { return XCTFail("The original document should receive the recovered unknown status", file: file, line: line) }
                XCTAssertEqual(receipt.json["error"] as? NSDictionary, error, file: file, line: line)
            }
        }
    }

    func recoveryRequests(
        _ result: ExtensionBridge.RecoveryRequestsResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [RecoveryRequest] {
        guard case .available(let page, _) = result else {
            XCTFail("Expected recovery requests", file: file, line: line)
            throw Failure.expectedValue
        }
        return page
    }

    var largeResponseResult: String {
        String(repeating: "a", count: ExtensionBridge.maximumPayloadBytes - 1024)
    }

    func fillCompletedByteCapacity(
        startingID: Int = 0,
        host: String? = nil
    ) async throws -> [(fixture: Fixture, handle: RequestHandle)] {
        var completed = [(fixture: Fixture, handle: RequestHandle)]()
        for id in startingID..<(startingID + 64) {
            var fixture = try makeFixture(id: id, host: host ?? "capacity-\(id).example")
            var result = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
            if case .unauthorized = result {
                fixture = try makeFixture(id: id, host: host ?? "capacity-\(id).example")
                result = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
            }
            if case .rejected = result { return completed }
            let handle = try accepted(result).handle
            let completion = await bridge.completeImmediate(
                handle: handle,
                resolution: largeImmediateResolution(for: fixture.request)
            )
            XCTAssertEqual(completion, .persisted)
            completed.append((fixture, handle))
        }
        XCTFail("Expected bounded completed-response byte capacity")
        throw Failure.expectedValue
    }

    func immediateResolution(for request: SafariRequest) -> ImmediateResolution {
        if case .ethereum(let body) = request.body, body.method == .ecRecover {
            return .ethereumRecoveredAddress("0xsigned")
        }
        return .failure(.userRejected)
    }

    func response(for request: SafariRequest) -> ResponseToExtension {
        immediateResolution(for: request).response(for: request)!
    }

    private func largeImmediateResolution(for request: SafariRequest) -> ImmediateResolution {
        .failure(.init(message: largeResponseResult, code: -32_000))
    }

    func responseJSON(
        _ result: ExtensionBridge.ResponseReadResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [String: Any] {
        guard case .response(let delivery) = result else {
            XCTFail("Expected response", file: file, line: line)
            throw Failure.expectedValue
        }
        return delivery.response.json
    }
}

import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority

final class RequestLifecycleTests: XCTestCase {
    func testStoredPurposeDistinguishesBroadcastsFromSigningAndOtherOperations() {
        typealias Purpose = ExtensionRequestProfile.Record.Purpose
        XCTAssertEqual(Purpose(provider: .ethereum, name: "signTransaction"), .broadcast)
        XCTAssertEqual(Purpose(provider: .solana, name: "signAndSendTransaction"), .broadcast)
        XCTAssertEqual(Purpose(provider: .solana, name: "signTransaction"), .ordinary)
        XCTAssertEqual(Purpose(provider: .solana, name: "signAllTransactions"), .ordinary)
        XCTAssertEqual(Purpose(provider: .ethereum, name: "addEthereumChain"), .networkAddition)
        XCTAssertEqual(Purpose(provider: .unknown, name: "switchAccount"), .manualSwitch)
        XCTAssertEqual(Purpose(provider: .multiple, name: "switchAccount"), .manualSwitch)
    }

    func testSameChainAdmissionBelongsToThePreparingStore() async throws {
        let (owner, other, ingress) = try makeSwitch(to: "0x1")
        guard case .needsNetwork(let pending) = owner.admission.beginAdmission(ingress: ingress, profileIdentifier: nil) else {
            return XCTFail("Expected a same-chain network lookup")
        }

        let foreignResolution = await other.admission.resolveAdmission(pending)
        XCTAssertNil(foreignResolution)
        guard let resolved = await owner.admission.resolveAdmission(pending) else {
            return XCTFail("The owner should resolve its pending admission")
        }
        guard case .rejected = other.admission.completeAdmission(resolved) else {
            return XCTFail("A second store must reject the resolved admission")
        }
        guard case .accepted(_, false, _, .new, _) = owner.admission.completeAdmission(resolved) else {
            return XCTFail("The owner should admit the request once without approval")
        }
    }

    func testImmediateCompletionBelongsToThePreparingStore() async throws {
        let (owner, other, ingress) = try makeSwitch(to: "0xa")
        guard case .accepted(let handle, _, _, _, _) = owner.enqueueWithoutNetworkLookupForTesting(
            ingress: ingress, profileIdentifier: nil
        ), case .needsResolution(let pending) = owner.execution.beginImmediateCompletion(
            handle: handle, expectedBinding: nil, resolution: .ethereumChain("0xa")
        ) else { return XCTFail("Expected a pending network switch") }

        let foreignResolution = try await other.execution.resolveImmediateCompletion(pending)
        XCTAssertNil(foreignResolution)
        guard let resolved = try await owner.execution.resolveImmediateCompletion(pending) else {
            return XCTFail("The owner should resolve its pending switch")
        }
        XCTAssertEqual(other.execution.commitImmediateCompletion(resolved), .ownershipLost)
        XCTAssertEqual(owner.execution.commitImmediateCompletion(resolved), .persisted)
        guard case .snapshot(let current) = other.configurationSnapshot(
            configurationKey: ingress.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected the second store to observe the committed switch") }
        XCTAssertEqual(current.ethereumChainId, "0xa")
    }

    @MainActor
    func testPreparedApprovedCompletionBelongsToThePreparingStore() async throws {
        let releases = LockedTestValue(0)
        let (owner, other, ingress) = try makeRequest(name: "requestAccounts", accountAvailability: { _ in
            WalletAccountAvailabilityLease(validate: { true }, release: { releases.increment() })
        })
        guard case .accepted(let handle, _, _, _, _) = owner.enqueueWithoutNetworkLookupForTesting(
            ingress: ingress, profileIdentifier: nil
        ), case .found(let snapshot) = owner.execution.load(handle: handle) else {
            return XCTFail("Expected an account request")
        }
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let approval = try resolvedApprovalForTesting(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount], approvedAt: snapshot.createdAt)
        guard case .claimed(let claim) = owner.execution.claim(handle: handle),
              claim.adoptForExecution(),
              case .authorized(let permit) = owner.execution.authorize(claim: claim, approval: approval),
              permit.consumeExecution(),
              let result = ApprovedCompletion.accountSelection(permit: permit),
              let prepared = await owner.execution.prepareApprovedCompletion(permit: permit, result: result)
        else { return XCTFail("Expected a prepared account grant") }

        XCTAssertEqual(releases.value, 0)
        guard case .finished(.ownershipLost) = other.execution.attemptCompletion(prepared) else {
            return XCTFail("A second store must reject the prepared grant")
        }
        withExtendedLifetime(prepared) { XCTAssertEqual(releases.value, 1) }
        XCTAssertTrue(permit.isExecuting)
        XCTAssertEqual(other.delivery.responseStatus(handle: handle, configurationKey: snapshot.configurationKey,
            access: .document(testDocumentIdentity)), .pending)
        guard case .snapshot(let unchanged) = other.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged permissions") }
        XCTAssertNil(unchanged.ethereumAccount)

        guard let retry = await owner.execution.prepareApprovedCompletion(permit: permit, result: result) else {
            return XCTFail("The owner should be able to prepare the grant again")
        }
        XCTAssertEqual(releases.value, 1)
        guard case .finished(.persisted) = owner.execution.attemptCompletion(retry) else {
            return XCTFail("The owner should commit the grant after preparing again")
        }
        withExtendedLifetime(retry) { XCTAssertEqual(releases.value, 2) }
        guard case .snapshot(let granted) = other.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected the second store to observe the grant") }
        XCTAssertEqual(granted.ethereumAccount, account)
    }

    private func makeSwitch(to chainID: String) throws -> (ExtensionRequestFileStore, ExtensionRequestFileStore, ExtensionBridge.Ingress) {
        try makeRequest(name: "switchEthereumChain", object: ["chainId": chainID])
    }

    private func makeRequest(
        name: String, object: [String: Any]? = nil,
        accountAvailability: @escaping WalletAccountAvailability.Acquire = { _ in .init(validate: { true }) }
    ) throws -> (ExtensionRequestFileStore, ExtensionRequestFileStore, ExtensionBridge.Ingress) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let now = Date()
        let dependencies = storeDependenciesForTesting(clock: { now }, accountAvailability: accountAvailability)
        let owner = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root, dependencies: dependencies)
        let other = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root, dependencies: dependencies)
        let origin = "https://wallet.example"
        guard case .snapshot(let authority) = owner.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            throw CocoaError(.fileReadUnknown)
        }
        var body: [String: Any] = ["address": "", "chainId": authority.ethereumChainId]
        if let object { body["object"] = object }
        let raw: [String: Any] = [
            "id": 1, "name": name, "provider": "ethereum",
            "host": "wallet.example", "configurationKey": origin, "authority": authority.version.json,
            "body": body,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(now.addingTimeInterval(150).timeIntervalSince1970 * 1_000),
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
        ) else { throw CocoaError(.coderInvalidValue) }
        return (owner, other, ingress)
    }
}

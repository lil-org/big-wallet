// ∅ 2026 lil org

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

func storedRequestNativeOwner(runtime: UUID = UUID()) -> NativeDeliveryOwner {
    NativeDeliveryOwner(
        runtimeInstanceIdentifier: runtime,
        processIdentifier: 42,
        processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
        bundleURL: URL(fileURLWithPath: "/tmp/Big Wallet.app"),
        marketingVersion: "1.0.99",
        buildVersion: "148"
    )!
}

extension ExtensionRequestFileStore {
    func takeNotifications(
        profileIdentifier: UUID? = nil, includeRetries: Bool = true,
        cycleToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    ) -> [ConfigurationNotification]? {
        takeConfigurationNotifications(profileIdentifier: profileIdentifier, includeRetries: includeRetries, cycleToken: cycleToken)
    }
}

class StoredRequestTestCase: XCTestCase {
    enum Failure: Error { case expectedValue, injectedWrite }

    struct Fixture {
        let request: SafariRequest
        let ingress: ExtensionBridge.Ingress
    }

    var rootURL: URL!
    var clock: TestClock!
    var bridge: ExtensionBridge!
    var configurationUptime: (@Sendable () -> TimeInterval)?
    let nativeClaimConsents = LockedTestValue([(claim: ExtensionBridge.ApprovalClaim, consent: ReviewConsent)]())
    private var knownAuthority = [String: RequestAuthorityVersion]()

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "extension-bridge-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        clock = TestClock()
        let testClock = clock!
        bridge = makeBridge(clock: { testClock.date })
    }

    override func tearDownWithError() throws {
        nativeClaimConsents.value = []
        try? FileManager.default.removeItem(at: rootURL)
        bridge = nil
        clock = nil
        rootURL = nil
        try super.tearDownWithError()
    }

    func useSimulatedUptime() {
        configurationUptime = { [clock = clock!] in Double(clock.uptimeNanoseconds) / 1_000_000_000 }
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
    }

    func makeBridge(
        clock: @escaping @Sendable () -> Date = { Date() },
        systemUptime: (@Sendable () -> TimeInterval)? = nil,
        continuousTime: (@Sendable () -> TimeInterval)? = nil,
        ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution = AuthorityTestNetworks.resolver.approvalResolution,
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) -> ExtensionBridge {
        ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL,
            directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(
                clock: clock, systemUptime: systemUptime ?? configurationUptime, continuousTime: continuousTime,
                fileIO: approvalStoreIO(directoryBoundary: rootURL, configure: configureIO),
                ethereumNetworkResolver: ethereumNetworkResolver)
        ))
    }

    func removalStore(
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) -> ExtensionRequestFileStore {
        ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }, systemUptime: configurationUptime,
                fileIO: approvalStoreIO(directoryBoundary: rootURL, configure: configureIO)
            ))
    }

    func networkRepairStore(
        archiveWasCleared: @escaping @Sendable () throws -> Bool = { throw Failure.expectedValue },
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) -> ExtensionRequestFileStore {
        ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(
            messages: .testingEnglish, clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL, configure: configureIO),
            catalogOwnedChainIds: [1, 42_161], customNetworkArchiveWasCleared: archiveWasCleared))
    }

    func removalSnapshot(profileIdentifier: UUID? = nil, host: String = "wallet.example") async throws -> RequestAuthoritySnapshot {
        guard case .snapshot(let snapshot) = await bridge.configurationSnapshot(
            configurationKey: "https://\(host)", profileIdentifier: profileIdentifier
        ) else { throw Failure.expectedValue }
        return snapshot
    }

    func authorityTestAccount() -> WalletAccountDescriptor {
        .init(walletID: "native-store-wallet", coin: .ethereum,
              normalizedAddress: "0x0000000000000000000000000000000000000042", derivationPath: "m/44'/60'/0'/0/0")
    }

    func authorityFixture(_ object: [String: Any]) throws -> Fixture {
        let request = try XCTUnwrap(SafariRequest(json: object))
        let testClock = try XCTUnwrap(clock)
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: object, responseOwner: testDocumentResponseOwner,
            receivedAt: .init(clock: { testClock.date }, monotonicClock: { testClock.instant })
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    func profileFixture(_ fixture: Fixture, profileIdentifier: UUID?) throws -> Fixture {
        if case .ethereum(let body) = fixture.request.body, body.method == .signTransaction {
            try seedTransactionAuthority(configurationKey: fixture.request.configurationKey, profileIdentifier: profileIdentifier)
        }
        var raw = fixture.ingress.canonicalPayload.json
        raw["authority"] = try authorityVersion(fixture.request.configurationKey, profileIdentifier: profileIdentifier).json
        if fixture.ingress.replayOnly { raw["replayOnly"] = true }
        return try authorityFixture(raw)
    }

    func authorityVersion(_ configurationKey: String, profileIdentifier: UUID? = nil) throws -> RequestAuthorityVersion {
        let key = (profileIdentifier?.uuidString ?? "default") + configurationKey
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date }, systemUptime: configurationUptime,
            fileIO: approvalStoreIO(directoryBoundary: rootURL)
        ))
        if case .snapshot(let snapshot) = store.configurationSnapshot(configurationKey: configurationKey, profileIdentifier: profileIdentifier) {
            knownAuthority[key] = snapshot.version
            return snapshot.version
        }
        return try XCTUnwrap(knownAuthority[key])
    }

    func makeFixture(
        id: Int,
        name: String = "ecRecover",
        host: String = "wallet.example",
        configurationKey: String? = nil,
        enqueueAttempt: String? = nil,
        admissionDeadline: Date? = nil,
        message: String = "0x48656c6c6f",
        replayOnly: Bool = false
    ) throws -> Fixture {
        let configurationKey = configurationKey ?? "https://\(host)"
        var object: [String: Any] = [
            "id": id,
            "name": name,
            "provider": "ethereum",
            "host": host,
            "configurationKey": configurationKey,
            "enqueueAttempt": enqueueAttempt ?? attempt(for: id),
            "admissionDeadline": Int(
                (admissionDeadline ?? clock.date.addingTimeInterval(
                    ExtensionBridge.requestTTL
                )).timeIntervalSince1970 * 1_000
            ),
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": try authorityVersion(configurationKey).json,
            "body": [
                "address": "0x0000000000000000000000000000000000000042",
                "object": [(name == "ecRecover" ? "message" : "data"): message],
            ],
        ]
        if replayOnly { object["replayOnly"] = true }
        let request = try XCTUnwrap(SafariRequest(json: object))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request,
            rawObject: object, responseOwner: testDocumentResponseOwner
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    func makeConnectionFixture(id: Int, provider: InpageProvider, host: String) throws -> Fixture {
        let template = try makeFixture(id: id, name: "requestAccounts", host: host)
        var raw = template.ingress.canonicalPayload.json
        raw["provider"] = provider.rawValue
        raw["name"] = provider == .ethereum ? "requestAccounts" : "connect"
        raw["body"] = provider == .ethereum
            ? ["address": "", "chainId": "0x1"]
            : ["publicKey": "", "object": [String: Any]()]
        return try authorityFixture(raw)
    }

    func sameChainFixture(
        id: Int, chainId: String = "0x1", address: String, host: String = "wallet.example"
    ) throws -> Fixture {
        let template = try makeFixture(id: id, name: "switchEthereumChain", host: host)
        var raw = template.ingress.canonicalPayload.json
        raw["body"] = ["address": address, "chainId": chainId, "object": ["chainId": chainId]]
        return try authorityFixture(raw)
    }

    @discardableResult
    func seedTransactionAuthority(configurationKey: String, profileIdentifier: UUID? = nil,
                                          sender: WalletAccountDescriptor? = nil) throws -> String {
        let version = try authorityVersion(configurationKey, profileIdentifier: profileIdentifier)
        let url = profileURL(profileIdentifier)
        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        var origin = origins[configurationKey] as? [String: Any] ?? [
            "revisions": version.revisions.json,
            "ethereumChainId": "0x1",
        ]
        if origin["ethereumAccount"] == nil {
            let accountData = try PropertyListEncoder().encode(sender ?? authorityTestAccount())
            origin["ethereumAccount"] = try PropertyListSerialization.propertyList(from: accountData, format: nil)
            origins[configurationKey] = origin
            profile["origins"] = origins
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: url, options: .atomic)
        }
        return origin["ethereumChainId"] as? String ?? "0x1"
    }

    func makeTransactionFixture(
        id: Int,
        host: String = "wallet.example",
        configurationKey: String? = nil,
        enqueueAttempt: String? = nil,
        admissionDeadline: Date? = nil,
        message: String = "0x",
        replayOnly: Bool = false,
        profileIdentifier: UUID? = nil,
        sender: WalletAccountDescriptor? = nil
    ) throws -> Fixture {
        let configurationKey = configurationKey ?? "https://\(host)"
        let account = sender ?? authorityTestAccount()
        let chainID = try seedTransactionAuthority(configurationKey: configurationKey, profileIdentifier: profileIdentifier, sender: account)
        let template = try makeFixture(
            id: id, host: host, configurationKey: configurationKey,
            enqueueAttempt: enqueueAttempt, admissionDeadline: admissionDeadline,
            message: message, replayOnly: replayOnly
        )
        var raw = template.ingress.canonicalPayload.json
        if let profileIdentifier { raw["authority"] = try authorityVersion(configurationKey, profileIdentifier: profileIdentifier).json }
        raw["name"] = "signTransaction"
        raw["body"] = [
            "address": account.normalizedAddress,
            "chainId": chainID,
            "object": ["from": account.normalizedAddress,
                       "to": "0x0000000000000000000000000000000000000001",
                       "nonce": "0x0", "gas": "0x5208", "gasPrice": "0x1",
                       "value": "0x0", "data": message],
        ]
        if replayOnly { raw["replayOnly"] = true }
        return try authorityFixture(raw)
    }

    func makeManualFixture(
        id: Int,
        enqueueAttempt: String,
        host: String = "wallet.example",
        configurationKey: String = "https://wallet.example",
        admissionDeadline: Date? = nil
    ) throws -> Fixture {
        let object: [String: Any] = [
            "id": id,
            "name": "switchAccount",
            "provider": "unknown",
            "host": host,
            "configurationKey": configurationKey,
            "enqueueAttempt": enqueueAttempt,
            "admissionDeadline": Int(
                (admissionDeadline ?? clock.date.addingTimeInterval(
                    ExtensionBridge.requestTTL
                )).timeIntervalSince1970 * 1_000
            ),
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": try authorityVersion(configurationKey).json,
            "body": [String: Any](),
        ]
        let request = try XCTUnwrap(SafariRequest(json: object))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request,
            rawObject: object, responseOwner: testDocumentResponseOwner
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    func attempt(for id: Int) -> String {
        let suffix = String(id, radix: 16)
        return String(repeating: "0", count: 32 - suffix.count) + suffix
    }

    func accepted(
        _ result: ExtensionBridge.EnqueueResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (
        handle: RequestHandle,
        approvalRequired: Bool,
        revisions: ProviderRevisions,
        admissionKind: ExtensionBridge.AdmissionKind,
        nativeDeliveryNonce: NativeDeliveryNonce
    ) {
        guard case .accepted(
            let handle,
            let approvalRequired,
            let revisions,
            let admissionKind,
            let nativeDeliveryNonce
        ) = result else {
            XCTFail("Expected accepted enqueue", file: file, line: line)
            throw Failure.expectedValue
        }
        return (
            handle,
            approvalRequired,
            revisions.version.revisions,
            admissionKind,
            nativeDeliveryNonce
        )
    }

    func approvalClaim(
        _ result: ExtensionBridge.ApprovalClaimResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> ExtensionBridge.ApprovalClaim {
        guard case .claimed(let claim) = result else {
            XCTFail("Expected claim", file: file, line: line)
            throw Failure.expectedValue
        }
        return claim
    }
}

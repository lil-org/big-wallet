import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

extension StoredRequestTestCase {
    @MainActor
    func authorizeAutomaticNonce(_ nonce: String, id: Int) async throws -> ExtensionBridge.AuthorizeExecutionResult {
        let profile = UUID()
        let fixture = try makeTransactionFixture(id: id, profileIdentifier: profile)
        let admission = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)
        if case .unavailable = admission { return .retryablePersistenceFailure }
        let handle = try accepted(admission).handle
        let result = await bridge.claim(handle: handle)
        if case .unavailable = result { return .retryablePersistenceFailure }
        let claim = try approvalClaim(result)
        XCTAssertTrue(claim.adoptForExecution())
        return try await bridge.authorize(claim: claim, approval: reviewedApproval(claim, automaticNonce: nonce))
    }

    func nonceReservations(in data: Data) throws -> [[String: Any]] {
        let index = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(index["reservations"] as? [[String: Any]])
    }

    func makeNonceReservationBridge(uptime: LockedTestValue<TimeInterval>) -> ExtensionBridge {
        configurationUptime = { uptime.value }
        return makeBridge(clock: { [clock = clock!] in clock.date })
    }

    var defaultProfileURL: URL {
        profileURL(nil)
    }

    var revocationLedgerURL: URL {
        rootURL.appendingPathComponent("wallet-authority-revocations.state")
    }

    func storedRevocationLedger() throws -> WalletAuthorityRevocationLedger {
        try XCTUnwrap(WalletAuthorityRevocationLedger.decode(Data(contentsOf: revocationLedgerURL)))
    }

    func profileURL(_ profileIdentifier: UUID?) -> URL {
        let name = profileIdentifier?.uuidString.lowercased() ?? "default"
        return rootURL
            .appendingPathComponent("profiles-v10", isDirectory: true)
            .appendingPathComponent(name)
            .appendingPathExtension("state")
    }

    func operationLockURL(_ handle: RequestHandle) -> URL {
        let profile = handle.profileIdentifier?.uuidString.lowercased() ?? "default"
        return rootURL
            .appendingPathComponent("operation-locks-v10", isDirectory: true)
            .appendingPathComponent("\(profile)-\(handle.token.rawValue)")
            .appendingPathExtension("lock")
    }

    func mutateStoredPermissions(
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        var profile = try storedProfile()
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        try mutation(&origins)
        profile["origins"] = origins
        let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
        try data.write(to: defaultProfileURL, options: .atomic)
    }

    func mutateFirstStoredRecord(
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        var profile = try storedProfile()
        var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        guard !records.isEmpty else { throw Failure.expectedValue }
        try mutation(&records[0])
        profile["records"] = records
        let data = try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .binary,
            options: 0
        )
        try data.write(to: defaultProfileURL, options: .atomic)
    }

    func bodyData(for ingress: ExtensionBridge.Ingress) throws -> Data {
        let object = ingress.canonicalPayload.json
        return try XCTUnwrap(ExtensionBridge.payloadData(try XCTUnwrap(object["body"] as? [String: Any]), options: [.sortedKeys]))
    }

    func firstStoredState(_ name: String) throws -> [String: Any] {
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        let state = try XCTUnwrap(records.first?["state"] as? [String: Any])
        return try XCTUnwrap(state[name] as? [String: Any])
    }

    func assertStoredProfileUnavailableAndUnchanged(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let original = try Data(contentsOf: defaultProfileURL)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .unavailable = await observer.list(profileIdentifier: nil) else {
            return XCTFail("Expected malformed profile to be unavailable", file: file, line: line)
        }
        guard case .unavailable = await observer.enqueue(
            ingress: try makeFixture(id: 734, name: "requestAccounts").ingress,
            profileIdentifier: nil
        ) else {
            return XCTFail("Expected admission to preserve malformed profile", file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original, file: file, line: line)
    }

    func mutateFirstStoredState(
        _ name: String,
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        try mutateFirstStoredRecord { record in
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var payload = try XCTUnwrap(state[name] as? [String: Any])
            try mutation(&payload)
            state[name] = payload
            record["state"] = state
        }
    }

    func storedProfile() throws -> [String: Any] {
        let data = try Data(contentsOf: defaultProfileURL)
        return try XCTUnwrap(PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any])
    }
}

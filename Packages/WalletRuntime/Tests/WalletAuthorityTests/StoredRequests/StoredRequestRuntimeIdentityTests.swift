import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

#if os(macOS)
final class StoredRequestRuntimeIdentityTests: StoredRequestTestCase {
    func testExpectedRuntimeRefreshesAfterBundleReplacement() throws {
        let bundleURL = try makeAmbientBundle(name: "Installed", build: "148")
        let previous = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))
        XCTAssertTrue(previous.installedVersionMatches)

        let replacementURL = try makeAmbientBundle(name: "Replacement", build: "149")
        try FileManager.default.removeItem(at: bundleURL)
        try FileManager.default.moveItem(at: replacementURL, to: bundleURL)

        XCTAssertFalse(previous.installedVersionMatches)
        let current = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))
        XCTAssertEqual(current.version, .init(marketing: "1.0.99", build: "149"))
        XCTAssertTrue(current.installedVersionMatches)
    }

    @MainActor
    func testCurrentRuntimeIdentityRoundTripsItsWorkflowAndInstalledVersion() throws {
        let bundleURL = try makeAmbientBundle(name: "Current", build: "148")
        let identity = try XCTUnwrap(AmbientRuntimeIdentity.current(
            bundle: try XCTUnwrap(Bundle(url: bundleURL)),
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            launchedAt: Date(timeIntervalSince1970: 9_001)
        ))
        XCTAssertEqual(identity.workflowVersion, ExtensionBridge.workflowVersion)
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier, directoryURL: directoryURL
        ), identity)
        XCTAssertTrue(identity.isCompatible(
            withWorkflowVersion: ExtensionBridge.workflowVersion, expectedVersion: identity.version
        ))
    }

    func testRuntimeIdentityRejectsMalformedWorkflowVersions() throws {
        let bundleURL = try makeAmbientBundle(name: "Invalid", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 792, bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_001)
        )
        let original = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(identity)
        ) as? [String: Any])
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let invalidValues: [Any?] = [nil, 0, -1, "4", NSNull(), true, 1.5]
        for value in invalidValues {
            var json = original
            json["workflowVersion"] = value
            try JSONSerialization.data(withJSONObject: json).write(
                to: directoryURL.appendingPathComponent("792.json"), options: .atomic
            )
            XCTAssertNil(AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier, directoryURL: directoryURL
            ))
        }
    }

    func testRuntimeIdentityLoadsMismatchedWorkflowForRejection() throws {
        let bundleURL = try makeAmbientBundle(name: "Protocol", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 791,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 1_789_118_464.514548),
            workflowVersion:
                ExtensionBridge.workflowVersion + 1
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(identity).write(
            to: directoryURL.appendingPathComponent("791.json"),
            options: .atomic
        )
        XCTAssertEqual(
            AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier,
                directoryURL: directoryURL
            ),
            identity
        )
        XCTAssertFalse(identity.isCompatible(
            withWorkflowVersion: ExtensionBridge.workflowVersion, expectedVersion: identity.version
        ))
    }

    @MainActor
    func testRuntimeIdentityPersistenceReportsWriteFailure() throws {
        let bundleURL = try makeAmbientBundle(name: "Persist", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_001)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")

        try Data("occupied".utf8).write(to: directoryURL)
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
        try FileManager.default.removeItem(at: directoryURL)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o500]
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directoryURL.path
            )
        }
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ), identity)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directoryURL.path),
            ["\(identity.processIdentifier).json"]
        )
    }

    @MainActor
    func testRuntimeIdentityClearReportsRemovalFailureAndRetries() throws {
        let bundleURL = try makeAmbientBundle(name: "Clear", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_002)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: directoryURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directoryURL.path
            )
        }
        XCTAssertFalse(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ), identity)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
    }

    @MainActor
    func testRuntimeIdentityClearPreservesReplacementInstance() throws {
        let bundleURL = try makeAmbientBundle(name: "Replaced", build: "148")
        let original = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_003)
        )
        let replacement = try runtimeIdentity(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(original.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: original.processIdentifier,
            directoryURL: directoryURL
        ), original)
        XCTAssertTrue(replacement.persistForCurrentProcess(directoryURL: directoryURL))

        XCTAssertFalse(original.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: original.processIdentifier,
            directoryURL: directoryURL
        ), replacement)
        XCTAssertTrue(replacement.clearForCurrentProcess(directoryURL: directoryURL))
    }

    @MainActor
    func testRuntimeIdentityMutationsRejectAnotherProcess() throws {
        let bundleURL = try makeAmbientBundle(name: "Foreign", build: "148")
        let processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier == 1 ? 2 : 1
        let identity = try runtimeIdentity(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryURL.path))
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(identity).write(
            to: directoryURL.appendingPathComponent("\(processIdentifier).json"),
            options: .atomic
        )
        XCTAssertFalse(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: processIdentifier,
            directoryURL: directoryURL
        ), identity)
    }

    @MainActor
    func testRuntimeIdentityClearDoesNotCreateMissingDirectory() throws {
        let bundleURL = try makeAmbientBundle(name: "Missing", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryURL.path))
    }

    func testRuntimeIdentityRejectsMalformedAndMismatchedFiles() throws {
        let bundleURL = try makeAmbientBundle(name: "Invalid", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 795,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_005)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let fileURL = directoryURL.appendingPathComponent("795.json")
        let data = try JSONEncoder().encode(identity)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object["processIdentifier"] = 796
        let wrongPID = try JSONSerialization.data(withJSONObject: object)
        object["processIdentifier"] = 795
        object["bundlePath"] = "/not-an-app"
        let invalidIdentity = try JSONSerialization.data(withJSONObject: object)

        for invalid in [
            Data(), Data("{".utf8), Data(repeating: 0x20, count: 4_097),
            wrongPID, invalidIdentity,
        ] {
            try invalid.write(to: fileURL, options: .atomic)
            XCTAssertNil(AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier,
                directoryURL: directoryURL
            ))
        }
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: 0,
            directoryURL: directoryURL
        ))
    }

    func testRuntimeIdentityRejectsUnreadableOrUnsafeFiles() throws {
        let bundleURL = try makeAmbientBundle(name: "Unreadable", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 796,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_006)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let fileURL = directoryURL.appendingPathComponent("796.json")
        try JSONEncoder().encode(identity).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0],
            ofItemAtPath: fileURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        }
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createSymbolicLink(
            at: fileURL,
            withDestinationURL: directoryURL.appendingPathComponent("missing")
        )
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
    }

    func testRuntimeIdentityReturnsNilForMissingFile() throws {
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: 797,
            directoryURL: directoryURL
        ))
    }
}
#endif

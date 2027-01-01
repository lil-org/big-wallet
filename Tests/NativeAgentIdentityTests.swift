#if os(macOS)
import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class NativeAgentIdentityTests: XCTestCase {
    func testNativeAgentConfirmationUsesProcessStartWhenLaunchDateIsNil() async throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let processIdentifier = Int32(8_108)
        let processStartDate = Date(timeIntervalSince1970: 3_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            launchDate: processStartDate
        )
        let validRuntime = NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: processStartDate,
            isRunning: { true }
        )
        let reusedPIDRuntime = NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: processStartDate.addingTimeInterval(1),
            isRunning: { true }
        )

        let confirmed = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("Confirmation must not validate code")
                return false
            },
            helpers: { [validRuntime] },
            identity: { _ in identity }
        )).isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: UInt64.max
        )
        XCTAssertTrue(confirmed)
        let replaced = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("A replaced process must not reach code verification")
                return true
            },
            helpers: { [reusedPIDRuntime] },
            identity: { _ in identity }
        )).isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: UInt64.max
        )
        XCTAssertFalse(replaced)
    }

    func testNativeAgentQuitDoesNotTargetReusedProcessIdentifier() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertTrue(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_111,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in
                capturedStartDate.addingTimeInterval(1)
            },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentQuitTargetsOnlyTheRevalidatedProcess() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertTrue(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_112,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in capturedStartDate },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertEqual(targetedProcessIdentifier, 8_112)
    }

    func testNativeAgentCannotQuitWithoutCapturedProcessStart() {
        var targetedProcessIdentifier: Int32?

        XCTAssertFalse(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_115,
            capturedStartDate: nil,
            runningProcessStartDate: { _ in Date() },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentFailsClosedWhenProcessStartLookupBecomesUnavailable() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertFalse(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_114,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in nil },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertTrue(NativeAgentRuntime.runtimeProcessIsRunning(
            processIdentifier: 8_114,
            capturedStartDate: capturedStartDate,
            isTerminated: false,
            runningProcessStartDate: { _ in nil }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentTreatsUnidentifiedLiveProcessAsRunning() {
        XCTAssertTrue(NativeAgentRuntime.runtimeProcessIsRunning(
            processIdentifier: 8_113,
            capturedStartDate: nil,
            isTerminated: false,
            runningProcessStartDate: { _ in nil }
        ))
    }

    func testRuntimeIdentityRejectsLaunchDateWithoutProcessStart() throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let launchedAt = Date(timeIntervalSince1970: 4_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: 8_109,
            bundleURL: bundleURL,
            launchDate: launchedAt
        )

        XCTAssertFalse(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in nil }
        ))
    }

    func testRuntimeIdentityPrefersLiveProcessStartOverLaunchDate() throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let launchedAt = Date(timeIntervalSince1970: 5_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: 8_110,
            bundleURL: bundleURL,
            launchDate: launchedAt
        )

        XCTAssertFalse(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in
                launchedAt.addingTimeInterval(1)
            }
        ))
        XCTAssertTrue(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in launchedAt }
        ))
    }

    func testNativeAgentLaunchConfigurationIsPrivateAndCopyIsolated() {
        let configuration = NativeAgentRuntime.applicationLaunchConfiguration()

        XCTAssertTrue(configuration.activates)
        XCTAssertFalse(configuration.addsToRecentItems)
        XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
        XCTAssertFalse(configuration.createsNewApplicationInstance)
    }

    func testSafariSandboxAllowsAppleEventsOnlyToAmbient() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent(
            "Safari macOS/Safari.entitlements"
        ))
        let entitlements = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                format: nil
            ) as? [String: Any]
        )

        XCTAssertEqual(
            entitlements[
                "com.apple.security.temporary-exception.apple-events"
            ] as? [String],
            ["org.lil.wallet.ambient"]
        )

        let infoData = try Data(contentsOf: root.appendingPathComponent(
            "Safari macOS/Info.plist"
        ))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: infoData,
                format: nil
            ) as? [String: Any]
        )
        XCTAssertFalse(
            (info["NSAppleEventsUsageDescription"] as? String)?.isEmpty ?? true
        )
    }
}

private func makePopupLauncherBundle(build: String = "148") throws -> URL {
    let bundleURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("popup-launcher-\(UUID().uuidString)")
        .appendingPathExtension("app")
    let contentsURL = bundleURL.appendingPathComponent(
        "Contents",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: contentsURL,
        withIntermediateDirectories: true
    )
    let info: [String: Any] = [
        "CFBundleIdentifier": "org.lil.wallet.ambient",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0.99",
        "CFBundleVersion": build,
    ]
    let data = try PropertyListSerialization.data(
        fromPropertyList: info,
        format: .xml,
        options: 0
    )
    try data.write(
        to: contentsURL.appendingPathComponent("Info.plist"),
        options: .atomic
    )
    return bundleURL
}

private func popupLauncherRuntimeIdentity(
    processIdentifier: Int32,
    bundleURL: URL,
    launchDate: Date
) throws -> AmbientRuntimeIdentity {
    AmbientRuntimeIdentity(
        instanceIdentifier: UUID(),
        processIdentifier: processIdentifier,
        bundlePath: bundleURL.standardizedFileURL.path,
        version: try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: bundleURL)
        ),
        workflowVersion: ExtensionBridge.workflowVersion,
        launchedAt: launchDate
    )
}
#endif

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

#if os(macOS)
final class StoredRequestAgentLaunchTests: StoredRequestTestCase {
    @MainActor
    func testNativeAgentResolutionDoesNotVerifyBeforeAProcessAction() async throws {
        let currentURL = try makeAmbientBundle(name: "Unlaunched", build: "149")
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("Selecting a candidate must leave verification to launch")
                    return false
                },
                helpers: { [] },
                identity: { _ in nil }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
    }

    @MainActor
    func testNativeAgentUnknownRuntimePollsVerifyOnlyBeforeQuit() async throws {
        let currentURL = try makeAmbientBundle(name: "Starting", build: "149")
        let uptime = LockedTestValue<UInt64>(0)
        let isRunning = LockedTestValue(true)
        let verifications = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTAssertGreaterThanOrEqual(uptime.value, 1_000_000_000)
                    verifications.withValue { $0 += 1 }
                    return true
                },
                helpers: {
                    isRunning.value
                        ? [
                            self.runtimeHelper(
                                processIdentifier: 798,
                                bundleURL: currentURL,
                                launchDate: Date(timeIntervalSince1970: 9_000),
                                isRunning: { isRunning.value },
                                requestQuit: {
                                    XCTAssertEqual(verifications.value, 1)
                                    quitCount.withValue { $0 += 1 }
                                    isRunning.value = false
                                    return true
                                }
                            )
                        ] : []
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
        XCTAssertEqual(verifications.value, 1)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionRevalidatesRetirementAfterSuspension() async throws {
        let currentURL = try makeAmbientBundle(name: "Retirement Passes", build: "149")
        let launchDate = Date(timeIntervalSince1970: 9_500)
        let processIdentifiers: [Int32] = [861, 862, 863, 864]
        let identities = try Dictionary(
            uniqueKeysWithValues: processIdentifiers.map {
                (
                    $0,
                    try runtimeIdentity(
                        processIdentifier: $0,
                        bundleURL: currentURL,
                        launchDate: launchDate,
                        workflowVersion: ExtensionBridge.workflowVersion + 1
                    )
                )
            })
        let pass = LockedTestValue(0)
        let verifiedPasses = LockedTestValue([Int]())
        var retiredProcesses = [Int32]()
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { url in
                    XCTAssertEqual(url, currentURL)
                    verifiedPasses.withValue { $0.append(pass.value) }
                    return true
                },
                helpers: {
                    guard pass.value < 2 else { return [] }
                    return processIdentifiers[(pass.value * 2)..<(pass.value * 2 + 2)].map { processIdentifier in
                        self.runtimeHelper(
                            processIdentifier: processIdentifier,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                XCTAssertEqual(verifiedPasses.value, Array(0...pass.value))
                                retiredProcesses.append(processIdentifier)
                                return true
                            }
                        )
                    }
                },
                identity: { identities[$0] },
                sleepUntil: { _ in pass.withValue { $0 += 1 } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
        XCTAssertEqual(verifiedPasses.value, [0, 1])
        XCTAssertEqual(retiredProcesses, processIdentifiers)
    }

    @MainActor
    func testNativeAgentResolutionIgnoresOtherPaths() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "148")
        let otherURL = try makeAmbientBundle(name: "Other", build: "149")
        let launchDate = Date(timeIntervalSince1970: 10_000)
        let identities = [
            Int32(801): try runtimeIdentity(
                processIdentifier: 801,
                bundleURL: currentURL,
                launchDate: launchDate
            ),
            Int32(802): try runtimeIdentity(
                processIdentifier: 802,
                bundleURL: otherURL,
                launchDate: launchDate
            ),
        ]
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == currentURL },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 801,
                            bundleURL: currentURL,
                            launchDate: launchDate
                        ),
                        self.runtimeHelper(
                            processIdentifier: 802,
                            bundleURL: otherURL,
                            launchDate: launchDate
                        ),
                    ]
                },
                identity: { identities[$0] }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let runtimeInstanceIdentifier
            ) = selected
        else { return XCTFail("Expected running target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, 801)
        XCTAssertEqual(
            runtimeInstanceIdentifier,
            identities[801]?.instanceIdentifier
        )
    }

    @MainActor
    func testNativeAgentResolutionFailsClosedWhenUnknownRetirementIsRefused()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Unknown", build: "148")
        let uptime = LockedTestValue<UInt64>(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 811,
                            bundleURL: currentURL,
                            launchDate: Date(timeIntervalSince1970: 11_000),
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return false
                            }
                        )
                    ]
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertNil(selected)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionLaunchesAfterLegacyRuntimeExits() async throws {
        let currentURL = try makeAmbientBundle(name: "Legacy", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_500)
        let uptime = LockedTestValue<UInt64>(0)
        let isLegacyRunning = LockedTestValue(true)
        let requestCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isLegacyRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 812,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isLegacyRunning.value },
                            requestQuit: {
                                requestCount.withValue { $0 += 1 }
                                isLegacyRunning.value = false
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(requestCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionAllowsNewRuntimeToPublishIdentity() async throws {
        let currentURL = try makeAmbientBundle(name: "Starting", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_600)
        let identity = try runtimeIdentity(
            processIdentifier: 813,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let uptime = LockedTestValue<UInt64>(0)
        var publishedIdentity: AmbientRuntimeIdentity?
        let isRunning = LockedTestValue(true)
        let identityReadCount = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 813,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                isRunning.value = false
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in
                    identityReadCount.withValue { $0 += 1 }
                    if uptime.value >= 350_000_000 {
                        publishedIdentity = identity
                    }
                    return publishedIdentity
                },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let instanceIdentifier
            ) = selected
        else { return XCTFail("Expected running helper target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, identity.processIdentifier)
        XCTAssertEqual(instanceIdentifier, identity.instanceIdentifier)
        XCTAssertGreaterThan(identityReadCount.value, 5)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionRechecksIdentityBeforeUnknownRetirement()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Boundary", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_650)
        let identity = try runtimeIdentity(
            processIdentifier: 817,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let uptime = LockedTestValue<UInt64>(0)
        let boundaryReadCount = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 817,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in
                    guard uptime.value >= 1_000_000_000 else { return nil }
                    boundaryReadCount.withValue { $0 += 1 }
                    return boundaryReadCount.value > 1 ? identity : nil
                },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                _,
                let processIdentifier,
                let instanceIdentifier
            ) = selected
        else { return XCTFail("Expected running helper target") }
        XCTAssertEqual(processIdentifier, identity.processIdentifier)
        XCTAssertEqual(instanceIdentifier, identity.instanceIdentifier)
        XCTAssertEqual(boundaryReadCount.value, 2)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionPreservesUnknownOtherPath() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 814,
                            bundleURL: otherURL,
                            launchDate: Date(timeIntervalSince1970: 11_700),
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in nil }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testUnknownSamePathRetirementPreservesUnknownOtherPath()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let launchDate = Date(timeIntervalSince1970: 11_800)
        let uptime = LockedTestValue<UInt64>(0)
        let samePathIsRunning = LockedTestValue(true)
        let samePathQuitCount = LockedTestValue(0)
        let otherPathQuitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    var result = [
                        self.runtimeHelper(
                            processIdentifier: 815,
                            bundleURL: otherURL,
                            launchDate: launchDate,
                            requestQuit: {
                                otherPathQuitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                    if samePathIsRunning.value {
                        result.append(
                            self.runtimeHelper(
                                processIdentifier: 816,
                                bundleURL: currentURL,
                                launchDate: launchDate,
                                isRunning: { samePathIsRunning.value },
                                requestQuit: {
                                    samePathQuitCount.withValue { $0 += 1 }
                                    samePathIsRunning.value = false
                                    return true
                                }
                            ))
                    }
                    return result
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(samePathQuitCount.value, 1)
        XCTAssertEqual(otherPathQuitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionRetiresIncompatibleRuntimeBeforeLaunch() async throws {
        let currentURL = try makeAmbientBundle(name: "Incompatible", build: "148")
        let launchDate = Date(timeIntervalSince1970: 12_000)
        let identity = try runtimeIdentity(
            processIdentifier: 821,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let isRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 821,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isRunning.value },
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in identity },
                sleepUntil: { _ in isRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected launch target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionTargetsCompatibleSamePathRuntime() async throws {
        let currentURL = try makeAmbientBundle(name: "Mixed", build: "148")
        let launchDate = Date(timeIntervalSince1970: 13_000)
        let compatible = try runtimeIdentity(
            processIdentifier: 831,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let incompatible = try runtimeIdentity(
            processIdentifier: 832,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let incompatibleIsRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    var result = [
                        self.runtimeHelper(
                            processIdentifier: 831,
                            bundleURL: currentURL,
                            launchDate: launchDate
                        )
                    ]
                    if incompatibleIsRunning.value {
                        result.append(
                            self.runtimeHelper(
                                processIdentifier: 832,
                                bundleURL: currentURL,
                                launchDate: launchDate,
                                isRunning: { incompatibleIsRunning.value },
                                requestQuit: {
                                    quitCount.withValue { $0 += 1 }
                                    return true
                                }
                            ))
                    }
                    return result
                },
                identity: { processIdentifier in
                    processIdentifier == 831 ? compatible : incompatible
                },
                sleepUntil: { _ in incompatibleIsRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let runtimeInstanceIdentifier
            ) = selected
        else { return XCTFail("Expected running target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, 831)
        XCTAssertEqual(
            runtimeInstanceIdentifier,
            compatible.instanceIdentifier
        )
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionRejectsOldBuildAtCurrentPath() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let oldURL = try makeAmbientBundle(name: "Old", build: "148")
        let launchDate = Date(timeIntervalSince1970: 13_500)
        let identity = AmbientRuntimeIdentity(
            instanceIdentifier: UUID(),
            processIdentifier: 833,
            bundlePath: currentURL.standardizedFileURL.path,
            version: try XCTUnwrap(
                AmbientRuntimeIdentity.bundleVersion(at: oldURL)
            ),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: launchDate
        )
        let isRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)

        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 833,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isRunning.value },
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in identity },
                sleepUntil: { _ in isRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected a fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionFailsClosedWhenRetirementIsRefused()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Refuses Quit", build: "149")
        let launchDate = Date(timeIntervalSince1970: 13_550)
        let identity = try runtimeIdentity(
            processIdentifier: 835,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let quitCount = LockedTestValue(0)

        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 835,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return false
                            }
                        )
                    ]
                },
                identity: { _ in identity }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertNil(selected)
        XCTAssertEqual(quitCount.value, 1)
    }

    func testNativeAgentCompatibilityRejectsReceiptOwnerAtOtherPath()
        throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 834,
            bundleURL: otherURL,
            launchDate: Date(timeIntervalSince1970: 13_600)
        )

        XCTAssertFalse(try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: expectedURL)).isCompatible(
            identity, runtimeURL: otherURL
        ))
        XCTAssertTrue(try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: otherURL)).isCompatible(
            identity, runtimeURL: otherURL
        ))
    }

    @MainActor
    func testReceiptObservationUsesExactProcessIdentity() async throws {
        let url = try makeAmbientBundle(name: "Receipt Identity", build: "149")
        let original = try runtimeIdentity(
            processIdentifier: 844, bundleURL: url,
            launchDate: Date(timeIntervalSince1970: 14_000)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try XCTUnwrap(original.nativeDeliveryOwner)
        )
        for scenario in ["missing", "terminated", "reused", "unreadableStart", "unreadableIdentity", "differentIdentity"] {
            var lookups = [Int32]()
            let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in XCTFail("Unconfirmed owners must not verify signatures"); return false },
                helper: { pid in
                    lookups.append(pid)
                    guard scenario != "missing" else { return nil }
                    return NativeAgentLauncher.RuntimeHelper(
                        processIdentifier: pid,
                        bundleURL: url,
                        processStartDate: scenario == "unreadableStart" ? nil : original.launchedAt.addingTimeInterval(scenario == "reused" ? 1 : 0),
                        isRunning: { scenario != "terminated" },
                        requestQuit: { XCTFail("Unverified owners must not be quit"); return false }
                    )
                },
                identity: { _ in
                    if scenario == "unreadableIdentity" { return nil }
                    return AmbientRuntimeIdentity(
                        instanceIdentifier: scenario == "differentIdentity" ? UUID() : original.instanceIdentifier,
                        processIdentifier: original.processIdentifier,
                        bundlePath: original.bundlePath,
                        version: original.version,
                        workflowVersion: original.workflowVersion,
                        launchedAt: original.launchedAt
                    )
                }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: url, version: original.version)
            )
            XCTAssertEqual(lookups, [original.processIdentifier])
            if ["missing", "terminated", "reused"].contains(scenario) {
                guard case .absent = status else { XCTFail("Expected absent: \(scenario)"); continue }
            } else {
                guard case .unidentified = status else { XCTFail("Expected indeterminate: \(scenario)"); continue }
            }
        }
    }

    @MainActor
    func testCompatibleRuntimeObservationsNeverVerifyCode() throws {
        let bundleURL = try makeAmbientBundle(name: "Observed Runtime", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: identity.launchedAt
        )
        let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
            helperURL: { bundleURL },
            validate: { _ in
                XCTFail("Observation must not verify code")
                return false
            },
            helpers: { [helper] },
            helper: { _ in helper },
            identity: { _ in identity }
        ))
        let owner = try XCTUnwrap(identity.nativeDeliveryOwner)
        let expected = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))

        for _ in 0..<3 {
            guard case .compatible(let observed) = launcher.observe(owner: owner) else {
                return XCTFail("Expected compatible receipt owner")
            }
            XCTAssertEqual(observed.identity, identity)
            XCTAssertTrue(launcher.isConfirmed(expected, deadline: UInt64.max))
        }
    }

    @MainActor
    func testRuntimeObservationRechecksIdentityBeforeReportingCompatibility() throws {
        let bundleURL = try makeAmbientBundle(name: "Changing Observed Runtime", build: "149")
        let original = try runtimeIdentity(
            processIdentifier: 849,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let replacement = try runtimeIdentity(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: original.launchedAt
        )
        let helper = runtimeHelper(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: original.launchedAt
        )
        let owner = try XCTUnwrap(original.nativeDeliveryOwner)
        let expected = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))

        for confirm in [false, true] {
            let identityReads = LockedTestValue(0)
            let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("Observation must not verify code")
                    return false
                },
                helpers: { [helper] },
                helper: { _ in helper },
                identity: { _ in
                    identityReads.withValue { $0 += 1 }
                    return identityReads.value == 1 ? original : replacement
                }
            ))

            if confirm {
                XCTAssertFalse(launcher.isConfirmed(expected, deadline: UInt64.max))
            } else {
                guard case .unidentified = launcher.observe(owner: owner, expected: expected) else {
                    return XCTFail("A changed runtime must not retain ownership")
                }
            }
            XCTAssertEqual(identityReads.value, 2)
        }
    }

    @MainActor
    func testRuntimeConfirmationStopsAtDeadlineDuringObservation() throws {
        let bundleURL = try makeAmbientBundle(name: "Confirmation Deadline", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 850,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: identity.launchedAt
        )
        let uptime = LockedTestValue<UInt64>(0)
        let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("Observation must not verify code")
                return false
            },
            helpers: { [helper] },
            identity: { _ in
                uptime.value = 50_000_000
                return identity
            },
            uptime: { uptime.value }
        ))

        XCTAssertFalse(launcher.isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: 50_000_000
        ))
    }

    @MainActor
    func testRuntimeRetirementVerificationRechecksIdentityAfterCodeVerification() async throws {
        let bundleURL = try makeAmbientBundle(name: "Replaced During Verification", build: "149")
        let launchDate = Date(timeIntervalSince1970: 14_100)
        let original = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let replacement = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let helper = runtimeHelper(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        var identity = original
        let verifications = LockedTestValue(0)
        let entered = expectation(description: "runtime verification suspended")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        let verification = Task {
            await NativeAgentLauncher(dependencies: launcherTestDependencies(
                helperURL: { bundleURL },
                validate: { _ in
                    verifications.withValue { $0 += 1 }
                    entered.fulfill()
                    await release.wait()
                    return true
                },
                identity: { _ in identity }
            )).verifiedExpectedRuntime(for: .init(helper: helper, identity: original))
        }
        await fulfillment(of: [entered], timeout: 2)
        identity = replacement
        release.resolve(())
        let verified = await verification.value

        XCTAssertNil(verified)
        XCTAssertEqual(verifications.value, 1)
    }

    @MainActor
    func testRuntimeObservationRejectsAnInstalledVersionDifferentFromCapturedVersion() throws {
        let bundleURL = try makeAmbientBundle(name: "Updated Since Capture", build: "149")
        let launchDate = Date(timeIntervalSince1970: 14_150)
        let identity = AmbientRuntimeIdentity(
            instanceIdentifier: UUID(),
            processIdentifier: 848,
            bundlePath: bundleURL.path,
            version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: launchDate
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let verifications = LockedTestValue(0)
        let validate: @MainActor @Sendable (URL) async -> Bool = { url in
            XCTAssertEqual(url, bundleURL)
            verifications.withValue { $0 += 1 }
            return true
        }
        let confirmed = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: validate,
            helpers: { [helper] },
            identity: { _ in identity }
        )).isConfirmed(
            .init(url: bundleURL, version: identity.version),
            deadline: UInt64.max
        )
        XCTAssertFalse(confirmed)
        XCTAssertEqual(verifications.value, 0)

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: validate,
                helper: { pid in
                ([helper]).first { $0.processIdentifier == pid }
            },
                identity: { _ in identity }
            )).observe(
                owner: try XCTUnwrap(identity.nativeDeliveryOwner),
                expected: .init(url: bundleURL, version: identity.version)
            )
        guard case .unidentified = status else {
            return XCTFail("An updated installed bundle must invalidate captured compatibility")
        }
        XCTAssertEqual(verifications.value, 0)
    }

    @MainActor
    func testReceiptOwnerMetadataIgnoresUnidentifiedOtherPath() async throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: expectedURL)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try nativeDeliveryOwner(runtime: UUID(), bundleURL: expectedURL)
        )

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == expectedURL },
                helper: { pid in
                ([self.runtimeHelper(
                    processIdentifier: 836,
                    bundleURL: otherURL,
                    launchDate: Date(timeIntervalSince1970: 13_700)
                )]).first { $0.processIdentifier == pid }
            },
                identity: { _ in nil }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: expectedURL, version: version)
            )

        guard case .absent = status else {
            return XCTFail("Unrelated helper must not fence recovery")
        }
    }

    @MainActor
    func testReceiptOwnerMetadataRetainsTrueUnknownOwnerAmbiguity() async throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: expectedURL)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try nativeDeliveryOwner(runtime: UUID(), bundleURL: expectedURL)
        )

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == expectedURL },
                helper: { pid in
                ([self.runtimeHelper(
                    processIdentifier: receipt.owner.processIdentifier,
                    bundleURL: expectedURL,
                    launchDate: receipt.owner.processStartDate
                )]).first { $0.processIdentifier == pid }
            },
                identity: { _ in nil }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: expectedURL, version: version)
            )

        guard case .unidentified = status else {
            return XCTFail("Possible owner must remain ambiguous")
        }
    }

    @MainActor
    func testNativeAgentResolutionStopsWhenClockReachesDeadlineBetweenChecks() async throws {
        let helperURL = try makeAmbientBundle(name: "Resolution Deadline Boundary", build: "148")
        let uptime = LockedTestValue<UInt64>(0)
        let helperReads = LockedTestValue(0)
        let target = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("An expired resolution must not validate a helper")
                    return false
                },
                helpers: {
                    helperReads.withValue { $0 += 1 }
                    uptime.value = 50_000_000
                    return []
                },
                identity: { _ in nil },
                uptime: {
                    uptime.value
                },
                sleepUntil: { _ in XCTFail("An expired resolution must not sleep") }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: helperURL)),
            deadline: 50_000_000
        )
        XCTAssertNil(target)
        XCTAssertEqual(helperReads.value, 1)
    }

    private func nativeDeliveryOwner(
        runtime: UUID = UUID(),
        bundleURL: URL
    ) throws -> NativeDeliveryOwner {
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: bundleURL)
        )
        return try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: runtime,
            processIdentifier: 42,
            processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
            bundleURL: bundleURL,
            marketingVersion: version.marketing,
            buildVersion: version.build
        ))
    }

    private func runtimeHelper(
        processIdentifier: Int32,
        bundleURL: URL,
        launchDate: Date,
        isRunning: @escaping @MainActor @Sendable () -> Bool = { true },
        requestQuit: @escaping @MainActor @Sendable () -> Bool = { false }
    ) -> NativeAgentLauncher.RuntimeHelper {
        NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: launchDate,
            isRunning: isRunning,
            requestQuit: requestQuit
        )
    }
}
#endif

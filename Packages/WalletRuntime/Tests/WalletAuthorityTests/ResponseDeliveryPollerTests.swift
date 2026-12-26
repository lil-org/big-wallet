import WalletDomain
import Foundation
import XCTest
@testable import WalletAuthority
@testable import WalletFlows
import WalletRuntimeTestSupport

@MainActor
final class ResponseDeliveryPollerTests: XCTestCase {
    private let modes: [ResponseMaintenance] = [.none, .interactive]
    private nonisolated let configurationKey = "https://wallet.example"

    private nonisolated static func unexpectedRecovery(_ handle: RequestHandle, _ key: String, _ access: NativeRequestContext.ResponseAccess) -> ExtensionBridge.ResponseReadResult {
        XCTFail("Unexpected nonce journal recovery")
        return .unavailable
    }

    func testEachModeForwardsTheExactIdentityAndPreparesOnlyAfterReadiness() async {
        let expectedConfigurationKey = configurationKey
        let document = NativeRequestContext.DocumentIdentity(tabID: 7, frameID: 0,
            documentID: nil, documentSession: String(repeating: "a", count: 32))
        let access = NativeRequestContext.ResponseAccess.document(document)
        for mode in modes {
            let handle = makeHandle()
            let expected = delivery(handle)
            let calls = LockedTestValue([String]())
            let poller = ResponseDeliveryPoller(
                authorize: { receivedHandle, key, receivedAccess in
                    XCTAssertEqual(receivedHandle, handle)
                    XCTAssertEqual(key, expectedConfigurationKey)
                    XCTAssertEqual(receivedAccess, access)
                    calls.withValue { $0.append("authorize") }
                    return .authorized
                },
                responseStatus: { receivedHandle, key, receivedAccess in
                    XCTAssertEqual(receivedHandle, handle)
                    XCTAssertEqual(key, expectedConfigurationKey)
                    XCTAssertEqual(receivedAccess, access)
                    calls.withValue { $0.append("status") }
                    return .ready
                },
                maintain: { receivedHandle, key, receivedMode, receivedAccess in
                    XCTAssertEqual(receivedHandle, handle)
                    XCTAssertEqual(key, expectedConfigurationKey)
                    XCTAssertEqual(receivedMode, mode)
                    XCTAssertEqual(receivedAccess, access)
                    calls.withValue { $0.append("maintain:\(receivedMode.rawValue)") }
                    return .ready
                },
                prepareDelivery: { receivedHandle, key, receivedDocument in
                    XCTAssertEqual(receivedHandle, handle)
                    XCTAssertEqual(key, expectedConfigurationKey)
                    XCTAssertEqual(receivedDocument, document)
                    calls.withValue { $0.append("prepare") }
                    return .response(expected)
                },
                recoverMissing: Self.unexpectedRecovery
            )

            let result = await poller.poll(
                handle: handle, configurationKey: configurationKey, maintenance: mode, document: document
            )

            assertResult(result, equals: .response(expected))
            XCTAssertEqual(calls.value, (mode == .none ? [] : ["authorize"]) + [statusCall(mode), "prepare"])
        }
    }

    func testNonreadyStatusesNeverPrepareDeliveryInAnyMode() async {
        let statuses: [(ExtensionBridge.ResponseStatusResult, ExtensionBridge.ResponseReadResult)] = [
            (.pending, .pending), (.missing, .missing), (.unavailable, .unavailable),
        ]
        for mode in modes {
            for (status, expected) in statuses {
                let calls = LockedTestValue([String]())
                let poller = ResponseDeliveryPoller(
                    authorize: { _, _, _ in .authorized },
                    responseStatus: { _, _, _ in
                        calls.withValue { $0.append("status") }
                        return status
                    },
                    maintain: { _, _, receivedMode, _ in
                        calls.withValue { $0.append("maintain:\(receivedMode.rawValue)") }
                        return status
                    },
                    prepareDelivery: { _, _, _ in
                        XCTFail("A nonready request must not prepare delivery")
                        return .unavailable
                    },
                    recoverMissing: { _, _, access in
                        XCTAssertEqual(access, .document(testDocumentIdentity))
                        calls.withValue { $0.append("recover") }
                        return .missing
                    }
                )

                let result = await poller.poll(
                    handle: makeHandle(), configurationKey: configurationKey, maintenance: mode, document: testDocumentIdentity
                )

                assertResult(result, equals: expected)
                XCTAssertEqual(calls.value, [statusCall(mode)] + (status == .pending ? [] : ["recover"]))
            }
        }
    }

    func testDocumentAccessIsCheckedBeforeEveryPollingSideEffect() async {
        let document = NativeRequestContext.DocumentIdentity(tabID: 7, frameID: 0,
            documentID: nil, documentSession: String(repeating: "a", count: 32))
        let access = NativeRequestContext.ResponseAccess.document(document)
        for mode in modes {
            let calls = LockedTestValue([String]())
            let poller = ResponseDeliveryPoller(
                authorize: { _, _, receivedAccess in
                    XCTAssertEqual(receivedAccess, access)
                    calls.withValue { $0.append("authorize") }
                    return .missing
                },
                responseStatus: { _, _, receivedAccess in
                    XCTAssertEqual(receivedAccess, access)
                    calls.withValue { $0.append("status") }
                    return .missing
                },
                maintain: { _, _, _, _ in XCTFail("Unauthorized access must not maintain or launch approvals"); return .ready },
                prepareDelivery: { _, _, _ in XCTFail("Unauthorized access must not prepare delivery"); return .unavailable },
                recoverMissing: { _, _, _ in calls.withValue { $0.append("recover") }; return .missing }
            )
            let result = await poller.poll(handle: makeHandle(), configurationKey: configurationKey,
                maintenance: mode, document: document)
            assertResult(result, equals: .missing)
            XCTAssertEqual(calls.value, [mode == .none ? "status" : "authorize", "recover"])
        }
    }

    func testPreparationCanDowngradeAnObservedReadyStatusInAnyMode() async {
        let cases: [(ExtensionBridge.ResponseReadResult, ExtensionBridge.ResponseReadResult, Int)] = [
            (.pending, .pending, 0), (.missing, .missing, 1), (.unavailable, .unavailable, 1), (.expired, .missing, 0),
        ]
        for mode in modes {
            for (prepared, expected, recoveryCount) in cases {
                let preparations = LockedTestValue(0)
                let recoveries = LockedTestValue(0)
                let poller = ResponseDeliveryPoller(
                    authorize: { _, _, _ in .authorized },
                    responseStatus: { _, _, _ in .ready },
                    maintain: { _, _, _, _ in .ready },
                    prepareDelivery: { _, _, _ in
                        preparations.withValue { $0 += 1 }
                        return prepared
                    },
                    recoverMissing: { _, _, access in
                        XCTAssertEqual(access, .document(testDocumentIdentity))
                        recoveries.increment()
                        return .missing
                    }
                )

                let result = await poller.poll(
                    handle: makeHandle(), configurationKey: configurationKey, maintenance: mode, document: testDocumentIdentity
                )

                assertResult(result, equals: expected)
                XCTAssertEqual(preparations.value, 1)
                XCTAssertEqual(recoveries.value, recoveryCount)
            }
        }
    }

    func testCancellationBeforePollingDoesNotStartAnyOperation() async {
        for mode in modes {
            let gate = TestGate<Void>()
            let poller = ResponseDeliveryPoller(
                authorize: { _, _, _ in .authorized },
                responseStatus: { _, _, _ in
                    XCTFail("Canceled polling must not read status")
                    return .ready
                },
                maintain: { _, _, _, _ in
                    XCTFail("Canceled polling must not maintain requests")
                    return .ready
                },
                prepareDelivery: { _, _, _ in
                    XCTFail("Canceled polling must not prepare delivery")
                    return .pending
                },
                recoverMissing: Self.unexpectedRecovery
            )
            var result: ExtensionBridge.ResponseReadResult?
            let task = Task { @MainActor in
                await gate.wait()
                result = await poller.poll(
                    handle: self.makeHandle(), configurationKey: self.configurationKey, maintenance: mode, document: testDocumentIdentity
                )
            }
            task.cancel()
            gate.resolve(())
            await task.value

            guard let result else { return XCTFail("Expected canceled poll result") }
            assertResult(result, equals: .unavailable)
        }
    }

    func testCancellationDuringStatusOrMaintenanceDiscardsItsResultAndSkipsPreparation() async {
        for mode in modes {
            for status in [ExtensionBridge.ResponseStatusResult.ready, .readyWithNetworkChange, .pending, .missing] {
                let started = expectation(description: "status operation started")
                let gate = TestGate<Void>()
                let calls = LockedTestValue([String]())
                let poller = ResponseDeliveryPoller(
                    authorize: { _, _, _ in .authorized },
                    responseStatus: { _, _, _ in
                        calls.withValue { $0.append("status") }
                        started.fulfill()
                        await gate.wait()
                        return status
                    },
                    maintain: { _, _, receivedMode, _ in
                        calls.withValue { $0.append("maintain:\(receivedMode.rawValue)") }
                        started.fulfill()
                        await gate.wait()
                        return status
                    },
                    prepareDelivery: { _, _, _ in
                        XCTFail("Cancellation must prevent subsequent preparation")
                        return .pending
                    },
                    recoverMissing: Self.unexpectedRecovery
                )
                var result: ExtensionBridge.ResponseReadResult?
                let task = Task { @MainActor in
                    result = await poller.poll(
                        handle: self.makeHandle(), configurationKey: self.configurationKey, maintenance: mode, document: testDocumentIdentity
                    )
                }
                await fulfillment(of: [started], timeout: 1)
                task.cancel()
                gate.resolve(())
                await task.value

                guard let result else { return XCTFail("Expected canceled poll result") }
                assertResult(result, equals: .unavailable)
                XCTAssertEqual(calls.value, [statusCall(mode)])
            }
        }
    }

    func testCancellationDuringPreparationDiscardsTheLateDelivery() async {
        for mode in modes {
            let handle = makeHandle()
            let expected = delivery(handle)
            let started = expectation(description: "delivery preparation started")
            let gate = TestGate<Void>()
            let preparations = LockedTestValue(0)
            let poller = ResponseDeliveryPoller(
                authorize: { _, _, _ in .authorized },
                responseStatus: { _, _, _ in .ready },
                maintain: { _, _, _, _ in .ready },
                prepareDelivery: { _, _, _ in
                    preparations.withValue { $0 += 1 }
                    started.fulfill()
                    await gate.wait()
                    return .response(expected)
                },
                recoverMissing: Self.unexpectedRecovery
            )
            var result: ExtensionBridge.ResponseReadResult?
            let task = Task { @MainActor in
                result = await poller.poll(
                    handle: handle, configurationKey: self.configurationKey, maintenance: mode, document: testDocumentIdentity
                )
            }
            await fulfillment(of: [started], timeout: 1)
            task.cancel()
            gate.resolve(())
            await task.value

            guard let result else { return XCTFail("Expected canceled poll result") }
            assertResult(result, equals: .unavailable)
            XCTAssertEqual(preparations.value, 1)
        }
    }

    func testPendingPollDoesNotRecoverExpiredStorageOrWriteOrSynchronize() async throws {
        let now = LockedTestValue(Date(timeIntervalSince1970: 1_800_000_000))
        let reads = LockedTestValue([URL]())
        let writes = LockedTestValue(0)
        let synchronizations = LockedTestValue(0)
        let (root, store) = try makeStore(clock: { now.value }) { io in
            let baseIO = io
            io.readSnapshot = { url, maximumBytes in
                reads.withValue { $0.append(url) }
                return baseIO.readSnapshot(url, maximumBytes)
            }
            io.replace = { data, url in
                writes.withValue { $0 += 1 }
                try baseIO.replace(data, url)
            }
            io.synchronizePublishedFile = { url in
                synchronizations.withValue { $0 += 1 }
                try baseIO.synchronizePublishedFile(url)
            }
        }
        let handle = try enqueue(store: store, now: now.value)
        now.withValue { $0.addTimeInterval(151) }
        let profileURL = root.appendingPathComponent("profiles-v10/default.state")
        let originalData = try Data(contentsOf: profileURL)
        let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
        reads.value = []
        writes.value = 0
        synchronizations.value = 0
        let poller = storePoller(store)

        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail("Expected document owner") }
        let result = await poller.poll(
            handle: handle, configurationKey: configurationKey, maintenance: .none, document: document
        )

        assertResult(result, equals: .pending)
        XCTAssertEqual(reads.value, [profileURL])
        XCTAssertEqual(writes.value, 0)
        XCTAssertEqual(synchronizations.value, 0)
        XCTAssertEqual(try Data(contentsOf: profileURL), originalData)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted(), originalPaths)
    }

    func testCompletedPollRequiresDurabilityAndLeavesAcknowledgementExplicit() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let failSynchronization = LockedTestValue(false)
        let synchronizations = LockedTestValue(0)
        let (_, store) = try makeStore(clock: { now }) { io in
            let baseIO = io
            io.synchronizePublishedFile = { url in
                synchronizations.withValue { $0 += 1 }
                if failSynchronization.value { throw CocoaError(.fileWriteUnknown) }
                try baseIO.synchronizePublishedFile(url)
            }
        }
        let handle = try enqueue(store: store, now: now)
        let completion = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let poller = storePoller(store)
        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail("Expected document owner") }
        synchronizations.value = 0
        failSynchronization.value = true

        let unavailable = await poller.poll(
            handle: handle, configurationKey: configurationKey, maintenance: .none, document: document
        )

        assertResult(unavailable, equals: .unavailable)
        XCTAssertEqual(synchronizations.value, 1)
        failSynchronization.value = false
        let delivered = await poller.poll(
            handle: handle, configurationKey: configurationKey, maintenance: .none, document: document
        )
        guard case .response(let response) = delivered else { return XCTFail("Expected durable response") }
        XCTAssertEqual(synchronizations.value, 2)
        XCTAssertEqual((response["response"] as? [String: Any])?["kind"] as? String, "error")
        guard case .available(let unacknowledged) = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected response listing")
        }
        XCTAssertNotNil(unacknowledged[handle])

        XCTAssertEqual(store.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: .worker), .persisted)
        guard case .available(let acknowledged) = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected acknowledged response listing")
        }
        XCTAssertNil(acknowledged[handle])
        let replay = await poller.poll(
            handle: handle, configurationKey: configurationKey, maintenance: .none, document: document
        )
        assertResult(replay, equals: delivered)
    }

    func testCompletedDocumentOwnerSurvivesRestartAcknowledgementAndPermissionRepair() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (root, store) = try makeStore(clock: { now })
        let handle = try enqueue(store: store, now: now)
        let completion = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let profileURL = root.appendingPathComponent("profiles-v10/default.state")
        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: profileURL), format: nil
        ) as? [String: Any])
        profile["origins"] = "corrupt permissions"
        let damaged = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
        try damaged.write(to: profileURL)
        let restarted = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root, dependencies: .init(messages: .testingEnglish, clock: { now }))
        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail("Expected document fixture") }
        let original = NativeRequestContext.ResponseAccess.document(document)
        let foreignDocument = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: 0,
            documentID: document.documentID, documentSession: String(repeating: "f", count: 32))
        let foreign = NativeRequestContext.ResponseAccess.document(foreignDocument)
        guard restarted.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: foreign) == .missing else {
            return XCTFail("SECURITY-MUTATION[response.document-owner]")
        }
        assertResult(restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: foreignDocument), equals: .missing)
        XCTAssertEqual(restarted.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: foreign), .ownershipLost)
        XCTAssertEqual(try Data(contentsOf: profileURL), damaged)
        XCTAssertEqual(restarted.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: original), .authorized)
        XCTAssertEqual(try Data(contentsOf: profileURL), damaged)
        let delivered = restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document)
        guard case .response = delivered else { return XCTFail("Matching owner must still repair permissions and receive completion") }
        XCTAssertNotEqual(try Data(contentsOf: profileURL), damaged)
        XCTAssertEqual(restarted.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: original), .persisted)
        assertResult(restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document), equals: delivered)
        assertResult(restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: foreignDocument), equals: .missing)
        for access in [NativeRequestContext.ResponseAccess.worker, .popup] {
            XCTAssertEqual(restarted.confirmResponseStatus(handle: handle, configurationKey: configurationKey, access: access), .ready)
        }
        XCTAssertEqual(restarted.releaseResponse(handle: handle, configurationKey: configurationKey, access: foreign), .ownershipLost)
        XCTAssertEqual(restarted.releaseResponse(handle: handle, configurationKey: configurationKey, access: original), .persisted)
        assertResult(restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document), equals: .missing)
    }

    func testForeignDocumentReplayDoesNotRecoverExpiredRequests() throws {
        let now = LockedTestValue(Date(timeIntervalSince1970: 1_800_000_000))
        let (root, store) = try makeStore(clock: { now.value })
        let ingress = try makeIngress(store: store, now: now.value)
        guard case .accepted = store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil) else { return XCTFail("Expected admission") }
        now.withValue { $0.addTimeInterval(151) }
        let profileURL = root.appendingPathComponent("profiles-v10/default.state")
        let before = try Data(contentsOf: profileURL)
        let foreign = ExtensionBridge.Ingress(request: ingress.request, canonicalPayload: ingress.canonicalPayload,
            fingerprint: ingress.fingerprint, authority: ingress.authority, replayOnly: ingress.replayOnly,
            responseOwner: .document(.init(tabID: 1, frameID: 0, documentID: nil, documentSession: String(repeating: "f", count: 32))),
            approvalWindow: ingress.approvalWindow)
        guard case .rejected = store.enqueueWithoutNetworkLookupForTesting(ingress: foreign, profileIdentifier: nil) else { return XCTFail("Foreign replay must be rejected") }
        XCTAssertEqual(try Data(contentsOf: profileURL), before)
    }

    func testMissingResponseOwnerCannotBecomeTrustedDuringRecovery() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (root, store) = try makeStore(clock: { now })
        let handle = try enqueue(store: store, now: now)
        let completion = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let profileURL = root.appendingPathComponent("profiles-v10/default.state")
        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: profileURL), format: nil
        ) as? [String: Any])
        var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        records[0].removeValue(forKey: "responseOwner")
        profile["records"] = records
        let damaged = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
        try damaged.write(to: profileURL)
        let restarted = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root, dependencies: .init(messages: .testingEnglish, clock: { now }))
        XCTAssertEqual(restarted.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: .worker), .unavailable)
        assertResult(restarted.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: testDocumentIdentity), equals: .unavailable)
        XCTAssertEqual(restarted.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: .worker), .retryablePersistenceFailure)
        XCTAssertEqual(try Data(contentsOf: profileURL), damaged)
    }

    func testRevocationBetweenReadinessAndPreparationReturnsFreshAuthorityWithoutRestoringGrant() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let account = WalletAccountDescriptor(
            walletID: "poll-wallet", coin: .ethereum,
            normalizedAddress: WalletCoreProxyTestVectors.sequentialEthereumAddress.lowercased(),
            derivationPath: "m/44'/60'/0'/0/0"
        )
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(
            id: 42, name: "requestAccounts", provider: .ethereum,
            body: ["address": "", "chainId": "0x1"], configurationKey: configurationKey
        )
        let permit = try fixture.authorize(
            snapshot: snapshot,
            action: .selectAccount(.init(
                coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [], network: network
            )),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: AuthorityTestNetworks.ethereum)),
            accounts: [account.specificAccount]
        )
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        XCTAssertEqual(fixture.store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let revokedRevision = LockedTestValue<Int?>(nil)
        let poller = ResponseDeliveryPoller(
            authorize: { fixture.store.authorizeResponseAccess(handle: $0, configurationKey: $1, access: $2) },
            responseStatus: { handle, key, access in
                let status = fixture.store.responseStatus(handle: handle, configurationKey: key, access: access)
                XCTAssertEqual(status, .ready)
                guard case .snapshot(let current) = fixture.store.configurationSnapshot(
                    configurationKey: key, profileIdentifier: handle.profileIdentifier
                ), case .revoked(let revoked) = fixture.store.revoke(
                    configurationKey: key, provider: .ethereum,
                    attempt: String(repeating: "c", count: 32), expected: current.version,
                    profileIdentifier: handle.profileIdentifier
                ) else {
                    XCTFail("Expected revocation between status and preparation")
                    return .unavailable
                }
                revokedRevision.value = revoked.version.revisions.ethereum
                return status
            },
            maintain: { _, _, _, _ in
                XCTFail("Ordinary polling must not maintain requests")
                return .unavailable
            },
            prepareDelivery: { handle, key, document in
                fixture.store.prepareResponseDelivery(handle: handle, configurationKey: key, document: document)
            },
            recoverMissing: { fixture.store.recoverMissingEthereumResponse(handle: $0, configurationKey: $1, access: $2) }
        )

        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail("Expected document owner") }
        let result = await poller.poll(
            handle: snapshot.handle, configurationKey: configurationKey, maintenance: .none, document: document
        )

        guard case .response(let envelope) = result else { return XCTFail("Expected completed grant response") }
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        let state = try XCTUnwrap(envelope["state"] as? [String: Any])
        XCTAssertEqual(response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual(response["approvalCommitted"] as? Bool, true)
        XCTAssertEqual((state["ethereum"] as? [String: String])?["address"], "")
        XCTAssertEqual((state["revisions"] as? [String: Int])?["ethereum"], revokedRevision.value)
        guard case .snapshot(let current) = fixture.store.configurationSnapshot(
            configurationKey: configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected current authority") }
        XCTAssertNil(current.ethereumAccount)
        XCTAssertEqual(current.version.revisions.ethereum, revokedRevision.value)
    }

    private func makeHandle() -> RequestHandle {
        .init(id: 42, token: .init(value: UUID()), profileIdentifier: UUID())
    }

    private func statusCall(_ mode: ResponseMaintenance) -> String {
        mode == .none ? "status" : "maintain:\(mode.rawValue)"
    }

    private func delivery(_ handle: RequestHandle) -> WireProtocol.JSONObject {
        WireProtocol.JSONObject([
            "id": handle.id,
            "response": ["id": handle.id, "result": ["signed"], "approvalCommitted": true],
            "state": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 3, "solana": 2]],
        ])!
    }

    private func assertResult(
        _ actual: ExtensionBridge.ResponseReadResult,
        equals expected: ExtensionBridge.ResponseReadResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch (actual, expected) {
        case (.pending, .pending), (.missing, .missing), (.unavailable, .unavailable):
            break
        case (.response(let actual), .response(let expected)):
            XCTAssertEqual(actual.json as NSDictionary, expected.json as NSDictionary, file: file, line: line)
        default:
            XCTFail("Unexpected poll result", file: file, line: line)
        }
    }

    private func makeStore(
        clock: @escaping @Sendable () -> Date,
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) throws -> (URL, ExtensionRequestFileStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "response-poll-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (
            root,
            ExtensionRequestFileStore(
                rootURL: root, directoryBoundary: root,
                dependencies: .init(messages: .testingEnglish,
                    clock: clock, fileIO: approvalStoreIO(directoryBoundary: root, configure: configureIO)
                ))
        )
    }

    private func enqueue(store: ExtensionRequestFileStore, now: Date) throws -> RequestHandle {
        let ingress = try makeIngress(store: store, now: now)
        guard case .accepted(let handle, _, _, _, _) = store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return handle
    }

    private func makeIngress(store: ExtensionRequestFileStore, now: Date) throws -> ExtensionBridge.Ingress {
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: configurationKey, profileIdentifier: nil
        ) else { throw CocoaError(.fileReadUnknown) }
        let raw: [String: Any] = [
            "id": 42, "name": "requestAccounts", "provider": "ethereum",
            "body": ["address": "", "chainId": "0x1"], "host": "wallet.example",
            "configurationKey": configurationKey, "workflowVersion": ExtensionBridge.workflowVersion,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(now.addingTimeInterval(150).timeIntervalSince1970 * 1_000),
            "authority": authority.version.json,
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(request: request, rawObject: raw, responseOwner: testDocumentResponseOwner) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return ingress
    }

    private func storePoller(_ store: ExtensionRequestFileStore) -> ResponseDeliveryPoller {
        ResponseDeliveryPoller(
            authorize: { store.authorizeResponseAccess(handle: $0, configurationKey: $1, access: $2) },
            responseStatus: { store.responseStatus(handle: $0, configurationKey: $1, access: $2) },
            maintain: { _, _, _, _ in
                XCTFail("Ordinary polling must not maintain requests")
                return .unavailable
            },
            prepareDelivery: { store.prepareResponseDelivery(handle: $0, configurationKey: $1, document: $2) },
            recoverMissing: { store.recoverMissingEthereumResponse(handle: $0, configurationKey: $1, access: $2) }
        )
    }
}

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

    func testOnlyOwnedInteractiveRequestsMayLaunchTheHelper() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (root, store) = try makeStore(clock: { now })
        let handle = try enqueue(store: store, now: now)
        let calls = LockedTestValue(0)
        let expected = configurationKey
        let poller = ResponseDeliveryPoller(bridge: ExtensionBridge(store: store)) { received, key in
            XCTAssertEqual(handle, received)
            XCTAssertEqual(expected, key)
            calls.withValue { $0 += 1 }
            return .opened
        }
        let foreign = NativeRequestContext.DocumentIdentity(tabID: testDocumentIdentity.tabID, frameID: 0,
            documentID: testDocumentIdentity.documentID, documentSession: String(repeating: "f", count: 32))
        let file = root.appendingPathComponent("profiles-v10/default.state")
        let bytes = try Data(contentsOf: file)
        XCTAssertNil(bytes.range(of: Data(testDocumentIdentity.documentSession.utf8)))
        let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        let record = try XCTUnwrap((profile["records"] as? [[String: Any]])?.first)
        XCTAssertEqual((record["responseOwnerDigest"] as? Data)?.count, 32)
        XCTAssertNil(record["host"])
        XCTAssertEqual(record["configurationKey"] as? String, configurationKey)
        for mode in [ResponseMaintenance.none, .interactive, .expire] {
            let result = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: mode, document: foreign)
            assertResult(result, equals: .missing)
        }
        XCTAssertEqual(bytes, try Data(contentsOf: file))
        for mode in modes {
            let result = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: mode, document: testDocumentIdentity)
            assertResult(result, equals: .pending)
            XCTAssertEqual(calls.value, mode == .none ? 0 : 1)
        }
        let expired = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: .expire, document: testDocumentIdentity)
        guard case .response(let reply) = expired else { return XCTFail("Expected terminal expiry") }
        XCTAssertEqual(reply.response["kind"] as? String, "error")
        let duplicate = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: .expire, document: testDocumentIdentity)
        assertResult(duplicate, equals: expired)
        XCTAssertEqual(calls.value, 1)
    }

    func testCancellationBeforeAndDuringReconciliationSuppressesDelivery() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (_, store) = try makeStore(clock: { now })
        let handle = try enqueue(store: store, now: now)
        let calls = LockedTestValue(0)
        let poller = ResponseDeliveryPoller(bridge: ExtensionBridge(store: store)) { _, _ in
            calls.withValue { $0 += 1 }
            withUnsafeCurrentTask { $0?.cancel() }
            return .opened
        }
        for cancelled in [true, false] {
            let result = await Task { [configurationKey] in
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                return await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: .interactive,
                                         document: testDocumentIdentity)
            }.value
            assertResult(result, equals: .unavailable)
            XCTAssertEqual(calls.value, cancelled ? 0 : 1)
        }
    }

    func testCancellationDuringProfileReadSkipsMaintenanceExpiryAndDelivery() async throws {
        for mode in [ResponseMaintenance.none, .interactive, .expire] {
            let now = LockedTestValue(Date(timeIntervalSince1970: 1_800_000_000))
            let cancelOnRead = LockedTestValue<String?>(nil)
            let (root, store) = try makeStore(clock: { now.value }) { io in
                let base = io
                io.readSnapshot = { url, limit in
                    let result = base.readSnapshot(url, limit)
                    if url.lastPathComponent == cancelOnRead.value { withUnsafeCurrentTask { $0?.cancel() } }
                    return result
                }
                io.replace = { data, url in
                    XCTAssertFalse(Task.isCancelled, "Cancelled poll wrote \(url.lastPathComponent)")
                    try base.replace(data, url)
                }
                io.synchronizePublishedFile = { url in
                    XCTAssertFalse(Task.isCancelled, "Cancelled poll synchronized \(url.lastPathComponent)")
                    try base.synchronizePublishedFile(url)
                }
                io.removeItem = { url in
                    XCTAssertFalse(Task.isCancelled, "Cancelled poll removed \(url.lastPathComponent)")
                    try base.removeItem(url)
                }
            }
            let handle = try enqueue(store: store, now: now.value)
            switch mode {
            case .none:
                let result = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: .failure(.userRejected))
                XCTAssertEqual(result, .persisted)
            case .interactive:
                now.withValue { $0.addTimeInterval(151) }
            case .expire:
                break
            }
            let poller = storePoller(store)
            let profile = root.appendingPathComponent("profiles-v10/default.state")
            let before = try Data(contentsOf: profile)
            let reads = mode == .expire ? [profile.lastPathComponent, "wallet-authority-revocations.state"] : [profile.lastPathComponent]
            for file in reads {
                cancelOnRead.value = file
                let result = await Task { [configurationKey] in
                    let reply = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: mode,
                                                  document: testDocumentIdentity)
                    XCTAssertTrue(Task.isCancelled)
                    return reply
                }.value
                assertResult(result, equals: .unavailable)
                XCTAssertEqual(try Data(contentsOf: profile), before)
            }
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

    func testMobilePollStorageBudget() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reads = LockedTestValue(0)
        let bytes = LockedTestValue(0)
        let writes = LockedTestValue(0)
        let syncs = LockedTestValue(0)
        let (_, store) = try makeStore(clock: { now }) { io in
            let base = io
            io.readSnapshot = { url, limit in
                let result = base.readSnapshot(url, limit)
                if url.lastPathComponent == "default.state", case .data(let data) = result {
                    reads.withValue { $0 += 1 }
                    bytes.withValue { $0 += data.count }
                }
                return result
            }
            io.replace = { data, url in
                writes.withValue { $0 += 1 }
                try base.replace(data, url)
            }
            io.synchronizePublishedFile = { url in
                syncs.withValue { $0 += 1 }
                try base.synchronizePublishedFile(url)
            }
        }
        let handle = try enqueue(store: store, now: now)
        let poller = storePoller(store)
        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail() }
        for completed in [false, true] {
            if completed {
                let outcome = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: .failure(.userRejected))
                XCTAssertEqual(outcome, .persisted)
            }
            for mode in modes {
                reads.value = 0
                bytes.value = 0
                writes.value = 0
                syncs.value = 0
                let result = await poller.poll(handle: handle, configurationKey: configurationKey, maintenance: mode, document: document)
                if completed {
                    guard case .response(let delivery) = result else { return XCTFail() }
                    XCTAssertNil(delivery.state.version.ethereumNonceEpoch)
                } else {
                    assertResult(result, equals: .pending)
                }
                print("Poll budget completed=\(completed) mode=\(mode.rawValue) reads=\(reads.value) bytes=\(bytes.value) writes=\(writes.value) syncs=\(syncs.value)")
                XCTAssertEqual(reads.value, 1)
                XCTAssertEqual(writes.value, 0)
                XCTAssertEqual(syncs.value, completed ? 1 : 0)
            }
        }
    }

    func testPopupCompletionBatchMatchesEachIdentityAndPreservesDocumentDelivery() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (_, store) = try makeStore(clock: { now })
        let bridge = ExtensionBridge(store: store)
        let first = try enqueue(store: store, now: now)
        let second = try enqueue(store: store, now: now)
        for handle in [first, second] {
            let result = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(result, .persisted)
        }
        let pending = try enqueue(store: store, now: now)
        let items: [InternalSafariRequest.CompletionIdentity] = [
            .init(id: second.id, configurationKey: "https://other.example", token: second.token),
            .init(id: pending.id, configurationKey: configurationKey, token: pending.token),
            .init(id: first.id, configurationKey: configurationKey, token: first.token),
            .init(id: first.id, configurationKey: configurationKey, token: .init(value: UUID())),
        ]
        let wrongProfile = await bridge.applyCompletedResponses(items, profileIdentifier: UUID())
        XCTAssertEqual(wrongProfile, [.missing, .missing, .missing, .missing])
        let wrongID = await bridge.applyCompletedResponses([
            .init(id: first.id + 1, configurationKey: configurationKey, token: first.token)
        ], profileIdentifier: nil)
        XCTAssertEqual(wrongID, [.missing])
        let results = await bridge.applyCompletedResponses(items, profileIdentifier: nil)
        XCTAssertEqual(results, [.missing, .pending, .applied, .missing])
        guard case .available(let remaining) = await bridge.list(profileIdentifier: nil) else { return XCTFail() }
        XCTAssertEqual(Set(remaining.keys), [second, pending])
        let response = await bridge.prepareResponseDelivery(handle: first, configurationKey: configurationKey, document: testDocumentIdentity)
        guard case .response = response else { return XCTFail("The original document must still be able to collect the response") }
    }

    func testPopupCompletionBatchStorageBudgetAndReplay() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reads = LockedTestValue(0)
        let writes = LockedTestValue(0)
        let syncs = LockedTestValue(0)
        let (root, store) = try makeStore(clock: { now }) { io in
            let base = io
            io.readSnapshot = { url, limit in
                if url.lastPathComponent == "default.state" { reads.increment() }
                return base.readSnapshot(url, limit)
            }
            io.replace = { data, url in
                if url.lastPathComponent == "default.state" { writes.increment() }
                try base.replace(data, url)
            }
            io.synchronizePublishedFile = { url in
                if url.lastPathComponent == "default.state" { syncs.increment() }
                try base.synchronizePublishedFile(url)
            }
        }
        let bridge = ExtensionBridge(store: store)
        var items = [InternalSafariRequest.CompletionIdentity]()
        for _ in 0..<ExtensionBridge.maximumRetainedRequests {
            let handle = try enqueue(store: store, now: now)
            let result = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(result, .persisted)
            items.append(.init(id: handle.id, configurationKey: configurationKey, token: handle.token))
        }
        reads.value = 0
        writes.value = 0
        syncs.value = 0
        XCTAssertNil(store.delivery.applyCompletedResponses([], profileIdentifier: nil))
        XCTAssertNil(store.delivery.applyCompletedResponses([items[0], items[0]], profileIdentifier: nil))
        XCTAssertNil(store.delivery.applyCompletedResponses(items + [
            .init(id: 1, configurationKey: configurationKey, token: .init(value: UUID()))
        ], profileIdentifier: nil))
        XCTAssertEqual(reads.value, 0)
        let expected = Array(repeating: ExtensionBridge.CompletionResult.applied, count: items.count)
        let applied = await bridge.applyCompletedResponses(items, profileIdentifier: nil)
        XCTAssertEqual(applied, expected)
        XCTAssertEqual([reads.value, writes.value, syncs.value], [1, 1, 0])
        let file = root.appendingPathComponent("profiles-v10/default.state")
        let acknowledged = try Data(contentsOf: file)
        let replay = await bridge.applyCompletedResponses(items, profileIdentifier: nil)
        XCTAssertEqual(replay, expected)
        XCTAssertEqual([reads.value, writes.value, syncs.value], [2, 1, 1])
        XCTAssertEqual(try Data(contentsOf: file), acknowledged)
        guard case .available(let remaining) = await bridge.list(profileIdentifier: nil) else { return XCTFail() }
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPopupCompletionBatchOnlyReportsDurableAcknowledgements() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        enum Fault: Sendable { case none, read, write, afterWrite, sync }
        let fault = LockedTestValue(Fault.none)
        let (_, store) = try makeStore(clock: { now }) { io in
            let base = io
            io.readSnapshot = { url, limit in
                if fault.value == .read { return .unavailable }
                return base.readSnapshot(url, limit)
            }
            io.replace = { data, url in
                if fault.value == .write { throw CocoaError(.fileWriteUnknown) }
                try base.replace(data, url)
                if fault.value == .afterWrite { throw CocoaError(.fileWriteUnknown) }
            }
            io.synchronizePublishedFile = { url in
                if fault.value == .sync { throw CocoaError(.fileWriteUnknown) }
                try base.synchronizePublishedFile(url)
            }
        }
        let bridge = ExtensionBridge(store: store)
        var items = [InternalSafariRequest.CompletionIdentity]()
        for _ in 0..<2 {
            let handle = try enqueue(store: store, now: now)
            let result = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(result, .persisted)
            items.append(.init(id: handle.id, configurationKey: configurationKey, token: handle.token))
        }
        for failure in [Fault.read, .write] {
            fault.value = failure
            XCTAssertNil(store.delivery.applyCompletedResponses(items, profileIdentifier: nil))
            fault.value = .none
            guard case .available(let remaining) = store.list(profileIdentifier: nil) else { return XCTFail() }
            XCTAssertEqual(remaining.count, 2)
        }
        fault.value = .afterWrite
        XCTAssertEqual(store.delivery.applyCompletedResponses(items, profileIdentifier: nil), [.applied, .applied])
        fault.value = .sync
        XCTAssertNil(store.delivery.applyCompletedResponses(items, profileIdentifier: nil))
        fault.value = .none
        XCTAssertEqual(store.delivery.applyCompletedResponses(items, profileIdentifier: nil), [.applied, .applied])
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
        guard case .response(let delivery) = delivered else { return XCTFail("Expected durable response") }
        XCTAssertEqual(synchronizations.value, 2)
        XCTAssertEqual(delivery.response["kind"] as? String, "error")
        guard case .available(let unacknowledged) = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected response listing")
        }
        XCTAssertNotNil(unacknowledged[handle])

        XCTAssertEqual(store.delivery.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: .worker), .persisted)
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
        guard restarted.delivery.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: foreign) == .missing else {
            return XCTFail("SECURITY-MUTATION[response.document-owner]")
        }
        assertResult(restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: foreignDocument), equals: .missing)
        XCTAssertEqual(restarted.delivery.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: foreign), .ownershipLost)
        XCTAssertEqual(try Data(contentsOf: profileURL), damaged)
        XCTAssertEqual(restarted.delivery.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: original), .authorized)
        XCTAssertEqual(try Data(contentsOf: profileURL), damaged)
        let delivered = restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document)
        guard case .response = delivered else { return XCTFail("Matching owner must still repair permissions and receive completion") }
        XCTAssertNotEqual(try Data(contentsOf: profileURL), damaged)
        XCTAssertEqual(restarted.delivery.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: original), .persisted)
        assertResult(restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document), equals: delivered)
        assertResult(restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: foreignDocument), equals: .missing)
        for access in [NativeRequestContext.ResponseAccess.worker, .popup] {
            XCTAssertEqual(restarted.delivery.confirmResponseStatus(handle: handle, configurationKey: configurationKey, access: access), .ready)
        }
        XCTAssertEqual(restarted.delivery.releaseResponse(handle: handle, configurationKey: configurationKey, access: foreign), .ownershipLost)
        XCTAssertEqual(restarted.delivery.releaseResponse(handle: handle, configurationKey: configurationKey, access: original), .persisted)
        assertResult(restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document), equals: .missing)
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
        records[0].removeValue(forKey: "responseOwnerDigest")
        profile["records"] = records
        let damaged = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
        try damaged.write(to: profileURL)
        let restarted = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root, dependencies: .init(messages: .testingEnglish, clock: { now }))
        XCTAssertEqual(restarted.delivery.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: .worker), .unavailable)
        assertResult(restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: testDocumentIdentity), equals: .unavailable)
        XCTAssertEqual(restarted.delivery.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: .worker), .retryablePersistenceFailure)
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
        let poller = ResponseDeliveryPoller(bridge: ExtensionBridge(store: fixture.store)) { handle, key in
            let status = fixture.store.delivery.responseStatus(handle: handle, configurationKey: key, access: .document(testDocumentIdentity))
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
            return .responseReady
        }

        guard case .document(let document) = testDocumentResponseOwner else { return XCTFail("Expected document owner") }
        let result = await poller.poll(
            handle: snapshot.handle, configurationKey: configurationKey, maintenance: .interactive, document: document
        )

        guard case .response(let envelope) = result else { return XCTFail("Expected completed grant response") }
        XCTAssertEqual(envelope.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual(envelope.response["approvalCommitted"] as? Bool, true)
        XCTAssertNil(envelope.state.ethereumAccount)
        XCTAssertEqual(envelope.state.version.revisions.ethereum, revokedRevision.value)
        guard case .snapshot(let current) = fixture.store.configurationSnapshot(
            configurationKey: configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected current authority") }
        XCTAssertNil(current.ethereumAccount)
        XCTAssertEqual(current.version.revisions.ethereum, revokedRevision.value)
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
            XCTAssertEqual(actual.response.json as NSDictionary, expected.response.json as NSDictionary, file: file, line: line)
            XCTAssertEqual(actual.state.json as NSDictionary, expected.state.json as NSDictionary, file: file, line: line)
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
        ResponseDeliveryPoller(bridge: ExtensionBridge(store: store))
    }
}

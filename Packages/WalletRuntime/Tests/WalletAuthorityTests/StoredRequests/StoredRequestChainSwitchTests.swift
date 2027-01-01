import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestChainSwitchTests: StoredRequestTestCase {
    @MainActor
    func testSameChainSwitchPreservesSigningClaimButChangedChainInvalidatesIt() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_100)
        let signing = try await admittedSigning(account, id: 60_101)
        let claim = try approvalClaim(await bridge.claim(handle: signing.handle))
        XCTAssertTrue(claim.adoptForExecution())
        guard case .snapshot(let original) = await bridge.configurationSnapshot(
            configurationKey: signing.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount]
        )
        var catalogReads = 0
        let admission = DappRequestAdmission(
            store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
                catalogReads += 1
                return catalog
            }
        )

        for (id, chainId) in [(60_102, "0x1"), (60_103, "0xa")] {
            let template = try makeFixture(id: id, name: "switchEthereumChain")
            var raw = template.ingress.canonicalPayload.json
            raw["body"] = ["address": account.normalizedAddress, "chainId": chainId,
                           "object": ["chainId": chainId]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            let handle = enqueued.handle
            let unchanged = chainId == original.ethereumChainId
            XCTAssertEqual(enqueued.approvalRequired, !unchanged)
            let disposition = await admission.materialize(handle: handle)
            XCTAssertEqual(disposition, .responseReady)
            XCTAssertEqual(catalogReads, unchanged ? 0 : 1)
            if unchanged {
                let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
                XCTAssertEqual(replay.handle, handle)
                XCTAssertEqual(replay.admissionKind, .replay)
                XCTAssertFalse(replay.approvalRequired)
            }
            let delivery = try await deliveredAuthority(handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
            guard case .snapshot(let current) = await bridge.configurationSnapshot(
                configurationKey: signing.request.configurationKey, profileIdentifier: nil
            ), case .found(let storedSigning) = await bridge.load(handle: signing.handle) else {
                return XCTFail("Expected readable requests and authority")
            }
            let authorityCurrent = await bridge.authorityIsCurrent(handle: signing.handle)
            XCTAssertEqual(authorityCurrent, unchanged)
            XCTAssertEqual(storedSigning.phase, unchanged ? .approving : .responded)
            XCTAssertEqual(current.ethereumChainId, chainId)
            if unchanged {
                XCTAssertEqual(current.version, original.version)
            } else {
                XCTAssertGreaterThan(current.version.revisions.ethereum, original.version.revisions.ethereum)
            }
        }
        _ = await bridge.complete(claim: claim, resolution: immediateResolution(for: signing.request))
        let signingDelivery = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((signingDelivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testSameChainSwitchAdmissionsPreserveApprovalCapacityAndBounds() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_140)
        let original = try await removalSnapshot()
        var signingHandles = [RequestHandle]()
        for id in 60_141...60_143 {
            signingHandles.append(try await admittedSigning(account, id: id).handle)
        }
        func switching(_ id: Int, host: String = "wallet.example") throws -> Fixture {
            let template = try makeFixture(id: id, name: "switchEthereumChain", host: host)
            var raw = template.ingress.canonicalPayload.json
            raw["body"] = ["address": host == "wallet.example" ? account.normalizedAddress : "", "chainId": "0x1",
                           "object": ["chainId": "0x1"]]
            return try authorityFixture(raw)
        }
        for id in 60_150..<(60_150 + ExtensionBridge.maximumRetainedRequests + 2) {
            let fixture = try switching(id)
            let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        let first = try switching(60_180)
        let second = try switching(60_181)
        let firstBridge = try XCTUnwrap(bridge)
        let now = clock.date
        let secondBridge = makeBridge(clock: { now })
        async let firstResult = firstBridge.enqueue(ingress: first.ingress, profileIdentifier: nil)
        async let secondResult = secondBridge.enqueue(ingress: second.ingress, profileIdentifier: nil)
        let admissions = try await [accepted(firstResult), accepted(secondResult)]
        for admission in admissions {
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        for handle in signingHandles {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("Same-chain completions must retain pending approvals")
            }
            XCTAssertEqual(snapshot.phase, .queued)
        }
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(profile.records.filter(\.state.isActive).count, 3)
        let retainedBytes = try profile.records.map {
            try XCTUnwrap(ExtensionRequestProfile.retainedStorageBytes($0))
        }.reduce(0, +)
        XCTAssertLessThanOrEqual(retainedBytes, ExtensionBridge.maximumRetainedBytes)
        XCTAssertLessThanOrEqual(retainedBytes, ExtensionBridge.maximumRetainedBytesPerOrigin)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
        XCTAssertEqual(current.ethereumAccount, original.ethereumAccount)
        XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)

        _ = try await admittedSigning(account, id: 60_182)
        guard case .rejected = await bridge.enqueue(ingress: try switching(60_183).ingress, profileIdentifier: nil) else {
            return XCTFail("A full origin must keep its existing admission limit")
        }
        for id in 60_184...60_187 {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "other.example").ingress, profileIdentifier: nil
            ))
        }
        guard case .rejected = await bridge.enqueue(
            ingress: try switching(60_188, host: "available.example").ingress, profileIdentifier: nil
        ) else { return XCTFail("A full profile must keep its existing admission limit") }
    }

    @MainActor
    func testSameChainSwitchValidatesAddressWithoutReadingWalletCatalog() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_130)
        var catalogReads = 0
        let admission = DappRequestAdmission(store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
            catalogReads += 1
            return nil
        })
        let cases: [(host: String, address: String, unauthorized: Bool)] = [
            ("wallet.example", "0x0000000000000000000000000000000000000043", true),
            ("unconnected.example", account.normalizedAddress, true),
            ("wallet.example", account.normalizedAddress, false),
            ("wallet.example", "", false),
            ("unconnected.example", "", false),
        ]
        for (index, testCase) in cases.enumerated() {
            let original = try await removalSnapshot(host: testCase.host)
            let template = try makeFixture(id: 60_131 + index, name: "switchEthereumChain", host: testCase.host)
            var raw = template.ingress.canonicalPayload.json
            raw["body"] = ["address": testCase.address, "chainId": original.ethereumChainId,
                           "object": ["chainId": original.ethereumChainId]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertFalse(enqueued.approvalRequired)

            let disposition = await admission.materialize(handle: enqueued.handle)
            XCTAssertEqual(disposition, .responseReady)
            XCTAssertEqual(catalogReads, 0)
            guard case .found(let completed) = await bridge.load(handle: enqueued.handle) else {
                return XCTFail("Expected a completed same-chain switch")
            }
            XCTAssertEqual(completed.phase, .responded)
            let delivery = try await deliveredAuthority(enqueued.handle)
            if testCase.unauthorized {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, 4100)
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.providerNotReady])
                XCTAssertNil(delivery.response["result"])
            } else {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
            }

            let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, enqueued.handle)
            XCTAssertEqual(replay.admissionKind, .replay)
            XCTAssertFalse(replay.approvalRequired)
            let replayDisposition = await admission.materialize(handle: replay.handle)
            XCTAssertEqual(replayDisposition, .responseReady)
            XCTAssertEqual(catalogReads, 0)
            let repeatedDelivery = try await deliveredAuthority(replay.handle)
            XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
            let current = try await removalSnapshot(host: testCase.host)
            XCTAssertEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
            XCTAssertEqual(current.ethereumAccount, original.ethereumAccount)
        }
    }

    @MainActor
    func testSameChainSwitchRevalidatesCustomNetworkStorageBeforeResponding() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_104, chainId: "0xa")
        let original = try await removalSnapshot()
        let network = EthereumNetworkFromDapp(
            chainId: "0xa", rpcUrls: ["https://custom.example/rpc"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUS"), chainName: "Custom Network"
        )
        let networks = CustomNetworkSnapshot(records: [network])
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
        let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let admissionLookups = LockedTestValue(0)
        bridge = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: rootURL),
                ethereumNetworkResolver: { chainId in
                    admissionLookups.increment()
                    return resolver.approvalResolution(chainId: chainId)
                },
                resolveImmediate: { resolution, request in
                    resolution.response(for: request, networkResolver: resolver.resolution)
                }
            )
        ))
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { resolver.approvalResolution(chainId: $0) })
        let admission = DappRequestAdmission(store: bridge, requestProcessor: processor, reviewCatalog: {
            XCTFail("A same-chain switch must not need access to wallets")
            return nil
        })
        let cases: [(CustomNetworkSnapshotLoadResult, Int?)] = [
            (.loaded(networks), nil),
            (.corrupt(recovered: networks), nil),
            (.corrupt(recovered: .empty), ProviderResponseError.internalErrorCode),
            (.loaded(.empty), 4902),
        ]
        for (index, testCase) in cases.enumerated() {
            admissionLookups.value = 0
            storage.withLock { $0 = testCase.0 }
            let template = try makeFixture(id: 60_105 + index, name: "switchEthereumChain")
            var raw = template.ingress.canonicalPayload.json
            raw["body"] = ["address": account.normalizedAddress, "chainId": "0xa", "object": ["chainId": "0xa"]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertEqual(admissionLookups.value, 1)
            let disposition = await admission.materialize(handle: enqueued.handle)
            XCTAssertFalse(enqueued.approvalRequired)
            XCTAssertEqual(disposition, .responseReady)
            let delivery = try await deliveredAuthority(enqueued.handle)
            if let expectedCode = testCase.1 {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, expectedCode)
                XCTAssertNil(delivery.response["result"])
                if expectedCode == ProviderResponseError.internalErrorCode {
                    XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
                }
            } else {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
            }
            let current = try await removalSnapshot()
            XCTAssertEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
        }
    }

    @MainActor
    func testUnavailableSameChainLookupKeepsAdmissionRetryableWithoutReservingCapacity() async throws {
        let switching = try sameChainFixture(id: 60_109, address: "")
        let available = LockedTestValue(false)
        let lookups = LockedTestValue(0)
        let testClock = try XCTUnwrap(clock)
        bridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: { chainId in
            lookups.increment()
            return available.value ? AuthorityTestNetworks.resolver.approvalResolution(chainId: chainId) : .unavailable
        })

        guard case .unavailable = await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) else {
            return XCTFail("Unavailable network storage must leave admission retryable")
        }
        XCTAssertEqual(lookups.value, 1)
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertTrue(profile.records.isEmpty)

        var pendingHandles = [RequestHandle]()
        for id in 60_190..<(60_190 + ExtensionBridge.maximumRequestsPerHost) {
            let fixture = try makeFixture(id: id)
            pendingHandles.append(try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle)
        }
        XCTAssertEqual(lookups.value, 1)
        for handle in pendingHandles {
            let rejected = await bridge.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
        }

        available.value = true
        let retried = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        XCTAssertEqual(retried.admissionKind, .new)
        XCTAssertFalse(retried.approvalRequired)
        XCTAssertEqual(lookups.value, 2)
        let delivery = try await deliveredAuthority(retried.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, retried.handle)
        XCTAssertFalse(replay.approvalRequired)
        XCTAssertEqual(lookups.value, 2)
    }

    @MainActor
    func testSlowSameChainLookupAllowsSameActorAndIndependentStoreOperations() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_000)
        _ = try await grantAuthority(account, id: 61_001, host: "unrelated.example")
        let original = try await removalSnapshot()
        let unrelated = try await removalSnapshot(host: "unrelated.example")
        let switching = try sameChainFixture(id: 61_002, address: account.normalizedAddress)
        let entered = expectation(description: "Same-chain lookup entered")
        let gate = SameChainLookupGate(entered: entered)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let independentBridge = makeBridge(clock: { testClock.date })
        let independentStore = removalStore()
        let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)

        let progressed = expectation(description: "Other bridge operations completed before lookup release")
        let completed = LockedTestValue(false)
        let progress = Task {
            guard case .snapshot(let sameActor) = await lookupBridge.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("The enqueue actor must remain available during lookup") }
            XCTAssertEqual(sameActor.version, original.version)
            guard case .revoked = await lookupBridge.revoke(
                configurationKey: "https://unrelated.example", provider: .ethereum,
                attempt: attempt(for: 61_003), expected: unrelated.version, profileIdentifier: nil
            ) else { return XCTFail("The enqueue actor must allow unrelated revocation") }
            guard case .snapshot = await independentBridge.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ), case .snapshot = independentStore.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Lookup must release the shared bridge lock") }
            completed.value = true
            progressed.fulfill()
        }
        await fulfillment(of: [progressed], timeout: 2)
        let completedBeforeRelease = completed.value
        gate.open()
        await progress.value
        let admission = try accepted(await pending.value)
        XCTAssertTrue(completedBeforeRelease)
        XCTAssertFalse(admission.approvalRequired)
        XCTAssertEqual(gate.calls, 1)
        let delivery = try await deliveredAuthority(admission.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
    }

    @MainActor
    func testConcurrentSlowSameChainLookupsDoNotReserveApprovalSlots() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_010)
        let original = try await removalSnapshot()
        for id in 61_011...61_013 { _ = try await admittedSigning(account, id: id) }
        let first = try sameChainFixture(id: 61_014, address: account.normalizedAddress)
        let second = try sameChainFixture(id: 61_015, address: account.normalizedAddress)
        let entered = expectation(description: "Both same-actor lookups entered")
        entered.expectedFulfillmentCount = 2
        let gate = SameChainLookupGate(entered: entered, expectedCalls: 2)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let firstPending = Task { await lookupBridge.enqueue(ingress: first.ingress, profileIdentifier: nil) }
        let secondPending = Task { await lookupBridge.enqueue(ingress: second.ingress, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        let beforeRelease = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(beforeRelease.records.filter(\.state.isActive).count, 3)
        XCTAssertFalse(beforeRelease.records.contains { $0.id == first.request.id || $0.id == second.request.id })
        gate.open()
        let admissions = try await [accepted(firstPending.value), accepted(secondPending.value)]
        for admission in admissions {
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        XCTAssertEqual(gate.calls, 2)
        let after = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(after.records.filter(\.state.isActive).count, 3)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
    }

    @MainActor
    func testSlowSameChainLookupRechecksRevokedOrChangedAuthority() async throws {
        let account = authorityTestAccount()
        for (index, revoke) in [true, false].enumerated() {
            let base = 61_030 + index * 10
            _ = try await grantAuthority(account, id: base)
            let original = try await removalSnapshot()
            let switching = try sameChainFixture(id: base + 1, address: account.normalizedAddress)
            let changedChain = try sameChainFixture(id: base + 2, chainId: "0xa", address: account.normalizedAddress)
            let entered = expectation(description: "Authority recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let changed = expectation(description: "Authority changed while lookup is blocked")
            let change = Task {
                if revoke {
                    guard case .revoked = await otherBridge.revoke(
                        configurationKey: switching.request.configurationKey, provider: .ethereum,
                        attempt: attempt(for: base + 3), expected: original.version, profileIdentifier: nil
                    ) else { return XCTFail("Expected revocation during lookup") }
                } else {
                    let admission = try accepted(await otherBridge.enqueue(ingress: changedChain.ingress, profileIdentifier: nil))
                    let result = await otherBridge.completeImmediate(handle: admission.handle, resolution: .ethereumChain("0xa"))
                    XCTAssertEqual(result, .persisted)
                }
                changed.fulfill()
            }
            await fulfillment(of: [changed], timeout: 2)
            gate.open()
            try await change.value
            guard case .unauthorized(let current, false) = await pending.value else {
                return XCTFail("A stale same-chain result must not commit after authority changes")
            }
            XCTAssertNotEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, revoke ? original.ethereumChainId : "0xa")
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertFalse(profile.records.contains { $0.id == switching.request.id })
        }
    }

    @MainActor
    func testSlowSameChainLookupRechecksDeadlineAndCancellation() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_050)
        for (index, cancel) in [false, true].enumerated() {
            let switching = try sameChainFixture(id: 61_051 + index, address: account.normalizedAddress)
            let entered = expectation(description: "Abandoned admission lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            if cancel { pending.cancel() }
            else { testClock.setDate(switching.request.admissionDeadline.addingTimeInterval(1)) }
            gate.open()
            let result = await pending.value
            switch (cancel, result) {
            case (false, .expired), (true, .unavailable): break
            default: XCTFail("Expired and canceled lookups must not admit a request")
            }
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertFalse(profile.records.contains { $0.id == switching.request.id })
        }
    }

    @MainActor
    func testSameChainAdmissionExpiresWhenFinalProfileReadCrossesDeadline() async throws {
        let request = try sameChainFixture(id: 61_053, address: "")
        let deadline = request.request.admissionDeadline
        let testClock = try XCTUnwrap(clock)
        testClock.setDate(deadline.addingTimeInterval(-1))
        let lookupFinished = LockedTestValue(false)
        let finalReads = LockedTestValue(0)
        let target = defaultProfileURL
        let originalProfile = try Data(contentsOf: target)
        let testBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: { chainID in
            defer { lookupFinished.value = true }
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainID)
        }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if lookupFinished.value, url == target {
                    finalReads.increment()
                    testClock.setDate(deadline.addingTimeInterval(1))
                }
                return data
            }
        })

        let result = await testBridge.enqueue(ingress: request.ingress, profileIdentifier: nil)
        XCTAssertGreaterThan(finalReads.value, 0)
        XCTAssertGreaterThan(testClock.date, deadline)
        guard case .expired = result else {
            return XCTFail("A same-chain switch expiring during its final profile read must not be admitted")
        }
        XCTAssertEqual(try Data(contentsOf: target), originalProfile)
    }

    @MainActor
    func testSlowSameChainLookupRechecksOriginAndProfileCapacity() async throws {
        let account = authorityTestAccount()
        for (index, fillsProfile) in [false, true].enumerated() {
            let base = 61_060 + index * 20
            let host = fillsProfile ? "profile-capacity.example" : "origin-capacity.example"
            _ = try await grantAuthority(account, id: base, host: host)
            var activeHandles = [RequestHandle]()
            let initialCount = fillsProfile ? ExtensionBridge.maximumRequests - 1 : ExtensionBridge.maximumRequestsPerHost - 1
            for offset in 0..<initialCount {
                let pendingHost = fillsProfile ? "capacity-\(offset / ExtensionBridge.maximumRequestsPerHost).example" : host
                let fixture = try makeFixture(id: base + 1 + offset, host: pendingHost)
                activeHandles.append(try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle)
            }
            let switching = try sameChainFixture(id: base + 10, address: account.normalizedAddress, host: host)
            let finalSlot = try makeFixture(id: base + 11, host: fillsProfile ? "last-slot.example" : host)
            let entered = expectation(description: "Capacity recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let filled = expectation(description: "Final active slot filled while lookup is blocked")
            let fill = Task {
                let result = await otherBridge.enqueue(ingress: finalSlot.ingress, profileIdentifier: nil)
                filled.fulfill()
                return result
            }
            await fulfillment(of: [filled], timeout: 2)
            gate.open()
            activeHandles.append(try accepted(await fill.value).handle)
            guard case .rejected = await pending.value else {
                return XCTFail("Admission must recheck capacity after lookup")
            }
            XCTAssertEqual(gate.calls, 1)
            for handle in activeHandles {
                let rejected = await bridge.reject(handle: handle)
                XCTAssertEqual(rejected, .persisted)
            }
        }
    }

    @MainActor
    func testSlowSameChainLookupRechecksReplayAndDuplicateIdentity() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_100)
        for (index, mismatches) in [false, true].enumerated() {
            let switching = try sameChainFixture(id: 61_101 + index * 2, address: account.normalizedAddress)
            var raw = switching.ingress.canonicalPayload.json
            if mismatches { raw["id"] = switching.request.id + 1 }
            let duplicate = try authorityFixture(raw)
            let entered = expectation(description: "Replay recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let admitted = expectation(description: "Duplicate admitted while first lookup is blocked")
            let duplicateTask = Task {
                let result = await otherBridge.enqueue(ingress: duplicate.ingress, profileIdentifier: nil)
                admitted.fulfill()
                return result
            }
            await fulfillment(of: [admitted], timeout: 2)
            gate.open()
            let duplicateAdmission = try accepted(await duplicateTask.value)
            let result = await pending.value
            if mismatches {
                guard case .rejected = result else { return XCTFail("A conflicting attempt must not reuse the prepared result") }
            } else {
                let replay = try accepted(result)
                XCTAssertEqual(replay.handle, duplicateAdmission.handle)
                XCTAssertEqual(replay.nativeDeliveryNonce, duplicateAdmission.nativeDeliveryNonce)
                XCTAssertEqual(replay.admissionKind, .replay)
                XCTAssertFalse(replay.approvalRequired)
            }
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertEqual(profile.records.filter { $0.enqueueAttempt == switching.request.enqueueAttempt }.count, 1)
        }
    }

    @MainActor
    func testSlowSameChainLookupLimitKeepsCanceledReadsCountedUntilTheyFinish() async throws {
        let requests = try (0..<ExtensionBridge.maximumRequests).map { index in
            try sameChainFixture(id: 61_120 + index, address: "", host: "lookup-\(index).example")
        }
        let overflow = try sameChainFixture(id: 61_140, address: "", host: "lookup-overflow.example")
        let entered = expectation(description: "Every permitted lookup entered")
        entered.expectedFulfillmentCount = ExtensionBridge.maximumRequests
        let gate = SameChainLookupGate(entered: entered, expectedCalls: ExtensionBridge.maximumRequests)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let pending = requests.map { request in
            Task { await lookupBridge.enqueue(ingress: request.ingress, profileIdentifier: nil) }
        }
        await fulfillment(of: [entered], timeout: 5)
        pending[0].cancel()
        let overflowFinished = expectation(description: "Overflow rejected before blocked lookups finish")
        let overflowTask = Task {
            let result = await lookupBridge.enqueue(ingress: overflow.ingress, profileIdentifier: nil)
            overflowFinished.fulfill()
            return result
        }
        await fulfillment(of: [overflowFinished], timeout: 2)
        let beforeRelease = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertTrue(beforeRelease.records.isEmpty)
        gate.open()
        guard case .unavailable = await overflowTask.value else {
            return XCTFail("A canceled but unfinished lookup must retain its in-flight slot")
        }
        for (index, task) in pending.enumerated() {
            let result = await task.value
            if index == 0 {
                guard case .unavailable = result else { return XCTFail("Canceled lookup must not admit a request") }
            } else {
                XCTAssertFalse(try accepted(result).approvalRequired)
            }
        }
        XCTAssertEqual(gate.calls, ExtensionBridge.maximumRequests)
        let retry = try accepted(await lookupBridge.enqueue(ingress: overflow.ingress, profileIdentifier: nil))
        XCTAssertFalse(retry.approvalRequired)
        XCTAssertEqual(gate.calls, ExtensionBridge.maximumRequests + 1)
        let after = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertFalse(after.records.contains { $0.id == requests[0].request.id })
    }

    @MainActor
    func testSwitchCannotTreatDappChainAsNativeSameChainContext() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_110)
        let original = try await removalSnapshot()
        let template = try makeFixture(id: 60_111, name: "switchEthereumChain")
        var raw = template.ingress.canonicalPayload.json
        raw["body"] = ["address": account.normalizedAddress, "chainId": "0xa", "object": ["chainId": "0xa"]]
        let switching = try authorityFixture(raw)
        XCTAssertNil(switching.request.authorizedEthereumChainId)
        let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        let record = try XCTUnwrap(profile.records.first { $0.handle == enqueued.handle })
        XCTAssertNil(record.state.request?.request(for: record).authorizedEthereumChainId)
        let hydrated = try XCTUnwrap(ExtensionRequestProfile(state: profile).request(for: record))
        XCTAssertEqual(hydrated.authorizedEthereumChainId, "0x1")
        var catalogReads = 0
        let admission = DappRequestAdmission(store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
            catalogReads += 1
            return nil
        })
        let disposition = await admission.materialize(handle: enqueued.handle)
        XCTAssertEqual(disposition, .approvalRequired)
        XCTAssertEqual(catalogReads, 1)
        let emptyCatalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [])
        let deniedAdmission = DappRequestAdmission(
            store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: { emptyCatalog }
        )
        let denied = await deniedAdmission.materialize(handle: enqueued.handle)
        XCTAssertEqual(denied, .responseReady)
        let delivery = try await deliveredAuthority(enqueued.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertNil(delivery.response["result"])
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
        XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
    }

    private final class SameChainLookupGate: Sendable {
        private let entered: XCTestExpectation
        private let expectedCalls: Int
        private let released = BlockingTestGate()
        private let callCount = LockedTestValue(0)

        init(entered: XCTestExpectation, expectedCalls: Int = 1) {
            self.entered = entered
            self.expectedCalls = expectedCalls
        }

        var calls: Int { callCount.value }

        func resolve(_ chainId: Int) -> ApprovalNetworkResolution {
            if callCount.increment() <= expectedCalls { entered.fulfill() }
            released.wait()
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainId)
        }

        func open() { released.open() }
    }
}

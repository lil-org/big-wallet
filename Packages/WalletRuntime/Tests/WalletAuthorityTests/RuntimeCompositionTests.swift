import Foundation
import Security
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class RuntimeCompositionTests: XCTestCase {
    func testLegacyOwnerRetriesUnavailablePreferencesAndCompletesOnlyOnce() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let reads = Mutex(0)
        let defaults = Defaults(storage: storage, migration: .owner {
            let attempt = reads.withLock { $0 += 1; return $0 }
            return attempt == 1 ? nil : [:]
        })
        try defaults.withStorage { _ in }
        XCTAssertFalse(storage.bool(forKey: "didMigrateLegacyDefaults"))
        for _ in 0..<2 { try defaults.withStorage { _ in } }
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertTrue(storage.bool(forKey: "didMigrateLegacyDefaults"))

        let later = Defaults(storage: storage, migration: .owner {
            XCTFail("Completed migration read legacy preferences again")
            return ["walletsAndAccountsNames": ["wallet": "Saved name"]]
        })
        try later.withStorage { XCTAssertTrue(Defaults.readNames(from: $0).isEmpty) }
    }

    func testLegacyOwnerCompletesAnEmptyMigration() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let helper = Defaults(storage: storage, migration: .observer)
        for _ in 0..<3 {
            try helper.withStorage { XCTAssertTrue(helper.mayImportLegacyNames(from: $0)) }
        }
        XCTAssertFalse(storage.bool(forKey: "didMigrateLegacyDefaults"))

        let owner = Defaults(storage: storage, migration: .owner { [:] },
                             onLegacyNamesMigrated: { XCTFail("An empty migration announced a label change") })
        try owner.withStorage { _ in }
        XCTAssertTrue(storage.bool(forKey: "didMigrateLegacyDefaults"))
        try helper.withStorage { XCTAssertFalse(helper.mayImportLegacyNames(from: $0)) }
    }

    func testOwnerRefreshRetriesUnavailableLegacyNamesWhileShowingSharedLabels() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Defaults.writeNames(["current": "Shared"], to: fixture.preferences)
        let available = Mutex(false)
        let owner = Defaults(storage: fixture.preferences, migration: .owner {
            available.withLock { $0 } ? ["walletsAndAccountsNames": ["older": "Legacy"]] : nil
        })
        let metadata = WalletsMetadataService(preferences: owner)
        let current = WalletSnapshot(id: "current", isMnemonic: true, accounts: [])
        let older = WalletSnapshot(id: "older", isMnemonic: true, accounts: [])

        await metadata.reload()
        XCTAssertEqual(metadata.getWalletName(wallet: current), "Shared")
        XCTAssertNil(metadata.getWalletName(wallet: older))
        XCTAssertFalse(metadata.namesReadPending)
        available.withLock { $0 = true }
        await metadata.reload()
        XCTAssertEqual(metadata.getWalletName(wallet: current), "Shared")
        XCTAssertEqual(metadata.getWalletName(wallet: older), "Legacy")
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testOwnerMigrationRefreshesAnAlreadyOpenHelperAfterUnlockingNames() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let storage = fixture.preferences
        let helper = Defaults(storage: storage, fileLock: Defaults.namesLock(in: fixture.root), migration: .observer)
        try helper.withStorage { XCTAssertTrue(Defaults.readNames(from: $0).isEmpty) }

        let refreshed = Mutex([[String: String]]())
        let owner = Defaults(storage: storage, fileLock: Defaults.namesLock(in: fixture.root),
                             migration: .owner { ["walletsAndAccountsNames": ["wallet": "Savings"]] },
                             onLegacyNamesMigrated: {
            do {
                let names = try helper.withStorage { Defaults.readNames(from: $0) }
                refreshed.withLock { $0.append(names) }
            } catch { XCTFail("Helper could not read migrated labels: \(error)") }
        })
        XCTAssertThrowsError(try owner.withStorage { _ in throw Defaults.StorageError.unavailable })
        try owner.withStorage { _ in }
        XCTAssertEqual(refreshed.withLock { $0 }, [["wallet": "Savings"]])
    }

    func testTransportMaterializesApprovalWithoutWalletOrVaultStorage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = NativeTransportRuntime(composition: fixture.composition,
            solanaEndpoints: AuthorityTestSolanaEndpoints())
        let origin = "https://runtime.example"
        guard case .snapshot(let authority) = await runtime.requests.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil) else { return XCTFail("Expected authority") }
        let raw: [String: Any] = [
            "id": 1, "name": "requestAccounts", "provider": "ethereum", "body": ["address": ""],
            "host": "runtime.example", "configurationKey": origin,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
            "workflowVersion": ExtensionBridge.workflowVersion, "authority": authority.version.json,
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner),
              case .accepted(let handle, _, _, _, _) = await runtime.requests.enqueue(ingress: ingress, profileIdentifier: nil)
        else { return XCTFail("Expected admission") }
        let result = await runtime.admission.materialize(handle: handle)
        XCTAssertEqual(result, .approvalRequired)
        guard case .found(let snapshot) = await runtime.requests.load(handle: handle) else {
            return XCTFail("Expected retained approval")
        }
        XCTAssertEqual(snapshot.phase, .queued)
    }

    func testSlowAdmissionPreferenceSynchronizationReleasesActorAndBridgeLock() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let storage = fixture.preferences
        let savedNetwork = EthereumNetworkFromDapp(
            chainId: "0x1", rpcUrls: ["https://saved.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUSTOM"), chainName: "Custom"
        )
        storage.set(try JSONEncoder().encode([savedNetwork]), forKey: SharedDefaults.customEthereumNetworksKey)
        let reads = Mutex(0)
        let entered = expectation(description: "Fresh preference synchronization entered")
        let release = DispatchGroup()
        release.enter()
        let released = Mutex(false)
        let open: @Sendable () -> Void = {
            let shouldRelease = released.withLock { value in
                guard !value else { return false }
                value = true
                return true
            }
            if shouldRelease { release.leave() }
        }
        defer { open() }
        let cache = CustomNetworkCache(loader: {
            SharedDefaults.loadCustomNetworkSnapshotResult(from: storage, synchronizeDefaults: { _ in
                let read = reads.withLock { $0 += 1; return $0 }
                if read == 2 {
                    entered.fulfill()
                    release.wait()
                }
                return true
            })
        })
        XCTAssertNotNil(cache.snapshot().entriesByChainId[1])
        var dependencies = fixture.composition.dependencies
        dependencies.customSnapshot = { cache.snapshot() }
        dependencies.routingCustomSnapshot = { cache.routingSnapshot() }
        dependencies.freshCustomSnapshot = { cache.refreshSnapshot() }
        let composition = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: dependencies)
        let runtime = NativeTransportRuntime(composition: composition, solanaEndpoints: AuthorityTestSolanaEndpoints())
        let otherRuntime = NativeTransportRuntime(composition: fixture.composition, solanaEndpoints: AuthorityTestSolanaEndpoints())
        let origin = "https://runtime.example"
        let unrelatedOrigin = "https://unrelated.example"
        guard case .snapshot(let authority) = await runtime.requests.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ), case .snapshot(let unrelated) = await runtime.requests.configurationSnapshot(
            configurationKey: unrelatedOrigin, profileIdentifier: nil
        ) else { return XCTFail("Expected initial authority") }
        let raw: [String: Any] = [
            "id": 10, "name": "switchEthereumChain", "provider": "ethereum",
            "body": ["address": "", "chainId": "0x1", "object": ["chainId": "0x1"]],
            "host": "runtime.example", "configurationKey": origin,
            "enqueueAttempt": "00000000000000000000000000000010",
            "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
            "workflowVersion": ExtensionBridge.workflowVersion, "authority": authority.version.json,
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
        ) else { return XCTFail("Expected ingress") }
        storage.set(Data("[]".utf8), forKey: SharedDefaults.customEthereumNetworksKey)
        let pending = Task { await runtime.requests.enqueue(ingress: ingress, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        let progressed = expectation(description: "Bridge operations completed during preference synchronization")
        let completed = Mutex(false)
        let progress = Task {
            guard case .snapshot(let current) = await runtime.requests.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
            ) else { return XCTFail("The same actor must remain responsive") }
            XCTAssertEqual(current.version, authority.version)
            guard case .revoked = await runtime.requests.revoke(
                configurationKey: unrelatedOrigin, provider: .ethereum,
                attempt: "00000000000000000000000000000011", expected: unrelated.version, profileIdentifier: nil
            ) else { return XCTFail("Unrelated revocation must proceed during synchronization") }
            guard case .snapshot = await otherRuntime.requests.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
            ) else { return XCTFail("Independent stores must retain access to the bridge lock") }
            completed.withLock { $0 = true }
            progressed.fulfill()
        }
        await fulfillment(of: [progressed], timeout: 2)
        let completedBeforeRelease = completed.withLock { $0 }
        open()
        await progress.value
        XCTAssertTrue(completedBeforeRelease)
        guard case .accepted(let handle, false, _, _, _) = await pending.value else {
            return XCTFail("Fresh storage must produce the unknown-chain response")
        }
        XCTAssertEqual(reads.withLock { $0 }, 2)
        guard case .response(let delivered) = await runtime.requests.prepareResponseDelivery(
            handle: handle, configurationKey: origin, document: testDocumentIdentity
        ) else { return XCTFail("Expected persisted unknown-chain response") }
        let response = try XCTUnwrap(delivered.json["response"] as? [String: Any])
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4902)
        guard case .snapshot(let current) = await runtime.requests.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ) else { return XCTFail("Expected retained authority") }
        XCTAssertEqual(current.version, authority.version)
    }

    func testSlowAdmissionRefreshDefersCustomRoutingAndCompletionWithoutBlockingRevocation() async throws {
        for (invalidateBeforeCompletion, removeTarget) in [(false, false), (true, false), (false, true)] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
            let storage = fixture.preferences
            let networks = [1, 10].map { chainId in
                EthereumNetworkFromDapp(
                    chainId: String.hex(chainId, withPrefix: true), rpcUrls: ["https://custom.example/\(chainId)"],
                    blockExplorerUrls: [], nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUSTOM"),
                    chainName: "Custom \(chainId)"
                )
            }
            storage.set(try JSONEncoder().encode(networks), forKey: SharedDefaults.customEthereumNetworksKey)
            let reads = Mutex(0)
            let refreshEntered = expectation(description: "Admission refresh holds storage during synchronization")
            let routingLookupsEntered = expectation(description: "Completion and RPC routing lookups begin")
            routingLookupsEntered.expectedFulfillmentCount = 2
            let routingFinished = expectation(description: "RPC routing lookup completed")
            let release = DispatchGroup()
            release.enter()
            let released = Mutex(false)
            let open: @Sendable () -> Void = {
                let shouldRelease = released.withLock { value in
                    guard !value else { return false }
                    value = true
                    return true
                }
                if shouldRelease { release.leave() }
            }
            defer { open() }
            let cache = CustomNetworkCache(loader: {
                let read = reads.withLock { $0 += 1; return $0 }
                return SharedDefaults.loadCustomNetworkSnapshotResult(from: storage, synchronizeDefaults: { preferences in
                    if read == (removeTarget ? 3 : 2) {
                        refreshEntered.fulfill()
                        release.wait()
                    }
                    return preferences.synchronize()
                })
            })
            XCTAssertEqual(cache.snapshot().orderedEntries.count, 2)
            var dependencies = fixture.composition.dependencies
            dependencies.customSnapshot = { cache.snapshot() }
            dependencies.routingCustomSnapshot = {
                routingLookupsEntered.fulfill()
                return cache.routingSnapshot()
            }
            dependencies.freshCustomSnapshot = { cache.refreshSnapshot() }
            let composition = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: dependencies)
            let runtime = NativeTransportRuntime(composition: composition, solanaEndpoints: AuthorityTestSolanaEndpoints())
            let unrelatedRuntime = NativeTransportRuntime(composition: fixture.composition, solanaEndpoints: AuthorityTestSolanaEndpoints())
            func ingress(id: Int, host: String, chainId: String) async throws -> ExtensionBridge.Ingress {
                let origin = "https://\(host)"
                guard case .snapshot(let authority) = await runtime.requests.configurationSnapshot(
                    configurationKey: origin, profileIdentifier: nil
                ) else { throw CocoaError(.coderInvalidValue) }
                let raw: [String: Any] = [
                    "id": id, "name": "switchEthereumChain", "provider": "ethereum",
                    "body": ["address": "", "chainId": "0x1", "object": ["chainId": chainId]],
                    "host": host, "configurationKey": origin,
                    "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                    "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
                    "workflowVersion": ExtensionBridge.workflowVersion, "authority": authority.version.json,
                ]
                let request = try XCTUnwrap(SafariRequest(json: raw))
                guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
                    request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
                ) else { throw CocoaError(.coderInvalidValue) }
                return ingress
            }
            let changing = try await ingress(id: 30, host: "completion.example", chainId: "0xa")
            guard case .accepted(let handle, true, _, _, _) = await runtime.requests.enqueue(
                ingress: changing, profileIdentifier: nil
            ) else { return XCTFail("Expected a pending different-chain request") }
            let completionResolution: ImmediateResolution
            if removeTarget {
                guard case .found(let snapshot) = await runtime.requests.load(handle: handle),
                      let binding = snapshot.requestBinding else { return XCTFail("Expected switch binding") }
                let processor = composition.makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
                guard case .immediate(let resolution) = await processor.prepare(binding, catalog: nil) else {
                    return XCTFail("Expected preparation to find the custom target before its removal")
                }
                completionResolution = resolution
                XCTAssertEqual(reads.withLock { $0 }, 2)
                storage.set(try JSONEncoder().encode([networks[0]]), forKey: SharedDefaults.customEthereumNetworksKey)
            } else {
                completionResolution = .ethereumChain("0xa")
            }
            let sameChain = try await ingress(id: 31, host: "admission.example", chainId: "0x1")
            let unrelatedOrigin = "https://unrelated.example"
            guard case .snapshot(let unrelated) = await runtime.requests.configurationSnapshot(
                configurationKey: unrelatedOrigin, profileIdentifier: nil
            ) else { return XCTFail("Expected unrelated authority") }
            let admission = Task { await runtime.requests.enqueue(ingress: sameChain, profileIdentifier: nil) }
            await fulfillment(of: [refreshEntered], timeout: 2)
            if invalidateBeforeCompletion {
                let invalidated = expectation(description: "Cache invalidation does not wait for storage")
                let invalidationFinished = Mutex(false)
                DispatchQueue.global().async {
                    cache.invalidate()
                    invalidationFinished.withLock { $0 = true }
                    invalidated.fulfill()
                }
                await fulfillment(of: [invalidated], timeout: 2)
                if !invalidationFinished.withLock({ $0 }) { open() }
            }
            let completionFinished = expectation(description: "Custom-chain completion returned")
            let completedBeforeRelease = Mutex(false)
            let completion = Task {
                let result = await runtime.requests.completeImmediate(handle: handle, resolution: completionResolution)
                completedBeforeRelease.withLock { $0 = !released.withLock { $0 } }
                completionFinished.fulfill()
                return result
            }
            let resolver = composition.networks
            let routingResult = Mutex<EthereumNetworkResolution?>(nil)
            let routedBeforeRelease = Mutex(false)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = resolver.resolve(chainId: 10)
                routedBeforeRelease.withLock { $0 = !released.withLock { $0 } }
                routingResult.withLock { $0 = result }
                routingFinished.fulfill()
            }
            await fulfillment(of: [routingLookupsEntered], timeout: 2)
            let progressed = expectation(description: "Revocation proceeds while network storage is held")
            let progress = Task {
                guard case .snapshot = await runtime.requests.configurationSnapshot(
                    configurationKey: "https://completion.example", profileIdentifier: nil
                ), case .revoked = await runtime.requests.revoke(
                    configurationKey: unrelatedOrigin, provider: .ethereum,
                    attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                    expected: unrelated.version, profileIdentifier: nil
                ), case .snapshot = await unrelatedRuntime.requests.configurationSnapshot(
                    configurationKey: unrelatedOrigin, profileIdentifier: nil
                ) else { return XCTFail("Network reads must not retain the bridge actor or store lock") }
                progressed.fulfill()
            }
            await fulfillment(of: [progressed], timeout: 2)
            open()
            await progress.value
            let completionResult = await completion.value
            XCTAssertEqual(completionResult, removeTarget ? .ownershipLost : .persisted)
            await fulfillment(of: [completionFinished, routingFinished], timeout: 2)
            XCTAssertFalse(completedBeforeRelease.withLock { $0 })
            XCTAssertFalse(routedBeforeRelease.withLock { $0 })
            XCTAssertEqual(routingResult.withLock { $0?.resolvedNetwork?.network.chainId }, removeTarget ? nil : 10)
            let admissionResult = await admission.value
            if invalidateBeforeCompletion {
                guard case .unavailable = admissionResult else { return XCTFail("A superseded refresh must remain retryable") }
            } else {
                guard case .accepted(_, false, _, _, _) = admissionResult else { return XCTFail("Expected completed same-chain admission") }
            }
            guard case .snapshot(let selected) = await runtime.requests.configurationSnapshot(
                configurationKey: "https://completion.example", profileIdentifier: nil
            ) else { return XCTFail("Expected selected custom chain") }
            XCTAssertEqual(selected.ethereumChainId, removeTarget ? "0x1" : "0xa")
            XCTAssertEqual(reads.withLock { $0 }, invalidateBeforeCompletion || removeTarget ? 3 : 2)
            if removeTarget {
                guard case .found(let pending) = await runtime.requests.load(handle: handle) else {
                    return XCTFail("Removed custom target must leave the request pending")
                }
                XCTAssertEqual(pending.phase, .queued)
                guard case .pending = await runtime.requests.prepareResponseDelivery(
                    handle: handle, configurationKey: "https://completion.example", document: testDocumentIdentity
                ) else { return XCTFail("Removed custom target must not publish a success response") }
            }
        }
    }

    func testNativeChainCompletionRetriesUnavailableRoutingWithoutLosingReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let network = EthereumNetworkFromDapp(
            chainId: "0xa", rpcUrls: ["https://custom.example/10"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"), chainName: "Custom"
        )
        let snapshot = CustomNetworkSnapshot(records: [network])
        let available = Mutex(true)
        let cache = CustomNetworkCache(loader: {
            available.withLock { $0 } ? .loaded(snapshot) : .unavailable
        })
        XCTAssertNotNil(cache.snapshot().entriesByChainId[10])
        var dependencies = fixture.composition.dependencies
        dependencies.customSnapshot = { cache.snapshot() }
        dependencies.routingCustomSnapshot = { cache.routingSnapshot() }
        dependencies.freshCustomSnapshot = { cache.refreshSnapshot() }
        let composition = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: dependencies)
        let bridge = composition.requests
        let origin = "https://completion.example"
        guard case .snapshot(let authority) = await bridge.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ) else { return XCTFail("Expected initial authority") }
        let raw: [String: Any] = [
            "id": 32, "name": "switchEthereumChain", "provider": "ethereum",
            "body": ["address": "", "chainId": "0x1", "object": ["chainId": "0xa"]],
            "host": "completion.example", "configurationKey": origin,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
            "workflowVersion": ExtensionBridge.workflowVersion, "authority": authority.version.json,
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
        ), case .accepted(let handle, true, _, _, let nonce) = await bridge.enqueue(
            ingress: ingress, profileIdentifier: nil
        ) else { return XCTFail("Expected pending chain switch") }
        let owner = try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: UUID(), processIdentifier: 42,
            processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
            bundleURL: URL(fileURLWithPath: "/tmp/Big Wallet.app"),
            marketingVersion: "1.0.99", buildVersion: "148"
        ))
        let recorded = await bridge.recordNativeDeliveryReceipt(handle: handle, nativeDeliveryNonce: nonce, owner: owner)
        XCTAssertEqual(recorded, .persisted)
        guard case .found(let delivered) = await bridge.load(handle: handle),
              let binding = delivered.requestBinding else { return XCTFail("Expected native request binding") }
        let processor = composition.makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        guard case .immediate(let resolution) = await processor.prepare(binding, catalog: nil),
              case .ethereumChain("0xa") = resolution else { return XCTFail("Expected prepared chain switch") }

        available.withLock { $0 = false }
        cache.invalidate()
        let unavailable = await bridge.completeNativeImmediate(
            handle: handle, nativeDeliveryNonce: nonce,
            runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier, resolution: resolution
        )
        XCTAssertEqual(unavailable, .retryablePersistenceFailure)
        guard case .found(let pending) = await bridge.load(handle: handle),
              case .snapshot(let unchanged) = await bridge.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
              ) else { return XCTFail("Routing failure must leave native delivery readable") }
        XCTAssertEqual(pending.phase, .queued)
        XCTAssertEqual(pending.nativeDeliveryReceipt, delivered.nativeDeliveryReceipt)
        XCTAssertEqual(pending.requestBinding, binding)
        XCTAssertEqual(unchanged.version, authority.version)
        XCTAssertEqual(unchanged.ethereumChainId, "0x1")
        guard case .pending = await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: origin, document: testDocumentIdentity
        ) else { return XCTFail("Unavailable routing must not publish a terminal response") }

        available.withLock { $0 = true }
        let recovered = await bridge.completeNativeImmediate(
            handle: handle, nativeDeliveryNonce: nonce,
            runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier, resolution: resolution
        )
        XCTAssertEqual(recovered, .persisted)
        guard case .response(let delivery) = await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: origin, document: testDocumentIdentity
        ), case .snapshot(let selected) = await bridge.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ) else { return XCTFail("Recovered routing must complete the original request") }
        let response = try XCTUnwrap(delivery.json["response"] as? [String: Any])
        XCTAssertTrue(response["result"] is NSNull)
        XCTAssertNil(response["error"])
        XCTAssertEqual(selected.ethereumChainId, "0xa")
    }

    func testPopupConstructsOneVaultAndMetadataReaderWithoutManagement() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let spy = ConstructionSpy(preferences: fixture.preferences)
        var dependencies = PopupAuthorityRuntime.Dependencies()
        dependencies.makeVault = { _, _ in spy.makeVault() }
        dependencies.makeMetadata = spy.makeMetadata
        let runtime = PopupAuthorityRuntime(composition: fixture.composition,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting(),
            preparation: .init(prepare: { _, _, _ in AsyncThrowingStream { $0.finish() } },
                preflight: { _, _ in .unavailable(.init(info: nil, nextBaseFee: nil)) }),
            dependencies: dependencies)
        let first = runtime.makePopupApprovalAuthority(approvalSubjectTitle: { _ in "Approve" }, loadTransactionContext: { _ in nil })
        let second = runtime.makePopupApprovalAuthority(approvalSubjectTitle: { _ in "Approve" }, loadTransactionContext: { _ in nil })
        XCTAssertFalse(first === second)
        XCTAssertEqual(spy.constructed, ["metadata", "vault"])
    }

    func testApplicationConstructsOnlyItsPlatformManagementServices() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let spy = ConstructionSpy(preferences: fixture.preferences)
        var dependencies = WalletManagementServices.Dependencies()
        dependencies.makeKeychain = spy.makeKeychain
        dependencies.makeMetadata = spy.makeMetadata
        dependencies.notifications = .init(postLocalChange: {}, postMutation: {}, startObserving: { _, _ in },
            stopObserving: { _ in }, isExternalChange: { _ in false })
#if os(macOS)
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
        XCTAssertEqual(spy.constructed, ["keychain", "metadata"])
#else
        dependencies.makeVault = { _, _ in spy.makeVault() }
        dependencies.makeIntegrityKeyStore = spy.makeIntegrityKeyStore
        dependencies.vaultHostDefaults = fixture.preferences
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies)
        XCTAssertEqual(spy.constructed, ["keychain", "metadata", "vault", "integrity"])
#endif
        XCTAssertEqual(runtime.wallets.loadState, .idle)
    }

    func testRenameRequiresCurrentTargetAndAccessRegardlessOfUnrelatedCorruption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet"), reader.walletAttributes(id: "broken")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture,
                             "broken": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let originalWallets = reader.walletData
        let keychain = Keychain(copyMatching: reader.copyMatching,
            add: { _, _ in XCTFail("Rename added a Keychain item"); return errSecParam },
            update: { _, _ in XCTFail("Rename updated a Keychain item"); return errSecParam },
            delete: { _ in XCTFail("Rename deleted a Keychain item"); return errSecParam })
        var dependencies = WalletManagementServices.Dependencies()
        dependencies.makeKeychain = { keychain }
        dependencies.makeMetadata = { WalletsMetadataService(preferences: Defaults(storage: fixture.preferences)) }
        dependencies.notifications = .init(postLocalChange: {}, postMutation: {}, startObserving: { _, _ in },
            stopObserving: { _ in }, isExternalChange: { _ in false })
#if os(macOS)
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
#else
        dependencies.makeVault = { _, _ in SafariApprovalVault(fileURL: nil) }
        dependencies.makeIntegrityKeyStore = { UnusedIntegrityStore() }
        dependencies.vaultHostDefaults = fixture.preferences
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies)
#endif
        await assertWalletReload(runtime.wallets)
        await runtime.wallets.waitForNamesReload()
        let wallet = try XCTUnwrap(runtime.wallets.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let challenge = runtime.credentials.makeWalletAccessChallenge()
        defer { challenge.invalidate() }
        let grant = try XCTUnwrap(runtime.credentials.verify(
            password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword, as: UTF8.self), challenge: challenge))
        let access = try XCTUnwrap(runtime.credentials.accessSession(authorization: grant))
        defer { access.invalidate() }

        try await runtime.rename(wallet, to: "Savings", access: access)
        try await runtime.rename(wallet, account: account, to: "Daily", access: access)
        XCTAssertEqual(runtime.metadata.getWalletName(wallet: wallet), "Savings")
        XCTAssertEqual(runtime.metadata.getAccountName(walletId: wallet.id, account: account), "Daily")
        XCTAssertEqual(reader.walletData, originalWallets)
        reader.walletData["broken"] = Data("invalid".utf8)
        await assertWalletReload(runtime.wallets, succeeds: false)
        XCTAssertTrue(runtime.wallets.canExport(wallet))
        XCTAssertFalse(runtime.wallets.canEdit(wallet))
        XCTAssertTrue(runtime.wallets.canRename(wallet))
        XCTAssertTrue(runtime.wallets.canRename(wallet, account: account))
        try await runtime.rename(wallet, to: "Recovery wallet", access: access)
        try await runtime.rename(wallet, account: account, to: "Recovery account", access: access)
        XCTAssertEqual(runtime.metadata.getWalletName(wallet: wallet), "Recovery wallet")
        XCTAssertEqual(runtime.metadata.getAccountName(walletId: wallet.id, account: account), "Recovery account")
        let savedNames = Defaults.readNames(from: fixture.preferences)
        XCTAssertEqual(reader.walletData[wallet.id], originalWallets[wallet.id])
        XCTAssertEqual(reader.walletData["broken"], Data("invalid".utf8))

        reader.walletData = originalWallets
        await assertWalletReload(runtime.wallets)
        await runtime.wallets.waitForNamesReload()
        try await runtime.rename(wallet, to: "Recovery wallet", access: access)

        for replacement in [nil, Data("corrupt target".utf8), WalletCoreProxyTestVectors.ownedMnemonicWalletJSON] as [Data?] {
            reader.walletData[wallet.id] = replacement
            _ = await runtime.wallets.reloadFromStore()
            XCTAssertFalse(runtime.wallets.canRename(wallet))
            XCTAssertFalse(runtime.wallets.canRename(wallet, account: account))
            for target in [nil, account] as [WalletAccount?] {
                do {
                    try await runtime.rename(wallet, account: target, to: "Rejected", access: access)
                    XCTFail("Rename accepted a deleted, corrupt, or replaced target")
                } catch WalletKeyStoreError.accountNotFound {}
            }
            XCTAssertEqual(Defaults.readNames(from: fixture.preferences), savedNames)
            XCTAssertEqual(reader.walletData[wallet.id], replacement)
            XCTAssertEqual(reader.walletData["broken"], originalWallets["broken"])
        }

        reader.walletData = originalWallets
        access.invalidate()
        for target in [nil, account] as [WalletAccount?] {
            do {
                try await runtime.rename(wallet, account: target, to: "Rejected", access: access)
                XCTFail("Rename accepted invalid access")
            } catch WalletCredentialError.authorizationUnavailable {}
        }
        XCTAssertEqual(Defaults.readNames(from: fixture.preferences), savedNames)
        XCTAssertEqual(reader.walletData, originalWallets)
        XCTAssertEqual(reader.passwordData, WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword)
    }

    func testInterruptedRepairInvalidatesCachedRoutesAndNotifiesOtherReaders() async throws {
        let network = EthereumNetworkFromDapp(chainId: "0xa", rpcUrls: ["https://custom.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"), chainName: "Custom")
        let record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(network))
        for missingArchive in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let storage = fixture.preferences
            storage.set(try JSONSerialization.data(withJSONObject: [record, NSNull()]), forKey: SharedDefaults.customEthereumNetworksKey)
            let load: @Sendable () -> CustomNetworkSnapshotLoadResult = { SharedDefaults.loadCustomNetworkSnapshotResult(from: storage) }
            let cache = CustomNetworkCache(loader: load)
            let peer = CustomNetworkCache(loader: load, observesDarwinChanges: true)
            XCTAssertNotNil(cache.routingSnapshot()?.entriesByChainId[10])
            XCTAssertNotNil(peer.routingSnapshot()?.entriesByChainId[10])

            let repair = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: storage, validateAccess: {}))
            XCTAssertThrowsError(try fixture.composition.store.performCustomNetworkRecovery { beforeReset in
                var count = 0
                try SharedDefaults.recoverCustomNetworks(repair, in: storage, synchronizeDefaults: { preferences in
                    count += 1
                    return count < 4 && preferences.synchronize()
                }, beforeReset: beforeReset, validateAccess: {})
                throw CancellationError()
            }) { XCTAssertTrue($0 is CancellationError) }
            if missingArchive { storage.removeObject(forKey: SharedDefaults.customEthereumNetworksKey) }

            var dependencies = fixture.composition.dependencies
            let checks = LockedTestValue(0)
            dependencies.networkRecovery.archiveWasCleared = {
                try SharedDefaults.customNetworkArchiveWasCleared(in: storage, synchronizeDefaults: { preferences in
                    checks.increment() == 1 && preferences.synchronize()
                })
            }
            let invalidations = LockedTestValue(0)
            dependencies.invalidateCache = { cache.invalidate(); invalidations.increment() }
            let reopened = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: dependencies)
            for _ in 0..<2 {
                guard case .snapshot = await reopened.requests.configurationSnapshot(
                    configurationKey: "https://wallet.example", profileIdentifier: nil
                ) else { return XCTFail("Expected profile access to finish the interrupted reset") }
            }
            XCTAssertEqual(invalidations.value, 1)
            XCTAssertEqual(checks.value, 2)
            XCTAssertEqual(storage.string(forKey: CustomNetworkRecovery.pendingBackup), repair.backupKey)
            XCTAssertTrue(cache.routingSnapshot()?.entriesByChainId.isEmpty == true)
            XCTAssertNil(storage.object(forKey: CustomNetworkRecovery.pendingBackup))
            await expectEventually { peer.routingSnapshot()?.entriesByChainId.isEmpty == true }
        }
    }

    func testNetworkRecoveryUsesInjectedStorageAndRequiresCurrentAccess() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let original = Data([0x7b])
        storage.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        let calls = Mutex([String]())
        var compositionDependencies = fixture.composition.dependencies
        compositionDependencies.networkRecovery = CustomNetworkRecoveryOperations(prepare: { validate in
            calls.withLock { $0.append("prepare") }
            return try SharedDefaults.prepareCustomNetworkRecovery(from: storage, validateAccess: validate)
        }, recover: { recovery, validate, beforeReset in
            calls.withLock { $0.append("recover") }
            var count = 0
            try SharedDefaults.recoverCustomNetworks(recovery, in: storage, synchronizeDefaults: { preferences in
                count += 1
                return count < 4 && preferences.synchronize()
            }, beforeReset: beforeReset, validateAccess: validate)
        }, archiveWasCleared: { try SharedDefaults.customNetworkArchiveWasCleared(in: storage) })
        compositionDependencies.invalidateCache = { calls.withLock { $0.append("invalidate") } }
        let composition = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: compositionDependencies)
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = Data("network recovery password".utf8)
        let keychain = Keychain(copyMatching: reader.copyMatching)
        var management = WalletManagementServices.Dependencies()
        management.makeKeychain = { keychain }
        management.makeMetadata = { WalletsMetadataService(storage: storage) }
#if os(macOS)
        let runtime = AuthorityRuntime(composition: composition, management: management,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
#else
        management.makeVault = { _, _ in SafariApprovalVault(fileURL: nil) }
        management.makeIntegrityKeyStore = { UnusedIntegrityStore() }
        management.vaultHostDefaults = storage
        let runtime = AuthorityRuntime(composition: composition, management: management)
#endif
        let challenge = runtime.credentials.makeWalletAccessChallenge()
        defer { challenge.invalidate() }
        let grant = try XCTUnwrap(runtime.credentials.verify(password: "network recovery password", challenge: challenge))
        let access = try XCTUnwrap(runtime.credentials.accessSession(authorization: grant))
        let prepared = try await runtime.prepareCustomNetworkRecovery(access: access)
        let recovery = try XCTUnwrap(prepared)
        try await runtime.recoverCustomNetworks(recovery, access: access)
        let backup = try XCTUnwrap(storage.data(forKey: recovery.backupKey))
        let recovered = try XCTUnwrap(PropertyListSerialization.propertyList(from: backup, format: nil) as? [String: Any])
        XCTAssertEqual(recovered["archive"] as? Data, original)
        XCTAssertEqual((recovered["nodeOverrides"] as? [String: Any])?.count, 0)
        XCTAssertEqual(storage.data(forKey: SharedDefaults.customEthereumNetworksKey), Data("[]".utf8))
        XCTAssertEqual(calls.withLock { $0 }, ["prepare", "recover", "invalidate"])
        XCTAssertEqual(storage.string(forKey: CustomNetworkRecovery.pendingBackup), recovery.backupKey)
        guard case .snapshot = await composition.requests.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("The verified reset must be committed despite pending cleanup") }
        XCTAssertEqual(calls.withLock { $0 }, ["prepare", "recover", "invalidate"])
        guard case .loaded = SharedDefaults.loadCustomNetworkSnapshotResult(from: storage)
        else { return XCTFail("Expected an empty network archive") }
        XCTAssertNil(storage.object(forKey: CustomNetworkRecovery.pendingBackup))

        storage.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        access.invalidate()
        do {
            _ = try await runtime.prepareCustomNetworkRecovery(access: access)
            XCTFail("Recovery preparation accepted expired access")
        } catch WalletCredentialError.authorizationUnavailable {}
        do {
            try await runtime.recoverCustomNetworks(recovery, access: access)
            XCTFail("Recovery accepted expired access")
        } catch WalletCredentialError.authorizationUnavailable {}
        XCTAssertEqual(calls.withLock { $0 }, ["prepare", "recover", "invalidate"])
        XCTAssertEqual(storage.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
    }

    @MainActor
    private struct Fixture {
        let suite: String
        let root: URL
        let preferences: UserDefaultsPreferenceStorage
        let composition: AuthorityComposition

        init() throws {
            suite = "RuntimeComposition.\(UUID().uuidString)"
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            preferences = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            var dependencies = AuthorityComposition.Dependencies()
            dependencies.customSnapshot = { .empty }
            dependencies.routingCustomSnapshot = { .empty }
            dependencies.freshCustomSnapshot = { .loaded(.empty) }
            dependencies.definitionResult = { _ in .unavailable }
            dependencies.insertNetwork = { _ in .unavailable }
            dependencies.invalidateCache = {}
            composition = AuthorityComposition(configuration: .init(catalog: nil, catalogOwnedChainIds: [],
                storage: .init(containerURL: root), messages: .testingEnglish), dependencies: dependencies)
        }

        func remove() {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private final class ConstructionSpy {
        let preferences: UserDefaultsPreferenceStorage
        var constructed = [String]()

        init(preferences: UserDefaultsPreferenceStorage) { self.preferences = preferences }

        func makeKeychain() -> Keychain {
            constructed.append("keychain")
            return Keychain(copyMatching: { _, _ in XCTFail("Construction read wallet credentials"); return -25300 })
        }

        func makeMetadata() -> WalletsMetadataService {
            constructed.append("metadata")
            return WalletsMetadataService(storage: preferences)
        }

        func makeVault() -> SafariApprovalVault {
            constructed.append("vault")
            return SafariApprovalVault(fileURL: nil)
        }

        func makeIntegrityKeyStore() -> any SafariApprovalIntegrityKeyStoring {
            constructed.append("integrity")
            return UnusedIntegrityStore()
        }
    }

    private final class UnusedIntegrityStore: SafariApprovalIntegrityKeyStoring {
        func loadOrCreate() throws -> SecretBytes {
            XCTFail("Construction read vault integrity keys")
            throw CocoaError(.fileReadUnknown)
        }
    }
}

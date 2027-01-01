import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestChainAdditionTests: StoredRequestTestCase {
    @MainActor
    func testRevokedChainAdditionDoesNotInsertNetwork() async throws {
        let additions = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in additions.withValue { $0 += 1 }; return .completed }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: permit.request.configurationKey, profileIdentifier: nil
        ), case .revoked = store.revoke(
            configurationKey: permit.request.configurationKey, provider: .ethereum,
            attempt: attempt(for: 77_040), expected: authority.version, profileIdentifier: nil
        ), case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected revocation between authorization and execution")
        }
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 0)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    func testChainAdditionInsertsOnceUnderAuthorityLock() async throws {
        let additions = LockedTestValue(0)
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                XCTAssertTrue(permit.isExecuting)
                XCTAssertEqual(try? competingLock.tryAcquireExisting(), false)
                additions.withValue { $0 += 1 }
                return .completed
            }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 1)
        XCTAssertTrue(try competingLock.tryAcquireExisting())
        competingLock.release()
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: permit.handle, configurationKey: permit.request.configurationKey, access: .popup),
                       .readyWithNetworkChange)
        let item = InternalSafariRequest.CompletionIdentity(id: permit.handle.id, configurationKey: permit.request.configurationKey,
                                                            token: permit.handle.token)
        XCTAssertEqual(store.delivery.applyCompletedResponses([item], profileIdentifier: nil), [.appliedWithNetworkChange])
        XCTAssertEqual(store.delivery.applyCompletedResponses([item], profileIdentifier: nil), [.appliedWithNetworkChange])
        XCTAssertEqual(additions.value, 1)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x7ffffffffffffffe")
    }

    @MainActor
    func testChainAdditionRecordsSuccessAfterCancellationOrExpiryDuringInsertion() async throws {
        for cancel in [false, true] {
            let directory = rootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suite = "chain-addition-finalization.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let additions = LockedTestValue(0)
            let testClock = clock!
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory,
                dependencies: storeDependenciesForTesting(clock: { testClock.date }, completeChainAddition: { permit in
                    EthereumDappRequestProcessor.completeApprovedChainAddition(
                        permit: permit, catalogResolution: { _ in .unknown }, insertNetwork: { network in
                            let result = SharedDefaults.insertNetwork(network, to: defaults)
                            if result == .inserted {
                                additions.increment()
                                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                                else { testClock.setDate(permit.executionDeadline.addingTimeInterval(1)) }
                            }
                            return result
                        })
                }))
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected approved chain addition")
            }
            let writer = ExtensionBridge(store: store)
            let result = await Task { await writer.complete(permit: permit, result: completion) }.value
            XCTAssertEqual(result, .persisted)
            XCTAssertEqual(additions.value, 1)
            let repeated = await writer.complete(permit: permit, result: completion)
            XCTAssertEqual(repeated, .persisted)
            XCTAssertEqual(additions.value, 1)
            guard case .snapshot(let authority) = await writer.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
            ), case .response(let delivery) = await writer.prepareResponseDelivery(
                handle: permit.handle, configurationKey: permit.request.configurationKey, document: testDocumentIdentity
            ) else {
                return XCTFail("Expected committed chain addition")
            }
            XCTAssertEqual(authority.ethereumChainId, "0x7ffffffffffffffe")
            XCTAssertTrue(delivery.response["result"] is NSNull)
            XCTAssertNil(delivery.response["error"])
            XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
            let archive = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
            XCTAssertEqual(try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: archive).count, 1)
        }
    }

    @MainActor
    func testChainAdditionRetriesContentionWithSameApprovalWithoutBlockingBridge() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition-contention.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let networkLockURL = rootURL.appendingPathComponent("custom-networks.lock")
        let holder = AuthorityFileLock(fileURL: networkLockURL)
        let contender = AuthorityFileLock(fileURL: networkLockURL)
        let attempts = LockedTestValue(0)
        let additions = LockedTestValue(0)
        let executionIDs = LockedTestValue([UUID]())
        let entered = expectation(description: "Approved chain addition encountered storage contention")
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                XCTAssertTrue(permit.isExecuting)
                executionIDs.withValue { $0.append(permit.executionID) }
                let attempt = attempts.increment()
                return EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: { _ in .unknown },
                    insertNetwork: { network in
                        let result = SharedDefaults.insertNetwork(network, to: defaults, crossProcessLock: contender)
                        if result == .busy, attempt == 1 { entered.fulfill() }
                        if result == .inserted { additions.increment() }
                        return result
                    }
                )
            }
        ))
        let completionBridge = ExtensionBridge(store: store)
        bridge = completionBridge
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertTrue(try holder.tryAcquire())
        let finished = LockedTestValue(false)
        let pending = Task {
            let result = await completionBridge.complete(permit: permit, result: completion)
            finished.value = true
            return result
        }
        defer { holder.release(); pending.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(permit.isExecuting)
        XCTAssertFalse(finished.value)
        XCTAssertEqual(additions.value, 0)

        var progressedBeforeRelease = true
        for pass in 0..<2 {
            if pass > 0 { try await Task.sleep(for: .milliseconds(1_100)) }
            let progressed = expectation(description: "Unrelated bridge operations progress during chain-addition contention, pass \(pass)")
            let progressFinished = LockedTestValue(false)
            let progress = Task {
                let origin = "https://unrelated-chain-addition.example"
                guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                    configurationKey: origin, profileIdentifier: nil
                ), case .revoked = await completionBridge.revoke(
                    configurationKey: origin, provider: .ethereum, attempt: attempt(for: 77_045 + pass),
                    expected: authority.version, profileIdentifier: nil
                ), case .found(let snapshot) = await completionBridge.load(handle: permit.handle) else {
                    return XCTFail("Contention must release the bridge actor and authority store lock")
                }
                XCTAssertTrue(snapshot.hasActiveExecution)
                progressFinished.value = true
                progressed.fulfill()
            }
            await fulfillment(of: [progressed], timeout: 2)
            let didProgress = progressFinished.value
            progressedBeforeRelease = progressedBeforeRelease && didProgress
            XCTAssertTrue(permit.isExecuting)
            XCTAssertFalse(finished.value)
            XCTAssertEqual(additions.value, 0)
            if !didProgress { holder.release() }
            await progress.value
            if !didProgress { break }
        }
        holder.release()
        let result = await pending.value

        XCTAssertTrue(progressedBeforeRelease)
        XCTAssertEqual(result, .persisted)
        XCTAssertGreaterThanOrEqual(attempts.value, 2)
        XCTAssertEqual(Set(executionIDs.value), [permit.executionID])
        XCTAssertEqual(additions.value, 1)
        XCTAssertFalse(permit.isExecuting)
        let repeated = await completionBridge.complete(permit: permit, result: completion)
        XCTAssertEqual(repeated, .persisted)
        XCTAssertEqual(additions.value, 1)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x7ffffffffffffffe")
        let archive = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
        let networks = try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: archive)
        XCTAssertEqual(networks.map(\.chainId), ["0x7ffffffffffffffe"])
    }

    @MainActor
    func testChainAdditionStopsRetryingContentionAfterCancellationRevocationOrExpiry() async throws {
        enum Interruption: CaseIterable { case cancellation, revocation, expiry }
        for (index, interruption) in Interruption.allCases.enumerated() {
            let directory = rootURL.appendingPathComponent("interrupted-chain-addition-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let busy = LockedTestValue(true)
            let attempts = LockedTestValue(0)
            let additions = LockedTestValue(0)
            let entered = expectation(description: "Chain addition waits before \(interruption)")
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: directory),
                completeChainAddition: { _ in
                    let attempt = attempts.increment()
                    if busy.value {
                        if attempt == 1 { entered.fulfill() }
                        return .busy
                    }
                    additions.increment()
                    return .completed
                }
            ))
            let completionBridge = ExtensionBridge(store: store)
            bridge = completionBridge
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected deferred chain addition")
            }
            let stopped = expectation(description: "Chain addition stops retrying after \(interruption)")
            let finished = LockedTestValue(false)
            let pending = Task {
                let result = await completionBridge.complete(permit: permit, result: completion)
                finished.value = true
                stopped.fulfill()
                return result
            }
            defer { busy.value = false; pending.cancel() }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(permit.isExecuting)
            switch interruption {
            case .cancellation:
                pending.cancel()
            case .revocation:
                guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                    configurationKey: permit.request.configurationKey, profileIdentifier: nil
                ), case .revoked = await completionBridge.revoke(
                    configurationKey: permit.request.configurationKey, provider: .ethereum,
                    attempt: attempt(for: 77_046), expected: authority.version, profileIdentifier: nil
                ) else { return XCTFail("Expected revocation during storage contention") }
            case .expiry:
                clock.setDate(permit.executionDeadline.addingTimeInterval(1))
            }
            await fulfillment(of: [stopped], timeout: 2)
            let stoppedBeforeRelease = finished.value
            busy.value = false
            pending.cancel()
            _ = await pending.value

            XCTAssertTrue(stoppedBeforeRelease)
            XCTAssertFalse(permit.isExecuting)
            XCTAssertEqual(additions.value, 0)
            _ = await completionBridge.complete(permit: permit, result: completion)
            XCTAssertEqual(additions.value, 0)
            guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected unchanged selected network") }
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    @MainActor
    func testChainAdditionIsNotRepeatedAfterTerminalWriteFailure() async throws {
        for writesBeforeFailing in [false, true] {
            let directory = rootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let failWrite = LockedTestValue(false)
            let failSynchronization = LockedTestValue(true)
            let additions = LockedTestValue(0)
            let publications = LockedTestValue(0)
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: directory) { io in
                let baseIO = io
                io.replace = { data, url in
                    guard failWrite.value else {
                        return try baseIO.replace(data, url)
                    }
                    publications.withValue { $0 += 1 }
                    if writesBeforeFailing { try baseIO.replace(data, url) }
                    throw Failure.injectedWrite
                }
                io.synchronizePublishedFile = { url in
                    if failSynchronization.value { throw Failure.injectedWrite }
                    try baseIO.synchronizePublishedFile(url)
                }
            },
                completeChainAddition: { permit in
                    XCTAssertTrue(permit.isExecuting)
                    additions.withValue { $0 += 1 }
                    return .completed
                }
            ))
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected approved chain addition")
            }
            failWrite.value = true
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .retryablePersistenceFailure)
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion),
                writesBeforeFailing ? .retryablePersistenceFailure : .ownershipLost)
            failSynchronization.value = false
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion),
                writesBeforeFailing ? .persisted : .ownershipLost)
            XCTAssertEqual(additions.value, 1)
            XCTAssertEqual(publications.value, 1)
        }
    }

    @MainActor
    func testChainAdditionCompletionValidatesCustomStorageWithoutLoadingNetworkCache() async throws {
        let scenarios: [(String?, CustomNetworkInsertionResult)] = [
            (nil, .inserted), ("https://RPC.example:443/", .matching), ("https://conflicting.example", .conflict),
        ]
        for (index, scenario) in scenarios.enumerated() {
            let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let container = rootURL.appendingPathComponent("cold-network-cache-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            let storeRoot = container.appendingPathComponent("Library/Application Support/BigWalletExtensionBridge", isDirectory: true)
            let competingLock = AuthorityFileLock(fileURL: storeRoot.appendingPathComponent("bridge-v9.lock"))
            let networkLock = AuthorityFileLock(fileURL: container.appendingPathComponent("custom-networks.lock"))
            let insertions = LockedTestValue([CustomNetworkInsertionResult]())
            var dependencies = AuthorityComposition.Dependencies()
            dependencies.clock = { [clock = clock!] in clock.date }
            dependencies.fileIO = approvalStoreIO(directoryBoundary: container)
            dependencies.customSnapshot = {
                XCTFail("Chain addition completion must not load the custom-network cache")
                return .empty
            }
            dependencies.routingCustomSnapshot = {
                XCTFail("Chain addition completion must validate storage through insertion")
                return nil
            }
            dependencies.freshCustomSnapshot = {
                XCTFail("Chain addition completion must validate storage through insertion")
                return .unavailable
            }
            dependencies.definitionResult = { _ in
                XCTFail("Chain addition completion must not consult a cached definition")
                return .unavailable
            }
            dependencies.insertNetwork = { requested in
                XCTAssertEqual(try? competingLock.tryAcquireExisting(), false)
                let result = SharedDefaults.insertNetwork(requested, to: defaults, crossProcessLock: networkLock)
                insertions.withValue { $0.append(result) }
                return result
            }
            let composition = AuthorityComposition(configuration: .init(
                catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
                storage: .init(containerURL: container), messages: .testingEnglish
            ), dependencies: dependencies)
            let store = composition.store
            bridge = composition.requests
            let permit = try authorizeChainAddition(in: store, rpcURLs: ["https://rpc.example", "https://conflicting.example"])
            guard case .addEthereumChain(let action) = permit.approval.kind,
                  case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected an approved chain addition")
            }
            if let rpcURL = scenario.0 {
                var saved = action.chainToAdd
                saved.rpcUrls = [rpcURL]
                defaults.set(try JSONEncoder().encode([saved]), forKey: SharedDefaults.customEthereumNetworksKey)
            }
            let originalArchive = defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)

            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
            XCTAssertEqual(insertions.value, [scenario.1])
            XCTAssertTrue(try competingLock.tryAcquireExisting())
            competingLock.release()
            let delivery = try await deliveredAuthority(permit.handle)
            if scenario.1.succeeded {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
                XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], action.chainToAdd.chainId)
            } else {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.somethingWentWrong])
                XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
                XCTAssertNil(delivery.response["result"])
                XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
            }
            if let originalArchive {
                XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), originalArchive)
            } else {
                let data = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
                let saved = try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: data)
                XCTAssertEqual(saved.map(\.chainId), [action.chainToAdd.chainId])
            }
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
            XCTAssertEqual(insertions.value, [scenario.1])
        }
    }

    @MainActor
    func testChainAdditionPreservesRepairGuidanceWhenStorageCorruptsAfterFinalApproval() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let saved = EthereumNetworkFromDapp(
            chainId: "0xfaf0", rpcUrls: ["https://saved.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Saved Ether", symbol: "SETH"), chainName: "Saved Network"
        )
        let healthyArchive = try JSONEncoder().encode([saved])
        let corruptArchive = try JSONSerialization.data(withJSONObject: [
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)),
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(healthyArchive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("https://saved-override.example", forKey: overrideKey)
        let cache = CustomNetworkCache(loader: { SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let additions = LockedTestValue(0)
        let networkLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("custom-networks.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: resolver.catalogResolution,
                    insertNetwork: { network in
                        additions.withValue { $0 += 1 }
                        defaults.set(corruptArchive, forKey: SharedDefaults.customEthereumNetworksKey)
                        return SharedDefaults.insertNetwork(network, to: defaults, crossProcessLock: networkLock)
                    }
                )
            }
        ))
        let template = try makeFixture(id: 76_041, name: "addEthereumChain")
        var raw = template.ingress.canonicalPayload.json
        guard case .snapshot(let originalAuthority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        raw["authority"] = originalAuthority.version.json
        raw["body"] = ["address": "", "chainId": "0x1", "object": [
            "chainId": "0xfaf2", "chainName": "New Network", "rpcUrls": ["https://new.example"],
            "blockExplorerUrls": [], "nativeCurrency": ["decimals": 18, "name": "New Ether", "symbol": "NETH"],
        ]]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.execution.claim(handle: handle))
        guard case .found(let snapshot) = store.execution.load(handle: handle) else { return XCTFail("Expected the pending addition") }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .approved(let approval) = await resolveApprovalForTesting(
            consent,
            refreshWalletCatalog: { XCTFail("Chain addition must not read wallets"); return nil },
            networkResolver: { resolver.approvalResolution(chainId: $0) }
        ), claim.adoptForExecution(),
              case .authorized(let permit) = store.execution.authorize(claim: claim, approval: approval),
              case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected final approval while storage is healthy")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), healthyArchive)

        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)

        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://saved-override.example")
        let delivery = try await deliveredAuthority(handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        XCTAssertNil(delivery.response["result"])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
        guard case .snapshot(let currentAuthority) = store.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged authority") }
        XCTAssertEqual(currentAuthority.version, originalAuthority.version)
        XCTAssertEqual(currentAuthority.ethereumChainId, originalAuthority.ethereumChainId)
        XCTAssertEqual(currentAuthority.ethereumAccount, originalAuthority.ethereumAccount)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let replay = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
        let repeatedDelivery = try await deliveredAuthority(replay.handle)
        XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
    }

    @MainActor
    func testChainAdditionAcceptsMatchingNetworkDiscoveredInCorruptArchiveAfterFinalApproval() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = EthereumNetworkFromDapp(
            chainId: "0xfaf2", rpcUrls: ["https://effective.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "New Ether", symbol: "NETH"), chainName: "New Network"
        )
        var saved = network
        saved.rpcUrls = ["https://archived.example"]
        let healthyArchive = Data("[]".utf8)
        let corruptArchive = try JSONSerialization.data(withJSONObject: [
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)),
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ], options: [.prettyPrinted, .sortedKeys])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_242)
        defaults.set(healthyArchive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("https://effective.example", forKey: overrideKey)
        let cache = CustomNetworkCache(loader: { SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let additions = LockedTestValue(0)
        let networkLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("custom-networks.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: resolver.catalogResolution,
                    insertNetwork: { requested in
                        additions.withValue { $0 += 1 }
                        defaults.set(corruptArchive, forKey: SharedDefaults.customEthereumNetworksKey)
                        let result = SharedDefaults.insertNetwork(requested, to: defaults, crossProcessLock: networkLock)
                        XCTAssertEqual(result, .matching)
                        if result.succeeded { cache.invalidate() }
                        return result
                    }
                )
            }
        ))
        let template = try makeFixture(id: 76_042, name: "addEthereumChain")
        var raw = template.ingress.canonicalPayload.json
        guard case .snapshot(let originalAuthority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        raw["authority"] = originalAuthority.version.json
        raw["body"] = ["address": "", "chainId": originalAuthority.ethereumChainId,
                       "object": try JSONSerialization.jsonObject(with: JSONEncoder().encode(network))]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.execution.claim(handle: handle))
        guard case .found(let snapshot) = store.execution.load(handle: handle) else { return XCTFail("Expected the pending addition") }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .approved(let approval) = await resolveApprovalForTesting(
            consent,
            refreshWalletCatalog: { XCTFail("Chain addition must not read wallets"); return nil },
            networkResolver: { resolver.approvalResolution(chainId: $0) }
        ), claim.adoptForExecution(),
              case .authorized(let permit) = store.execution.authorize(claim: claim, approval: approval),
              case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected final approval while the network is missing")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), healthyArchive)

        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)

        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://effective.example")
        XCTAssertEqual(resolver.rpcURL(chainId: 64_242)?.absoluteString, "https://effective.example")
        let delivery = try await deliveredAuthority(handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
        guard case .snapshot(let currentAuthority) = store.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected the selected network") }
        XCTAssertEqual(currentAuthority.ethereumChainId, "0xfaf2")
        XCTAssertNotEqual(currentAuthority.version, originalAuthority.version)
        XCTAssertEqual(currentAuthority.ethereumAccount, originalAuthority.ethereumAccount)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let replay = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
        let repeatedDelivery = try await deliveredAuthority(replay.handle)
        XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://effective.example")
    }

    @MainActor
    func testFailedChainAdditionDoesNotChangeSelectedNetwork() async throws {
        let additions = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in additions.withValue { $0 += 1 }; return .failed(.init(messageKey: .somethingWentWrong)) }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 1)
        let delivery = try await deliveredAuthority(permit.handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.somethingWentWrong])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    func testChainAdditionFailureCompletionDoesNotInsertNetwork() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in XCTFail("Failed approvals must not insert networks"); return .completed }
        ))
        let permit = try authorizeChainAddition(in: store)
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.failure(.internalError, permit: permit))
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertNotNil(delivery.response["error"])
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    private func authorizeChainAddition(
        in store: ExtensionRequestFileStore,
        rpcURLs: [String] = ["https://rpc.example"]
    ) throws -> ExtensionBridge.ApprovedExecutionPermit {
        let template = try makeFixture(id: 76_040, name: "addEthereumChain")
        var raw = template.ingress.canonicalPayload.json
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { throw Failure.expectedValue }
        raw["authority"] = authority.version.json
        raw["body"] = ["address": "", "chainId": "0x1", "object": [
            "chainId": "0x7ffffffffffffffe", "chainName": "Test Network",
            "rpcUrls": rpcURLs, "blockExplorerUrls": [],
            "nativeCurrency": ["decimals": 18, "name": "Test Ether", "symbol": "TETH"],
        ]]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.execution.claim(handle: handle))
        guard case .found(let snapshot) = store.execution.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        let approval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision, accounts: []
        )).get()
        guard claim.adoptForExecution(),
              case .authorized(let permit) = store.execution.authorize(claim: claim, approval: approval) else {
            throw Failure.expectedValue
        }
        return permit
    }
}

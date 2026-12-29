import CryptoKit
import LocalAuthentication
import Security
import Synchronization
#if os(iOS) || os(visionOS)
import UIKit
#endif
import XCTest
@testable import WalletAuthority
import WalletDomain
import WalletRuntimeTestSupport

@MainActor
final class SafariApprovalVaultTests: XCTestCase {

    nonisolated private let integrityKey = Data(repeating: 0xa5, count: 32)

    func testPopupGrantRejectsVaultKeyLossDuringFinalNetworkRead() async throws {
        try await assertPopupAvailabilityAtCommit(.finalNetworkRead)
    }

    func testPopupGrantRejectsVaultKeyLossInsideCommitProfileRead() async throws {
        try await assertPopupAvailabilityAtCommit(.grantCommit)
    }

    func testPopupConnectedChainSwitchRejectsVaultKeyLossInsideCommitProfileRead() async throws {
        try await assertPopupAvailabilityAtCommit(.chainCommit)
    }

    func testEmptyAddressConnectedChainSwitchRequiresNativeReviewAndRejectsVaultKeyLoss() async throws {
        try await assertPopupAvailabilityAtCommit(.chainCommit, emptyChainAddress: true)
    }

    private enum AvailabilityCommitRace: Sendable {
        case finalNetworkRead, grantCommit, chainCommit
    }

    func testAccountAvailabilityLeaseChecksOnlySelectedKeysWithoutRereadingEnvelope() throws {
        let source = try accountCountFixture(3)
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = LockedTestValue(0)
        var fileIO = SafariApprovalVault.FileIO.live
        let read = fileIO.readDurableSnapshot
        fileIO.readDurableSnapshot = { url, maximumBytes in
            reads.increment()
            return read(url, maximumBytes)
        }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys, fileIO: fileIO)
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let identities = source.catalog.accounts.map { SafariApprovalKeyIdentity(generation: publication.generation, account: $0) }
        let selected = identities[1]
        keys.availabilityOverrides = [identities[0]: .missing, identities[2]: .unavailable(errSecIO)]
        keys.availabilityRequests = []
        reads.value = 0

        let lease = try XCTUnwrap(try WalletAccountAvailability.vault(vault)([selected.account]))
        defer { lease.release() }
        XCTAssertEqual(reads.value, 1)
        XCTAssertTrue(keys.availabilityRequests.isEmpty)
        XCTAssertTrue(lease.isValid)
        XCTAssertEqual(keys.availabilityRequests, [[selected]])
        for status in [SafariApprovalKeyAvailability.missing, .unavailable(errSecIO)] {
            keys.availabilityOverrides[selected] = status
            XCTAssertFalse(lease.isValid)
        }
        keys.availabilityOverrides[selected] = .authenticationRequired
        XCTAssertTrue(lease.isValid)
        XCTAssertTrue(keys.availabilityRequests.allSatisfy { $0 == [selected] })
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        XCTAssertEqual(reads.value, 1)
        let queriesBeforeRelease = keys.availabilityRequests.count
        lease.release()
        XCTAssertFalse(lease.isValid)
        XCTAssertEqual(keys.availabilityRequests.count, queriesBeforeRelease)
        let released = try XCTUnwrap(try vault.tryAcquireCoordinationLease())
        released.release()

        keys.availabilityOverrides = [identities[2]: .unavailable(errSecIO)]
        keys.availabilityRequests = []
        let pair = try XCTUnwrap(try WalletAccountAvailability.vault(vault)([identities[0].account, selected.account]))
        defer { pair.release() }
        XCTAssertTrue(pair.isValid)
        XCTAssertEqual(keys.availabilityRequests.count, 2)
        XCTAssertTrue(keys.availabilityRequests.contains([identities[0]]))
        XCTAssertTrue(keys.availabilityRequests.contains([selected]))
    }

    func testAccountAvailabilityPreparationRejectsUnreadableVaultAndUnknownAccount() throws {
        let source = try fixture().source
        let account = try XCTUnwrap(source.catalog.accounts.first)
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let readable = LockedTestValue(true)
        var fileIO = SafariApprovalVault.FileIO.live
        let read = fileIO.readDurableSnapshot
        fileIO.readDurableSnapshot = { url, maximumBytes in
            readable.value ? read(url, maximumBytes) : .unavailable
        }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys, fileIO: fileIO)
        _ = try vault.publish(source: source, integrityKey: integrityKey)
        keys.availabilityRequests = []
        let acquire = WalletAccountAvailability.vault(vault)
        readable.value = false
        XCTAssertNil(try acquire([account]))
        readable.value = true
        let unknown = WalletAccountDescriptor(walletID: "missing-wallet", coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: account.derivationPath)
        XCTAssertNil(try acquire([unknown]))
        XCTAssertTrue(keys.availabilityRequests.isEmpty)
        let released = try XCTUnwrap(try vault.tryAcquireCoordinationLease())
        released.release()
    }

    func testAccountCompletionDoesNotWaitForConcurrentVaultCatalogReader() async throws {
        for (switching, readerStartsFirst) in [(false, false), (true, false), (false, true), (true, true)] {
            let source = try fixture().source
            let account = try XCTUnwrap(source.catalog.accounts.first)
            let root = temporaryURL()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let startReader = Mutex(false)
            let blockRead = Mutex(false)
            let readerEntered = DispatchSemaphore(value: 0)
            let releaseReader = DispatchSemaphore(value: 0)
            defer { releaseReader.signal() }
            let readerFinished = expectation(description: "Contending vault catalog reader finished")
            let didFinishReader = LockedTestValue(false)
            var fileIO = SafariApprovalVault.FileIO.live
            let read = fileIO.readDurableSnapshot
            fileIO.readDurableSnapshot = { url, maximumBytes in
                let shouldBlock = blockRead.withLock { armed in
                    defer { armed = false }
                    return armed
                }
                if shouldBlock {
                    readerEntered.signal()
                    XCTAssertEqual(releaseReader.wait(timeout: .now() + 10), .success)
                }
                return read(url, maximumBytes)
            }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys, fileIO: fileIO)
            let writerVault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys)
            let publication = try vault.publish(source: source, integrityKey: integrityKey)
            let acquire = WalletAccountAvailability.vault(vault)
            let beginReader: @Sendable () -> Void = {
                blockRead.withLock { $0 = true }
                DispatchQueue.global(qos: .userInitiated).async {
                    XCTAssertNotNil(vault.approvalCatalog())
                    didFinishReader.value = true
                    readerFinished.fulfill()
                }
                XCTAssertEqual(readerEntered.wait(timeout: .now() + 5), .success)
            }
            let fixture = try ApprovedExecutionTestFixture(accountAvailability: { accounts throws(WalletAccountAvailability.AcquisitionError) in
                let shouldStart = startReader.withLock { armed in
                    defer { armed = false }
                    return armed
                }
                if shouldStart && readerStartsFirst { beginReader() }
                guard let lease = try acquire(accounts) else { return nil }
                if shouldStart && !readerStartsFirst { beginReader() }
                return lease
            })
            let bridge = ExtensionBridge(store: fixture.store)
            let complete: @Sendable () async -> ExtensionBridge.StoreMutationResult
            if switching {
                try fixture.establishGrant(account)
                let snapshot = try fixture.enqueue(id: 1, name: "switchEthereumChain", provider: .ethereum,
                    body: ["address": account.normalizedAddress, "chainId": "0x1", "object": ["chainId": "0xa"]])
                complete = { await bridge.completeImmediate(handle: snapshot.handle, resolution: .ethereumChain("0xa")) }
            } else {
                let (permit, completion) = try availabilityGrant(in: fixture, account: account)
                complete = { await bridge.complete(permit: permit, result: completion) }
            }
            keys.availabilityRequests = []
            let validations = LockedTestValue(0)
            keys.onAvailability = {
                validations.increment()
                do {
                    let writer = try writerVault.tryAcquireCoordinationLease()
                    XCTAssertNil(writer, "Completion must retain the coordination lease through validation")
                    writer?.release()
                } catch {
                    XCTFail("Checking the completion coordination lease failed: \(error)")
                }
            }
            startReader.withLock { $0 = true }
            let completed = expectation(description: "Completion and unrelated bridge operations finish before the catalog reader")
            let didComplete = LockedTestValue(false)
            let pending = Task {
                defer { completed.fulfill() }
                let result = await complete()
                XCTAssertEqual(result, .persisted)
                guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                    configurationKey: "https://unrelated.example", profileIdentifier: nil
                ), case .revoked = await bridge.revoke(
                    configurationKey: "https://unrelated.example", provider: .ethereum,
                    attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                    expected: authority.version, profileIdentifier: nil
                ) else { return XCTFail("Expected unrelated bridge operations to remain available") }
                didComplete.value = true
            }
            defer { pending.cancel() }
            await fulfillment(of: [completed], timeout: 5)
            XCTAssertTrue(didComplete.value)
            XCTAssertFalse(didFinishReader.value)
            XCTAssertEqual(validations.value, 1)
            XCTAssertEqual(keys.availabilityRequests, [[SafariApprovalKeyIdentity(generation: publication.generation, account: account)]])
            let writer = try writerVault.tryAcquireCoordinationLease()
            XCTAssertNotNil(writer, "Completion must release its coordination lease while the reader remains blocked")
            writer?.release()
            keys.onAvailability = nil
            releaseReader.signal()
            await pending.value
            await fulfillment(of: [readerFinished], timeout: 5)
        }
    }

    func testGrantWaitsForVaultCoordinationWithoutLosingApproval() async throws {
        let entered = expectation(description: "Grant encountered vault contention")
        let attempts = LockedTestValue(0)
        let setup = try availabilityContentionFixture {
            if attempts.increment() == 1 { entered.fulfill() }
        }
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let bridge = ExtensionBridge(store: setup.fixture.store)
        let (permit, completion) = try availabilityGrant(in: setup.fixture, account: setup.account)
        let holder = try setup.vault.acquireCoordinationLease()
        let finished = LockedTestValue(false)
        let pending = Task {
            let result = await bridge.complete(permit: permit, result: completion)
            finished.value = true
            return result
        }
        defer { holder.release(); pending.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(permit.isExecuting)
        XCTAssertFalse(finished.value)

        let progressed = expectation(description: "Bridge remains available during vault contention")
        let didProgress = LockedTestValue(false)
        let progress = Task {
            if case .found(let snapshot) = await bridge.load(handle: permit.handle),
               snapshot.hasActiveExecution,
               case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
               ) {
                XCTAssertNil(authority.ethereumAccount)
                didProgress.value = true
            }
            progressed.fulfill()
        }
        await fulfillment(of: [progressed], timeout: 2)
        XCTAssertTrue(didProgress.value)
        XCTAssertFalse(finished.value)
        holder.release()
        await progress.value
        let result = await pending.value
        XCTAssertEqual(result, .persisted)
        XCTAssertGreaterThanOrEqual(attempts.value, 1)
        guard case .snapshot(let granted) = await bridge.configurationSnapshot(
            configurationKey: permit.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected committed account grant") }
        XCTAssertEqual(granted.ethereumAccount, setup.account)
        let repeated = await bridge.complete(permit: permit, result: completion)
        XCTAssertEqual(repeated, .persisted)
        guard case .snapshot(let unchanged) = await bridge.configurationSnapshot(
            configurationKey: permit.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged repeated completion") }
        XCTAssertEqual(unchanged.version, granted.version)
        guard case .response(let delivery) = await bridge.prepareResponseDelivery(
            handle: permit.handle, configurationKey: permit.request.configurationKey, document: testDocumentIdentity
        ), let response = delivery.json["response"] as? [String: Any] else {
            return XCTFail("Expected successful grant response")
        }
        XCTAssertEqual(response["approvalCommitted"] as? Bool, true)
        XCTAssertNil(response["error"])
    }

    func testConnectedChainSwitchCanRetryVaultContentionWithoutTerminalResponse() async throws {
        let setup = try availabilityContentionFixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        try setup.fixture.establishGrant(setup.account)
        let snapshot = try setup.fixture.enqueue(id: 1, name: "switchEthereumChain", provider: .ethereum,
            body: ["address": setup.account.normalizedAddress, "chainId": "0x1", "object": ["chainId": "0xa"]])
        let bridge = ExtensionBridge(store: setup.fixture.store)
        let origin = snapshot.configurationKey
        guard case .snapshot(let before) = await bridge.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ) else { return XCTFail("Expected existing account grant") }
        let holder = try setup.vault.acquireCoordinationLease()
        defer { holder.release() }
        let busy = await bridge.completeImmediate(handle: snapshot.handle, resolution: .ethereumChain("0xa"))
        XCTAssertEqual(busy, .retryablePersistenceFailure)
        guard case .found(let pending) = await bridge.load(handle: snapshot.handle),
              case .queued(_, .unowned) = pending.state,
              case .pending = await bridge.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: origin, document: testDocumentIdentity
              ), case .snapshot(let unchanged) = await bridge.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
              ) else { return XCTFail("Contention must leave the original request pending") }
        XCTAssertEqual(unchanged.version, before.version)
        XCTAssertEqual(unchanged.ethereumChainId, before.ethereumChainId)
        holder.release()
        let completed = await bridge.completeImmediate(handle: snapshot.handle, resolution: .ethereumChain("0xa"))
        XCTAssertEqual(completed, .persisted)
        guard case .snapshot(let switched) = await bridge.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil
        ), case .response(let delivery) = await bridge.prepareResponseDelivery(
            handle: snapshot.handle, configurationKey: origin, document: testDocumentIdentity
        ), let response = delivery.json["response"] as? [String: Any] else {
            return XCTFail("Expected the same request to finish after contention")
        }
        XCTAssertEqual(switched.ethereumAccount, setup.account)
        XCTAssertEqual(switched.ethereumChainId, "0xa")
        XCTAssertTrue(response["result"] is NSNull)
        XCTAssertNil(response["error"])
    }

    func testGrantStopsWaitingForVaultCoordinationAfterCancellationOrRevocation() async throws {
        for revoke in [false, true] {
            let entered = expectation(description: "Grant encountered vault contention")
            let attempts = LockedTestValue(0)
            let setup = try availabilityContentionFixture {
                if attempts.increment() == 1 { entered.fulfill() }
            }
            defer { try? FileManager.default.removeItem(at: setup.root) }
            let bridge = ExtensionBridge(store: setup.fixture.store)
            let (permit, completion) = try availabilityGrant(in: setup.fixture, account: setup.account)
            let holder = try setup.vault.acquireCoordinationLease()
            let stopped = expectation(description: "Grant stopped before vault contention ended")
            let finished = LockedTestValue(false)
            let pending = Task {
                let result = await bridge.complete(permit: permit, result: completion)
                finished.value = true
                stopped.fulfill()
                return result
            }
            defer { holder.release(); pending.cancel() }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(permit.isExecuting)
            if revoke {
                guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                    configurationKey: permit.request.configurationKey, profileIdentifier: nil
                ), case .revoked = await bridge.revoke(
                    configurationKey: permit.request.configurationKey, provider: .ethereum,
                    attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                    expected: authority.version, profileIdentifier: nil
                ) else { return XCTFail("Expected revocation during vault contention") }
            } else {
                pending.cancel()
            }
            await fulfillment(of: [stopped], timeout: 2)
            XCTAssertTrue(finished.value)
            holder.release()
            pending.cancel()
            let result = await pending.value
            XCTAssertEqual(result, revoke ? .persisted : .ownershipLost)
            XCTAssertFalse(permit.isExecuting)
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected unchanged account authority") }
            XCTAssertNil(authority.ethereumAccount)
            if revoke {
                guard case .response(let delivery) = await bridge.prepareResponseDelivery(
                    handle: permit.handle, configurationKey: permit.request.configurationKey, document: testDocumentIdentity
                ), let response = delivery.json["response"] as? [String: Any],
                   let error = response["error"] as? [String: Any] else {
                    return XCTFail("Expected the persisted revocation rejection")
                }
                XCTAssertEqual(error["code"] as? Int, 4100)
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.providerNotReady])
                XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
                XCTAssertNil(response["result"])
            }
        }
    }

    private func availabilityContentionFixture(onBusy: @escaping @Sendable () -> Void = {}) throws -> (
        root: URL, vault: SafariApprovalVault, fixture: ApprovedExecutionTestFixture, account: WalletAccountDescriptor
    ) {
        let source = try fixture().source
        let account = try XCTUnwrap(source.catalog.accounts.first)
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: MemoryApprovalKeyStore())
        _ = try vault.publish(source: source, integrityKey: integrityKey)
        let acquire = WalletAccountAvailability.vault(vault)
        let fixture = try ApprovedExecutionTestFixture(accountAvailability: { accounts throws(WalletAccountAvailability.AcquisitionError) in
            do { return try acquire(accounts) }
            catch {
                onBusy()
                throw .busy
            }
        })
        return (root, vault, fixture, account)
    }

    private func availabilityGrant(in fixture: ApprovedExecutionTestFixture, account: WalletAccountDescriptor) throws -> (
        ExtensionBridge.ApprovedExecutionPermit, ApprovedCompletion
    ) {
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        let permit = try fixture.authorize(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount])
        XCTAssertTrue(permit.consumeExecution())
        return (permit, try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit)))
    }

    private func assertPopupAvailabilityAtCommit(_ race: AvailabilityCommitRace, emptyChainAddress: Bool = false) async throws {
        let source = try fixture().source
        let account = try XCTUnwrap(source.catalog.accounts.first)
        let root = temporaryURL()
        let suite = "VaultAvailabilityCommit.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys)
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let identity = SafariApprovalKeyIdentity(generation: publication.generation, account: account)
        let networkLock = AuthorityFileLock(fileURL: root.appendingPathComponent(".custom-ethereum-networks.lock"))
        let records = [1, 10].map { chainID in
            EthereumNetworkFromDapp(
                chainId: String.hex(chainID, withPrefix: true),
                rpcUrls: ["https://custom.example/\(chainID)"], blockExplorerUrls: [],
                nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"),
                chainName: "Custom \(chainID)"
            )
        }
        for record in records {
            XCTAssertEqual(SharedDefaults.insertNetwork(record, to: preferences, crossProcessLock: networkLock), .inserted)
        }
        let networks = CustomNetworkSnapshot(records: records)
        let control = Mutex((armed: false, profileReadArmed: false, hasConsent: false,
                             networkReads: 0, fired: false, consents: [UUID]()))
        let entered = race == .finalNetworkRead ? expectation(description: "Final approval network read") : nil
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var compositionDependencies = AuthorityComposition.Dependencies()
        compositionDependencies.acquireCustomNetwork = { reviewed throws(WalletAccountAvailability.AcquisitionError) in
            try SharedDefaults.acquireCustomNetwork(reviewed, from: preferences, lock: networkLock)
        }
        compositionDependencies.customSnapshot = { networks }
        compositionDependencies.routingCustomSnapshot = {
            if race == .chainCommit {
                control.withLock { state in
                    if state.armed { state.profileReadArmed = true }
                }
            }
            return networks
        }
        compositionDependencies.freshCustomSnapshot = {
            let shouldWait = control.withLock { state in
                guard race == .finalNetworkRead, state.armed, state.hasConsent else { return false }
                state.networkReads += 1
                return state.networkReads == 2
            }
            if shouldWait {
                entered?.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
            return .loaded(networks)
        }
        compositionDependencies.invalidateCache = {}
        compositionDependencies.hooks = .init(checkpoint: { point, _ in
            if race == .grantCommit, point == .beforeCompletion {
                control.withLock { state in
                    if state.armed { state.profileReadArmed = true }
                }
            }
        }, event: { event in
            guard event.kind == .consentAccepted, let consent = event.consentID else { return }
            control.withLock {
                $0.hasConsent = true
                $0.consents.append(consent)
            }
        })
        let baseIO = ExtensionRequestStoreFiles.IO.live(directoryBoundary: root)
        var fileIO = baseIO
        fileIO.readSnapshot = { url, maximumBytes in
            let result = baseIO.readSnapshot(url, maximumBytes)
            let shouldInvalidate = control.withLock { state in
                guard state.profileReadArmed, !state.fired,
                      url.deletingLastPathComponent().lastPathComponent == "profiles-v10" else { return false }
                state.fired = true
                state.profileReadArmed = false
                return true
            }
            if shouldInvalidate {
                do {
                    let competing = try vault.tryAcquireCoordinationLease()
                    XCTAssertNil(competing, "The commit must hold the vault coordination lease")
                    competing?.release()
                } catch {
                    XCTFail("Checking the held vault coordination lease failed: \(error)")
                }
                keys.availabilityOverrides = [identity: .unavailable(errSecIO)]
            }
            return result
        }
        compositionDependencies.fileIO = fileIO
        let configuration = AuthorityRuntimeConfiguration(catalog: nil, catalogOwnedChainIds: [],
            storage: .init(containerURL: root), messages: .testingEnglish)
        let composition = AuthorityComposition(configuration: configuration, dependencies: compositionDependencies)
        var runtimeDependencies = PopupAuthorityRuntime.Dependencies()
        runtimeDependencies.makeVault = { _, _ in vault }
        runtimeDependencies.makeMetadata = { WalletsMetadataService(storage: preferences) }
        let runtime = PopupAuthorityRuntime(composition: composition,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting(),
            preparation: .init(prepare: { _, _, _ in
                XCTFail("Account and chain approvals must not prepare transactions")
                return AsyncThrowingStream { $0.finish() }
            }, preflight: { _, _ in
                XCTFail("Account and chain approvals must not preflight transactions")
                return .unavailable(.init(info: nil, nextBaseFee: nil))
            }), dependencies: runtimeDependencies)
        let popup = runtime.makePopupApprovalAuthority(approvalSubjectTitle: { _ in "Approve" },
                                                       loadTransactionContext: { _ in nil })
        let observer = ExtensionBridge(store: ExtensionRequestFileStore(containerURL: root,
            dependencies: .init(messages: .testingEnglish)))
        let origin = "https://availability.example"

        func authority() async throws -> RequestAuthoritySnapshot {
            guard case .snapshot(let value) = await observer.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
            ) else { throw CocoaError(.coderInvalidValue) }
            return value
        }

        func enqueue(id: Int, switching: Bool = false) async throws -> RequestHandle {
            let current = try await authority()
            let body: [String: Any] = switching
                ? ["address": emptyChainAddress ? "" : account.normalizedAddress,
                   "chainId": "0x1", "object": ["chainId": "0xa"]]
                : ["address": ""]
            let raw: [String: Any] = [
                "id": id, "name": switching ? "switchEthereumChain" : "requestAccounts", "provider": "ethereum",
                "body": body,
                "host": "availability.example", "configurationKey": origin,
                "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
                "workflowVersion": ExtensionBridge.workflowVersion, "authority": current.version.json,
            ]
            let request = try XCTUnwrap(SafariRequest(json: raw))
            guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
                request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
            ), case .accepted(let handle, _, _, _, _) = await runtime.requests.enqueue(
                ingress: ingress, profileIdentifier: nil
            ) else { throw CocoaError(.coderInvalidValue) }
            return handle
        }

        func command(_ subject: String, handle: RequestHandle, token: UUID? = nil) throws -> InternalSafariRequest {
            var raw: [String: Any] = ["id": handle.id, "subject": subject,
                "requestToken": handle.requestToken, "workflowVersion": ExtensionBridge.workflowVersion]
            if let token {
                raw["reviewToken"] = token.uuidString.lowercased()
                raw["payload"] = ["chainId": "0x1", "selectedAccounts": [0]]
            }
            return try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: raw)))
        }

        func approvalCommand(_ handle: RequestHandle) async throws -> InternalSafariRequest {
            let response = await popup.dispatch(request: try command("getApprovalState", handle: handle), profileIdentifier: nil)
            guard case .command(_, let state) = response, let state,
                  case .review(let review) = state.content else { throw CocoaError(.coderInvalidValue) }
            return try command("approveRequest", handle: handle, token: review.reviewToken)
        }

        func delivery(_ handle: RequestHandle) async throws -> [String: Any] {
            guard case .response(let value) = await observer.prepareResponseDelivery(
                handle: handle, configurationKey: origin, document: testDocumentIdentity
            ) else { throw CocoaError(.coderInvalidValue) }
            return try XCTUnwrap(value.json["response"] as? [String: Any])
        }

        if race == .chainCommit {
            let grant = try await enqueue(id: 1)
            let approve = try await approvalCommand(grant)
            _ = await popup.dispatch(request: approve, profileIdentifier: nil)
            let granted = try await authority()
            let grantedResponse = try await delivery(grant)
            XCTAssertEqual(granted.ethereumAccount, account)
            XCTAssertEqual(grantedResponse["approvalCommitted"] as? Bool, true)
        }
        let before = try await authority()
        let handle = try await enqueue(id: 2, switching: race == .chainCommit)
        let approve = race == .chainCommit ? nil : try await approvalCommand(handle)
        if emptyChainAddress {
            let native = NativeTransportRuntime(
                composition: .init(configuration: configuration, dependencies: compositionDependencies),
                solanaEndpoints: AuthorityTestSolanaEndpoints())
            let disposition = await native.admission.materialize(handle: handle)
            XCTAssertEqual(disposition, .approvalRequired)
            guard case .found(let pending) = await native.requests.load(handle: handle),
                  case .queued(_, .unowned) = pending.state else {
                return XCTFail("Native transport must leave the connected switch pending for the app")
            }
            let afterNativeAdmission = try await authority()
            XCTAssertEqual(afterNativeAdmission.version, before.version)
            XCTAssertEqual(afterNativeAdmission.ethereumAccount, before.ethereumAccount)
            XCTAssertEqual(afterNativeAdmission.ethereumChainId, before.ethereumChainId)
        }
        control.withLock { $0.armed = true }
        if let approve {
            let pending = Task { await popup.dispatch(request: approve, profileIdentifier: nil) }
            if let entered {
                await fulfillment(of: [entered], timeout: 2)
                keys.availabilityOverrides = [identity: .unavailable(errSecIO)]
                control.withLock { $0.fired = true }
                release.signal()
            }
            _ = await pending.value
        } else {
            let disposition = await runtime.admission.materialize(handle: handle)
            XCTAssertEqual(disposition, .responseReady)
        }
        XCTAssertTrue(control.withLock { $0.fired })
        let failed = try await delivery(handle)
        let releasedAfterFailure = try XCTUnwrap(try vault.tryAcquireCoordinationLease())
        releasedAfterFailure.release()
        XCTAssertEqual((failed["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.failedToLoad])
        XCTAssertEqual(failed["approvalCommitted"] as? Bool, false)
        XCTAssertNil(failed["result"])
        let unchanged = try await authority()
        XCTAssertEqual(unchanged.ethereumAccount, before.ethereumAccount)
        XCTAssertEqual(unchanged.ethereumChainId, before.ethereumChainId)
        XCTAssertEqual(unchanged.version, before.version)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)

        control.withLock {
            $0.armed = false
            $0.profileReadArmed = false
        }
        keys.availabilityOverrides = [:]
        if let approve {
            guard case .command(.ignored, _) = await popup.dispatch(request: approve, profileIdentifier: nil) else {
                return XCTFail("A terminal failed request must not reuse its consent")
            }
        }
        let recovered = try await enqueue(id: 3, switching: race == .chainCommit)
        if race == .chainCommit {
            let disposition = await runtime.admission.materialize(handle: recovered)
            XCTAssertEqual(disposition, .responseReady)
        } else {
            let freshApproval = try await approvalCommand(recovered)
            _ = await popup.dispatch(request: freshApproval, profileIdentifier: nil)
            let consents = control.withLock { $0.consents }
            XCTAssertEqual(consents.count, 2)
            XCTAssertEqual(Set(consents).count, 2)
        }
        let successful = try await delivery(recovered)
        let releasedAfterSuccess = try XCTUnwrap(try vault.tryAcquireCoordinationLease())
        releasedAfterSuccess.release()
        XCTAssertNil(successful["error"])
        XCTAssertNotNil(successful["result"])
        let restored = try await authority()
        XCTAssertEqual(restored.ethereumAccount, account)
        XCTAssertEqual(restored.ethereumChainId, race == .chainCommit ? "0xa" : "0x1")
    }

    private func fixture() throws -> (
        source: SafariApprovalSourceSnapshot,
        account: WalletAccount
    ) {
        let key = try XCTUnwrap(
            WalletStoredKey.importJSON(
                json: WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
            )
        )
        let wallet = WalletContainer(id: "wallet", key: key)
        let account = try XCTUnwrap(wallet.accounts.first)
        let catalog = WalletAccountCatalog(
            accounts: WalletAccountCatalog(wallets: [wallet]).accounts
        )
        return (
            source: SafariApprovalSourceSnapshot(
                catalog: catalog,
                password: WalletCoreProxyTestVectors
                    .walletCoreJSONPrivateKeyPassword,
                wallets: [SafariApprovalWalletRecord(
                    walletID: wallet.id,
                    storedKeyJSON: WalletCoreProxyTestVectors
                        .walletCoreJSONPrivateKeyFixture
                )]
            ),
            account: account
        )
    }

    private func mnemonicFixture() throws -> (
        source: SafariApprovalSourceSnapshot,
        account: WalletAccount
    ) {
        let password = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let key = try XCTUnwrap(WalletStoredKey.importHDWallet(
            mnemonic: WalletCoreProxyTestVectors.walletCoreJSONMnemonic,
            name: "Mnemonic",
            password: password,
            coin: .ethereum
        ))
        let storedKeyJSON = try XCTUnwrap(key.exportJSON())
        let wallet = WalletContainer(id: "mnemonic-wallet", key: key)
        let account = try XCTUnwrap(wallet.accounts.first)
        return (
            source: SafariApprovalSourceSnapshot(
                catalog: WalletAccountCatalog(
                    accounts: WalletAccountCatalog(wallets: [wallet]).accounts
                ),
                password: password,
                wallets: [SafariApprovalWalletRecord(
                    walletID: wallet.id,
                    storedKeyJSON: storedKeyJSON
                )]
            ),
            account: account
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "SafariApprovalVaultTests-\(UUID().uuidString)"
        )
    }

    private func durableFileIO(
        _ disk: DurablePersistenceDiskModel,
        at url: URL
    ) -> SafariApprovalVault.FileIO {
        let persistence = DurableProfilePersistence(
            directoryBoundary: url.deletingLastPathComponent(),
            operations: disk.operations
        )
        return .init(
            replace: { try persistence.replace($0, at: $1) },
            readSnapshot: { url, maximumBytes in
                XCTAssertEqual(maximumBytes, SafariApprovalVault.maximumEnvelopeBytes)
                return disk.readSnapshot(at: url, maximumBytes: maximumBytes)
            },
            readDurableSnapshot: { url, maximumBytes in
                XCTAssertEqual(maximumBytes, SafariApprovalVault.maximumEnvelopeBytes)
                return persistence.readDurableSnapshot(at: url, maximumBytes: maximumBytes)
            }
        )
    }

    private func accountCountFixture(_ count: Int) throws -> SafariApprovalSourceSnapshot {
        let key = try XCTUnwrap(WalletStoredKey.importJSON(
            json: WalletCoreProxyTestVectors.walletCoreJSONVariantPrivateKeyFixtures[0].json
        ))
        let first = try XCTUnwrap(key.account(index: 0))
        for index in 1..<count {
            key.addAccountDerivation(
                address: first.address,
                coin: first.coin,
                derivation: .custom,
                derivationPath: "m/44'/60'/0'/0/\(index)",
                publicKey: first.publicKey,
                extendedPublicKey: ""
            )
        }
        let wallet = WalletContainer(id: "shared-signing-key", key: key)
        return SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(wallets: [wallet]),
            password: WalletCoreProxyTestVectors.walletCoreJSONPBKDF2PrivateKeyPassword,
            wallets: [SafariApprovalWalletRecord(
                walletID: wallet.id, storedKeyJSON: try XCTUnwrap(key.exportJSON())
            )]
        )
    }

    private struct AccountEnvelope: Codable {
        var account: WalletAccountDescriptor
        var nonce: Data
        var ciphertext: Data
        var tag: Data
    }

    private struct Envelope: Codable {
        let version: Int
        let generation: UUID
        let header: Data
        var catalog: Data
        var excludedWalletIDs: [String]
        var accounts: [AccountEnvelope]
    }

    private func readEnvelope(at url: URL) throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: url))
    }

    private func writeEnvelope(_ envelope: Envelope, at url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(envelope).write(to: url, options: .atomic)
    }

    private func accountAuthenticatedData(
        _ account: WalletAccountDescriptor,
        envelope: Envelope
    ) throws -> Data {
        struct AuthenticatedData: Encodable {
            let domain = "org.lil.wallet.safari-approval.account.v1"
            let header: Data
            let catalogDigest: Data
            let account: WalletAccountDescriptor
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(AuthenticatedData(
            header: envelope.header,
            catalogDigest: Data(SHA256.hash(data: envelope.catalog)),
            account: account
        ))
    }

    private func sealAccount(
        _ privateKey: Data,
        account: WalletAccountDescriptor,
        envelope: Envelope,
        key: Data
    ) throws -> AccountEnvelope {
        let sealed = try AES.GCM.seal(
            privateKey,
            using: SymmetricKey(data: key),
            authenticating: accountAuthenticatedData(account, envelope: envelope)
        )
        return AccountEnvelope(
            account: account,
            nonce: sealed.nonce.withUnsafeBytes { Data($0) },
            ciphertext: sealed.ciphertext,
            tag: sealed.tag
        )
    }

    @MainActor
    @discardableResult
    private func assertSigningAccessForTesting(
        _ access: WalletSigningPreparation,
        walletID: String,
        account: WalletAccount,
        expectedSuccess: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> WalletSigningSession? {
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account),
            authorization: walletSigningScopeForTesting(
                approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account),
                handle: access.scope.handle, deadline: access.scope.signingDeadline
            )
        )
        guard let session = await access.consume(permit: permit) else {
            XCTAssertFalse(expectedSuccess, "Expected preparation to bind the permit", file: file, line: line)
            return nil
        }
        try assertSigningResultForTesting(await session.sign(), permit: permit, account: account, expectedSuccess: expectedSuccess, file: file, line: line)
        return session
    }

    private func assertSigningResultForTesting(
        _ result: Result<WalletSigningOutput, WalletSigningFailure>,
        permit: ExtensionBridge.ApprovedExecutionPermit,
        account: WalletAccount,
        expectedSuccess: Bool,
        file: StaticString,
        line: UInt
    ) throws {
        if expectedSuccess {
            try assertWalletSigningSuccessForTesting(result, permit: permit, account: account, file: file, line: line)
        } else if case .success = result {
            XCTFail("Unexpected signing authorization", file: file, line: line)
        }
    }

    private func reformatStoredKey(in source: inout SafariApprovalSourceSnapshot) throws {
        let original = source.wallets[0].storedKeyJSON
        let object = try JSONSerialization.jsonObject(with: original)
        let reformatted = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        XCTAssertNotEqual(reformatted, original)
        source.wallets[0].storedKeyJSON = reformatted
    }

    private func orderedFixture() throws -> (
        source: SafariApprovalSourceSnapshot,
        accounts: [SpecificWalletAccount]
    ) {
        let password = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let mnemonicKey = try XCTUnwrap(WalletStoredKey.importHDWallet(
            mnemonic: WalletCoreProxyTestVectors.walletCoreJSONMnemonic,
            name: "Mnemonic",
            password: password,
            coin: .solana
        ))
        let solanaAccount = try XCTUnwrap(mnemonicKey.account(index: 0))
        let ethereumAccount = try XCTUnwrap(mnemonicKey.accountForCoin(
            coin: .ethereum,
            wallet: try XCTUnwrap(mnemonicKey.wallet(password: password))
        ))
        let privateKey = try XCTUnwrap(WalletStoredKey.importPrivateKey(
            privateKey: Data(repeating: 1, count: 32),
            name: "Imported",
            password: password,
            coin: .ethereum
        ))
        let importedAccount = try XCTUnwrap(privateKey.account(index: 0))
        let wallets = [
            WalletContainer(id: "z-wallet", key: mnemonicKey),
            WalletContainer(id: "a-wallet", key: privateKey),
        ]
        return (
            SafariApprovalSourceSnapshot(
                catalog: WalletAccountCatalog(
                    accounts: WalletAccountCatalog(wallets: wallets).accounts
                ),
                password: password,
                wallets: try wallets.map {
                    SafariApprovalWalletRecord(
                        walletID: $0.id,
                        storedKeyJSON: try XCTUnwrap($0.key.exportJSON())
                    )
                }
            ),
            [
                SpecificWalletAccount(walletId: "z-wallet", account: solanaAccount),
                SpecificWalletAccount(walletId: "z-wallet", account: ethereumAccount),
                SpecificWalletAccount(walletId: "a-wallet", account: importedAccount),
            ]
        )
    }

    func testAuthenticationContextInvalidationDoesNotWaitForProtectedRead() async {
        let context = SafariApprovalAuthenticationContext()
        let readStarted = expectation(description: "Protected context read started")
        let invalidationReturned = expectation(description: "Invalidation bypassed blocked read")
        let workersFinished = expectation(description: "Context workers finished")
        workersFinished.expectedFulfillmentCount = 2
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        let readFinished = LockedTestValue(false)

        DispatchQueue.global().async {
            context.read { rawContext in
                XCTAssertEqual(ObjectIdentifier(rawContext), context.identity)
                readStarted.fulfill()
                XCTAssertEqual(releaseRead.wait(timeout: .now() + 5), .success)
            }
            readFinished.value = true
            workersFinished.fulfill()
        }
        await fulfillment(of: [readStarted], timeout: 2)
        DispatchQueue.global().async {
            context.invalidate()
            context.invalidate()
            invalidationReturned.fulfill()
            workersFinished.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [invalidationReturned], timeout: 1)
        XCTAssertEqual(result, .completed)
        if result == .completed {
            XCTAssertFalse(readFinished.value)
            XCTAssertTrue(context.isInvalidated)
        }
        releaseRead.signal()
        await fulfillment(of: [workersFinished], timeout: 2)
        context.invalidate()
        XCTAssertTrue(context.isInvalidated)
    }

    func testCatalogIsPublicOnlyAndUnlockedReadReusesAuthenticationContext()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let capabilityContext = LockedTestValue<ObjectIdentifier?>(nil)
        let authenticationContext = LockedTestValue<ObjectIdentifier?>(nil)
        let capabilityChecks = LockedTestValue(0)
        let authenticationAttempts = LockedTestValue(0)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { context, policy in
                XCTAssertEqual(policy, .deviceOwnerAuthentication)
                capabilityChecks.withValue { $0 += 1 }
                capabilityContext.value = ObjectIdentifier(context)
                return true
            },
            authentication: { context, policy, _ in
                XCTAssertEqual(policy, .deviceOwnerAuthentication)
                authenticationAttempts.withValue { $0 += 1 }
                authenticationContext.value = context.identity
                return true
            },
            randomKey: { SecretBytes(copying: Data((0..<32).map(UInt8.init))) }
        )
        let fixture = try fixture()

        try vault.publish(
            source: fixture.source,
            integrityKey: integrityKey
        )
        let envelopeData = try Data(contentsOf: url)
        let envelopeText = try XCTUnwrap(
            String(data: envelopeData, encoding: .utf8)
        )
        XCTAssertFalse(envelopeText.contains("testpassword"))
        XCTAssertFalse(envelopeText.contains("encryptedPrivateKey"))
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelopeData) as? [String: Any]
        )
        XCTAssertEqual(Set(envelope.keys), [
            "accounts",
            "catalog",
            "excludedWalletIDs",
            "generation",
            "header",
            "version",
        ])
        let sealedAccounts = try XCTUnwrap(envelope["accounts"] as? [[String: Any]])
        XCTAssertEqual(sealedAccounts.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(sealedAccounts.first).keys), [
            "account", "nonce", "ciphertext", "tag",
        ])
        XCTAssertEqual(envelope["version"] as? Int, 1)
        let catalogJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: (fixture.source.catalog).canonicalData()
            ) as? [String: Any]
        )
        let descriptors = try XCTUnwrap(
            catalogJSON["accounts"] as? [[String: Any]]
        )
        XCTAssertEqual(Set(try XCTUnwrap(descriptors.first).keys), [
            "coin",
            "derivationPath",
            "normalizedAddress",
            "walletID",
        ])
        let catalogAccess = try XCTUnwrap(vault.reviewCatalog())
        let originalCatalogData = try XCTUnwrap(Data(
            base64Encoded: XCTUnwrap(envelope["catalog"] as? String)
        ))
        XCTAssertEqual(
            catalogAccess.identity.catalogData,
            originalCatalogData
        )
        XCTAssertEqual(catalogAccess.orderedAccounts.count, 1)

        guard case .unlocked(let unlockedCatalog, let unlocked) = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: fixture.account))
        ) else {
            return XCTFail("Expected authenticated wallet catalog and signer")
        }
        XCTAssertEqual(capabilityChecks.value, 1)
        XCTAssertEqual(authenticationAttempts.value, 1)
        XCTAssertEqual(capabilityContext.value, authenticationContext.value)
        XCTAssertEqual(authenticationContext.value, keys.loadedContext)
        XCTAssertEqual(unlockedCatalog.identity, catalogAccess.identity)
        try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: fixture.account, expectedSuccess: true)
        unlocked.invalidate()
        try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: fixture.account, expectedSuccess: false)
    }

    func testPublishedAccountPayloadsContainOnlyTheirDerivedPrivateKeys() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        let envelope = try readEnvelope(at: url)
        let wallets = try XCTUnwrap(WalletSnapshotValidation.wallets(
            catalog: fixture.source.catalog,
            walletRecords: fixture.source.wallets.map { ($0.walletID, $0.storedKeyJSON) }
        ))

        XCTAssertEqual(envelope.accounts.map(\.account), fixture.source.catalog.accounts)
        XCTAssertEqual(Set(envelope.accounts.map(\.nonce)).count, envelope.accounts.count)
        XCTAssertEqual(keys.keys.count, envelope.accounts.count)
        XCTAssertEqual(Set(keys.keys.values).count, envelope.accounts.count)
        for entry in envelope.accounts {
            let identity = SafariApprovalKeyIdentity(generation: envelope.generation, account: entry.account)
            let key = SymmetricKey(data: try XCTUnwrap(keys.keys[identity]))
            XCTAssertEqual(entry.nonce.count, 12)
            XCTAssertEqual(entry.ciphertext.count, 32)
            XCTAssertEqual(entry.tag.count, 16)
            let sealed = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: entry.nonce),
                ciphertext: entry.ciphertext,
                tag: entry.tag
            )
            var plaintext = try AES.GCM.open(
                sealed,
                using: key,
                authenticating: accountAuthenticatedData(entry.account, envelope: envelope)
            )
            defer { plaintext.resetBytes(in: 0..<plaintext.count) }
            XCTAssertEqual(plaintext.count, 32)
            let wallet = try XCTUnwrap(wallets.first { $0.id == entry.account.walletID })
            let expected = try wallet.privateKey(
                passwordData: fixture.source.password,
                account: entry.account.account
            )
            expected.withData { XCTAssertEqual(plaintext, $0) }
            for (otherIdentity, otherKey) in keys.keys where otherIdentity != identity {
                XCTAssertThrowsError(try AES.GCM.open(
                    sealed,
                    using: SymmetricKey(data: otherKey),
                    authenticating: accountAuthenticatedData(entry.account, envelope: envelope)
                ))
            }
        }
    }

    func testIndependentEncryptionKeysProtectIdenticalSigningKeys() throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        try vault.publish(source: source, integrityKey: integrityKey)
        let envelope = try readEnvelope(at: url)
        XCTAssertEqual(keys.keys.count, 3)
        XCTAssertEqual(Set(keys.keys.values).count, 3)
        var plaintexts = Set<Data>()
        for entry in envelope.accounts {
            let identity = SafariApprovalKeyIdentity(generation: envelope.generation, account: entry.account)
            let sealed = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: entry.nonce), ciphertext: entry.ciphertext, tag: entry.tag
            )
            let aad = try accountAuthenticatedData(entry.account, envelope: envelope)
            for (candidate, key) in keys.keys {
                if candidate == identity {
                    plaintexts.insert(try AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: aad))
                } else {
                    XCTAssertThrowsError(try AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: aad))
                }
            }
        }
        XCTAssertEqual(plaintexts.count, 1)
        XCTAssertEqual(plaintexts.first?.count, 32)
    }

    func testMissingAccountKeysFilterCatalogAndSkipUnavailableAuthentication() async throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let authenticationAttempts = LockedTestValue(0)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in authenticationAttempts.withValue { $0 += 1 }; return true }
        )
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let original = try XCTUnwrap(vault.reviewCatalog())
        let identities = source.catalog.accounts.map {
            SafariApprovalKeyIdentity(generation: publication.generation, account: $0)
        }
        keys.removeKey(identity: identities[1])
        let available = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(available.identity, original.identity)
        XCTAssertEqual(available.orderedAccounts, [source.catalog.accounts[0], source.catalog.accounts[2]].map(\.specificAccount))
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        guard case .unavailable = await vault.unlockResult(
            reason: "Missing", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: identities[1].account)
        ) else { return XCTFail("A missing account key must fail before authentication") }
        XCTAssertEqual(authenticationAttempts.value, 0)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        guard case .unlocked(let catalog, let signer) = await vault.unlockResult(
            reason: "Healthy", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: identities[0].account)
        ) else { return XCTFail("Healthy accounts must remain available") }
        defer { signer.invalidate() }
        XCTAssertEqual(catalog.identity, original.identity)
        XCTAssertEqual(catalog.orderedAccounts, available.orderedAccounts)
        XCTAssertEqual(keys.loadedIdentities, [identities[0]])
        XCTAssertEqual(authenticationAttempts.value, 1)
        try await assertSigningAccessForTesting(
            signer, walletID: identities[0].account.walletID, account: identities[0].account.account, expectedSuccess: true
        )
        keys.removeAllKeys()
        XCTAssertNil(vault.reviewCatalog())
    }

    func testApprovalCatalogDistinguishesInaccessibleKeysFromRemovedAccountsWithoutAuthentication() throws {
        let source = try accountCountFixture(2)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let identities = source.catalog.accounts.map {
            SafariApprovalKeyIdentity(generation: publication.generation, account: $0)
        }
        keys.availabilityOverrides[identities[0]] = .unavailable(errSecIO)
        let partial = try XCTUnwrap(vault.approvalCatalog())
        XCTAssertEqual(partial.knownAccounts, Set(source.catalog.accounts))
        XCTAssertEqual(partial.availability(of: identities[0].account), .unavailable)
        XCTAssertEqual(partial.availability(of: identities[1].account), .available)
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, [identities[1].account.specificAccount])

        keys.removeKey(identity: identities[1])
        let inaccessible = try XCTUnwrap(vault.approvalCatalog())
        XCTAssertTrue(inaccessible.orderedAccounts.isEmpty)
        XCTAssertEqual(inaccessible.knownAccounts, partial.knownAccounts)
        XCTAssertTrue(identities.allSatisfy { inaccessible.availability(of: $0.account) == .unavailable })
        XCTAssertNil(vault.reviewCatalog())
        let removed = WalletAccountDescriptor(walletID: "removed-wallet", account: identities[0].account.account)
        XCTAssertEqual(inaccessible.availability(of: removed), .removed)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)

        try FileManager.default.removeItem(at: url)
        XCTAssertNil(vault.approvalCatalog())
    }

    func testSiblingKeyLossAfterUnlockPreservesSigningAndCommitLease() async throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url, keyStore: keys,
            canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true }
        )
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let selected = source.catalog.accounts[0]
        guard case .unlocked(_, let signer) = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: selected)
        ) else { return XCTFail("Expected selected signer") }
        defer { signer.invalidate() }
        keys.removeKey(identity: SafariApprovalKeyIdentity(
            generation: publication.generation, account: source.catalog.accounts[1]
        ))
        keys.availabilityRequests.removeAll()
        XCTAssertTrue(signer.validateCurrent())
        let signerSessionValue = try await assertSigningAccessForTesting(signer, walletID: selected.walletID, account: selected.account, expectedSuccess: true)
        let signerSession = try XCTUnwrap(signerSessionValue)

        let acquired = await signerSession.takeCommit()
        let lease = try walletCommitLeaseForTesting(acquired)
        lease.release()
        let identity = SafariApprovalKeyIdentity(generation: publication.generation, account: selected)
        XCTAssertTrue(keys.availabilityRequests.allSatisfy { $0 == [identity] })
        XCTAssertEqual(keys.loadedIdentities, [identity])
    }

    func testUnlockedSigningSourceDoesNotRetainVault() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var vault: SafariApprovalVault? = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        weak var retainedVault = vault
        try vault?.publish(source: fixture().source, integrityKey: integrityKey)
        let unlocked = await vault?.unlockSignerForTesting(reason: "Approve")
        let signer = try XCTUnwrap(unlocked)
        let signerSession = try await boundWalletSigningSessionForTesting(signer)

        vault = nil

        XCTAssertNil(retainedVault)

        let lease = await signerSession.takeCommit()
        assertWalletCommitUnavailableForTesting(lease)
    }

    func testSelectedKeyLossRejectsSigningAndCommitLease() async throws {
        let source = try accountCountFixture(2)
        for alreadySigned in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(
                fileURL: url, keyStore: keys,
                canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true }
            )
            let publication = try vault.publish(source: source, integrityKey: integrityKey)
            let selected = source.catalog.accounts[0]
            guard case .unlocked(_, let signer) = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: selected)
            ) else { return XCTFail("Expected selected signer") }
            defer { signer.invalidate() }
            let permit = try approvedWalletSigningPermitForTesting(
                approvedAccount: selected, authorization: signer.scope
            )
            let consumed = await signer.consume(permit: permit)
            let session = try XCTUnwrap(consumed)
            if alreadySigned {
                try assertWalletSigningSuccessForTesting(await session.sign(), permit: permit, account: selected.account)
            }
            keys.removeKey(identity: SafariApprovalKeyIdentity(generation: publication.generation, account: selected))
            if !alreadySigned {
                guard case .failure(.authorizationUnavailable) = await session.sign() else {
                    return XCTFail("Selected key removal must prevent signing")
                }
            }
            let lease = await session.takeCommit()
            assertWalletCommitUnavailableForTesting(lease)
            XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, [source.catalog.accounts[1].specificAccount])
        }
    }

    func testSelectedKeyLossDuringAuthenticationLeavesSiblingAvailable() async throws {
        let source = try accountCountFixture(2)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let selectedIdentity = LockedTestValue<SafariApprovalKeyIdentity?>(nil)
        let vault = SafariApprovalVault(
            fileURL: url, keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in
                if let identity = selectedIdentity.value { keys.removeKey(identity: identity) }
                return true
            }
        )
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        selectedIdentity.value = SafariApprovalKeyIdentity(generation: publication.generation, account: source.catalog.accounts[0])
        guard case .unavailable = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: source.catalog.accounts[0])
        ) else { return XCTFail("A deleted account key must not yield a signer") }
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, [source.catalog.accounts[1].specificAccount])
    }

    func testEmptyPublicationNeedsNoAccountKeysOrKeychainReads() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url, keyStore: keys,
            randomKey: { XCTFail("Empty catalogs do not need encryption keys"); return SecretBytes(copying: Data()) }
        )
        let source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(accounts: []), password: Data("empty-wallet".utf8), wallets: []
        )
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let catalog = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertTrue(catalog.orderedAccounts.isEmpty)
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        XCTAssertTrue(keys.availabilityRequests.allSatisfy(\.isEmpty))
        XCTAssertEqual(vault.publicationStatus(
            source: source, expectedGeneration: publication.generation,
            expectedEnvelopeDigest: publication.envelopeDigest, expectedSourceMAC: publication.sourceMAC,
            integrityKey: integrityKey
        ), .current)
    }

    func testUnlockIgnoresUnrelatedCorruptedAccountCiphertexts() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let keys = MemoryApprovalKeyStore()
        let protectedReads = LockedTestValue(0)
        keys.onLoad = { protectedReads.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        let original = try readEnvelope(at: url)
        for selectedIndex in original.accounts.indices {
            var envelope = original
            for index in envelope.accounts.indices where index != selectedIndex {
                envelope.accounts[index].tag[0] ^= 0xff
            }
            try writeEnvelope(envelope, at: url)
            let selected = envelope.accounts[selectedIndex].account
            guard case .unlocked(let catalog, let signer) = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: selected)
            ) else {
                return XCTFail("Unrelated account ciphertexts must not be decrypted")
            }
            XCTAssertEqual(catalog.orderedAccounts, fixture.source.catalog.accounts.map(\.specificAccount))
            XCTAssertEqual(protectedReads.value, selectedIndex + 1)
            try await assertSigningAccessForTesting(
                signer,
                walletID: selected.walletID,
                account: selected.account,
                expectedSuccess: true
            )
            signer.invalidate()
        }
    }

    func testMalformedAccountRecordsFailBeforeAuthentication() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let keys = MemoryApprovalKeyStore()
        let authenticationChecks = LockedTestValue(0)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in
                authenticationChecks.withValue { $0 += 1 }
                return true
            },
            authentication: { _, _, _ in
                XCTFail("Malformed records must fail before authentication")
                return true
            }
        )
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        let original = try readEnvelope(at: url)
        let selected = try XCTUnwrap(fixture.source.catalog.accounts.first)
        let mutations: [(String, (inout Envelope) -> Void)] = [
            ("unknown exclusion", { $0.excludedWalletIDs = ["nonexistent"] }),
            ("excluded account with key", { $0.excludedWalletIDs = [$0.accounts[0].account.walletID] }),
            ("missing record", { $0.accounts.removeLast() }),
            ("extra record", { $0.accounts.append($0.accounts[0]) }),
            ("reordered records", { $0.accounts.swapAt(0, 1) }),
            ("duplicate identity", { $0.accounts[0].account = $0.accounts[1].account }),
            ("unknown identity", {
                $0.accounts[0].account = WalletAccountDescriptor(
                    walletID: "unknown-wallet", account: $0.accounts[0].account.account
                )
            }),
            ("reused nonce", { $0.accounts[0].nonce = $0.accounts[1].nonce }),
            ("short nonce", { $0.accounts[0].nonce.removeLast() }),
            ("long nonce", { $0.accounts[0].nonce.append(0) }),
            ("empty ciphertext", { $0.accounts[0].ciphertext = Data() }),
            ("short ciphertext", { $0.accounts[0].ciphertext.removeLast() }),
            ("long ciphertext", { $0.accounts[0].ciphertext.append(0) }),
            ("short tag", { $0.accounts[0].tag.removeLast() }),
            ("long tag", { $0.accounts[0].tag.append(0) }),
        ]
        for (name, mutate) in mutations {
            var envelope = original
            mutate(&envelope)
            try writeEnvelope(envelope, at: url)
            XCTAssertNil(vault.reviewCatalog(), name)
            guard case .unavailable = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: selected)
            ) else {
                return XCTFail("Malformed record accepted: \(name)")
            }
        }
        XCTAssertEqual(authenticationChecks.value, 0)
        XCTAssertNil(keys.loadedContext)
    }

    func testSwappedAccountCiphertextsFailAuthenticatedUnlock() async throws {
        let original = try fixture().source
        let originalAccount = try XCTUnwrap(original.catalog.accounts.first)
        let originalWallet = try XCTUnwrap(original.wallets.first)
        let duplicateAccount = WalletAccountDescriptor(
            walletID: "duplicate-wallet", account: originalAccount.account
        )
        let duplicateKeySource = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(accounts: [originalAccount, duplicateAccount]),
            password: original.password,
            wallets: [originalWallet, SafariApprovalWalletRecord(
                walletID: duplicateAccount.walletID,
                storedKeyJSON: originalWallet.storedKeyJSON
            )]
        )
        for source in [try orderedFixture().source, duplicateKeySource] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                canEvaluateAuthentication: { _, _ in true },
                authentication: { _, _, _ in true }
            )
            try vault.publish(source: source, integrityKey: integrityKey)
            var envelope = try readEnvelope(at: url)
            let first = envelope.accounts[0]
            let second = envelope.accounts[1]
            envelope.accounts[0] = AccountEnvelope(
                account: first.account,
                nonce: second.nonce,
                ciphertext: second.ciphertext,
                tag: second.tag
            )
            envelope.accounts[1] = AccountEnvelope(
                account: second.account,
                nonce: first.nonce,
                ciphertext: first.ciphertext,
                tag: first.tag
            )
            try writeEnvelope(envelope, at: url)
            XCTAssertNotNil(vault.reviewCatalog())
            for selected in [first.account, second.account] {
                guard case .unavailable = await vault.unlockResult(
                    reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                    scope: walletSigningScopeForTesting(approvedAccount: selected)
                ) else {
                    return XCTFail("Ciphertext must be bound to its exact approved account")
                }
            }
            XCTAssertNotNil(keys.loadedContext)
        }
    }

    func testHeaderTamperingFailsAuthenticatedUnlock() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 9, count: 32)) }
        )
        try vault.publish(
            source: fixture().source,
            integrityKey: integrityKey
        )

        let data = try Data(contentsOf: url)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let originalGeneration = try XCTUnwrap(
            UUID(uuidString: try XCTUnwrap(object["generation"] as? String))
        )
        let replacementGeneration = UUID()
        let account = try XCTUnwrap(fixture().source.catalog.accounts.first)
        let originalIdentity = SafariApprovalKeyIdentity(generation: originalGeneration, account: account)
        let replacementIdentity = SafariApprovalKeyIdentity(generation: replacementGeneration, account: account)
        keys.keys[replacementIdentity] = try XCTUnwrap(keys.keys[originalIdentity])
        let headerData = try XCTUnwrap(
            Data(base64Encoded: try XCTUnwrap(object["header"] as? String))
        )
        var header = try XCTUnwrap(
            JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        )
        header["generation"] = replacementGeneration.uuidString
        object["generation"] = replacementGeneration.uuidString
        object["header"] = try JSONSerialization.data(
            withJSONObject: header,
            options: [.sortedKeys]
        ).base64EncodedString()
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: url, options: .atomic)

        XCTAssertEqual(vault.reviewCatalog()?.identity.generation, replacementGeneration)
        let loadedKey = LockedTestValue(false)
        keys.onLoad = { loadedKey.value = true }
        let unlocked = await vault.unlockSignerForTesting(reason: "Approve")
        XCTAssertTrue(loadedKey.value)
        XCTAssertNil(unlocked)
    }

    func testUnlockAcceptsMatchingMnemonicAccountOwnership() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 19, count: 32)) }
        )
        let fixture = try mnemonicFixture()
        try vault.publish(
            source: fixture.source,
            integrityKey: integrityKey
        )

        let unlockedValue = await vault.unlockSignerForTesting(reason: "Approve")
        let unlocked = try XCTUnwrap(unlockedValue)

        try await assertSigningAccessForTesting(unlocked, walletID: "mnemonic-wallet", account: fixture.account, expectedSuccess: true)
    }

    func testPublicationAndSelectedSignerRejectUnownedMnemonicAccount() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let publicationEvents = LockedTestValue([String]())
        keys.onStore = { _ in publicationEvents.withValue { $0.append("store") } }
        keys.onRemove = { publicationEvents.withValue { $0.append("remove") } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: {
                publicationEvents.withValue { $0.append("random-key") }
                return SecretBytes(copying: Data(repeating: 20, count: 32))
             },
            fileIO: .init(replace: { data, destination in
                publicationEvents.withValue { $0.append("write") }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let fixture = try mnemonicFixture()
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: fixture.source.wallets[0].storedKeyJSON
            ) as? [String: Any]
        )
        var accounts = try XCTUnwrap(
            object["activeAccounts"] as? [[String: Any]]
        )
        accounts[0]["address"] =
            "0x0000000000000000000000000000000000000001"
        object["activeAccounts"] = accounts
        object["address"] = accounts[0]["address"]
        let storedKeyJSON = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: storedKeyJSON))
        let wallet = WalletContainer(id: "mnemonic-wallet", key: key)
        let source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(
                accounts: WalletAccountCatalog(wallets: [wallet]).accounts
            ),
            password: fixture.source.password,
            wallets: [SafariApprovalWalletRecord(
                walletID: wallet.id,
                storedKeyJSON: storedKeyJSON
            )]
        )
        XCTAssertThrowsError(try vault.publish(
            source: source,
            integrityKey: integrityKey
        )) { error in
            XCTAssertEqual(error as? SafariApprovalVault.Error, .invalidCatalog)
        }
        XCTAssertTrue(publicationEvents.value.allSatisfy { $0 == "random-key" })
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        var envelope = try readEnvelope(at: url)
        envelope.catalog = try source.catalog.canonicalData()
        let originalWallet = WalletContainer(
            id: "mnemonic-wallet",
            key: try XCTUnwrap(WalletStoredKey.importJSON(json: fixture.source.wallets[0].storedKeyJSON))
        )
        let privateKey = try originalWallet.privateKey(
            passwordData: fixture.source.password,
            account: fixture.account
        )
        let originalIdentity = SafariApprovalKeyIdentity(
            generation: envelope.generation,
            account: try XCTUnwrap(fixture.source.catalog.accounts.first)
        )
        let replacementIdentity = SafariApprovalKeyIdentity(
            generation: envelope.generation,
            account: try XCTUnwrap(source.catalog.accounts.first)
        )
        keys.keys[replacementIdentity] = try XCTUnwrap(keys.keys[originalIdentity])
        envelope.accounts[0] = try privateKey.withData {
            try sealAccount(
                $0,
                account: XCTUnwrap(source.catalog.accounts.first),
                envelope: envelope,
                key: XCTUnwrap(keys.keys[replacementIdentity])
            )
        }
        try writeEnvelope(envelope, at: url)
        XCTAssertNotNil(vault.reviewCatalog())
        guard case .unavailable = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(
                approvedAccount: try XCTUnwrap(source.catalog.accounts.first)
            )
        ) else {
            return XCTFail("An unowned selected account must fail during unlock")
        }
        XCTAssertNotNil(keys.loadedContext)
    }

    func testVaultUnlockBindsEthereumAndSolanaSignersToSelectedIdentity()
        async throws {
        let fixture = try orderedFixture()
        let importedSolanaKey = try XCTUnwrap(WalletStoredKey.importPrivateKey(
            privateKey: Data(repeating: 2, count: 32),
            name: "Imported Solana",
            password: fixture.source.password,
            coin: .solana
        ))
        let importedSolanaWallet = WalletContainer(
            id: "imported-solana",
            key: importedSolanaKey
        )
        let source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(
                accounts: fixture.source.catalog.accounts +
                    WalletAccountCatalog(wallets: [importedSolanaWallet]).accounts
            ),
            password: fixture.source.password,
            wallets: fixture.source.wallets + [SafariApprovalWalletRecord(
                walletID: importedSolanaWallet.id,
                storedKeyJSON: try XCTUnwrap(importedSolanaKey.exportJSON())
            )]
        )
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        try vault.publish(source: source, integrityKey: integrityKey)
        let unlockedCatalog = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(unlockedCatalog.orderedAccounts.count, 4)

        for selected in unlockedCatalog.orderedAccounts {
            let account = selected.account
            let selectedIdentity = WalletAccountDescriptor(walletID: selected.walletId, account: account)
            let otherWallet = try XCTUnwrap(unlockedCatalog.orderedAccounts.first {
                $0.walletId != selected.walletId
            })
            var attempts = [
                WalletAccountDescriptor(walletID: "missing-wallet", account: account),
                WalletAccountDescriptor(walletID: otherWallet.walletId, account: account),
            ]
            attempts += unlockedCatalog.orderedAccounts.filter { $0 != selected }.map {
                WalletAccountDescriptor(walletID: $0.walletId, account: $0.account)
            }
            let otherAddress = account.coin == .ethereum
                ? "0x0000000000000000000000000000000000000001"
                : WalletCrypto.base58Encode(Data(repeating: 3, count: 32))
            let otherCoin: WalletCoin = account.coin == .ethereum ? .solana : .ethereum
            attempts += [
                WalletAccountDescriptor(walletID: selected.walletId, coin: account.coin,
                    normalizedAddress: otherAddress, derivationPath: account.derivationPath),
                WalletAccountDescriptor(walletID: selected.walletId, coin: otherCoin,
                    normalizedAddress: account.address, derivationPath: account.derivationPath),
                WalletAccountDescriptor(walletID: selected.walletId, coin: account.coin,
                    normalizedAddress: account.address, derivationPath: account.derivationPath + "/1"),
            ].filter(\.isValid)
            attempts.append(selectedIdentity)
            for requested in attempts {
                guard case .unlocked(_, let preparation) = await vault.unlockResult(
                    reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: walletSigningScopeForTesting(approvedAccount: selectedIdentity)
                ) else { return XCTFail("Expected selected account to unlock") }
                try await assertSigningAccessForTesting(
                    preparation, walletID: requested.walletID, account: requested.account,
                    expectedSuccess: requested == selectedIdentity
                )
                XCTAssertFalse(preparation.validateCurrent())
            }
        }
    }

    func testUnlockRejectsInvalidOrAbsentApprovedAccountBeforeAuthentication() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let authenticationChecks = LockedTestValue(0)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in
                authenticationChecks.withValue { $0 += 1 }
                return true
            },
            authentication: { _, _, _ in
                XCTFail("Unreviewed account must not reach authentication")
                return true
            }
        )
        let source = try fixture().source
        try vault.publish(source: source, integrityKey: integrityKey)
        let approvedAccount = try XCTUnwrap(source.catalog.accounts.first)
        let scopes = [
            WalletAccountDescriptor(walletID: "other-wallet", account: approvedAccount.account),
            WalletAccountDescriptor(
                walletID: approvedAccount.walletID,
                coin: approvedAccount.coin,
                normalizedAddress: approvedAccount.normalizedAddress,
                derivationPath: approvedAccount.derivationPath + "/1"
            ),
            WalletAccountDescriptor(
                walletID: approvedAccount.walletID,
                coin: approvedAccount.coin,
                normalizedAddress: "invalid-address",
                derivationPath: approvedAccount.derivationPath
            ),
        ]
        for scope in scopes {
            guard case .unavailable = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: scope)
            ) else {
                return XCTFail("Unreviewed account must fail closed")
            }
        }
        XCTAssertEqual(authenticationChecks.value, 0)
        XCTAssertNil(keys.loadedContext)
    }

    func testPublicationRejectsUndecryptableSourceWallet() throws {
        let fixture = try fixture()
        let unrelatedKey = try XCTUnwrap(WalletStoredKey.importPrivateKey(
            privateKey: Data(repeating: 2, count: 32),
            name: "Unrelated",
            password: Data("unrelated-password".utf8),
            coin: .solana
        ))
        let unrelatedWallet = WalletContainer(id: "unrelated-wallet", key: unrelatedKey)
        let source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(
                accounts: fixture.source.catalog.accounts +
                    WalletAccountCatalog(wallets: [unrelatedWallet]).accounts
            ),
            password: fixture.source.password,
            wallets: fixture.source.wallets + [SafariApprovalWalletRecord(
                walletID: unrelatedWallet.id,
                storedKeyJSON: try XCTUnwrap(unrelatedKey.exportJSON())
            )]
        )
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey)) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .invalidCatalog)
        }
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPublicationRejectsUnownedMnemonicSibling() throws {
        let fixture = try orderedFixture()
        var records = fixture.source.wallets
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: records[0].storedKeyJSON) as? [String: Any]
        )
        var accounts = try XCTUnwrap(object["activeAccounts"] as? [[String: Any]])
        XCTAssertEqual(accounts[1]["coin"] as? UInt32, WalletCoin.ethereum.rawValue)
        accounts[1]["address"] = "0x0000000000000000000000000000000000000001"
        object["activeAccounts"] = accounts
        records[0].storedKeyJSON = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        let wallets = try records.map { record in
            WalletContainer(
                id: record.walletID,
                key: try XCTUnwrap(WalletStoredKey.importJSON(json: record.storedKeyJSON))
            )
        }
        let source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(accounts: WalletAccountCatalog(wallets: wallets).accounts),
            password: fixture.source.password,
            wallets: records
        )
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey)) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .invalidCatalog)
        }
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAuthenticationCancellationDoesNotReadProtectedKey() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let capabilityChecks = LockedTestValue(0)
        let authenticationAttempts = LockedTestValue(0)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, policy in
                XCTAssertEqual(policy, .deviceOwnerAuthentication)
                capabilityChecks.withValue { $0 += 1 }
                return true
            },
            authentication: { _, policy, _ in
                XCTAssertEqual(policy, .deviceOwnerAuthentication)
                authenticationAttempts.withValue { $0 += 1 }
                return false
            },
            randomKey: { SecretBytes(copying: Data(repeating: 3, count: 32)) }
        )
        try vault.publish(
            source: fixture().source,
            integrityKey: integrityKey
        )

        let result = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(approvedAccount: try XCTUnwrap(fixture().source.catalog.accounts.first))
        )

        guard case .canceled = result else {
            return XCTFail("Authentication cancellation must remain distinct")
        }
        XCTAssertEqual(capabilityChecks.value, 1)
        XCTAssertEqual(authenticationAttempts.value, 1)
        XCTAssertNil(keys.loadedContext)
    }

    func testCancelledOrExpiredUnlockDoesNotAuthenticate() async throws {
        let fixture = try fixture()
        for cancel in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                canEvaluateAuthentication: { _, _ in
                    XCTFail("An inactive authorization must not reach authentication")
                    return true
                },
                authentication: { _, _, _ in
                    XCTFail("An inactive authorization must not authenticate")
                    return true
                }
            )
            try vault.publish(source: fixture.source, integrityKey: integrityKey)
            let authorization = walletSigningScopeForTesting(
                approvedAccount: try XCTUnwrap(fixture.source.catalog.accounts.first),
                deadline: cancel ? .distantFuture : .distantPast
            )
            let result = await Task {
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                return await vault.unlockResult(reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: authorization)
            }.value

            guard case .unavailable = result else {
                return XCTFail("Cancellation or expiry must fail before authentication")
            }
            XCTAssertNil(keys.loadedContext)
        }
    }

    func testTaskCancellationAfterAuthenticationDoesNotReturnSession() async throws {
        let fixture = try fixture()
        for cancelDuringKeyRead in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let authenticated = LockedTestValue(false)
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                canEvaluateAuthentication: { _, _ in true },
                authentication: { _, _, _ in
                    authenticated.value = true
                    if !cancelDuringKeyRead { withUnsafeCurrentTask { $0?.cancel() } }
                    return true
                }
            )
            try vault.publish(source: fixture.source, integrityKey: integrityKey)
            if cancelDuringKeyRead {
                keys.onLoad = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let authorization = walletSigningScopeForTesting(
                approvedAccount: try XCTUnwrap(fixture.source.catalog.accounts.first)
            )
            let result = await Task {
                await vault.unlockResult(reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: authorization)
            }.value

            guard case .unavailable = result else {
                return XCTFail("A cancelled authenticated task must not return a signing session")
            }
            XCTAssertTrue(authenticated.value)
            XCTAssertEqual(keys.loadedContext != nil, cancelDuringKeyRead)
        }
    }

    func testAuthorizationExpiryDuringAuthenticationDoesNotReadProtectedKey() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try fixture()
        let keys = MemoryApprovalKeyStore()
        let deadline = LockedTestValue(Date.distantFuture)
        let authenticated = LockedTestValue(false)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in
                authenticated.value = true
                while Date() < deadline.value {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return true
            }
        )
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        deadline.value = Date().addingTimeInterval(1)
        let result = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(
                approvedAccount: try XCTUnwrap(fixture.source.catalog.accounts.first),
                deadline: deadline.value
            )
        )

        guard case .unavailable = result else {
            return XCTFail("Authentication must not revive an expired authorization")
        }
        XCTAssertTrue(authenticated.value)
        XCTAssertNil(keys.loadedContext)
    }

    func testUnlockRejectsEnvelopeRotatedDuringProtectedKeyRead() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let source = try fixture().source
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 5, count: 32)) }
        )
        try vault.publish(
            source: source,
            integrityKey: integrityKey
        )
        let originalGeneration = try XCTUnwrap(vault.reviewCatalog()?.identity.generation)
        let signingIntegrityKey = integrityKey
        keys.onLoad = {
            keys.onLoad = nil
            _ = try? vault.publish(
                source: source,
                integrityKey: signingIntegrityKey
            )
        }

        let result = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(approvedAccount: try XCTUnwrap(source.catalog.accounts.first))
        )

        guard case .unavailable = result else {
            return XCTFail("A rotated envelope must invalidate the unlock")
        }
        let replacementGeneration = try XCTUnwrap(vault.reviewCatalog()?.identity.generation)
        XCTAssertNotEqual(replacementGeneration, originalGeneration)
    }

    func testCatalogAndUnlockedScopeRequireCurrentGenerationKey() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 6, count: 32)) }
        )
        let fixture = try fixture()
        try vault.publish(
            source: fixture.source,
            integrityKey: integrityKey
        )
        let unlockedValue = await vault.unlockSignerForTesting(reason: "Approve")
        let unlocked = try XCTUnwrap(unlockedValue)
        let executionValue = await vault.unlockSignerForTesting(reason: "Approve")
        let execution = try XCTUnwrap(executionValue)
        let executionSession = try await boundWalletSigningSessionForTesting(execution)

        try keys.removeAll()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertFalse(unlocked.validateCurrent())
        try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: fixture.account, expectedSuccess: false)
        let lease = await executionSession.takeCommit()
        assertWalletCommitUnavailableForTesting(lease)
    }

    func testUnlockedScopesRequireUnchangedEnvelopeBytes() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 6, count: 32)) }
        )
        let fixture = try fixture()
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        let unlockedValue = await vault.unlockSignerForTesting(reason: "Approve")
        let unlocked = try XCTUnwrap(unlockedValue)
        let executionValue = await vault.unlockSignerForTesting(reason: "Approve")
        let execution = try XCTUnwrap(executionValue)
        let executionSession = try await boundWalletSigningSessionForTesting(execution)
        let originalData = try Data(contentsOf: url)

        try originalData.write(to: url, options: .atomic)

        XCTAssertTrue(unlocked.validateCurrent())
        try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: fixture.account, expectedSuccess: true)

        try (originalData + Data("\n".utf8)).write(to: url, options: .atomic)

        XCTAssertNotNil(vault.reviewCatalog())
        let replacement = await vault.unlockSignerForTesting(reason: "Approve")
        XCTAssertNotNil(replacement)
        XCTAssertFalse(unlocked.validateCurrent())
        try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: fixture.account, expectedSuccess: false)
        let lease = await executionSession.takeCommit()
        assertWalletCommitUnavailableForTesting(lease)
    }

    func testRequestScopeRechecksGenerationAfterSigning() async throws {
        let fixture = try fixture()
        let isCurrent = LockedTestValue(true)
        let privateKey = try XCTUnwrap(WalletPrivateKey(data: WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyData))
        let authorization = walletSigningScopeForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: fixture.account)
        )
        let source = TestWalletSigningSource(
            approvedAccount: authorization.approvedAccount,
            isCurrent: { isCurrent.value },
            sign: { operation, _ in
                let result = operation.sign(with: privateKey)
                if case .failure(let failure) = result {
                    XCTFail("Expected signing before source invalidation: \(failure)")
                }
                isCurrent.value = false
                return result
            }
        )
        let scoped = WalletSigningPreparation(source: source, scope: authorization)

        try await assertSigningAccessForTesting(scoped, walletID: "wallet", account: fixture.account, expectedSuccess: false)
        XCTAssertFalse(scoped.validateCurrent())
    }

    func testExecutionLeaseBlocksVaultTombstoneUntilReleased()
        async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(
                at: url.appendingPathExtension("coordination-lock")
            )
        }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 21, count: 32)) }
        )
        try vault.publish(
            source: fixture().source,
            integrityKey: integrityKey
        )
        let unlocked = await vault.unlockSignerForTesting(reason: "Approve")
        let access = try XCTUnwrap(unlocked)
        let accessSession = try await boundWalletSigningSessionForTesting(access)
        let executionLeaseValue = await accessSession.takeCommit()
        let executionLease = try walletCommitLeaseForTesting(executionLeaseValue)
        let reusedLease = await accessSession.takeCommit()
        assertWalletCommitUnavailableForTesting(reusedLease)

        XCTAssertThrowsError(try vault.acquireCoordinationLease(
            timeoutNanoseconds: 1_000_000
        ))
        XCTAssertNotNil(vault.reviewCatalog())

        executionLease.release()
        try vault.markUnavailable()
        XCTAssertNil(vault.reviewCatalog())
    }

    @MainActor
    func testOverlappingExecutionLeasesAllowMainActorRelease() async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(
                at: url.appendingPathExtension("coordination-lock")
            )
        }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        try vault.publish(source: fixture().source, integrityKey: integrityKey)
        let firstAccessValue = await vault.unlockSignerForTesting(reason: "First approval")
        let secondAccessValue = await vault.unlockSignerForTesting(reason: "Second approval")
        let firstAccess = try XCTUnwrap(firstAccessValue)
        let firstAccessSession = try await boundWalletSigningSessionForTesting(firstAccess)
        let secondAccess = try XCTUnwrap(secondAccessValue)
        let secondAccessSession = try await boundWalletSigningSessionForTesting(secondAccess)
        let firstLeaseValue = await firstAccessSession.takeCommit()
        let firstLease = try walletCommitLeaseForTesting(firstLeaseValue)
        defer { firstLease.release() }
        let releaseTask = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(50))
            firstLease.release()
        }
        defer { releaseTask.cancel() }

        let secondCommit = await secondAccessSession.takeCommit()

        let secondLease = try walletCommitLeaseForTesting(secondCommit)
        secondLease.release()
        try await releaseTask.value
    }

    @MainActor
    func testExecutionLeaseIsReleasedWhenScopeEndsDuringAcquisition() async throws {
        let account = try fixture().account
        for cancel in [false, true] {
            let started = expectation(description: "Lease acquisition started")
            let release = TestGate<WalletExecutionLease?>()
            defer { release.resolve(nil) }
            let access = makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: account)),
                commit: .vault(acquire: {
                    started.fulfill()
                    return await release.wait()
                })
            )
            let accessSession = try await boundWalletSigningSessionForTesting(access)
            let acquisition = Task { await accessSession.takeCommit() }
            await fulfillment(of: [started], timeout: 1)
            if cancel {
                acquisition.cancel()
            } else {
                accessSession.invalidate()
            }
            let released = LockedTestValue(false)
            release.resolve(WalletExecutionLease { released.value = true })

            let commit = await acquisition.value

            assertWalletCommitUnavailableForTesting(commit)
            XCTAssertTrue(released.value)
        }
    }

    func testExactCatalogBytesAreAuthenticated() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 8, count: 32)) }
        )
        try vault.publish(source: fixture.source, integrityKey: integrityKey)
        var envelope = try readEnvelope(at: url)
        var accounts = fixture.source.catalog.accounts
        accounts[1] = WalletAccountDescriptor(
            walletID: "changed-wallet", account: accounts[1].account
        )
        envelope.catalog = try WalletAccountCatalog(accounts: accounts).canonicalData()
        envelope.accounts[1].account = accounts[1]
        try writeEnvelope(envelope, at: url)

        XCTAssertNotNil(vault.reviewCatalog())
        guard case .unavailable = await vault.unlockResult(
            reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
            scope: walletSigningScopeForTesting(approvedAccount: accounts[0])
        ) else {
            return XCTFail("A change to a sibling catalog entry must invalidate the selected ciphertext")
        }
        XCTAssertNotNil(keys.loadedContext)
    }

    func testValidatedCatalogRetainsCanonicalBytes() throws {
        let catalog = try fixture().source.catalog
        let data = try (catalog).canonicalData()
        let validated = try XCTUnwrap(ValidatedWalletAccountCatalog(data: data))

        XCTAssertEqual(validated.catalog, catalog)
        XCTAssertEqual(validated.data, data)
    }

    func testUnlockRejectsInvalidSelectedAccountPayloadBeforeReturningSession() async throws {
        for fixture in [try fixture(), try mnemonicFixture()] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                canEvaluateAuthentication: { _, _ in true },
                authentication: { _, _, _ in true }
            )
            try vault.publish(source: fixture.source, integrityKey: integrityKey)
            let original = try readEnvelope(at: url)
            let selected = try XCTUnwrap(fixture.source.catalog.accounts.first)
            for mutation in ["ciphertext", "tag", "zero private key", "wrong private key"] {
                var envelope = original
                switch mutation {
                case "ciphertext":
                    envelope.accounts[0].ciphertext[0] ^= 0xff
                case "tag":
                    envelope.accounts[0].tag[0] ^= 0xff
                default:
                    envelope.accounts[0] = try sealAccount(
                        Data(repeating: mutation == "zero private key" ? 0 : 0x8f, count: 32),
                        account: selected,
                        envelope: envelope,
                        key: XCTUnwrap(keys.keys[SafariApprovalKeyIdentity(
                            generation: envelope.generation, account: selected
                        )])
                    )
                }
                try writeEnvelope(envelope, at: url)
                XCTAssertNotNil(vault.reviewCatalog(), mutation)
                keys.loadedContext = nil
                guard case .unavailable = await vault.unlockResult(
                    reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                    scope: walletSigningScopeForTesting(approvedAccount: selected)
                ) else {
                    return XCTFail("Invalid selected account payload accepted: \(mutation)")
                }
                XCTAssertNotNil(keys.loadedContext, mutation)
            }
        }
    }

    func testInvalidCatalogBytesFailBeforeAuthentication() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let authenticationChecks = LockedTestValue(0)
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in
                authenticationChecks.withValue { $0 += 1 }
                return true
            },
            authentication: { _, _, _ in
                XCTFail("An invalid catalog must not reach authentication")
                return true
            }
        )
        let source = try fixture().source
        try vault.publish(source: source, integrityKey: integrityKey)
        var envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let descriptor = try XCTUnwrap(source.catalog.accounts.first)
        let invalidDescriptor = WalletAccountDescriptor(
            walletID: descriptor.walletID,
            coin: descriptor.coin,
            normalizedAddress: "invalid-address",
            derivationPath: descriptor.derivationPath
        )
        let canonicalData = try (source.catalog).canonicalData()
        var unknownCoin = try XCTUnwrap(
            JSONSerialization.jsonObject(with: canonicalData) as? [String: Any]
        )
        var accounts = try XCTUnwrap(unknownCoin["accounts"] as? [[String: Any]])
        accounts[0]["coin"] = UInt32.max
        unknownCoin["accounts"] = accounts
        let invalidCatalogs = [
            Data(),
            Data("{".utf8),
            Data(#"{"accounts":[],"unexpected":true}"#.utf8),
            canonicalData + Data("\n".utf8),
            try JSONSerialization.data(withJSONObject: unknownCoin, options: [.sortedKeys]),
            try (WalletAccountCatalog(
                accounts: [invalidDescriptor]
            )).canonicalData(),
            try (WalletAccountCatalog(
                accounts: [descriptor, descriptor]
            )).canonicalData(),
        ]

        for data in invalidCatalogs {
            XCTAssertNil(ValidatedWalletAccountCatalog(data: data))
            envelope["catalog"] = data.base64EncodedString()
            try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
                .write(to: url, options: .atomic)

            XCTAssertNil(vault.reviewCatalog())
            guard case .unavailable = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: descriptor)
            ) else {
                return XCTFail("An invalid catalog must make the vault unavailable")
            }
        }
        XCTAssertEqual(authenticationChecks.value, 0)
        XCTAssertNil(keys.loadedContext)
    }

    func testCatalogAndUnlockedAccessPreserveWalletAndAccountArrayOrder() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        try vault.publish(
            source: fixture.source,
            integrityKey: integrityKey
        )

        let catalog = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(catalog.orderedAccounts.map(\.walletId), [
            "z-wallet", "z-wallet", "a-wallet",
        ])
        XCTAssertEqual(catalog.orderedAccounts.map(\.account.coin), [
            .solana, .ethereum, .ethereum,
        ])
        XCTAssertEqual(
            catalog.orderedAccounts.map(\.account.address),
            fixture.accounts.map { $0.account.coin.normalizedAddress($0.account.address) }
        )
        XCTAssertEqual(
            catalog.orderedAccounts.map(\.account.derivationPath),
            fixture.accounts.map(\.account.derivationPath)
        )

        for selected in fixture.accounts {
            let approvedAccount = WalletAccountDescriptor(
                walletID: selected.walletId,
                account: selected.account
            )
            guard case .unlocked(let unlockedCatalog, let unlocked) = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: approvedAccount)
            ) else {
                return XCTFail("Expected authenticated wallet catalog and signer")
            }
            defer { unlocked.invalidate() }
            XCTAssertEqual(unlockedCatalog.identity, catalog.identity)
            XCTAssertEqual(unlockedCatalog.orderedAccounts, catalog.orderedAccounts)
            XCTAssertEqual(unlocked.approvedAccount, approvedAccount)
            try await assertSigningAccessForTesting(unlocked, walletID: selected.walletId, account: selected.account, expectedSuccess: true)
            for other in fixture.accounts where other != selected {
                try await assertSigningAccessForTesting(unlocked, walletID: other.walletId, account: other.account, expectedSuccess: false)
            }
        }
    }

    func testReorderedCatalogBytesFailAuthenticatedUnlock() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = try orderedFixture()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        try vault.publish(
            source: fixture.source,
            integrityKey: integrityKey
        )
        var envelope = try readEnvelope(at: url)
        let reordered = WalletAccountCatalog(
            accounts: Array(fixture.source.catalog.accounts.reversed())
        )
        XCTAssertTrue(reordered.isValid)
        envelope.catalog = try reordered.canonicalData()
        envelope.accounts.reverse()
        try writeEnvelope(envelope, at: url)

        XCTAssertNotNil(vault.reviewCatalog())
        let unlocked = await vault.unlockSignerForTesting(reason: "Approve")
        XCTAssertNil(unlocked)
    }

    func testPublicationRejectsCatalogOrderThatDiffersFromWalletRecords() throws {
        let fixture = try orderedFixture()
        for order in [[1, 0, 2], [2, 0, 1]] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let catalog = WalletAccountCatalog(
                accounts: order.map { fixture.source.catalog.accounts[$0] }
            )
            let source = SafariApprovalSourceSnapshot(
                catalog: catalog,
                password: fixture.source.password,
                wallets: fixture.source.wallets
            )
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                canEvaluateAuthentication: { _, _ in true },
                authentication: { _, _, _ in true }
            )
            XCTAssertThrowsError(try vault.publish(
                source: source,
                integrityKey: integrityKey
            )) { error in
                XCTAssertEqual(error as? SafariApprovalVault.Error, .invalidCatalog)
            }
            XCTAssertTrue(keys.keys.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertNil(WalletSnapshotValidation.wallets(
                catalog: source.catalog,
                walletRecords: source.wallets.map {
                    (id: $0.walletID, data: $0.storedKeyJSON)
                }
            ))
        }
    }

    private func framedSource(_ source: SafariApprovalSourceSnapshot) throws -> Data {
        var data = Data("org.lil.wallet.safari-approval.source.v1".utf8)
        func appendCount(_ value: Int) {
            for shift in stride(from: 56, through: 0, by: -8) {
                data.append(UInt8(truncatingIfNeeded: UInt64(value) >> shift))
            }
        }
        func appendField(_ field: Data) {
            appendCount(field.count)
            data.append(field)
        }
        try appendField(source.catalog.canonicalData())
        appendField(source.password.testData)
        appendCount(source.wallets.count)
        for record in source.wallets {
            appendField(Data(record.walletID.utf8))
            appendField(record.storedKeyJSON)
        }
        return data
    }

    func testPublicationSizeMatchesLengthPrefixedSourceBytes() throws {
        let catalog = WalletAccountCatalog(accounts: [])
        let records = [SafariApprovalWalletRecord(walletID: "one/two", storedKeyJSON: Data([0xff, 0xff, 0xff]))]
        let inputs = (0...9).map { Data(repeating: 0xff, count: $0) } + [
            Data("ASCII password".utf8), Data("café🧑🏽‍🚀".utf8), Data(UInt8.min...UInt8.max),
        ]
        for password in inputs {
            var source = SafariApprovalSourceSnapshot(catalog: catalog, password: password, wallets: records)
            defer { source.resetSecrets() }
            let size = try SafariApprovalVault.publicationSize(source: source)
            let actual = try framedSource(source)
            XCTAssertEqual(size.sourceBytes, actual.count)
            XCTAssertEqual(source.password.testData, password)
        }
    }

    func testPublicationSourceLimitCountsFramingAndExactWalletBytes() throws {
        var source = SafariApprovalSourceSnapshot(
            catalog: WalletAccountCatalog(accounts: []), password: Data([0xff, 0]),
            wallets: [.init(walletID: "id/🐳", storedKeyJSON: Data())]
        )
        defer { source.resetSecrets() }
        let remaining = SafariApprovalVault.maximumEnvelopeBytes - (try framedSource(source).count)
        source.wallets[0].storedKeyJSON = Data(count: remaining)
        let size = try SafariApprovalVault.publicationSize(source: source)
        XCTAssertEqual(size.sourceBytes, SafariApprovalVault.maximumEnvelopeBytes)
        XCTAssertTrue(size.fitsCapacity)
        source.wallets[0].storedKeyJSON.append(0)
        XCTAssertFalse(try SafariApprovalVault.publicationSize(source: source).fitsCapacity)
        source.password.invalidate()
        XCTAssertThrowsError(try SafariApprovalVault.publicationSize(source: source))
    }

    func testPublicationSizeBoundsEncryptedFieldsWithoutChangingSource() throws {
        var source = try accountCountFixture(3)
        defer { source.resetSecrets() }
        let originalRecords = source.wallets
        let originalPassword = try source.password.withUnsafeBytes { Data($0) }
        let size = try SafariApprovalVault.publicationSize(source: source)
        XCTAssertTrue(size.fitsCapacity)
        XCTAssertEqual(source.wallets, originalRecords)
        XCTAssertEqual(try source.password.withUnsafeBytes { Data($0) }, originalPassword)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let publication = try vault.publish(source: source, integrityKey: integrityKey)
        let frame = try framedSource(source)
        let expected = HMAC<SHA256>.authenticationCode(for: frame, using: SymmetricKey(data: integrityKey))
        XCTAssertEqual(publication.sourceMAC, Data(expected))
        XCTAssertEqual(size.sourceBytes, frame.count)
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, size.envelopeBytes)

        var envelope = try readEnvelope(at: url)
        for index in envelope.accounts.indices {
            envelope.accounts[index].nonce = Data(repeating: .max, count: 12)
            envelope.accounts[index].ciphertext = Data(repeating: .max, count: 32)
            envelope.accounts[index].tag = Data(repeating: .max, count: 16)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(envelope).count, size.envelopeBytes)
    }

    func testPublicationCapacityIncludesAggregateEncryptedAccountOverhead() throws {
        var original = try fixture().source
        defer { original.resetSecrets() }
        let address = try XCTUnwrap(original.catalog.accounts.first?.normalizedAddress)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(original.wallets.first?.storedKeyJSON)) as? [String: Any])
        var accounts = [WalletAccountDescriptor]()
        let records = try ["a", "b"].map { prefix in
            let walletID = String(repeating: prefix, count: 256)
            let descriptors = (0..<5_000).map {
                WalletAccountDescriptor(walletID: walletID, coin: .ethereum, normalizedAddress: address,
                                        derivationPath: "m/44'/60'/0'/0/\($0)")
            }
            accounts.append(contentsOf: descriptors)
            var wallet = object
            wallet["activeAccounts"] = descriptors.map {
                ["address": $0.normalizedAddress, "coin": $0.coin.rawValue, "derivationPath": $0.derivationPath] as [String: Any]
            }
            return SafariApprovalWalletRecord(walletID: walletID, storedKeyJSON: try JSONSerialization.data(withJSONObject: wallet))
        }
        let source = SafariApprovalSourceSnapshot(catalog: WalletAccountCatalog(accounts: accounts), password: original.password, wallets: records)
        let size = try SafariApprovalVault.publicationSize(source: source)
        XCTAssertTrue(source.catalog.isValid)
        XCTAssertLessThan(try source.catalog.canonicalData().count, SafariApprovalVault.maximumEnvelopeBytes)
        XCTAssertLessThan(size.sourceBytes, SafariApprovalVault.maximumEnvelopeBytes)
        XCTAssertGreaterThan(size.envelopeBytes, SafariApprovalVault.maximumEnvelopeBytes)
        for record in records {
            let single = SafariApprovalSourceSnapshot(
                catalog: WalletAccountCatalog(accounts: accounts.filter { $0.walletID == record.walletID }),
                password: original.password, wallets: [record]
            )
            XCTAssertTrue(try SafariApprovalVault.publicationSize(source: single).fitsCapacity)
        }
        let keys = MemoryApprovalKeyStore()
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, randomKey: {
            XCTFail("Oversized envelopes must be rejected before encrypted account keys are created")
            throw SafariApprovalVault.Error.invalidKey
        })
        XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey)) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .payloadTooLarge)
        }
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testEnvelopeCapFailsClosedBeforeKeyPublication() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 1, count: 32)) }
        )
        let source = LockedTestValue(try fixture().source)
        source.value.password = SecretBytes(copying: Data(
            repeating: 1,
            count: SafariApprovalVault.maximumEnvelopeBytes
        ))

        XCTAssertThrowsError(try vault.publish(
            source: source.value,
            integrityKey: integrityKey
        )) { error in
            XCTAssertEqual(error as? SafariApprovalVault.Error, .payloadTooLarge)
        }
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testEnvelopeReadRejectsSymbolicLink() throws {
        let targetURL = temporaryURL()
        let linkURL = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: linkURL)
            try? FileManager.default.removeItem(at: targetURL)
            try? FileManager.default.removeItem(
                at: targetURL.appendingPathExtension("coordination-lock")
            )
        }
        let keys = MemoryApprovalKeyStore()
        let publisher = SafariApprovalVault(
            fileURL: targetURL,
            keyStore: keys,
            randomKey: { SecretBytes(copying: Data(repeating: 22, count: 32)) }
        )
        try publisher.publish(
            source: fixture().source,
            integrityKey: integrityKey
        )
        try FileManager.default.createSymbolicLink(
            at: linkURL,
            withDestinationURL: targetURL
        )
        let reader = SafariApprovalVault(
            fileURL: linkURL,
            keyStore: keys
        )

        XCTAssertNil(reader.reviewCatalog())
    }

    func testEnvelopeReadRejectsOversizedSparseRegularFile() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.createFile(
            atPath: url.path,
            contents: nil
        ))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(
            atOffset: UInt64(SafariApprovalVault.maximumEnvelopeBytes + 1)
        )
        try handle.close()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore()
        )

        XCTAssertNil(vault.reviewCatalog())
    }

    func testKeychainQueriesUseProtectedApprovalGroupAndExactContext() throws {
        let generation = UUID()
        let identity = SafariApprovalKeyIdentity(
            generation: generation, account: try XCTUnwrap(fixture().source.catalog.accounts.first)
        )
        let context = LAContext()
        let query = try SafariApprovalKeychainStore.loadQuery(
            identity: identity,
            context: context
        )

        XCTAssertEqual(
            query[kSecAttrAccessGroup as String] as? String,
            "8DXC3N7E7P.org.lil.wallet.safari-approval"
        )
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(
            query[kSecAttrAccount as String] as? String,
            try identity.keychainAccount()
        )
        XCTAssertTrue(
            query[kSecUseAuthenticationContext as String] as AnyObject === context
        )
        XCTAssertEqual(
            SafariApprovalKeychainStore.accessibility,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        )
        XCTAssertEqual(
            SafariApprovalKeychainStore.accessControlFlags,
            .userPresence
        )

        let integrityStoreQuery =
            SafariApprovalIntegrityKeychainStore.storeQuery(integrityKey)
        XCTAssertEqual(
            integrityStoreQuery[kSecAttrAccessGroup as String] as? String,
            "8DXC3N7E7P.org.lil.keychain"
        )
        XCTAssertEqual(
            integrityStoreQuery[kSecAttrService as String] as? String,
            "org.lil.wallet.safari-approval-integrity.v1"
        )
        XCTAssertEqual(
            integrityStoreQuery[kSecAttrAccount as String] as? String,
            "source-snapshot-hmac"
        )
        XCTAssertEqual(
            integrityStoreQuery[kSecUseDataProtectionKeychain as String] as? Bool,
            true
        )
        XCTAssertEqual(
            integrityStoreQuery[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        XCTAssertEqual(
            integrityStoreQuery[kSecValueData as String] as? Data,
            integrityKey
        )
        XCTAssertNil(
            integrityStoreQuery[kSecAttrAccessControl as String]
        )
        XCTAssertEqual(
            Set(SafariApprovalIntegrityKeychainStore.loadQuery.keys),
            Set(SafariApprovalIntegrityKeychainStore.baseQuery.keys).union([
                kSecReturnData as String,
                kSecMatchLimit as String,
            ])
        )
    }

    func testKeyAvailabilityMapsProductionStatusesWithoutAuthentication() throws {
        let generation = UUID()
        let identity = SafariApprovalKeyIdentity(
            generation: generation, account: try XCTUnwrap(fixture().source.catalog.accounts.first)
        )
        let selector = try identity.keychainAccount()
        let outcomes: [(OSStatus, SafariApprovalKeyAvailability)] = [
            (errSecSuccess, .present),
            (errSecInteractionNotAllowed, .authenticationRequired),
            (errSecItemNotFound, .missing),
            (errSecMissingEntitlement, .unavailable(errSecMissingEntitlement)),
            (errSecAuthFailed, .unavailable(errSecAuthFailed)),
        ]
        for (status, expected) in outcomes {
            let queryCount = LockedTestValue(0)
            let store = SafariApprovalKeychainStore(
                add: { _, _ in
                    XCTFail("Availability must not add a key")
                    return errSecParam
                },
                copyMatching: { query, _ in
                    queryCount.withValue { $0 += 1 }
                    let query = query as NSDictionary
                    XCTAssertEqual(
                        query[kSecAttrAccount] as? String,
                        selector
                    )
                    XCTAssertEqual(
                        query[kSecAttrService] as? String,
                        SafariApprovalKeychainStore.service
                    )
                    XCTAssertEqual(
                        query[kSecAttrAccessGroup] as? String,
                        SafariApprovalKeychainStore.accessGroup
                    )
                    XCTAssertEqual(
                        query[kSecUseDataProtectionKeychain] as? Bool,
                        true
                    )
                    XCTAssertEqual(query[kSecReturnAttributes] as? Bool, true)
                    XCTAssertEqual(
                        query[kSecMatchLimit] as? String,
                        kSecMatchLimitOne as String
                    )
                    XCTAssertNil(query[kSecReturnData])
                    XCTAssertNil(query[kSecValueData])
                    let context = query[kSecUseAuthenticationContext] as? LAContext
                    XCTAssertEqual(context?.interactionNotAllowed, true)
                    return status
                },
                delete: { _ in
                    XCTFail("Availability must not delete a key")
                    return errSecParam
                }
            )

            XCTAssertEqual(store.availability(identities: [identity]), [identity: expected])
            XCTAssertEqual(queryCount.value, 1)
        }
    }

    func testAccountKeySelectorsBindTheExactDescriptorAndGeneration() throws {
        let generation = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let descriptor = WalletAccountDescriptor(
            walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x0000000000000000000000000000000000000042",
            derivationPath: "m/44'/60'/0'/0/0"
        )
        let identity = SafariApprovalKeyIdentity(generation: generation, account: descriptor)
        let selector = try identity.keychainAccount()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(descriptor))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(selector, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee:" + digest)
        let decoded = try JSONDecoder().decode(
            WalletAccountDescriptor.self, from: JSONEncoder().encode(descriptor)
        )
        XCTAssertEqual(try SafariApprovalKeyIdentity(generation: generation, account: decoded).keychainAccount(), selector)

        let variants = [
            WalletAccountDescriptor(
                walletID: "other-wallet", coin: descriptor.coin,
                normalizedAddress: descriptor.normalizedAddress, derivationPath: descriptor.derivationPath
            ),
            WalletAccountDescriptor(
                walletID: descriptor.walletID, coin: .solana,
                normalizedAddress: descriptor.normalizedAddress, derivationPath: descriptor.derivationPath
            ),
            WalletAccountDescriptor(
                walletID: descriptor.walletID, coin: descriptor.coin,
                normalizedAddress: "0x0000000000000000000000000000000000000043",
                derivationPath: descriptor.derivationPath
            ),
            WalletAccountDescriptor(
                walletID: descriptor.walletID, coin: descriptor.coin,
                normalizedAddress: descriptor.normalizedAddress, derivationPath: "m/44'/60'/0'/0/1"
            )
        ]
        var selectors = Set([selector])
        for variant in variants {
            selectors.insert(try SafariApprovalKeyIdentity(generation: generation, account: variant).keychainAccount())
        }
        selectors.insert(try SafariApprovalKeyIdentity(generation: UUID(), account: descriptor).keychainAccount())
        XCTAssertEqual(selectors.count, variants.count + 2)
    }

    func testBulkKeyInventoryMatchesAccountSelectorsWithoutReadingSecrets() throws {
        let generation = UUID()
        let identities = try accountCountFixture(3).catalog.accounts.map {
            SafariApprovalKeyIdentity(generation: generation, account: $0)
        }
        let selectors = try identities.map { try $0.keychainAccount() }
        let foreignSelector = try SafariApprovalKeyIdentity(
            generation: UUID(), account: identities[1].account
        ).keychainAccount()
        let queries = LockedTestValue(0)
        let store = SafariApprovalKeychainStore(copyMatching: { query, result in
            queries.withValue { $0 += 1 }
            let query = query as NSDictionary
            XCTAssertNil(query[kSecAttrAccount])
            XCTAssertEqual(query[kSecMatchLimit] as? String, kSecMatchLimitAll as String)
            XCTAssertEqual(query[kSecClass] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(query[kSecAttrService] as? String, SafariApprovalKeychainStore.service)
            XCTAssertEqual(query[kSecAttrAccessGroup] as? String, SafariApprovalKeychainStore.accessGroup)
            XCTAssertEqual(query[kSecUseDataProtectionKeychain] as? Bool, true)
            XCTAssertEqual(query[kSecReturnAttributes] as? Bool, true)
            XCTAssertNil(query[kSecReturnData])
            XCTAssertNil(query[kSecValueData])
            XCTAssertEqual((query[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed, true)
            result?.pointee = [selectors[2], foreignSelector, selectors[0]].map {
                [kSecAttrAccount as String: $0]
            } as CFArray
            return errSecSuccess
        })

        XCTAssertEqual(store.availability(identities: identities), [
            identities[0]: .present, identities[1]: .missing, identities[2]: .present
        ])
        XCTAssertEqual(queries.value, 1)
    }

    func testBulkAuthenticationRequiredFallsBackToExactMetadataQueries() throws {
        let generation = UUID()
        let identities = try accountCountFixture(4).catalog.accounts.map {
            SafariApprovalKeyIdentity(generation: generation, account: $0)
        }
        let selectors = try identities.map { try $0.keychainAccount() }
        let statuses = Dictionary(uniqueKeysWithValues: zip(selectors, [
            errSecSuccess, errSecInteractionNotAllowed, errSecItemNotFound, errSecAuthFailed
        ]))
        let queriedAccounts = LockedTestValue([String]())
        let bulkQueries = LockedTestValue(0)
        let inventoryContext = LockedTestValue<ObjectIdentifier?>(nil)
        let store = SafariApprovalKeychainStore(copyMatching: { query, _ in
            let query = query as NSDictionary
            XCTAssertEqual(query[kSecReturnAttributes] as? Bool, true)
            XCTAssertNil(query[kSecReturnData])
            XCTAssertNil(query[kSecValueData])
            let context = query[kSecUseAuthenticationContext] as? LAContext
            XCTAssertEqual(context?.interactionNotAllowed, true)
            if query[kSecMatchLimit] as? String == kSecMatchLimitAll as String {
                bulkQueries.withValue { $0 += 1 }
                XCTAssertNil(query[kSecAttrAccount])
                inventoryContext.value = context.map(ObjectIdentifier.init)
                return errSecInteractionNotAllowed
            }
            XCTAssertEqual(context.map(ObjectIdentifier.init), inventoryContext.value)
            XCTAssertEqual(query[kSecMatchLimit] as? String, kSecMatchLimitOne as String)
            guard let account = query[kSecAttrAccount] as? String,
                  let status = statuses[account] else {
                XCTFail("Fallback must query only the requested account identities")
                return errSecParam
            }
            queriedAccounts.withValue { $0.append(account) }
            return status
        })

        XCTAssertEqual(store.availability(identities: identities), [
            identities[0]: .present,
            identities[1]: .authenticationRequired,
            identities[2]: .missing,
            identities[3]: .unavailable(errSecAuthFailed)
        ])
        XCTAssertEqual(bulkQueries.value, 1)
        XCTAssertEqual(queriedAccounts.value, selectors)
    }

    func testMalformedBulkKeyMetadataFailsClosed() throws {
        let generation = UUID()
        let identities = try accountCountFixture(2).catalog.accounts.map {
            SafariApprovalKeyIdentity(generation: generation, account: $0)
        }
        let selector = try identities[0].keychainAccount()
        let malformedResults: [@Sendable () -> CFTypeRef?] = [
            { nil },
            { Data([0x01]) as CFData },
            { [kSecAttrAccount as String: selector] as CFDictionary },
            { [["unexpected": selector]] as CFArray },
            { [[kSecAttrAccount as String: 1]] as CFArray },
            { [[kSecAttrAccount as String: selector], [:]] as CFArray }
        ]
        for makeAttributes in malformedResults {
            let queries = LockedTestValue(0)
            let store = SafariApprovalKeychainStore(copyMatching: { query, result in
                queries.withValue { $0 += 1 }
                let query = query as NSDictionary
                XCTAssertEqual(query[kSecMatchLimit] as? String, kSecMatchLimitAll as String)
                XCTAssertNil(query[kSecReturnData])
                result?.pointee = makeAttributes()
                return errSecSuccess
            })
            XCTAssertEqual(store.availability(identities: identities), [
                identities[0]: .unavailable(errSecDecode), identities[1]: .unavailable(errSecDecode)
            ])
            XCTAssertEqual(queries.value, 1)
        }
    }

    func testEmptyKeyInventoryDoesNotQueryKeychain() {
        let store = SafariApprovalKeychainStore(copyMatching: { _, _ in
            XCTFail("An empty account catalog needs no Keychain query")
            return errSecParam
        })
        XCTAssertTrue(store.availability(identities: []).isEmpty)
    }

    func testAccountKeyPublicationAndCatalogReadCostsWithMockedKeychain() throws {
        for accountCount in [1, 100] {
            let source = try accountCountFixture(accountCount)
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keychain = ProtectedApprovalKeychainFixture()
            keychain.availabilityStatus = errSecSuccess
            let vault = SafariApprovalVault(fileURL: url, keyStore: keychain.store)
            let start = ContinuousClock.now
            try vault.publish(source: source, integrityKey: integrityKey)
            let publicationDuration = start.duration(to: .now)
            XCTAssertEqual(keychain.events.filter { $0 == "add" }.count, accountCount)
            XCTAssertEqual(keychain.keys.count, accountCount)
            XCTAssertEqual(keychain.availabilityReads, 1)

            var catalogDurations = [Duration]()
            for _ in 0..<5 {
                let readsBefore = keychain.availabilityReads
                let start = ContinuousClock.now
                let catalog = try XCTUnwrap(vault.reviewCatalog())
                catalogDurations.append(start.duration(to: .now))
                XCTAssertEqual(catalog.orderedAccounts.count, accountCount)
                XCTAssertEqual(keychain.availabilityReads - readsBefore, 1)
            }
            XCTAssertEqual(keychain.protectedKeyReads, 0)
            print("Safari approval mocked Keychain: accounts=\(accountCount), publication=\(publicationDuration), catalog reads=\(catalogDurations)")
        }
    }

    func testKeyDeletionIsScopedAndDoesNotEnumerateProtectedItems() throws {
        for status in [errSecSuccess, errSecItemNotFound, errSecIO] {
            let deletionCount = LockedTestValue(0)
            let store = SafariApprovalKeychainStore(
                copyMatching: { _, _ in
                    XCTFail("Deletion must not read protected items")
                    return errSecInteractionNotAllowed
                },
                delete: { query in
                    deletionCount.withValue { $0 += 1 }
                    let query = query as NSDictionary
                    XCTAssertEqual(
                        query[kSecClass] as? String,
                        kSecClassGenericPassword as String
                    )
                    XCTAssertEqual(
                        query[kSecAttrAccessGroup] as? String,
                        SafariApprovalKeychainStore.accessGroup
                    )
                    XCTAssertEqual(
                        query[kSecAttrService] as? String,
                        SafariApprovalKeychainStore.service
                    )
                    XCTAssertEqual(
                        query[kSecUseDataProtectionKeychain] as? Bool,
                        true
                    )
                    XCTAssertNil(query[kSecAttrAccount])
                    XCTAssertNil(query[kSecReturnAttributes])
                    XCTAssertNil(query[kSecReturnData])
                    return status
                }
            )
            if status == errSecIO {
                XCTAssertThrowsError(try store.removeAll()) { error in
                    XCTAssertEqual(
                        error as? SafariApprovalVault.Error,
                        .keychainFailure(errSecIO)
                    )
                }
            } else {
                XCTAssertNoThrow(try store.removeAll())
            }
            XCTAssertEqual(deletionCount.value, 1)
        }
    }

#if os(iOS) || os(visionOS)
    func testProtectedKeychainPublicationSurvivesRepeatedForegroundReconciliation()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = ProtectedApprovalKeychainFixture()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keychain.store,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )

        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()

        let first = try XCTUnwrap(vault.reviewCatalog())
        let envelope = try Data(contentsOf: url)
        let metadata = try XCTUnwrap(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ))
        let events = keychain.events
        XCTAssertEqual(keychain.keys.count, 1)
        XCTAssertEqual(events.filter { $0 == "add" }.count, 1)

        for _ in 0..<3 {
            await host.reconcile()
            await host.waitForReconciliation()
            XCTAssertEqual(vault.reviewCatalog()?.identity, first.identity)
        }

        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertEqual(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ), metadata)
        XCTAssertEqual(keychain.events, events)
        XCTAssertEqual(keychain.protectedKeyReads, 0)
        XCTAssertGreaterThan(keychain.availabilityReads, 0)

        let unlockedValue = await vault.unlockSignerForTesting(reason: "Approve")
        let unlocked = try XCTUnwrap(unlockedValue)
        let unlockedSessionValue = try await assertSigningAccessForTesting(unlocked, walletID: "wallet", account: try fixture().account, expectedSuccess: true)
        let unlockedSession = try XCTUnwrap(unlockedSessionValue)
        let leaseValue = await unlockedSession.takeCommit()
        let lease = try walletCommitLeaseForTesting(leaseValue)
        lease.release()
        XCTAssertEqual(keychain.protectedKeyReads, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    func testHostPreservesKnownPublicationDuringUnexpectedAvailabilityFailure() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = ProtectedApprovalKeychainFixture()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keychain.store)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        let metadata = try XCTUnwrap(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ))
        let events = keychain.events
        keychain.availabilityStatus = errSecMissingEntitlement

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertEqual(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ), metadata)
        XCTAssertEqual(keychain.events, events)
        XCTAssertEqual(keychain.keys.count, 1)

        keychain.availabilityStatus = errSecInteractionNotAllowed
        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(vault.reviewCatalog()?.identity, first)
        XCTAssertEqual(keychain.events, events)
    }
#endif

#if os(iOS) || os(visionOS)
    func testHostRepairsPublicationWhenOneAccountKeyIsMissing() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = ProtectedApprovalKeychainFixture()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keychain.store)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try accountCountFixture(3)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let missingIdentity = SafariApprovalKeyIdentity(
            generation: try XCTUnwrap(first.generation), account: source.catalog.accounts[1]
        )
        keychain.keys.removeValue(forKey: try missingIdentity.keychainAccount())
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.count, 2)

        await host.reconcile()
        await host.waitForReconciliation()

        let repaired = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(repaired.generation, first.generation)
        XCTAssertEqual(repaired.catalogData, first.catalogData)
        XCTAssertEqual(keychain.keys.count, 3)
        XCTAssertEqual(keychain.events.filter { $0 == "add" }.count, 6)
        XCTAssertEqual(keychain.protectedKeyReads, 0)
    }
#endif

#if os(iOS) || os(visionOS)
    func testUnknownAccountKeyAvailabilityPreservesPublicationBeforeMissingKeyRepair() async throws {
        let source = try accountCountFixture(3)
        for missingIndex in [0, 1] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let queue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.partialAvailability")
            let host = SafariApprovalVaultHost(
                vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                waitToReconcile: { await queue.wait() }, sourceSnapshot: { source.copyForTesting() }
            )
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let original = try XCTUnwrap(vault.reviewCatalog())
            let generation = try XCTUnwrap(original.identity.generation)
            let identities = source.catalog.accounts.map { SafariApprovalKeyIdentity(generation: generation, account: $0) }
            let envelope = try Data(contentsOf: url)
            let metadata = defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1")
            keys.removeKey(identity: identities[missingIndex])
            keys.availabilityOverrides[identities[1 - missingIndex]] = .unavailable(errSecIO)
            let remainingKeys = keys.keys

            await host.reconcile()
            await host.waitForReconciliation()

            XCTAssertEqual(try Data(contentsOf: url), envelope)
            XCTAssertEqual(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"), metadata)
            XCTAssertEqual(keys.keys, remainingKeys)
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
            XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, [source.catalog.accounts[2].specificAccount])
            XCTAssertTrue(keys.loadedIdentities.isEmpty)

            keys.availabilityOverrides.removeAll()
            await host.reconcile()
            await host.waitForReconciliation()

            XCTAssertNotEqual(vault.reviewCatalog()?.identity.generation, generation)
            XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, original.orderedAccounts)
            XCTAssertEqual(keys.keys.count, 3)
        }
    }
#endif

    func testCompleteKeySetIsInstalledBeforeEnvelopePublication() throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let events = LockedTestValue([String]())
        keys.onRemove = { events.withValue { $0.append("delete") } }
        keys.onStore = { _ in
            events.withValue { $0.append("store") }
            XCTAssertEqual(try? Data(contentsOf: url), Data())
        }
        let vault = SafariApprovalVault(
            fileURL: url, keyStore: keys,
            fileIO: .init(replace: { data, destination in
                events.withValue { $0.append(data.isEmpty ? "tombstone" : "envelope") }
                if !data.isEmpty {
                    XCTAssertEqual(keys.keys.count, 3)
                    XCTAssertEqual(keys.availabilityRequests.last?.count, 3)
                }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        try vault.publish(source: source, integrityKey: integrityKey)
        XCTAssertEqual(events.value, ["tombstone", "delete", "store", "store", "store", "envelope"])
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.count, 3)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
    }

    func testDurablePublicationAndRevocationSurviveCrash() throws {
        let source = try fixture().source
        for removesKeys in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
            let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
            let keys = MemoryApprovalKeyStore()
            keys.onStore = { _ in XCTAssertEqual(disk.durablePublished, Data()) }
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: durableFileIO(disk, at: url))
            let publication = try vault.publish(source: source, integrityKey: integrityKey)
            let envelope = try XCTUnwrap(disk.published)
            XCTAssertEqual(disk.durablePublished, envelope)
            disk.crash()
            XCTAssertEqual(vault.reviewCatalog()?.identity.generation, publication.generation)

            if removesKeys { try vault.clear() }
            else { try vault.markUnavailable() }

            disk.crash()
            XCTAssertEqual(disk.published, Data())
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertEqual(keys.keys.count, removesKeys ? 0 : source.catalog.accounts.count)
            XCTAssertEqual(vault.publicationStatus(
                source: source, expectedGeneration: publication.generation,
                expectedEnvelopeDigest: publication.envelopeDigest, expectedSourceMAC: publication.sourceMAC,
                integrityKey: integrityKey
            ), .stale)
            XCTAssertTrue(disk.openDescriptors.isEmpty)
            XCTAssertFalse(disk.hasTemporaryEntry)
        }
    }

    func testTombstoneBarrierFailuresStopPublicationBeforeKeyChanges() throws {
        let source = try fixture().source
        for stage in ["openDirectory", "entryMetadata", "create", "metadata", "full:1", "rename", "sync", "full:2"] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
            let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: durableFileIO(disk, at: url))
            let publication = try vault.publish(source: source, integrityKey: integrityKey)
            let envelope = disk.published
            let identities = Set(keys.keys.keys)
            disk.resetEvents()
            keys.onRemove = { disk.recordEvent("delete keys") }
            keys.onStore = { _ in disk.recordEvent("store key") }
            let event = ["openDirectory", "sync"].contains(stage)
                ? "\(stage):\(url.deletingLastPathComponent().standardizedFileURL.path)" : stage
            disk.failures[event] = [.EIO]

            XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey), stage) {
                XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable, stage)
            }
            XCTAssertFalse(disk.events.contains("delete keys"), stage)
            XCTAssertFalse(disk.events.contains("store key"), stage)
            XCTAssertEqual(Set(keys.keys.keys), identities, stage)
            XCTAssertTrue(disk.openDescriptors.isEmpty, stage)
            XCTAssertFalse(disk.hasTemporaryEntry, stage)
            disk.crash()
            XCTAssertEqual(disk.published, envelope, stage)
            XCTAssertEqual(vault.reviewCatalog()?.identity.generation, publication.generation, stage)
        }
    }

    func testEnvelopeBarrierFailuresDoNotPublishOrRetainKeys() throws {
        let source = try fixture().source
        for stage in ["openDirectory", "entryMetadata", "create", "metadata", "write:1", "full:1", "rename", "sync", "full:2"] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
            let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
            let keys = MemoryApprovalKeyStore()
            var fileIO = durableFileIO(disk, at: url)
            let replace = fileIO.replace
            fileIO.replace = { data, destination in
                if !data.isEmpty {
                    disk.resetEvents()
                    let event = ["openDirectory", "sync"].contains(stage)
                        ? "\(stage):\(destination.deletingLastPathComponent().standardizedFileURL.path)" : stage
                    disk.failures[event] = [.EIO]
                }
                try replace(data, destination)
            }
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)

            XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey), stage) {
                XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable, stage)
            }
            XCTAssertTrue(keys.keys.isEmpty, stage)
            XCTAssertNil(vault.reviewCatalog(), stage)
            XCTAssertTrue(disk.openDescriptors.isEmpty, stage)
            XCTAssertFalse(disk.hasTemporaryEntry, stage)
            disk.crash()
            XCTAssertEqual(disk.published, Data(), stage)
            XCTAssertNil(vault.reviewCatalog(), stage)
        }
    }

    func testUncertainEnvelopeAndFailedCleanupKeepDurableTombstone() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let deletes = LockedTestValue(0)
        keys.onRemove = { [weak keys] in
            if deletes.withValue({ $0 += 1; return $0 }) == 2 {
                keys?.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
            }
        }
        let attemptedEnvelope = LockedTestValue(false)
        var fileIO = durableFileIO(disk, at: url)
        let replace = fileIO.replace
        let readDurableSnapshot = fileIO.readDurableSnapshot
        fileIO.readDurableSnapshot = { url, maximumBytes in
            disk.resetEvents()
            disk.failures["full:1"] = [.EIO]
            return readDurableSnapshot(url, maximumBytes)
        }
        fileIO.replace = { data, destination in
            if data.isEmpty, attemptedEnvelope.value { throw POSIXError(.EIO) }
            if !data.isEmpty {
                attemptedEnvelope.value = true
                disk.resetEvents()
                disk.failures["full:2"] = [.EIO]
            }
            try replace(data, destination)
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let fixture = try fixture()
        XCTAssertThrowsError(try vault.publish(source: fixture.source, integrityKey: integrityKey)) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertEqual(deletes.value, 2)
        XCTAssertFalse(try XCTUnwrap(disk.published).isEmpty)
        XCTAssertFalse(keys.keys.isEmpty)
        XCTAssertEqual(disk.durablePublished, Data())
        let freshReader = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let scope = walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: fixture.account))
        for reader in [vault, freshReader] {
            XCTAssertNil(reader.reviewCatalog())
            XCTAssertNil(reader.approvalCatalog())
            guard case .unavailable = await reader.unlockResult(reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: scope) else {
                return XCTFail("Uncertain publication must be unavailable before a crash")
            }
        }
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        disk.crash()
        XCTAssertEqual(disk.published, Data())
        XCTAssertNil(vault.reviewCatalog())
    }

    func testExpiredFailedPublicationRequiresDurableReaderRecovery() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: { _ in {} }))
        var operations = disk.operations
        let fullSync = operations.fullSync
        let flushes = LockedTestValue(0)
        operations.fullSync = { descriptor in
            if flushes.withValue({ $0 += 1; return $0 }) == 4 {
                activity.finish()
                throw POSIXError(.EIO)
            }
            try fullSync(descriptor)
        }
        let persistence = DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent(), operations: operations)
        let rejectReadSynchronization = LockedTestValue(true)
        var fileIO = durableFileIO(disk, at: url)
        let readDurableSnapshot = fileIO.readDurableSnapshot
        fileIO.replace = { try persistence.replace($0, at: $1) }
        fileIO.readDurableSnapshot = { url, maximumBytes in
            if rejectReadSynchronization.value {
                disk.resetEvents()
                disk.failures["full:1"] = [.EIO]
            }
            return readDurableSnapshot(url, maximumBytes)
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))
        let fixture = try fixture()

        XCTAssertThrowsError(try vault.publish(source: fixture.source, integrityKey: integrityKey,
            coordinationLease: lease, activity: activity)) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable)
        }
        let envelope = try XCTUnwrap(disk.published)
        XCTAssertFalse(envelope.isEmpty)
        XCTAssertFalse(keys.keys.isEmpty)
        XCTAssertEqual(disk.durablePublished, Data())

        let reader = SafariApprovalVault(fileURL: url, keyStore: keys,
            canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true }, fileIO: fileIO)
        let scope = walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: fixture.account))
        XCTAssertNil(reader.reviewCatalog())
        guard case .unavailable = await reader.unlockResult(reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: scope) else {
            return XCTFail("Expired reconciliation must not expose an uncertain publication")
        }
        XCTAssertTrue(keys.loadedIdentities.isEmpty)

        rejectReadSynchronization.value = false
        XCTAssertNotNil(reader.reviewCatalog())
        XCTAssertEqual(disk.durablePublished, envelope)
        guard case .unlocked(_, let preparation) = await reader.unlockResult(reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel], scope: scope) else {
            return XCTFail("A later successful durability barrier should permit recovery")
        }
        preparation.invalidate()
        disk.crash()
        XCTAssertEqual(disk.published, envelope)
        XCTAssertNotNil(reader.reviewCatalog())
    }

    func testReaderDurabilityFailureRetiresUnlockedSigningAndBlocksCommit() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let rejectReadSynchronization = LockedTestValue(false)
        var fileIO = durableFileIO(disk, at: url)
        let readDurableSnapshot = fileIO.readDurableSnapshot
        fileIO.readDurableSnapshot = { url, maximumBytes in
            if rejectReadSynchronization.value {
                disk.resetEvents()
                disk.failures["full:1"] = [.EIO]
            }
            return readDurableSnapshot(url, maximumBytes)
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys,
            canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true }, fileIO: fileIO)
        try vault.publish(source: fixture().source, integrityKey: integrityKey)
        let unlocked = await vault.unlockSignerForTesting(reason: "Validate")
        let preparation = try XCTUnwrap(unlocked)
        defer { preparation.invalidate() }
        let commitUnlocked = await vault.unlockSignerForTesting(reason: "Commit")
        let commitPreparation = try XCTUnwrap(commitUnlocked)
        let session = try await boundWalletSigningSessionForTesting(commitPreparation)
        defer { session.invalidate() }

        rejectReadSynchronization.value = true

        XCTAssertFalse(preparation.validateCurrent())
        let commit = await session.takeCommit()
        assertWalletCommitUnavailableForTesting(commit)
        let lease = try XCTUnwrap(vault.tryAcquireCoordinationLease())
        lease.release()
    }

    func testTombstoneRequiresExactReadableSnapshotBeforeKeyDeletion() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let fileIO = durableFileIO(disk, at: url)
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let source = try fixture().source
        try vault.publish(source: source, integrityKey: integrityKey)
        let identities = Set(keys.keys.keys)
        var unavailableIO = fileIO
        unavailableIO.readSnapshot = { _, _ in .unavailable }
        let unavailable = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: unavailableIO)
        XCTAssertThrowsError(try unavailable.clear()) {
            XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertEqual(Set(keys.keys.keys), identities)
        XCTAssertEqual(disk.durablePublished, Data())
        XCTAssertNil(vault.reviewCatalog())
    }

    func testExpirationDuringFinalBarrierRetainsCoordinationUntilDurable() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: { _ in {} }))
        let competingVault = SafariApprovalVault(fileURL: url, keyStore: keys)
        var operations = disk.operations
        let fullSync = operations.fullSync
        let flushes = LockedTestValue(0)
        operations.fullSync = { descriptor in
            if flushes.withValue({ $0 += 1; return $0 }) == 4 {
                activity.finish()
                let unexpectedLease = try competingVault.tryAcquireCoordinationLease()
                XCTAssertNil(unexpectedLease)
                unexpectedLease?.release()
            }
            try fullSync(descriptor)
        }
        let persistence = DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent(), operations: operations)
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: .init(
            replace: { try persistence.replace($0, at: $1) },
            readSnapshot: { disk.readSnapshot(at: $0, maximumBytes: $1) },
            readDurableSnapshot: { destination, maximumBytes in
                DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent(), operations: disk.operations)
                    .readDurableSnapshot(at: destination, maximumBytes: maximumBytes)
            }
        ))
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))
        let publication = try vault.publish(
            source: fixture().source, integrityKey: integrityKey,
            coordinationLease: lease, activity: activity
        )
        let nextLease = try XCTUnwrap(competingVault.tryAcquireCoordinationLease())
        nextLease.release()
        disk.crash()
        XCTAssertEqual(vault.reviewCatalog()?.identity.generation, publication.generation)
        XCTAssertEqual(flushes.value, 4)
    }

#if os(iOS) || os(visionOS)
    func testUncertainTombstoneBarrierAbortsSourceMutationWithoutAdvancingMetadata() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let rejectTombstone = LockedTestValue(false)
        var fileIO = durableFileIO(disk, at: url)
        let replace = fileIO.replace
        fileIO.replace = { data, destination in
            if data.isEmpty, rejectTombstone.value {
                disk.resetEvents()
                disk.failures["full:2"] = [.EIO]
            }
            try replace(data, destination)
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "testUncertainTombstoneBarrierAbortsSourceMutation")
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: defaults,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let publication = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try XCTUnwrap(disk.durablePublished)
        let metadata = try XCTUnwrap(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))
        let identities = Set(keys.keys.keys)
        reconciliationQueue.suspend()
        defer { reconciliationQueue.resume() }
        rejectTombstone.value = true
        let didMutate = LockedTestValue(false)

        do {
            try await host.performSourceMutation(preparing: {}) { _ in didMutate.value = true }
            XCTFail("Source mutation must wait for a durable tombstone")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertFalse(didMutate.value)
        XCTAssertEqual(Set(keys.keys.keys), identities)
        XCTAssertEqual(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"), metadata)
        XCTAssertEqual(disk.published, Data())
        XCTAssertEqual(disk.durablePublished, envelope)
        disk.crash()
        rejectTombstone.value = false
        reconciliationQueue.resume()
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, publication)
        XCTAssertEqual(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"), metadata)
    }

    func testEnvelopeBarrierFailureDoesNotAdvanceHostMetadata() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock")) }
        let disk = DurablePersistenceDiskModel(fileURL: url, contents: nil)
        let keys = MemoryApprovalKeyStore()
        let rejectEnvelope = LockedTestValue(true)
        var fileIO = durableFileIO(disk, at: url)
        let replace = fileIO.replace
        fileIO.replace = { data, destination in
            if !data.isEmpty, rejectEnvelope.value {
                disk.resetEvents()
                disk.failures["full:2"] = [.EIO]
            }
            try replace(data, destination)
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, fileIO: fileIO)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: defaults,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { defaults in
                if defaults.object(forKey: "SafariApprovalVault.hostPublicationMetadata.v1") != nil {
                    XCTAssertEqual(disk.published, disk.durablePublished)
                    XCTAssertFalse(disk.durablePublished?.isEmpty ?? true)
                }
                return defaults.synchronize()
            },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertNil(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        disk.crash()
        XCTAssertEqual(disk.published, Data())

        rejectEnvelope.value = false
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))
        let publication = try XCTUnwrap(vault.reviewCatalog()?.identity)
        disk.crash()
        XCTAssertEqual(vault.reviewCatalog()?.identity, publication)
    }
#endif

    func testPartialKeyInsertionCleansUpIndependentlyAndCanRecover() throws {
        let source = try accountCountFixture(3)
        for cleanupFailure in ["none", "tombstone", "keys"] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let writes = LockedTestValue(0)
            let insertions = LockedTestValue(0)
            let deletions = LockedTestValue(0)
            let events = LockedTestValue([String]())
            keys.onStore = { _ in
                let insertionsCount = insertions.withValue { $0 += 1; return $0 }
                events.withValue { $0.append("store") }
                if insertionsCount == 2 { keys.storeError = SafariApprovalVault.Error.keychainFailure(errSecIO) }
            }
            keys.onRemove = {
                let deletionsCount = deletions.withValue { $0 += 1; return $0 }
                events.withValue { $0.append("delete") }
                if deletionsCount == 2 && cleanupFailure == "keys" {
                    keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
                }
            }
            let vault = SafariApprovalVault(
                fileURL: url, keyStore: keys,
                fileIO: .init(replace: { data, destination in
                    let writesCount = writes.withValue { $0 += 1; return $0 }
                    events.withValue { $0.append(data.isEmpty ? "tombstone" : "envelope") }
                    if writesCount == 2 && cleanupFailure == "tombstone" { throw CocoaError(.fileWriteUnknown) }
                    try SafariApprovalVault.FileIO.live.replace(data, destination)
                })
            )
            XCTAssertThrowsError(try vault.publish(source: source, integrityKey: integrityKey))
            XCTAssertEqual(events.value, ["tombstone", "delete", "store", "store", "tombstone", "delete"])
            XCTAssertEqual(try Data(contentsOf: url), Data())
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertEqual(keys.keys.count, cleanupFailure == "keys" ? 1 : 0)

            keys.storeError = nil
            keys.removeError = nil
            keys.onStore = nil
            keys.onRemove = nil
            let publication = try vault.publish(source: source, integrityKey: integrityKey)
            XCTAssertEqual(keys.keys.count, 3)
            XCTAssertTrue(keys.keys.keys.allSatisfy { $0.generation == publication.generation })
            XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.count, 3)
        }
    }

#if os(iOS) || os(visionOS)
    func testHostRecoversTombstoneWithOrphanedAccountKeys() async throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        let keys = MemoryApprovalKeyStore()
        let abandonedGeneration = UUID()
        let abandoned = SafariApprovalKeyIdentity(generation: abandonedGeneration, account: source.catalog.accounts[0])
        keys.keys[abandoned] = Data(repeating: 4, count: 32)
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        XCTAssertNil(vault.reviewCatalog())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let queue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.crashRecovery")
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await queue.wait() }, sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertNotEqual(recovered.identity.generation, abandonedGeneration)
        XCTAssertEqual(recovered.orderedAccounts.count, 3)
        XCTAssertNil(keys.keys[abandoned])
        XCTAssertEqual(keys.keys.count, 3)
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
    }
#endif

#if os(iOS) || os(visionOS)
    func testChangedSourceCannotKeepPublicationWhenKeyAvailabilityIsUnknown() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = ProtectedApprovalKeychainFixture()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keychain.store)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let oldGeneration = try XCTUnwrap(vault.reviewCatalog()?.identity.generation)
        try source.withValue { try reformatStoredKey(in: &$0) }
        keychain.availabilityStatus = errSecMissingEntitlement

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertFalse(keychain.keys.keys.contains { $0.hasPrefix(oldGeneration.uuidString.lowercased() + ":") })
        XCTAssertNil(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))

        keychain.availabilityStatus = errSecInteractionNotAllowed
        await host.reconcile()
        await host.waitForReconciliation()

        let repaired = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(repaired.generation, oldGeneration)
    }
#endif

    func testPublicationDeletesProtectedKeysBeforeAddingAndStopsOnDeleteFailure()
        throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = ProtectedApprovalKeychainFixture()
        keychain.keys[UUID().uuidString.lowercased()] = Data(repeating: 1, count: 32)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keychain.store,
            fileIO: .init(replace: { data, destination in
                keychain.recordEvent(data.isEmpty ? "tombstone" : "envelope")
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let source = try fixture().source

        try vault.publish(source: source, integrityKey: integrityKey)

        XCTAssertEqual(keychain.events, ["tombstone", "delete", "add", "envelope"])
        XCTAssertEqual(keychain.keys.count, 1)
        XCTAssertNotNil(vault.reviewCatalog())
        keychain.clearEvents()
        keychain.deleteStatus = errSecIO

        XCTAssertThrowsError(try vault.publish(
            source: source,
            integrityKey: integrityKey
        )) { error in
            XCTAssertEqual(error as? SafariApprovalVault.Error, .keychainFailure(errSecIO))
        }

        XCTAssertEqual(keychain.events, ["tombstone", "delete", "tombstone", "delete"])
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(keychain.keys.count, 1)
        XCTAssertEqual(keychain.protectedKeyReads, 0)
    }

    func testProtectedAvailabilityDoesNotBypassCancellationOrFailedKeyRetrieval()
        async throws {
        for authenticated in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keychain = ProtectedApprovalKeychainFixture()
            keychain.loadStatus = errSecAuthFailed
            let authenticationAttempts = LockedTestValue(0)
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keychain.store,
                canEvaluateAuthentication: { _, _ in true },
                authentication: { _, _, _ in
                    authenticationAttempts.withValue { $0 += 1 }
                    return authenticated
                }
            )
            let fixture = try fixture()
            try vault.publish(
                source: fixture.source,
                integrityKey: integrityKey
            )
            _ = try XCTUnwrap(vault.reviewCatalog())

            let result = await vault.unlockResult(
                reason: "Approve", cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                scope: walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: fixture.account))
            )

            switch result {
            case .canceled:
                XCTAssertFalse(authenticated)
            case .unavailable:
                XCTAssertTrue(authenticated)
            case .unlocked:
                XCTFail("Protected availability must never authorize key access")
            }
            XCTAssertEqual(authenticationAttempts.value, 1)
            XCTAssertEqual(keychain.protectedKeyReads, authenticated ? 1 : 0)
        }
    }

#if os(iOS) || os(visionOS)
    @MainActor
    func testReconciliationAssertionCoversLeaseAndSourceAndUsesFirstFactory() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let events = LockedTestValue([String]())
        let replacementBegins = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                events.withValue { $0.append("source") }
                XCTAssertEqual(events.value.last(where: { $0 != "source" }), "begin")
                XCTAssertNil(try vault.tryAcquireCoordinationLease())
                return source.copyForTesting()
            }
        )
        await host.start(backgroundTask: { _ in
            events.withValue { $0.append("begin") }
            let lease = try? vault.tryAcquireCoordinationLease()
            XCTAssertNotNil(lease)
            lease?.release()
            return {
                events.withValue { $0.append("end") }
                let lease = try? vault.tryAcquireCoordinationLease()
                XCTAssertNotNil(lease)
                lease?.release()
            }
        }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertEqual(events.value, ["begin", "source", "end"])
        await host.start(backgroundTask: { _ in
            replacementBegins.withValue { $0 += 1 }
            return {}
        }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertEqual(events.value, ["begin", "source", "end", "begin", "source", "end"])
        XCTAssertEqual(replacementBegins.value, 0)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original)
    }
#endif

#if os(iOS) || os(visionOS)
    func testDeniedOrImmediatelyExpiredAssertionSkipsWorkAndForegroundRetryRecovers() async throws {
        for expireImmediately in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let writes = LockedTestValue(0)
            let vault = SafariApprovalVault(
                fileURL: url,
                keyStore: keys,
                fileIO: .init(replace: { data, destination in
                    writes.withValue { $0 += 1 }
                    try SafariApprovalVault.FileIO.live.replace(data, destination)
                })
            )
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = try fixture().source
            let sourceReads = LockedTestValue(0)
            let begins = LockedTestValue(0)
            let ends = LockedTestValue(0)
            let shouldSucceed = LockedTestValue(false)
            let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
            let host = SafariApprovalVaultHost(
                vault: vault,
                defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                waitToReconcile: { await reconciliationQueue.wait() },
                sourceSnapshot: {
                    sourceReads.withValue { $0 += 1 }
                    return source.copyForTesting()
            }
            )
            await host.start(backgroundTask: { expire in
                begins.withValue { $0 += 1 }
                if !shouldSucceed.value {
                    guard expireImmediately else { return nil }
                    expire()
                }
                return { ends.withValue { $0 += 1 } }
            }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            XCTAssertEqual(begins.value, 1)
            XCTAssertEqual(ends.value, expireImmediately ? 1 : 0)
            XCTAssertEqual(sourceReads.value, 0)
            XCTAssertEqual(writes.value, 0)
            XCTAssertTrue(keys.keys.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath:
                url.appendingPathExtension("coordination-lock").path))
            XCTAssertNil(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))

            shouldSucceed.value = true
            await host.reconcile()
            await host.waitForReconciliation()
            XCTAssertEqual(begins.value, 2)
            XCTAssertEqual(ends.value, expireImmediately ? 2 : 1)
            XCTAssertEqual(sourceReads.value, 1)
            XCTAssertNotNil(vault.reviewCatalog())
        }
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testExpirationReleasesLeaseBeforeBlockedSourceReturnsAndPreservesNewerPublication()
        async throws {
        for sourceFails in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = try fixture().source
            let replacement = try mnemonicFixture().source
            let workerStarted = expectation(description: "Source read holds coordination lease")
            let releaseSource = ReconciliationTestGate(label: "testExpirationReleasesLeaseBeforeBlockedSourceReturnsAndPreservesNewerPublication")
            releaseSource.suspend()
            defer { releaseSource.resume() }
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let ends = LockedTestValue(0)
            let sourceReads = LockedTestValue(0)
            let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
            let host = SafariApprovalVaultHost(
                vault: vault,
                defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                waitToReconcile: { await reconciliationQueue.wait() },
                sourceSnapshot: {
                    let sourceReadsCount = sourceReads.withValue { $0 += 1; return $0 }
                    if sourceReadsCount == 1 {
                        workerStarted.fulfill()
                        await releaseSource.wait()
                        if sourceFails { throw CocoaError(.fileReadUnknown) }
                        return source.copyForTesting()
                    }
                    return replacement.copyForTesting()
            }
            )
            await host.start(backgroundTask: { expiration in
                expire.value = expiration
                return { ends.withValue { $0 += 1 } }
            }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await fulfillment(of: [workerStarted], timeout: 2)
            XCTAssertNil(try vault.tryAcquireCoordinationLease())
            let expireActivity = try XCTUnwrap(expire.value)
            let startedAt = ContinuousClock.now
            expireActivity()
            XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
            XCTAssertEqual(ends.value, 1)
            expireActivity()
            XCTAssertEqual(ends.value, 1)
            let replacementLease = try XCTUnwrap(vault.tryAcquireCoordinationLease())
            let publication = try vault.publish(
                source: replacement,
                integrityKey: integrityKey,
                coordinationLease: replacementLease
            )
            replacementLease.release()
            let newerEnvelope = try Data(contentsOf: url)
            let newerMetadata = Data("newer-host-publication".utf8)
            defaults.set(newerMetadata, forKey: "SafariApprovalVault.hostPublicationMetadata.v1")
            releaseSource.resume()
            await host.waitForReconciliation()
            XCTAssertEqual(ends.value, 1)
            XCTAssertEqual(try Data(contentsOf: url), newerEnvelope)
            XCTAssertEqual(vault.reviewCatalog()?.identity.generation, publication.generation)
            XCTAssertEqual(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"), newerMetadata)

            await host.reconcile()
            await host.waitForReconciliation()
            XCTAssertEqual(sourceReads.value, 2)
            XCTAssertEqual(ends.value, 2)
            XCTAssertEqual(vault.reviewCatalog()?.identity.catalogData,
                           try (replacement.catalog).canonicalData())
        }
    }
#endif

    func testExpiredPublicationSkipsPersistentEffectsAfterKeyGeneration() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let events = LockedTestValue([String]())
        keys.onStore = { _ in events.withValue { $0.append("store") } }
        keys.onRemove = { events.withValue { $0.append("remove") } }
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let ends = LockedTestValue(0)
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: { expiration in
            expire.value = expiration
            return { ends.withValue { $0 += 1 } }
        }))
        defer { activity.finish() }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            randomKey: {
                events.withValue { $0.append("random-key") }
                expire.value?()
                return SecretBytes(copying: Data(repeating: 7, count: 32))
             },
            fileIO: .init(replace: { data, destination in
                events.withValue { $0.append("write") }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))
        XCTAssertThrowsError(try vault.publish(
            source: fixture().source,
            integrityKey: integrityKey,
            coordinationLease: lease,
            activity: activity
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(events.value, ["random-key"])
        XCTAssertEqual(ends.value, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let nextLease = try XCTUnwrap(vault.tryAcquireCoordinationLease())
        nextLease.release()
        XCTAssertThrowsError(try activity.checkCancellation())
        activity.finish()
        XCTAssertEqual(ends.value, 1)
    }

    func testReentrantExpiryRetainsLeaseUntilAdmittedSideEffectCompletes() throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let ended = LockedTestValue(0)
        let sideEffectFinished = LockedTestValue(false)
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: { expiration in
            expire.value = expiration
            return {
                XCTAssertTrue(sideEffectFinished.value)
                ended.withValue { $0 += 1 }
            }
        }))
        defer { activity.finish() }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))
        defer { lease.release() }
        let expireActivity = try XCTUnwrap(expire.value)
        var admittedEffects = 0

        try activity.withActive {
            admittedEffects += 1
            expireActivity()
            expireActivity()
            XCTAssertEqual(ended.value, 0)
            XCTAssertNil(try vault.tryAcquireCoordinationLease())
            XCTAssertThrowsError(try activity.checkCancellation()) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try activity.withActive { admittedEffects += 1 }) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertEqual(admittedEffects, 1)
            sideEffectFinished.value = true
        }

        XCTAssertEqual(ended.value, 1)
        let replacement = try XCTUnwrap(vault.tryAcquireCoordinationLease())
        replacement.release()
        activity.finish()
        XCTAssertEqual(ended.value, 1)
    }

    func testExpirationDuringFirstAccountKeyStoreStopsPublication() throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let ends = LockedTestValue(0)
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: {
            expire.value = $0
            return { ends.withValue { $0 += 1 } }
        }))
        defer { activity.finish() }
        let stores = LockedTestValue(0)
        let deletions = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 }; expire.value?() }
        keys.onRemove = { deletions.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))

        XCTAssertThrowsError(try vault.publish(
            source: source, integrityKey: integrityKey, coordinationLease: lease, activity: activity
        )) { XCTAssertTrue($0 is CancellationError) }

        XCTAssertEqual(stores.value, 1)
        XCTAssertEqual(deletions.value, 1)
        XCTAssertEqual(ends.value, 1)
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
        keys.onStore = nil
        let recovered = try vault.publish(source: source, integrityKey: integrityKey)
        XCTAssertEqual(keys.keys.count, 3)
        XCTAssertTrue(keys.keys.keys.allSatisfy { $0.generation == recovered.generation })
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.count, 3)
    }

    @MainActor
    func testExpirationDuringKeyInventoryReturnsPromptlyAndPreservesNewerPublication() async throws {
        let source = try accountCountFixture(3)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let inventoryStarted = expectation(description: "Publication is checking key metadata")
        let publicationFinished = expectation(description: "Expired publication stops")
        let releaseInventory = DispatchSemaphore(value: 0)
        defer { releaseInventory.signal() }
        let blockInventory = LockedTestValue(true)
        keys.onAvailability = {
            let shouldBlock = blockInventory.withValue { value in
                guard value else { return false }
                value = false
                return true
            }
            guard shouldBlock else { return }
            inventoryStarted.fulfill()
            XCTAssertEqual(releaseInventory.wait(timeout: .now() + 5), .success)
        }
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: {
            expire.value = $0
            return {}
        }))
        defer { activity.finish() }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let lease = try XCTUnwrap(activity.acquireLease(from: vault))
        let integrityKey = integrityKey
        DispatchQueue.global().async {
            do {
                try vault.publish(
                    source: source, integrityKey: integrityKey, coordinationLease: lease, activity: activity
                )
                XCTFail("Expired publication must stop")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            publicationFinished.fulfill()
        }
        await fulfillment(of: [inventoryStarted], timeout: 2)
        let expireActivity = try XCTUnwrap(expire.value)
        let expirationReturned = expectation(description: "Expiration returns while key inventory is blocked")
        DispatchQueue.global().async {
            expireActivity()
            expirationReturned.fulfill()
        }
        let expirationResult = await XCTWaiter.fulfillment(of: [expirationReturned], timeout: 1)
        XCTAssertEqual(expirationResult, .completed)
        guard expirationResult == .completed else {
            releaseInventory.signal()
            await fulfillment(of: [publicationFinished], timeout: 5)
            return
        }

        let replacementVault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let replacement = try replacementVault.publish(source: source, integrityKey: integrityKey)
        let replacementData = try Data(contentsOf: url)
        let replacementKeys = keys.keys
        releaseInventory.signal()
        await fulfillment(of: [publicationFinished], timeout: 2)

        XCTAssertEqual(try Data(contentsOf: url), replacementData)
        XCTAssertEqual(keys.keys, replacementKeys)
        XCTAssertEqual(vault.reviewCatalog()?.identity.generation, replacement.generation)
    }

    func testOwnershipValidationStopsOnCancellationBeforeDecryptionAndAccountDerivation()
        throws {
        let source = try orderedFixture().source
        let wallets = try XCTUnwrap(WalletSnapshotValidation.wallets(
            catalog: source.catalog,
            walletRecords: source.wallets.map {
                (id: $0.walletID, data: $0.storedKeyJSON)
            }
        ))
        for wallet in wallets {
            for cancelAt in [1, 2, 3] {
                let checks = LockedTestValue(0)
                let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
                let activity = try XCTUnwrap(SafariApprovalReconciliationActivity(begin: {
                    expire.value = $0
                    return {}
                }))
                defer { activity.finish() }
                XCTAssertThrowsError(try WalletSnapshotValidation.visitOwnedAccountKeys(
                    wallet,
                    password: source.password,
                    checkCancellation: {
                        let checksCount = checks.withValue { $0 += 1; return $0 }
                        if checksCount == cancelAt { expire.value?() }
                        try activity.checkCancellation()
                    },
                    visit: { _, _ in }
                )) { XCTAssertTrue($0 is CancellationError) }
                XCTAssertEqual(checks.value, cancelAt)
            }
        }

        let checks = LockedTestValue(0)
        let visitedWallets = LockedTestValue(0)
        XCTAssertThrowsError(try wallets.allSatisfy { wallet in
            visitedWallets.withValue { $0 += 1 }
            return try WalletSnapshotValidation.visitOwnedAccountKeys(
                wallet,
                password: source.password,
                checkCancellation: {
                    let checksCount = checks.withValue { $0 += 1; return $0 }
                    if checksCount == 4 { throw CancellationError() }
                },
                visit: { _, _ in }
            ) == .verified
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks.value, 4)
        XCTAssertEqual(visitedWallets.value, 1)
    }

#if os(iOS) || os(visionOS)
    @MainActor
    func testLifecycleRequestsReturnWhileWorkerIsBlockedAndCoalesceFollowUp()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let workerStarted = expectation(description: "Background validation started")
        let followUpStarted = expectation(description: "One follow-up started")
        let mainActorResponsive = expectation(description: "Main actor remains responsive")
        let releaseWorker = ReconciliationTestGate(label: "testLifecycleRequestsReturnWhileWorkerIsBlockedAndCoalesceFollowUp")
        releaseWorker.suspend()
        defer { releaseWorker.resume() }
        let sourceReads = LockedTestValue(0)
        let firstIdentity = LockedTestValue<WalletCatalogIdentity?>(nil)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                XCTAssertFalse(Thread.isMainThread)
                let sourceReadsCount = sourceReads.withValue { $0 += 1; return $0 }
                if sourceReadsCount == 1 {
                    workerStarted.fulfill()
                    await releaseWorker.wait()
                } else if sourceReadsCount == 2 {
                    firstIdentity.value = vault.reviewCatalog()?.identity
                    followUpStarted.fulfill()
                }
                return source.copyForTesting()
            }
        )
        reconciliationQueue.suspend()
        let initialStartedAt = ContinuousClock.now
        for _ in 0..<10 {
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.reconcile()
        }
        XCTAssertLessThan(initialStartedAt.duration(to: .now), .seconds(1))
        XCTAssertEqual(sourceReads.value, 0)
        reconciliationQueue.resume()
        await fulfillment(of: [workerStarted], timeout: 2)

        let followUpStartedAt = ContinuousClock.now
        for _ in 0..<10 {
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.reconcile()
        }
        XCTAssertLessThan(followUpStartedAt.duration(to: .now), .seconds(1))
        Task { @MainActor in mainActorResponsive.fulfill() }
        await fulfillment(of: [mainActorResponsive], timeout: 1)
        releaseWorker.resume()
        await fulfillment(of: [followUpStarted], timeout: 5)
        await host.waitForReconciliation()

        XCTAssertEqual(sourceReads.value, 2)
        XCTAssertEqual(stores.value, 1)
        XCTAssertEqual(vault.reviewCatalog()?.identity, try XCTUnwrap(firstIdentity.value))
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 2)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationWaitsForPublicationWithoutBlockingMainActor() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let workerStarted = expectation(description: "Publication started")
        let mutationStarted = expectation(description: "Mutation waiting")
        let releaseWorker = ReconciliationTestGate(label: "testSourceMutationWaitsForPublicationWithoutBlockingMainActor")
        releaseWorker.suspend()
        defer { releaseWorker.resume() }
        let sourceReads = LockedTestValue(0)
        let mutations = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                let sourceReadsCount = sourceReads.withValue { $0 += 1; return $0 }
                if sourceReadsCount == 1 {
                    workerStarted.fulfill()
                    await releaseWorker.wait()
                }
                return source.copyForTesting()
            }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await fulfillment(of: [workerStarted], timeout: 2)

        let startedAt = ContinuousClock.now
        let mutation = Task {
            mutationStarted.fulfill()
            return try await host.performSourceMutation(preparing: {}) { _ in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertNil(vault.reviewCatalog())
                mutations.withValue { $0 += 1 }
                return "saved"
            }
        }
        await fulfillment(of: [mutationStarted], timeout: 1)
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
        XCTAssertEqual(mutations.value, 0)
        try await Task.sleep(nanoseconds: SafariApprovalVault.coordinationLockTimeoutNanoseconds + 100_000_000)
        XCTAssertEqual(mutations.value, 0)
        releaseWorker.resume()

        let result = try await mutation.value
        XCTAssertEqual(result, "saved")
        XCTAssertEqual(mutations.value, 1)
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testRetainedSourceMutationCallbackCannotInvalidateAfterItsScopeEnds() async throws {
        for invalidatesDuringOperation in [false, true] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let removals = LockedTestValue(0)
            keys.onRemove = { removals.withValue { $0 += 1 } }
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let host = SafariApprovalVaultHost(vault: vault, defaults: defaults, sourceSnapshot: { nil })
            let retained = LockedTestValue<(@Sendable () throws -> Void)?>(nil)

            try await host.performSourceMutation { willMutate in
                retained.value = willMutate
                await Task.yield()
                if invalidatesDuringOperation { try willMutate() }
            }
            await host.waitForReconciliation()
            let callback = try XCTUnwrap(retained.value)
            let previousData = try? Data(contentsOf: url)
            let previousRemovals = removals.value

            XCTAssertThrowsError(try callback()) {
                XCTAssertEqual($0 as? SafariApprovalVault.Error, .unavailable)
            }
            XCTAssertEqual(try? Data(contentsOf: url), previousData)
            XCTAssertEqual(removals.value, previousRemovals)
            let lease = try vault.acquireCoordinationLease()
            lease.release()
        }
    }

    @MainActor
    func testCanceledSourceMutationDoesNotWriteAfterExecutionLeaseIsReleased() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = SafariApprovalVaultHost(vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!, sourceSnapshot: { nil })
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        let waiting = expectation(description: "Mutation waiting for execution lease")
        let mutation = Task {
            waiting.fulfill()
            try await host.performSourceMutation(preparing: {}) { _ in
                XCTFail("Canceled mutation must not execute")
            }
        }
        await fulfillment(of: [waiting], timeout: 1)
        mutation.cancel()
        lease.release()
        do {
            try await mutation.value
            XCTFail("Mutation must be canceled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationStillTimesOutOnExecutionLease() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { nil }
        )
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let startedAt = ContinuousClock.now
        do {
            try await host.performSourceMutation(preparing: {
                XCTFail("Preparation must wait for the execution lease")
            }) { _ in
                XCTFail("Mutation must not execute without the lease")
            }
            XCTFail("Mutation must time out")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(7))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testRejectedPreparationPreservesPublishedVault() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        do {
            try await host.performSourceMutation(preparing: { () throws -> Void in
                XCTAssertEqual(vault.reviewCatalog()?.identity, original)
                throw WalletKeyStoreError.invalidPassword
            }) { _ in
                XCTFail("Rejected preparation must not execute")
            }
            XCTFail("Preparation must fail")
        } catch {
            guard case WalletKeyStoreError.invalidPassword = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, original)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertTrue(keys.keys.keys.contains { $0.generation == original.generation })
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testScopedSourceMutationPreparationFailurePreservesPublishedVault() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() }, sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        do {
            try await host.performSourceMutation { _ -> Void in
                XCTAssertEqual(vault.reviewCatalog()?.identity, original)
                throw WalletKeyStoreError.invalidPassword
            }
            XCTFail("Preparation must fail")
        } catch {
            guard case WalletKeyStoreError.invalidPassword = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, original)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertTrue(keys.keys.keys.contains { $0.generation == original.generation })
    }

    func testOversizedAccountEditPreservesPublishedVaultAndMetadata() async throws {
        let url = temporaryURL()
        let requestRoot = temporaryURL()
        try FileManager.default.createDirectory(at: requestRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: requestRoot)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try mnemonicFixture().source
        defer { source.password.invalidate() }
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: defaults, integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let originalIdentity = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let originalEnvelope = try Data(contentsOf: url)
        let originalKeys = keys.keys
        let metadataKey = "SafariApprovalVault.hostPublicationMetadata.v1"
        let originalMetadata = try XCTUnwrap(defaults.data(forKey: metadataKey))
        let removals = LockedTestValue(0)
        keys.onRemove = { removals.increment() }
        let reader = KeychainCopyMatchingStub()
        let record = try XCTUnwrap(source.wallets.first)
        reader.attributes = [reader.walletAttributes(id: record.walletID)]
        reader.walletData = [record.walletID: record.storedKeyJSON]
        reader.passwordData = try source.password.withUnsafeBytes { Data($0) }
        let writes = LockedTestValue(0)
        let keychain = Keychain(copyMatching: reader.copyMatching, update: { _, _ in
            writes.increment()
            return errSecIO
        })
        let repository = WalletRepository(keychain: keychain,
            walletSourceMutator: ExtensionRequestFileStore(rootURL: requestRoot, directoryBoundary: requestRoot, dependencies: .init(messages: .testingEnglish)))
        guard case .loaded(let state) = await repository.load().result else { return XCTFail("Expected a valid source") }
        let wallet = try XCTUnwrap(state.wallets.first)
        let hdWallet = try XCTUnwrap(WalletHDWallet(mnemonic: WalletCoreProxyTestVectors.walletCoreJSONMnemonic, passphrase: ""))
        defer { hdWallet.invalidate() }
        let account = try XCTUnwrap(hdWallet.ethereumPreviewAccounts(accountRange: 1..<2)?.first)
        let oversized = WalletAccount(address: account.address, coin: account.coin, derivation: .custom,
            derivationPath: account.derivationPath, publicKey: String(repeating: "a", count: SafariApprovalVault.maximumEnvelopeBytes),
            extendedPublicKey: "")
        let proposed = wallet.accounts + [oversized]
        let additions = try await repository.prepareAccountAdditions(wallet: wallet, enabledAccounts: proposed)

        do {
            _ = try await host.performSourceMutation { willMutateSource in
                try await repository.update(wallet: wallet, enabledAccounts: proposed, additions: additions,
                                            willMutateSource: willMutateSource, validateAccess: {})
            }
            XCTFail("Expected oversized account metadata to be rejected before source mutation")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .payloadTooLarge)
        }

        await host.waitForReconciliation()
        XCTAssertEqual(removals.value, 0)
        XCTAssertEqual(writes.value, 0)
        XCTAssertEqual(reader.walletData[record.walletID], record.storedKeyJSON)
        XCTAssertEqual(vault.reviewCatalog()?.identity, originalIdentity)
        XCTAssertEqual(try Data(contentsOf: url), originalEnvelope)
        XCTAssertEqual(keys.keys, originalKeys)
        XCTAssertEqual(defaults.data(forKey: metadataKey), originalMetadata)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testScopedSourceMutationInvalidatesOnceBeforeWritingAndReconciles() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() }, sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let invalidations = LockedTestValue(0)
        keys.onRemove = { invalidations.withValue { $0 += 1 } }
        let result = try await host.performSourceMutation { willMutateSource in
            XCTAssertEqual(vault.reviewCatalog()?.identity, original)
            try willMutateSource()
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertEqual(invalidations.value, 1)
            try willMutateSource()
            XCTAssertEqual(invalidations.value, 1)
            return 42
        }
        XCTAssertEqual(result, 42)
        await host.waitForReconciliation()
        let recovered = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(recovered.generation, original.generation)
        XCTAssertEqual(recovered.catalogData, original.catalogData)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testScopedSourceMutationFailuresReconcileAfterInvalidationStarts() async throws {
        for invalidationFails in [true, false] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = try fixture().source
            let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
            let host = SafariApprovalVaultHost(
                vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                waitToReconcile: { await reconciliationQueue.wait() }, sourceSnapshot: { source.copyForTesting() }
            )
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
            let startedWriting = LockedTestValue(false)
            reconciliationQueue.suspend()
            do {
                defer { reconciliationQueue.resume() }
                if invalidationFails { keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO) }
                do {
                    try await host.performSourceMutation { willMutateSource -> Void in
                        try willMutateSource()
                        startedWriting.value = true
                        XCTAssertNil(vault.reviewCatalog())
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    XCTFail("Mutation must fail")
                } catch {
                    if invalidationFails {
                        XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
                    } else {
                        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
                    }
                }
                XCTAssertEqual(startedWriting.value, !invalidationFails)
                XCTAssertNil(vault.reviewCatalog())
                XCTAssertEqual(try Data(contentsOf: url), Data())
                keys.removeError = nil
            }
            await host.waitForReconciliation()
            let recovered = try XCTUnwrap(vault.reviewCatalog()?.identity)
            XCTAssertNotEqual(recovered.generation, original.generation)
            XCTAssertEqual(recovered.catalogData, original.catalogData)
            XCTAssertEqual(keys.keys.count, 1)
        }
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testHostStartDefersContendedReconciliationAndCoalescesRetries() async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let retrySleeps = LockedTestValue([ApprovalResolution<Void>]())
        let retryScheduled = [
            expectation(description: "first retry scheduled"),
            expectation(description: "second retry scheduled"),
        ]
        let sourceRead = expectation(description: "source read after contention ends")
        let sourceReads = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            waitForReconciliationRetry: {
                let sleep = ApprovalResolution<Void>()
                let index = retrySleeps.withValue { sleeps in
                    sleeps.append(sleep)
                    return sleeps.count - 1
                }
                guard retryScheduled.indices.contains(index) else {
                    XCTFail("Unexpected retry")
                    return
                }
                retryScheduled[index].fulfill()
                await sleep.value()
            },
            sourceSnapshot: {
                XCTAssertFalse(Thread.isMainThread)
                sourceReads.withValue { $0 += 1 }
                sourceRead.fulfill()
                return source.copyForTesting()
            }
        )
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }

        let startedAt = ContinuousClock.now
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        await fulfillment(of: [retryScheduled[0]], timeout: 1)
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        await host.reconcile()
        await host.waitForReconciliation()
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
        XCTAssertEqual(sourceReads.value, 0)
        XCTAssertEqual(retrySleeps.value.count, 1)
        XCTAssertNil(vault.reviewCatalog())

        await retrySleeps.value[0].resolve(())
        await fulfillment(of: [retryScheduled[1]], timeout: 1)
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 0)
        XCTAssertEqual(retrySleeps.value.count, 2)

        lease.release()
        await retrySleeps.value[1].resolve(())
        await fulfillment(of: [sourceRead], timeout: 1)
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 1)
        XCTAssertNotNil(vault.reviewCatalog())
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testForegroundReconciliationRetriesAfterMainActorReleasesExecutionLease()
        async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: MemoryApprovalKeyStore(),
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciled = expectation(description: "Reconciled after execution lease release")
        let sourceReads = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                XCTAssertFalse(Thread.isMainThread)
                let sourceReadsCount = sourceReads.withValue { $0 += 1; return $0 }
                if sourceReadsCount == 2 { reconciled.fulfill() }
                return source.copyForTesting()
            }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let accessValue = await vault.unlockSignerForTesting(reason: "Approve")
        let access = try XCTUnwrap(accessValue)
        let accessSession = try await boundWalletSigningSessionForTesting(access)
        let leaseValue = await accessSession.takeCommit()
        let lease = try walletCommitLeaseForTesting(leaseValue)
        defer { lease.release() }

        let startedAt = ContinuousClock.now
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
        XCTAssertEqual(sourceReads.value, 1)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original)

        await Task { @MainActor in lease.release() }.value
        await fulfillment(of: [reconciled], timeout: 2)
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 2)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSuccessfulHostWorkCancelsDeferredReconciliation() async throws {
        for mutate in [false, true] {
            let url = temporaryURL()
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
            }
            let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = try fixture().source
            let retrySleeps = LockedTestValue([ApprovalResolution<Void>]())
            let retryScheduled = [
                expectation(description: "deferred retry scheduled"),
                expectation(description: "replacement retry scheduled"),
            ]
            let cancelledSleepReturned = expectation(description: "canceled sleep returned")
            let unexpectedRetry = expectation(description: "canceled task must not replace current retry")
            unexpectedRetry.isInverted = true
            let replacementSourceRead = expectation(description: "replacement retry reconciled")
            let sourceReads = LockedTestValue(0)
            let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
            let host = SafariApprovalVaultHost(
                vault: vault,
                defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                waitToReconcile: { await reconciliationQueue.wait() },
                waitForReconciliationRetry: {
                    let sleep = ApprovalResolution<Void>()
                    let index = retrySleeps.withValue { sleeps in
                        sleeps.append(sleep)
                        return sleeps.count - 1
                    }
                    guard retryScheduled.indices.contains(index) else {
                        unexpectedRetry.fulfill()
                        throw CancellationError()
                    }
                    retryScheduled[index].fulfill()
                    await sleep.value()
                    if index == 0 {
                        XCTAssertTrue(Task.isCancelled)
                        cancelledSleepReturned.fulfill()
                    }
                },
                sourceSnapshot: {
                    let count = sourceReads.withValue { $0 += 1; return $0 }
                    if count == 3 { replacementSourceRead.fulfill() }
                    return source.copyForTesting()
            }
            )
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let lease = try vault.acquireCoordinationLease()
            defer { lease.release() }
            await host.reconcile()
            await host.waitForReconciliation()
            await fulfillment(of: [retryScheduled[0]], timeout: 1)
            XCTAssertEqual(retrySleeps.value.count, 1)
            lease.release()

            if mutate {
                try await host.performSourceMutation(preparing: {}) { _ in
                    XCTAssertNil(vault.reviewCatalog())
                }
            } else {
                await host.reconcile()
            }
            await host.waitForReconciliation()
            XCTAssertEqual(sourceReads.value, 2)

            let replacementLease = try vault.acquireCoordinationLease()
            defer { replacementLease.release() }
            await host.reconcile()
            await host.waitForReconciliation()
            await fulfillment(of: [retryScheduled[1]], timeout: 1)
            await retrySleeps.value[0].resolve(())
            await fulfillment(of: [cancelledSleepReturned, unexpectedRetry], timeout: 0.1)
            await host.waitForReconciliation()
            XCTAssertEqual(sourceReads.value, 2)
            XCTAssertEqual(retrySleeps.value.count, 2)

            replacementLease.release()
            await retrySleeps.value[1].resolve(())
            await fulfillment(of: [replacementSourceRead], timeout: 1)
            await host.waitForReconciliation()
            XCTAssertEqual(sourceReads.value, 3)
            XCTAssertNotNil(vault.reviewCatalog())
        }
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationsRevokeImmediatelyAndCoalesceBackgroundPublication()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 4, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue<SafariApprovalSourceSnapshot?>(try fixture().source)
        let replacement = try mnemonicFixture().source
        let sourceReads = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                XCTAssertFalse(Thread.isMainThread)
                sourceReads.withValue { $0 += 1 }
                return source.value.copyForTesting()
            }
        )

        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, first)

        reconciliationQueue.suspend()
        do {
            defer { reconciliationQueue.resume() }
            for index in 0..<2 {
                let result = try await host.performSourceMutation(preparing: {}) { _ in
                    XCTAssertNil(vault.reviewCatalog())
                    XCTAssertTrue(keys.keys.isEmpty)
                    source.value = index == 0 ? nil : replacement
                    return "saved"
                }
                XCTAssertEqual(result, "saved")
            }
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
            XCTAssertEqual(sourceReads.value, 2)
        }
        await host.waitForReconciliation()
        XCTAssertEqual(sourceReads.value, 3)
        let second = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(second.generation, first.generation)
        XCTAssertEqual(second.catalogData, try (replacement.catalog).canonicalData())
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testHostAbortsSourceMutationWhenUnavailableTombstoneWriteFails()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let rejectTombstone = LockedTestValue(false)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 7, count: 32)) },
            fileIO: .init(replace: { data, destination in
                if rejectTombstone.value && data.isEmpty {
                    throw CocoaError(.fileWriteUnknown)
                }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let initial = try XCTUnwrap(vault.reviewCatalog()?.identity)
        rejectTombstone.value = true
        let didMutate = LockedTestValue(false)

        do {
            try await host.performSourceMutation(preparing: {}) { _ in didMutate.value = true }
            XCTFail("Invalidation must fail")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
        }

        XCTAssertFalse(didMutate.value)
        XCTAssertEqual(vault.reviewCatalog()?.identity, initial)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testFailedInvalidationRepublishesUnchangedSourceWithoutAnotherMutation() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog()?.identity)

        reconciliationQueue.suspend()
        do {
            defer { reconciliationQueue.resume() }
            keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
            do {
                try await host.performSourceMutation(preparing: {}) { _ in
                    XCTFail("Source mutation must not run if revocation fails")
                }
                XCTFail("Invalidation must fail")
            } catch {
                XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
            }
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertEqual(try Data(contentsOf: url), Data())
            keys.removeError = nil
        }
        await host.waitForReconciliation()

        let recovered = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(recovered.generation, original.generation)
        XCTAssertEqual(recovered.catalogData, original.catalogData)
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    func testHostRepublishesSameCatalogWhenEnvelopeDigestChanges() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 10, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let firstGeneration = try XCTUnwrap(
            vault.reviewCatalog()?.identity.generation
        )
        var envelope = try readEnvelope(at: url)
        envelope.accounts[0].tag[0] ^= 0xff
        try writeEnvelope(envelope, at: url)

        await host.reconcile()
        await host.waitForReconciliation()

        let repaired = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(repaired.generation, firstGeneration)
    }
#endif

#if os(iOS) || os(visionOS)
    func testHostRepublishesSameCatalogWhenSourcePasswordChanges() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 11, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)

        let newPassword = Data("changed-password".utf8)
        try source.withValue { snapshot in
            for index in snapshot.wallets.indices {
                let storedKeyJSON = snapshot.wallets[index].storedKeyJSON
                let key = try XCTUnwrap(WalletStoredKey.importJSON(json: storedKeyJSON))
                var secret = try XCTUnwrap(key.decryptPrivateKey(password: snapshot.password))
                defer { secret.invalidate() }
                let encrypted = try XCTUnwrap(EncryptedPayload.encrypt(
                    payload: secret,
                    password: newPassword
                ))
                var object = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: storedKeyJSON) as? [String: Any]
                )
                object["crypto"] = encrypted.jsonObject()
                object["Crypto"] = nil
                snapshot.wallets[index].storedKeyJSON = try JSONSerialization.data(
                    withJSONObject: object,
                    options: [.sortedKeys]
                )
            }
            snapshot.password = SecretBytes(copying: newPassword)
        }
        await host.reconcile()
        await host.waitForReconciliation()

        let repaired = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(repaired.generation, first.generation)
        XCTAssertEqual(repaired.catalogData, first.catalogData)
    }
#endif

    func testPublicationRejectsWrongPassword() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 18, count: 32)) }
        )
        let source = LockedTestValue(try fixture().source)
        source.value.password = SecretBytes(copying: Data("wrong-password".utf8))
        XCTAssertThrowsError(try vault.publish(
            source: source.value,
            integrityKey: integrityKey
        )) { error in
            XCTAssertEqual(error as? SafariApprovalVault.Error, .invalidCatalog)
        }
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

    }

#if os(iOS) || os(visionOS)
    func testHostRepublishesSameCatalogWhenStoredKeyJSONChanges() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 12, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let originalJSON = source.value.wallets[0].storedKeyJSON
        let object = try JSONSerialization.jsonObject(with: originalJSON)
        let rewrittenJSON = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        XCTAssertNotEqual(rewrittenJSON, originalJSON)
        XCTAssertNotNil(WalletStoredKey.importJSON(json: rewrittenJSON))

        source.withValue { $0.wallets[0].storedKeyJSON = rewrittenJSON }
        await host.reconcile()
        await host.waitForReconciliation()

        let repaired = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(repaired.generation, first.generation)
        XCTAssertEqual(repaired.catalogData, first.catalogData)
    }
#endif

#if os(iOS) || os(visionOS)
    func testCurrentPublicationSurvivesUnrelatedMetadataSynchronizationFailure()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try fixture()
        let rejectSynchronization = LockedTestValue(false)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { value in
                rejectSynchronization.value ? false : value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { fixture.source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let initial = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        let unlocked = await vault.unlockSignerForTesting(reason: "Already approved")
        let access = try XCTUnwrap(unlocked)
        rejectSynchronization.value = true

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(vault.reviewCatalog()?.identity, initial)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertTrue(keys.keys.keys.contains { $0.generation == initial.generation })
        try await assertSigningAccessForTesting(access, walletID: "wallet", account: fixture.account, expectedSuccess: true)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testFailedSourceMutationReconcilesAndPreservesErrorWhenMetadataSynchronizationFails()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 13, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let rejectMetadataUpdates = LockedTestValue(false)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            synchronizeDefaults: { value in
                if rejectMetadataUpdates.value {
                    return false
                }
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertEqual(stores.value, 1)
        rejectMetadataUpdates.value = true
        let mutations = LockedTestValue(0)

        do {
            try await host.performSourceMutation(preparing: {}) { _ in
                mutations.withValue { $0 += 1 }
                XCTAssertEqual(stores.value, 1)
                XCTAssertNil(vault.reviewCatalog())
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("Source mutation must fail")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
        }

        XCTAssertEqual(mutations.value, 1)
        XCTAssertEqual(source.password, try fixture().source.password)
        XCTAssertEqual(
            source.wallets.map(\.storedKeyJSON),
            try fixture().source.wallets.map(\.storedKeyJSON)
        )

        await host.waitForReconciliation()

        let recovered = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertEqual(stores.value, 2)
        XCTAssertNotEqual(recovered.generation, first.generation)
        XCTAssertEqual(recovered.catalogData, first.catalogData)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationRemainsAvailableDuringPersistentMetadataSynchronizationFailure()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = try fixture()
        let replacement = try mnemonicFixture()
        let source = LockedTestValue(original.source)
        let rejectSynchronization = LockedTestValue(false)
        let synchronizationFailures = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { value in
                if rejectSynchronization.value {
                    synchronizationFailures.withValue { $0 += 1 }
                    return false
                }
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: {
                return source.value.copyForTesting()
            }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let originalIdentity = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let unlocked = await vault.unlockSignerForTesting(reason: "Before metadata failure")
        let previousAccess = try XCTUnwrap(unlocked)
        let previousAccessSessionValue = try await assertSigningAccessForTesting(previousAccess, walletID: "wallet", account: original.account, expectedSuccess: true)
        let previousAccessSession = try XCTUnwrap(previousAccessSessionValue)
        rejectSynchronization.value = true
        let mutations = LockedTestValue(0)

        let result = try await host.performSourceMutation(preparing: {}) { _ in
            mutations.withValue { $0 += 1 }
            XCTAssertTrue(keys.keys.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), Data())
            source.value = replacement.source
            return "saved"
        }

        XCTAssertEqual(result, "saved")
        XCTAssertEqual(mutations.value, 1)
        await host.waitForReconciliation()
        XCTAssertEqual(stores.value, 2)
        XCTAssertGreaterThan(synchronizationFailures.value, 0)
        let current = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        let metadata = try XCTUnwrap(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ))
        XCTAssertNotEqual(current.generation, originalIdentity.generation)
        XCTAssertNotEqual(current.catalogData, originalIdentity.catalogData)

        try await assertSigningAccessForTesting(previousAccess, walletID: "wallet", account: original.account, expectedSuccess: false)
        let previousLease = await previousAccessSession.takeCommit()
        assertWalletCommitUnavailableForTesting(previousLease)
        let replacementUnlock = await vault.unlockSignerForTesting(reason: "During metadata failure")
        let replacementAccess = try XCTUnwrap(replacementUnlock)
        try await assertSigningAccessForTesting(replacementAccess, walletID: "mnemonic-wallet", account: replacement.account, expectedSuccess: true)

        for _ in 0..<2 {
            let previousFailures = synchronizationFailures.value
            await host.reconcile()
            await host.waitForReconciliation()
            XCTAssertGreaterThan(synchronizationFailures.value, previousFailures)
            XCTAssertEqual(mutations.value, 1)
            XCTAssertEqual(stores.value, 2)
            XCTAssertEqual(vault.reviewCatalog()?.identity, current)
            XCTAssertEqual(try Data(contentsOf: url), envelope)
            XCTAssertEqual(defaults.data(
                forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
            ), metadata)
        }

        rejectSynchronization.value = false
        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(mutations.value, 1)
        XCTAssertEqual(stores.value, 2)
        XCTAssertEqual(vault.reviewCatalog()?.identity, current)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        let recoveredUnlock = await vault.unlockSignerForTesting(reason: "After metadata recovery")
        let recoveredAccess = try XCTUnwrap(recoveredUnlock)
        try await assertSigningAccessForTesting(recoveredAccess, walletID: "mnemonic-wallet", account: replacement.account, expectedSuccess: true)
        XCTAssertFalse(keys.keys.keys.contains { $0.generation == originalIdentity.generation })

        let replayedLease = await previousAccessSession.takeCommit()
        assertWalletCommitUnavailableForTesting(replayedLease)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationImmediatelyRecoversAfterTransientMetadataSynchronizationFailure()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = try fixture()
        let replacement = try mnemonicFixture()
        let source = LockedTestValue(original.source)
        let failNextSynchronization = LockedTestValue(false)
        let synchronizationFailures = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { value in
                if failNextSynchronization.value {
                    failNextSynchronization.value = false
                    synchronizationFailures.withValue { $0 += 1 }
                    return false
                }
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let originalUnlock = await vault.unlockSignerForTesting(reason: "Before mutation")
        let previousAccess = try XCTUnwrap(originalUnlock)
        let previousAccessSession = try await boundWalletSigningSessionForTesting(previousAccess)
        failNextSynchronization.value = true
        let mutations = LockedTestValue(0)

        let result = try await host.performSourceMutation(preparing: {}) { _ in
            mutations.withValue { $0 += 1 }
            XCTAssertTrue(keys.keys.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), Data())
            source.value = replacement.source
            return "saved"
        }

        XCTAssertEqual(result, "saved")
        XCTAssertEqual(mutations.value, 1)
        await host.waitForReconciliation()
        XCTAssertEqual(synchronizationFailures.value, 1)
        XCTAssertEqual(stores.value, 2)
        let current = try XCTUnwrap(vault.reviewCatalog()?.identity)
        XCTAssertNotEqual(current.generation, first.generation)
        XCTAssertNotEqual(current.catalogData, first.catalogData)
        XCTAssertNotNil(defaults.data(forKey: "SafariApprovalVault.hostPublicationMetadata.v1"))
        XCTAssertFalse(keys.keys.keys.contains { $0.generation == first.generation })

        let previousLease = await previousAccessSession.takeCommit()
        assertWalletCommitUnavailableForTesting(previousLease)
        let replacementUnlock = await vault.unlockSignerForTesting(reason: "After mutation")
        let access = try XCTUnwrap(replacementUnlock)
        try await assertSigningAccessForTesting(access, walletID: "mnemonic-wallet", account: replacement.account, expectedSuccess: true)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testSourceMutationRevokesCachedVaultEvenWithoutReconciliation()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue<SafariApprovalSourceSnapshot?>(try fixture().source)
        let synchronizationAttempts = LockedTestValue(0)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { value in
                synchronizationAttempts.withValue { $0 += 1 }
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let cachedEnvelope = try Data(contentsOf: url)
        let unlocked = await vault.unlockSignerForTesting(reason: "Before mutation")
        let priorAccess = try XCTUnwrap(unlocked)
        let priorAccessSession = try await boundWalletSigningSessionForTesting(priorAccess)
        let attemptsBeforeRevocation = synchronizationAttempts.value
        reconciliationQueue.suspend()
        defer { reconciliationQueue.resume() }

        keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
        do {
            try await host.performSourceMutation(preparing: {}) { _ in
                XCTFail("Source mutation must not run if key revocation fails")
                source.value = nil
            }
            XCTFail("Invalidation must fail")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertNotNil(source.value)
        XCTAssertEqual(synchronizationAttempts.value, attemptsBeforeRevocation)

        keys.removeError = nil
        do {
            try await host.performSourceMutation(preparing: {}) { _ in
                XCTAssertTrue(keys.keys.isEmpty)
                source.value = nil
                throw SafariApprovalVault.Error.unavailable
            }
            XCTFail("Source mutation must fail")
        } catch {
            XCTAssertEqual(error as? SafariApprovalVault.Error, .unavailable)
        }
        XCTAssertNil(source.value)
        try cachedEnvelope.write(to: url, options: .atomic)

        XCTAssertNil(vault.reviewCatalog())
        let replayedAccess = await vault.unlockSignerForTesting(reason: "After mutation")
        XCTAssertNil(replayedAccess)

        let priorLease = await priorAccessSession.takeCommit()
        assertWalletCommitUnavailableForTesting(priorLease)
    }
#endif

#if os(iOS) || os(visionOS)
    @MainActor
    func testPublicationRevokesOldKeysBeforeSourceMutation()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let events = LockedTestValue([String]())
        keys.onStore = { _ in events.withValue { $0.append("store") } }
        keys.onRemove = { events.withValue { $0.append("delete") } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 14, count: 32)) },
            fileIO: .init(replace: { data, destination in
                events.withValue { $0.append(data.isEmpty ? "tombstone" : "envelope") }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            synchronizeDefaults: { value in
                events.withValue { $0.append("metadata") }
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        events.withValue { $0.removeAll() }

        try await host.performSourceMutation(preparing: {}) { _ in
            events.withValue { $0.append("source") }
            XCTAssertNil(vault.reviewCatalog())
        }
        await host.waitForReconciliation()

        let sourceIndex = try XCTUnwrap(events.value.firstIndex(of: "source"))
        let firstDeletionIndex = try XCTUnwrap(events.value.firstIndex(of: "delete"))
        let storeIndex = try XCTUnwrap(events.value.firstIndex(of: "store"))
        let envelopeIndex = try XCTUnwrap(events.value.firstIndex(of: "envelope"))
        let metadataIndex = try XCTUnwrap(events.value.lastIndex(of: "metadata"))
        let lastDeletionIndex = try XCTUnwrap(events.value.lastIndex(of: "delete"))
        XCTAssertEqual(events.value.first, "tombstone")
        XCTAssertLessThan(firstDeletionIndex, sourceIndex)
        XCTAssertLessThan(sourceIndex, storeIndex)
        XCTAssertLessThan(storeIndex, envelopeIndex)
        XCTAssertLessThan(envelopeIndex, metadataIndex)
        XCTAssertLessThan(lastDeletionIndex, storeIndex)
        XCTAssertEqual(keys.keys.count, 1)
        XCTAssertNotNil(vault.reviewCatalog())
    }
#endif

#if os(iOS) || os(visionOS)
    func testPublicationStoreFailureStaysUnavailableAndRecovers() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 15, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        try source.withValue { try reformatStoredKey(in: &$0) }
        keys.storeError = SafariApprovalVault.Error.keychainFailure(errSecIO)

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertTrue(keys.keys.isEmpty)
        keys.storeError = nil
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    func testPublicationEnvelopeWriteFailureStaysUnavailableAndRecovers()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let rejectEnvelope = LockedTestValue(false)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 16, count: 32)) },
            fileIO: .init(replace: { data, destination in
                if rejectEnvelope.value && !data.isEmpty {
                    throw CocoaError(.fileWriteUnknown)
                }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let cachedEnvelope = try Data(contentsOf: url)
        try source.withValue { try reformatStoredKey(in: &$0) }
        rejectEnvelope.value = true

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertTrue(keys.keys.isEmpty)
        try cachedEnvelope.write(to: url, options: .atomic)
        XCTAssertNil(vault.reviewCatalog())
        let replayedAccess = await vault.unlockSignerForTesting(reason: "After publication failure")
        XCTAssertNil(replayedAccess)
        rejectEnvelope.value = false
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    func testFailedFailClosedTombstoneRetiresApprovalKeysAsFallback() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let rejectTombstone = LockedTestValue(false)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 20, count: 32)) },
            fileIO: .init(replace: { data, destination in
                if rejectTombstone.value && data.isEmpty {
                    throw CocoaError(.fileWriteUnknown)
                }
                try SafariApprovalVault.FileIO.live.replace(data, destination)
            })
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertEqual(keys.keys.count, 1)
        try source.withValue { try reformatStoredKey(in: &$0) }
        rejectTombstone.value = true

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        rejectTombstone.value = false
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    func testInitialPublicationSurvivesMetadataFailureAndSynchronizesWithoutRotation()
        async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        keys.onStore = { _ in stores.withValue { $0 += 1 } }
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try fixture()
        let rejectSynchronization = LockedTestValue(true)
        let synchronizedMetadata = LockedTestValue<Data?>(nil)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            synchronizeDefaults: { value in
                guard !rejectSynchronization.value else { return false }
                synchronizedMetadata.value = value.object(
                    forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
                ) as? Data
                return value.synchronize()
            },
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { fixture.source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let initial = try XCTUnwrap(vault.reviewCatalog()?.identity)
        let envelope = try Data(contentsOf: url)
        let metadata = try XCTUnwrap(defaults.data(
            forKey: "SafariApprovalVault.hostPublicationMetadata.v1"
        ))
        let unlocked = await vault.unlockSignerForTesting(reason: "During metadata failure")
        let access = try XCTUnwrap(unlocked)
        let signingValue = try await assertSigningAccessForTesting(access, walletID: "wallet", account: fixture.account, expectedSuccess: true)
        let signing = try XCTUnwrap(signingValue)
        XCTAssertNil(synchronizedMetadata.value)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertEqual(stores.value, 1)
        XCTAssertEqual(vault.reviewCatalog()?.identity, initial)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        XCTAssertTrue(keys.keys.keys.contains { $0.generation == initial.generation })

        rejectSynchronization.value = false
        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(synchronizedMetadata.value, metadata)
        XCTAssertEqual(stores.value, 1)
        XCTAssertEqual(vault.reviewCatalog()?.identity, initial)
        XCTAssertEqual(try Data(contentsOf: url), envelope)
        let committed = await signing.takeCommit()
        let lease = try walletCommitLeaseForTesting(committed)
        lease.release()
    }
#endif

#if os(iOS) || os(visionOS)
    func testPublicationDeletionFailureStaysUnavailableAndRecovers() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 18, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = LockedTestValue(try fixture().source)
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(
                key: integrityKey
            ),
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.value.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        try source.withValue { try reformatStoredKey(in: &$0) }
        keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertEqual(keys.keys.count, 1)
        keys.removeError = nil
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

#if os(iOS) || os(visionOS)
    private func temporaryVaultURL() throws -> URL {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("vault")
    }

    private func damagedWallet(_ data: Data, corruptIV: Bool = false) throws -> Data {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var crypto = try XCTUnwrap(json["crypto"] as? [String: Any])
        if corruptIV { crypto["cipherparams"] = ["iv": String(repeating: "00", count: 16)] }
        else { crypto["mac"] = String(repeating: "00", count: 32) }
        json["crypto"] = crypto
        return try JSONSerialization.data(withJSONObject: json)
    }

    private func startForegroundVault(
        at url: URL,
        records: [String: Data] = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture],
        password: Data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword,
        keys: MemoryApprovalKeyStore = MemoryApprovalKeyStore(),
        integrityKeys: MemoryApprovalIntegrityKeyStore? = nil,
        defaults: MetadataPreferenceStorage = MetadataPreferenceStorage(),
        backgroundTask: @escaping SafariApprovalVaultHost.BackgroundTask = { _ in {} },
        waitToReconcile: @escaping @Sendable () async -> Void = {},
        waitForRetry: @escaping @Sendable () async throws -> Void = { throw CancellationError() },
        afterWalletRead: @escaping @Sendable () -> Void = {},
        passwordReadError: @escaping @Sendable () -> OSStatus? = { nil },
        afterPasswordRead: @escaping @Sendable (OSStatus) -> Void = { _ in },
        beforeInventoryRead: @escaping @Sendable () -> Void = {}
    ) async -> (WalletsManager, KeychainCopyMatchingStub, SafariApprovalVault, SafariApprovalVaultHost) {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = password
        reader.attributes = records.keys.sorted().map { reader.walletAttributes(id: $0) }
        reader.walletData = records
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true { beforeInventoryRead() }
            let key = (query as NSDictionary)[kSecAttrAccount as String] as? String
            if key == "org.lil.wallet.password", let error = passwordReadError() { return error }
            let status = reader.copyMatching(query, result)
            if key == "org.lil.wallet.password" { afterPasswordRead(status) }
            if key?.hasPrefix("org.lil.wallet.wallet.") == true { afterWalletRead() }
            return status
        }))
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: defaults,
            integrityKeyStore: integrityKeys ?? MemoryApprovalIntegrityKeyStore(key: integrityKey),
            notificationCenter: NotificationCenter(), waitToReconcile: waitToReconcile, waitForReconciliationRetry: waitForRetry,
            sourceSnapshot: manager.makeSafariApprovalSourceReader()
        )
        manager.approvalVaultHost = host
        await assertWalletReload(manager)
        await host.start(backgroundTask: backgroundTask, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        return (manager, reader, vault, host)
    }

    func testPreviewDecodeFailureRetiresPublicationEvenWhenEnumerationFails() async throws {
        enum Operation: CaseIterable { case open, page, reload }
        for operation in Operation.allCases {
            let keys = MemoryApprovalKeyStore()
            let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
                records: ["wallet": WalletCoreProxyTestVectors.ownedMnemonicWalletJSON],
                password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys)
            let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
            let account = try XCTUnwrap(wallet.accounts.first)
            let access = manager.accessForTesting()
            let preview = operation == .open ? nil : try await manager.previewSession(wallet: wallet, access: access)
            defer { preview?.invalidate() }
            XCTAssertNotNil(vault.reviewCatalog())
            XCTAssertFalse(keys.keys.isEmpty)
            reader.attributesStatus = errSecIO
            reader.walletReadStatuses[wallet.id] = errSecDecode

            switch operation {
            case .open:
                do {
                    _ = try await manager.previewSession(wallet: wallet, access: access)
                    XCTFail("Corrupt wallet opened a preview")
                } catch WalletsManager.Error.accountSourceChanged {}
            case .page:
                do {
                    _ = try await preview?.previewAccounts(page: 1)
                    XCTFail("Corrupt wallet returned a page")
                } catch is CancellationError {}
            case .reload:
                await assertWalletReload(manager, succeeds: false)
            }

            await host.waitForReconciliation()
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
        }
    }

    func testPreviewAccountRemovalRetiresSafariPublicationWhenEnumerationFails() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let keys = MemoryApprovalKeyStore()
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            records: ["wallet": Vectors.ownedMnemonicWalletJSON], password: Vectors.walletCoreJSONMnemonicPassword, keys: keys)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let preview = try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
        defer { preview.invalidate() }
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: Vectors.ownedMnemonicWalletJSON))
        key.removeAccountForCoin(coin: .ethereum)
        reader.walletData[wallet.id] = try XCTUnwrap(key.exportJSON())
        reader.attributesStatus = errSecIO
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertFalse(keys.keys.isEmpty)

        await assertWalletReload(manager, succeeds: false)
        await host.waitForReconciliation()

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertTrue(preview.isActive)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testPreviewRemovalJoinsReloadEvenWhenVaultRetirementFinishesAfterPublication() async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let allow = LockedTestValue(true)
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: ["wallet": WalletCoreProxyTestVectors.ownedMnemonicWalletJSON],
            password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys,
            backgroundTask: { _ in
                guard allow.value else { return nil }
                return {}
            })
        let wallet = try XCTUnwrap(manager.wallets.first)
        let validity = manager.repository.validity
        let initial = validity.snapshot.externalChangeRevision
        let retirements = LockedTestValue(0)
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal(); resume.signal() }
        keys.onRemove = {
            guard retirements.increment() <= 2 else { return }
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
        }
        allow.value = false
        reader.attributes = []
        reader.walletData = [:]
        let reload = Task { await manager.reloadFromStore() }
        await expectEventually { retirements.value == 1 }
        let preview = Task { try await manager.previewSession(wallet: wallet, access: manager.accessForTesting()) }
        await expectEventually { validity.snapshot.externalChangeRevision > initial }
        resume.signal()
        await expectEventually { manager.wallets.isEmpty }
        let published = validity.snapshot.inventoryRevision
        resume.signal()

        do {
            _ = try await preview.value
            XCTFail("A removed wallet returned a preview")
        } catch WalletsManager.Error.accountSourceChanged {}
        let loaded = await reload.value
        await host.waitForReconciliation()
        XCTAssertTrue(loaded)
        XCTAssertEqual(validity.snapshot.inventoryRevision, published)
        XCTAssertNotNil(manager.reviewCatalog())
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testBackupCopyRetiresRemovedWalletAndRestoresSafariForRemainingWallet() async throws {
        enum Scenario: CaseIterable { case permitted, denied, deniedWithMissingEnvelope }
        let records = try orderedFixture().source.wallets
        for scenario in Scenario.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let allow = LockedTestValue(true)
            let (manager, reader, vault, host) = await startForegroundVault(at: url,
                records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
                password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys,
                backgroundTask: { _ in
                    guard allow.value else { return nil }
                    return {}
                })
            let wallet = try XCTUnwrap(manager.currentWallet(id: "z-wallet"))
            let original = try XCTUnwrap(vault.reviewCatalog())
            XCTAssertEqual(original.orderedAccounts.map(\.walletId), ["a-wallet", "z-wallet", "z-wallet"])
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
            let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            defer { secret.invalidate() }

            if scenario == .deniedWithMissingEnvelope { try FileManager.default.removeItem(at: url) }
            allow.value = scenario == .permitted
            reader.walletData[wallet.id] = nil
            reader.attributes = [reader.walletAttributes(id: "a-wallet")]
            let valid = try await manager.validateCurrentExport(secret)
            XCTAssertFalse(valid)
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["a-wallet"])
            await host.waitForReconciliation()
            if scenario != .permitted {
                XCTAssertNil(vault.reviewCatalog())
                XCTAssertTrue(keys.keys.isEmpty)
                XCTAssertTrue(host.needsRecovery)
                allow.value = true
                await assertWalletReload(manager)
                await host.waitForReconciliation()
            }
            let restored = try XCTUnwrap(vault.reviewCatalog())
            XCTAssertFalse(host.needsRecovery)
            XCTAssertNotEqual(restored.identity.generation, original.identity.generation)
            XCTAssertEqual(restored.orderedAccounts, original.orderedAccounts.filter { $0.walletId == "a-wallet" })
            XCTAssertEqual(keys.keys.keys.map(\.account.walletID), ["a-wallet"])
        }
    }

    func testBackupExportReconcilesReadableReplacementInSafariWithoutForegroundReload() async throws {
        let url = try temporaryVaultURL()
        let records = try orderedFixture().source.wallets
        let password = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let keys = MemoryApprovalKeyStore()
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
            password: password, keys: keys)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "a-wallet"))
        let original = try XCTUnwrap(vault.reviewCatalog())
        let account = try XCTUnwrap(wallet.accounts.first)
        let old = WalletAccountDescriptor(walletID: wallet.id, account: account)
        XCTAssertEqual(original.availability(of: old), .available)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let replacement = try XCTUnwrap(WalletStoredKey.importPrivateKey(privateKey: Data(repeating: 2, count: 32),
            name: "", password: password, coin: .ethereum))
        reader.walletData[wallet.id] = try XCTUnwrap(replacement.exportJSON())
        do {
            _ = try await manager.exportPrivateKey(wallet: wallet, account: account, authorization: grant)
            XCTFail("Backup accepted a replacement wallet")
        } catch WalletsManager.Error.keychainAccessFailure {}
        await host.waitForReconciliation()
        let restored = try XCTUnwrap(vault.reviewCatalog())
        let current = WalletAccountDescriptor(walletID: wallet.id, account: try XCTUnwrap(replacement.account(index: 0)))
        XCTAssertEqual(restored.availability(of: old), .removed)
        XCTAssertEqual(restored.availability(of: current), .available)
        XCTAssertEqual(restored.knownAccounts, original.knownAccounts.subtracting([old]).union([current]))
        XCTAssertEqual(Set(keys.keys.keys.map(\.account)), restored.knownAccounts)
    }

    func testStaleBackupPreservesAnAlreadyPublishedAccountEdit() async throws {
        try await assertNewerPublicationSurvivesAccountEdit(.immediate)
    }

    func testQueuedRetirementPreservesAnAccountEditPublishedBeforeRetry() async throws {
        try await assertNewerPublicationSurvivesAccountEdit(.queued)
    }

    func testMergedRetirementsPreserveAnAccountEditAndExcludeTheUnreadableSibling() async throws {
        try await assertNewerPublicationSurvivesAccountEdit(.merged)
    }

    func testMergedRetirementsPreserveARepublishedSiblingAfterVerifiedRecovery() async throws {
        try await assertNewerPublicationSurvivesAccountEdit(.recovered)
    }

    private enum RetirementScenario { case immediate, queued, merged, recovered }

    private func assertNewerPublicationSurvivesAccountEdit(_ scenario: RetirementScenario) async throws {
        let url = try temporaryVaultURL()
        let records = try orderedFixture().source.wallets
        let password = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let keys = MemoryApprovalKeyStore()
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let defaults = MetadataPreferenceStorage()
        let allow = LockedTestValue(true)
        let retryStarted = LockedTestValue(false)
        let scheduled = LockedTestValue(false)
        let retry = TestGate<Void>()
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
            password: password, keys: keys, integrityKeys: integrity, defaults: defaults,
            backgroundTask: { _ in
                guard allow.value else { return nil }
                return {}
            }, waitToReconcile: {
                if !allow.value { retryStarted.value = true }
            }, waitForRetry: {
                scheduled.value = true
                await retry.wait()
            })
        let wallet = try XCTUnwrap(manager.currentWallet(id: "z-wallet"))
        let original = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(original.orderedAccounts.map(\.walletId), ["a-wallet", "z-wallet", "z-wallet"])
        let sibling = try XCTUnwrap(original.knownAccounts.first { $0.walletID == "a-wallet" })
        XCTAssertEqual(original.availability(of: sibling), .available)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let credentials = WalletCredentials(keychain: Keychain(copyMatching: reader.copyMatching), messages: .testingEnglish,
            authorityID: manager.authorityID, vaultHost: host)
        let grant = try XCTUnwrap(credentials.verify(password: String(decoding: password, as: UTF8.self), challenge: challenge))
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
        defer { secret.invalidate() }

        let edited = try XCTUnwrap(WalletStoredKey.importJSON(json: XCTUnwrap(reader.walletData[wallet.id])))
        edited.removeAccountForCoin(coin: .ethereum)
        reader.walletData[wallet.id] = try XCTUnwrap(edited.exportJSON())
        if scenario != .immediate {
            let lease = try vault.acquireCoordinationLease()
            defer { lease.release() }
            await host.sourceDidChange(.wallets([wallet.id]), from: manager.repository)
            await expectEventually { scheduled.value }
            if scenario == .merged || scenario == .recovered {
                let originalData = try XCTUnwrap(reader.walletData[sibling.walletID])
                reader.walletData[sibling.walletID] = try damagedWallet(originalData)
                await manager.retryWalletLoad()
                XCTAssertTrue(manager.isWalletUnreadable(try XCTUnwrap(manager.currentWallet(id: sibling.walletID))))
                if scenario == .recovered {
                    reader.walletData[sibling.walletID] = originalData
                    await manager.retryWalletLoad()
                    XCTAssertTrue(manager.canEdit(try XCTUnwrap(manager.currentWallet(id: sibling.walletID))))
                }
            }
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
            lease.release()
            let writer = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
                notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
            await writer.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await writer.waitForReconciliation()
        } else {
            await manager.retryWalletLoad()
        }
        let fresh = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertNotEqual(fresh.identity.generation, original.identity.generation)
        XCTAssertEqual(fresh.knownAccounts, original.knownAccounts.filter { $0.walletID != wallet.id || $0.coin != .ethereum })
        XCTAssertEqual(fresh.availability(of: sibling), scenario == .merged ? .unavailable : .available)
        XCTAssertEqual(fresh.orderedAccounts, original.orderedAccounts.filter {
            $0.walletId == wallet.id ? $0.account.coin != .ethereum : scenario != .merged
        })
        let publishedKeys = keys.keys
        let availableAccounts = scenario == .merged ? fresh.knownAccounts.subtracting([sibling]) : fresh.knownAccounts
        XCTAssertEqual(Set(publishedKeys.keys.map(\.account)), availableAccounts)
        allow.value = false
        if scenario != .immediate {
            retry.resolve(())
            await expectEventually { retryStarted.value }
            await host.waitForReconciliation()
            XCTAssertEqual(vault.reviewCatalog()?.identity, fresh.identity)
            XCTAssertEqual(keys.keys, publishedKeys)
        }
        XCTAssertNil(secret.activeBinding(in: manager.repository.validity))
        XCTAssertTrue(secret.isInvalidated)
        let valid = try await manager.validateCurrentExport(secret)
        XCTAssertFalse(valid)
        XCTAssertFalse(secret.withText { _ in XCTFail("The old backup survived the account edit") })
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, fresh.identity)
        XCTAssertEqual(keys.keys, publishedKeys)
    }

    func testFailedMutationPreservesPublicationVerifiedAgainBeforeLeaseRelease() async throws {
        try await assertRetirementAfterFailedMutation(.reverified, cancelled: false)
    }

    func testCancelledMutationChecksLatestEvidenceBeforeRetiringPublication() async throws {
        for state in MutationRecoveryState.allCases {
            try await assertRetirementAfterFailedMutation(state, cancelled: true)
        }
    }

    private enum MutationRecoveryState: CaseIterable, Sendable { case reverified, unresolved, changedAfterVerification }

    private func assertRetirementAfterFailedMutation(_ state: MutationRecoveryState, cancelled: Bool) async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let allow = LockedTestValue(true)
        let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys, backgroundTask: { _ in
            guard allow.value else { return nil }
            return {}
        })
        let repository = manager.repository
        let publication = try XCTUnwrap(vault.reviewCatalog())
        let publishedKeys = keys.keys
        XCTAssertFalse(publishedKeys.isEmpty)
        allow.value = false

        let mutation = Task {
            try await host.performSourceMutation(checking: repository) { _ -> Void in
                reader.walletReadStatuses["wallet"] = errSecDecode
                guard case .failed = await repository.load().result else { return XCTFail("Expected a failed read") }
                XCTAssertTrue(repository.validity.snapshot.hasUnresolvedCorruption)
                reader.walletReadStatuses = [:]
                if state != .unresolved {
                    guard case .loaded = await repository.load().result else { return XCTFail("Expected a successful retry") }
                    XCTAssertFalse(repository.validity.snapshot.hasUnresolvedCorruption)
                }
                if state == .changedAfterVerification {
                    reader.walletData["wallet"] = try XCTUnwrap(reader.walletData["wallet"]) + Data([32])
                }
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                throw WalletsManager.LoadFailure.corrupt
            }
        }
        do {
            try await mutation.value
            XCTFail("The failed mutation should report its original error")
        } catch WalletsManager.LoadFailure.corrupt {}

        XCTAssertEqual(mutation.isCancelled, cancelled)
        await host.waitForReconciliation()
        if state == .reverified {
            XCTAssertEqual(vault.reviewCatalog()?.identity, publication.identity)
            XCTAssertEqual(keys.keys, publishedKeys)
        } else {
            XCTAssertNil(vault.reviewCatalog(), "\(state)")
            XCTAssertTrue(keys.keys.isEmpty, "\(state)")
        }
    }

    func testRestoringTheSameCredentialDoesNotPreserveItsOldPublication() async throws {
        let keys = MemoryApprovalKeyStore()
        let allowPublication = LockedTestValue(true)
        let retry = TestGate<Void>()
        let scheduled = expectation(description: "Credential retirement waits for the lease")
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            keys: keys, backgroundTask: { _ in
                guard allowPublication.value else { return nil }
                return {}
            }, waitForRetry: {
                scheduled.fulfill()
                await retry.wait()
            })
        let original = try XCTUnwrap(vault.reviewCatalog())
        let password = reader.passwordData
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        reader.passwordData = nil
        await host.sourceDidChange(.credential, from: manager.repository)
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

        reader.passwordData = password
        allowPublication.value = false
        lease.release()
        retry.resolve(())
        await expectEventually(timeout: 3) { keys.keys.isEmpty }
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(host.needsRecovery)
    }

    func testComparisonCredentialChangeCannotPreserveTheOriginalPublication() async throws {
        let keys = MemoryApprovalKeyStore()
        let allowPublication = LockedTestValue(true)
        let retry = TestGate<Void>()
        let scheduled = expectation(description: "Retirement waits for the lease")
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            keys: keys, backgroundTask: { _ in
                guard allowPublication.value else { return nil }
                return {}
            }, waitForRetry: {
                scheduled.fulfill()
                await retry.wait()
            })
        let original = try XCTUnwrap(vault.reviewCatalog())
        let password = reader.passwordData
        reader.passwordData = Data("replacement password".utf8)
        guard case .loaded = await manager.repository.load().result else {
            return XCTFail("A credential replacement should leave the inventory readable")
        }

        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        await host.sourceDidChange(.wallets(["unrelated"]), from: manager.repository)
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

        reader.passwordData = password
        allowPublication.value = false
        lease.release()
        retry.resolve(())
        await expectEventually(timeout: 3) { keys.keys.isEmpty }
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(host.needsRecovery)
    }

    func testCredentialLossCannotBeHiddenByMergedCorruption() async throws {
        let keys = MemoryApprovalKeyStore()
        let allowPublication = LockedTestValue(true)
        let retry = TestGate<Void>()
        let scheduled = expectation(description: "Corruption retirement waits for the lease")
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            keys: keys, backgroundTask: { _ in
                guard allowPublication.value else { return nil }
                return {}
            }, waitForRetry: {
                scheduled.fulfill()
                await retry.wait()
            })
        let original = try XCTUnwrap(vault.reviewCatalog())
        let password = reader.passwordData
        reader.attributes.append(reader.walletAttributes(id: "wallet"))
        guard case .failed = await manager.repository.load().result else {
            return XCTFail("Duplicate wallet IDs should fail the read")
        }
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        guard case .loaded = await manager.repository.load().result else {
            return XCTFail("The repaired wallet should load")
        }
        XCTAssertFalse(manager.repository.validity.snapshot.hasUnresolvedCorruption)

        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        await host.retire(.corrupt, from: manager.repository)
        await fulfillment(of: [scheduled], timeout: 3)
        reader.passwordData = nil
        await host.sourceDidChange(.credential, from: manager.repository)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

        reader.passwordData = password
        allowPublication.value = false
        lease.release()
        retry.resolve(())
        await expectEventually(timeout: 3) { keys.keys.isEmpty }
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(host.needsRecovery)
    }

    func testOneReadReportsCredentialChangeAlongsideCorruptWalletData() async throws {
        let records = try orderedFixture().source.wallets
        let keys = MemoryApprovalKeyStore()
        let allowPublication = LockedTestValue(true)
        let retry = TestGate<Void>()
        let scheduled = expectation(description: "Corrupt inventory retirement waits for the lease")
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
            password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword,
            keys: keys, backgroundTask: { _ in
                guard allowPublication.value else { return nil }
                return {}
            }, waitForRetry: {
                scheduled.fulfill()
                await retry.wait()
            })
        let originalRecords = reader.walletData
        let originalPassword = reader.passwordData
        let sampledDigest = host.publicationDigestForObservation()
        let originalDigest = try XCTUnwrap(sampledDigest)
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        reader.walletData["z-wallet"] = Data()
        reader.passwordData = Data("replacement password".utf8)
        let observation: WalletRepository.VaultObservation
        do {
            var source = try await manager.makeSafariApprovalSourceReader()()
            source?.resetSecrets()
            return XCTFail("The corrupt wallet should fail the read")
        } catch let interrupted as WalletRepository.InterruptedVaultRead {
            guard interrupted.observation.change.foundCorruption else {
                return XCTFail("Corruption should be reported")
            }
            observation = interrupted.observation
        }
        XCTAssertTrue(observation.change.credentialChanged)
        await host.sourceDidChange(observation.change, from: manager.repository,
                                   originalEnvelopeDigest: originalDigest)
        await fulfillment(of: [scheduled], timeout: 3)

        reader.walletData = originalRecords
        reader.passwordData = originalPassword
        guard case .loaded = await manager.repository.load().result else {
            return XCTFail("The repaired inventory should load")
        }
        allowPublication.value = false
        lease.release()
        retry.resolve(())
        await expectEventually(timeout: 3) { keys.keys.isEmpty }
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(host.needsRecovery)

        reader.walletData["z-wallet"] = Data()
        reader.passwordData = Data("replacement password".utf8)
        let nativeRead = await manager.repository.load()
        guard case .failed = nativeRead.result else { return XCTFail("The corrupt inventory should fail again") }
        XCTAssertTrue(nativeRead.change.credentialChanged)

        reader.walletData["a-wallet"] = Data()
        reader.passwordData = nil
        let allCorrupt = await manager.repository.load()
        guard case .failed = allCorrupt.result else { return XCTFail("Every wallet should fail the read") }
        XCTAssertTrue(allCorrupt.change.credentialChanged)
    }

    func testLateCredentialReportPreservesAVerifiedNewerPublication() async throws {
        let keys = MemoryApprovalKeyStore()
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let defaults = MetadataPreferenceStorage()
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            keys: keys, integrityKeys: integrity, defaults: defaults)
        let original = try XCTUnwrap(vault.reviewCatalog())
        let observedDigest = host.publicationDigestForObservation()
        let originalDigest = try XCTUnwrap(observedDigest)
        let password = reader.passwordData
        reader.passwordData = nil
        guard case .loaded = await manager.repository.load().result else {
            return XCTFail("The wallet inventory should remain readable while the password is missing")
        }
        let digestAfterRead = host.publicationDigestForObservation()
        XCTAssertEqual(digestAfterRead, originalDigest)
        reader.passwordData = password
        reader.walletData["wallet"] = try XCTUnwrap(reader.walletData["wallet"]) + Data([32])

        let writer = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
            notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
        await writer.start(backgroundTask: { _ in {} },
            protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await writer.waitForReconciliation()
        let newer = try XCTUnwrap(vault.reviewCatalog())
        let publishedKeys = keys.keys
        XCTAssertNotEqual(newer.identity.generation, original.identity.generation)

        await host.sourceDidChange(.credential, from: manager.repository,
                                   originalEnvelopeDigest: originalDigest)
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, newer.identity)
        XCTAssertEqual(keys.keys, publishedKeys)
    }

    func testMergedRetirementUsesOnlyCredentialReportsToIdentifyTheOriginalPublication() async throws {
        enum Scenario: CaseIterable { case walletOnly, missingDigest, conflictingDigest, changedDuringComparison }
        let records = try orderedFixture().source.wallets
        let password = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        for scenario in Scenario.allCases {
            let keys = MemoryApprovalKeyStore()
            let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let defaults = MetadataPreferenceStorage()
            let allowPublication = LockedTestValue(true)
            let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
                records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
                password: password, keys: keys, integrityKeys: integrity, defaults: defaults, backgroundTask: { _ in
                    guard allowPublication.value else { return nil }
                    return {}
                })
            allowPublication.value = false
            let original = try XCTUnwrap(vault.reviewCatalog())
            let originalDigest = try XCTUnwrap(host.publicationDigestForObservation())
            let sibling = try XCTUnwrap(original.knownAccounts.first { $0.walletID == "a-wallet" })
            XCTAssertEqual(original.availability(of: sibling), .available)

            reader.passwordData = nil
            let missing = await manager.repository.load()
            XCTAssertTrue(missing.change.credentialChanged)
            let lease = try vault.acquireCoordinationLease()
            await host.sourceDidChange(missing.change, from: manager.repository, originalEnvelopeDigest: originalDigest)
            lease.release()
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

            reader.passwordData = password
            reader.walletData[sibling.walletID] = try damagedWallet(XCTUnwrap(reader.walletData[sibling.walletID]))
            let writer = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
                notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
            await writer.start(backgroundTask: { _ in {} },
                protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await writer.waitForReconciliation()
            let newer = try XCTUnwrap(vault.reviewCatalog())
            let newerDigest = try XCTUnwrap(host.publicationDigestForObservation())
            let publishedKeys = keys.keys
            XCTAssertNotEqual(newerDigest, originalDigest)
            XCTAssertNotEqual(newer.identity.generation, original.identity.generation)
            XCTAssertEqual(newer.availability(of: sibling), .unavailable)
            XCTAssertFalse(publishedKeys.isEmpty)

            if scenario == .changedDuringComparison {
                reader.passwordData = nil
                let changed = await manager.repository.load()
                XCTAssertTrue(changed.change.credentialChanged)
                reader.passwordData = password
            } else if scenario == .missingDigest || scenario == .conflictingDigest {
                let digest = scenario == .missingDigest ? nil : newerDigest
                let secondLease = try vault.acquireCoordinationLease()
                await host.sourceDidChange(.credential, from: manager.repository, originalEnvelopeDigest: digest)
                secondLease.release()
            }
            await host.retire(.wallets([sibling.walletID]), from: manager.repository)
            if scenario == .walletOnly {
                XCTAssertEqual(vault.reviewCatalog()?.identity, newer.identity)
                XCTAssertEqual(keys.keys, publishedKeys)
            } else {
                XCTAssertNil(vault.reviewCatalog(), "\(scenario)")
                XCTAssertTrue(keys.keys.isEmpty, "\(scenario)")
            }
        }
    }

    func testQueuedRetirementRequiresCurrentVerificationAndAMatchingPublication() async throws {
        enum Scenario: CaseIterable {
            case recovered, repairedCatalog, unavailableAfterRepair, unavailableCatalog, missingCheck, obsoleteCheck, obsoletePublication
        }
        for scenario in Scenario.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let allow = LockedTestValue(true)
            let scheduled = expectation(description: "Queued retirement for \(scenario)")
            let retry = TestGate<Void>()
            defer { retry.resolve(()) }
            let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys,
                backgroundTask: { _ in
                    guard allow.value else { return nil }
                    return {}
                }, waitForRetry: {
                    scheduled.fulfill()
                    await retry.wait()
                })
            let publication = try XCTUnwrap(vault.reviewCatalog())
            let publishedKeys = keys.keys
            let original = try XCTUnwrap(reader.walletData["wallet"])
            let password = reader.passwordData
            let lease = try vault.acquireCoordinationLease()
            defer { lease.release() }
            if scenario == .repairedCatalog || scenario == .unavailableAfterRepair || scenario == .unavailableCatalog {
                reader.walletData["wallet"] = Data()
                await assertWalletReload(manager, succeeds: false)
                XCTAssertEqual(manager.loadState, .failed(.corrupt))
            } else {
                reader.walletData["wallet"] = try damagedWallet(original)
                await assertWalletReload(manager)
                XCTAssertTrue(manager.isWalletUnreadable(try XCTUnwrap(manager.currentWallet(id: "wallet"))))
            }
            await fulfillment(of: [scheduled], timeout: 3)
            reader.walletData["wallet"] = original
            if scenario == .obsoleteCheck || scenario == .obsoletePublication {
                reader.walletData["wallet"] = original + Data([32])
            }
            if scenario == .missingCheck { reader.passwordData = nil }
            if scenario == .unavailableCatalog { reader.attributesStatus = errSecIO }
            await assertWalletReload(manager, succeeds: scenario != .unavailableCatalog)
            if scenario == .unavailableAfterRepair {
                reader.attributesStatus = errSecIO
                await assertWalletReload(manager, succeeds: false)
            }
            await host.waitForReconciliation()
            if scenario == .obsoleteCheck { reader.walletData["wallet"] = original }
            reader.passwordData = password
            reader.attributesStatus = errSecSuccess
            XCTAssertEqual(vault.reviewCatalog()?.identity, publication.identity)

            allow.value = false
            lease.release()
            await host.reconcile()
            await host.waitForReconciliation()
            if scenario == .recovered || scenario == .repairedCatalog || scenario == .unavailableAfterRepair {
                XCTAssertEqual(vault.reviewCatalog()?.identity, publication.identity, "\(scenario)")
                XCTAssertEqual(keys.keys, publishedKeys, "\(scenario)")
            } else {
                XCTAssertNil(vault.reviewCatalog(), "\(scenario)")
                XCTAssertTrue(keys.keys.isEmpty, "\(scenario)")
            }
        }
    }

    func testColdReloadRetiresUnreadableWalletBeforeReconciliationCanRun() async throws {
        enum Scenario: CaseIterable { case denied, expired, lockedIntegrityKey, missingEnvelope, malformedWallet, decodeFailure }
        for scenario in Scenario.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys,
                canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true })
            let source = try fixture().source
            try vault.publish(source: source, integrityKey: integrityKey)
            XCTAssertNotNil(vault.reviewCatalog())
            let envelope = try Data(contentsOf: url)
            if scenario == .missingEnvelope { try FileManager.default.removeItem(at: url) }
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": source.wallets[0].storedKeyJSON]
            reader.passwordData = Data("different credential".utf8)
            let corrupt = scenario == .malformedWallet || scenario == .decodeFailure
            if corrupt {
                reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
                reader.attributes.append(reader.walletAttributes(id: "healthy"))
                reader.walletData["healthy"] = source.wallets[0].storedKeyJSON
                if scenario == .decodeFailure { reader.walletReadStatuses["wallet"] = errSecDecode }
                else { reader.walletData["wallet"] = Data("broken".utf8) }
            }
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
                integrityKeyStore: integrity, notificationCenter: NotificationCenter(),
                sourceSnapshot: manager.makeSafariApprovalSourceReader())
            manager.approvalVaultHost = host
            if scenario == .lockedIntegrityKey {
                integrity.error = SafariApprovalVault.Error.keychainFailure(errSecInteractionNotAllowed)
            }
            await assertWalletReload(manager, succeeds: !corrupt)
            XCTAssertEqual(manager.offersWalletRecovery, corrupt)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
            let allow = LockedTestValue(false)
            await host.start(backgroundTask: { expire in
                if !allow.value {
                    if scenario == .expired { expire() }
                    else if scenario != .lockedIntegrityKey { return nil }
                }
                return {}
            }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            if scenario == .missingEnvelope { try envelope.write(to: url, options: .atomic) }
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
            guard case .unavailable = await vault.unlockResult(reason: "Approve", cancelTitle: "Cancel",
                scope: walletSigningScopeForTesting(approvedAccount: source.catalog.accounts[0])) else { return XCTFail("Stale signer unlocked") }
            if corrupt { continue }
            allow.value = true
            integrity.error = nil
            await manager.retryWalletLoad()
            let catalog = try XCTUnwrap(vault.reviewCatalog())
            XCTAssertTrue(catalog.orderedAccounts.isEmpty)
            XCTAssertEqual(catalog.knownAccounts, Set(source.catalog.accounts))
        }
    }

    func testUnreadableWalletRetirementWaitsForLeaseWithoutRequiringBackgroundActivity() async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
        try vault.publish(source: fixture().source, integrityKey: integrityKey)
        let lease = try vault.acquireCoordinationLease()
        defer { lease.release() }
        let retry = TestGate<Void>()
        defer { retry.resolve(()) }
        let scheduled = expectation(description: "Retry retirement after current approval")
        let retired = expectation(description: "Retire keys before any publication work")
        keys.onRemove = { retired.fulfill() }
        let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
            waitForReconciliationRetry: {
                scheduled.fulfill()
                await retry.wait()
            }, sourceSnapshot: { XCTFail("Unexpected reconciliation"); return nil })
        await host.retire(.wallets(["wallet"]))
        await fulfillment(of: [scheduled], timeout: 3)
        await host.retire(.wallets([]))
        await host.retire(.wallets(["other-wallet"]))
        XCTAssertNotNil(vault.reviewCatalog())
        lease.release()
        retry.resolve(())
        await fulfillment(of: [retired], timeout: 3)
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testReconciliationRestoresWalletExcludedByTransientPublicationFailureWithUnchangedSource() async throws {
        let url = try temporaryVaultURL()
        let source = try orderedFixture().source
        defer { source.password.invalidate() }
        let firstRead = source.copyForTesting()
        let reads = LockedTestValue(0)
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys, randomKey: {
            firstRead.password.invalidate()
            return try SecureRandom.secret(count: 32)
        })
        let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            notificationCenter: NotificationCenter(),
            sourceSnapshot: { reads.increment() == 1 ? firstRead : source.copyForTesting() })
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let partial = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(partial.orderedAccounts.map(\.walletId), ["z-wallet", "z-wallet"])
        XCTAssertEqual(try readEnvelope(at: url).excludedWalletIDs, ["a-wallet"])

        await host.reconcile()
        await host.waitForReconciliation()
        let restored = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(restored.identity.catalogData, partial.identity.catalogData)
        XCTAssertNotEqual(restored.identity.generation, partial.identity.generation)
        XCTAssertEqual(restored.orderedAccounts, source.catalog.accounts.map(\.specificAccount))
        XCTAssertEqual(keys.keys.count, source.catalog.accounts.count)
    }

    func testExpiredPartialPublicationRetiresStaleSignerAndPreservesVerifiedRecovery() async throws {
        let url = try temporaryVaultURL()
        let source = LockedTestValue(try orderedFixture().source)
        let account = try XCTUnwrap(source.value.catalog.accounts.first)
        let keys = MemoryApprovalKeyStore()
        let defaults = MetadataPreferenceStorage()
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let interrupt = LockedTestValue(false)
        let expired = LockedTestValue(false)
        let vault = SafariApprovalVault(fileURL: url, keyStore: keys,
            canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true },
            randomKey: {
                if interrupt.value {
                    expire.value?()
                    expired.value = true
                }
                return try SecureRandom.secret(count: 32)
            })
        func makeHost() -> SafariApprovalVaultHost {
            SafariApprovalVaultHost(vault: vault, defaults: defaults,
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                notificationCenter: NotificationCenter(), sourceSnapshot: { source.value.copyForTesting() })
        }
        let host = makeHost()
        await host.start(backgroundTask: { expiration in
            expire.value = expiration
            return {}
        }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.availability(of: account), .available)
        let originalEnvelope = try Data(contentsOf: url)
        let originalKeys = keys.keys
        try source.withValue { snapshot in
            snapshot.wallets[0].storedKeyJSON = try damagedWallet(snapshot.wallets[0].storedKeyJSON)
        }
        interrupt.value = true
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertTrue(expired.value)
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        try originalEnvelope.write(to: url, options: .atomic)
        XCTAssertNil(vault.reviewCatalog())
        guard case .unavailable = await vault.unlockResult(reason: "Approve", cancelTitle: "Cancel",
            scope: walletSigningScopeForTesting(approvedAccount: account)) else { return XCTFail("Stale signer unlocked") }

        interrupt.value = false
        await host.reconcile()
        await host.waitForReconciliation()
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(recovered.availability(of: account), .unavailable)
        XCTAssertEqual(recovered.orderedAccounts.count, 1)
        await host.retire(.wallets([account.walletID]))
        XCTAssertEqual(vault.reviewCatalog()?.identity, recovered.identity)
        source.withValue { $0.unavailableWalletIDs = [account.walletID] }
        let cold = makeHost()
        await cold.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await cold.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, recovered.identity)

        try originalEnvelope.write(to: url, options: .atomic)
        keys.keys = originalKeys
        source.withValue { $0.unavailableWalletIDs = [] }
        interrupt.value = true
        expired.value = false
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertTrue(expired.value)
        XCTAssertNil(vault.reviewCatalog())
    }

    func testHostPreservesUndecryptableWalletAndAllowsBackupImportAndSigning() async throws {
        try await assertBackupImportRestoresSigning(ownershipMismatch: false)
    }

    func testReimportSignsWithoutUnlockingTheMismatchedOriginalWallet() async throws {
        try await assertBackupImportRestoresSigning(ownershipMismatch: true)
    }

    private func assertBackupImportRestoresSigning(ownershipMismatch: Bool) async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = ownershipMismatch ? Vectors.walletCoreJSONMnemonicPassword : Data("new credential".utf8)
        reader.attributes = [reader.walletAttributes(id: "original")]
        let originalData = ownershipMismatch ? try damagedWallet(Vectors.ownedMnemonicWalletJSON, corruptIV: true)
                                             : Vectors.ownedMnemonicWalletJSON
        reader.walletData = ["original": originalData]
        let keychain = Keychain(copyMatching: reader.copyMatching, add: { query, _ in
            let query = query as NSDictionary
            let prefix = "org.lil.wallet.wallet."
            guard let name = query[kSecAttrAccount as String] as? String, name.hasPrefix(prefix),
                  let data = query[kSecValueData as String] as? Data else { return errSecParam }
            let id = String(name.dropFirst(prefix.count))
            guard reader.walletData[id] == nil else { return errSecDuplicateItem }
            reader.walletData[id] = data
            reader.attributes.append(reader.walletAttributes(id: id))
            return errSecSuccess
        }, update: { _, _ in XCTFail("Unexpected update"); return errSecParam },
           delete: { _ in XCTFail("Unexpected deletion"); return errSecParam })
        let manager = WalletsManager(keychain: keychain, walletSourceMutator: ExtensionRequestFileStore(
            rootURL: root, directoryBoundary: root, dependencies: .init(messages: .testingEnglish)))
        let keys = MemoryApprovalKeyStore()
        let generated = LockedTestValue(0)
        let vault = SafariApprovalVault(fileURL: root.appendingPathComponent("vault"), keyStore: keys,
            canEvaluateAuthentication: { _, _ in true }, authentication: { _, _, _ in true },
            randomKey: {
                generated.increment()
                return try SecureRandom.secret(count: 32)
            })
        let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
            integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
        manager.approvalVaultHost = host
        await assertWalletReload(manager)
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(manager.currentWallet(id: "original"))
        let originalAccount = try XCTUnwrap(original.accounts.first)
        XCTAssertTrue(manager.isWalletUnreadable(original))
        XCTAssertFalse(manager.canUsePublicAccount(originalAccount, wallet: original))
        XCTAssertFalse(manager.canExport(original))
        XCTAssertFalse(manager.canEdit(original))
        XCTAssertTrue(try XCTUnwrap(vault.reviewCatalog()).orderedAccounts.isEmpty)
        XCTAssertTrue(keys.keys.isEmpty)

        let restored = try await manager.addWallet(input: Vectors.walletCoreJSONMnemonic, inputPassword: nil,
                                                   access: manager.accessForTesting())
        await host.waitForReconciliation()
        XCTAssertNotEqual(original.id, restored.id)
        XCTAssertTrue(restored.hasAccountMatching(originalAccount))
        XCTAssertEqual(reader.walletData["original"], originalData)
        XCTAssertEqual(reader.walletData.count, 2)
        XCTAssertTrue(manager.canExport(restored))
        XCTAssertTrue(manager.isWalletUnreadable(original))
        let catalog = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(Set(catalog.orderedAccounts.map(\.walletId)), [restored.id])
        XCTAssertEqual(keys.keys.count, restored.accounts.count)
        let old = WalletAccountDescriptor(walletID: original.id, account: originalAccount)
        XCTAssertEqual(catalog.availability(of: old), .unavailable)
        guard case .unavailable = await vault.unlockResult(reason: "Approve", cancelTitle: "Cancel",
            scope: walletSigningScopeForTesting(approvedAccount: old)) else { return XCTFail("Excluded wallet unlocked") }
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
        let selected = try XCTUnwrap(catalog.orderedAccounts.first)
        let unlocked = await vault.unlockSignerForTesting(reason: "Approve")
        try await assertSigningAccessForTesting(XCTUnwrap(unlocked), walletID: restored.id, account: selected.account, expectedSuccess: true)

        let before = generated.value
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.identity, catalog.identity)
        XCTAssertEqual(generated.value, before)
        if ownershipMismatch {
            XCTAssertFalse(manager.canExport(original))
            XCTAssertEqual(reader.walletData["original"], originalData)
            XCTAssertEqual(Set(keys.keys.keys.map(\.account.walletID)), [restored.id])
            return
        }
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        keys.storeError = SafariApprovalVault.Error.keychainFailure(errSecAuthFailed)
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertFalse(manager.isWalletUnreadable(original))
        XCTAssertTrue(manager.isWalletUnreadable(restored))
        keys.storeError = nil
        await manager.retryWalletLoad()
        let repaired = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(repaired.orderedAccounts.map(\.walletId), ["original"])
        let records = reader.walletData
        do {
            try await manager.update(wallet: restored, removeAccounts: [originalAccount], access: manager.accessForTesting())
            XCTFail("An excluded wallet accepted a stale edit")
        } catch WalletsManager.Error.unreadableBackup {}
        XCTAssertEqual(reader.walletData, records)
        XCTAssertEqual(vault.reviewCatalog()?.identity, repaired.identity)
        XCTAssertEqual(reader.walletData["original"], Vectors.ownedMnemonicWalletJSON)
    }

    func testUnreadableWalletKeepsSolanaGrant() async throws {
        let url = try temporaryVaultURL()
        let (manager, reader, vault, host) = await startForegroundVault(at: url)
        let key = try XCTUnwrap(WalletStoredKey.importPrivateKey(privateKey: Data(repeating: 2, count: 32),
            name: "", password: Data("other password".utf8), coin: .solana))
        let account = try XCTUnwrap(key.account(index: 0))
        let descriptor = WalletAccountDescriptor(walletID: "sol", account: account)
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(descriptor)
        reader.attributes.append(reader.walletAttributes(id: "sol"))
        reader.walletData["sol"] = try XCTUnwrap(key.exportJSON())
        await manager.reloadForForeground()
        await host.waitForReconciliation()

        let snapshot = try fixture.enqueue(id: 701, name: "signMessage", provider: .solana,
            body: ["publicKey": account.address, "object": ["params": ["message": "01", "messageEncoding": "hex"]]])
        let admission = DappRequestAdmission(store: ExtensionBridge(store: fixture.store),
            requestProcessor: requestProcessorForTesting(), reviewCatalog: { vault.reviewCatalog() })
        let result = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(result, .approvalRequired)
        XCTAssertEqual(vault.reviewCatalog()?.availability(of: descriptor), .unavailable)
        guard case .snapshot(let after) = fixture.store.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Missing site authority") }
        XCTAssertEqual(after.solanaAccount, descriptor)

        let catalog = try XCTUnwrap(vault.reviewCatalog())
        let visible = try XCTUnwrap(catalog.orderedAccounts.first)
        let ethereum = WalletAccountDescriptor(walletID: visible.walletId, account: visible.account)
        try fixture.establishGrant(ethereum)
        let change = try fixture.enqueue(id: 702, name: "switchAccount", provider: .unknown, body: [:])
        let processor = requestProcessorForTesting()
        guard case .approval(let intent) = await processor.prepare(try XCTUnwrap(change.requestBinding), catalog: catalog),
              case .switchAccount(let action) = intent.action else { return XCTFail("Missing switch review") }
        XCTAssertEqual(action.selectedAccounts, [visible])
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAccounts(
            selection: .init(accounts: [ethereum], ethereumNetwork: AuthorityTestNetworks.withChainIdHex("0xa")), approvedAt: fixture.now))
        guard case .approved(let resolved) = await resolveApprovalForTesting(consent, refreshWalletCatalog: { catalog }),
              case .claimed(let claim) = fixture.store.execution.claim(handle: change.handle), claim.adoptForExecution(),
              case .authorized(let permit) = fixture.store.execution.authorize(claim: claim, approval: resolved),
              case .completed(let completion) = await processor.execute(permit: permit, signer: nil)
        else { return XCTFail("Expected network switch") }
        XCTAssertEqual(fixture.store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        guard case .snapshot(let changed) = fixture.store.configurationSnapshot(
            configurationKey: change.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Missing updated site authority") }
        XCTAssertEqual(changed.ethereumChainId, "0xa")
        XCTAssertEqual(changed.solanaAccount, descriptor)
    }

    func testBackupAvailabilityDoesNotDependOnVaultIntegrityKey() async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let (manager, reader, vault, host) = await startForegroundVault(at: url, integrityKeys: keys)
        reader.passwordData = Data("different".utf8)
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertTrue(try XCTUnwrap(vault.reviewCatalog()).orderedAccounts.isEmpty)
        keys.error = SafariApprovalVault.Error.keychainFailure(errSecDecode)
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        await manager.retryWalletLoad()
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        XCTAssertTrue(manager.canExport(wallet))
        let backup = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet, account: wallet.accounts.first)
        XCTAssertFalse(backup.isEmpty)
    }

    func testRecoveryAllowsAuthenticatedBackupAfterCredentialIsRestored() async throws {
        let url = try temporaryVaultURL()
        let (manager, reader, vault, host) = await startForegroundVault(at: url)
        reader.passwordData = Data("different".utf8)
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertTrue(try XCTUnwrap(vault.reviewCatalog()).orderedAccounts.isEmpty)

        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data("broken".utf8)
        await manager.retryWalletLoad()
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertTrue(manager.offersWalletRecovery)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first { $0.id == "wallet" })
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
        XCTAssertTrue(manager.canExport(wallet))
        let backup = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet, account: wallet.accounts.first)
        XCTAssertFalse(backup.isEmpty)
    }

    func testHostExcludesWalletsWithOwnershipMismatches() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let url = try temporaryVaultURL()
        let (manager, reader, vault, host) = await startForegroundVault(at: url)
        for (password, record) in [
            (Vectors.walletCoreJSONPrivateKeyPassword, try damagedWallet(Vectors.walletCoreJSONPrivateKeyFixture, corruptIV: true)),
            (Vectors.walletCoreJSONMnemonicPassword, Vectors.walletCoreJSONMnemonicFixture)
        ] {
            reader.passwordData = password
            reader.walletData["wallet"] = record
            await manager.reloadForForeground()
            await host.waitForReconciliation()
            let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
            let account = try XCTUnwrap(wallet.accounts.first)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            let catalog = try XCTUnwrap(vault.reviewCatalog())
            XCTAssertTrue(catalog.orderedAccounts.isEmpty)
            XCTAssertEqual(catalog.availability(of: .init(walletID: wallet.id, account: account)), .unavailable)
        }
    }

    func testLateMismatchRetiresEveryKeyForTheAffectedWalletAndPreservesHealthySiblings() async throws {
        let url = try temporaryVaultURL()
        var source = try orderedFixture().source
        defer { source.resetSecrets() }
        let records = Dictionary(uniqueKeysWithValues: source.wallets.map { ($0.walletID, $0.storedKeyJSON) })
        let keys = MemoryApprovalKeyStore()
        let (manager, reader, vault, host) = await startForegroundVault(at: url, records: records,
            password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys)
        let original = try XCTUnwrap(vault.reviewCatalog())
        let affected = source.catalog.accounts.filter { $0.walletID == "z-wallet" }
        XCTAssertEqual(affected.count, 2)
        XCTAssertEqual(keys.keys.count, 3)
        let oldGeneration = try XCTUnwrap(original.identity.generation)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "z-wallet"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(records["z-wallet"])) as? [String: Any])
        var accounts = try XCTUnwrap(object["activeAccounts"] as? [[String: Any]])
        accounts[1]["address"] = "0x0000000000000000000000000000000000000001"
        object["activeAccounts"] = accounts
        reader.walletData["z-wallet"] = try JSONSerialization.data(withJSONObject: object)
        keys.storeError = SafariApprovalVault.Error.keychainFailure(errSecAuthFailed)
        await manager.retryWalletLoad()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        keys.storeError = nil
        await host.reconcile()
        await host.waitForReconciliation()
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertNotEqual(recovered.identity.generation, oldGeneration)
        XCTAssertEqual(recovered.orderedAccounts.map(\.walletId), ["a-wallet"])
        XCTAssertEqual(keys.keys.keys.map(\.account.walletID), ["a-wallet"])
        let damaged = try XCTUnwrap(manager.currentWallet(id: wallet.id))
        XCTAssertFalse(manager.canExport(damaged))
        XCTAssertFalse(manager.canEdit(damaged))
        for account in damaged.accounts {
            let descriptor = WalletAccountDescriptor(walletID: damaged.id, account: account)
            XCTAssertEqual(recovered.availability(of: descriptor), .unavailable)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: damaged))
            guard case .unavailable = await vault.unlockResult(reason: "Approve", cancelTitle: "Cancel",
                scope: walletSigningScopeForTesting(approvedAccount: descriptor)) else { return XCTFail("Excluded account unlocked") }
        }
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
    }

    func testReconciliationDoesNotUseAValidReplacementToVerifyTheOldDisplay() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let url = try temporaryVaultURL()
        let (manager, reader, _, host) = await startForegroundVault(at: url, records: ["wallet": Vectors.walletCoreJSONMnemonicFixture],
            password: Vectors.walletCoreJSONMnemonicPassword)
        let old = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let address = try XCTUnwrap(old.accounts.first)
        XCTAssertTrue(manager.isWalletUnreadable(old))
        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertTrue(manager.needsWalletCheck(old))
        XCTAssertFalse(manager.canUsePublicAccount(address, wallet: old))
        XCTAssertFalse(manager.canEdit(old))
        XCTAssertFalse(manager.canExport(old))
        let current = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        XCTAssertNotEqual(current.accounts, old.accounts)
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(current.accounts.first), wallet: current))
        XCTAssertTrue(manager.canEdit(current))
    }

    func testReconciliationDoesNotTransferVerificationWhenOnlyEncryptedMaterialChanged() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let url = try temporaryVaultURL()
        let damaged = try damagedWallet(Vectors.ownedMnemonicWalletJSON, corruptIV: true)
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: ["wallet": damaged], password: Vectors.walletCoreJSONMnemonicPassword)
        let old = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(old.accounts.first)
        XCTAssertTrue(manager.isWalletUnreadable(old))
        reader.walletData[old.id] = Vectors.ownedMnemonicWalletJSON
        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.count, 1)
        XCTAssertTrue(manager.needsWalletCheck(old))
        XCTAssertFalse(manager.canEdit(old))
        let refreshed = try XCTUnwrap(manager.currentWallet(id: old.id))
        XCTAssertEqual(refreshed.accounts, old.accounts)
        XCTAssertFalse(refreshed.hasSameAccountSource(as: old))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: old))
        XCTAssertFalse(manager.canExport(old))
        XCTAssertTrue(manager.canEdit(refreshed))
        XCTAssertTrue(manager.canExport(refreshed))
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: refreshed))
    }

    func testExpiredSourceMismatchRetriesOnceWithFreshWalletDataAndANewLease() async throws {
        enum Retry: CaseIterable, Sendable { case unchanged, replaced, denied, expired }
        typealias Vectors = WalletCoreProxyTestVectors
        for scenario in Retry.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            let load = manager.makeSafariApprovalSourceReader()
            let defaults = MetadataPreferenceStorage()
            let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let begins = LockedTestValue(0)
            let reads = LockedTestValue(0)
            let retries = LockedTestValue(0)
            let retryScheduled = expectation(description: "Expired source read schedules one retry")
            let retryStarted = expectation(description: "A new activity is requested")
            let retry = TestGate<Void>()
            defer { retry.resolve(()) }
            let host = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
                notificationCenter: NotificationCenter(), waitForReconciliationRetry: {
                    guard retries.increment() == 1 else {
                        XCTFail("Repeated expiry scheduled another automatic retry")
                        throw CancellationError()
                    }
                    retryScheduled.fulfill()
                    await retry.wait()
                }, sourceSnapshot: {
                    let snapshot = try await load()
                    let read = reads.increment()
                    if read == 2 || (scenario == .expired && read == 3) {
                        XCTAssertEqual(snapshot?.unavailableWalletIDs, ["wallet"])
                        expire.value?()
                    }
                    return snapshot
                })
            manager.approvalVaultHost = host
            await assertWalletReload(manager)
            await host.start(backgroundTask: { expiration in
                expire.value = expiration
                if begins.increment() == 3 {
                    retryStarted.fulfill()
                    if scenario == .denied { return nil }
                }
                return {}
            }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let original = try XCTUnwrap(vault.reviewCatalog())
            let descriptor = try XCTUnwrap(original.knownAccounts.first)
            XCTAssertEqual(original.availability(of: descriptor), .available)
            reader.walletData["wallet"] = try damagedWallet(Vectors.ownedMnemonicWalletJSON, corruptIV: true)
            await host.reconcile()
            await host.waitForReconciliation()
            await fulfillment(of: [retryScheduled], timeout: 3)
            XCTAssertTrue(host.needsRecovery)
            let freshLease = try XCTUnwrap(vault.tryAcquireCoordinationLease())
            freshLease.release()

            var newer: WalletCatalogIdentity?
            if scenario == .replaced {
                reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON + Data([32])
                let writer = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
                    notificationCenter: NotificationCenter(), sourceSnapshot: load)
                await writer.start(backgroundTask: { _ in {} },
                    protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
                await writer.waitForReconciliation()
                newer = try XCTUnwrap(vault.reviewCatalog()?.identity)
                XCTAssertNotEqual(newer, original.identity)
            }
            retry.resolve(())
            await fulfillment(of: [retryStarted], timeout: 3)
            await host.waitForReconciliation()
            XCTAssertEqual(retries.value, 1)
            XCTAssertEqual(begins.value, 3)
            XCTAssertEqual(reads.value, scenario == .denied ? 2 : 3)
            if scenario == .expired || scenario == .denied {
                XCTAssertTrue(host.needsRecovery)
                await assertWalletReload(manager)
                await host.waitForReconciliation()
            }
            XCTAssertFalse(host.needsRecovery)
            let current = try XCTUnwrap(vault.reviewCatalog())
            if let newer {
                XCTAssertEqual(current.identity, newer)
                XCTAssertEqual(current.availability(of: descriptor), .available)
            } else {
                XCTAssertEqual(current.availability(of: descriptor), .unavailable)
                XCTAssertTrue(keys.keys.isEmpty)
            }
        }
    }

    func testReconciliationRetiresMismatchedSignerEvenWhenIntegrityKeyIsLocked() async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys, integrityKeys: integrity)
        let account = try XCTUnwrap(vault.reviewCatalog()?.knownAccounts.first)
        let stale = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        XCTAssertFalse(keys.keys.isEmpty)
        reader.walletData["wallet"] = try damagedWallet(XCTUnwrap(reader.walletData["wallet"]), corruptIV: true)
        integrity.error = SafariApprovalVault.Error.keychainFailure(errSecInteractionNotAllowed)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(manager.needsWalletCheck(stale))
        XCTAssertFalse(manager.canExport(stale))
        XCTAssertTrue(manager.isWalletUnreadable(try XCTUnwrap(manager.currentWallet(id: "wallet"))))
        guard case .unavailable = await vault.unlockResult(reason: "Approve", cancelTitle: "Cancel",
            scope: walletSigningScopeForTesting(approvedAccount: account)) else { return XCTFail("A retired signer unlocked") }
        XCTAssertTrue(keys.loadedIdentities.isEmpty)
    }

    func testVaultReconciliationAloneDisablesNewlyUnreadableAddress() async throws {
        let url = try temporaryVaultURL()
        let (manager, reader, vault, host) = await startForegroundVault(at: url)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        reader.walletData[wallet.id] = try damagedWallet(XCTUnwrap(reader.walletData[wallet.id]))
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertTrue(try XCTUnwrap(vault.reviewCatalog()).orderedAccounts.isEmpty)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertFalse(manager.canEdit(wallet))
    }

    func testEditDiscoveringUnreadableWalletRetiresItsPublishedSigner() async throws {
        let url = try temporaryVaultURL()
        let records = try orderedFixture().source.wallets
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
            password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "z-wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let descriptor = WalletAccountDescriptor(walletID: wallet.id, account: account)
        XCTAssertEqual(vault.reviewCatalog()?.availability(of: descriptor), .available)
        reader.walletData[wallet.id] = try damagedWallet(XCTUnwrap(reader.walletData[wallet.id]))
        do {
            try await manager.update(wallet: wallet, removeAccounts: [account], access: manager.accessForTesting())
            XCTFail("Updated unreadable wallet")
        } catch WalletsManager.Error.unreadableBackup {}
        await host.waitForReconciliation()
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertNotEqual(vault.reviewCatalog()?.availability(of: descriptor), .available)
    }

    private func descriptors(in catalog: WalletReviewCatalog) -> [WalletAccountDescriptor] {
        catalog.orderedAccounts.map { WalletAccountDescriptor(walletID: $0.walletId, account: $0.account) }
    }

    private func accountlessWalletData() throws -> Data {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        record["activeAccounts"] = []
        record.removeValue(forKey: "address")
        return try JSONSerialization.data(withJSONObject: record)
    }

    func testStandaloneReconciliationPublishesAccountlessRemovalWithoutRereadingInventory() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let empty = try accountlessWalletData()
        let scans = LockedTestValue(0)
        let url = try temporaryVaultURL()
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: ["empty": empty, "healthy": Vectors.ownedMnemonicWalletJSON],
            password: Vectors.walletCoreJSONMnemonicPassword, beforeInventoryRead: { scans.increment() })
        let healthy = try XCTUnwrap(manager.currentWallet(id: "healthy"))
        let account = try XCTUnwrap(healthy.accounts.first)
        XCTAssertTrue(try XCTUnwrap(manager.currentWallet(id: "empty")).accounts.isEmpty)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: healthy))
        let original = try XCTUnwrap(vault.reviewCatalog())
        let before = scans.value
        reader.attributes = [reader.walletAttributes(id: healthy.id)]
        reader.walletData["empty"] = nil

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(scans.value, before + 1)
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertEqual(manager.walletsForDisplay.map(\.id), [healthy.id])
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: healthy))
        let current = try XCTUnwrap(manager.reviewCatalog())
        XCTAssertEqual(descriptors(in: current), descriptors(in: original))
        XCTAssertEqual(current.identity.catalogData, original.identity.catalogData)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
    }

    func testStandaloneReconciliationRetiresChangedWalletWhenIntegrityKeyIsLocked() async throws {
        enum Change: CaseIterable { case unchanged, removed, replaced }
        let records = try orderedFixture().source.wallets
        for change in Change.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let (manager, reader, vault, host) = await startForegroundVault(at: url,
                records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
                password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys, integrityKeys: integrity)
            let wallet = try XCTUnwrap(manager.currentWallet(id: "a-wallet"))
            let account = try XCTUnwrap(wallet.accounts.first)
            let sibling = try XCTUnwrap(manager.currentWallet(id: "z-wallet"))
            let original = try XCTUnwrap(vault.reviewCatalog())
            let published = keys.keys
            switch change {
            case .unchanged: break
            case .removed:
                reader.attributes = [reader.walletAttributes(id: sibling.id)]
                reader.walletData[wallet.id] = nil
            case .replaced: reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
            }
            integrity.error = SafariApprovalVault.Error.keychainFailure(errSecInteractionNotAllowed)

            await host.reconcile()
            await host.waitForReconciliation()

            XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(sibling.accounts.first), wallet: sibling))
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), change == .unchanged)
            if change == .unchanged {
                XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
                XCTAssertEqual(keys.keys, published)
            } else {
                XCTAssertNil(vault.reviewCatalog())
                XCTAssertTrue(keys.keys.isEmpty)
                XCTAssertTrue(host.needsRecovery)
                integrity.error = nil
                await host.reconcile()
                await host.waitForReconciliation()
                let restored = try XCTUnwrap(vault.reviewCatalog())
                let current = try XCTUnwrap(manager.reviewCatalog())
                XCTAssertEqual(descriptors(in: restored), descriptors(in: current))
                XCTAssertEqual(restored.identity.catalogData, current.identity.catalogData)
                XCTAssertEqual(restored.availability(of: .init(walletID: wallet.id, account: account)), .removed)
                XCTAssertFalse(host.needsRecovery)
            }
        }
    }

    func testStandalonePublicationTracksRemovalAfterInitialAppLoadFails() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData["wallet"] = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: try temporaryVaultURL(), keyStore: keys)
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(), integrityKeyStore: integrity,
            notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
        manager.approvalVaultHost = host
        await assertWalletReload(manager, succeeds: false)

        reader.attributesStatus = errSecSuccess
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        XCTAssertFalse(manager.isStoreReady)
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts.map(\.walletId), ["wallet"])
        XCTAssertFalse(keys.keys.isEmpty)

        reader.attributes = []
        reader.walletData = [:]
        integrity.error = SafariApprovalVault.Error.keychainFailure(errSecInteractionNotAllowed)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testVaultReadRetainsOnlyUncontradictedAccountsWhenASiblingLocks() async throws {
        try await assertPartialVaultRead(.unchanged, siblingStatus: errSecInteractionNotAllowed)
        try await assertPartialVaultRead(.wallet, siblingStatus: errSecInteractionNotAllowed)
    }

    func testChangedCredentialInvalidatesChecksEvenWhenASiblingCannotBeRead() async throws {
        for status in [errSecInteractionNotAllowed, errSecDecode] {
            try await assertPartialVaultRead(.password, siblingStatus: status)
        }
    }

    private enum PartialVaultChange { case unchanged, wallet, password }

    private func assertPartialVaultRead(_ change: PartialVaultChange, siblingStatus: OSStatus) async throws {
        let records = try orderedFixture().source.wallets
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let scans = LockedTestValue(0)
        let (manager, reader, vault, host) = await startForegroundVault(at: url,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
            password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, keys: keys,
            beforeInventoryRead: { scans.increment() })
        let wallet = try XCTUnwrap(manager.currentWallet(id: "a-wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let original = try XCTUnwrap(vault.reviewCatalog())
        let originalKeys = keys.keys
        let before = scans.value
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        switch change {
        case .unchanged: break
        case .wallet: reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        case .password: reader.passwordData = Data("replacement password".utf8)
        }
        reader.walletReadStatuses["z-wallet"] = siblingStatus

        await host.reconcile()
        await host.waitForReconciliation()

        XCTAssertEqual(scans.value, before + 1)
        XCTAssertEqual(manager.loadState, siblingStatus == errSecDecode ? .failed(.corrupt) : .failed(.unavailable))
        XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), change == .unchanged)
        if change == .password { XCTAssertTrue(manager.needsWalletCheck(wallet) || manager.isWalletUnreadable(wallet)) }
        if change != .unchanged {
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
        } else {
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
            XCTAssertEqual(keys.keys, originalKeys)
        }
    }

    func testRetirementDoesNotWaitForAnExpiredSourceCallbackOrQueuedPublication() async throws {
        for queuePublication in [false, true] {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
            reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            let load = manager.makeSafariApprovalSourceReader()
            let reads = LockedTestValue(0)
            let delays = LockedTestValue(0)
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let blocked = expectation(description: "Reconciliation holds the lease")
            let resume = TestGate<Void>()
            let tryWhileBusy = TestGate<Void>()
            let tryAfterExpiry = TestGate<Void>()
            defer { resume.resolve(()); tryWhileBusy.resolve(()); tryAfterExpiry.resolve(()) }
            let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
                integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
                notificationCenter: NotificationCenter(), waitForReconciliationRetry: {
                    switch delays.increment() {
                    case 1: await tryWhileBusy.wait()
                    case 2: await tryAfterExpiry.wait()
                    default: throw CancellationError()
                    }
                }, sourceSnapshot: {
                    let snapshot = try await load()
                    if reads.increment() == 2 {
                        blocked.fulfill()
                        await resume.wait()
                    }
                    return snapshot
                })
            manager.approvalVaultHost = host
            await assertWalletReload(manager)
            await host.start(backgroundTask: { expiration in
                expire.value = expiration
                return {}
            }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let original = try XCTUnwrap(vault.reviewCatalog())
            let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
            let account = try XCTUnwrap(wallet.accounts.first)
            await host.reconcile()
            await fulfillment(of: [blocked], timeout: 3)
            if queuePublication { await host.reconcile() }
            reader.attributes = []
            reader.walletData = [:]
            await host.sourceDidChange(.wallets(["wallet"]), from: manager.repository)
            tryWhileBusy.resolve(())
            await expectEventually { delays.value == 2 }
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

            try XCTUnwrap(expire.value)()
            tryAfterExpiry.resolve(())
            await expectEventually { keys.keys.isEmpty }
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertEqual(reads.value, 2)
            resume.resolve(())
            await host.waitForReconciliation()
            XCTAssertTrue(keys.keys.isEmpty)
            await assertWalletReload(manager)
            XCTAssertTrue(manager.wallets.isEmpty)
            XCTAssertNotNil(manager.reviewCatalog())
        }
    }

    func testExpiryOnLastPublicationRetryStillRetiresNewlyRemovedWallet() async throws {
        enum Cleanup: CaseIterable { case immediate, contended, transientFailure, persistentFailure }
        for cleanup in Cleanup.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let begins = LockedTestValue(0)
            let delays = LockedTestValue(0)
            let hold = LockedTestValue(false)
            let reading = expectation(description: "Publication retry reads the changed inventory")
            let release = DispatchSemaphore(value: 0)
            let retry = TestGate<Void>()
            let cleanupRetry = TestGate<Void>()
            defer { release.signal(); retry.resolve(()); cleanupRetry.resolve(()) }
            let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys,
                backgroundTask: { expiration in
                    begins.increment()
                    expire.value = expiration
                    return {}
                }, waitForRetry: {
                    switch delays.increment() {
                    case 1: await retry.wait()
                    case 2: await cleanupRetry.wait()
                    default:
                        XCTFail("A persistent failure must wait for an explicit reload")
                        throw CancellationError()
                    }
                }, beforeInventoryRead: {
                    guard hold.withValue({ value in defer { value = false }; return value }) else { return }
                    reading.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                })
            let original = try XCTUnwrap(vault.reviewCatalog())
            let first = try XCTUnwrap(keys.keys.keys.first)
            keys.availabilityOverrides[first] = .unavailable(errSecIO)
            await host.reconcile()
            await host.waitForReconciliation()
            await expectEventually { delays.value == 1 }
            keys.availabilityOverrides = [:]
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

            reader.attributes = []
            reader.walletData = [:]
            hold.value = true
            retry.resolve(())
            await fulfillment(of: [reading], timeout: 5)
            try XCTUnwrap(expire.value)()
            let competing = cleanup == .contended ? try XCTUnwrap(vault.tryAcquireCoordinationLease()) : nil
            defer { competing?.release() }
            if cleanup == .transientFailure || cleanup == .persistentFailure {
                keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
            }
            release.signal()
            await host.waitForReconciliation()
            XCTAssertTrue(manager.wallets.isEmpty)
            if cleanup != .immediate {
                await expectEventually { delays.value == 2 }
                XCTAssertFalse(keys.keys.isEmpty)
                if cleanup == .contended { XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity) }
                let removing = expectation(description: "Cleanup retries without another publication")
                keys.onRemove = { removing.fulfill() }
                if cleanup == .transientFailure { keys.removeError = nil }
                competing?.release()
                cleanupRetry.resolve(())
                await fulfillment(of: [removing], timeout: 3)
                await host.waitForReconciliation()
                keys.onRemove = nil
            }
            XCTAssertEqual(begins.value, 3)
            XCTAssertEqual(delays.value, cleanup == .immediate ? 1 : 2)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(host.needsRecovery)
            if cleanup == .persistentFailure {
                XCTAssertFalse(keys.keys.isEmpty)
                await host.sourceDidChange(.wallets(["wallet"]), from: manager.repository)
                XCTAssertEqual(delays.value, 2)
                keys.removeError = nil
                await manager.retryWalletLoad()
                XCTAssertFalse(host.needsRecovery)
            }
            XCTAssertTrue(keys.keys.isEmpty)
        }
    }

    func testLatePublicationComparisonCannotReplaceANewerNativeInventory() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let hold = LockedTestValue(false)
        let captured = expectation(description: "Comparison captured a replacement wallet")
        let finish = DispatchSemaphore(value: 0)
        let allow = LockedTestValue(true)
        defer { finish.signal() }
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
            records: ["wallet": Vectors.ownedMnemonicWalletJSON], password: Vectors.walletCoreJSONMnemonicPassword,
            backgroundTask: { _ in
                guard allow.value else { return nil }
                return {}
            }, afterWalletRead: {
                guard hold.withValue({ value in defer { value = false }; return value }) else { return }
                captured.fulfill()
                XCTAssertEqual(finish.wait(timeout: .now() + 10), .success)
            })
        let original = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(original.accounts.first)
        let validity = manager.repository.validity
        let initialRevision = validity.snapshot.inventoryRevision
        XCTAssertNotNil(vault.reviewCatalog())
        allow.value = false
        reader.walletData[original.id] = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        hold.value = true
        let comparison = Task { await host.sourceDidChange(.wallets([original.id]), from: manager.repository) }
        await fulfillment(of: [captured], timeout: 3)

        reader.walletData[original.id] = Vectors.ownedMnemonicWalletJSON
        let reload = Task { await manager.reloadFromStore() }
        await expectEventually { validity.snapshot.inventoryRevision > initialRevision && manager.reviewCatalog() != nil }
        finish.signal()
        await comparison.value
        _ = await reload.value
        await host.waitForReconciliation()

        await expectEventually { manager.reviewCatalog() != nil && manager.canUsePublicAccount(account, wallet: original) }
        XCTAssertTrue(try XCTUnwrap(manager.currentWallet(id: original.id)).hasSameAccountSource(as: original))
    }

    func testInterruptedPublicationComparisonPreventsOlderReloadFromRestoringRemovedWallet() async throws {
        let records = try orderedFixture().source.wallets
        for status in [errSecIO, errSecDecode] {
            let hold = LockedTestValue(false)
            let captured = expectation(description: "Native reload read both wallets")
            let finish = DispatchSemaphore(value: 0)
            defer { finish.signal() }
            let (manager, reader, _, host) = await startForegroundVault(at: try temporaryVaultURL(),
                records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
                password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, afterPasswordRead: { _ in
                    guard hold.withValue({ value in defer { value = false }; return value }) else { return }
                    captured.fulfill()
                    XCTAssertEqual(finish.wait(timeout: .now() + 10), .success)
                })
            let wallet = try XCTUnwrap(manager.currentWallet(id: "a-wallet"))
            let account = try XCTUnwrap(wallet.accounts.first)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            hold.value = true
            let reload = Task { await manager.reloadFromStore() }
            await fulfillment(of: [captured], timeout: 3)

            reader.attributes = [reader.walletAttributes(id: "z-wallet")]
            reader.walletData[wallet.id] = nil
            reader.walletReadStatuses["z-wallet"] = status
            XCTAssertNil(manager.repository.publicationSourceForComparison().source)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            reader.walletReadStatuses = [:]
            finish.signal()

            let loaded = await reload.value
            XCTAssertTrue(loaded)
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["z-wallet"])
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            await host.waitForReconciliation()
        }
    }

    func testLatePublicationComparisonCannotOverrideDirectConfirmationOfRestoredWallet() throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData["wallet"] = Vectors.walletCoreJSONPrivateKeyFixture
        let keychain = Keychain(copyMatching: reader.copyMatching)
        let validity = WalletStoreValidity()
        func scan(_ baseline: WalletStoreValidity.Snapshot) throws -> WalletInventoryRead {
            var read = WalletInventoryRead(baseline: baseline)
            try read.scan(keychain, invalidate: validity.invalidateCachedInventory, checkCancellation: {})
            return read
        }
        guard case .loaded = validity.accept(try scan(validity.snapshot), native: true) else {
            return XCTFail("Initial load failed")
        }

        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON
        let reload = try scan(validity.beginInventoryRead())
        defer { validity.endInventoryRead() }
        let comparison = try scan(validity.snapshot)
        reader.walletData["wallet"] = Vectors.walletCoreJSONPrivateKeyFixture
        _ = try keychain.checkedRecord(walletID: "wallet", expectedDigest: nil, observing: validity)
        validity.observeComparison(comparison)

        guard case .retry = validity.accept(reload, native: true) else {
            return XCTFail("A late comparison allowed the reload to publish the transient replacement")
        }
    }

    func testPublicationComparisonInvalidatesExportEvenWhenOriginalBytesReturnBeforeRefresh() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let (manager, reader, _, _) = await startForegroundVault(at: try temporaryVaultURL())
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let secret = try await manager.exportPrivateKey(wallet: wallet, account: account, authorization: grant)
        defer { secret.invalidate() }
        XCTAssertFalse(secret.isInvalidated)

        reader.walletData[wallet.id] = try XCTUnwrap(WalletStoredKey.importPrivateKey(privateKey: Data(repeating: 2, count: 32),
            name: "", password: Vectors.walletCoreJSONPrivateKeyPassword, coin: .ethereum)?.exportJSON())
        var comparison = manager.repository.publicationSourceForComparison()
        XCTAssertNotNil(comparison.source)
        comparison.source?.resetSecrets()
        XCTAssertTrue(secret.isInvalidated)
        reader.walletData[wallet.id] = Vectors.walletCoreJSONPrivateKeyFixture

        await expectEventually { manager.reviewCatalog() != nil }
        XCTAssertTrue(manager.canExport(wallet))
        XCTAssertFalse(secret.withText { _ in XCTFail("The replaced wallet's export became readable again") })
        let valid = try await manager.validateCurrentExport(secret)
        XCTAssertFalse(valid)
    }

    func testDeferredCleanupActsOnChangesFoundDuringPublicationComparison() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        enum Change: CaseIterable {
            case unchanged, removed, removedDuringReload, removedDuringRetry, removedDuringRecovery, replaced, corrupt
            case missingPassword, missingPasswordDuringRetry, changedPassword, changedPasswordAfterLock, lockedPassword
        }
        let empty = try accountlessWalletData()
        for change in Change.allCases {
            let keys = MemoryApprovalKeyStore()
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let ends = LockedTestValue(0)
            let retry = TestGate<Void>()
            let scheduled = expectation(description: "Cleanup pending after expiry")
            let denied = DispatchSemaphore(value: 0)
            let allowRecovery = LockedTestValue(false)
            let passwordError = LockedTestValue<OSStatus?>(nil)
            let holdRead = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let finishRead = DispatchSemaphore(value: 0)
            defer { retry.resolve(()); finishRead.signal() }
            let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(),
                records: ["empty": empty, "healthy": Vectors.ownedMnemonicWalletJSON],
                password: Vectors.walletCoreJSONMnemonicPassword, keys: keys, backgroundTask: { expiration in
                    guard ends.value < 2 || allowRecovery.value else { denied.signal(); return nil }
                    expire.value = expiration
                    return { ends.increment() }
                }, waitForRetry: {
                    scheduled.fulfill()
                    await retry.wait()
                }, passwordReadError: {
                    passwordError.withValue { error in defer { error = nil }; return error }
                }, afterPasswordRead: { _ in
                    let hold = holdRead.withValue { value in defer { value = nil }; return value }
                    hold?()
                }, beforeInventoryRead: {
                    if ends.value == 1 { expire.value?() }
                })
            let wallet = try XCTUnwrap(manager.currentWallet(id: "healthy"))
            let account = try XCTUnwrap(wallet.accounts.first)
            let original = try XCTUnwrap(vault.reviewCatalog())
            let originalKeys = keys.keys
            XCTAssertFalse(originalKeys.isEmpty)
            reader.attributes = [reader.walletAttributes(id: wallet.id)]
            reader.walletData["empty"] = nil
            await host.reconcile()
            await host.waitForReconciliation()
            await fulfillment(of: [scheduled], timeout: 3)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

            var nativeReload: Task<Bool, Never>?
            let retryingLoad = change == .removedDuringRetry || change == .missingPasswordDuringRetry
            if change == .removedDuringRecovery {
                // Read independently so the native recovery state precedes the pending vault cleanup.
                reader.attributes.append(reader.walletAttributes(id: "broken"))
                reader.walletData["broken"] = Data()
                do {
                    _ = try await manager.makeSafariApprovalSourceReader()()
                    XCTFail("Expected a corrupt inventory")
                } catch let error as WalletRepository.InterruptedVaultRead {
                    XCTAssertEqual(error.reason as? WalletsManager.LoadFailure, .corrupt)
                }
                XCTAssertEqual(manager.loadState, .failed(.corrupt))
                XCTAssertTrue(manager.offersWalletRecovery)
                reader.attributes = [reader.walletAttributes(id: wallet.id)]
                reader.walletData["broken"] = nil
            } else if retryingLoad {
                reader.attributesStatus = errSecIO
                await assertWalletReload(manager, succeeds: false)
                XCTAssertEqual(manager.loadState, .failed(.unavailable))
                reader.attributesStatus = errSecSuccess
            }
            if change == .removedDuringReload || change == .removedDuringRecovery || retryingLoad {
                let captured = expectation(description: "Native scan already read the wallet")
                holdRead.value = {
                    captured.fulfill()
                    XCTAssertEqual(finishRead.wait(timeout: .now() + 10), .success)
                }
                nativeReload = Task { await manager.reloadFromStore() }
                await fulfillment(of: [captured], timeout: 3)
                if change == .removedDuringRecovery {
                    XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
                    XCTAssertTrue(manager.canExport(wallet))
                }
            }
            switch change {
            case .unchanged: break
            case .removed, .removedDuringReload, .removedDuringRetry, .removedDuringRecovery:
                reader.attributes = []
                reader.walletData = [:]
            case .replaced:
                reader.walletData[wallet.id] = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
                    name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
            case .corrupt: reader.walletReadStatuses[wallet.id] = errSecDecode
            case .missingPassword, .missingPasswordDuringRetry: reader.passwordData = nil
            case .changedPassword, .changedPasswordAfterLock:
                if change == .changedPasswordAfterLock {
                    passwordError.value = errSecInteractionNotAllowed
                    guard case .loaded = await manager.repository.load().result else {
                        return XCTFail("A temporary credential lock should preserve the inventory")
                    }
                    XCTAssertTrue(manager.needsWalletCheck(wallet))
                    XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
                }
                reader.passwordData = Data("replacement password".utf8)
            case .lockedPassword: passwordError.value = errSecInteractionNotAllowed
            }
            retry.resolve(())
            XCTAssertEqual(denied.wait(timeout: .now() + 4), .success)
            XCTAssertNil(passwordError.value)
            if change == .removedDuringRecovery {
                XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
                XCTAssertFalse(manager.canExport(wallet))
                XCTAssertFalse(manager.canRename(wallet, account: account))
            }
            if let nativeReload {
                // Delay MainActor delivery until the older native scan leaves the repository.
                let finished = DispatchSemaphore(value: 0)
                Task.detached { [repository = manager.repository] in
                    await repository.signalAfterCurrentRead(finished)
                }
                finishRead.signal()
                XCTAssertEqual(finished.wait(timeout: .now() + 4), .success)
                _ = await nativeReload.value
            }
            await host.waitForReconciliation()

            let preservesWallet = change == .unchanged || change == .lockedPassword
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), preservesWallet, "\(change)")
            if preservesWallet {
                XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
                XCTAssertEqual(keys.keys, originalKeys)
            } else {
                XCTAssertNil(vault.reviewCatalog(), "\(change)")
                XCTAssertTrue(keys.keys.isEmpty, "\(change)")
            }
            switch change {
            case .removed, .removedDuringReload, .removedDuringRetry, .removedDuringRecovery:
                await expectEventually { manager.currentWallet(id: wallet.id) == nil && manager.reviewCatalog() != nil }
                XCTAssertEqual(manager.loadState, .ready)
            case .replaced:
                await expectEventually { manager.currentWallet(id: wallet.id)?.hasSameAccountSource(as: wallet) == false }
            case .corrupt:
                await expectEventually { manager.loadState == .failed(.corrupt) }
                reader.walletReadStatuses = [:]
                await assertWalletReload(manager)
                await host.waitForReconciliation()
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            case .missingPassword, .missingPasswordDuringRetry, .changedPassword, .changedPasswordAfterLock:
                await expectEventually { manager.needsWalletCheck(wallet) || manager.isWalletUnreadable(wallet) }
                XCTAssertFalse(manager.canEdit(wallet), "\(change)")
                XCTAssertTrue(try XCTUnwrap(manager.currentWallet(id: wallet.id)).hasSameAccountSource(as: wallet))
                reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
                allowRecovery.value = true
                await manager.reloadForForeground()
                await host.waitForReconciliation()
                XCTAssertTrue(manager.canEdit(wallet), "\(change)")
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet), "\(change)")
                let restored = try XCTUnwrap(vault.reviewCatalog())
                XCTAssertEqual(restored.orderedAccounts, original.orderedAccounts)
                XCTAssertNotEqual(restored.identity.generation, original.identity.generation)
            case .unchanged, .lockedPassword:
                XCTAssertTrue(manager.canEdit(wallet))
            }
        }
    }

    func testExpiredReconciliationRetiresChangesWithAFreshLeaseEvenIfRetryIsDenied() async throws {
        enum Scenario: CaseIterable, Sendable {
            case removed, removedAfterEnumeration, interrupted, republished, duplicateIDs, missingPassword, republishedAfterMissingPassword
        }
        let records = try orderedFixture().source.wallets
        for scenario in Scenario.allCases {
            let url = try temporaryVaultURL()
            let keys = MemoryApprovalKeyStore()
            let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let defaults = MetadataPreferenceStorage()
            let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let ends = LockedTestValue(0)
            let hold = LockedTestValue(false)
            let reading = expectation(description: "Source read in progress")
            let release = DispatchSemaphore(value: 0)
            let retry = TestGate<Void>()
            let scheduled = expectation(description: "Retry after expiry")
            let denied = expectation(description: "Publication denied on retry")
            defer { release.signal(); retry.resolve(()) }
            let suspendRead: @Sendable () -> Void = {
                guard hold.withValue({ value in defer { value = false }; return value }) else { return }
                reading.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            let (manager, reader, vault, host) = await startForegroundVault(at: url,
                records: Dictionary(uniqueKeysWithValues: records.map { ($0.walletID, $0.storedKeyJSON) }),
                password: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword,
                keys: keys, integrityKeys: integrity, defaults: defaults, backgroundTask: { expiration in
                    guard ends.value < 2 else { denied.fulfill(); return nil }
                    expire.value = expiration
                    return { ends.increment() }
                }, waitForRetry: {
                    scheduled.fulfill()
                    await retry.wait()
                }, afterWalletRead: {
                    if scenario == .removedAfterEnumeration { suspendRead() }
                }, afterPasswordRead: { status in
                    if status == errSecItemNotFound { suspendRead() }
                }, beforeInventoryRead: {
                    if scenario != .removedAfterEnumeration { suspendRead() }
                })
            let original = try XCTUnwrap(vault.reviewCatalog())
            let originalKeys = keys.keys
            let originalRecord = try XCTUnwrap(reader.walletData["a-wallet"])
            switch scenario {
            case .missingPassword, .republishedAfterMissingPassword:
                reader.passwordData = nil
            case .duplicateIDs:
                reader.attributes.append(reader.walletAttributes(id: "a-wallet"))
            case .removedAfterEnumeration:
                reader.walletData["a-wallet"] = nil
            case .removed, .republished, .interrupted:
                reader.walletData["a-wallet"] = nil
                reader.attributes = [reader.walletAttributes(id: "z-wallet")]
                if scenario == .interrupted { reader.walletReadStatuses["z-wallet"] = errSecInteractionNotAllowed }
            }
            hold.value = true
            await host.reconcile()
            await fulfillment(of: [reading], timeout: 5)
            XCTAssertNil(try vault.tryAcquireCoordinationLease())
            try XCTUnwrap(expire.value)()
            XCTAssertEqual(ends.value, 2)
            let competing = try XCTUnwrap(vault.tryAcquireCoordinationLease())
            defer { competing.release() }
            release.signal()
            await host.waitForReconciliation()
            if scenario == .duplicateIDs { XCTAssertEqual(manager.loadState, .failed(.corrupt)) }
            if scenario == .removedAfterEnumeration {
                let cached = try XCTUnwrap(manager.currentWallet(id: "a-wallet"))
                XCTAssertFalse(manager.canUsePublicAccount(try XCTUnwrap(cached.accounts.first), wallet: cached))
                reader.attributes = [reader.walletAttributes(id: "z-wallet")]
            }
            await fulfillment(of: [scheduled], timeout: 3)
            XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
            XCTAssertEqual(keys.keys, originalKeys)
            competing.release()

            let republished = scenario == .republished || scenario == .republishedAfterMissingPassword
            if republished {
                reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
                reader.walletData["a-wallet"] = originalRecord + Data([32])
                reader.attributes = reader.walletData.keys.sorted().map { reader.walletAttributes(id: $0) }
                let writer = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: integrity,
                    notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
                await writer.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
                await writer.waitForReconciliation()
            }
            let latest = try XCTUnwrap(vault.reviewCatalog())
            let latestKeys = keys.keys
            retry.resolve(())
            await fulfillment(of: [denied], timeout: 3)
            await host.waitForReconciliation()
            if republished {
                XCTAssertNotEqual(latest.identity.generation, original.identity.generation)
                XCTAssertEqual(vault.reviewCatalog()?.identity, latest.identity)
                XCTAssertEqual(keys.keys, latestKeys)
            } else {
                XCTAssertNil(vault.reviewCatalog(), "\(scenario)")
                XCTAssertTrue(keys.keys.isEmpty, "\(scenario)")
                XCTAssertTrue(host.needsRecovery)
            }
        }
    }

    func testExpiryDuringFailedIntegrityReadRetiresRemovedWalletBeforeDeniedRetry() async throws {
        let url = try temporaryVaultURL()
        let keys = MemoryApprovalKeyStore()
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let expire = LockedTestValue<(@Sendable () -> Void)?>(nil)
        let ends = LockedTestValue(0)
        let retry = TestGate<Void>()
        let scheduled = expectation(description: "Retry after expiry")
        let denied = expectation(description: "Publication denied on retry")
        defer { retry.resolve(()) }
        let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys, integrityKeys: integrity,
            backgroundTask: { expiration in
                guard ends.value < 2 else { denied.fulfill(); return nil }
                expire.value = expiration
                return { ends.increment() }
            }, waitForRetry: {
                scheduled.fulfill()
                await retry.wait()
            })
        let original = try XCTUnwrap(vault.reviewCatalog())
        let published = keys.keys
        reader.attributes = []
        reader.walletData = [:]
        integrity.onLoad.value = { expire.value?() }
        integrity.error = SafariApprovalVault.Error.keychainFailure(errSecIO)
        await host.reconcile()
        await host.waitForReconciliation()
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertNil(manager.currentWallet(id: "wallet"))
        XCTAssertEqual(ends.value, 2)
        let lease = try XCTUnwrap(vault.tryAcquireCoordinationLease())
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)
        XCTAssertEqual(keys.keys, published)
        lease.release()

        integrity.onLoad.value = nil
        integrity.error = nil
        retry.resolve(())
        await fulfillment(of: [denied], timeout: 3)
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(host.needsRecovery)
    }

    func testForegroundReloadReconcilesVaultOnceOnSuccessFailureAndRecovery() async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let (manager, reader, vault, host) = await startForegroundVault(at: url)
        let original = try XCTUnwrap(vault.reviewCatalog())
        let initialReads = reader.passwordReadCount

        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertEqual(reader.passwordReadCount, initialReads + 2)
        XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity)

        reader.walletReadStatuses["wallet"] = errSecIO
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertEqual(reader.passwordReadCount, initialReads + 3)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertNil(vault.reviewCatalog())

        reader.walletReadStatuses = [:]
        await manager.reloadForForeground()
        await host.waitForReconciliation()
        XCTAssertEqual(reader.passwordReadCount, initialReads + 5)
        XCTAssertTrue(manager.isStoreReady)
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(recovered.orderedAccounts, original.orderedAccounts)
        XCTAssertNotEqual(recovered.identity.generation, original.identity.generation)
    }

    func testForegroundWaitersShareOneVaultReconciliationWithAnOrdinaryReload() async {
        await assertSharedForegroundReload(cancelForeground: false)
        await assertSharedForegroundReload(cancelForeground: false, walletStatus: errSecIO)
    }

    func testCancelledForegroundWaitersSkipVaultReconciliationOnAHealthyReload() async {
        await assertSharedForegroundReload(cancelForeground: true)
    }

    func testTransientVaultFailureAfterWalletRecoveryRetriesOnce() async throws {
        try await assertVaultRetryAfterWalletRecovery(persistent: false)
    }

    func testPersistentVaultFailureWaitsForAnotherReloadAfterOneRetry() async throws {
        try await assertVaultRetryAfterWalletRecovery(persistent: true)
    }

    func testNativeReloadRetiresWalletMissingAfterEnumerationWithoutBackgroundTime() async throws {
        let keys = MemoryApprovalKeyStore()
        let allow = LockedTestValue(true)
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(), keys: keys,
            backgroundTask: { _ in
                guard allow.value else { return nil }
                return {}
            })
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertNotNil(vault.reviewCatalog())
        allow.value = false
        reader.walletData = [:]

        await assertWalletReload(manager, succeeds: false)
        await host.waitForReconciliation()

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testMissingEnumeratedWalletRetriesWithFreshSource() async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let keys = MemoryApprovalKeyStore()
        let retry = TestGate<Void>()
        defer { retry.resolve(()) }
        let scheduled = expectation(description: "Missing wallet schedules a retry")
        let (manager, reader, vault, host) = await startForegroundVault(at: url, keys: keys, waitForRetry: {
            scheduled.fulfill()
            await retry.wait()
        })
        let original = try XCTUnwrap(vault.reviewCatalog())
        reader.walletReadStatuses["wallet"] = errSecItemNotFound
        await host.reconcile()
        await host.waitForReconciliation()
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(manager.loadState, .failed(.unavailable))

        let stored = expectation(description: "Retry republishes the wallet")
        keys.onStore = { _ in stored.fulfill() }
        reader.walletReadStatuses = [:]
        retry.resolve(())
        await fulfillment(of: [stored], timeout: 3)
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, original.orderedAccounts)
        XCTAssertFalse(host.needsRecovery)
        XCTAssertFalse(manager.isStoreReady)
        await assertWalletReload(manager)
        await host.waitForReconciliation()
    }

    func testMissingKeyDuringPublicationRetriesThenRecoversOnReload() async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let keys = MemoryApprovalKeyStore()
        let stores = LockedTestValue(0)
        let retried = expectation(description: "Retry stores a new approval key")
        keys.onStore = { [weak keys] identity in
            keys?.availabilityOverrides[identity] = .missing
            if stores.increment() == 2 { retried.fulfill() }
        }
        let (manager, _, vault, host) = await startForegroundVault(at: url, keys: keys, waitForRetry: {})
        await fulfillment(of: [retried], timeout: 3)
        await host.waitForReconciliation()
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(host.needsRecovery)

        keys.onStore = nil
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertFalse(host.needsRecovery)
    }

    func testCoordinationOpenFailureAfterMutationRecoversOnReload() async throws {
        let directory = temporaryURL()
        let offline = temporaryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: offline)
        }
        let scheduled = expectation(description: "Lock failure schedules a retry")
        let (manager, _, vault, host) = await startForegroundVault(
            at: directory.appendingPathComponent("vault"),
            waitForRetry: {
                scheduled.fulfill()
                throw CancellationError()
            }
        )
        let original = try XCTUnwrap(vault.reviewCatalog())
        try await host.performSourceMutation(preparing: {}) { _ in
            try FileManager.default.moveItem(at: directory, to: offline)
        }
        await host.waitForReconciliation()
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertTrue(host.needsRecovery)

        try FileManager.default.moveItem(at: offline, to: directory)
        XCTAssertNil(vault.reviewCatalog())
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        XCTAssertEqual(vault.reviewCatalog()?.orderedAccounts, original.orderedAccounts)
        XCTAssertFalse(host.needsRecovery)
    }

    func testNativeInventoryRetiresMissingCredentialBeforeBackgroundAdmission() async throws {
        let keys = MemoryApprovalKeyStore()
        let allow = LockedTestValue(true)
        let (manager, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(), keys: keys,
            backgroundTask: { _ in
                guard allow.value else { return nil }
                return {}
            })
        let original = try XCTUnwrap(vault.reviewCatalog())
        let password = reader.passwordData
        allow.value = false
        reader.passwordData = nil
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(host.needsRecovery)

        reader.passwordData = password
        allow.value = true
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        let restored = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(restored.orderedAccounts, original.orderedAccounts)
        XCTAssertNotEqual(restored.identity.generation, original.identity.generation)
        XCTAssertFalse(host.needsRecovery)
    }

    func testMissingSourceRetriesFailedKeyDeletion() async throws {
        try await assertKeyDeletionRetries { reader, _ in reader.passwordData = nil }
    }

    func testInvalidSourceRetriesFailedKeyDeletion() async throws {
        try await assertKeyDeletionRetries { reader, _ in reader.passwordData = Data() }
    }

    func testInvalidIntegrityKeyRetriesFailedKeyDeletion() async throws {
        try await assertKeyDeletionRetries { _, integrity in integrity.error = SafariApprovalVault.Error.invalidKey }
    }

    func testChangedCredentialRetriesPublicationAfterFailedKeyDeletion() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let keys = MemoryApprovalKeyStore()
        let retry = TestGate<Void>()
        defer { retry.resolve(()) }
        let scheduled = expectation(description: "Failed key deletion schedules a retry")
        let (_, reader, vault, host) = await startForegroundVault(at: try temporaryVaultURL(), keys: keys, waitForRetry: {
            scheduled.fulfill()
            await retry.wait()
        })
        let original = try XCTUnwrap(vault.reviewCatalog())
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON
        keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)

        await host.reconcile()
        await host.waitForReconciliation()
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertFalse(keys.keys.isEmpty)
        XCTAssertTrue(host.needsRecovery)

        let stored = expectation(description: "Retry publishes the replacement wallet")
        keys.onStore = { _ in stored.fulfill() }
        keys.removeError = nil
        retry.resolve(())
        await fulfillment(of: [stored], timeout: 3)
        await host.waitForReconciliation()
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertNotEqual(recovered.identity.generation, original.identity.generation)
        XCTAssertEqual(recovered.orderedAccounts.map { $0.account.address.lowercased() },
                       [Vectors.walletCoreJSONMnemonicDerivedEthereumAddress.lowercased()])
        XCTAssertFalse(host.needsRecovery)
    }

    private func assertKeyDeletionRetries(
        _ invalidate: (KeychainCopyMatchingStub, MemoryApprovalIntegrityKeyStore) -> Void
    ) async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let keys = MemoryApprovalKeyStore()
        let integrity = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let retried = expectation(description: "Retry deletes leftover approval keys")
        let (_, reader, vault, host) = await startForegroundVault(at: url, keys: keys, integrityKeys: integrity, waitForRetry: {
            XCTAssertFalse(keys.keys.isEmpty)
            keys.removeError = nil
            keys.onRemove = { retried.fulfill() }
        })
        invalidate(reader, integrity)
        keys.removeError = SafariApprovalVault.Error.keychainFailure(errSecIO)
        await host.reconcile()
        await fulfillment(of: [retried], timeout: 3)
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertFalse(host.needsRecovery)
    }

    private func assertVaultRetryAfterWalletRecovery(persistent: Bool) async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let keys = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let retry = TestGate<Void>()
        defer { retry.resolve(()) }
        let scheduled = expectation(description: "One automatic retry scheduled")
        let repeated = expectation(description: "No extra automatic retries")
        repeated.isInverted = true
        let retryRead = expectation(description: "Retry reads the source again")
        let waiting = LockedTestValue(false)
        let released = LockedTestValue(false)
        let (manager, reader, vault, host) = await startForegroundVault(at: url, integrityKeys: keys, waitForRetry: {
            guard !waiting.value else {
                repeated.fulfill()
                throw CancellationError()
            }
            waiting.value = true
            scheduled.fulfill()
            await retry.wait()
        }, beforeInventoryRead: {
            if released.value {
                released.value = false
                retryRead.fulfill()
            }
        })
        let original = try XCTUnwrap(vault.reviewCatalog())
        reader.attributesStatus = errSecIO
        await assertWalletReload(manager, succeeds: false)
        reader.attributesStatus = errSecSuccess
        keys.error = SafariApprovalVault.Error.keychainFailure(errSecIO)
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        await fulfillment(of: [scheduled], timeout: 3)
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertNil(vault.reviewCatalog())
        let reads = reader.passwordReadCount
        if !persistent { keys.error = nil }
        released.value = true
        retry.resolve(())
        await fulfillment(of: [retryRead], timeout: 3)
        await host.waitForReconciliation()
        await fulfillment(of: [repeated], timeout: 0.1)
        XCTAssertEqual(reader.passwordReadCount, reads + 1)

        if persistent {
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertNil(vault.reviewCatalog())
            keys.error = nil
            await assertWalletReload(manager)
            await host.waitForReconciliation()
            XCTAssertEqual(reader.passwordReadCount, reads + 3)
        }
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(recovered.orderedAccounts, original.orderedAccounts)
        XCTAssertNotEqual(recovered.identity.generation, original.identity.generation)
        let recoveredReads = reader.passwordReadCount
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        XCTAssertEqual(reader.passwordReadCount, recoveredReads + 1)
    }

    private func assertSharedForegroundReload(cancelForeground: Bool, walletStatus: OSStatus = errSecSuccess) async {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let entered = expectation(description: "The ordinary reload started reading the inventory")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let hold = LockedTestValue(false)
        let (manager, reader, vault, host) = await startForegroundVault(at: url, beforeInventoryRead: {
            guard hold.value else { return }
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        })
        XCTAssertNotNil(vault.reviewCatalog())
        let initialWalletReads = reader.walletReadCount
        let initialSourceReads = reader.passwordReadCount

        reader.walletReadStatuses["wallet"] = walletStatus
        hold.value = true
        let ordinary = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 5)
        let joined = expectation(description: "Both foreground callers joined the reload")
        joined.expectedFulfillmentCount = 2
        let foreground = (0..<2).map { _ in
            Task { @MainActor in
                joined.fulfill()
                await manager.reloadForForeground()
            }
        }
        await fulfillment(of: [joined], timeout: 5)
        if cancelForeground { foreground.forEach { $0.cancel() } }
        hold.value = false
        release.signal()
        let loaded = await ordinary.value
        for task in foreground { await task.value }
        await host.waitForReconciliation()
        XCTAssertEqual(loaded, walletStatus == errSecSuccess)
        let expectedSourceReads = cancelForeground ? 0 : 1
        let inventoryChecks = walletStatus == errSecSuccess ? 1 : 0
        XCTAssertEqual(reader.passwordReadCount, initialSourceReads + expectedSourceReads + inventoryChecks)
        XCTAssertEqual(reader.walletReadCount, initialWalletReads + 1 + expectedSourceReads)
    }

    func testWalletReloadRepublishesVaultAfterSourceReadFailure() async throws {
        try await assertWalletReloadRepublishesVault(overlappingFailure: false)
    }

    func testWalletReloadRepublishesVaultAfterOverlappingSourceReadFailure() async throws {
        try await assertWalletReloadRepublishesVault(overlappingFailure: true)
    }

    private func assertWalletReloadRepublishesVault(overlappingFailure: Bool) async throws {
        let url = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
        }
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        let reading = expectation(description: "Vault source read is in progress")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            let status = reader.copyMatching(query, result)
            if status == errSecIO {
                reading.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            return status
        }))
        let vault = SafariApprovalVault(fileURL: url, keyStore: MemoryApprovalKeyStore())
        let host = SafariApprovalVaultHost(
            vault: vault, defaults: defaults, integrityKeyStore: MemoryApprovalIntegrityKeyStore(key: integrityKey),
            notificationCenter: NotificationCenter(), waitForReconciliationRetry: { throw CancellationError() },
            sourceSnapshot: manager.makeSafariApprovalSourceReader()
        )
        manager.approvalVaultHost = host
        await assertWalletReload(manager)
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let original = try XCTUnwrap(vault.reviewCatalog())
        let token = try manager.repository.validity.token()

        reader.walletReadStatuses["wallet"] = errSecIO
        await host.reconcile()
        await fulfillment(of: [reading], timeout: 5)
        reader.walletReadStatuses = [:]
        if overlappingFailure {
            let started = expectation(description: "Reload started during the vault read")
            let reload = Task { @MainActor in
                started.fulfill()
                return await manager.reloadFromStore()
            }
            await fulfillment(of: [started], timeout: 5)
            await Task { @MainActor in _ = resume.signal() }.value
            let loaded = await reload.value
            XCTAssertTrue(loaded)
        } else {
            resume.signal()
            await host.waitForReconciliation()
            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertNil(vault.reviewCatalog())
            await assertWalletReload(manager)
        }
        await host.waitForReconciliation()
        XCTAssertFalse(token.isCurrent)
        XCTAssertTrue(manager.isStoreReady)
        let recovered = try XCTUnwrap(vault.reviewCatalog())
        XCTAssertEqual(recovered.orderedAccounts, original.orderedAccounts)
        XCTAssertNotEqual(recovered.identity.generation, original.identity.generation)

        let reads = reader.walletReadCount
        await assertWalletReload(manager)
        await host.waitForReconciliation()
        XCTAssertEqual(reader.walletReadCount, reads + 1)
    }

    func testLockedKeychainPreservesPublicationAndRetriesAfterUnlock() async throws {
        for sourceIsLocked in [true, false] {
            let url = temporaryURL()
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.appendingPathExtension("coordination-lock"))
            }
            let keys = MemoryApprovalKeyStore()
            let integrityKeys = MemoryApprovalIntegrityKeyStore(key: integrityKey)
            let vault = SafariApprovalVault(fileURL: url, keyStore: keys)
            let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = try fixture().source
            let isLocked = LockedTestValue(false)
            let sourceReads = LockedTestValue(0)
            let unlockedRetry = expectation(description: "Protected-data unlock retries publication")
            let notifications = NotificationCenter()
            let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
            let host = SafariApprovalVaultHost(
                vault: vault,
                defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
                integrityKeyStore: integrityKeys,
                notificationCenter: notifications,
                waitToReconcile: { await reconciliationQueue.wait() },
                sourceSnapshot: {
                    let readCount = sourceReads.withValue {
                        $0 += 1
                        return $0
                    }
                    if readCount == 3 { unlockedRetry.fulfill() }
                    if sourceIsLocked && isLocked.value {
                        throw WalletCredentialError.failedToRead(errSecInteractionNotAllowed)
                    }
                    return source.copyForTesting()
            }
            )
            await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
            await host.waitForReconciliation()
            let identity = try XCTUnwrap(vault.reviewCatalog()?.identity)
            let envelope = try Data(contentsOf: url)
            let publishedKeys = keys.keys
            let metadataKey = "SafariApprovalVault.hostPublicationMetadata.v1"
            let metadata = try XCTUnwrap(defaults.data(forKey: metadataKey))

            isLocked.value = true
            if !sourceIsLocked {
                integrityKeys.error = SafariApprovalVault.Error.keychainFailure(errSecInteractionNotAllowed)
            }
            await host.reconcile()
            await host.waitForReconciliation()

            XCTAssertEqual(sourceReads.value, 2)
            XCTAssertEqual(vault.reviewCatalog()?.identity, identity)
            XCTAssertEqual(try Data(contentsOf: url), envelope)
            XCTAssertEqual(keys.keys, publishedKeys)
            XCTAssertEqual(defaults.data(forKey: metadataKey), metadata)

            isLocked.value = false
            integrityKeys.error = nil
            notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            await fulfillment(of: [unlockedRetry], timeout: 2)
            await host.waitForReconciliation()

            XCTAssertEqual(sourceReads.value, 3)
            XCTAssertEqual(vault.reviewCatalog()?.identity, identity)
            XCTAssertEqual(try Data(contentsOf: url), envelope)
            XCTAssertEqual(keys.keys, publishedKeys)
            XCTAssertEqual(defaults.data(forKey: metadataKey), metadata)
        }
    }
#endif

#if os(iOS) || os(visionOS)
    func testMissingRotatedAndUnavailableIntegrityKeysFailClosed() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keys = MemoryApprovalKeyStore()
        let integrityKeys = MemoryApprovalIntegrityKeyStore(key: integrityKey)
        let vault = SafariApprovalVault(
            fileURL: url,
            keyStore: keys,
            canEvaluateAuthentication: { _, _ in true },
            authentication: { _, _, _ in true },
            randomKey: { SecretBytes(copying: Data(repeating: 19, count: 32)) }
        )
        let suite = "SafariApprovalVaultHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try fixture().source
        let reconciliationQueue = ReconciliationTestGate(label: "SafariApprovalVaultHostTests.reconciliation")
        let host = SafariApprovalVaultHost(
            vault: vault,
            defaults: UserDefaultsPreferenceStorage(suiteName: suite)!,
            integrityKeyStore: integrityKeys,
            waitToReconcile: { await reconciliationQueue.wait() },
            sourceSnapshot: { source.copyForTesting() }
        )
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await host.waitForReconciliation()
        let first = try XCTUnwrap(vault.reviewCatalog()?.identity)

        integrityKeys.key = nil
        await host.reconcile()
        await host.waitForReconciliation()
        let afterMissing = try XCTUnwrap(
            vault.reviewCatalog()?.identity
        )
        XCTAssertNotEqual(afterMissing.generation, first.generation)

        integrityKeys.key = Data(repeating: 0xd0, count: 32)
        await host.reconcile()
        await host.waitForReconciliation()
        let afterRotation = try XCTUnwrap(
            vault.reviewCatalog()?.identity
        )
        XCTAssertNotEqual(
            afterRotation.generation,
            afterMissing.generation
        )

        integrityKeys.error = SafariApprovalVault.Error.keychainFailure(errSecIO)
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertEqual(try Data(contentsOf: url), Data())

        integrityKeys.error = nil
        await host.reconcile()
        await host.waitForReconciliation()
        XCTAssertNotNil(vault.reviewCatalog())
        XCTAssertEqual(keys.keys.count, 1)
    }
#endif

    func testEverySafariTargetExcludesSourceWalletKeychain() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("Wallet.xcodeproj/project.xcproj").path) {
            let parent = root.deletingLastPathComponent()
            guard parent.path != root.path else { throw CocoaError(.fileNoSuchFile) }
            root = parent
        }
        let mobilePaths = [
            "Safari iOS/Safari iOS.entitlements",
            "Safari visionOS/Safari visionOS.entitlements",
        ]
        for relativePath in mobilePaths {
            let data = try Data(contentsOf: root.appendingPathComponent(relativePath))
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                ) as? [String: Any]
            )
            let groups = try XCTUnwrap(
                plist["keychain-access-groups"] as? [String]
            )
            XCTAssertFalse(groups.contains("$(AppIdentifierPrefix)org.lil.keychain"))
            XCTAssertTrue(groups.contains(
                "$(AppIdentifierPrefix)org.lil.wallet.safari-approval"
            ))
            XCTAssertEqual(Set(groups), [
                "$(AppIdentifierPrefix)org.lil.wallet.safari-approval",
                "$(AppIdentifierPrefix)org.lil.wallet.rpc-auth",
            ])
        }

        let macData = try Data(contentsOf: root.appendingPathComponent(
            "Safari macOS/Safari.entitlements"
        ))
        let macPlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: macData,
                options: [],
                format: nil
            ) as? [String: Any]
        )
        XCTAssertEqual(
            macPlist["keychain-access-groups"] as? [String],
            ["$(AppIdentifierPrefix)org.lil.wallet.rpc-auth"]
        )

        let trustedTargets: [(String, Set<String>)] = [
            (
                "App iOS/Wallet iOS.entitlements",
                [
                    "$(AppIdentifierPrefix)org.lil.keychain",
                    "$(AppIdentifierPrefix)org.lil.wallet.safari-approval",
                    "$(AppIdentifierPrefix)org.lil.wallet.rpc-auth",
                ]
            ),
            (
                "App visionOS/Big Wallet visionOS.entitlements",
                [
                    "$(AppIdentifierPrefix)org.lil.keychain",
                    "$(AppIdentifierPrefix)org.lil.wallet.safari-approval",
                    "$(AppIdentifierPrefix)org.lil.wallet.rpc-auth",
                ]
            ),
            (
                "App macOS/Supporting Files/Wallet macOS.entitlements",
                [
                    "$(AppIdentifierPrefix)org.lil.keychain",
                    "$(AppIdentifierPrefix)org.lil.wallet.rpc-auth",
                ]
            ),
            (
                "Big Wallet Ambient/Big Wallet Ambient.entitlements",
                [
                    "$(AppIdentifierPrefix)org.lil.keychain",
                    "$(AppIdentifierPrefix)org.lil.wallet.rpc-auth",
                ]
            ),
        ]
        for (relativePath, expectedGroups) in trustedTargets {
            let data = try Data(
                contentsOf: root.appendingPathComponent(relativePath)
            )
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                ) as? [String: Any]
            )
            XCTAssertEqual(
                Set(try XCTUnwrap(
                    plist["keychain-access-groups"] as? [String]
                )),
                expectedGroups,
                relativePath
            )
        }
    }
}

private final class ReconciliationTestGate: Sendable {
    private let gate = Mutex<TestGate<Void>?>(nil)

    init(label: String) {}
    func suspend() { gate.withLock { if $0 == nil { $0 = TestGate<Void>() } } }
    func resume() {
        let pending = gate.withLock { gate in
            defer { gate = nil }
            return gate
        }
        pending?.resolve(())
    }
    func wait() async {
        let pending = gate.withLock { $0 }
        await pending?.wait()
    }
}

private final class ProtectedApprovalKeychainFixture: Sendable {
    private struct State {
        var keys: [String: Data] = [:]
        var events: [String] = []
        var availabilityStatus: OSStatus = errSecInteractionNotAllowed
        var loadStatus: OSStatus = errSecSuccess
        var deleteStatus: OSStatus = errSecSuccess
        var addStatus: (@Sendable (String) -> OSStatus)? = nil
        var availabilityStatuses: [String: OSStatus] = [:]
        var availabilityReads: Int = 0
        var protectedKeyReads: Int = 0
    }
    private let state = Mutex(State())

    var keys: [String: Data] {
        get { state.withLock { $0.keys } }
        set { state.withLock { $0.keys = newValue } }
    }

    var events: [String] {
        get { state.withLock { $0.events } }
        set { state.withLock { $0.events = newValue } }
    }

    var availabilityStatus: OSStatus {
        get { state.withLock { $0.availabilityStatus } }
        set { state.withLock { $0.availabilityStatus = newValue } }
    }

    var loadStatus: OSStatus {
        get { state.withLock { $0.loadStatus } }
        set { state.withLock { $0.loadStatus = newValue } }
    }

    var deleteStatus: OSStatus {
        get { state.withLock { $0.deleteStatus } }
        set { state.withLock { $0.deleteStatus = newValue } }
    }

    var addStatus: (@Sendable (String) -> OSStatus)? {
        get { state.withLock { $0.addStatus } }
        set { state.withLock { $0.addStatus = newValue } }
    }

    var availabilityStatuses: [String: OSStatus] {
        get { state.withLock { $0.availabilityStatuses } }
        set { state.withLock { $0.availabilityStatuses = newValue } }
    }

    var availabilityReads: Int {
        get { state.withLock { $0.availabilityReads } }
        set { state.withLock { $0.availabilityReads = newValue } }
    }

    var protectedKeyReads: Int {
        get { state.withLock { $0.protectedKeyReads } }
        set { state.withLock { $0.protectedKeyReads = newValue } }
    }

    func recordEvent(_ event: String) { state.withLock { $0.events.append(event) } }
    func clearEvents() { state.withLock { $0.events.removeAll() } }

    var store: SafariApprovalKeychainStore { SafariApprovalKeychainStore(
        add: { [unowned self] query, _ in
            state.withLock { $0.events.append("add") }
            let query = query as NSDictionary
            guard let account = query[kSecAttrAccount] as? String,
                  let data = query[kSecValueData] as? Data else {
                return errSecParam
            }
            XCTAssertNotNil(query[kSecAttrAccessControl])
            XCTAssertEqual(query[kSecAttrService] as? String, SafariApprovalKeychainStore.service)
            XCTAssertEqual(query[kSecAttrAccessGroup] as? String, SafariApprovalKeychainStore.accessGroup)
            XCTAssertNil(keys[account])
            if let status = addStatus?(account), status != errSecSuccess { return status }
            state.withLock { $0.keys[account] = data }
            return errSecSuccess
        },
        copyMatching: { [unowned self] query, result in
            let query = query as NSDictionary
            guard let context = query[kSecUseAuthenticationContext] as? LAContext else {
                XCTFail("Approval keys require an explicit authentication context")
                return errSecParam
            }
            if query[kSecMatchLimit] as? String == kSecMatchLimitAll as String {
                state.withLock { $0.availabilityReads += 1 }
                XCTAssertNil(query[kSecAttrAccount])
                XCTAssertNil(query[kSecReturnData])
                XCTAssertEqual(query[kSecReturnAttributes] as? Bool, true)
                XCTAssertTrue(context.interactionNotAllowed)
                guard availabilityStatus == errSecSuccess else { return availabilityStatus }
                result?.pointee = keys.keys.map { [kSecAttrAccount as String: $0] } as CFArray
                return keys.isEmpty ? errSecItemNotFound : errSecSuccess
            }
            guard let account = query[kSecAttrAccount] as? String else {
                XCTFail("Account key queries require an exact identity")
                return errSecParam
            }
            guard let data = keys[account] else { return errSecItemNotFound }
            if query[kSecReturnData] as? Bool == true {
                state.withLock { $0.protectedKeyReads += 1 }
                XCTAssertFalse(context.interactionNotAllowed)
                guard loadStatus == errSecSuccess else { return loadStatus }
                result?.pointee = data as CFData
                return errSecSuccess
            }
            state.withLock { $0.availabilityReads += 1 }
            XCTAssertEqual(query[kSecReturnAttributes] as? Bool, true)
            XCTAssertTrue(context.interactionNotAllowed)
            return availabilityStatuses[account] ?? availabilityStatus
        },
        delete: { [unowned self] query in
            state.withLock { $0.events.append("delete") }
            let query = query as NSDictionary
            XCTAssertEqual(query[kSecAttrService] as? String, SafariApprovalKeychainStore.service)
            XCTAssertEqual(query[kSecAttrAccessGroup] as? String, SafariApprovalKeychainStore.accessGroup)
            XCTAssertNil(query[kSecAttrAccount])
            guard deleteStatus == errSecSuccess else { return deleteStatus }
            state.withLock { $0.keys.removeAll() }
            return errSecSuccess
        }
    ) }
}

final class MemoryApprovalKeyStore: SafariApprovalKeyStoring {
    private struct State {
        var keys: [SafariApprovalKeyIdentity: Data] = [:]
        var availabilityOverrides: [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] = [:]
        var loadedIdentities: [SafariApprovalKeyIdentity] = []
        var availabilityRequests: [[SafariApprovalKeyIdentity]] = []
        var loadedContext: ObjectIdentifier? = nil
        var onLoad: (@Sendable () -> Void)? = nil
        var onAvailability: (@Sendable () -> Void)? = nil
        var onStore: (@Sendable (SafariApprovalKeyIdentity) -> Void)? = nil
        var onRemove: (@Sendable () -> Void)? = nil
        var storeError: (any Swift.Error)? = nil
        var removeError: (any Swift.Error)? = nil
    }
    private let state = Mutex(State())

    var keys: [SafariApprovalKeyIdentity: Data] {
        get { state.withLock { $0.keys } }
        set { state.withLock { $0.keys = newValue } }
    }

    var availabilityOverrides: [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] {
        get { state.withLock { $0.availabilityOverrides } }
        set { state.withLock { $0.availabilityOverrides = newValue } }
    }

    var loadedIdentities: [SafariApprovalKeyIdentity] {
        get { state.withLock { $0.loadedIdentities } }
        set { state.withLock { $0.loadedIdentities = newValue } }
    }

    var availabilityRequests: [[SafariApprovalKeyIdentity]] {
        get { state.withLock { $0.availabilityRequests } }
        set { state.withLock { $0.availabilityRequests = newValue } }
    }

    var loadedContext: ObjectIdentifier? {
        get { state.withLock { $0.loadedContext } }
        set { state.withLock { $0.loadedContext = newValue } }
    }

    var onLoad: (@Sendable () -> Void)? {
        get { state.withLock { $0.onLoad } }
        set { state.withLock { $0.onLoad = newValue } }
    }

    var onAvailability: (@Sendable () -> Void)? {
        get { state.withLock { $0.onAvailability } }
        set { state.withLock { $0.onAvailability = newValue } }
    }

    var onStore: (@Sendable (SafariApprovalKeyIdentity) -> Void)? {
        get { state.withLock { $0.onStore } }
        set { state.withLock { $0.onStore = newValue } }
    }

    var onRemove: (@Sendable () -> Void)? {
        get { state.withLock { $0.onRemove } }
        set { state.withLock { $0.onRemove = newValue } }
    }

    var storeError: (any Swift.Error)? {
        get { state.withLock { $0.storeError } }
        set { state.withLock { $0.storeError = newValue } }
    }

    var removeError: (any Swift.Error)? {
        get { state.withLock { $0.removeError } }
        set { state.withLock { $0.removeError = newValue } }
    }

    @discardableResult
    func removeKey(identity: SafariApprovalKeyIdentity) -> Data? {
        state.withLock { $0.keys.removeValue(forKey: identity) }
    }

    func removeAllKeys() { state.withLock { $0.keys.removeAll() } }

    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws {
        onStore?(identity)
        try state.withLock { state in
            if let error = state.storeError { throw error }
            state.keys[identity] = key.testData
        }
    }

    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes {
        let key = try state.withLock { state in
            state.loadedContext = ObjectIdentifier(context)
            state.loadedIdentities.append(identity)
            guard let key = state.keys[identity] else { throw SafariApprovalVault.Error.invalidKey }
            return key
        }
        onLoad?()
        return SecretBytes(copying: key)
    }

    func availability(identities: [SafariApprovalKeyIdentity]) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] {
        state.withLock { $0.availabilityRequests.append(identities) }
        onAvailability?()
        return state.withLock { state in
            Dictionary(uniqueKeysWithValues: identities.map { identity in
                (identity, state.availabilityOverrides[identity] ?? (state.keys[identity] == nil ? .missing : .present))
            })
        }
    }

    func removeAll() throws {
        onRemove?()
        try state.withLock { state in
            if let error = state.removeError { throw error }
            state.keys.removeAll()
        }
    }
}

private final class MemoryApprovalIntegrityKeyStore: SafariApprovalIntegrityKeyStoring {
    let onLoad = LockedTestValue<(@Sendable () -> Void)?>(nil)
    private struct State {
        var key: Data?
        var error: (any Swift.Error)?
        var nextByte: UInt8 = 0xc0
    }
    private let state: Mutex<State>

    var key: Data? {
        get { state.withLock { $0.key } }
        set { state.withLock { $0.key = newValue } }
    }
    var error: (any Swift.Error)? {
        get { state.withLock { $0.error } }
        set { state.withLock { $0.error = newValue } }
    }

    init(key: Data?) { state = Mutex(State(key: key)) }
    func loadOrCreate() throws -> SecretBytes {
        onLoad.value?()
        return try state.withLock { state in
            if let error = state.error { throw error }
            if let key = state.key { return SecretBytes(copying: key) }
            let key = Data(repeating: state.nextByte, count: 32)
            state.nextByte &+= 1
            state.key = key
            return SecretBytes(copying: key)
        }
    }
}

private extension WalletRepository {
    func signalAfterCurrentRead(_ completed: DispatchSemaphore) {
        completed.signal()
    }
}

private extension SafariApprovalVault {
    func unlockSignerForTesting(reason: String) async -> WalletSigningPreparation? {
        guard let selected = reviewCatalog()?.orderedAccounts.first,
              case .unlocked(_, let signer) = await unlockResult(
                  reason: reason, cancelTitle: AuthorityMessages.testingEnglish[.cancel],
                  scope: walletSigningScopeForTesting(approvedAccount: WalletAccountDescriptor(walletID: selected.walletId, account: selected.account))
              ) else { return nil }
        return signer
    }
}

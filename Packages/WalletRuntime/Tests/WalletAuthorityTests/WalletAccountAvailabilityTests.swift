import Foundation
import Security
import Synchronization
import WalletDomain
import XCTest
@testable import WalletAuthority

@MainActor
final class WalletAccountAvailabilityTests: XCTestCase {
    func testNativeAvailabilityUsesCurrentSelectedWalletWithoutReadingPassword() throws {
        let data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        let wallet = try XCTUnwrap(WalletContainer(validating: "wallet", data: data))
        let account = try XCTUnwrap(wallet.accounts.first)
        let descriptor = WalletAccountDescriptor(walletID: wallet.id, account: account)
        let reader = KeychainCopyMatchingStub()
        reader.walletData = [wallet.id: data, "unrelated": Data("corrupt".utf8)]
        let acquire = WalletAccountAvailability.keychain(Keychain(copyMatching: reader.copyMatching))
        let lease = try XCTUnwrap(try acquire([descriptor]))
        defer { lease.release() }
        XCTAssertTrue(lease.isValid)
        reader.walletReadStatuses = [wallet.id: errSecIO]
        XCTAssertFalse(lease.isValid)
        reader.walletReadStatuses = [:]
        XCTAssertTrue(lease.isValid)
        reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        XCTAssertFalse(lease.isValid)
        reader.walletData.removeValue(forKey: wallet.id)
        XCTAssertFalse(lease.isValid)
        XCTAssertEqual(reader.passwordReadCount, 0)
    }

    func testUnboundSourceFailsClosedAndReleasedValidationCannotBeReused() throws {
        let source = WalletAccountAvailability()
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        XCTAssertNil(try source.acquire([account]))
        let releases = Mutex(0)
        source.bind { accounts in
            WalletAccountAvailabilityLease(validate: { accounts == [account] },
                                           release: { releases.withLock { $0 += 1 } })
        }
        let lease = try XCTUnwrap(try source.acquire([account]))
        XCTAssertTrue(lease.isValid)
        lease.release()
        lease.release()
        XCTAssertFalse(lease.isValid)
        XCTAssertEqual(releases.withLock { $0 }, 1)
    }

    func testCancellationDuringAvailabilityReadRejectsLateValidation() async {
        let entered = expectation(description: "Availability read started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let lease = WalletAccountAvailabilityLease(validate: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return true
        })
        let pending = Task.detached { lease.isValid }
        await fulfillment(of: [entered], timeout: 2)
        pending.cancel()
        release.signal()
        let valid = await pending.value
        XCTAssertFalse(valid)
        lease.release()
    }

    func testCancellationInsideGrantValidationCannotPersistPermission() async throws {
        let fixture = try ApprovedExecutionTestFixture(accountAvailability: { _ in
            WalletAccountAvailabilityLease(validate: {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            })
        })
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        let permit = try fixture.authorize(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                                        initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount])
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        let store = fixture.store
        let result = await Task.detached {
            store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion)
        }.value
        XCTAssertEqual(result, .ownershipLost)
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged authority") }
        XCTAssertNil(authority.ethereumAccount)
    }

    func testGrantRechecksTheReviewedRouteAfterContentionAndHoldsItThroughCommit() async throws {
        let reviewed = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let changed = EthereumNetwork(chainId: reviewed.chainId, name: reviewed.name, symbol: reviewed.symbol,
            nativeCurrencyDecimals: reviewed.nativeCurrencyDecimals, rpcEndpoint: .unauthenticated(
                try XCTUnwrap(URL(string: "https://replacement.example/"))),
            isTestnet: false, mightShowPrice: false, explorer: nil)
        for replace in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("network.lock")
            let writer = AuthorityFileLock(fileURL: url)
            let reader = AuthorityFileLock(fileURL: url)
            let route = LockedTestValue(reviewed)
            let checks = LockedTestValue(0)
            let releases = LockedTestValue(0)
            let fixture = try ApprovedExecutionTestFixture(accountAvailability: { _ in
                WalletAccountAvailabilityLease(validate: {
                    checks.increment()
                    XCTAssertEqual(try? writer.tryAcquire(), false)
                    return true
                }, release: { releases.increment() })
            }, networkAvailability: { selected throws(WalletAccountAvailability.AcquisitionError) in
                try WalletAccountAvailability.acquireNetwork(selected, lock: reader) { route.value }
            })
            let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
                normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
            let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
            let permit = try fixture.authorize(snapshot: snapshot,
                action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                    initiallyConnectedProviders: [], network: reviewed)),
                decision: .accountSelection(.init(accounts: [account], ethereumNetwork: reviewed)),
                accounts: [account.specificAccount])
            XCTAssertTrue(permit.consumeExecution())
            let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
            XCTAssertTrue(try writer.tryAcquire())
            guard case .retry = fixture.store.attemptCompletion(permit: permit, result: completion) else {
                return XCTFail("A contended grant must retry before changing permissions")
            }
            XCTAssertEqual(releases.value, 1)
            if replace { route.value = changed }
            writer.release()
            let bridge = ExtensionBridge(store: fixture.store)
            let completed = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(completed, .persisted)
            XCTAssertEqual(releases.value, 2)
            XCTAssertEqual(checks.value, replace ? 0 : 1)
            XCTAssertTrue(try writer.tryAcquire())
            writer.release()
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected current authority") }
            XCTAssertEqual(authority.ethereumAccount, replace ? nil : account)
        }
    }

    func testBlockedAvailabilityPreparationKeepsBridgeResponsiveAndHonorsRevocation() async throws {
        for switching in [false, true] {
            let gate = AvailabilityPreparationGate(entered: expectation(description: "Availability preparation started"))
            defer { gate.release.signal() }
            let fixture = try completionFixture(switching: switching, accountAvailability: gate.acquire)
            gate.isBlocking.value = true
            let pending = Task { await fixture.complete() }
            defer { pending.cancel() }
            await fulfillment(of: [gate.entered], timeout: 2)

            let progressed = expectation(description: "Bridge reads and revocation finished during preparation")
            let didProgress = LockedTestValue(false)
            let progress = Task {
                defer { progressed.fulfill() }
                guard case .snapshot = await fixture.bridge.configurationSnapshot(
                    configurationKey: "https://unrelated.example", profileIdentifier: nil
                ), case .found = await fixture.bridge.load(handle: fixture.handle),
                      case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                        configurationKey: fixture.configurationKey, profileIdentifier: nil
                      ), case .revoked = await fixture.bridge.revoke(
                        configurationKey: fixture.configurationKey, provider: .ethereum,
                        attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                        expected: authority.version, profileIdentifier: nil
                      ) else { return XCTFail("Expected bridge progress while availability preparation is blocked") }
                didProgress.value = true
            }
            await fulfillment(of: [progressed], timeout: 2)
            XCTAssertTrue(didProgress.value)
            XCTAssertEqual(gate.leaseReleases.value, 0)
            gate.release.signal()
            await progress.value
            let result = await pending.value
            XCTAssertEqual(result, switching ? .ownershipLost : .persisted)
            XCTAssertEqual(gate.leaseReleases.value, 1)
            XCTAssertEqual(gate.leaseValidations.value, 0)
            guard case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                configurationKey: fixture.configurationKey, profileIdentifier: nil
            ), case .response(let delivery) = await fixture.bridge.prepareResponseDelivery(
                id: fixture.handle.id, configurationKey: fixture.configurationKey,
                requestToken: fixture.handle.requestToken, profileIdentifier: nil, access: .worker
            ), let response = delivery.json["response"] as? [String: Any],
                  let error = response["error"] as? [String: Any] else {
                return XCTFail("Expected the revocation response")
            }
            XCTAssertNil(authority.ethereumAccount)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
            XCTAssertEqual(error["code"] as? Int, 4100)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
        }
    }

    func testCancellationDuringAvailabilityPreparationReleasesLateLeaseWithoutGranting() async throws {
        for switching in [false, true] {
            let gate = AvailabilityPreparationGate(entered: expectation(description: "Cancellable availability preparation started"))
            defer { gate.release.signal() }
            let fixture = try completionFixture(switching: switching, accountAvailability: gate.acquire)
            gate.isBlocking.value = true
            let pending = Task { await fixture.complete() }
            defer { pending.cancel() }
            await fulfillment(of: [gate.entered], timeout: 2)
            pending.cancel()
            gate.release.signal()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            XCTAssertEqual(gate.leaseReleases.value, 1)
            XCTAssertEqual(gate.leaseValidations.value, 0)
            guard case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                configurationKey: fixture.configurationKey, profileIdentifier: nil
            ), case .pending = await fixture.bridge.prepareResponseDelivery(
                id: fixture.handle.id, configurationKey: fixture.configurationKey,
                requestToken: fixture.handle.requestToken, profileIdentifier: nil, access: .worker
            ) else { return XCTFail("Canceled preparation must leave the request uncommitted") }
            XCTAssertEqual(authority.ethereumAccount, switching ? fixture.account : nil)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    private struct CompletionFixture {
        let bridge: ExtensionBridge
        let handle: RequestHandle
        let configurationKey: String
        let account: WalletAccountDescriptor
        let complete: @Sendable () async -> ExtensionBridge.StoreMutationResult
    }

    private func completionFixture(
        switching: Bool,
        accountAvailability: @escaping WalletAccountAvailability.Acquire
    ) throws -> CompletionFixture {
        let fixture = try ApprovedExecutionTestFixture(accountAvailability: accountAvailability)
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let bridge = ExtensionBridge(store: fixture.store)
        if switching {
            try fixture.establishGrant(account)
            let snapshot = try fixture.enqueue(id: 1, name: "switchEthereumChain", provider: .ethereum,
                body: ["address": account.normalizedAddress, "chainId": "0x1", "object": ["chainId": "0xa"]])
            return CompletionFixture(bridge: bridge, handle: snapshot.handle,
                configurationKey: snapshot.configurationKey, account: account,
                complete: { await bridge.completeImmediate(handle: snapshot.handle, resolution: .ethereumChain("0xa")) })
        }
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        let permit = try fixture.authorize(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                                        initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount])
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        return CompletionFixture(bridge: bridge, handle: snapshot.handle,
            configurationKey: snapshot.configurationKey, account: account,
            complete: { await bridge.complete(permit: permit, result: completion) })
    }
}

private final class AvailabilityPreparationGate: Sendable {
    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    let isBlocking = LockedTestValue(false)
    let leaseReleases = LockedTestValue(0)
    let leaseValidations = LockedTestValue(0)

    init(entered: XCTestExpectation) { self.entered = entered }

    func acquire(_ accounts: Set<WalletAccountDescriptor>) -> WalletAccountAvailabilityLease? {
        guard isBlocking.value else { return WalletAccountAvailabilityLease(validate: { true }) }
        entered.fulfill()
        guard release.wait(timeout: .now() + 5) == .success else {
            XCTFail("Availability preparation was not released")
            return nil
        }
        return WalletAccountAvailabilityLease(validate: { [leaseValidations] in
            leaseValidations.increment()
            return true
        }, release: { [leaseReleases] in leaseReleases.increment() })
    }
}

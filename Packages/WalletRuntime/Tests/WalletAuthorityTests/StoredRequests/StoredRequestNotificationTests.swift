import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNotificationTests: StoredRequestTestCase {
    func testConfigurationNotificationsSurviveDocumentAcknowledgementAndRelease() async throws {
        let store = removalStore()
        XCTAssertEqual(store.takeNotifications(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.path))
        let grant = try await grantAuthority(authorityTestAccount(), id: 80_301)
        let key = grant.request.configurationKey
        let notice = try XCTUnwrap(store.takeNotifications()?.first)
        XCTAssertEqual(notice.configurationKey, key)
        let access = NativeRequestContext.ResponseAccess.document(testDocumentIdentity)
        XCTAssertEqual(store.delivery.acknowledgeResponse(handle: grant.handle, configurationKey: key, access: access), .persisted)
        XCTAssertEqual(store.delivery.releaseResponse(handle: grant.handle, configurationKey: key, access: access), .persisted)

        guard case .available(let records, true) = removalStore().listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("Recovery must retain the notification after release")
        }
        XCTAssertTrue(records.isEmpty)
        for _ in 0..<2 {
            XCTAssertEqual(removalStore().takeNotifications(), [notice])
        }
        let exhausted = try Data(contentsOf: defaultProfileURL)
        XCTAssertEqual(removalStore().takeNotifications(), [])
        guard case .available(_, false) = removalStore().listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("The notification budget must survive worker restarts")
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), exhausted)
    }

    func testFreshNotificationTakesSkipRetriesWithoutChargingOrWriting() async throws {
        let account = authorityTestAccount()
        let first = try await grantAuthority(account, id: 80_305)
        let store = removalStore()
        let initial = try XCTUnwrap(store.takeNotifications(includeRetries: false))
        XCTAssertEqual(initial.map(\.configurationKey), [first.request.configurationKey])
        let observer = removalStore { io in
            io.replace = { _, _ in XCTFail("An empty notification pass must not publish") }
        }
        XCTAssertEqual(observer.takeNotifications(includeRetries: false), [])
        let second = try await grantAuthority(account, id: 80_306, host: "second.example")
        let fresh = try XCTUnwrap(store.takeNotifications(includeRetries: false))
        XCTAssertEqual(fresh.map(\.configurationKey), [second.request.configurationKey])
        for _ in 0..<2 {
            XCTAssertEqual(removalStore().takeNotifications(), initial + fresh)
        }
        XCTAssertEqual(removalStore().takeNotifications(), [])
    }

    func testNotificationCyclesDrainAtCapacityOncePerChangeAcrossStoreReopens() async throws {
        _ = try await removalSnapshot()
        var state = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
        let keys = (0..<WireProtocol.maximumOrigins).map { "https://site-\($0).example" }
        for key in keys { state.notifications.enqueue(key, at: clock.date) }
        try ExtensionRequestProfileCodec.encode(state).write(to: defaultProfileURL, options: .atomic)

        let pageSize = WireProtocol.maximumRetainedRequests
        var original = [ConfigurationNotification]()
        for cycle in 1...3 {
            let token = attempt(for: cycle)
            var received = [ConfigurationNotification]()
            for offset in stride(from: 0, to: keys.count, by: pageSize) {
                let batch = try XCTUnwrap(removalStore().takeNotifications(includeRetries: cycle > 1, cycleToken: token))
                XCTAssertEqual(batch.map(\.configurationKey), Array(keys.dropFirst(offset).prefix(pageSize)))
                received.append(contentsOf: batch)
            }
            if cycle == 1 {
                XCTAssertEqual(Set(received.map(\.token)).count, keys.count)
                original = received
            } else {
                XCTAssertEqual(received, original)
            }
            let observer = removalStore { io in
                io.replace = { _, _ in XCTFail("A completed cycle must not write another reservation") }
            }
            XCTAssertEqual(observer.takeNotifications(includeRetries: false, cycleToken: token), [])
            XCTAssertEqual(observer.takeNotifications(includeRetries: true, cycleToken: token), [])
        }
        XCTAssertEqual(removalStore().takeNotifications(), [])
    }

    func testMalformedNotificationCycleDoesNotConsumeAnAttempt() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 80_307)
        let initial = try Data(contentsOf: defaultProfileURL)
        let valid = attempt(for: 0xab)
        for invalid in ["", String(valid.dropLast()), valid + "0", valid.uppercased(), String(repeating: "g", count: 32)] {
            XCTAssertNil(removalStore().takeNotifications(cycleToken: invalid))
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), initial)
        }
        XCTAssertEqual(removalStore().takeNotifications(includeRetries: false, cycleToken: valid)?.count, 1)
    }

    func testInterleavedNotificationCyclesCannotReserveTheSameChangeTwice() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 80_308)
        let first = attempt(for: 1)
        let second = attempt(for: 2)
        let batch = try XCTUnwrap(removalStore().takeNotifications(includeRetries: false, cycleToken: first))
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: second), batch)
        let reserved = try Data(contentsOf: defaultProfileURL)
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: first), [])
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: second), [])
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), reserved)
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: attempt(for: 3)), batch)
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: attempt(for: 4)), [])
    }

    @MainActor
    func testConfigurationNotificationAcksAreScopedToProfileAndChange() async throws {
        let account = authorityTestAccount()
        let profile = UUID()
        let store = removalStore()
        _ = try await grantAuthority(account, id: 80_310)
        _ = try await grantAuthority(account, id: 80_311, profileIdentifier: profile)
        let first = try XCTUnwrap(store.takeNotifications()?.first)
        let other = try XCTUnwrap(store.takeNotifications(profileIdentifier: profile)?.first)
        XCTAssertNotEqual(other.token, first.token)
        XCTAssertEqual(store.acknowledgeConfigurationNotifications([first.token], profileIdentifier: profile), .persisted)
        XCTAssertEqual(store.takeNotifications(profileIdentifier: profile), [other])
        XCTAssertEqual(store.acknowledgeConfigurationNotifications([other.token], profileIdentifier: profile), .persisted)
        XCTAssertEqual(store.takeNotifications(profileIdentifier: profile), [])

        let unchanged = try makeManualFixture(id: 80_312, enqueueAttempt: attempt(for: 80_312))
        let unchangedHandle = try accepted(await bridge.enqueue(ingress: unchanged.ingress, profileIdentifier: nil)).handle
        let retained = try await completeApprovedSelection(handle: unchangedHandle, accounts: [account])
        XCTAssertEqual(retained, .persisted)
        let seen = await bridge.acknowledgeResponse(handle: unchangedHandle, configurationKey: first.configurationKey, access: .popup)
        XCTAssertEqual(seen, .persisted)
        let cycle = attempt(for: 80_313)
        XCTAssertEqual(store.takeNotifications(cycleToken: cycle), [first])
        let manual = try makeManualFixture(id: 80_313, enqueueAttempt: attempt(for: 80_313))
        let handle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let completion = try await completeApprovedSelection(handle: handle, accounts: [account], chainID: "0xa")
        XCTAssertEqual(completion, .persisted)
        XCTAssertEqual(store.acknowledgeConfigurationNotifications([first.token], profileIdentifier: nil), .persisted)
        let latest = try XCTUnwrap(removalStore().takeNotifications(includeRetries: false, cycleToken: cycle))
        XCTAssertEqual(latest.map(\.configurationKey), [first.configurationKey])
        XCTAssertNotEqual(latest.first?.token, first.token)
        XCTAssertEqual(store.takeNotifications(cycleToken: cycle), [])
        for _ in 0..<2 {
            XCTAssertEqual(store.acknowledgeConfigurationNotifications(latest.map(\.token), profileIdentifier: nil), .persisted)
        }
        XCTAssertEqual(store.takeNotifications(), [])
        let recovery = try recoveryRequests(store.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(recovery.filter(\.manual).map(\.handle), [handle])
        XCTAssertEqual(recovery.filter { !$0.manual }.map(\.configurationKey), [manual.request.configurationKey])
    }

    func testConfigurationNotificationsFollowDisconnectAndWalletRemoval() async throws {
        let store = removalStore()
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 80_320)
        let key = grant.request.configurationKey
        let before = try XCTUnwrap(store.takeNotifications()?.first)
        let snapshot = try await removalSnapshot()
        let attempt = attempt(for: 80_321)
        for replay in [false, true] {
            guard case .revoked = await bridge.revoke(configurationKey: key, provider: .ethereum, attempt: attempt,
                                                       expected: snapshot.version, profileIdentifier: nil) else {
                return XCTFail("Expected disconnect")
            }
            let batch = try XCTUnwrap(store.takeNotifications())
            if replay {
                XCTAssertTrue(batch.isEmpty)
            } else {
                XCTAssertEqual(batch.map(\.configurationKey), [key])
                XCTAssertNotEqual(batch.first?.token, before.token)
                XCTAssertEqual(store.acknowledgeConfigurationNotifications(batch.map(\.token), profileIdentifier: nil), .persisted)
            }
        }
        _ = try await grantAuthority(account, id: 80_322)
        let restored = try XCTUnwrap(store.takeNotifications()?.first)
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        guard case .available(_, true) = store.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("Revocation reconciliation must publish its notification")
        }
        let revoked = try XCTUnwrap(store.takeNotifications())
        XCTAssertEqual(revoked.map(\.configurationKey), [key])
        XCTAssertNotEqual(revoked.first?.token, restored.token)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        XCTAssertEqual(store.takeNotifications(), [])
    }

    func testConfigurationNotificationsRequireDurableAttemptAndAcknowledgement() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 80_330)
        let failing = removalStore { io in io.replace = { _, _ in throw Failure.injectedWrite } }
        let initial = try Data(contentsOf: defaultProfileURL)
        let cycle = attempt(for: 80_330)
        XCTAssertNil(failing.takeNotifications(cycleToken: cycle))
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), initial)
        let batch = try XCTUnwrap(removalStore().takeNotifications(cycleToken: cycle))
        XCTAssertEqual(batch.count, 1)
        let outstanding = try Data(contentsOf: defaultProfileURL)
        XCTAssertEqual(failing.acknowledgeConfigurationNotifications(batch.map(\.token), profileIdentifier: nil),
                       .retryablePersistenceFailure)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), outstanding)
        XCTAssertEqual(removalStore().takeNotifications(cycleToken: cycle), [])
        XCTAssertEqual(removalStore().takeNotifications(), batch)
        XCTAssertEqual(removalStore().takeNotifications(), batch)
        XCTAssertEqual(removalStore().takeNotifications(), [])
    }

    func testConfigurationOutboxBoundsStorageAndRotatesFailedOriginsBehindUntriedOnes() throws {
        var queue = ExtensionRequestProfile.ConfigurationOutbox()
        let count = ExtensionRequestProfile.maximumOrigins
        let keys = (0...count).map { "https://site-\($0).example" }
        for key in keys { queue.enqueue(key, at: clock.date) }
        let size = ExtensionBridge.maximumRetainedRequests
        let first = queue.take(includeRetries: true, cycleToken: attempt(for: 1))
        XCTAssertEqual(first.map(\.configurationKey), Array(keys[1...size]))
        let second = queue.take(includeRetries: true, cycleToken: attempt(for: 1))
        XCTAssertEqual(second.map(\.configurationKey), Array(keys[(size + 1)...(2 * size)]))
        var longKeys = ExtensionRequestProfile.ConfigurationOutbox()
        for index in 0...count {
            let key = "https://site-\(index).".padding(toLength: 4_096, withPad: "a", startingAt: 0)
            longKeys.enqueue(key, at: clock.date)
        }
        XCTAssertLessThanOrEqual(try ExtensionRequestProfileCodec.encode(longKeys).count,
                                 ExtensionRequestProfile.ConfigurationOutbox.maximumEncodedBytes)
        var distinct = Set<String>()
        while !longKeys.isEmpty {
            let batch = longKeys.take(includeRetries: true, cycleToken: attempt(for: 1))
            guard !batch.isEmpty else { return XCTFail("Untried long keys must be eligible") }
            distinct.formUnion(batch.map(\.configurationKey))
            _ = longKeys.acknowledge(Set(batch.map(\.token)))
        }
        XCTAssertEqual(distinct.count, 256)
    }

    func testDamagedNotificationRowsDoNotBlockAuthorityOrResponses() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 80_335)
        var profile = try storedProfile()
        var outbox = try XCTUnwrap(profile["notifications"] as? [String: Any])
        let valid = try XCTUnwrap((outbox["entries"] as? [[String: Any]])?.first)
        func row(_ key: String, cycles: [String] = []) -> [String: Any] {
            var entry = valid
            entry["configurationKey"] = key
            entry["token"] = UUID().uuidString
            entry["attemptedCycles"] = cycles
            return entry
        }
        var missing = row("https://missing.example")
        missing.removeValue(forKey: "attemptedCycles")
        let nondefaultPort = "https://other.example:8443"
        outbox["entries"] = [
            "malformed", missing,
            row("https://other.example:443"),
            row("http://other.example:80"),
            row("https://malformed.example", cycles: [String(repeating: "F", count: 32)]),
            row("https://duplicate.example", cycles: [attempt(for: 1), attempt(for: 1)]),
            row("https://exhausted.example", cycles: [attempt(for: 1), attempt(for: 2), attempt(for: 3)]),
            valid, valid, row(nondefaultPort, cycles: [attempt(for: 1), attempt(for: 2)])
        ] as [Any]
        profile["notifications"] = outbox
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: defaultProfileURL, options: .atomic)
        let snapshot = try await removalSnapshot()
        XCTAssertEqual(snapshot.ethereumAccount, account)
        let delivery = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(delivery.response["result"] as? [String], [account.normalizedAddress])
        let notifications = try XCTUnwrap(removalStore().takeNotifications(cycleToken: attempt(for: 4)))
        XCTAssertEqual(notifications.map(\.configurationKey), [grant.request.configurationKey, nondefaultPort])
        profile.removeValue(forKey: "notifications")
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: defaultProfileURL, options: .atomic)
        try await assertStoredProfileUnavailableAndUnchanged()
    }

    func testNotificationOverflowRetiresTheOldestAttemptedOriginAfterRotation() {
        var queue = ExtensionRequestProfile.ConfigurationOutbox()
        let keys = (0..<ExtensionRequestProfile.maximumOrigins).map { "https://site-\($0).example" }
        let size = ExtensionBridge.maximumRetainedRequests
        for (index, key) in keys.enumerated() {
            let age: TimeInterval = index == size ? 60 : index == 2 ? 30 : 0
            queue.enqueue(key, at: clock.date.addingTimeInterval(-age))
        }
        XCTAssertEqual(queue.take(includeRetries: true, cycleToken: attempt(for: 1)).map(\.configurationKey), Array(keys.prefix(size)))
        let newest = "https://newest.example"
        queue.enqueue(newest, at: clock.date)
        var remaining = Set<String>()
        while !queue.isEmpty {
            let batch = queue.take(includeRetries: true, cycleToken: attempt(for: 2))
            guard !batch.isEmpty else { return XCTFail("Remaining notifications must be eligible in the next cycle") }
            remaining.formUnion(batch.map(\.configurationKey))
            _ = queue.acknowledge(Set(batch.map(\.token)))
        }
        XCTAssertEqual(remaining, Set(keys + [newest]).subtracting([keys[2]]))
    }
}

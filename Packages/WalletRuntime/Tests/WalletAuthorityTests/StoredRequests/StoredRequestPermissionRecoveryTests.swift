import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestPermissionRecoveryTests: StoredRequestTestCase {
    func testMalformedPermissionsDisconnectWholeProfileAndPermitReconnection() async throws {
        let account = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: account.walletID, coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(account, id: 64_000, chainId: "0xa")
        _ = try await grantAuthority(solana, id: 64_001)
        _ = try await grantAuthority(account, id: 64_002, host: "healthy.example", chainId: "0xa")
        _ = try await grantAuthority(account, id: 64_005, host: "second.example")
        let otherProfile = UUID()
        _ = try await grantAuthority(account, id: 64_003, profileIdentifier: otherProfile)
        let before = try await removalSnapshot()
        let secondBefore = try await removalSnapshot(host: "second.example")
        let healthy = try await removalSnapshot(host: "healthy.example")
        let otherProfileData = try Data(contentsOf: profileURL(otherProfile))
        let originalData = try Data(contentsOf: defaultProfileURL)
        let original = try storedProfile()
        let origins = try XCTUnwrap(original["origins"] as? [String: Any])
        let originalOrigin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
        let originalSequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        var malformedValues: [Any] = ["unreadable permissions", ["unknown": true]]
        for (key, value): (String, Any) in [
            ("ethereumAccount", "invalid account"),
            ("solanaAccount", ["walletID": "incomplete"]),
            ("ethereumChainId", "0X1"),
            ("revisions", ["ethereum": -1, "solana": 0]),
            ("revisions", ["ethereum": originalSequence + 1, "solana": 0]),
        ] {
            var origin = originalOrigin
            origin[key] = value
            malformedValues.append(origin)
        }

        for (index, value) in malformedValues.enumerated() {
            try originalData.write(to: defaultProfileURL, options: .atomic)
            try mutateStoredPermissions {
                $0["https://wallet.example"] = value
                $0["https://second.example"] = ["unknown": true]
            }
            if index % 3 == 1 {
                guard case .available = await bridge.list(profileIdentifier: nil) else {
                    return XCTFail("Request listing must recover incompatible permissions")
                }
            } else if index % 3 == 2 {
                await bridge.performMaintenance(profileIdentifier: nil)
                let maintained = try XCTUnwrap(storedProfile()["origins"] as? [String: Any])
                let origin = try XCTUnwrap(maintained["https://wallet.example"] as? [String: Any])
                XCTAssertNil(origin["ethereumAccount"])
            }
            let recovered = try await removalSnapshot()
            XCTAssertNil(recovered.ethereumAccount)
            XCTAssertNil(recovered.solanaAccount)
            XCTAssertEqual(recovered.ethereumChainId, "0x1")
            XCTAssertEqual(recovered.version.context, before.version.context)
            XCTAssertGreaterThan(recovered.version.revisions.ethereum, originalSequence)
            XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
            let secondRecovered = try await removalSnapshot(host: "second.example")
            XCTAssertNil(secondRecovered.ethereumAccount)
            XCTAssertEqual(secondRecovered.version.context, secondBefore.version.context)
            XCTAssertEqual(secondRecovered.version.revisions, recovered.version.revisions)
            let retained = try await removalSnapshot(host: "healthy.example")
            XCTAssertNil(retained.ethereumAccount)
            XCTAssertEqual(retained.ethereumChainId, "0x1")
            XCTAssertEqual(retained.version.context, healthy.version.context)
            XCTAssertEqual(retained.version.revisions, recovered.version.revisions)
            XCTAssertEqual(try Data(contentsOf: profileURL(otherProfile)), otherProfileData)
            let repeated = try await removalSnapshot()
            XCTAssertEqual(repeated.version, recovered.version)
        }

        _ = try await grantAuthority(account, id: 64_004)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        XCTAssertNil(reconnected.solanaAccount)
    }

    func testDecimalDictionaryRevisionTriggersPermissionRecoveryAfterRestart() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 64_020, chainId: "0xa")
        let before = try await removalSnapshot()
        XCTAssertEqual(before.ethereumAccount, account)
        let encoded = try PropertyListEncoder().encode(Decimal(before.version.revisions.ethereum))
        var decimal = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: encoded, options: [], format: nil
        ) as? [String: Any])
        decimal["unexpected"] = ["ignored": true]
        try mutateStoredPermissions { origins in
            var origin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
            var revisions = try XCTUnwrap(origin["revisions"] as? [String: Any])
            revisions["ethereum"] = decimal
            origin["revisions"] = revisions
            origins["https://wallet.example"] = origin
        }

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .snapshot(let recovered) = await observer.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("Expected malformed revision recovery") }
        XCTAssertNil(recovered.ethereumAccount)
        XCTAssertNil(recovered.solanaAccount)
        XCTAssertEqual(recovered.ethereumChainId, "0x1")
        XCTAssertEqual(recovered.version.context, before.version.context)
        XCTAssertGreaterThan(recovered.version.revisions.ethereum, before.version.revisions.ethereum)
        XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
        let origins = try XCTUnwrap(storedProfile()["origins"] as? [String: Any])
        let origin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
        let revisions = try XCTUnwrap(origin["revisions"] as? [String: Int])
        XCTAssertEqual(revisions["ethereum"], recovered.version.revisions.ethereum)
    }

    func testPermissionRecoveryDiscardsInvalidKeysMissingOriginsAndOversizedMaps() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_060)
        let original = try storedProfile()
        let sequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        let originalOrigins = try XCTUnwrap(original["origins"] as? [String: Any])
        let origin = try XCTUnwrap(originalOrigins["https://wallet.example"])
        var invalidKey = originalOrigins
        invalidKey["not an origin"] = origin
        var excessiveCount = Dictionary(uniqueKeysWithValues: (0...ExtensionRequestProfile.maximumOrigins).map {
            ("https://site-\($0).example", origin)
        })
        excessiveCount["https://wallet.example"] = origin
        var largeOrigins = Dictionary(uniqueKeysWithValues: (0..<400).map { index in
            let component = String(repeating: "%E4%B8%AD", count: 26)
            let key = "file:///tmp/\(index)/" + Array(repeating: component, count: 12).joined(separator: "/")
            XCTAssertTrue(ExtensionRequestProfile.validConfigurationKey(key))
            return (key, origin)
        })
        largeOrigins["https://wallet.example"] = origin
        let largeData = try PropertyListSerialization.data(fromPropertyList: largeOrigins, format: .binary, options: 0)
        XCTAssertGreaterThan(largeData.count, ExtensionRequestProfile.maximumAuthorityBytes)

        for origins in [invalidKey, [:], excessiveCount, largeOrigins] {
            var profile = original
            profile["origins"] = origins
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            XCTAssertLessThan(data.count, ExtensionRequestProfile.maximumProfileBytes)
            try data.write(to: defaultProfileURL, options: .atomic)
            let recovered = try await removalSnapshot()
            XCTAssertNil(recovered.ethereumAccount)
            XCTAssertEqual(recovered.version.revisions.ethereum, sequence + 1)
            XCTAssertEqual(recovered.version.revisions.solana, sequence + 1)
            let persisted = try storedProfile()
            XCTAssertEqual((persisted["origins"] as? [String: Any])?.count, 1)
            XCTAssertEqual(persisted["reclaimedAuthorityRevision"] as? Int, sequence + 1)
            let repeated = try await removalSnapshot()
            XCTAssertEqual(repeated.version, recovered.version)
        }
    }

    func testPermissionResetNotifiesReleasedOriginsAndReferencedSitesWithoutRestoringGrants() async throws {
        let account = authorityTestAccount()
        let store = removalStore()
        let access = NativeRequestContext.ResponseAccess.document(testDocumentIdentity)
        let released = ["wallet.example", "other.example"]
        for (index, host) in released.enumerated() {
            let grant = try await grantAuthority(account, id: 64_062 + index, host: host)
            XCTAssertEqual(store.delivery.releaseResponse(handle: grant.handle, configurationKey: grant.request.configurationKey,
                                                 access: access), .persisted)
        }
        let pending = try makeFixture(id: 64_064, host: "pending.example")
        _ = try accepted(await bridge.enqueue(ingress: pending.ingress, profileIdentifier: nil))
        let old = try XCTUnwrap(store.takeNotifications())
        XCTAssertEqual(old.count, 2)
        XCTAssertEqual(store.acknowledgeConfigurationNotifications(old.map(\.token), profileIdentifier: nil), .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        for malformedRevision in [false, true] {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateStoredPermissions { origins in
                let key = "https://wallet.example"
                var origin = try XCTUnwrap(origins[key] as? [String: Any])
                origins["invalid key"] = origin
                if malformedRevision {
                    origin["revisions"] = ["ethereum": 100, "solana": 0]
                    origins[key] = origin
                } else {
                    origins[key] = "damaged"
                }
            }
            let snapshot = try await removalSnapshot()
            XCTAssertNil(snapshot.ethereumAccount)
            let notices = try XCTUnwrap(removalStore().takeNotifications())
            XCTAssertEqual(Set(notices.map(\.configurationKey)),
                           Set(released.map { "https://\($0)" } + [pending.request.configurationKey]))
            XCTAssertTrue(Set(notices.map(\.token)).isDisjoint(with: old.map(\.token)))
            let origins = try XCTUnwrap(storedProfile()["origins"] as? [String: Any])
            XCTAssertEqual(Array(origins.keys), [pending.request.configurationKey])
        }
    }

    func testPermissionRecoveryRejectsFutureRecordRevisionsAndExhaustedSequence() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_070)
        let original = try storedProfile()
        let sequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        for exhausted in [false, true] {
            var profile = original
            profile["origins"] = "corrupt permissions"
            if exhausted {
                profile["authoritySequence"] = ExtensionRequestProfile.maximumRevision
            } else {
                var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                var authority = try XCTUnwrap(records[0]["authority"] as? [String: Any])
                authority["revisions"] = ["ethereum": sequence + 1, "solana": sequence]
                records[0]["authority"] = authority
                profile["records"] = records
            }
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: defaultProfileURL, options: .atomic)
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testPermissionRecoveryPreservesDisconnectReceiptsAndRejectsDamagedReceipts() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_080)
        _ = try await grantAuthority(authorityTestAccount(), id: 64_081, host: "healthy.example")
        let authority = try await removalSnapshot()
        let attempt = attempt(for: 64_082)
        guard case .revoked = await bridge.revoke(configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: attempt, expected: authority.version, profileIdentifier: nil) else {
            return XCTFail("Expected disconnect receipt")
        }
        let original = try storedProfile()
        let receipts = try XCTUnwrap(original["mutationReceipts"] as? [[String: Any]])
        try mutateStoredPermissions { $0["https://healthy.example"] = "corrupt permissions" }
        let recovered = try await removalSnapshot()
        let healthy = try await removalSnapshot(host: "healthy.example")
        XCTAssertNil(healthy.ethereumAccount)
        let retainedReceipts = try XCTUnwrap(storedProfile()["mutationReceipts"] as? [[String: Any]])
        XCTAssertTrue(NSArray(array: receipts).isEqual(to: retainedReceipts))
        guard case .revoked(let replayed) = await bridge.revoke(configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: attempt, expected: authority.version, profileIdentifier: nil) else {
            return XCTFail("Expected receipt replay after reset")
        }
        XCTAssertNotNil(recovered.version.ethereumNonceEpoch)
        XCTAssertEqual(replayed.version, RequestAuthorityVersion(
            context: recovered.version.context, revisions: recovered.version.revisions
        ))
        XCTAssertNil(replayed.ethereumAccount)

        for malformed: Any in ["corrupt receipts", receipts + receipts] {
            var profile = original
            profile["origins"] = "corrupt permissions"
            profile["mutationReceipts"] = malformed
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: defaultProfileURL, options: .atomic)
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testIncompatiblePermissionContainerDisconnectsAllOriginsWithoutDiscardingRequestHistory() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 64_050)
        _ = try await grantAuthority(account, id: 64_051, host: "second.example")
        let completed = try makeFixture(id: 64_052)
        let completedHandle = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil)).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: immediateResolution(for: completed.request))
        XCTAssertEqual(completion, .persisted)
        let before = try await removalSnapshot()
        let secondBefore = try await removalSnapshot(host: "second.example")
        let original = try storedProfile()
        let originalSequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        let records = try XCTUnwrap(original["records"] as? [[String: Any]])
        let malformedContainers: [Any?] = [nil, "incompatible permissions", ["invalid", "container"]]

        for retainHistory in [true, false] {
            for container in malformedContainers {
                var profile = original
                profile["origins"] = container
                if !retainHistory { profile["records"] = [[String: Any]]() }
                try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                    .write(to: defaultProfileURL, options: .atomic)

                let recovered = try await removalSnapshot()
                let second = try await removalSnapshot(host: "second.example")
                XCTAssertNil(recovered.ethereumAccount)
                XCTAssertNil(second.ethereumAccount)
                XCTAssertEqual(recovered.version.context, before.version.context)
                XCTAssertEqual(second.version.context, secondBefore.version.context)
                XCTAssertGreaterThan(recovered.version.revisions.ethereum, originalSequence)
                XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
                XCTAssertEqual(second.version.revisions, recovered.version.revisions)
                let persisted = try storedProfile()
                XCTAssertEqual(persisted["authoritySequence"] as? Int, recovered.version.revisions.ethereum)
                let persistedRecords = try XCTUnwrap(persisted["records"] as? [[String: Any]])
                if retainHistory {
                    XCTAssertTrue(NSArray(array: records).isEqual(to: persistedRecords))
                    let replay = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil))
                    XCTAssertEqual(replay.handle, completedHandle)
                    XCTAssertFalse(replay.approvalRequired)
                    let delivery = try await deliveredAuthority(completedHandle)
                    XCTAssertEqual(delivery.response["result"] as? String, "0xsigned")
                    XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["address"], "")
                } else {
                    XCTAssertTrue(persistedRecords.isEmpty)
                    XCTAssertEqual((persisted["origins"] as? [String: Any])?.count, 0)
                }
                XCTAssertEqual(persisted["reclaimedAuthorityRevision"] as? Int, recovered.version.revisions.ethereum)
                let unknown = try await removalSnapshot(host: "unknown.example")
                XCTAssertEqual(unknown.version.revisions, recovered.version.revisions)
                let repeated = try await removalSnapshot()
                XCTAssertEqual(repeated.version, recovered.version)
            }
        }
    }

    @MainActor
    func testPermissionRecoveryFencesOutstandingApprovalsWithoutLosingBroadcastOrCompletedResponses() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 64_010)
        let completed = try makeFixture(id: 64_011)
        let completedHandle = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil)).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: immediateResolution(for: completed.request))
        XCTAssertEqual(completion, .persisted)
        let completedResponse = try await deliveredAuthority(completedHandle)
        let pending = try await admittedSigning(account, id: 64_012)
        let claimed = try await admittedSigning(account, id: 64_013)
        let claim = try approvalClaim(await bridge.claim(handle: claimed.handle))
        let permit = try await reviewedExecution(claim)
        let selection = try makeManualFixture(id: 64_014, enqueueAttempt: attempt(for: 64_014))
        let selectionHandle = try accepted(await bridge.enqueue(ingress: selection.ingress, profileIdentifier: nil)).handle
        let selectionClaim = try approvalClaim(await bridge.claim(handle: selectionHandle))
        let selectionPermit = try await reviewedExecution(selectionClaim, accounts: [account])
        let broadcast = try makeTransactionFixture(id: 64_015)
        let broadcastHandle = try accepted(await bridge.enqueue(ingress: broadcast.ingress, profileIdentifier: nil)).handle
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcastHandle))
        let broadcastPermit = try await reviewedExecution(broadcastClaim)
        _ = broadcastPermit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        _ = try await grantAuthority(account, id: 64_016, host: "healthy.example")
        let healthySigning = try makeFixture(id: 64_017, name: "signPersonalMessage", host: "healthy.example")
        let healthyHandle = try accepted(await bridge.enqueue(ingress: healthySigning.ingress, profileIdentifier: nil)).handle
        let recovery = try makeFixture(id: 64_018, host: "healthy.example")
        let recoveryHandle = try accepted(await bridge.enqueue(ingress: recovery.ingress, profileIdentifier: nil)).handle
        let liveBroadcast = try makeTransactionFixture(id: 64_019, host: "healthy.example")
        let liveHandle = try accepted(await bridge.enqueue(ingress: liveBroadcast.ingress, profileIdentifier: nil)).handle
        let liveClaim = try approvalClaim(await bridge.claim(handle: liveHandle))
        let livePermit = try await reviewedExecution(liveClaim, automaticNonce: "0x1")
        let liveCheckpoint = await prepareReviewedBroadcast(livePermit, in: bridge)
        XCTAssertEqual(liveCheckpoint, .persisted)
        let originalRecords = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        let originalCheckpoint = try XCTUnwrap(originalRecords.first { $0["id"] as? Int == broadcast.request.id })
        let originalCompleted = try XCTUnwrap(originalRecords.first { $0["id"] as? Int == completed.request.id })

        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let disconnected = try await removalSnapshot()
        XCTAssertNil(disconnected.ethereumAccount)
        for handle in [pending.handle, claimed.handle, selectionHandle, healthyHandle] {
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        let recoveredRecords = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        let retainedCheckpoint = try XCTUnwrap(recoveredRecords.first { $0["id"] as? Int == broadcast.request.id })
        let retainedCompleted = try XCTUnwrap(recoveredRecords.first { $0["id"] as? Int == completed.request.id })
        XCTAssertTrue(NSDictionary(dictionary: originalCheckpoint).isEqual(to: retainedCheckpoint))
        XCTAssertTrue(NSDictionary(dictionary: originalCompleted).isEqual(to: retainedCompleted))
        let liveLock = AuthorityFileLock(fileURL: operationLockURL(liveHandle))
        XCTAssertFalse(try liveLock.tryAcquireExisting())
        let liveCompletion = await completeReviewedExecution(livePermit, in: bridge)
        XCTAssertEqual(liveCompletion, .persisted)
        let liveResponse = try await deliveredAuthority(liveHandle)
        XCTAssertEqual(liveResponse.response as NSDictionary, livePermit.response.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(liveResponse.response["approvalCommitted"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(liveHandle).path))
        let recoveryCompletion = await bridge.completeImmediate(handle: recoveryHandle, resolution: immediateResolution(for: recovery.request))
        XCTAssertEqual(recoveryCompletion, .persisted)
        let recoveredAddress = try await deliveredAuthority(recoveryHandle)
        XCTAssertEqual(recoveredAddress.response["result"] as? String, "0xsigned")

        _ = await completeReviewedExecution(selectionPermit, in: bridge)
        _ = await completeReviewedExecution(permit, in: bridge)
        let stillDisconnected = try await removalSnapshot()
        XCTAssertNil(stillDisconnected.ethereumAccount)
        let completedReplay = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil))
        XCTAssertEqual(completedReplay.handle, completedHandle)
        XCTAssertFalse(completedReplay.approvalRequired)
        let retainedResponse = try await deliveredAuthority(completedHandle)
        XCTAssertTrue(NSDictionary(dictionary: completedResponse.response).isEqual(to: retainedResponse.response))
        let retainedGrant = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(retainedGrant.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual((retainedGrant.state["ethereum"] as? [String: String])?["address"], "")

        broadcastPermit.releaseLease()
        let deliveredBroadcast = try await deliveredAuthority(broadcastHandle)
        XCTAssertEqual((deliveredBroadcast.response["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual(deliveredBroadcast.response["approvalCommitted"] as? Bool, true)
        let broadcastReplay = try accepted(await bridge.enqueue(ingress: broadcast.ingress, profileIdentifier: nil))
        XCTAssertEqual(broadcastReplay.handle, broadcastHandle)
        XCTAssertFalse(broadcastReplay.approvalRequired)
    }

    func testPermissionRecoveryDoesNotPublishSnapshotWhenStorageIsUnavailable() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_020)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let corruptedData = try Data(contentsOf: defaultProfileURL)
        let writes = LockedTestValue(0)
        let unreadable = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in
            writes.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
                io.readSnapshot = { _, _ in .unavailable }
            })
        guard case .unavailable = await unreadable.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("Read failures must not fabricate disconnected authority") }
        XCTAssertEqual(writes.value, 0)
        let unwritable = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in
            writes.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
            })
        for _ in 0..<2 {
            guard case .unavailable = await unwritable.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Recovery must persist before returning disconnected authority") }
        }
        XCTAssertGreaterThan(writes.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), corruptedData)
        let recovered = try await removalSnapshot()
        XCTAssertNil(recovered.ethereumAccount)
    }

    func testPermissionRecoveryRequiresSynchronizationAfterAmbiguousPublication() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_030)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let corruptedData = try Data(contentsOf: defaultProfileURL)
        let synchronizations = LockedTestValue(0)
        for synchronizationSucceeds in [false, true] {
            try corruptedData.write(to: defaultProfileURL, options: .atomic)
            let observer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                try baseIO.replace(data, url)
                throw Failure.injectedWrite
            }
                    io.synchronizePublishedFile = { _ in
                synchronizations.withValue { $0 += 1 }
                if !synchronizationSucceeds { throw Failure.injectedWrite }
            }
            })
            let result = await observer.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil)
            if synchronizationSucceeds {
                guard case .snapshot(let recovered) = result else {
                    return XCTFail("Durable read-back should accept a published recovery")
                }
                XCTAssertNil(recovered.ethereumAccount)
            } else {
                guard case .unavailable = result else {
                    return XCTFail("An unsynchronized recovery must remain unavailable")
                }
            }
        }
        XCTAssertEqual(synchronizations.value, 2)
    }

    func testPermissionRecoveryDoesNotMaskUnsupportedEnvelopeOrDamagedRequestHistory() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_040)
        let pending = try await admittedSigning(authorityTestAccount(), id: 64_041)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let original = try storedProfile()
        var invalidProfiles = [[String: Any]]()
        for (key, value): (String, Any) in [
            ("schemaVersion", Int.max),
            ("workflowVersion", Int.max),
            ("profileIdentifier", UUID().uuidString),
            ("authorityEpoch", "not-an-epoch"),
            ("reclaimedAuthorityRevision", -1),
            ("reclaimedAuthorityRevision", Int.max),
        ] {
            var profile = original
            profile[key] = value
            invalidProfiles.append(profile)
        }
        var missingRevision = original
        missingRevision.removeValue(forKey: "reclaimedAuthorityRevision")
        invalidProfiles.append(missingRevision)
        var invalidRecord = original
        var records = try XCTUnwrap(invalidRecord["records"] as? [[String: Any]])
        records[0]["requestFingerprint"] = "invalid transaction history"
        invalidRecord["records"] = records
        invalidProfiles.append(invalidRecord)
        var invalidPending = original
        var pendingRecords = try XCTUnwrap(original["records"] as? [[String: Any]])
        let pendingIndex = try XCTUnwrap(pendingRecords.firstIndex { $0["id"] as? Int == pending.handle.id })
        pendingRecords[pendingIndex]["requestFingerprint"] = Data(repeating: 0, count: 32)
        invalidPending["records"] = pendingRecords
        invalidProfiles.append(invalidPending)

        for profile in invalidProfiles {
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            try data.write(to: defaultProfileURL, options: .atomic)
            guard case .unavailable = await bridge.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Permission recovery cannot discard an invalid envelope or request history") }
            guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
                return XCTFail("Maintenance cannot repair an invalid envelope or request history")
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), data)
        }
    }
}

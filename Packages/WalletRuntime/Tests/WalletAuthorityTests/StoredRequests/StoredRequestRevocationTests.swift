import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestRevocationTests: StoredRequestTestCase {
    func testWalletSourceMutationSerializesPreparationAndWritesWithoutRevocation() throws {
        let store = removalStore()
        let competing = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            crossProcessLockTimeoutNanoseconds: 0, crossProcessLockPollNanoseconds: 0
        ))
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        var source = ["original"]
        let competingPreparations = LockedTestValue(0)
        let events = LockedTestValue([String]())
        let result = try store.perform(preparing: {
            events.withValue { $0.append("prepare") }
            XCTAssertFalse(try competingLock.tryAcquire())
            XCTAssertThrowsError(try competing.perform(preparing: {
                competingPreparations.withValue { $0 += 1 }
                return PreparedWalletSourceMutation(payload: source + ["competing"], authorityRemovals: [])
            }, beforeCommit: {}, commit: { source = $0 }))
            XCTAssertEqual(competingPreparations.value, 0)
            return PreparedWalletSourceMutation(payload: source + ["added"], authorityRemovals: [.accounts([])])
        }, beforeCommit: {
            events.withValue { $0.append("invalidate") }
            XCTAssertFalse(try competingLock.tryAcquire())
            XCTAssertEqual(source, ["original"])
        }, commit: { prepared in
            events.withValue { $0.append("commit") }
            XCTAssertFalse(try competingLock.tryAcquire())
            source = prepared
            return source.count
        })
        XCTAssertEqual(result, 2)
        XCTAssertEqual(events.value, ["prepare", "invalidate", "commit"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("profiles-v10").path))
        try competing.perform(preparing: {
            competingPreparations.withValue { $0 += 1 }
            XCTAssertEqual(source, ["original", "added"])
            return PreparedWalletSourceMutation(payload: source + ["competing"], authorityRemovals: [])
        }, beforeCommit: {}, commit: { source = $0 })
        XCTAssertEqual(competingPreparations.value, 1)
        XCTAssertEqual(source, ["original", "added", "competing"])
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testWalletSourcePreparationFailureReleasesLockWithoutRevokingAuthority() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_980)
        let before = try await removalSnapshot()
        let store = removalStore()
        XCTAssertThrowsError(try store.perform(preparing: { () throws -> PreparedWalletSourceMutation<Void> in
            throw Failure.expectedValue
        }, beforeCommit: {
            XCTFail("Rejected preparation must not invalidate the source")
        }, commit: { _ in
            XCTFail("Rejected preparation must not write the source")
        }))
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        XCTAssertEqual(after.version, before.version)
        let result = try store.perform(
            preparing: { PreparedWalletSourceMutation(payload: 42, authorityRemovals: []) },
            beforeCommit: {},
            commit: { $0 }
        )
        XCTAssertEqual(result, 42)
    }

    func testWalletSourceInvalidationFailurePreservesAuthorityAndSource() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_979)
        let before = try await removalSnapshot()
        let store = removalStore()
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let sourceWrites = LockedTestValue(0)
        XCTAssertThrowsError(try store.perform(preparing: {
            PreparedWalletSourceMutation(payload: (), authorityRemovals: [.accounts([account])])
        }, beforeCommit: {
            XCTAssertFalse(try competingLock.tryAcquire())
            throw Failure.injectedWrite
        }, commit: { _ in sourceWrites.withValue { $0 += 1 } }))
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        XCTAssertEqual(after.version, before.version)
        XCTAssertEqual(sourceWrites.value, 0)
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testWalletSourceTransactionRevokesMultipleScopesBeforeWritingSource() async throws {
        let ethereum = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: "another-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(ethereum, id: 62_981)
        _ = try await grantAuthority(solana, id: 62_982)
        let store = removalStore()
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let sourceWrites = LockedTestValue(0)
        try store.perform(preparing: {
            XCTAssertFalse(try competingLock.tryAcquire())
            return PreparedWalletSourceMutation(
                payload: (),
                authorityRemovals: [.accounts([ethereum]), .wallet(id: solana.walletID)]
            )
        }, beforeCommit: {
            XCTAssertFalse(try competingLock.tryAcquire())
        }, commit: { _ in
            XCTAssertFalse(try competingLock.tryAcquire())
            sourceWrites.withValue { $0 += 1 }
        })
        let after = try await removalSnapshot()
        XCTAssertEqual(sourceWrites.value, 1)
        XCTAssertNil(after.ethereumAccount)
        XCTAssertNil(after.solanaAccount)
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testScopedRevocationFailurePreventsSourceWriteAndReleasesTransactionLock() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_983)
        let store = removalStore(configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let preparations = LockedTestValue(0)
        let writes = LockedTestValue(0)
        XCTAssertThrowsError(try store.perform(preparing: {
            preparations.withValue { $0 += 1 }
            return PreparedWalletSourceMutation(payload: (), authorityRemovals: [.accounts([account])])
        }, beforeCommit: {}, commit: { _ in
            writes.withValue { $0 += 1 }
        }))
        XCTAssertEqual(preparations.value, 1)
        XCTAssertEqual(writes.value, 0, "SECURITY-MUTATION[revocation.before-source-write]")
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        let result = try removalStore().perform(
            preparing: { PreparedWalletSourceMutation(payload: 42, authorityRemovals: []) },
            beforeCommit: {},
            commit: { $0 }
        )
        XCTAssertEqual(result, 42)
    }

    func testAccountRemovalMatchesExactIdentityAcrossProfilesAndWalletRemovalClearsRemainingGrants() async throws {
        let account = authorityTestAccount()
        let otherWallet = WalletAccountDescriptor(walletID: "other-wallet", coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: account.derivationPath)
        let otherPath = WalletAccountDescriptor(walletID: account.walletID, coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: "m/44'/60'/0'/0/1")
        let solana = WalletAccountDescriptor(walletID: account.walletID, coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let secondProfile = UUID()
        let otherWalletProfile = UUID()
        let otherPathProfile = UUID()
        let original = try await grantAuthority(account, id: 63_000, chainId: "0xa")
        _ = try await grantAuthority(solana, id: 63_001)
        _ = try await grantAuthority(account, id: 63_002, profileIdentifier: secondProfile, host: "second.example")
        _ = try await grantAuthority(otherWallet, id: 63_003, profileIdentifier: otherWalletProfile)
        _ = try await grantAuthority(otherPath, id: 63_004, profileIdentifier: otherPathProfile)
        let before = try await removalSnapshot()
        let store = removalStore()
        let sourceMutations = LockedTestValue(0)
        try store.withRevokedWalletAuthority(matching: .accounts([account])) {
            sourceMutations.withValue { $0 += 1 }
            let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
            XCTAssertFalse(try competingLock.tryAcquire())
            competingLock.release()
        }
        XCTAssertEqual(sourceMutations.value, 1)
        let after = try await removalSnapshot()
        XCTAssertNil(after.ethereumAccount)
        XCTAssertEqual(after.solanaAccount, solana)
        XCTAssertEqual(after.ethereumChainId, "0xa")
        XCTAssertEqual(after.version.context, before.version.context)
        XCTAssertGreaterThan(after.version.revisions.ethereum, before.version.revisions.ethereum)
        XCTAssertEqual(after.version.revisions.solana, before.version.revisions.solana)
        let second = try await removalSnapshot(profileIdentifier: secondProfile, host: "second.example")
        let unrelated = try await removalSnapshot(profileIdentifier: otherWalletProfile)
        let alternate = try await removalSnapshot(profileIdentifier: otherPathProfile)
        XCTAssertNil(second.ethereumAccount)
        XCTAssertEqual(unrelated.ethereumAccount, otherWallet)
        XCTAssertEqual(alternate.ethereumAccount, otherPath)
        let replay = try await deliveredAuthority(original.handle)
        XCTAssertEqual(replay.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual((replay.state["ethereum"] as? [String: String])?["address"], "")

        try store.withRevokedWalletAuthority(matching: .accounts([account])) {}
        let repeated = try await removalSnapshot()
        XCTAssertEqual(repeated.version, after.version)
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        let removedWallet = try await removalSnapshot()
        let removedPath = try await removalSnapshot(profileIdentifier: otherPathProfile)
        let retainedWallet = try await removalSnapshot(profileIdentifier: otherWalletProfile)
        XCTAssertNil(removedWallet.solanaAccount)
        XCTAssertNil(removedPath.ethereumAccount)
        XCTAssertEqual(retainedWallet.version, unrelated.version)
        XCTAssertEqual(retainedWallet.ethereumAccount, otherWallet)
    }

    @MainActor
    func testWalletRemovalFencesSigningAndUncommittedSelectionsButKeepsBroadcastAndCompletedResults() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 63_010)
        let pending = try await admittedSigning(account, id: 63_011)
        let claimed = try await admittedSigning(account, id: 63_012)
        let claim = try approvalClaim(await bridge.claim(handle: claimed.handle))
        let permit = try await reviewedExecution(claim)
        let broadcast = try await admittedBroadcast(account, id: 63_013)
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let broadcastPermit = try await reviewedExecution(broadcastClaim)
        let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let selection = try makeFixture(id: 63_014, name: "requestAccounts", host: "selection.example")
        let selectionHandle = try accepted(await bridge.enqueue(ingress: selection.ingress, profileIdentifier: nil)).handle
        let selectionClaim = try approvalClaim(await bridge.claim(handle: selectionHandle))
        let selectionPermit = try await reviewedExecution(selectionClaim, accounts: [account])
        let native = try makeFixture(id: 63_015, name: "requestAccounts", host: "native.example")
        let nativeHandle = try accepted(await bridge.enqueue(ingress: native.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: nativeHandle)
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: nativeHandle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        let manual = try makeManualFixture(id: 63_016, enqueueAttempt: attempt(for: 63_016),
            host: "manual.example", configurationKey: "https://manual.example")
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let solanaTemplate = try makeFixture(id: 63_017, host: "solana.example")
        var solanaRaw = solanaTemplate.ingress.canonicalPayload.json
        solanaRaw["name"] = "connect"
        solanaRaw["provider"] = "solana"
        solanaRaw["body"] = ["publicKey": "", "object": [:]]
        let solana = try authorityFixture(solanaRaw)
        let solanaHandle = try accepted(await bridge.enqueue(ingress: solana.ingress, profileIdentifier: nil)).handle

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        for handle in [pending.handle, claimed.handle, selectionHandle, nativeHandle, manualHandle, solanaHandle] {
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        _ = await completeReviewedExecution(selectionPermit, in: bridge)
        _ = await completeReviewedExecution(permit, in: bridge)
        let selectionState = try await removalSnapshot(host: "selection.example")
        XCTAssertNil(selectionState.ethereumAccount)
        let broadcastCompletion = await completeReviewedExecution(broadcastPermit, in: bridge)
        XCTAssertEqual(broadcastCompletion, .persisted)
        let broadcastDelivery = try await deliveredAuthority(broadcast.handle)
        XCTAssertEqual(broadcastDelivery.response["approvalCommitted"] as? Bool, true)
        let completedGrant = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(completedGrant.response["kind"] as? String, "result")
    }

    func testWalletRemovalPreservesWarmConnectionsForUnrelatedEthereumAndSolanaGrants() async throws {
        let removedAccount = authorityTestAccount()
        let ethereum = WalletAccountDescriptor(walletID: "retained-ethereum-wallet", coin: .ethereum,
            normalizedAddress: "0x0000000000000000000000000000000000000043", derivationPath: "m/44'/60'/0'/0/0")
        let solana = WalletAccountDescriptor(walletID: "retained-solana-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(removedAccount, id: 63_060, host: "removed.example")
        _ = try await grantAuthority(ethereum, id: 63_061)
        _ = try await grantAuthority(solana, id: 63_062)
        let before = try await removalSnapshot()
        let ethereumRequest = try makeFixture(id: 63_063, name: "requestAccounts")
        let ethereumHandle = try accepted(await bridge.enqueue(ingress: ethereumRequest.ingress, profileIdentifier: nil)).handle
        let solanaTemplate = try makeFixture(id: 63_064)
        var solanaRaw = solanaTemplate.ingress.canonicalPayload.json
        solanaRaw["name"] = "connect"
        solanaRaw["provider"] = "solana"
        solanaRaw["body"] = ["publicKey": solana.normalizedAddress, "object": [:]]
        let solanaRequest = try authorityFixture(solanaRaw)
        let solanaHandle = try accepted(await bridge.enqueue(ingress: solanaRequest.ingress, profileIdentifier: nil)).handle

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: removedAccount.walletID)) {}
        for (handle, account) in [(ethereumHandle, ethereum), (solanaHandle, solana)] {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("An unrelated warm connection must remain available")
            }
            XCTAssertEqual(snapshot.phase, .queued)
            XCTAssertEqual(snapshot.request?.authorizedAccount, account)
            let current = await bridge.authorityIsCurrent(handle: handle)
            XCTAssertTrue(current)
        }
        let after = try await removalSnapshot()
        XCTAssertEqual(after.version, before.version)
        XCTAssertEqual(after.ethereumAccount, ethereum)
        XCTAssertEqual(after.solanaAccount, solana)
    }

    func testWalletRemovalRequiresReconnectEvenWhenTheIdenticalDescriptorReturns() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_020)
        let before = try Data(contentsOf: defaultProfileURL)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        let removed = try await removalSnapshot()
        let signing = try makeFixture(id: 63_021, name: "signPersonalMessage")
        guard case .unauthorized = await bridge.enqueue(ingress: signing.ingress, profileIdentifier: nil) else {
            return XCTFail("Returning the same wallet must not restore its old grant")
        }
        _ = try await grantAuthority(account, id: 63_022)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        XCTAssertGreaterThan(reconnected.version.revisions.ethereum, removed.version.revisions.ethereum)
    }

    @MainActor
    func testRemovalBeforeBroadcastCheckpointPreventsSubmission() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_070)
        let signing = try await admittedBroadcast(account, id: 63_071)
        let claim = try approvalClaim(await bridge.claim(handle: signing.handle))
        let permit = try await reviewedExecution(claim)
        defer { permit.releaseLease() }
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {}
        let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(checkpoint, .ownershipLost)
        let delivered = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((delivered.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testLostRevocationHistoryResetsGrantsLazilyWithoutDiscardingJournal() async throws {
        let account = authorityTestAccount()
        for (index, corrupt) in [false, true].enumerated() {
            let baseID = 63_100 + index * 10
            let dormantID = UUID()
            let connected = try await grantAuthority(account, id: baseID)
            _ = try await grantAuthority(account, id: baseID + 1, profileIdentifier: dormantID)
            let pending = try await admittedSigning(account, id: baseID + 2)
            let broadcast = try await admittedBroadcast(account, id: baseID + 3)
            let claim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
            let permit = try await reviewedExecution(claim)
            defer { permit.releaseLease() }
            let recovery = permit.recoveryResponse
            let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
            XCTAssertEqual(checkpoint, .persisted)
            let originalReply = try await deliveredAuthority(connected.handle)
            let before = try await removalSnapshot()
            let dormantData = try Data(contentsOf: profileURL(dormantID))
            let oldEpoch = try storedRevocationLedger().cursor.epoch
            if corrupt {
                try Data("damaged ledger".utf8).write(to: revocationLedgerURL)
            } else {
                try FileManager.default.removeItem(at: revocationLedgerURL)
            }

            let reset = try await removalSnapshot()
            XCTAssertNil(reset.ethereumAccount)
            XCTAssertEqual(reset.version.context, before.version.context)
            XCTAssertGreaterThan(reset.version.revisions.ethereum, before.version.revisions.ethereum)
            XCTAssertNotEqual(try storedRevocationLedger().cursor.epoch, oldEpoch)
            XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantData)
            let pendingReply = try await deliveredAuthority(pending.handle)
            XCTAssertEqual((pendingReply.response["error"] as? [String: Any])?["code"] as? Int, 4100)
            let completedReply = try await deliveredAuthority(connected.handle)
            XCTAssertTrue(NSDictionary(dictionary: originalReply.response).isEqual(to: completedReply.response))
            let completion = await completeReviewedExecution(permit, in: bridge)
            XCTAssertEqual(completion, .persisted)
            let broadcastReply = try await deliveredAuthority(broadcast.handle)
            XCTAssertTrue(NSDictionary(dictionary: recovery.json(messages: .testingEnglish)).isEqual(to: broadcastReply.response))
            let dormant = try await removalSnapshot(profileIdentifier: dormantID)
            XCTAssertNil(dormant.ethereumAccount)
        }
    }

    @MainActor
    func testRevocationCapacityRolloverDisconnectsProfilesAndRetiresReviewsWithoutDiscardingJournal() async throws {
        let account = authorityTestAccount()
        let dormantID = UUID()
        let connected = try await grantAuthority(account, id: 63_160)
        _ = try await grantAuthority(account, id: 63_161, profileIdentifier: dormantID)
        let signing = try await admittedSigning(account, id: 63_162)
        let signingClaim = try approvalClaim(await bridge.claim(handle: signing.handle))
        let signingApproval = try reviewedApproval(signingClaim)
        XCTAssertTrue(signingClaim.adoptForExecution())
        defer { signingClaim.releaseUnapproved() }

        let connection = try makeConnectionFixture(id: 63_163, provider: .ethereum, host: "new.example")
        let connectionHandle = try accepted(await bridge.enqueue(ingress: connection.ingress, profileIdentifier: nil)).handle
        let connectionClaim = try approvalClaim(await bridge.claim(handle: connectionHandle))
        let connectionApproval = try reviewedApproval(connectionClaim, accounts: [account])
        XCTAssertTrue(connectionClaim.adoptForExecution())
        defer { connectionClaim.releaseUnapproved() }

        let manual = try makeManualFixture(id: 63_164, enqueueAttempt: attempt(for: 63_164))
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let manualClaim = try approvalClaim(await bridge.claim(handle: manualHandle))
        let manualApproval = try reviewedApproval(manualClaim, accounts: [account])
        XCTAssertTrue(manualClaim.adoptForExecution())
        defer { manualClaim.releaseUnapproved() }

        let broadcast = try await admittedBroadcast(account, id: 63_165)
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let execution = try await reviewedExecution(broadcastClaim)
        defer { execution.releaseLease() }
        let checkpoint = await prepareReviewedBroadcast(execution, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let originalReply = try await deliveredAuthority(connected.handle)
        let before = try await removalSnapshot()
        let activeBytes = try Data(contentsOf: defaultProfileURL)
        let dormantBytes = try Data(contentsOf: profileURL(dormantID))
        let oldEpoch = try storedRevocationLedger().epoch
        var full = WalletAuthorityRevocationLedger(epoch: oldEpoch)
        try full.record((0..<WalletAuthorityRevocationLedger.maximumEntries).map { .wallet(id: "history-\($0)") })
        try full.encoded().write(to: revocationLedgerURL)

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "newly-removed-wallet")) {}
        let replacement = try storedRevocationLedger()
        XCTAssertNotEqual(replacement.epoch, oldEpoch)
        XCTAssertEqual(replacement.sequence, 1)
        XCTAssertEqual(replacement.walletRemovals, [.init(walletID: replacement.walletIdentity("newly-removed-wallet"), sequence: 1)])
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), activeBytes)
        XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantBytes)

        let reset = try await removalSnapshot()
        XCTAssertNil(reset.ethereumAccount)
        XCTAssertEqual(reset.ethereumChainId, before.ethereumChainId)
        XCTAssertEqual(reset.version.context, before.version.context)
        XCTAssertGreaterThan(reset.version.revisions.ethereum, before.version.revisions.ethereum)
        for (claim, approval) in [(signingClaim, signingApproval), (connectionClaim, connectionApproval), (manualClaim, manualApproval)] {
            guard case .ownershipLost = removalStore().execution.authorize(claim: claim, approval: approval) else {
                return XCTFail("Pre-rollover reviews must not authorize execution")
            }
            let reply = try await deliveredAuthority(claim.handle)
            XCTAssertEqual((reply.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        let completed = try await deliveredAuthority(connected.handle)
        XCTAssertTrue(NSDictionary(dictionary: completed.response).isEqual(to: originalReply.response))
        let completion = await completeReviewedExecution(execution, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let recovered = try await deliveredAuthority(broadcast.handle)
        XCTAssertTrue(NSDictionary(dictionary: recovered.response).isEqual(to: execution.recoveryResponse.json(messages: .testingEnglish)))
        guard case .responded = await bridge.claim(handle: broadcast.handle) else {
            return XCTFail("Committed broadcasts must not receive another execution claim")
        }
        XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantBytes)
        let dormant = try await removalSnapshot(profileIdentifier: dormantID)
        XCTAssertNil(dormant.ethereumAccount)
    }

    @MainActor
    func testOversizedLedgerLeavesPermissionsAndCommittedBroadcastJournalUntouched() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_170)
        let broadcast = try await admittedBroadcast(account, id: 63_171)
        let claim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        let checkpoint = await prepareReviewedBroadcast(execution, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let profileBytes = try Data(contentsOf: defaultProfileURL)
        let ledgerBytes = Data(repeating: 0, count: WalletAuthorityRevocationLedger.maximumEncodedBytes + 1)
        try ledgerBytes.write(to: revocationLedgerURL)
        for _ in 0..<2 {
            guard case .unavailable = removalStore().configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Oversized history must remain unavailable") }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), profileBytes)
            XCTAssertEqual(try Data(contentsOf: revocationLedgerURL), ledgerBytes)
        }
    }

    func testUnreadableOrUnsafeRevocationHistoryBlocksSourceWithoutOverwritingIt() throws {
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "old-wallet")) {}
        let original = try Data(contentsOf: revocationLedgerURL)
        let sourceWrites = LockedTestValue(0)
        let unreadable = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.readSnapshot = { _, _ in .unavailable }
            }
        ))
        XCTAssertThrowsError(try unreadable.withRevokedWalletAuthority(matching: .wallet(id: "new-wallet")) {
            sourceWrites.withValue { $0 += 1 }
        })
        XCTAssertEqual(try Data(contentsOf: revocationLedgerURL), original)

        let target = rootURL.appendingPathComponent("preserved-ledger")
        try FileManager.default.moveItem(at: revocationLedgerURL, to: target)
        try FileManager.default.createSymbolicLink(at: revocationLedgerURL, withDestinationURL: target)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "new-wallet")) {
            sourceWrites.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceWrites.value, 0)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: revocationLedgerURL.path), target.path)
    }

    func testFutureRevocationCursorBlocksOnlyItsProfileAndDoesNotPreventRemoval() async throws {
        let account = authorityTestAccount()
        let other = WalletAccountDescriptor(walletID: "retained-wallet", coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: account.derivationPath)
        let otherProfile = UUID()
        _ = try await grantAuthority(account, id: 63_130)
        _ = try await grantAuthority(other, id: 63_131, profileIdentifier: otherProfile)
        let before = try await removalSnapshot(profileIdentifier: otherProfile)
        let ledger = try storedRevocationLedger()
        var damaged = try storedProfile()
        var cursor = try XCTUnwrap(damaged["revocationCursor"] as? [String: Any])
        cursor["sequence"] = ledger.sequence + 10
        damaged["revocationCursor"] = cursor
        let damagedData = try PropertyListSerialization.data(fromPropertyList: damaged, format: .binary, options: 0)
        try damagedData.write(to: defaultProfileURL)
        let removed = LockedTestValue(false)
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) { removed.value = true }
        XCTAssertTrue(removed.value)
        guard case .unavailable = await bridge.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("A future cursor must never be rewound") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), damagedData)
        XCTAssertEqual(try storedRevocationLedger().cursor.epoch, ledger.cursor.epoch)
        let retained = try await removalSnapshot(profileIdentifier: otherProfile)
        XCTAssertEqual(retained.version, before.version)
        XCTAssertEqual(retained.ethereumAccount, other)
    }

    func testFailedSourceMutationRevokesAgainAfterFreshConsent() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_140)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {
            throw Failure.injectedWrite
        })
        let removed = try await removalSnapshot()
        XCTAssertNil(removed.ethereumAccount)
        _ = try await grantAuthority(account, id: 63_141)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {}
        let removedAgain = try await removalSnapshot()
        XCTAssertNil(removedAgain.ethereumAccount)
        XCTAssertGreaterThan(removedAgain.version.revisions.ethereum, reconnected.version.revisions.ethereum)
    }

    func testWalletRemovalDoesNotReadOrPrepareProfileDirectories() throws {
        let callbackLedgerURL = revocationLedgerURL
        let sourceMutations = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.replace = { data, url in
                XCTAssertEqual(url, callbackLedgerURL)
                try baseIO.replace(data, url)
            }
                io.readSnapshot = { url, maximumBytes in
                XCTAssertEqual(url, callbackLedgerURL)
                return baseIO.readSnapshot(url, maximumBytes)
            }
            }
        ))
        let result = try store.withRevokedWalletAuthority(matching: .wallet(id: "wallet")) {
            sourceMutations.withValue { $0 += 1 }
            return 42
        }
        XCTAssertEqual(result, 42)
        for name in ["profiles-v10", "operation-locks-v10"] {
            let url = rootURL.appendingPathComponent(name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try Data([1]).write(to: url)
        }
        try store.withRevokedWalletAuthority(matching: .wallet(id: "wallet")) {
            sourceMutations.withValue { $0 += 1 }
        }
        XCTAssertEqual(sourceMutations.value, 2)
        for name in ["profiles-v10", "operation-locks-v10"] {
            XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent(name)), Data([1]))
        }
    }

    func testWalletRemovalDefersCorruptAndUnsafeProfilesUntilTheyAreAccessed() async throws {
        let callbackLedgerURL = revocationLedgerURL
        let account = authorityTestAccount()
        let dormantID = UUID()
        _ = try await grantAuthority(account, id: 63_030, profileIdentifier: dormantID)
        let dormantURL = profileURL(dormantID)
        let original = try Data(contentsOf: dormantURL)
        let before = try await removalSnapshot(profileIdentifier: dormantID)
        try Data([1]).write(to: dormantURL)
        let unsafeURL = profileURL(UUID())
        try FileManager.default.createSymbolicLink(at: unsafeURL, withDestinationURL: dormantURL)
        let sourceMutations = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
                guard url == callbackLedgerURL else { return .unavailable }
                return baseIO.readSnapshot(url, maximumBytes)
            }
            }
        ))
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        XCTAssertEqual(sourceMutations.value, 1)
        XCTAssertEqual(try Data(contentsOf: dormantURL), Data([1]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: unsafeURL.path), dormantURL.path)
        try original.write(to: dormantURL, options: .atomic)
        let after = try await removalSnapshot(profileIdentifier: dormantID)
        XCTAssertNil(after.ethereumAccount)
        XCTAssertEqual(after.version.context, before.version.context)
        XCTAssertGreaterThan(after.version.revisions.ethereum, before.version.revisions.ethereum)
    }

    func testLedgerFailureBlocksSourceAndProfileCatchUpFailureCannotSkipRevocation() async throws {
        let callbackLedgerURL = revocationLedgerURL
        let callbackProfileURL = defaultProfileURL
        let account = authorityTestAccount()
        let secondProfile = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        _ = try await grantAuthority(account, id: 63_040)
        _ = try await grantAuthority(account, id: 63_041, profileIdentifier: secondProfile)
        let originalDefault = try Data(contentsOf: defaultProfileURL)
        let originalSecond = try Data(contentsOf: profileURL(secondProfile))
        let sourceMutations = LockedTestValue(0)
        let failingStore = removalStore(configureIO: { io in
                io.replace = { _, url in
            XCTAssertEqual(url, callbackLedgerURL)
            throw Failure.injectedWrite
        }
            })
        XCTAssertThrowsError(try failingStore.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {
            sourceMutations.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceMutations.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        XCTAssertEqual(try Data(contentsOf: profileURL(secondProfile)), originalSecond)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        XCTAssertEqual(sourceMutations.value, 1)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        XCTAssertEqual(try Data(contentsOf: profileURL(secondProfile)), originalSecond)

        let unavailable = removalStore(configureIO: { io in
                io.replace = { _, url in
            XCTAssertEqual(url, callbackProfileURL)
            throw Failure.injectedWrite
        }
            })
        guard case .unavailable = unavailable.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil) else {
            return XCTFail("Failed catch-up must not expose authority")
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        let retried = try await removalSnapshot(profileIdentifier: secondProfile)
        let fullyRemoved = try await removalSnapshot()
        let repeated = try await removalSnapshot()
        XCTAssertNil(retried.ethereumAccount)
        XCTAssertNil(fullyRemoved.ethereumAccount)
        XCTAssertEqual(repeated.version, fullyRemoved.version)
    }

    func testWalletRemovalConfirmsLedgerDurabilityAndKeepsRevocationWhenSourceFails() async throws {
        _ = try authorityVersion("https://empty.example")
        let sourceMutations = LockedTestValue(0)
        let failingStore = removalStore(configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
            try baseIO.replace(data, url)
            throw Failure.injectedWrite
        }
                io.synchronizePublishedFile = { _ in throw Failure.injectedWrite }
            })
        XCTAssertThrowsError(try failingStore.withRevokedWalletAuthority(matching: .wallet(id: "absent-wallet")) {
            sourceMutations.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceMutations.value, 0)
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_050)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {
            sourceMutations.withValue { $0 += 1 }
            throw Failure.injectedWrite
        })
        let removed = try await removalSnapshot()
        XCTAssertNil(removed.ethereumAccount)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        let retried = try await removalSnapshot()
        XCTAssertEqual(sourceMutations.value, 2)
        XCTAssertEqual(retried.version, removed.version)
    }
}

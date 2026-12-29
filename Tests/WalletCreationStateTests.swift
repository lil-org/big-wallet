import Foundation
import WalletDomain
import XCTest
@testable import Big_Wallet
@testable import WalletAuthority

@MainActor
final class WalletCreationStateTests: XCTestCase {
    private final class Store: WalletCreationStore {
        let wallet = WalletSnapshot(id: "created", isMnemonic: true, accounts: [])
        var creationGate: TestGate<Void>?
        var authorizationGate: TestGate<Void>?
        var grant: WalletAuthenticationGrant?
        var fail = false
        var canExport = true
        var creations = 0
        var authorizations = 0

        func createWallet(access: WalletAccessSession) async throws -> WalletSnapshot {
            creations += 1
            await creationGate?.wait()
            if fail { throw WalletsManager.Error.keychainAccessFailure }
            return wallet
        }

        func takeInitialBackupAuthorization(wallet: WalletSnapshot) async -> WalletAuthenticationGrant? {
            XCTAssertEqual(wallet, self.wallet)
            authorizations += 1
            await authorizationGate?.wait()
            return grant
        }

        func canExport(_ wallet: WalletSnapshot) -> Bool { canExport && wallet == self.wallet }
    }

    func testDismissedBackupWaitsForSaveAndDiscardsTheOneTimeGrant() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let store = Store()
        let challenge = fixture.credentials.makeWalletAccessChallenge()
        let grant = try XCTUnwrap(fixture.credentials.verify(password: "password", challenge: challenge))
        store.grant = grant
        let gate = TestGate<Void>()
        store.creationGate = gate
        defer { gate.resolve(()) }
        let state = WalletCreationState()
        let id = try XCTUnwrap(state.beginConfirmation())
        var events = [String]()
        state.confirm(id, store: store, access: fixture.access) { event in
            switch event {
            case .saved(let wallet):
                XCTAssertEqual(wallet, store.wallet)
                events.append("saved")
            case .finished: events.append("finished")
            default: XCTFail("A dismissed backup cannot reopen or report a failure")
            }
        }
        await expectEventually { store.creations == 1 }
        state.backupEnded(id)
        XCTAssertTrue(state.isConfirmed)
        XCTAssertNil(state.beginConfirmation())
        gate.resolve(())
        await expectEventually { !state.isActive }
        XCTAssertEqual(events, ["saved", "finished"])
        XCTAssertEqual(store.authorizations, 1)
        XCTAssertNil(fixture.credentials.accessSession(authorization: grant))
    }

    func testCancelledSaveBlocksAnotherCreationUntilItReturns() async throws {
        let access = try unlockedWalletAccessForTesting()
        let store = Store()
        let gate = TestGate<Void>()
        store.creationGate = gate
        defer { gate.resolve(()) }
        let state = WalletCreationState()
        let id = try XCTUnwrap(state.beginConfirmation())
        var completions = 0
        state.confirm(id, store: store, access: access) { event in
            guard case .finished = event else { return XCTFail("Cancelled creation delivered a result") }
            completions += 1
        }
        await expectEventually { store.creations == 1 }
        state.backupEnded(id)
        state.cancel()
        state.cancel()
        XCTAssertTrue(state.isActive)
        XCTAssertNil(state.beginConfirmation())
        XCTAssertEqual(completions, 0)

        gate.resolve(())
        await expectEventually { !state.isActive }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(store.authorizations, 0)
        XCTAssertNotNil(state.beginConfirmation())
    }

    func testRetryRejectsOldConfirmationAndKeepsControlsBusyUntilBackupEnds() async throws {
        let access = try unlockedWalletAccessForTesting()
        let store = Store()
        let state = WalletCreationState()
        let first = try XCTUnwrap(state.beginConfirmation())
        store.fail = true
        var failed = false
        state.confirm(first, store: store, access: access) { event in
            guard case .failed = event else { return XCTFail("Expected a creation failure") }
            failed = true
        }
        await expectEventually { failed }
        store.fail = false
        let retry = try XCTUnwrap(state.beginConfirmation())
        state.confirm(first, store: store, access: access) { _ in XCTFail("Stale confirmation") }
        var finished = 0
        state.confirm(retry, store: store, access: access) { event in
            if case .finished = event { finished += 1 }
        }
        await expectEventually { state.phase == .revealing }
        XCTAssertEqual(store.creations, 2)
        XCTAssertEqual(store.authorizations, 1)
        state.backupEnded(first)
        XCTAssertNil(state.beginConfirmation())
        state.backupEnded(retry)
        state.backupEnded(retry)
        XCTAssertEqual(finished, 1)
        XCTAssertFalse(state.isActive)
    }

    func testLockDuringAuthorizationPreventsRevealAfterUnlock() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let gate = TestGate<Void>()
        let store = Store()
        store.authorizationGate = gate
        defer { gate.resolve(()) }
        let state = WalletCreationState()
        let id = try XCTUnwrap(state.beginConfirmation())
        state.confirm(id, store: store, access: fixture.access) { event in
            if case .reveal = event { XCTFail("A new session must not inherit the previous backup") }
        }
        await expectEventually { store.authorizations == 1 }
        fixture.access.lock(reason: .background)
        try fixture.unlock()
        gate.resolve(())
        await expectEventually { !state.isActive }
    }
}

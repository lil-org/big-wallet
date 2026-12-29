import Foundation
import XCTest
@testable import WalletAuthority
@testable import Big_Wallet

@MainActor
final class CustomNetworkRecoveryStateTests: XCTestCase {
    func testOnlyCurrentConfirmationCanResetTheInspectedArchive() async throws {
        let access = try unlockedWalletAccessForTesting()
        let session = try access.requireCurrentAccess()
        let state = CustomNetworkRecoveryState()
        var inspections = 0
        var resets = [Data]()
        var confirmations = [UUID]()
        var results = [CustomNetworkRecoveryState.Outcome?]()
        func start() {
            state.start(access: access, prepare: { captured in
                XCTAssertTrue(captured === session)
                inspections += 1
                return CustomNetworkRecovery(archive: Data([UInt8(inspections)]))
            }, recover: { recovery, captured in
                XCTAssertTrue(captured === session)
                resets.append(recovery.archive)
            }, canPresent: { true }) {
                switch $0 {
                case .confirm(let id): confirmations.append(id)
                case .finished(let result): results.append(result)
                }
            }
        }
        start()
        start()
        await expectEventually { confirmations.count == 1 }
        let old = try XCTUnwrap(state.confirmationID)
        state.cancel()
        start()
        await expectEventually { confirmations.count == 2 }
        let current = try XCTUnwrap(state.confirmationID)
        state.respond(true, id: old)
        XCTAssertEqual(state.confirmationID, current)
        let dismissal = TestGate<Void>()
        defer { dismissal.resolve(()) }
        let dismissing = expectation(description: "Dismissal started")
        state.respond(true, id: current) {
            dismissing.fulfill()
            await dismissal.wait()
        }
        await fulfillment(of: [dismissing], timeout: 2)
        state.respond(false, id: current)
        XCTAssertNil(state.confirmationID)
        XCTAssertTrue(resets.isEmpty)
        dismissal.resolve(())
        await expectEventually { !state.isActive }

        XCTAssertEqual(inspections, 2)
        XCTAssertEqual(resets, [Data([2])])
        XCTAssertEqual(results, [.reset])
    }

    func testChangedSessionDiscardsConfirmedResetWithoutFeedback() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let state = CustomNetworkRecoveryState()
        var finished = false
        state.start(access: fixture.access, prepare: { _ in .init(archive: Data()) },
                    recover: { _, _ in XCTFail("The original session ended") }, canPresent: { true }) { event in
            if case .finished(let outcome) = event {
                XCTAssertNil(outcome)
                finished = true
            }
        }
        await expectEventually { state.confirmationID != nil }
        let id = try XCTUnwrap(state.confirmationID)
        fixture.access.lock(reason: .background)
        try fixture.unlock()
        state.respond(true, id: id)
        await expectEventually { finished }
        XCTAssertFalse(state.isActive)
    }

    func testCancelledResetCannotFinishANewerInspection() async throws {
        let access = try unlockedWalletAccessForTesting()
        let state = CustomNetworkRecoveryState()
        let release = TestGate<Void>()
        defer { release.resolve(()); state.cancel() }
        var resetting = false
        var returned = false
        state.start(access: access, prepare: { _ in .init(archive: Data()) }, recover: { _, _ in
            resetting = true
            await release.wait()
            XCTAssertTrue(Task.isCancelled)
            returned = true
            throw CustomNetworkRecoveryError.changed
        }, canPresent: { true }) { event in
            if case .finished = event { XCTFail("Cancelled reset reported a result") }
        }
        await expectEventually { state.confirmationID != nil }
        state.respond(true, id: try XCTUnwrap(state.confirmationID))
        await expectEventually { resetting }
        state.cancel()

        state.start(access: access, prepare: { _ in .init(archive: Data()) },
                    recover: { _, _ in XCTFail("Unexpected reset") }, canPresent: { true }) { _ in }
        await expectEventually { state.confirmationID != nil }
        let current = try XCTUnwrap(state.confirmationID)
        release.resolve(())
        await expectEventually { returned }
        XCTAssertEqual(state.confirmationID, current)
        state.respond(false, id: current)
        await expectEventually { !state.isActive }
    }
}

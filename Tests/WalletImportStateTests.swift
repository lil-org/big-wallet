import XCTest
import WalletAuthority
import WalletDomain
@testable import Big_Wallet

@MainActor
final class WalletImportStateTests: XCTestCase {
    func testLateValidationOfTheSameTextCannotSubmitAnEarlierReturnAction() async {
        let started = expectation(description: "First validation started")
        let ended = expectation(description: "First validation ended")
        let gate = TestGate<Void>()
        defer { gate.resolve(()) }
        let store = WalletImportFixture()
        let state = WalletImportState(store: store, readInput: { "draft" }, validateAccess: { true },
            requireAccess: { throw CancellationError() }, onEvent: { _ in })
        store.validate = { _ in
            started.fulfill()
            await gate.wait()
            XCTAssertTrue(Task.isCancelled)
            ended.fulfill()
            return .requiresPassword
        }
        state.validate { XCTFail("A superseded validation cannot submit") }
        await fulfillment(of: [started], timeout: 2)
        store.validate = { _ in .valid }
        state.validate()
        await expectEventually { state.canSubmit }

        gate.resolve(())
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(state.validation, .valid)
        XCTAssertTrue(state.canSubmit)
    }

    func testOnlyTheCurrentPasswordPromptCanStartOneImport() async throws {
        let session = try WalletAccessTestFixture().makeSession()
        let wallet = WalletSnapshot(id: "imported", isMnemonic: true, accounts: [])
        var imported = [String]()
        let store = WalletImportFixture()
        let state = WalletImportState(store: store, readInput: { "encrypted draft" }, validateAccess: { true },
            requireAccess: { session }, onEvent: { event in
                if case .imported(let result) = event { imported.append(result.id) }
            })
        store.validate = { _ in .requiresPassword }
        state.validate()
        await expectEventually { state.canSubmit }
        var prompt: WalletImportState.PasswordReply?
        var attempts = 0
        store.importWallet = { input, password, access in
            attempts += 1
            XCTAssertEqual(input, "encrypted draft")
            XCTAssertEqual(password, "")
            XCTAssertTrue(access === session)
            return wallet
        }
        state.submit { prompt = $0 }
        let first = try XCTUnwrap(prompt)
        first(nil)
        XCTAssertTrue(state.canSubmit)

        state.submit { prompt = $0 }
        let second = try XCTUnwrap(prompt)
        first("stale")
        XCTAssertEqual(state.phase, .prompting)
        second("")
        second("duplicate")
        await expectEventually { state.phase == .completed }
        XCTAssertFalse(state.canSubmit)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(imported, [wallet.id])
    }

    func testRetriesDistinguishLoadFailureAndImportLimitWithoutRevalidatingInput() async throws {
        let session = try WalletAccessTestFixture().makeSession()
        var credentialChecks = 0
        var failures = [String]()
        let store = WalletImportFixture()
        let state = WalletImportState(store: store, readInput: { "draft" }, validateAccess: { true }, requireAccess: {
            credentialChecks += 1
            return session
        }, onEvent: { event in
            if case .failed(let message) = event { failures.append(message) }
        })
        state.validate()
        await expectEventually { state.canSubmit }
        store.importWallet = { _, _, _ in throw WalletImportError.limitExceeded }
        store.prepareStore = { false }
        state.submit { _ in XCTFail("Unexpected password prompt") }
        await expectEventually { state.phase == .failed }
        XCTAssertEqual(failures, [Strings.failedToLoad])
        XCTAssertEqual(credentialChecks, 0)
        XCTAssertTrue(state.canSubmit)

        store.prepareStore = { true }
        state.submit { _ in XCTFail("Unexpected password prompt") }
        await expectEventually { state.phase == .failed }
        XCTAssertEqual(failures, [Strings.failedToLoad, Strings.walletImportLimitExceeded])
        XCTAssertEqual(credentialChecks, 1)
        XCTAssertTrue(state.canSubmit)
    }
}

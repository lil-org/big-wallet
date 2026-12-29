import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority
@testable import Big_Wallet

@MainActor
final class WalletRemovalStateTests: XCTestCase {
    private func account(_ index: Int) -> WalletAccount {
        WalletAccount(address: String(format: "0x%040d", index), coin: .ethereum, derivation: .default,
                      derivationPath: "m/44'/60'/0'/0/\(index)", publicKey: "", extendedPublicKey: "")
    }

    func testRemovingOneOfSeveralAccountsDoesNotDeleteTheWallet() {
        let wallet = WalletSnapshot(id: "multi", isMnemonic: true, accounts: [account(1), account(2)])
        guard case .perform(.removeAccount(let source, let selected)) =
                WalletRemovalState().begin(wallet: wallet, account: account(2)) else {
            return XCTFail("Expected an account edit")
        }
        XCTAssertEqual(source.id, wallet.id)
        XCTAssertEqual(selected, account(2))
    }

    func testDeletionPreservesTheConfirmedScopeAndAuthenticatesOnlyOnce() async throws {
        let state = WalletRemovalState()
        let credentials = WalletAccessTestFixture().credentials
        let first = account(1)
        let mnemonic = WalletSnapshot(id: "mnemonic", isMnemonic: true, accounts: [first])
        let privateKey = WalletSnapshot(id: "single", isMnemonic: false, accounts: [first])
        let examples: [(WalletSnapshot, WalletAccount?, WalletAccount?)] = [
            (mnemonic, first, first), (mnemonic, nil, nil), (privateKey, first, nil),
        ]
        for (wallet, selected, expected) in examples {
            guard case .confirm(let warning) = state.begin(wallet: wallet, account: selected) else {
                return XCTFail("Expected a deletion warning")
            }
            XCTAssertEqual(warning.title, expected == nil ? Strings.removedWalletsCantBeRecovered : Strings.removingTheLastAccount)
            XCTAssertEqual(warning.message, expected == nil ? nil : Strings.removedWalletsCantBeRecovered)

            var challenges = 0
            var edits = [WalletRemovalState.Edit]()
            for _ in 0..<2 {
                state.confirm(warning, credentials: credentials, validate: { true }, authenticate: { challenge in
                    challenges += 1
                    return try? credentials.verify(password: "password", challenge: challenge)
                }, perform: { edits.append($0) })
            }
            await expectEventually { !edits.isEmpty }
            XCTAssertEqual(challenges, 1)
            XCTAssertEqual(edits.count, 1)
            guard case .deleteWallet(let source, let lastAccount) = try XCTUnwrap(edits.first) else {
                return XCTFail("Expected wallet deletion")
            }
            XCTAssertEqual(source.id, wallet.id)
            XCTAssertEqual(lastAccount, expected)
        }
    }

    func testDismissedAndReplacedConfirmationsCannotStartAuthentication() async {
        let state = WalletRemovalState()
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [account(1)])
        let credentials = WalletAccessTestFixture().credentials
        guard case .confirm(let dismissed) = state.begin(wallet: wallet) else { return XCTFail() }
        state.dismiss(dismissed)
        guard case .confirm(let replaced) = state.begin(wallet: wallet),
              case .confirm(let current) = state.begin(wallet: wallet) else { return XCTFail() }
        state.dismiss(replaced)
        var started = false
        for stale in [dismissed, replaced] {
            state.confirm(stale, credentials: credentials, validate: { true }, authenticate: { _ in
                XCTFail("Stale confirmation requested authentication")
                return nil
            }, perform: { _ in XCTFail() })
        }
        state.confirm(current, credentials: credentials, validate: { true }, authenticate: { _ in
            started = true
            return nil
        }, perform: { _ in XCTFail() })
        await expectEventually { started }
    }

    func testLateAuthenticationCannotDeleteOrCancelTheReplacement() async {
        let state = WalletRemovalState()
        let credentials = WalletAccessTestFixture().credentials
        let first = WalletSnapshot(id: "first", isMnemonic: true, accounts: [account(1)])
        let second = WalletSnapshot(id: "second", isMnemonic: true, accounts: [account(2)])
        let release = TestGate<Void>()
        let replacement = TestGate<Void>()
        defer { release.resolve(()); replacement.resolve(()) }
        var pending = false
        var replacementPending = false
        var returned = false
        guard case .confirm(let firstPrompt) = state.begin(wallet: first) else { return XCTFail() }
        state.confirm(firstPrompt, credentials: credentials, validate: { true }, authenticate: { challenge in
            let grant = try? credentials.verify(password: "password", challenge: challenge)
            XCTAssertNotNil(grant)
            pending = true
            await release.wait()
            returned = true
            return grant
        }, perform: { _ in XCTFail("Cancelled deletion was performed") })
        await expectEventually { pending }
        guard case .confirm(let next) = state.begin(wallet: second) else { return XCTFail() }
        var deleted: String?
        state.confirm(next, credentials: credentials, validate: { true }, authenticate: { challenge in
            replacementPending = true
            await replacement.wait()
            return try? credentials.verify(password: "password", challenge: challenge)
        }, perform: { edit in
            guard case .deleteWallet(let wallet, _) = edit else { return XCTFail() }
            deleted = wallet.id
        })
        await expectEventually { replacementPending }
        release.resolve(())
        await expectEventually { returned }
        XCTAssertNil(deleted)
        replacement.resolve(())
        await expectEventually { deleted == second.id }
    }

    func testChangedSourceNeedsAnotherReviewForBothScopes() {
        for scope in [WalletRemovalState.Scope.account, .wallet] {
            XCTAssertEqual(scope.failureMessage(for: WalletsManager.Error.lastAccountChanged), Strings.reviewChanged)
            XCTAssertEqual(scope.failureMessage(for: WalletsManager.Error.accountSourceChanged), Strings.reviewChanged)
            XCTAssertEqual(scope.failureMessage(for: WalletsManager.Error.keychainAccessFailure),
                           scope == .wallet ? Strings.failedToRemoveWallet : Strings.somethingWentWrong)
        }
    }
}

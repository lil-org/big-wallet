import Foundation
import Security
import WalletDomain
import XCTest
@testable import WalletAuthority

final class WalletMutationCommitTests: XCTestCase {
    private enum Mutation: CaseIterable, Sendable { case insert, edit, delete }

    func testCancellationAtCommitLeavesWalletStorageAndInventoryUnchanged() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let hd = try XCTUnwrap(WalletHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic, passphrase: ""))
        defer { hd.invalidate() }
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: Vectors.ownedMnemonicWalletJSON))
        key.replaceAccounts(try XCTUnwrap(hd.ethereumPreviewAccounts(accountRange: 0..<2)))
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "original")]
        reader.walletData = ["original": try XCTUnwrap(key.exportJSON())]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let keychain = Keychain(copyMatching: reader.copyMatching,
            add: { _, _ in XCTFail("Cancelled insertion reached Keychain"); return errSecParam },
            update: { _, _ in XCTFail("Cancelled edit reached Keychain"); return errSecParam },
            delete: { _ in XCTFail("Cancelled deletion reached Keychain"); return errSecParam })

        let ledgerURL = directory.appendingPathComponent("wallet-authority-revocations.state")
        let events = LockedTestValue([String]())
        let io = approvalStoreIO(directoryBoundary: directory) { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                guard url == ledgerURL else { return }
                events.withValue { $0.append("revoked") }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory,
                                              dependencies: storeDependenciesForTesting(fileIO: io))
        let repository = WalletRepository(keychain: keychain, walletSourceMutator: store)
        guard case .loaded(let initial) = await repository.load().result else { return XCTFail("Expected wallet inventory") }
        let wallet = try XCTUnwrap(initial.wallets.first)
        let retained = try XCTUnwrap(wallet.accounts.first)
        let removed = try XCTUnwrap(wallet.accounts.last)
        let (creation, _) = try await repository.prepareNewWallet(input: nil, inputPassword: nil)
        let deletion = try await repository.prepareDeletion(wallet: wallet)

        for mutation in Mutation.allCases {
            events.value = []
            let invalidate: @Sendable () -> Void = {
                events.withValue { $0.append("invalidated") }
                if mutation == .insert { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let attempt = Task {
                switch mutation {
                case .insert:
                    _ = try await repository.saveNewWallet(creation, willMutateSource: invalidate)
                case .edit:
                    _ = try await repository.update(wallet: wallet, removeAccounts: [removed], willMutateSource: invalidate)
                case .delete:
                    _ = try await repository.delete(deletion, willMutateSource: invalidate)
                }
            }
            do {
                try await attempt.value
                XCTFail("Expected cancellation of \(mutation)")
            } catch is CancellationError {}
            XCTAssertEqual(events.value, mutation == .insert ? ["invalidated"] : ["invalidated", "revoked"], "\(mutation)")
            if mutation != .insert {
                let ledger = try XCTUnwrap(WalletAuthorityRevocationLedger.decode(Data(contentsOf: ledgerURL)))
                let removals = ledger.removals(after: ledger.sequence - 1)
                XCTAssertTrue(removals.matches(.init(walletID: wallet.id, account: removed)))
                XCTAssertEqual(removals.matches(.init(walletID: wallet.id, account: retained)), mutation == .delete)
            }
            let state = repository.validity.snapshot
            XCTAssertEqual(state.inventoryRevision, initial.revision, "\(mutation)")
            XCTAssertEqual(state.inventory.wallets, initial.wallets, "\(mutation)")
            XCTAssertTrue(state.inventory.hasCurrentVersions, "\(mutation)")
            XCTAssertNil(repository.validity.takePendingMutation(), "\(mutation)")
        }
    }
}

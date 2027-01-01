import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority
@testable import Big_Wallet
#if os(macOS)
import WalletFlows
@testable import WalletNetworking
#else
import UIKit
#endif

extension AccountNames {
    static let unnamed = AccountNames(wallet: { _ in nil }, account: { _, _ in nil })
}

@MainActor
final class WalletImportFixture: WalletImportStore {
    var validate: @MainActor (String) async -> WalletsManager.InputValidationResult = { _ in .valid }
    var prepareStore: @MainActor () async -> Bool = { true }
    var importWallet: @MainActor (String, String?, WalletAccessSession) async throws -> WalletSnapshot = { _, _, _ in
        XCTFail("Unexpected wallet import")
        throw CancellationError()
    }

    func validateWalletInput(_ input: String) async -> WalletsManager.InputValidationResult { await validate(input) }
    func prepareForImport() async -> Bool { await prepareStore() }
    func addWallet(input: String, inputPassword: String?, access: WalletAccessSession) async throws -> WalletSnapshot {
        try await importWallet(input, inputPassword, access)
    }
}

@MainActor
final class WalletListFixture {
    var authenticate: AccountsListViewController.Authentication
#if os(macOS)
    var openExplorer: (URL) -> Void = { _ in XCTFail("Unexpected explorer launch") }
#else
    var sceneActivationState: (UIWindowScene) -> UIScene.ActivationState = { $0.activationState }
#endif

    init(authenticate: @escaping AccountsListViewController.Authentication) {
        self.authenticate = authenticate
    }

    var prepareRecovery: @MainActor (WalletAccessSession) async throws -> CustomNetworkRecovery? = { _ in
        XCTFail("Unexpected network inspection")
        return nil
    }
    var recover: @MainActor (CustomNetworkRecovery, WalletAccessSession) async throws -> Void = { _, _ in
        XCTFail("Unexpected network reset")
    }
}

extension WalletListServices {
    static func testing(wallets: WalletsManager = WalletsManager(keychain: Keychain(copyMatching: KeychainCopyMatchingStub().copyMatching)),
                        names: AccountNames = .unnamed, fixture: WalletListFixture? = nil,
                        rename: @escaping @MainActor (WalletSnapshot, WalletAccount?, String, WalletAccessSession) async throws -> Void = { _, _, _, _ in
                            XCTFail("Unexpected rename")
                        }) -> Self {
        Self(wallets: wallets, names: names, rename: rename,
             prepareRecovery: { access in
                 guard let fixture else { XCTFail("Unexpected network inspection"); return nil }
                 return try await fixture.prepareRecovery(access)
             },
             recover: { token, access in
                 guard let fixture else { XCTFail("Unexpected network reset"); return }
                 try await fixture.recover(token, access)
             })
    }
}

#if os(macOS)
extension ApproveTransactionViewController.Services {
    static func testing(operations: TransactionApprovalOperations = ApprovalOperationsStub().operations,
                        prices: PriceService = PriceService(fetchPrices: { nil }),
                        getBalance: @escaping @Sendable (EthereumNetwork, String) async throws -> BigUInt? = { _, _ in nil }) -> Self {
        Self(operations: operations, getBalance: getBalance, prices: prices)
    }
}

extension Agent.ApprovalServices {
    static func testing(list: WalletListServices = .testing()) -> Self {
        Self(wallets: list.wallets, names: list.names, networks: Networks(resolver: AuthorityTestNetworks.resolver),
             transactions: .testing(), messages: RuntimeResources.messages)
    }
}

extension Agent {
    static func testing(approvalInbox: ApprovalInbox<ActiveApproval>, credentialDependencies: StartupCredentialCoordinator.Dependencies,
                        makeApprovalCoordinator: @escaping @MainActor (RequestHandle, NativeDeliveryNonce) -> NativeApprovalCoordinator = { _, _ in
                            preconditionFailure("Unexpected approval route")
                        }) -> Agent {
        let list = WalletListServices.testing()
        return Agent(approvalInbox: approvalInbox, credentialDependencies: credentialDependencies, walletList: list,
                     approvalServices: .testing(list: list), makeApprovalCoordinator: makeApprovalCoordinator)
    }
}
#endif

import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

@MainActor
final class PopupNetworkPaginationTests: XCTestCase {
    func testLongSavedNetworkNamesKeepEthereumConnectionReviewAvailable() throws {
        let records = (1...3).map { index in
            EthereumNetworkFromDapp(
                chainId: String.hex(1_000_000 + index, withPrefix: true),
                rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
                nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"),
                chainName: String(repeating: "x", count: 180_000)
            )
        }
        for record in records {
            XCTAssertLessThan(try JSONEncoder().encode(record).count, WireProtocol.maximumPayloadBytes)
        }
        let saved = CustomNetworkSnapshot(records: records).orderedEntries.map(\.resolvedNetwork.network)
        XCTAssertEqual(saved.count, 3)
        let mainnet = network(1, name: "Ethereum")
        let presenter = presenter()
        let response = try render(presenter,
            review: review(selected: mainnet, networks: [mainnet] + saved, custom: saved))
        XCTAssertEqual(response["state"] as? String, "review")
        XCTAssertEqual(response["actions"] as? [String], ["approve", "reject"])
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])
        let options = try XCTUnwrap(rendered["networks"] as? [[String: Any]])
        XCTAssertEqual(options.count, 4)
        XCTAssertEqual(options.first?["chainId"] as? String, "0x1")
        XCTAssertEqual(options.first?["isSelected"] as? Bool, true)
        for option in options.dropFirst() {
            XCTAssertEqual((option["name"] as? String)?.unicodeScalars.count, 256)
        }
        XCTAssertEqual(records.first?.chainName.count, 180_000)
    }

    func testEveryNetworkRemainsReachableAcrossBoundedPages() throws {
        let name = "A" + String(repeating: "\u{0301}", count: 300_000)
        let networks = (1...4_097).map { network($0, name: name) }
        let selected = try XCTUnwrap(networks.last)
        let presenter = presenter()
        let review = review(selected: selected, networks: networks + [networks[0]], custom: networks)
        var chainIDs = [String]()
        for page in 0..<65 {
            let response = try render(presenter, review: review, networkPage: page)
            let rendered = try XCTUnwrap(response["review"] as? [String: Any])
            let options = try XCTUnwrap(rendered["networks"] as? [[String: Any]])
            XCTAssertEqual(rendered["networkPage"] as? Int, page)
            XCTAssertEqual(rendered["networkPageCount"] as? Int, 65)
            XCTAssertEqual(options.count, page == 64 ? 1 : 64)
            for option in options {
                XCTAssertEqual((option["name"] as? String)?.unicodeScalars.count, 256)
                XCTAssertEqual(option["isCustom"] as? Bool, true)
                chainIDs.append(try XCTUnwrap(option["chainId"] as? String))
            }
        }
        XCTAssertEqual(chainIDs, [selected.chainIdHexString] + networks.dropLast().map(\.chainIdHexString))
        XCTAssertEqual(Set(chainIDs).count, networks.count)
    }

    func testNetworkAndAccountPagesAreIndependentAndClampToCurrentCatalog() throws {
        let networks = (1...130).map { network($0, name: "Network \($0)") }
        let presenter = presenter()
        let review = review(selected: nil, accountCount: 33, networks: networks, custom: networks)
        let response = try render(presenter, review: review, accountPage: 1, networkPage: 2)
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])
        XCTAssertEqual(rendered["accountPage"] as? Int, 1)
        XCTAssertEqual(rendered["accountPageCount"] as? Int, 2)
        XCTAssertEqual((rendered["accounts"] as? [Any])?.count, 1)
        XCTAssertEqual(rendered["networkPage"] as? Int, 2)
        XCTAssertEqual(rendered["networkPageCount"] as? Int, 3)
        XCTAssertEqual((rendered["networks"] as? [[String: Any]])?.map { $0["chainId"] as? String }, ["0x81", "0x82"])

        let clamped = try render(presenter, review: review, networkPage: 9_007_199_254_740_990)
        XCTAssertEqual((clamped["review"] as? [String: Any])?["networkPage"] as? Int, 2)
        let empty = try render(presenter, review: self.review(selected: nil, accountCount: 33))
        let emptyReview = try XCTUnwrap(empty["review"] as? [String: Any])
        XCTAssertEqual(emptyReview["networkPage"] as? Int, 0)
        XCTAssertEqual(emptyReview["networkPageCount"] as? Int, 1)
        XCTAssertEqual((emptyReview["networks"] as? [Any])?.count, 0)
    }

    func testEscapedControlAndMultibyteNamesStayWithinResponseBudget() throws {
        let names = [String(repeating: "\n\r\t\"\\", count: 100_000),
                     String(repeating: "🦊", count: 100_000)]
        let networks = (1...64).map { network($0, name: names[$0 % names.count]) }
        let response = try render(presenter(), review: review(selected: nil, networks: networks, custom: networks))
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])
        let options = try XCTUnwrap(rendered["networks"] as? [[String: Any]])
        XCTAssertEqual(options.count, 64)
        for option in options {
            let name = try XCTUnwrap(option["name"] as? String)
            XCTAssertLessThanOrEqual(name.unicodeScalars.count, 256)
            XCTAssertLessThanOrEqual(name.utf8.count, 1_024)
            XCTAssertFalse(name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        }
    }

    func testCatalogRevisionTracksOffPageChangesIndependentlyOfSelectionAndPaging() throws {
        let networks = (1...130).map { network($0, name: "Network \($0)") }
        let presenter = presenter()
        let review = review(selected: nil, networks: networks, custom: networks)
        let first = try selectionReview(render(presenter, review: review))
        let revision = try XCTUnwrap(first["networkCatalogRevision"] as? String)
        XCTAssertEqual(UUID(uuidString: revision)?.uuidString.lowercased(), revision)

        let nextPage = try selectionReview(render(presenter, review: review, networkPage: 1))
        XCTAssertEqual(nextPage["networkCatalogRevision"] as? String, revision)
        let differentSelection = try selectionReview(render(presenter,
            review: self.review(selected: networks.last, networks: networks, custom: networks)))
        XCTAssertEqual(differentSelection["networkCatalogRevision"] as? String, revision)

        var refreshedNetworks = networks
        refreshedNetworks.removeLast()
        let retained = try selectionReview(render(presenter, review: review))
        XCTAssertEqual(retained["networkCatalogRevision"] as? String, revision)
        XCTAssertEqual(retained["networks"] as? NSArray, first["networks"] as? NSArray)

        let removed = try selectionReview(render(presenter,
            review: self.review(selected: nil, networks: refreshedNetworks, custom: networks)))
        let removedRevision = try XCTUnwrap(removed["networkCatalogRevision"] as? String)
        XCTAssertNotEqual(removedRevision, revision)
        XCTAssertEqual(removed["networkPageCount"] as? Int, first["networkPageCount"] as? Int)
        XCTAssertEqual(removed["networks"] as? NSArray, first["networks"] as? NSArray)

        let changedCustomFlags = try selectionReview(render(presenter,
            review: self.review(selected: nil, networks: refreshedNetworks)))
        XCTAssertNotEqual(changedCustomFlags["networkCatalogRevision"] as? String, removedRevision)
    }

    private func selectionReview(_ response: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(response["review"] as? [String: Any])
    }

    private func network(_ chainID: Int, name: String) -> EthereumNetwork {
        EthereumNetwork(chainId: chainID, name: name, symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!), isTestnet: false,
            mightShowPrice: false, explorer: nil)
    }

    private func presenter() -> PopupApprovalStatePresenter {
        PopupApprovalStatePresenter(environment: .init(
            price: { _ in nil },
            accountName: { _, _ in "Account" }, icon: { _ in nil },
            transactionValue: { _, _, _ in nil }, transactionFeeLines: { _, _, _ in [] },
            transactionDataInterpretation: { _ in nil }, solanaClusterDescription: { _, _ in "" },
            approvalSubjectTitle: { _ in "" }, transactionNotice: { _ in .init(title: "", message: "") },
            popupStrings: [:], layoutDirection: .ltr
        ), messages: .testingEnglish)
    }

    private func review(selected: EthereumNetwork?, accountCount: Int = 1,
                        networks: [EthereumNetwork] = [], custom: [EthereumNetwork] = []) -> PopupReviewSnapshot {
        let accounts = (0..<accountCount).map { index in
            SpecificWalletAccount(walletId: "wallet", account: WalletAccount(
                address: "0x" + String(format: "%040x", index), coin: .ethereum,
                derivation: .custom, derivationPath: "m/44'/60'/0'/0/\(index)", publicKey: "", extendedPublicKey: ""
            ))
        }
        return PopupReviewSnapshot(
            reviewToken: UUID(),
            content: .selectAccount(action: .init(coinType: .ethereum, selectedAccounts: [],
                initiallyConnectedProviders: [], network: selected),
                draft: .init(selectedAccounts: [], network: selected)),
            reviewCatalog: WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: accounts),
            feedback: nil,
            networkCatalog: .init(networks: networks, customNetworkIDs: Set(custom.map(\.chainId)))
        )
    }

    private func render(_ presenter: PopupApprovalStatePresenter, review: PopupReviewSnapshot,
                        accountPage: Int = 0, networkPage: Int = 0) throws -> [String: Any] {
        let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review),
            accountPage: accountPage, networkPage: networkPage)
        let request = try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: [
            "id": 91, "workflowVersion": WireProtocol.workflowVersion, "subject": "getApprovalState",
            "requestToken": "00000000-0000-4000-8000-000000000091",
            "payload": ["accountPage": accountPage, "networkPage": networkPage]
        ])))
        let response = try PopupResponseEncoder.encode(.command(.init(status: .ok(), approvalState: state)),
            for: request, messages: .testingEnglish)
        XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: response.json).count,
            WireProtocol.maximumPopupResponseBytes)
        return try XCTUnwrap(response.json["approval"] as? [String: Any])
    }
}

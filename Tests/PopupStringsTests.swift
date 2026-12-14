import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
// ∅ 2026 lil org

import XCTest
@testable import Big_Wallet

// The popup's chrome is HTML, so these keys are a contract with the `data-string` attributes in
// popup.html and the `localized(...)` calls in popup.js. Both sides are read straight off disk:
// a hand-copied list here would pass while the popup rendered a raw key.
final class PopupStringsTests: XCTestCase {

    private let reviewToken = "00000000-0000-4000-8000-000000000092"

    private func popupRequest(
        subject: String,
        payload: Any? = nil,
        id: Int = 91
    ) throws -> InternalSafariRequest {
        var message: [String: Any] = [
            "id": id,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "subject": subject,
            "requestToken": "00000000-0000-4000-8000-000000000091",
        ]
        if subject == "getPendingRequests" {
            message["requestToken"] = nil
        }
        message["payload"] = payload
        if subject != "getApprovalState" && subject != "retryApproval" &&
            subject != "getPendingRequests" && subject != "rejectRequest" {
            message["reviewToken"] = "00000000-0000-4000-8000-000000000092"
        }
        let data = try JSONSerialization.data(withJSONObject: message)
        return try JSONDecoder().decode(InternalSafariRequest.self, from: data)
    }

    private func approvalStateRequest(id: Int = 91) throws -> InternalSafariRequest {
        return try popupRequest(
            subject: "getApprovalState",
            id: id
        )
    }

    private func reviewResponse(
        _ content: PopupReview.Content,
        title: String = "Review",
        actions: [PopupApprovalState.Action] = [.approve, .reject]
    ) -> PopupResponse {
        .command(.init(status: .ok(), approvalState: PopupApprovalState(
            id: 91,
            host: "wallet.example",
            content: .review(PopupReview(
                reviewToken: UUID(uuidString: reviewToken)!,
                title: title,
                content: content
            ), actions: actions, feedback: nil)
        )))
    }

    private func oversizedResponse() -> PopupResponse {
        reviewResponse(.signMessage(PopupMessageReview(
            meta: String(repeating: "x", count: PopupResponseEncoder.maximumResponseBytes),
            account: .init(name: "Primary", croppedAddress: "1111...1111", icon: nil),
            clusterSelection: nil
        )))
    }

    private func selectionResponse(
        count: Int,
        name: (Int) -> String,
        icon: String? = nil,
        networkCount: Int? = nil
    ) -> PopupResponse {
        reviewResponse(.accountSelection(PopupSelectionReview(
            accounts: (0..<count).map { index in
                .init(
                    display: .init(name: name(index), croppedAddress: "0000...0000", icon: icon),
                    walletId: "wallet-\(index)",
                    address: "0x" + String(format: "%040x", index),
                    coin: .ethereum,
                    derivationPath: "m/44'/60'/0'/0/\(index)",
                    isSelected: false
                )
            },
            networks: (0..<(networkCount ?? count)).map { index in
                .init(chainId: "0x" + String(index + 1, radix: 16), name: name(index),
                      isCustom: true, isSelected: index == count - 1)
            },
            networkCatalogRevision: UUID(uuidString: "00000000-0000-4000-8000-000000000093")!,
            canSelectNetwork: true,
            allowsEmptySelection: false,
            emptyMessage: nil,
            primaryTitle: nil
        )))
    }

    private func boundedResponse(
        _ response: PopupResponse,
        for request: InternalSafariRequest
    ) throws -> [String: Any] {
        let object = try encode(response, for: request)
        XCTAssertEqual(object.contract, .popupResponse)
        let json = object.json
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertLessThanOrEqual(data.count, PopupResponseEncoder.maximumResponseBytes)
        if case .popup(.getPendingRequests) = request.command { return json }
        XCTAssertEqual(Set(json.keys), ["status", "approval"])
        return try XCTUnwrap(json["approval"] as? [String: Any])
    }

    private var messages: AuthorityMessages {
        AuthorityMessages(values: Dictionary(uniqueKeysWithValues: AuthorityMessages.Key.allCases.map { key in
            let value: String
            switch key {
            case .somethingWentWrong: value = Strings.somethingWentWrong
            case .secureApprovalSetupRequired: value = Strings.secureApprovalSetupRequired
            default: value = AuthorityMessages.testingEnglish[key]
            }
            return (key, value)
        }))
    }

    private func encode(_ response: PopupResponse, for request: InternalSafariRequest) throws -> WireProtocol.ValidatedObject {
        try PopupResponseEncoder.encode(response, for: request, messages: messages)
    }

    @MainActor
    private func presentationEnvironment(
        accountName: @escaping @MainActor @Sendable (String, WalletAccount) -> String = { _, account in account.croppedAddress }
    ) -> PopupApprovalStatePresenter.Environment {
        .init(price: { _ in nil },
            accountName: accountName, icon: { _ in nil },
            transactionValue: { $0.valueWithSymbol(network: $1, price: $2, withLabel: true) },
            transactionFeeLines: { $0.feeSummaryLines(network: $1, price: $2) },
            transactionDataInterpretation: { $0.diplayDataInterpretation },
            solanaClusterDescription: { $0.description(for: $1) }, approvalSubjectTitle: { $0.title },
            transactionNotice: { PopupTransactionNotice(title: $0.title, message: $0.message) },
            popupStrings: Strings.popup, layoutDirection: .ltr)
    }

    private func resource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Safari Shared/Resources/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func localizableCatalog() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Shared/Supporting Files/Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    private func matches(_ pattern: String, in text: String) throws -> Set<String> {
        let expression = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..., in: text)
        var keys = Set<String>()
        for match in expression.matches(in: text, range: range) {
            guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
            keys.insert(String(text[keyRange]))
        }
        return keys
    }

    func testPopupStringsCoverEveryChromeKey() throws {
        let markupKeys = try matches("data-string=\"([^\"]+)\"", in: resource("popup.html"))
        let scriptKeys = try matches("localized\\(\"([^\"]+)\"", in: resource("popup.js"))
        XCTAssertFalse(markupKeys.isEmpty)
        XCTAssertFalse(scriptKeys.isEmpty)
        XCTAssertEqual(Set(Strings.popup.keys), markupKeys.union(scriptKeys))
    }

    func testPopupStringsAreNeverEmpty() {
        for (key, value) in Strings.popup {
            XCTAssertFalse(value.isEmpty, "empty popup string for \(key)")
        }
    }

    func testApprovalStringsCoverEveryCatalogLocale() throws {
        let catalog = try localizableCatalog()
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let supportedLocales = strings.values.reduce(into: Set<String>()) {
            locales, entry in
            guard let entry = entry as? [String: Any],
                  let localizations = entry["localizations"] as? [String: Any] else {
                return
            }
            locales.formUnion(localizations.keys)
        }
        XCTAssertFalse(supportedLocales.isEmpty)

        for key in [
            "Chain ID",
            "Currency symbol",
            "Currency decimal places",
            "%@ base units",
            "Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost.",
            "Reload website",
            "Contract creation",
            "Next",
            "Previous",
            "Manage Wallets",
            "Manage wallets in Big Wallet, then return here to connect.",
            "Approval interrupted. Please try again from the website.",
            "This Safari profile has reached its website limit. Disconnect unused websites or try again later.",
            "Big Wallet requests are unavailable in Private Browsing.",
            "Safari approvals require a device passcode. Enable one in Settings if needed, then open Big Wallet and return to Safari to retry.",
            "Transaction submission status is unknown. Check the transaction ID before trying again.",
            "Transaction submission status is unknown.",
        ] {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let localizations = try XCTUnwrap(
                entry["localizations"] as? [String: Any],
                key
            )
            XCTAssertEqual(Set(localizations.keys), supportedLocales, key)
            for (locale, localization) in localizations {
                let localization = try XCTUnwrap(
                    localization as? [String: Any],
                    "\(key) [\(locale)]"
                )
                let stringUnit = try XCTUnwrap(
                    localization["stringUnit"] as? [String: Any],
                    "\(key) [\(locale)]"
                )
                XCTAssertEqual(
                    stringUnit["state"] as? String,
                    "translated",
                    "\(key) [\(locale)]"
                )
                let value = try XCTUnwrap(
                    stringUnit["value"] as? String,
                    "\(key) [\(locale)]"
                )
                XCTAssertFalse(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(key) [\(locale)]"
                )
            }
        }
    }

    func testApprovalErrorHasExactRefreshOnlyEnvelope() {
        let error = popupApprovalJSON(PopupApprovalStatePresenter.errorState(
            id: 91,
            host: "wallet.example",
            error: Strings.failedToLoad
        ))

        XCTAssertEqual(Set(error.keys), ["id", "state", "actions", "host", "error"])
        XCTAssertEqual(error["state"] as? String, "error")
        XCTAssertEqual(error["error"] as? String, Strings.failedToLoad)
        XCTAssertNil(error["review"])
        XCTAssertEqual(error["actions"] as? [String], ["retry"])
    }

    @MainActor
    func testSecureSetupRequiredStateAllowsRefreshAndRejection() {
        let approval = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
            .secureSetupRequiredState(id: 91, host: "wallet.example")
        let state = popupApprovalJSON(approval)

        XCTAssertEqual(
            Set(state.keys),
            ["id", "state", "actions", "host", "error"]
        )
        XCTAssertEqual(state["state"] as? String, "error")
        XCTAssertEqual(
            state["error"] as? String,
            Strings.secureApprovalSetupRequired
        )
        XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
        XCTAssertTrue(approval.canReject)
        XCTAssertNil(state["review"])
    }

    @MainActor
    func testAuthorityFeedbackUsesThePresentersCatalog() {
        let content = PopupAuthorityState.Content.error(message: .failedToLoad, actions: [.retry, .reject])
        for label in ["first", "second"] {
            let catalog = AuthorityMessages(values: Dictionary(uniqueKeysWithValues:
                AuthorityMessages.Key.allCases.map { ($0, "\(label).\($0.rawValue)") }))
            let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: catalog)
            let state = popupApprovalJSON(presenter.state(id: 91, presentation: content))
            XCTAssertEqual(state["error"] as? String, "\(label).failedToLoad")
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
        }
    }

    @MainActor
    func testBeginningApprovalRemovesReviewContentAndActions() throws {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 91, name: "switchAccount", provider: .unknown,
            body: ["latestConfigurations": []]
        )
        let action = DappRequestAction.switchAccount(SelectAccountAction(
            coinType: nil,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: nil
        ))
        let session = PopupRequestSession(intent: try reviewIntentForTesting(
            binding: XCTUnwrap(snapshot.requestBinding), action: action
        ), transactionApprovalOperations: unusedPopupTransactionOperations())
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        func renderedPresentation(transactionMutationAllowed: Bool) -> [String: Any] {
            popupApprovalJSON(presenter.state(
                id: session.handle.id,
                host: session.request.host,
                presentation: session.publicPresentation,
                transactionMutationAllowed: transactionMutationAllowed
            ))
        }
        let review = renderedPresentation(transactionMutationAllowed: false)
        XCTAssertEqual(review["actions"] as? [String], ["approve", "reject"])
        XCTAssertNotNil((review["review"] as? [String: Any])?["reviewToken"])
        XCTAssertNil(review["reviewToken"])

        let token = try XCTUnwrap(session.beginApproval())
        for expectedState in ["working", "authenticating"] {
            if expectedState == "authenticating" {
                XCTAssertTrue(session.acceptClaim(token: token))
                XCTAssertTrue(session.beginAuthentication(token: token))
            }
            let busy = renderedPresentation(transactionMutationAllowed: true)
            XCTAssertEqual(busy["state"] as? String, expectedState)
            XCTAssertEqual(busy["actions"] as? [String], [])
            XCTAssertNil(busy["review"])
            XCTAssertEqual(Set(busy.keys), ["id", "state", "actions", "host"])
        }
        XCTAssertTrue(session.finishAuthentication(token: token))
        let working = renderedPresentation(transactionMutationAllowed: true)
        XCTAssertEqual(working["state"] as? String, "working")
        XCTAssertEqual(working["actions"] as? [String], [])
        XCTAssertNil(working["review"])

        session.fail(.approvalInterrupted)
        let error = renderedPresentation(transactionMutationAllowed: true)
        XCTAssertEqual(error["state"] as? String, "error")
        XCTAssertEqual(error["error"] as? String, Strings.approvalInterrupted)
        XCTAssertEqual(error["actions"] as? [String], ["retry", "reject"])
        XCTAssertNil(error["review"])
        XCTAssertEqual(Set(error.keys), ["id", "state", "actions", "host", "error"])
    }

    func testRejectableErrorHasExactRejectOnlyEnvelope() {
        let error = popupApprovalJSON(PopupApprovalStatePresenter.errorState(
            id: 91,
            actions: [.reject],
            host: "wallet.example",
            error: Strings.failedToLoad
        ))

        XCTAssertEqual(
            Set(error.keys),
            ["id", "state", "actions", "host", "error"]
        )
        XCTAssertEqual(error["state"] as? String, "error")
        XCTAssertNil(error["review"])
        XCTAssertEqual(error["actions"] as? [String], ["reject"])
    }

    func testQueuePositionKeepsBothPositionalSpecifiers() {
        let template = Strings.popup["queuePosition"]
        XCTAssertEqual(template?.contains("%1$@"), true)
        XCTAssertEqual(template?.contains("%2$@"), true)
    }

    func testGweiUnitsRideAlongWithTheFeeLabels() {
        for key in ["gasPrice", "maxPriorityFee", "maxFee"] {
            XCTAssertEqual(Strings.popup[key]?.hasSuffix("(\(Strings.gwei))"), true, key)
        }
    }

    func testAccountAndNetworkPagesRemainExactWhenTheyFit() throws {
        let bounded = try boundedResponse(
            selectionResponse(count: 32, name: { "Choice \($0)" }, networkCount: 64),
            for: approvalStateRequest()
        )
        let review = try XCTUnwrap(bounded["review"] as? [String: Any])
        let accounts = try XCTUnwrap(review["accounts"] as? [[String: Any]])
        let networks = try XCTUnwrap(review["networks"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 32)
        XCTAssertEqual(networks.count, 64)
        XCTAssertEqual(accounts.last?["name"] as? String, "Choice 31")
        XCTAssertEqual(networks.last?["name"] as? String, "Choice 63")
    }

    func testControlHeavySelectionBecomesAtomicFallbackWithoutShorteningLabels() throws {
        let response = selectionResponse(count: 32, name: { _ in String(repeating: "\u{0000}", count: 5_000) })
        let bounded = try boundedResponse(response, for: approvalStateRequest())
        XCTAssertEqual(bounded["state"] as? String, "error")
        XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
        XCTAssertEqual(bounded["error"] as? String, Strings.somethingWentWrong)
        XCTAssertNil(bounded["review"])
    }

    func testOversizedSelectionReturnsAtomicRejectOnlyFallback() throws {
        let bounded = try boundedResponse(
            selectionResponse(count: 4_000, name: { "Account \($0)" }),
            for: approvalStateRequest()
        )
        XCTAssertEqual(bounded["state"] as? String, "error")
        XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
        XCTAssertNil(bounded["review"])
    }

    @MainActor
    func testLargeAccountCatalogRemainsSelectableAcrossBoundedPages() throws {
        let accounts = (0..<4_001).map { index in
            SpecificWalletAccount(walletId: "wallet", account: WalletAccount(
                address: "0x" + String(format: "%040x", index), coin: .ethereum,
                derivation: .custom, derivationPath: "m/44'/60'/0'/0/\(index)",
                publicKey: "", extendedPublicKey: ""
            ))
        }
        let solana = SpecificWalletAccount(walletId: "solana", account: WalletAccount(
            address: String(repeating: "1", count: 32), coin: .solana,
            derivation: .custom, derivationPath: "m/44'/501'/0'/0'", publicKey: "", extendedPublicKey: ""
        ))
        let allAccounts = [solana] + accounts
        let catalog = WalletAccountCatalog(accounts: allAccounts.map {
            WalletAccountDescriptor(walletID: $0.walletId, account: $0.account)
        })
        XCTAssertTrue(catalog.isValid)
        let selected = try XCTUnwrap(accounts.last)
        let review = PopupReviewSnapshot(
            reviewToken: UUID(uuidString: reviewToken)!,
            content: .selectAccount(action: .init(
                coinType: .ethereum, selectedAccounts: [selected], initiallyConnectedProviders: [], network: nil
            ), draft: .init(selectedAccounts: [selected], network: nil)),
            reviewCatalog: WalletReviewCatalog(
                identity: .init(generation: nil, catalogData: try catalog.canonicalData()), orderedAccounts: allAccounts
            ), feedback: nil
        )
        let longName = "A" + String(repeating: "\u{0301}", count: 300_000)
        let presenter = PopupApprovalStatePresenter(
            environment: presentationEnvironment(accountName: { _, _ in longName }), messages: messages
        )
        var presentedAddresses = [String]()
        for page in 0..<126 {
            let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review), accountPage: page)
            let response = try boundedResponse(.command(.init(status: .ok(), approvalState: state)),
                for: approvalStateRequest())
            let rendered = try XCTUnwrap(response["review"] as? [String: Any])
            let rows = try XCTUnwrap(rendered["accounts"] as? [[String: Any]])
            let selectedAccounts = try XCTUnwrap(rendered["selectedAccounts"] as? [[String: Any]])
            XCTAssertEqual(rendered["accountPage"] as? Int, page)
            XCTAssertEqual(rendered["accountPageCount"] as? Int, 126)
            XCTAssertEqual(selectedAccounts.map { $0["address"] as? String }, [selected.account.address])
            XCTAssertEqual(rows.count, page == 125 ? 1 : 32)
            for row in rows {
                let name = try XCTUnwrap(row["name"] as? String)
                XCTAssertEqual(name.unicodeScalars.count, 256)
                presentedAddresses.append(try XCTUnwrap(row["address"] as? String))
            }
        }
        XCTAssertEqual(presentedAddresses, accounts.map(\.account.address))
        let clamped = popupApprovalJSON(presenter.state(id: 91, host: "wallet.example", presentation: .review(review), accountPage: 16_383))
        XCTAssertEqual((clamped["review"] as? [String: Any])?["accountPage"] as? Int, 125)
    }

    @MainActor
    func testSwitchAccountOffersWalletManagementWhenAllAccountsAreUnavailable() throws {
        let hidden = WalletAccountDescriptor(walletID: "wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let catalog = WalletReviewCatalog(identity: .init(generation: UUID(), catalogData: Data()),
            orderedAccounts: [], knownAccounts: [hidden])
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: RuntimeResources.messages)
        for connected in [false, true] {
            let review = PopupReviewSnapshot(
                reviewToken: UUID(), content: .switchAccount(action: .init(
                    coinType: nil, selectedAccounts: [], initiallyConnectedProviders: connected ? [.solana] : [], network: nil
                ), draft: .init(selectedAccounts: [], network: nil)),
                reviewCatalog: catalog, feedback: nil
            )
            let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review))
            let response = try boundedResponse(.command(.init(status: .ok(), approvalState: state)), for: approvalStateRequest())
            let rendered = try XCTUnwrap(response["review"] as? [String: Any])
            XCTAssertEqual(rendered["emptyMessage"] as? String, Strings.manageWalletsToConnect)
            XCTAssertEqual(rendered["allowsEmptySelection"] as? Bool, connected)
            XCTAssertEqual((rendered["accounts"] as? [Any])?.count, 0)
        }
    }

    @MainActor
    func testAccountPagingKeepsNetworkSelectionWhenEthereumIsOnAnotherPage() throws {
        let network = EthereumNetwork(chainId: 1_000_001, name: "Custom", symbol: "ETH",
            nativeCurrencyDecimals: 18, rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
            isTestnet: false, mightShowPrice: false, explorer: nil)
        let accounts = (0..<33).map { index in
            SpecificWalletAccount(walletId: "wallet", account: WalletAccount(
                address: index == 0 ? "0x" + String(repeating: "1", count: 40) : String(repeating: "1", count: 32),
                coin: index == 0 ? .ethereum : .solana, derivation: .custom,
                derivationPath: "m/44'/\(index)'/0'", publicKey: "", extendedPublicKey: ""
            ))
        }
        let review = PopupReviewSnapshot(
            reviewToken: UUID(), content: .switchAccount(action: .init(
                coinType: nil, selectedAccounts: [], initiallyConnectedProviders: [], network: network
            ), draft: .init(selectedAccounts: [], network: network)),
            reviewCatalog: .init(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: accounts),
            feedback: nil, networkCatalog: .init(networks: [network], customNetworkIDs: [network.chainId])
        )
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        let state = popupApprovalJSON(presenter.state(id: 91, host: "wallet.example", presentation: .review(review), accountPage: 1))
        let rendered = try XCTUnwrap(state["review"] as? [String: Any])
        XCTAssertEqual(rendered["canSelectNetwork"] as? Bool, true)
        XCTAssertEqual((rendered["accounts"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(rendered["emptyMessage"])
        let networks = try XCTUnwrap(rendered["networks"] as? [[String: Any]])
        XCTAssertEqual(networks.count, 1)
        XCTAssertEqual(networks.first?["chainId"] as? String, network.chainIdHexString)
        XCTAssertEqual(networks.first?["isSelected"] as? Bool, true)
        XCTAssertEqual(networks.first?["isCustom"] as? Bool, true)
    }

    func testNonFiniteTransactionJSONUsesGenericFallback() throws {
        let response = reviewResponse(.sendTransaction(transactionReview(position: .nan)))
        let bounded = try boundedResponse(response, for: approvalStateRequest())
        XCTAssertEqual(bounded["error"] as? String, Strings.somethingWentWrong)
        XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
        XCTAssertNil(bounded["review"])
    }

    func testLongAddChainNameRemainsExactWhenResponseFits() throws {
        let name = String(repeating: "Network ", count: 100) + "exact suffix"
        let bounded = try boundedResponse(
            reviewResponse(.addChain(.init(chainName: name, rpcURL: "https://rpc.example", chainId: "0x1234", currencySymbol: "TETH", currencyDecimals: 18))),
            for: approvalStateRequest()
        )
        let review = try XCTUnwrap(bounded["review"] as? [String: Any])
        XCTAssertEqual(review["chainName"] as? String, name)
        XCTAssertEqual(review["kind"] as? String, "addChain")
        XCTAssertEqual(review["chainId"] as? String, "0x1234")
        XCTAssertEqual(review["currencySymbol"] as? String, "TETH")
        XCTAssertEqual(review["currencyDecimals"] as? Int, 18)
    }

    @MainActor
    func testAddNetworkPresenterPreservesTheRequestedCurrencyMetadata() throws {
        let network = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 24, name: "Ether", symbol: "ETH"), chainName: "Custom")
        let review = PopupReviewSnapshot(reviewToken: UUID(), content: .addEthereumChain(.init(chainToAdd: network)),
            reviewCatalog: nil, feedback: nil)
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review))
        let response = try boundedResponse(.command(.init(status: .ok(), approvalState: state)), for: approvalStateRequest())
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])
        XCTAssertEqual(rendered["chainId"] as? String, network.chainId)
        XCTAssertEqual(rendered["currencySymbol"] as? String, network.nativeCurrency.symbol)
        XCTAssertEqual(rendered["currencyDecimals"] as? Int, network.nativeCurrency.decimals)
    }

    @MainActor
    func testAddNetworkPresenterSanitizesLabelsWithoutChangingTheRequestedNetwork() throws {
        let network = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 24, name: "Ether", symbol: "\u{202e}E\nTH\u{2069}"),
            chainName: "\u{202e}Custom\u{2069}\nNetwork")
        let review = PopupReviewSnapshot(reviewToken: UUID(), content: .addEthereumChain(.init(chainToAdd: network)),
            reviewCatalog: nil, feedback: nil)
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review))
        let response = try boundedResponse(.command(.init(status: .ok(), approvalState: state)), for: approvalStateRequest())
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])

        XCTAssertEqual(rendered["chainName"] as? String, "Custom\\nNetwork")
        XCTAssertEqual(rendered["currencySymbol"] as? String, "ETH")
        XCTAssertEqual(rendered["chainId"] as? String, network.chainId)
        XCTAssertEqual(rendered["rpcURL"] as? String, network.defaultRpcUrl)
        XCTAssertEqual(rendered["currencyDecimals"] as? Int, 24)
        guard case .addEthereumChain(let action) = review.content else { return XCTFail("Expected a network review") }
        XCTAssertEqual(action.chainToAdd.chainName, network.chainName)
        XCTAssertEqual(action.chainToAdd.nativeCurrency.symbol, network.nativeCurrency.symbol)
    }

    @MainActor
    func testLongCustomCurrencySymbolKeepsPreparedTransactionReviewWithinResponseBudget() async throws {
        let symbol = String(repeating: "x", count: 180_000)
        let definition = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Ether", symbol: symbol), chainName: "\u{202e}Custom\u{2069}\nNetwork")
        XCTAssertLessThan(try JSONEncoder().encode(definition).count, WireProtocol.maximumPayloadBytes)
        let network = try XCTUnwrap(CustomNetworkSnapshot(records: [definition]).orderedEntries.first?.resolvedNetwork)
        let account = WalletAccount(address: "0x" + String(repeating: "1", count: 40), coin: .ethereum,
            derivation: .custom, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let transaction = Transaction(from: account.address, to: "0x" + String(repeating: "2", count: 40),
            nonce: "0x0", gasPrice: "0x1", gas: "0x5208", value: "0x1", data: "0x")
        let coordinator = TransactionApprovalCoordinator(transaction: transaction, network: network.network,
            operations: .init(prepare: { _, _, _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.ready)
                    continuation.finish()
                }
            }, preflight: { _, _ in .unavailable(.init(info: nil, nextBaseFee: nil)) }))
        coordinator.startPreparation(forceGasCheck: false)
        await expectEventually { coordinator.snapshot.canApprove }
        let review = PopupReviewSnapshot(reviewToken: UUID(), content: .approveTransaction(
            action: .init(transaction: transaction, resolvedNetwork: network, walletId: "wallet", account: account),
            transaction: .init(snapshot: coordinator.snapshot, balance: network.network.balanceWithSymbol(BigUInt(1)))),
            reviewCatalog: nil, feedback: nil)
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review))
        let response = try boundedResponse(.command(.init(status: .ok(), approvalState: state)), for: approvalStateRequest())
        let rendered = try XCTUnwrap(response["review"] as? [String: Any])
        let displaySymbol = String(repeating: "x", count: 61) + "..."

        XCTAssertEqual(response["state"] as? String, "review")
        XCTAssertEqual(response["actions"] as? [String], ["approve", "reject"])
        XCTAssertEqual(rendered["networkName"] as? String, "0x1234 · Custom\\nNetwork")
        for text in [try XCTUnwrap(rendered["balance"] as? String),
                     try XCTUnwrap(rendered["valueLine"] as? String),
                     try XCTUnwrap((rendered["feeLines"] as? [String])?.first)] {
            XCTAssertTrue(text.contains(displaySymbol))
            XCTAssertLessThan(text.utf8.count, 256)
        }
        XCTAssertEqual(network.network.symbol, symbol)
#if os(macOS)
        let nativeDescription = ApproveTransactionViewController.approvalDescription(transaction: transaction, network: network, price: nil)
        XCTAssertTrue(nativeDescription.hasPrefix("🌐 0x1234 · Custom\\nNetwork\n"))
#endif
    }

    func testPopupResponseDropsDecorativeImagesBeforeFailingClosed() throws {
        let icon = "data:image/png;base64," + String(repeating: "A", count: PopupResponseEncoder.maximumResponseBytes)
        var transaction = transactionReview()
        transaction.account.icon = icon
        for response in [
            selectionResponse(count: 1, name: { _ in "Account" }, icon: icon),
            reviewResponse(.signMessage(.init(
                meta: "Preserve this message", account: .init(name: "Account", croppedAddress: "1111", icon: icon),
                clusterSelection: nil
            ))),
            reviewResponse(.sendTransaction(transaction)),
        ] {
            let bounded = try boundedResponse(response, for: approvalStateRequest())
            let review = try XCTUnwrap(bounded["review"] as? [String: Any])
            XCTAssertEqual(bounded["state"] as? String, "review")
            XCTAssertNil((review["account"] as? [String: Any])?["icon"])
            XCTAssertNil((review["accounts"] as? [[String: Any]])?.first?["icon"])
            XCTAssertEqual(review["reviewToken"] as? String, reviewToken)
            let originalReview = try XCTUnwrap(popupApprovalJSON(response)["review"] as? [String: Any])
            let originalAccount = originalReview["account"] as? [String: Any] ??
                (originalReview["accounts"] as? [[String: Any]])?.first
            XCTAssertEqual(originalAccount?["icon"] as? String, icon)
        }
    }

    @MainActor
    func testExpandedTransactionInterpretationFallsBackToCompleteCalldata() async throws {
        let length = 90_000
        let word: (Int) -> String = { value in
            let hex = String(value, radix: 16)
            return String(repeating: "0", count: 64 - hex.count) + hex
        }
        let calldata = "0xc47f0027" + word(32) + word(length) + String(repeating: "00", count: (length + 31) / 32 * 32)
        let interpretation = try XCTUnwrap(TransactionInspector().decode(data: calldata,
            nameHex: "c47f0027", signature: "setName(string)"))
        XCTAssertEqual(interpretation, "setName(string)\n\n" + String(repeating: "\u{0000}", count: length))
        let response = try await preparedTransactionResponse(data: calldata, interpretation: interpretation)
        XCTAssertGreaterThan(try JSONEncoder().encode(response).count, PopupResponseEncoder.maximumResponseBytes)

        let bounded = try boundedResponse(response, for: approvalStateRequest())
        var expected = popupApprovalJSON(response)
        var review = try XCTUnwrap(expected["review"] as? [String: Any])
        review["dataInterpretation"] = "\(messages[.data]): \(calldata)"
        expected["review"] = review
        XCTAssertEqual(bounded as NSDictionary, expected as NSDictionary)
        XCTAssertEqual(bounded["state"] as? String, "review")
        XCTAssertTrue((bounded["actions"] as? [String])?.contains("approve") == true)
        XCTAssertEqual((popupApprovalJSON(response)["review"] as? [String: Any])?["dataInterpretation"] as? String,
            interpretation)

        let localizedMessages = AuthorityMessages(values: Dictionary(uniqueKeysWithValues:
            AuthorityMessages.Key.allCases.map { ($0, $0 == .data ? "Données" : messages[$0]) }))
        let localized = try PopupResponseEncoder.encode(response, for: approvalStateRequest(), messages: localizedMessages)
        review["dataInterpretation"] = "Données: \(calldata)"
        expected["review"] = review
        XCTAssertEqual(try XCTUnwrap(localized.json["approval"] as? [String: Any]) as NSDictionary, expected as NSDictionary)
    }

    @MainActor
    func testTransactionInterpretationThatFitsRemainsUnchanged() async throws {
        let calldata = "0x" + String(repeating: "abcd", count: 60_000)
        let response = try await preparedTransactionResponse(data: calldata, interpretation: "Transfer 1 token")
        XCTAssertLessThan(try JSONEncoder().encode(response).count, calldata.utf8.count)
        let bounded = try boundedResponse(response, for: approvalStateRequest())
        XCTAssertEqual(bounded as NSDictionary, popupApprovalJSON(response) as NSDictionary)
        XCTAssertEqual((bounded["review"] as? [String: Any])?["dataInterpretation"] as? String, "Transfer 1 token")
    }

    @MainActor
    private func preparedTransactionResponse(data: String, interpretation: String) async throws -> PopupResponse {
        let definition = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"), chainName: "Custom")
        let network = try XCTUnwrap(CustomNetworkSnapshot(records: [definition]).orderedEntries.first?.resolvedNetwork)
        let account = WalletAccount(address: "0x" + String(repeating: "1", count: 40), coin: .ethereum,
            derivation: .custom, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let transaction = Transaction(from: account.address, to: account.address,
            nonce: "0x0", gasPrice: "0x1", gas: "0x100000", value: "0x0", data: data, interpretation: interpretation)
        let request: [String: Any] = ["id": 91, "provider": "ethereum", "name": "signTransaction", "body": [
            "address": account.address, "chainId": "0x1234", "object": [
                "from": account.address, "to": account.address, "nonce": "0x0", "gasPrice": "0x1",
                "gas": "0x100000", "value": "0x0", "data": data,
            ],
        ]]
        XCTAssertNotNil(WireProtocol.object(.providerRequest, value: request))
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: request).count, WireProtocol.maximumPayloadBytes)
        let coordinator = TransactionApprovalCoordinator(transaction: transaction, network: network.network,
            operations: .init(prepare: { _, _, _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.ready)
                    continuation.finish()
                }
            }, preflight: { _, _ in .unavailable(.init(info: nil, nextBaseFee: nil)) }))
        coordinator.startPreparation(forceGasCheck: false)
        await expectEventually { coordinator.snapshot.canApprove }
        let review = PopupReviewSnapshot(reviewToken: UUID(uuidString: reviewToken)!, content: .approveTransaction(
            action: .init(transaction: transaction, resolvedNetwork: network, walletId: "wallet", account: account),
            transaction: .init(snapshot: coordinator.snapshot, balance: "1 ETH")), reviewCatalog: nil, feedback: nil)
        let presenter = PopupApprovalStatePresenter(environment: presentationEnvironment(), messages: messages)
        return .command(.init(status: .ok(), approvalState: presenter.state(
            id: 91, host: "wallet.example", presentation: .review(review), transactionMutationAllowed: true)))
    }

    func testOversizedPopupResponseBecomesRejectOnlyErrorWithoutTruncation() throws {
        let bounded = try boundedResponse(oversizedResponse(), for: approvalStateRequest())
        XCTAssertEqual(bounded["id"] as? Int, 91)
        XCTAssertEqual(bounded["state"] as? String, "error")
        XCTAssertEqual(bounded["host"] as? String, "wallet.example")
        XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
        XCTAssertEqual(bounded["error"] as? String, Strings.somethingWentWrong)
        XCTAssertNil(bounded["review"])
        XCTAssertNil(bounded["reviewToken"])
    }

    func testOversizedResponsePreservesExistingRecoveryCapability() throws {
        for action in [PopupApprovalState.RecoveryAction.retry, .reject] {
            let response = PopupResponse.command(.init(status: .ok(), approvalState: .init(
                id: 91, host: "wallet.example",
                content: .error(message: String(repeating: "x", count: PopupResponseEncoder.maximumResponseBytes), actions: [action])
            )))
            let bounded = try boundedResponse(response, for: approvalStateRequest())
            XCTAssertEqual(bounded["state"] as? String, "error")
            XCTAssertEqual(bounded["host"] as? String, "wallet.example")
            XCTAssertEqual(bounded["actions"] as? [String], [action.rawValue])
            XCTAssertEqual(bounded["error"] as? String, Strings.somethingWentWrong)
            XCTAssertNil(bounded["review"])
        }
    }

    func testOversizedHostCannotOverflowErrorEnvelope() throws {
        var state = try XCTUnwrap(oversizedResponse().approvalState)
        state.host = String(repeating: "h", count: PopupResponseEncoder.maximumResponseBytes)
        let bounded = try boundedResponse(.command(.init(status: .ok(), approvalState: state)), for: approvalStateRequest())
        XCTAssertNil(bounded["host"])
        XCTAssertEqual(bounded["state"] as? String, "error")
        XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
        XCTAssertNil(bounded["review"])
    }

    func testOversizedIgnoredCommandPreservesDispositionAndRecovery() throws {
        let state = try XCTUnwrap(oversizedResponse().approvalState)
        let request = try popupRequest(subject: "approveRequest", payload: [:])
        let object = try encode(.command(.init(status: .ignored, approvalState: state)), for: request)
        XCTAssertEqual(object.contract, .popupResponse)
        let reply = object.json
        let data = try JSONSerialization.data(withJSONObject: reply)
        XCTAssertLessThanOrEqual(data.count, PopupResponseEncoder.maximumResponseBytes)
        XCTAssertEqual(Set(reply.keys), ["status", "approval"])
        XCTAssertEqual(reply["status"] as? String, "ignored")
        let approval = try XCTUnwrap(reply["approval"] as? [String: Any])
        XCTAssertEqual(approval["state"] as? String, "error")
        XCTAssertEqual(approval["actions"] as? [String], ["reject"])
        XCTAssertNil(approval["review"])
    }

    func testOversizedMutationResponsesUseApprovalErrorEnvelope() throws {
        let requests = try [
            popupRequest(subject: "retryApproval"),
            popupRequest(subject: "setTransactionSpeed", payload: ["interaction": "ended", "value": 0.5]),
            popupRequest(subject: "applyTransactionEdits", payload: ["mode": "suggested"]),
            popupRequest(subject: "retryTransaction"),
        ]
        for request in requests {
            let bounded = try boundedResponse(oversizedResponse(), for: request)
            XCTAssertEqual(bounded["id"] as? Int, 91)
            XCTAssertEqual(bounded["state"] as? String, "error")
            XCTAssertEqual(bounded["host"] as? String, "wallet.example")
            XCTAssertEqual(bounded["actions"] as? [String], ["reject"])
            XCTAssertEqual(bounded["error"] as? String, Strings.somethingWentWrong)
            XCTAssertNil(bounded["review"])
            XCTAssertNil(bounded["status"])
        }
    }

    func testOversizedQueueUsesUnavailableStatus() throws {
        let response = PopupResponse.queue(.init(
            requests: [], completedResponses: [],
            strings: ["ok": String(repeating: "x", count: PopupResponseEncoder.maximumResponseBytes)],
            layoutDirection: .ltr
        ))
        let bounded = try boundedResponse(response, for: popupRequest(subject: "getPendingRequests"))
        XCTAssertEqual(bounded["status"] as? String, "unavailable")
        XCTAssertEqual(Set(bounded.keys), ["status"])
    }

    func testStatusOnlySliderMutationIsRejectedByExactDecoder() {
        XCTAssertThrowsError(try popupRequest(
            subject: "setTransactionSpeed",
            payload: ["interaction": "moved", "value": 0.5, "responseMode": "status"]
        ))
    }

    func testReviewTokenIsLowercaseAndAbsentOptionalsAreOmitted() throws {
        let token = try XCTUnwrap(UUID(uuidString: "ABCDEFAB-ABCD-4ABC-8ABC-ABCDEFABCDEF"))
        let response = PopupResponse.command(.init(status: .ok(), approvalState: .init(
            id: 91,
            host: "wallet.example",
            content: .review(.init(
                reviewToken: token,
                title: "Add Network",
                content: .addChain(.init(chainName: "Custom", rpcURL: "https://rpc.example", chainId: "0x1234", currencySymbol: "TETH", currencyDecimals: 18))
            ), actions: [.approve, .reject], feedback: nil)
        )))
        let json = popupApprovalJSON(response)
        let review = try XCTUnwrap(json["review"] as? [String: Any])
        XCTAssertEqual(review["reviewToken"] as? String, token.uuidString.lowercased())
        XCTAssertNil(json["error"])
        XCTAssertNil(json["editsError"])
    }

    private func transactionReview(position: Double = 100, type2: Bool = false, manualNonce: String? = nil) -> PopupTransactionReview {
        .init(
            account: .init(name: "Primary", croppedAddress: "0x1111…1111", icon: nil),
            networkName: "Ethereum",
            destination: type2 ? "" : "0x" + String(repeating: "2", count: 40),
            manualNonce: manualNonce,
            balance: type2 ? nil : "1 ETH",
            valueLine: type2 ? nil : "0.1 ETH",
            feeLines: ["Fee: 0.001 ETH"],
            dataInterpretation: type2 ? nil : "Transfer",
            canBackOffRefresh: true,
            slider: .init(visible: true, position: position, maximum: 200),
            editor: .init(nonce: "2", fee: type2
                ? .eip1559(maxPriorityFeePerGasGwei: "1", maxFeePerGasGwei: "20")
                : .legacy(gasPriceGwei: "10"), suggestedFee: type2
                ? .eip1559(maxPriorityFeePerGasGwei: "2", maxFeePerGasGwei: "22")
                : .legacy(gasPriceGwei: "11")),
            notice: type2 ? .init(title: "Fees updated", message: "Review the fees") : nil
        )
    }

    func testTypedResponsesMatchSharedPopupContract() throws {
        let responses: [String: PopupResponse] = [
            "queue": .queue(.init(
                requests: [.init(
                    id: 91, host: "wallet.example", receivedAt: 1_700_000_000.25, sequence: 1,
                    requestToken: "00000000-0000-4000-8000-000000000091",
                    enqueueAttempt: String(repeating: "01", count: 16),
                    configurationKey: "https://wallet.example", provider: .ethereum
                )],
                completedResponses: [.init(
                    id: 92, host: "wallet.example", configurationKey: "https://wallet.example",
                    requestToken: reviewToken
                )], strings: ["ok": "OK"], layoutDirection: .ltr
            )),
            "missing": .command(.init(status: .ok(), approvalState: .init(id: 91, content: .missing))),
            "working": .command(.init(status: .ok(), approvalState: .init(id: 91, host: "wallet.example", content: .working))),
            "authenticating": .command(.init(status: .ok(), approvalState: .init(id: 91, host: "wallet.example", content: .authenticating))),
            "retryError": .command(.init(status: .ok(), approvalState: .init(id: 91, host: "wallet.example", content: .error(message: "Failed to load", actions: [.retry])))),
            "rejectError": .command(.init(status: .ok(), approvalState: .init(id: 91, content: .error(message: "Review unavailable", actions: [.reject])))),
            "selectAccount": reviewResponse(.accountSelection(.init(
                accounts: [.init(
                    display: .init(name: "Primary", croppedAddress: "0x1111…1111", icon: nil),
                    walletId: "wallet-1", address: "0x" + String(repeating: "1", count: 40), coin: .ethereum,
                    derivationPath: "m/44'/60'/0'/0/0", isSelected: true
                )],
                selectedAccounts: [.init(SpecificWalletAccount(walletId: "wallet-1", account: WalletAccount(
                    address: "0x" + String(repeating: "1", count: 40), coin: .ethereum,
                    derivation: .custom, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: ""
                )))],
                networks: [.init(chainId: "0x1", name: "Ethereum", isCustom: false, isSelected: true)],
                networkCatalogRevision: UUID(uuidString: "00000000-0000-4000-8000-000000000093")!,
                canSelectNetwork: true, allowsEmptySelection: false, emptyMessage: nil, primaryTitle: "Connect"
            )), title: "Connect Wallet"),
            "switchAccount": reviewResponse(.accountSelection(.init(
                accounts: [], networks: nil,
                networkCatalogRevision: UUID(uuidString: "00000000-0000-4000-8000-000000000093")!, canSelectNetwork: false,
                allowsEmptySelection: true, emptyMessage: "No accounts", primaryTitle: nil
            )), title: "Switch Account"),
            "signMessage": reviewResponse(.signMessage(.init(
                meta: "Hello", account: .init(name: "Primary", croppedAddress: "0x1111…1111", icon: "data:image/png;base64,AA=="),
                clusterSelection: nil
            )), title: "Sign Message"),
            "solanaSignMessage": reviewResponse(.signMessage(.init(
                meta: "Transaction", account: .init(name: "Solana", croppedAddress: "1111…1111", icon: nil),
                clusterSelection: .init(clusters: [
                    .init(value: .mainnetBeta, label: "Mainnet", isSelected: false),
                    .init(value: .devnet, label: "Devnet", isSelected: false),
                    .init(value: .testnet, label: "Testnet", isSelected: false),
                ], requiresSelection: true)
            )), title: "Sign Message"),
            "addChain": reviewResponse(.addChain(.init(chainName: "Custom", rpcURL: "https://rpc.example", chainId: "0x1234", currencySymbol: "TETH", currencyDecimals: 18)), title: "Add Network"),
            "legacyTransaction": reviewResponse(.sendTransaction(transactionReview(manualNonce: "2")), title: "Send Transaction",
                                                actions: [.approve, .reject, .editTransaction, .setTransactionSpeed]),
            "type2Transaction": reviewResponse(.sendTransaction(transactionReview(type2: true)), title: "Send Transaction",
                                               actions: [.approve, .reject, .editTransaction, .setTransactionSpeed]),
            "invalidTransactionEdits": .command(.init(
                status: .ok(editsError: true),
                approvalState: reviewResponse(.sendTransaction(transactionReview()), title: "Send Transaction",
                    actions: [.approve, .reject, .editTransaction, .setTransactionSpeed]).approvalState
            )),
            "ok": .command(.init(status: .ok(), approvalState: .init(id: 91, content: .missing))),
            "ignored": .command(.init(status: .ignored, approvalState: nil)), "unavailable": .command(.init(status: .unavailable, approvalState: nil)),
        ]
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Safari Shared/Tests/fixtures/popup_contract.json")
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(Set(responses.keys), Set(expected.keys))
        for (name, response) in responses {
            let encoded = try JSONEncoder().encode(response)
            let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
            XCTAssertEqual(actual, expected[name] as? NSDictionary, name)
        }
    }
}

func popupResponseJSON(_ response: PopupResponse) -> [String: Any] {
    do {
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
    } catch {
        XCTFail("Failed to encode popup response: \(error)")
        return [:]
    }
}

private func popupApprovalJSON(_ response: PopupResponse) -> [String: Any] {
    let reply = popupResponseJSON(response)
    XCTAssertEqual(Set(reply.keys), ["status", "approval"])
    XCTAssertEqual(reply["status"] as? String, "ok")
    guard let approval = reply["approval"] as? [String: Any] else {
        XCTFail("Expected approval state")
        return [:]
    }
    return approval
}

private func popupApprovalJSON(_ state: PopupApprovalState) -> [String: Any] {
    do {
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
    } catch {
        XCTFail("Failed to encode popup approval state: \(error)")
        return [:]
    }
}

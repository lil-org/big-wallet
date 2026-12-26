import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

@MainActor
final class PopupMessagePaginationTests: XCTestCase {
    func testDenseSolanaBatchRemainsFullyReviewableWithinResponseBudget() throws {
        let publicKey = "GS6Y8rQB8W3SWfLpQuooT1pEm7mqRKnTP1EkNKL2Xeha"
        let signer = SolanaSigner()
        let messages = try (1...64).map { try transferMessage(publicKey: publicKey, amount: UInt8($0)) }
        let encoded = messages.map { WalletEncoding.base58Encode(data: $0) }
        let request: [String: Any] = [
            "id": 92, "workflowVersion": WireProtocol.workflowVersion,
            "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "1", count: 32),
            "admissionDeadline": 2_000_000_000_000,
            "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 0, "solana": 1]],
            "provider": "solana", "name": "signAllTransactions",
            "body": ["publicKey": publicKey, "object": [
                "params": ["messages": encoded],
            ]],
        ]
        XCTAssertNotNil(WireProtocol.object(.dappRequest, value: request))
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: request).count, WireProtocol.maximumPayloadBytes)
        let prepared = try encoded.map { try signer.preparedTransactionMessageForSigning(message: $0, publicKey: publicKey).get() }
        XCTAssertTrue(prepared.allSatisfy { $0.parsedMessage.instructions.count == 50 })
        let meta = SolanaTransactionSummaryFormatter.approvalMessage(encodedMessages: encoded, preparedMessages: prepared)
        XCTAssertGreaterThan(meta.utf8.count, WireProtocol.maximumPopupResponseBytes)
        let action = SignMessageAction(subject: .approveTransaction, walletId: "wallet", account: account(publicKey),
            meta: meta, payload: .signature(.solanaTransactions(prepared)))
        let review = snapshot(action)
        let presenter = presenter()
        let pages = try allPages(presenter, review: review)
        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertEqual(Data(pages.joined().utf8), Data(meta.utf8))
        guard case .signature(.solanaTransactions(let retained)) = action.payload else {
            return XCTFail("Expected the complete approved transaction batch")
        }
        XCTAssertEqual(retained.map(\.messageData), messages)
    }

    func testEscapedTextAndLongUnicodeSequencesRemainExactAcrossPages() throws {
        let cases = [
            String(repeating: "\u{0000}\u{0001}\"\\/\n", count: 12_000),
            "A" + String(repeating: "\u{0301}", count: 60_000),
            String(repeating: "🧑🏽‍🚀é\u{2028}\r\n", count: 12_000),
        ]
        for meta in cases {
            let review = messageSnapshot(meta)
            let pages = try allPages(presenter(), review: review)
            XCTAssertGreaterThan(pages.count, 1)
            XCTAssertTrue(pages.allSatisfy { !$0.isEmpty })
            XCTAssertEqual(Data(pages.joined().utf8), Data(meta.utf8))
        }
    }

    func testMessagePageClampsOnlyWithinTheObservedReview() throws {
        let presenter = presenter()
        let review = messageSnapshot(String(repeating: "First review\n", count: 10_000))
        let first = try render(presenter, review: review)
        let count = try XCTUnwrap(first["messagePageCount"] as? Int)
        XCTAssertGreaterThan(count, 1)
        let last = try render(presenter, review: review, page: Int.max, observedReview: review.reviewToken)
        XCTAssertEqual(last["messagePage"] as? Int, count - 1)
        for token in [nil, UUID()] as [UUID?] {
            let reset = try render(presenter, review: review, page: count - 1, observedReview: token)
            XCTAssertEqual(reset["messagePage"] as? Int, 0)
            XCTAssertEqual(reset["meta"] as? String, first["meta"] as? String)
            XCTAssertEqual(reset["reviewToken"] as? String, review.reviewToken.uuidString.lowercased())
        }
        let negative = try render(presenter, review: review, page: -1, observedReview: review.reviewToken)
        XCTAssertEqual(negative["messagePage"] as? Int, 0)
        let replacement = messageSnapshot(String(repeating: "Replacement review\n", count: 10_000))
        let reset = try render(presenter, review: replacement, page: count - 1, observedReview: review.reviewToken)
        XCTAssertEqual(reset["messagePage"] as? Int, 0)
        XCTAssertTrue((reset["meta"] as? String)?.hasPrefix("Replacement review\n") == true)
        XCTAssertEqual(reset["reviewToken"] as? String, replacement.reviewToken.uuidString.lowercased())
    }

    func testPageRangesAreReusedOnlyForTheSameReviewAndMessage() throws {
        let token = UUID()
        let prefix = String(repeating: "a", count: 16_384)
        let suffix = String(repeating: "b", count: 16_384)
        let original = messageAction(prefix + "-" + suffix)
        let replacement = messageAction(prefix + "\n" + suffix)
        XCTAssertEqual(original.meta.utf8.count, replacement.meta.utf8.count)
        var cache: PopupMessagePages?
        let first = PopupMessagePages.page(0, for: original, reviewToken: token, cache: &cache)
        let originalIndex = try XCTUnwrap(cache)
        let last = PopupMessagePages.page(1, for: original, reviewToken: token, cache: &cache)
        XCTAssertTrue(cache === originalIndex)
        XCTAssertEqual(first.text + last.text, original.meta)

        let changed = PopupMessagePages.page(1, for: replacement, reviewToken: token, cache: &cache)
        let replacementIndex = try XCTUnwrap(cache)
        XCTAssertFalse(replacementIndex === originalIndex)
        XCTAssertEqual(changed.text, suffix)

        let renewed = PopupMessagePages.page(0, for: replacement, reviewToken: UUID(), cache: &cache)
        XCTAssertFalse(cache === replacementIndex)
        XCTAssertEqual(renewed.text, prefix + "\n")
    }

    func testEmptyReviewHasOnePageAndDoesNotReusePreviousText() throws {
        let presenter = presenter()
        _ = try allPages(presenter, review: messageSnapshot(String(repeating: "Prior\n", count: 10_000)))
        let empty = try render(presenter, review: messageSnapshot(""))
        XCTAssertEqual(empty["meta"] as? String, "")
        XCTAssertEqual(empty["messagePage"] as? Int, 0)
        XCTAssertEqual(empty["messagePageCount"] as? Int, 1)
    }

    private func allPages(_ presenter: PopupApprovalStatePresenter, review: PopupReviewSnapshot) throws -> [String] {
        let first = try render(presenter, review: review)
        let count = try XCTUnwrap(first["messagePageCount"] as? Int)
        var pages = [String]()
        for page in 0..<count {
            let rendered = try render(presenter, review: review, page: page, observedReview: review.reviewToken)
            XCTAssertEqual(rendered["messagePage"] as? Int, page)
            XCTAssertEqual(rendered["messagePageCount"] as? Int, count)
            XCTAssertEqual(rendered["reviewToken"] as? String, review.reviewToken.uuidString.lowercased())
            pages.append(try XCTUnwrap(rendered["meta"] as? String))
        }
        return pages
    }

    private func render(_ presenter: PopupApprovalStatePresenter, review: PopupReviewSnapshot,
                        page: Int = 0, observedReview: UUID? = nil) throws -> [String: Any] {
        let state = presenter.state(id: 91, host: "wallet.example", presentation: .review(review),
            messagePage: page, messageReviewToken: observedReview)
        let request = try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: [
            "id": 91, "workflowVersion": WireProtocol.workflowVersion, "subject": "getApprovalState",
            "requestToken": "00000000-0000-4000-8000-000000000091",
        ])))
        let response = try PopupResponseEncoder.encode(.command(.init(status: .ok(), approvalState: state)),
            for: request, messages: .testingEnglish)
        XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: response.json).count,
            WireProtocol.maximumPopupResponseBytes)
        let approval = try XCTUnwrap(response.json["approval"] as? [String: Any])
        XCTAssertEqual(approval["state"] as? String, "review")
        XCTAssertEqual(approval["actions"] as? [String], ["approve", "reject"])
        return try XCTUnwrap(approval["review"] as? [String: Any])
    }

    private func messageSnapshot(_ meta: String) -> PopupReviewSnapshot {
        snapshot(messageAction(meta))
    }

    private func messageAction(_ meta: String) -> SignMessageAction {
        SignMessageAction(subject: .signMessage, walletId: "wallet", account: account(),
            meta: meta, payload: .signature(.solanaMessage(Data(meta.utf8))))
    }

    private func snapshot(_ action: SignMessageAction) -> PopupReviewSnapshot {
        PopupReviewSnapshot(reviewToken: UUID(), content: .approveMessage(action), reviewCatalog: nil, feedback: nil)
    }

    private func account(_ publicKey: String = "GS6Y8rQB8W3SWfLpQuooT1pEm7mqRKnTP1EkNKL2Xeha") -> WalletAccount {
        WalletAccount(address: publicKey, coin: .solana, derivation: .custom,
            derivationPath: "m/44'/501'/0'", publicKey: publicKey, extendedPublicKey: "")
    }

    private func transferMessage(publicKey: String, amount: UInt8) throws -> Data {
        var message = Data([1, 0, 1, 3])
        message.append(try XCTUnwrap(WalletEncoding.base58Decode(string: publicKey)))
        message.append(Data(repeating: 2, count: 32))
        message.append(Data(repeating: 0, count: 32))
        message.append(Data(repeating: 3, count: 32))
        message.append(50)
        for _ in 0..<50 {
            message.append(contentsOf: [2, 2, 0, 1, 12, 2, 0, 0, 0, amount, 0, 0, 0, 0, 0, 0, 0])
        }
        XCTAssertLessThanOrEqual(message.count + 65, Solana.maxWirePayloadLength)
        return message
    }

    private func presenter() -> PopupApprovalStatePresenter {
        PopupApprovalStatePresenter(environment: .init(
            price: { _ in nil },
            accountName: { _, _ in "Account" }, icon: { _ in nil },
            transactionValue: { _, _, _ in nil }, transactionFeeLines: { _, _, _ in [] },
            transactionDataInterpretation: { _ in nil }, solanaClusterDescription: { _, _ in "" },
            approvalSubjectTitle: { _ in "Sign message" }, transactionNotice: { _ in .init(title: "", message: "") },
            popupStrings: [:], layoutDirection: .ltr
        ), messages: .testingEnglish)
    }
}

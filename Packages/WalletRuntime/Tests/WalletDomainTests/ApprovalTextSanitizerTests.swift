import XCTest
@testable import WalletDomain

final class ApprovalTextSanitizerTests: XCTestCase {
    func testNetworkLabelsKeepTheChainIDVisibleForDuplicateAndInvisibleNames() throws {
        let endpoint = EthereumRPCEndpoint.unauthenticated(try XCTUnwrap(URL(string: "https://rpc.example")))
        func label(_ id: Int, _ name: String) -> String {
            ApprovalTextSanitizer.networkLabel(EthereumNetwork(chainId: id, name: name, symbol: "ETH",
                nativeCurrencyDecimals: 18, rpcEndpoint: endpoint, isTestnet: false, mightShowPrice: false, explorer: nil))
        }

        XCTAssertEqual(label(1, "Ethereum"), "0x1 · Ethereum")
        XCTAssertEqual(label(42, "\u{202e}Ethereum\u{2069}"), "0x2a · Ethereum")
        XCTAssertEqual(label(42, "\u{200b}"), "0x2a")
    }

    func testCombiningCharactersCannotExceedTheDisplayBudget() {
        let text = "a" + String(repeating: "\u{301}", count: 180_000)

        let sanitized = ApprovalTextSanitizer.inline(text)

        XCTAssertEqual(sanitized.unicodeScalars.count, 500)
        XCTAssertTrue(sanitized.hasSuffix("..."))
    }

    func testEscapedLineBreaksCountTowardTheDisplayBudget() {
        XCTAssertEqual(ApprovalTextSanitizer.inline("a\nb", maxLength: 4), "a\\nb")
        XCTAssertEqual(ApprovalTextSanitizer.inline("a\nbc", maxLength: 4), "a...")
        XCTAssertEqual(ApprovalTextSanitizer.inline("\u{202e}safe\u{2069}", maxLength: 4), "safe")
    }

    func testCurrencySymbolsStripControlsAndBoundMultibyteDisplayText() {
        XCTAssertEqual(ApprovalTextSanitizer.currencySymbol("\u{202e}E\nT\rH\u{2069}\u{200b}"), "ETH")
        XCTAssertEqual(ApprovalTextSanitizer.currencySymbol(String(repeating: "x", count: 64)), String(repeating: "x", count: 64))
        XCTAssertEqual(ApprovalTextSanitizer.currencySymbol(String(repeating: "🦊", count: 180_000)),
                       String(repeating: "🦊", count: 61) + "...")
    }
}

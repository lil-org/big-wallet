import XCTest
@testable import WalletDomain

final class ApprovalTextSanitizerTests: XCTestCase {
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
}

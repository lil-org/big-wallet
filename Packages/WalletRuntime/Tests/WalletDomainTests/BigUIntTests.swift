// ∅ 2026 lil org

import XCTest
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletDomain

final class BigUIntTests: XCTestCase {

    func testHexParsingAndOutput() {
        XCTAssertEqual(BigUInt(hexString: "0")?.hexString, "0")
        XCTAssertEqual(BigUInt(hexString: "0x000000")?.hexString, "0")
        XCTAssertEqual(BigUInt(hexString: "0XABCDEF")?.hexString, "abcdef")
        XCTAssertEqual(BigUInt(hexString: "ffffffffffffffff")?.description, "18446744073709551615")
        XCTAssertEqual(BigUInt(hexString: "10000000000000000")?.description, "18446744073709551616")

        let twoTo256MinusOne = String(repeating: "f", count: 64)
        XCTAssertEqual(BigUInt(hexString: twoTo256MinusOne)?.hexString, twoTo256MinusOne)

        XCTAssertNil(BigUInt(hexString: ""))
        XCTAssertNil(BigUInt(hexString: "0x"))
        XCTAssertNil(BigUInt(hexString: "0X"))
        XCTAssertNil(BigUInt(hexString: "-1"))
        XCTAssertNil(BigUInt(hexString: "0xz"))
    }

    func testDecimalParsingAndOutput() {
        XCTAssertEqual(BigUInt(decimalString: "0")?.description, "0")
        XCTAssertEqual(BigUInt(decimalString: "000001")?.description, "1")
        XCTAssertEqual(BigUInt(decimalString: "18446744073709551616")?.hexString, "10000000000000000")

        let hexSample = "123456789ABCDEFEDCBA98765432123456789ABCDEF"
        let decimalSample = "425693205796080237694414176550132631862392541400559"
        let value = BigUInt(hexString: hexSample)
        XCTAssertEqual(value?.description, decimalSample)
        XCTAssertEqual(BigUInt(decimalString: decimalSample)?.hexString, hexSample.lowercased())

        XCTAssertNil(BigUInt(decimalString: ""))
        XCTAssertNil(BigUInt(decimalString: "-1"))
        XCTAssertNil(BigUInt(decimalString: "12.3"))
        XCTAssertNil(BigUInt(decimalString: "12349A"))
    }

    func testBigEndianDataRoundTrip() {
        XCTAssertEqual(BigUInt(data: Data()).description, "0")
        XCTAssertEqual(BigUInt(data: Data([0, 0, 1])).hexString, "1")
        XCTAssertEqual(BigUInt(data: Data([0x12, 0x34, 0xab, 0xcd])).toData(), Data([0x12, 0x34, 0xab, 0xcd]))
        XCTAssertEqual(BigUInt(1).toData(minLength: 4), Data([0, 0, 0, 1]))
        XCTAssertEqual(BigUInt().toData(minLength: 2), Data([0, 0]))
    }

    func testMultiplication() {
        let sample = BigUInt(hexString: "123456789abcdef")!
        XCTAssertEqual((BigUInt() * sample).description, "0")
        XCTAssertEqual((BigUInt(2) * BigUInt(3)).description, "6")

        let fee = BigUInt(21_000) * BigUInt(decimalString: "1000000000")!
        XCTAssertEqual(fee.description, "21000000000000")
        XCTAssertEqual(fee.hexString, "1319718a5000")

        let maxUInt64Squared = BigUInt(UInt64.max) * BigUInt(UInt64.max)
        XCTAssertEqual(maxUInt64Squared.hexString, "fffffffffffffffe0000000000000001")

        let maxUInt128 = BigUInt(hexString: "ffffffffffffffffffffffffffffffff")!
        XCTAssertEqual((maxUInt128 * maxUInt128).hexString, "fffffffffffffffffffffffffffffffe00000000000000000000000000000001")
    }

    func testSubtraction() {
        XCTAssertEqual((BigUInt(7) - BigUInt(3)).description, "4")
        XCTAssertEqual((BigUInt(0x1_0000_0000) - BigUInt(1)).hexString, "ffffffff")

        let twoTo256 = BigUInt(hexString: "10000000000000000000000000000000000000000000000000000000000000000")!
        let twoTo256MinusOne = String(repeating: "f", count: 64)
        XCTAssertEqual((twoTo256 - BigUInt(1)).hexString, twoTo256MinusOne)
        XCTAssertEqual((BigUInt(hexString: twoTo256MinusOne)! - BigUInt(hexString: twoTo256MinusOne)!).description, "0")
    }

    func testEthAndGweiFormatting() {
        XCTAssertEqual(BigUInt(decimalString: "1000000000000000000")?.eth(), "1")
        XCTAssertEqual(BigUInt(decimalString: "1000000000000000000")?.eth(shortest: true), "1")
        XCTAssertEqual(BigUInt(1).eth(), "0.000000000000000001")

        let fee = BigUInt(21_000) * BigUInt(decimalString: "1000000000")!
        XCTAssertEqual(fee.eth(shortest: true), "0.000021")

        XCTAssertEqual(BigUInt(1).gwei, "0.000000001")
        XCTAssertEqual(BigUInt(decimalString: "1000000000")?.gwei, "1")
        XCTAssertEqual(BigUInt(decimalString: "1500000000")?.gwei, "1\(Locale.current.decimalSeparator ?? ".")5")
        XCTAssertEqual(BigUInt(decimalString: "2500000000000000000000000000000")?.gwei, "2500000000000000000000")

        let english = Locale(identifier: "en_US")
        let russian = Locale(identifier: "ru_RU")
        XCTAssertEqual(
            BigUInt(54_860_108).compactGwei(locale: english),
            "0.054"
        )
        XCTAssertEqual(
            BigUInt(54_860_108).compactGwei(locale: russian),
            "0,054"
        )
        XCTAssertEqual(
            BigUInt(50_000_000).compactGwei(locale: english),
            "0.05"
        )
        XCTAssertEqual(
            BigUInt(1_500_000_000).compactGwei(locale: english),
            "1.5"
        )
        XCTAssertEqual(
            BigUInt(1).compactGwei(locale: english),
            "0.000000001"
        )

        let largeBalance = BigUInt(hexString: "123456789ABCDEFEDCBA98765432123456789ABCDEF")!
        XCTAssertEqual(largeBalance.eth(shortest: true), "430000000000000000000000000000000")
    }

    func testNativeUnitsRespectCurrencyDecimalsWithoutUnderflow() throws {
        let locale = Locale(identifier: "en_US")
        for decimals in [0, 6, 8, 18, 255] {
            let unit = try XCTUnwrap(BigUInt(decimalString: "1" + String(repeating: "0", count: decimals)))
            XCTAssertEqual(unit.formattedUnits(decimals: decimals, locale: locale), "1")
            XCTAssertEqual(BigUInt().formattedUnits(decimals: decimals, locale: locale), "0")
            let smallest = decimals == 0 ? "1" : "0." + String(repeating: "0", count: decimals - 1) + "1"
            XCTAssertEqual(BigUInt(1).formattedUnits(decimals: decimals, locale: locale), smallest)
        }
        XCTAssertEqual(BigUInt(1_234_567).formattedUnits(decimals: 6, locale: locale), "1.234567")
        XCTAssertEqual(TransactionDraft.maximumUInt256.formattedUnits(decimals: 0, locale: locale),
                       "1157920892" + String(repeating: "0", count: 68))
        XCTAssertEqual(TransactionDraft.maximumUInt256.formattedUnits(decimals: 255, shortest: true, locale: locale),
                       "0." + String(repeating: "0", count: 177) + "12")
        XCTAssertEqual(BigUInt(1_000_000).unitsDouble(decimals: 6), 1)
        XCTAssertGreaterThan(BigUInt(1).unitsDouble(decimals: 255), 0)
    }

    func testExactUnitsNeverRoundTheLowDigitsOfAReview() throws {
        let english = Locale(identifier: "en_US")
        let amount = try XCTUnwrap(BigUInt(decimalString: "999999999999999999"))
        XCTAssertEqual(amount.exactUnits(decimals: 18, locale: english), "0.999999999999999999")
        XCTAssertEqual(amount.exactUnits(decimals: 0, locale: english), amount.description)
        XCTAssertEqual(BigUInt(123).exactUnits(decimals: 255, locale: english), "0." + String(repeating: "0", count: 252) + "123")
        XCTAssertEqual(BigUInt(1_000_000_001).exactUnits(decimals: 9, locale: Locale(identifier: "fr_FR")), "1,000000001")
        XCTAssertEqual(BigUInt(1_230_000).exactUnits(decimals: 6, locale: english), "1.23")
        XCTAssertEqual(BigUInt().exactUnits(decimals: 18, locale: english), "0")
    }

    func testNativeUnitsRoundHalfEvenAndCarryAcrossTheDecimalPoint() {
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(BigUInt(125).formattedUnits(decimals: 2, shortest: true, locale: locale), "1.2")
        XCTAssertEqual(BigUInt(135).formattedUnits(decimals: 2, shortest: true, locale: locale), "1.4")
        XCTAssertEqual(BigUInt(1251).formattedUnits(decimals: 3, shortest: true, locale: locale), "1.3")
        XCTAssertEqual(BigUInt(995).formattedUnits(decimals: 3, shortest: true, locale: locale), "1")
        XCTAssertEqual(BigUInt(9_999_999_999_500).formattedUnits(decimals: 6, locale: locale), "10000000")
        XCTAssertEqual(BigUInt(1_234_567).formattedUnits(decimals: 6, locale: Locale(identifier: "ru_RU")), "1,234567")
    }

    func testNativeUnitsRetainLocalizedDigits() {
        for identifier in ["ar_EG", "bn_BD"] {
            let locale = Locale(identifier: identifier)
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.minimumSignificantDigits = 1
            formatter.maximumSignificantDigits = 10
            for value in [0, 1_000_000, 1_234_567] {
                let expected = formatter.string(from: NSDecimalNumber(value: value).multiplying(byPowerOf10: -6))
                XCTAssertEqual(BigUInt(UInt64(value)).formattedUnits(decimals: 6, locale: locale), expected, identifier)
            }
        }
    }

}

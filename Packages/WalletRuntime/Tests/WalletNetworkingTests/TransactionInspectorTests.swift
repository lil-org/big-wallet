// ∅ 2026 lil org

import Foundation
import XCTest
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking

private typealias Vectors = NetworkTestVectors

@MainActor
final class TransactionInspectorTests: XCTestCase {

    func testLocalSignaturesDecodeCommonCalls() async throws {
        let inspector = TransactionInspector()
        let address = String(repeating: "1", count: 40)
        let recipient = String(repeating: "2", count: 40)
        let sender = abiWord(address)
        let target = abiWord(recipient)
        let amount = abiWord("2a")
        let vectors = [
            ("0xA9059CBB" + target + amount, "transfer(address,uint256)\n\n0x\(recipient)\n\n42"),
            ("095ea7b3" + target + amount, "approve(address,uint256)\n\n0x\(recipient)\n\n42"),
            ("0x23b872dd" + sender + target + amount, "transferFrom(address,address,uint256)\n\n0x\(address)\n\n0x\(recipient)\n\n42"),
            ("0xa22cb465" + target + abiWord("1"), "setApprovalForAll(address,bool)\n\n0x\(recipient)\n\ntrue"),
            ("0xd0e30db0", "deposit()"),
            ("0x2e1a7d4d" + amount, "withdraw(uint256)\n\n42")
        ]
        for (data, expected) in vectors {
            let label = try await inspector.interpret(data: data)
            XCTAssertEqual(label, expected)
        }
    }

    func testLocalSignaturesRequireAnExactAndValidCall() async throws {
        let inspector = TransactionInspector()
        let transfer = "0xa9059cbb" + abiWord("1") + abiWord("2")
        for data in ["", "0x", "0x123456", "0x12345678" + abiWord("1"), "0xa9059cbb", transfer + "00",
                     transfer + abiWord("3"), "0x095ea7b3" + String(repeating: "f", count: 64) + abiWord("2"),
                     "0xa22cb465" + abiWord("1") + abiWord("2"), "0x2e1a7d4d" + abiWord("z")] {
            let label = try await inspector.interpret(data: data)
            XCTAssertNil(label, data)
        }
    }

    func testCancelledLocalInterpretationDoesNotPublishALabel() async throws {
        let task = Task { @MainActor in try await TransactionInspector().interpret(data: "0xd0e30db0") }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled interpretation returned a result")
        } catch is CancellationError {}
    }

    func testPublicDecodeEnforcesSignatureResourceBoundaries() {
        let inspector = TransactionInspector()
        let data = "0x12345678" + abiWord("1")
        let tuple32 = "f(" + String(repeating: "(", count: 32) + "uint256" + String(repeating: ")", count: 32) + ")"
        XCTAssertEqual(inspector.decode(data: data, nameHex: "12345678", signature: tuple32),
                       tuple32 + "\n\n" + String(repeating: "(", count: 32) + "1" + String(repeating: ")", count: 32))
        let tuple33 = "f(" + String(repeating: "(", count: 33) + "uint256" + String(repeating: ")", count: 33) + ")"
        XCTAssertNil(inspector.decode(data: data, nameHex: "12345678", signature: tuple33))
        let arrays32 = "f(uint256" + String(repeating: "[1]", count: 32) + ")"
        XCTAssertEqual(inspector.decode(data: data, nameHex: "12345678", signature: arrays32),
                       arrays32 + "\n\n" + String(repeating: "[", count: 32) + "1" + String(repeating: "]", count: 32))
        XCTAssertNil(inspector.decode(data: data, nameHex: "12345678",
                                     signature: "f(uint256" + String(repeating: "[1]", count: 33) + ")"))
        let mixed32 = "f((uint256" + String(repeating: "[1]", count: 15) + ")" + String(repeating: "[1]", count: 16) + ")"
        XCTAssertNotNil(inspector.decode(data: data, nameHex: "12345678", signature: mixed32))
        let mixed33 = "f((uint256" + String(repeating: "[1]", count: 16) + ")" + String(repeating: "[1]", count: 16) + ")"
        XCTAssertNil(inspector.decode(data: data, nameHex: "12345678", signature: mixed33))
        let nodes1_024 = "f(" + Array(repeating: "uint256", count: 1_024).joined(separator: ",") + ")"
        let largeData = "0x12345678" + String(repeating: abiWord("1"), count: 1_024)
        XCTAssertNotNil(inspector.decode(data: largeData, nameHex: "12345678", signature: nodes1_024))
        XCTAssertNil(inspector.decode(data: largeData + abiWord("1"), nameHex: "12345678",
                                     signature: "f(" + Array(repeating: "uint256", count: 1_025).joined(separator: ",") + ")"))
        let exact = String(repeating: "a", count: 16_384 - "(uint256)".utf8.count) + "(uint256)"
        XCTAssertNotNil(inspector.decode(data: data, nameHex: "12345678", signature: exact))
        XCTAssertNil(inspector.decode(data: data, nameHex: "12345678", signature: "a" + exact))
    }

    func testEthereumPreparationDoesNotInspectContractCreationInitcode() {
        let contractCreation = TransactionDraft(from: "0x0000000000000000000000000000000000000001",
                                           to: "",
                                           nonce: nil,
                                           gasPrice: "0x1",
                                           gas: "0x5208",
                                           value: "0x",
                                           data: "0x6001600055")
        let contractCall = TransactionDraft(from: "0x0000000000000000000000000000000000000001",
                                       to: "0x0000000000000000000000000000000000000002",
                                       nonce: nil,
                                       gasPrice: "0x1",
                                       gas: "0x5208",
                                       value: "0x",
                                       data: "0x6001600055")

        XCTAssertFalse(EthereumTransactionPreparation.shouldInspect(contractCreation))
        XCTAssertTrue(EthereumTransactionPreparation.shouldInspect(contractCall))
    }

    func testMint() {
        let a = TransactionInspector().decode(data: "0x94bf804d0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000e26067c76fdbe877f48b0a8400cf5db8b47af0fe0021fb3f", nameHex: "94bf804d", signature: "mint(uint256,address)")
        XCTAssert(a?.lowercased() == "mint(uint256,address)\n\n1\n\n0xe26067c76fdbe877f48b0a8400cf5db8b47af0fe")
    }

    func testClaim() {
        let b = TransactionInspector().decode(data: "0x84bb1e42000000000000000000000000e26067c76fdbe877f48b0a8400cf5db8b47af0fe0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee000000000000000000000000000000000000000000000000000009184e72a00000000000000000000000000000000000000000000000000000000000000000c000000000000000000000000000000000000000000000000000000000000001800000000000000000000000000000000000000000000000000000000000000080ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff000000000000000000000000000000000000000000000000000009184e72a000000000000000000000000000eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000021fb3f", nameHex: "84bb1e42", signature: "claim(address,uint256,address,uint256,(bytes32[],uint256,uint256,address),bytes)")
        XCTAssertEqual(b?.lowercased(), "claim(address,uint256,address,uint256,(bytes32[],uint256,uint256,address),bytes)\n\n0xe26067c76fdbe877f48b0a8400cf5db8b47af0fe\n\n1\n\n0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\n\n10000000000000\n\n([0x0000000000000000000000000000000000000000000000000000000000000000], 115792089237316195423570985008687907853269984665640564039457584007913129639935, 10000000000000, 0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee)\n\n0x")
    }

    func testBoolAndArrayValues() {
        let boolDecoded = TransactionInspector().decode(data: WalletEncoding.hexString(Vectors.abiStaticAndDynamicBytesCall),
                                                             nameHex: "12345678",
                                                             signature: "setPayload(bool,bytes4,bytes32,bytes)")
        XCTAssertEqual(boolDecoded?.lowercased(), "setpayload(bool,bytes4,bytes32,bytes)\n\ntrue\n\n0xdeadbeef\n\n0x1111111111111111111111111111111111111111111111111111111111111111\n\n0x000102ff")

        let arrayDecoded = TransactionInspector().decode(data: WalletEncoding.hexString(Vectors.abiArrayCall),
                                                              nameHex: "abcdef01",
                                                              signature: "batch(uint256[],address[2])")
        XCTAssertEqual(arrayDecoded?.lowercased(), "batch(uint256[],address[2])\n\n[1, 2, 1000]\n\n[0x1111111111111111111111111111111111111111, 0x2222222222222222222222222222222222222222]")
    }

    func testEmptyArrayValues() {
        let emptyArrayCall = "0xeeeeeeee" +
            abiWord("20") +
            abiWord("0")
        let arrayDecoded = TransactionInspector().decode(data: emptyArrayCall,
                                                              nameHex: "eeeeeeee",
                                                              signature: "batch(uint256[])")
        XCTAssertEqual(arrayDecoded?.lowercased(), "batch(uint256[])\n\n[]")

        let emptyTupleArrayCall = "0xfeedbabe" +
            abiWord("20") +
            abiWord("40") +
            abiWord("7") +
            abiWord("0")
        let tupleDecoded = TransactionInspector().decode(data: emptyTupleArrayCall,
                                                              nameHex: "feedbabe",
                                                              signature: "submit((bytes32[],uint256))")
        XCTAssertEqual(tupleDecoded?.lowercased(), "submit((bytes32[],uint256))\n\n([], 7)")
    }

    func testDecodedArrayExpansionIsBoundedAfterSignatureValidation() {
        let inspector = TransactionInspector()
        for signature in ["f(()[1000000000])", "f(()[4096][4096])"] {
            XCTAssertNil(inspector.decode(data: "0x12345678", nameHex: "12345678", signature: signature))
        }
        let dynamic = "0x12345678" + abiWord("20") + abiWord(String(1_000_000_000, radix: 16))
        XCTAssertNil(inspector.decode(data: dynamic, nameHex: "12345678", signature: "f(()[])"))
        let aliases = "0x12345678" + abiWord("20") + abiWord("100") +
            String(repeating: abiWord("2000"), count: 256) + abiWord("100") +
            String(repeating: abiWord("1"), count: 256)
        XCTAssertNil(inspector.decode(data: aliases, nameHex: "12345678", signature: "f(uint256[][])"))
    }

    func testTupleArrayValues() {
        let tupleArrayCall = "0xaaaaaaaa" +
            abiWord("20") +
            abiWord("2") +
            abiWord("1") +
            abiWord("1111111111111111111111111111111111111111") +
            abiWord("2") +
            abiWord("2222222222222222222222222222222222222222")
        let decoded = TransactionInspector().decode(data: tupleArrayCall,
                                                          nameHex: "aaaaaaaa",
                                                          signature: "submit((uint256,address)[])")
        XCTAssertEqual(decoded?.lowercased(), "submit((uint256,address)[])\n\n[(1, 0x1111111111111111111111111111111111111111), (2, 0x2222222222222222222222222222222222222222)]")
    }

    func testStringArrayValuesKeepElementBoundaries() {
        let stringArrayCall = "0xbbbbbbbb" +
            abiWord("20") +
            abiWord("2") +
            abiWord("40") +
            abiWord("60") +
            abiWord("0") +
            abiWord("3") +
            abiBytes("612c62")
        let decoded = TransactionInspector().decode(data: stringArrayCall,
                                                          nameHex: "bbbbbbbb",
                                                          signature: "labels(string[])")
        XCTAssertEqual(decoded, "labels(string[])\n\n[\"\", \"a,b\"]")
    }

    func testMintPublic() {
        let c = TransactionInspector().decode(data: "0x161ac21f0000000000000000000000003539ac68bc96fc1f470d7739a49bbbf3d321fd5d0000000000000000000000000000a26b00c1f0df003000390027140000faa719000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010021fb3f", nameHex: "161ac21f", signature: "mintPublic(address,address,address,uint256)")
        XCTAssert(c?.lowercased() == "mintpublic(address,address,address,uint256)\n\n0x3539ac68bc96fc1f470d7739a49bbbf3d321fd5d\n\n0x0000a26b00c1f0df003000390027140000faa719\n\n0x0000000000000000000000000000000000000000\n\n1")

    }

    func testEmptyData() {
        let d = TransactionInspector().decode(data: "0x", nameHex: "", signature: "mint(uint256,address)")
        XCTAssert(d == nil)
    }

}

private func abiWord(_ hex: String) -> String {
    precondition(hex.count <= 64)
    return String(repeating: "0", count: 64 - hex.count) + hex
}

private func abiBytes(_ hex: String) -> String {
    precondition(hex.count.isMultiple(of: 2))
    let padding = (64 - hex.count % 64) % 64
    return hex + String(repeating: "0", count: padding)
}

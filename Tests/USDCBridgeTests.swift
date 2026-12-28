import Foundation
import XCTest
@testable import Big_Wallet

final class USDCBridgeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testInputPrecisionAndBounds() {
        for amount in ["", "0", "0.000000", "-1", "+1", "1e2", ".1", "1.", "1.2.3",
                       " 1", "1,000", "0.0000001", "1000000000", "1\n"] {
            XCTAssertNil(USDCBridge(fromSolana: false, evm: .base, amount: amount), amount)
        }
        XCTAssertNil(USDCBridge(fromSolana: true, evm: .solana, amount: "1"))
        XCTAssertEqual(USDCBridge(fromSolana: true, evm: .base, amount: "0.000001")?.units, 1)
        XCTAssertEqual(USDCBridge(fromSolana: true, evm: .ethereum, amount: "999999999.999999")?.units,
                       999_999_999_999_999)
        XCTAssertEqual(USDCBridge.display(1), "0.000001")
        XCTAssertEqual(USDCBridge.display(100_000_000), "100")
    }

    func testRoutesSendOnlyPublicQuoteFields() throws {
        for network in [USDCBridge.Network.base, .ethereum] {
            for fromSolana in [true, false] {
                let route = try XCTUnwrap(USDCBridge(fromSolana: fromSolana, evm: network, amount: "25.123456"))
                let source = fromSolana ? "solana" : network.rawValue.lowercased()
                let destination = fromSolana ? network.rawValue.lowercased() : "solana"
                XCTAssertEqual(route.reviewURL.absoluteString,
                               "https://www.bitpont.com/bridge/\(source)/usdc/\(destination)/usdc/")
                let request = try route.request()
                XCTAssertEqual(request.url?.absoluteString, "https://www.bitpont.com/api/v1/agent/bridge/quote")
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(request.httpBody)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(Set(json.keys), ["sourceChain", "destinationChain", "from", "to", "amount", "slippageBps"])
                XCTAssertEqual(json["amount"] as? String, "25123456")
                XCTAssertEqual(json["slippageBps"] as? Int, 50)
                XCTAssertEqual(json["sourceChain"] as? String, route.source.chainID)
                XCTAssertEqual(json["destinationChain"] as? String, route.destination.chainID)
                XCTAssertEqual(json["from"] as? String, route.source.token)
                XCTAssertEqual(json["to"] as? String, route.destination.token)
            }
        }
    }

    private func response(_ changes: [String: Any] = [:]) throws -> Data {
        let usdc = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
        let mint = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"
        var data: [String: Any] = [
            "provider": "debridge", "executable": false, "submitted": false,
            "source": ["chainId": "evm:8453", "address": usdc, "decimals": 6] as [String: Any],
            "destination": ["chainId": "solana:mainnet", "address": mint, "decimals": 6] as [String: Any],
            "amount": "100000000", "minOut": "99000000", "outAmount": "99100000", "expiresAt": 1_800_000_030_000,
            "fee": ["state": "quoted", "chainId": "evm:8453", "sourceAsset": usdc, "basis": "source-input",
                    "bps": 40, "expectedBaseUnits": "400000"] as [String: Any],
            "additionalSourceFee": ["symbol": "ETH", "decimals": 18, "amount": "1000000000000000"] as [String: Any]
        ]
        data.merge(changes) { _, value in value }
        return try JSONSerialization.data(withJSONObject: [
            "resource": "agent.bridgeQuote", "state": "available", "data": data
        ] as [String: Any])
    }

    func testFeeIsAlreadyIncludedAndSourceChargeIsSeparate() throws {
        let route = try XCTUnwrap(USDCBridge(fromSolana: false, evm: .base, amount: "100"))
        let quote = try route.preview(response(), now: now)
        XCTAssertEqual(quote.estimate, "99.1")
        XCTAssertEqual(quote.minimum, "99")
        XCTAssertEqual(quote.includedFee, "0.4")
        XCTAssertEqual(quote.extraETH, "0.001")
        let missing = try route.preview(response(["additionalSourceFee": NSNull()]), now: now)
        XCTAssertNil(missing.extraETH)
    }

    func testRejectsStaleOrInconsistentQuotes() throws {
        let route = try XCTUnwrap(USDCBridge(fromSolana: false, evm: .base, amount: "100"))
        let invalid: [[String: Any]] = [
            ["expiresAt": 1_800_000_000_000], ["expiresAt": 1_800_000_200_000],
            ["executable": true], ["submitted": true], ["provider": "unknown"],
            ["warning": "expired"], ["minOut": "0"], ["minOut": "99100001"],
            ["amount": "100"], ["outAmount": "invalid"], ["fee": NSNull()],
            ["additionalSourceFee": ["symbol": "SOL", "amount": "1", "decimals": 9] as [String: Any]]
        ]
        for change in invalid {
            let data = try response(change)
            XCTAssertThrowsError(try route.preview(data, now: now))
        }
        let other = try XCTUnwrap(USDCBridge(fromSolana: false, evm: .ethereum, amount: "100"))
        XCTAssertThrowsError(try other.preview(response(), now: now))
    }

    func testReadBodyAcceptsExactlyTheLimit() async throws {
        let bytes = AsyncStream<UInt8> { continuation in
            for _ in 0..<65_536 { continuation.yield(42) }
            continuation.finish()
        }
        let data = try await USDCBridge.readBody(bytes, expectedLength: 65_536)
        XCTAssertEqual(data, Data(repeating: 42, count: 65_536))
    }

    func testReadBodyRejectsOversizedResponses() async throws {
        for length: Int64 in [65_537, -1, 100] {
            let bytes = AsyncStream<UInt8> { continuation in
                if length <= 65_536 {
                    for _ in 0..<65_537 { continuation.yield(42) }
                }
                continuation.finish()
            }
            do {
                _ = try await USDCBridge.readBody(bytes, expectedLength: length)
                XCTFail("Accepted an oversized response")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
            }
        }
    }
}

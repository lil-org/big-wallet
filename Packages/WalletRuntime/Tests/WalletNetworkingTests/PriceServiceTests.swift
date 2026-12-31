import Foundation
import Synchronization
import XCTest
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking

@MainActor
final class PriceServiceTests: XCTestCase {
    func testOnlyEligibleReviewsRefreshTheSharedPriceBatch() async throws {
        let calls = Mutex(0)
        let clock = MetadataTestClock()
        let service = PriceService(fetchPrices: {
            let count = calls.withLock { $0 += 1; return $0 }
            if count == 2 { return nil }
            return ["ETH": Double(count), "BNB": 25]
        }, now: clock.timing.now)
        let resolver = RuntimeTestCatalog.resolver()
        let ethereum = try XCTUnwrap(resolver.network(chainId: 1))
        let bnb = try XCTUnwrap(resolver.network(chainId: 56))
        let unsupported = try XCTUnwrap(resolver.network(chainId: 25))

        await service.updateIfNeeded(for: unsupported)
        XCTAssertNil(service.forNetwork(ethereum))
        XCTAssertEqual(calls.withLock { $0 }, 0)

        await service.updateIfNeeded(for: ethereum)
        let expiry = try XCTUnwrap(service.quote(for: ethereum)?.expiresAt)
        XCTAssertEqual(expiry, clock.timing.now() + .seconds(300))
        clock.advance(by: .seconds(299))
        await service.updateIfNeeded(for: bnb)
        XCTAssertEqual(service.quote(for: bnb)?.expiresAt, expiry)
        XCTAssertEqual(service.forNetwork(ethereum), 1)
        XCTAssertEqual(service.forNetwork(bnb), 25)
        XCTAssertNil(service.forNetwork(unsupported))
        XCTAssertEqual(calls.withLock { $0 }, 1)

        clock.advance(by: .seconds(1))
        XCTAssertNil(service.quote(for: ethereum))
        await service.updateIfNeeded(for: unsupported)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        await service.updateIfNeeded(for: ethereum)
        XCTAssertNil(service.forNetwork(ethereum))
        await service.updateIfNeeded(for: ethereum)
        XCTAssertEqual(service.forNetwork(ethereum), 3)
        XCTAssertEqual(service.quote(for: ethereum)?.expiresAt, clock.timing.now() + .seconds(300))
    }

    func testPartialPriceBatchRetriesMissingSymbolAndPreservesOtherDeadlines() async throws {
        let calls = Mutex(0)
        let clock = MetadataTestClock()
        let service = PriceService(fetchPrices: {
            switch calls.withLock({ $0 += 1; return $0 }) {
            case 1: return ["ETH": 1500, "BNB": 0]
            case 2: return ["ETH": -1, "BNB": 200]
            default: return ["ETH": .infinity]
            }
        }, now: clock.timing.now)
        let resolver = RuntimeTestCatalog.resolver()
        let ethereum = try XCTUnwrap(resolver.network(chainId: 1))
        let bnb = try XCTUnwrap(resolver.network(chainId: 56))
        await service.updateIfNeeded(for: ethereum)
        XCTAssertEqual(service.forNetwork(ethereum), 1500)
        XCTAssertNil(service.forNetwork(bnb))
        let expiry = try XCTUnwrap(service.quote(for: ethereum)?.expiresAt)
        clock.advance(by: .seconds(10))
        await service.updateIfNeeded(for: bnb)
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertEqual(service.forNetwork(bnb), 200)
        XCTAssertEqual(service.forNetwork(ethereum), 1500)
        XCTAssertEqual(service.quote(for: ethereum)?.expiresAt, expiry)
        clock.advance(by: .seconds(290))
        await service.updateIfNeeded(for: ethereum)
        XCTAssertNil(service.forNetwork(ethereum))
        XCTAssertEqual(service.forNetwork(bnb), 200)
        XCTAssertEqual(calls.withLock { $0 }, 3)
    }

    func testAnUnavailableQuoteDoesNotDiscardValidQuotesInTheSameResponse() async throws {
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let resolver = RuntimeTestCatalog.resolver()
        let ethereum = try XCTUnwrap(resolver.network(chainId: 1))
        let bnb = try XCTUnwrap(resolver.network(chainId: 56))
        for unavailable in ["null", "{}", #"{"usd":null}"#, #"{"usd":"unavailable"}"#, #"{"usd":0}"#] {
            let value = 100 + unavailable.count
            let body = #"{"ethereum":{"usd":\#(value)},"binancecoin":\#(unavailable)}"#
            await update(service, data: Data(body.utf8))
            XCTAssertEqual(service.forNetwork(ethereum), Double(value))
            XCTAssertNil(service.forNetwork(bnb))
        }
    }

    func testPriceResponsesAcceptExactByteBudgetAndRejectOneExtraByte() async throws {
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        let base = "{\"ethereum\":{\"usd\":123}}"
        let exact = Data((base + String(repeating: " ", count: 65_536 - base.utf8.count)).utf8)
        await update(service, data: exact)
        XCTAssertEqual(service.forNetwork(network), 123)
        let replacement = "{\"ethereum\":{\"usd\":456}}"
        await update(service, data: Data((replacement + String(repeating: " ", count: 65_537 - replacement.utf8.count)).utf8))
        XCTAssertEqual(service.forNetwork(network), 123)
    }

    func testPriceResponsesEnforceJSONDepthAndTokenBoundaries() async throws {
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        func nested(_ count: Int, price: Int) -> Data {
            Data(("{\"ethereum\":{\"usd\":\(price)},\"ignored\":" + String(repeating: "[", count: count) + "0" + String(repeating: "]", count: count) + "}").utf8)
        }
        await update(service, data: nested(15, price: 123))
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: nested(16, price: 456))
        XCTAssertEqual(service.forNetwork(network), 123)
        func tokens(_ count: Int, price: Int) -> Data {
            Data("{\"ethereum\":{\"usd\":\(price)},\"ignored\":[\(Array(repeating: "0", count: count - 7).joined(separator: ","))]}".utf8)
        }
        await update(service, data: tokens(4_096, price: 789))
        XCTAssertEqual(service.forNetwork(network), 789)
        await update(service, data: tokens(4_097, price: 999))
        XCTAssertEqual(service.forNetwork(network), 789)
    }

    func testPriceResponsesEnforceNormalizedByteBudgetAndRejectMalformedEncoding() async throws {
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        let base = "{\"ethereum\":{\"usd\":123},\"ignored\":\"\"}"
        let remaining = 65_536 - base.utf8.count
        let suffix = String(repeating: "漢", count: remaining / 3) + String(repeating: "a", count: remaining % 3)
        let exact = "{\"ethereum\":{\"usd\":123},\"ignored\":\"\(suffix)\"}"
        XCTAssertEqual(exact.utf8.count, 65_536)
        await update(service, data: try XCTUnwrap(exact.data(using: .utf16LittleEndian)))
        XCTAssertEqual(service.forNetwork(network), 123)
        let expanded = "{\"ethereum\":{\"usd\":456},\"ignored\":\"\(suffix)a\"}"
        let utf16 = try XCTUnwrap(expanded.data(using: .utf16LittleEndian))
        XCTAssertLessThan(utf16.count, 65_536)
        XCTAssertGreaterThan(expanded.utf8.count, 65_536)
        await update(service, data: utf16)
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: Data([0xFF, 0xFE, 0x7B, 0x00, 0x00, 0xD8]))
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: Data("{\"ethereum\":{\"usd\":321}}".utf8) + Data([0xFF]))
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: try XCTUnwrap("{\"ethereum\":{\"usd\":789}}".data(using: .utf16BigEndian)))
        XCTAssertEqual(service.forNetwork(network), 789)
    }

    func testPriceFailuresPreserveLastPriceAndPermitRetry() async throws {
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        await update(service, data: Data("{\"ethereum\":{\"usd\":123}}".utf8))
        for status in [302, 404, 503] {
            await update(service, data: Data("{\"ethereum\":{\"usd\":456}}".utf8), status: status)
            XCTAssertEqual(service.forNetwork(network), 123)
        }
        await update(service, data: Data("{\"ethereum\":{\"usd\":456}}".utf8), error: URLError(.networkConnectionLost))
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: Data("not JSON".utf8))
        XCTAssertEqual(service.forNetwork(network), 123)
        await update(service, data: Data("{\"ethereum\":{\"usd\":789}}".utf8))
        XCTAssertEqual(service.forNetwork(network), 789)
    }

    func testPriceUpdatesShareRequestWhenOneCallerIsCancelled() async throws {
        let started = expectation(description: "price request started")
        let secondEntered = expectation(description: "second update entered")
        MetadataURLProtocol.configure(onStart: { started.fulfill() })
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        let first = Task { await service.updateIfNeeded(for: network) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { secondEntered.fulfill(); await service.updateIfNeeded(for: network) }
        await fulfillment(of: [secondEntered], timeout: 2)
        first.cancel()
        MetadataURLProtocol.complete(data: Data("{\"ethereum\":{\"usd\":123}}".utf8))
        await first.value
        await second.value
        XCTAssertEqual(MetadataURLProtocol.requestCount, 1)
        XCTAssertEqual(MetadataURLProtocol.stopLoadingCount, 0)
        XCTAssertEqual(service.forNetwork(network), 123)
    }

    func testPriceDeadlineReleasesSharedRequestAndAllowsFreshUpdate() async throws {
        let started = expectation(description: "price request started")
        let scheduled = expectation(description: "price deadline scheduled")
        let stopped = expectation(description: "price request stopped")
        let secondEntered = expectation(description: "second update entered")
        let sleepCount = Mutex(0)
        let clock = MetadataTestClock {
            if sleepCount.withLock({ $0 += 1; return $0 }) == 1 { scheduled.fulfill() }
        }
        MetadataURLProtocol.configure(onStart: { started.fulfill() }, onStop: { stopped.fulfill() })
        let session = makeMetadataSession()
        defer { session.invalidateAndCancel(); MetadataURLProtocol.reset() }
        let service = PriceService(urlSession: session, responsePolicy: PriceService.responsePolicy, timing: clock.timing)
        let network = try XCTUnwrap(RuntimeTestCatalog.resolver().network(chainId: 1))
        let first = Task { await service.update() }
        await fulfillment(of: [started, scheduled], timeout: 2)
        clock.advance(by: .seconds(9))
        let second = Task { secondEntered.fulfill(); await service.update() }
        await fulfillment(of: [secondEntered], timeout: 2)
        XCTAssertEqual(clock.deadlines.count, 1)
        clock.advance(by: .seconds(1))
        await first.value
        await second.value
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertNil(service.forNetwork(network))
        await update(service, data: Data("{\"ethereum\":{\"usd\":123}}".utf8))
        XCTAssertEqual(service.forNetwork(network), 123)
    }

    private func update(_ service: PriceService, data: Data, status: Int = 200, error: URLError? = nil) async {
        let started = expectation(description: "price response requested")
        MetadataURLProtocol.configure(onStart: { started.fulfill() })
        let task = Task { await service.update() }
        await fulfillment(of: [started], timeout: 2)
        MetadataURLProtocol.complete(data: data, status: status, error: error)
        await task.value
    }
}

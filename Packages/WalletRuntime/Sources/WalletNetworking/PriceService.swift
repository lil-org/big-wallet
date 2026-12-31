// ∅ 2026 lil org

import Foundation
import WalletDomain

@MainActor
public final class PriceService {
    static let responsePolicy = HTTPResponsePolicy(maximumResponseBytes: 65_536, totalTimeout: .seconds(10))
    private nonisolated static let responseLimits = NativeRPCResponseLimits(
        maximumResponseBytes: 65_536, maximumJSONDepth: 16, maximumJSONTokens: 4_096
    )

    private struct Prices: Decodable, Sendable {
        let eth: Price?
        let bnb: Price?
        let matic: Price?
        let ftm: Price?
        let avax: Price?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case eth = "ethereum"
            case bnb = "binancecoin"
            case matic = "matic-network"
            case ftm = "fantom"
            case avax = "avalanche-2"
        }
    }

    private struct Price: Decodable, Sendable {
        private enum CodingKeys: String, CodingKey { case usd }
        let usd: Double?

        init(from decoder: Decoder) {
            usd = try? decoder.container(keyedBy: CodingKeys.self).decode(Double.self, forKey: .usd)
        }
    }

    public typealias PriceFetcher = @Sendable () async -> [String: Double]?

    private let fetchPrices: PriceFetcher
    private let now: @Sendable () -> ContinuousClock.Instant
    private var quotes = [String: (usd: Double, expiresAt: ContinuousClock.Instant)]()
    private var request: (id: UUID, task: Task<[String: Double]?, Never>)?

    public convenience init(fetchPrices: @escaping PriceFetcher) {
        self.init(fetchPrices: fetchPrices, now: { .now })
    }

    init(fetchPrices: @escaping PriceFetcher, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.fetchPrices = fetchPrices
        self.now = now
    }

    public convenience init(urlSession: URLSession) {
        self.init(urlSession: urlSession, responsePolicy: Self.responsePolicy)
    }

    convenience init(urlSession: URLSession, responsePolicy: HTTPResponsePolicy, timing: HTTPResponseTiming = .live) {
        self.init(fetchPrices: { await Self.fetchPrices(using: urlSession, policy: responsePolicy, timing: timing) }, now: timing.now)
    }

    isolated deinit {
        request?.task.cancel()
    }

    public func updateIfNeeded(for network: EthereumNetwork) async {
        guard network.mightShowPrice, !Task.isCancelled, quote(for: network) == nil else { return }
        await update()
    }

    func update() async {
        let current: (id: UUID, task: Task<[String: Double]?, Never>)
        if let request {
            current = request
        } else {
            let fetchPrices = fetchPrices
            let task = Task { await fetchPrices() }
            current = (UUID(), task)
            request = current
        }
        let prices = await current.task.value
        guard request?.id == current.id else { return }
        request = nil
        guard let prices else { return }
        let expiresAt = now() + .seconds(300)
        for (symbol, usd) in prices where usd.isFinite && usd > 0 {
            quotes[symbol] = (usd, expiresAt)
        }
    }

    public func forNetwork(_ network: EthereumNetwork) -> Double? {
        quote(for: network)?.usd
    }

    public func quote(for network: EthereumNetwork) -> (usd: Double, expiresAt: ContinuousClock.Instant)? {
        guard network.mightShowPrice, let quote = quotes[network.symbol], now() < quote.expiresAt else { return nil }
        return quote
    }

    @concurrent
    private nonisolated static func fetchPrices(using session: URLSession, policy: HTTPResponsePolicy, timing: HTTPResponseTiming) async -> [String: Double]? {
        let ids = Prices.CodingKeys.allCases.map(\.rawValue).joined(separator: "%2C")
        guard let url = URL(string: "https://api.coingecko.com/api/v3/simple/price?ids=\(ids)&vs_currencies=usd") else { return nil }
        do {
            let result = try await session.responsePreservingTransportError(for: URLRequest(url: url), policy: policy, timing: timing)
            try Task.checkCancellation()
            guard result.error == nil, let data = result.data,
                  let response = result.response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let normalized = try HTTPJSONBudget.normalizedBytes(from: data, limits: responseLimits) else { return nil }
            let prices = try JSONDecoder().decode(Prices.self, from: normalized)
            return ["ETH": prices.eth?.usd, "BNB": prices.bnb?.usd, "MATIC": prices.matic?.usd, "FTM": prices.ftm?.usd, "AVAX": prices.avax?.usd].compactMapValues { $0 }
        } catch {
            return nil
        }
    }
}

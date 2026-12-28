import Foundation
import SwiftUI

struct USDCBridge: Equatable {
    enum Network: String {
        case base = "Base"
        case ethereum = "Ethereum"
        case solana = "Solana"

        var chainID: String {
            switch self {
            case .base: return "evm:8453"
            case .ethereum: return "evm:1"
            case .solana: return "solana:mainnet"
            }
        }

        var token: String {
            switch self {
            case .base: return "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
            case .ethereum: return "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
            case .solana: return "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"
            }
        }
    }

    let source: Network
    let destination: Network
    let units: UInt64

    init?(fromSolana: Bool, evm: Network, amount: String) {
        let parts = amount.split(separator: ".", omittingEmptySubsequences: false)
        guard evm != .solana, (1...2).contains(parts.count),
              (1...9).contains(parts[0].count),
              parts.count == 1 || (1...6).contains(parts[1].count),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }

        let fraction = parts.count == 2 ? String(parts[1]) : ""
        let digits = String(parts[0]) + fraction + String(repeating: "0", count: 6 - fraction.count)
        guard let value = UInt64(digits), value > 0 else { return nil }
        units = value
        source = fromSolana ? .solana : evm
        destination = fromSolana ? evm : .solana
    }

    var reviewURL: URL {
        let from = source.rawValue.lowercased()
        let to = destination.rawValue.lowercased()
        return URL(string: "https://www.bitpont.com/bridge/\(from)/usdc/\(to)/usdc/")!
    }

    func request() throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://www.bitpont.com/api/v1/agent/bridge/quote")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "sourceChain": source.chainID, "from": source.token,
            "destinationChain": destination.chainID, "to": destination.token,
            "amount": String(units), "slippageBps": 50
        ] as [String: Any])
        return request
    }

    struct Preview {
        let estimate: String
        let minimum: String
        let includedFee: String
        let extraETH: String?
        let expires: Date
    }

    private struct Response: Decodable {
        let resource, state: String
        let data: Quote

        struct Asset: Decodable {
            let chainId, address: String
            let decimals: Int

            func matches(_ network: Network) -> Bool {
                chainId == network.chainID && address == network.token && decimals == 6
            }
        }

        struct Fee: Decodable {
            let state, basis, chainId, sourceAsset, expectedBaseUnits: String
            let bps: Int
        }

        struct Extra: Decodable {
            let symbol, amount: String
            let decimals: Int
        }

        struct Quote: Decodable {
            let provider, amount, outAmount, minOut: String
            let executable, submitted: Bool
            let source, destination: Asset
            let expiresAt: Int64
            let fee: Fee
            let warning: String?
            let additionalSourceFee: Extra?
        }
    }

    func preview(_ data: Data, now: Date = Date()) throws -> Preview {
        let response = try JSONDecoder().decode(Response.self, from: data)
        let q = response.data
        let expires = Date(timeIntervalSince1970: Double(q.expiresAt) / 1000)
        guard response.resource == "agent.bridgeQuote", response.state == "available",
              q.provider == "debridge", !q.executable, !q.submitted, q.warning == nil,
              q.source.matches(source), q.destination.matches(destination),
              q.amount == String(units), expires > now, expires.timeIntervalSince(now) <= 120,
              let estimate = UInt64(q.outAmount), let minimum = UInt64(q.minOut),
              minimum > 0, minimum <= estimate,
              q.fee.state == "quoted", q.fee.basis == "source-input",
              q.fee.chainId == source.chainID, q.fee.sourceAsset == source.token,
              (0...10000).contains(q.fee.bps),
              let fee = UInt64(q.fee.expectedBaseUnits),
              fee == units * UInt64(q.fee.bps) / 10000 else { throw URLError(.badServerResponse) }

        var extraETH: String?
        if let extra = q.additionalSourceFee {
            guard source != .solana, extra.symbol == "ETH", extra.decimals == 18,
                  let amount = UInt64(extra.amount) else { throw URLError(.badServerResponse) }
            extraETH = Self.display(amount, decimals: 18)
        }
        return Preview(estimate: Self.display(estimate), minimum: Self.display(minimum),
                       includedFee: Self.display(fee), extraETH: extraETH, expires: expires)
    }

    static func display(_ value: UInt64, decimals: Int = 6) -> String {
        var text = String(value)
        if text.count <= decimals {
            text = String(repeating: "0", count: decimals + 1 - text.count) + text
        }
        text.insert(".", at: text.index(text.endIndex, offsetBy: -decimals))
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func fetch() async throws -> Preview {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request(), delegate: NoRedirect())
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let data = try await Self.readBody(bytes, expectedLength: response.expectedContentLength)
        return try preview(data)
    }

    static func readBody<S: AsyncSequence>(_ bytes: S, expectedLength: Int64) async throws -> Data
    where S.Element == UInt8 {
        let limit = 65_536
        guard expectedLength <= Int64(limit) else { throw URLError(.dataLengthExceedsMaximum) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return body
    }
}

struct USDCBridgeView: View {
    let fromSolana: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var evm = USDCBridge.Network.base
    @State private var amount = ""
    @State private var request: USDCBridge?
    @State private var result: (route: USDCBridge, preview: USDCBridge.Preview)?
    @State private var failed = false

    private var route: USDCBridge? {
        let separator = Locale.current.decimalSeparator ?? "."
        guard amount.count <= 16 else { return nil }
        let input = amount.replacingOccurrences(of: separator, with: ".")
        return USDCBridge(fromSolana: fromSolana, evm: evm, amount: input)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("EVM network", selection: $evm) {
                        Text("Base").tag(USDCBridge.Network.base)
                        Text("Ethereum").tag(USDCBridge.Network.ethereum)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("From", value: fromSolana ? "Solana" : evm.rawValue)
                    LabeledContent("To", value: fromSolana ? evm.rawValue : "Solana")
                    TextField("USDC amount", text: $amount)
                        .keyboardType(.decimalPad)
                    if !amount.isEmpty && route == nil {
                        Text("Use a positive amount with up to 9 whole and 6 decimal digits.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Mainnet only. Requesting a quote sends the networks, USDC token IDs, amount and 0.5% tolerance to Bitpont. No account address is shared.")
                }

                Section {
                    Button("Get Bitpont quote") {
                        result = nil
                        failed = false
                        request = route
                    }
                    .disabled(route == nil || request != nil)
                    if request != nil { ProgressView() }
                    if failed {
                        Text("No current quote. Check the amount or try again.")
                    }
                }

                if let result, result.route == route {
                    estimate(for: result.route, preview: result.preview)
                }
            }
            .navigationTitle("Bridge USDC")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Strings.done) { dismiss() }
                }
            }
            .onChange(of: amount) { _, _ in reset() }
            .onChange(of: evm) { _, _ in reset() }
            .task(id: request) {
                guard let request = self.request else { return }
                do {
                    let quote = try await request.fetch()
                    guard !Task.isCancelled, self.request == request else { return }
                    result = (request, quote)
                } catch {
                    guard !Task.isCancelled, self.request == request else { return }
                    failed = true
                }
                self.request = nil
            }
        }
    }

    private func estimate(for route: USDCBridge, preview: USDCBridge.Preview) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Group {
                if context.date < preview.expires {
                    Section("Estimate via deBridge") {
                        LabeledContent("Send", value: USDCBridge.display(route.units) + " USDC")
                        LabeledContent("Receive", value: preview.estimate + " USDC")
                        LabeledContent("Minimum", value: preview.minimum + " USDC")
                        LabeledContent("Bitpont fee included", value: preview.includedFee + " USDC")
                        if let eth = preview.extraETH {
                            LabeledContent("Additional source fee", value: eth + " ETH")
                        } else {
                            Text("Additional source fee unknown.")
                        }
                        LabeledContent("Expires in") {
                            Text(preview.expires, style: .timer)
                        }
                        Text("Gas is extra. Review a new quote and verify both accounts on Bitpont. Opening the site does not send funds.")
                        Link("Review on www.bitpont.com", destination: route.reviewURL)
                    }
                } else {
                    Text("Quote expired. Request a new quote.")
                }
            }
        }
    }

    private func reset() {
        request = nil
        failed = false
        result = nil
    }
}

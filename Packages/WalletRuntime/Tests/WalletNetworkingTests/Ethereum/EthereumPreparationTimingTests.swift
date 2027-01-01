import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumPreparationTimingTests: EthereumNetworkingTestCase {
    func testPreparationCancelsStalledFeeRequestAtDeadline() async throws {
        let clock = MetadataTestClock()
        let session = makeMetadataSession()
        MetadataURLProtocol.configure(onStart: {})
        defer {
            session.invalidateAndCancel()
            MetadataURLProtocol.reset()
        }
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth(),
                              waitForRetry: { XCTFail("An expired read cannot retry") })
        let preparation = EthereumTransactionPreparation(rpc: rpc, now: clock.timing.now,
            sleepUntil: clock.timing.sleepUntil, interpretTransaction: { _ in nil })
        let transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x4", gas: "0x5208", value: nil, data: "0x")
        let network = makeNetwork(chainID: 1)
        var failure: TransactionPreparationFailure?
        let task = Task {
            do {
                for try await _ in preparation.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                    XCTFail("An expired fee request cannot publish a quote or enable approval")
                }
            } catch let error as TransactionPreparationFailure {
                failure = error
            }
        }
        defer { task.cancel() }
        guard await expectEventually({ MetadataURLProtocol.requestCount == 1 && clock.deadlines.count == 1 }) else { return }
        XCTAssertEqual(clock.deadlines.first, clock.timing.now() + .seconds(30))
        clock.advance(by: .seconds(30))
        guard await expectEventually({ failure != nil && MetadataURLProtocol.stopLoadingCount == 1 }) else { return }
        try await task.value
        XCTAssertEqual(failure, .gasPriceUnavailable)
        XCTAssertEqual(MetadataURLProtocol.requestCount, 1)
    }

    func testManualNonceEditCancelsStalledNonceReadDuringGasEstimation() async throws {
        let clock = MetadataTestClock()
        let session = makeMetadataSession()
        MetadataURLProtocol.configure(onStart: {})
        defer {
            session.invalidateAndCancel()
            MetadataURLProtocol.reset()
        }
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth(),
                              waitForRetry: { XCTFail("An expired gas estimate cannot retry") })
        let preparation = EthereumTransactionPreparation(rpc: rpc, now: clock.timing.now,
            sleepUntil: clock.timing.sleepUntil, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x1", gas: "0x5208", value: nil, data: "0x")
        XCTAssertTrue(transaction.apply(.init(nonce: 2)))
        let network = makeNetwork(chainID: 1)
        var failure: TransactionPreparationFailure?
        let task = Task {
            do {
                for try await event in preparation.prepareTransaction(transaction, forceGasCheck: true, network: network) {
                    if case .gasLimit = event { XCTFail("The nonce check did not complete") }
                    if case .ready = event { XCTFail("The transaction cannot be approved without gas verification") }
                }
            } catch let error as TransactionPreparationFailure {
                failure = error
            }
        }
        defer { task.cancel() }
        let replies = [
            #"{"jsonrpc":"2.0","id":1,"result":"0x1"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"number":"0x1","baseFeePerGas":"0x64"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"baseFeePerGas":["0x64","0x6e"],"reward":[["0x2","0x4"]]}}"#
        ]
        for (index, reply) in replies.enumerated() {
            guard await expectEventually({ MetadataURLProtocol.requestCount == index + 1 }) else { return }
            MetadataURLProtocol.complete(data: Data(reply.utf8))
        }
        guard await expectEventually({ MetadataURLProtocol.requestCount == 4 }) else { return }
        clock.advance(by: .seconds(30))
        guard await expectEventually({ failure != nil && MetadataURLProtocol.stopLoadingCount == 1 }) else { return }
        try await task.value
        XCTAssertEqual(failure, .gasEstimationFailed)
        XCTAssertEqual(MetadataURLProtocol.requestCount, 4)
    }

    func testGasEstimateAtDeadlineCannotStartConfirmationOrPublishGas() async throws {
        let network = makeNetwork(chainID: 1)
        let transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x1", value: nil, data: "0x")
        for pass in [1, 2] {
            let clock = TestClock()
            let rpc = makeEIP1559RPCStub()
            rpc.onGasEstimate = { _ in clock.advance(by: pass == 1 ? 30_000_000_000 : 15_000_000_000) }
            let preparation = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
            do {
                for try await event in preparation.prepareTransaction(transaction, forceGasCheck: true, network: network) {
                    if case .gasLimit = event { XCTFail("An expired estimate must not publish a gas limit") }
                    if case .ready = event { XCTFail("An expired estimate must not enable approval") }
                }
                XCTFail("Expected a retryable gas estimation failure")
            } catch let error as TransactionPreparationFailure {
                XCTAssertEqual(error, .gasEstimationFailed)
            }
            XCTAssertEqual(rpc.estimateGasCallCount, pass)
        }
    }

    func testChangedNoncePreflightSharesOneDeadlineAcrossBothGasEstimates() async throws {
        let clock = MetadataTestClock()
        let rpc = EthereumPreparationRPCStub(nonceResult: .success("0x2"), defersEstimateGasCompletions: true)
        let preparation = EthereumTransactionPreparation(rpc: rpc, now: clock.timing.now,
            sleepUntil: clock.timing.sleepUntil, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", value: nil, data: "0x", preparedFee: .legacy(gasPrice: 100))
        transaction.setSuggestedNonce("0x1")
        transaction.estimatedGasLimit = "0x5208"
        let network = makeNetwork(chainID: 1)
        var result: TransactionFeePreflightResult?
        let task = Task { result = try await preparation.preflightTransactionFee(transaction, network: network) }
        defer { task.cancel(); rpc.completeNextEstimateGas() }
        guard await expectEventually({ rpc.estimateGasCallCount == 1 }) else { return }
        clock.advance(by: .seconds(20))
        rpc.completeNextEstimateGas()
        guard await expectEventually({ rpc.estimateGasCallCount == 2 }) else { return }
        clock.advance(by: .seconds(10))
        guard await expectEventually({ result != nil }) else { return }
        try await task.value
        guard case .nonceChanged(let nonce, _, let gas, nil) = result else {
            return XCTFail("The changed nonce must return to review even if the gas RPC ignores cancellation")
        }
        XCTAssertEqual(nonce, 2)
        XCTAssertNil(gas)
    }

    func testPreflightCancelsStalledNonceAndFeeLookupsAtDeadline() async throws {
        let network = makeNetwork(chainID: 1)
        for stallNonce in [true, false] {
            let clock = MetadataTestClock()
            let rpc = makeEIP1559RPCStub()
            let suspended = TestDeferred<Void>()
            if stallNonce { rpc.onNonceLookup = { try await suspended.value() } }
            else { rpc.onLatestBlock = { try await suspended.value() } }
            let preparation = EthereumTransactionPreparation(rpc: rpc, now: clock.timing.now,
                sleepUntil: clock.timing.sleepUntil, interpretTransaction: { _ in nil })
            var transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x4", gas: "0x5208", value: nil, data: "0x",
                                          preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
            if stallNonce { transaction.setSuggestedNonce("0x4") }
            let task = Task { try await preparation.preflightTransactionFee(transaction, network: network) }
            defer { task.cancel(); suspended.resolve(.success(())) }
            guard await expectEventually({ clock.deadlines.count == 1 && (stallNonce ? rpc.nonceCallCount : rpc.latestBlockCallCount) == 1 })
            else { return }
            clock.advance(by: .seconds(30))
            guard await expectEventually({ suspended.isCancelled }) else { return }
            switch (stallNonce, try await task.value) {
            case (true, .nonceUnavailable(let estimate)), (false, .unavailable(let estimate)):
                XCTAssertFalse(estimate.lookupWasTimely)
                XCTAssertNil(estimate.info)
                XCTAssertFalse(estimate.carriesBaseFeeData)
            default: XCTFail("The timed-out lookup must offer an inline retry")
            }
            XCTAssertEqual(rpc.chainIDCallCount, stallNonce ? 0 : 1)
            XCTAssertEqual(rpc.feeHistoryCallCount, 0)
        }
    }

    func testPreflightRefreshDeadlineDoesNotWaitForUncooperativeRPC() async throws {
        let clock = MetadataTestClock()
        let rpc = makeEIP1559RPCStub(nonceResult: .success("0x4"))
        let nonce = TestDeferred<Void>()
        let suspended = TestGate<Void>()
        let cancellation = Mutex(false)
        rpc.onNonceLookup = {
            if rpc.nonceCallCount == 1 { clock.advance(by: .seconds(20)); return }
            try await nonce.value()
        }
        rpc.onLatestBlock = {
            if rpc.latestBlockCallCount == 1 { clock.advance(by: .seconds(10)); return }
            await withTaskCancellationHandler {
                await suspended.wait()
            } onCancel: {
                cancellation.withLock { $0 = true }
            }
        }
        let preparation = EthereumTransactionPreparation(rpc: rpc, now: clock.timing.now,
            sleepUntil: clock.timing.sleepUntil, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                      preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
        transaction.setSuggestedNonce("0x4")
        let network = makeNetwork(chainID: 1)
        var result: TransactionFeePreflightResult?
        let task = Task { result = try await preparation.preflightTransactionFee(transaction, network: network) }
        defer {
            nonce.resolve(.success(()))
            suspended.resolve(())
            task.cancel()
            rpc.onNonceLookup = nil
            rpc.onLatestBlock = nil
        }
        guard await expectEventually({ rpc.nonceCallCount == 2 && rpc.latestBlockCallCount == 2 }) else { return }
        clock.advance(by: .seconds(30))
        guard await expectEventually({ result != nil && nonce.isCancelled && cancellation.withLock { $0 } }) else { return }
        try await task.value
        guard case .nonceUnavailable(let estimate) = result else { return XCTFail("The refresh must expire") }
        XCTAssertFalse(estimate.lookupWasTimely)
        XCTAssertEqual(rpc.feeHistoryCallCount, 1)
    }

    func testPreflightReadsFeesAfterSlowNonceAndRechecksTheNonceAtMostOnce() async throws {
        let clock = TestClock()
        let rpc = makeEIP1559RPCStub(nonceResult: .success("0x1"))
        let network = makeNetwork(chainID: 1, rpcURL: rpcURL + "/preflight-freshness")
        let ethereum = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227), feeSource: .dapp)
        transaction.setSuggestedNonce("0x1")
        rpc.onNonceLookup = {
            XCTAssertEqual(rpc.latestBlockCallCount, 0)
            clock.advance(by: 31_000_000_000)
            rpc.latestBlockResult = .success(.init(number: "0x1", baseFeeField: .encoded("0x12c")))
            rpc.feeHistoryResult = .success(.init(baseFeePerGas: self.fullBaseFees(current: "0x12c", next: "0x136"),
                                                 reward: self.fullRewards(["0x2", "0x4"])))
        }
        defer { rpc.onNonceLookup = nil }
        guard case .userControlledUnsafe = try await ethereum.preflightTransactionFee(transaction, network: network) else {
            return XCTFail("The later fee quote must catch the higher base fee")
        }
        XCTAssertEqual(rpc.nonceCallCount, 1)

        rpc.onNonceLookup = { if rpc.nonceCallCount == 2 { clock.advance(by: 31_000_000_000) } }
        let refreshStartedAt = clock.instant.advanced(by: .seconds(33))
        rpc.onLatestBlock = { if rpc.latestBlockCallCount == 2 { clock.advance(by: 2_000_000_000) } }
        defer { rpc.onLatestBlock = nil }
        transaction.replacePreparedFee(.eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 700), provenance: .init(maxFeePerGas: .dapp))
        guard case .safe(_, let refreshedAt) = try await ethereum.preflightTransactionFee(transaction, network: network) else {
            return XCTFail("A quick nonce recheck and fresh fees should allow approval")
        }
        XCTAssertEqual(refreshedAt, refreshStartedAt)
        XCTAssertEqual(rpc.nonceCallCount, 3)
        XCTAssertEqual(rpc.latestBlockCallCount, 3)

        let nonceObservedAt = clock.instant
        rpc.onNonceLookup = { clock.advance(by: 3_000_000_000) }
        guard case .safe(_, let observedAt) = try await ethereum.preflightTransactionFee(transaction, network: network) else {
            return XCTFail("Expected a fresh nonce and fee quote")
        }
        XCTAssertEqual(observedAt, nonceObservedAt)
    }

    func testManualNonceRequiresFeeQuoteBeforeDecisionDeadline() async throws {
        let deadline: UInt64 = 30_000_000_000
        let network = makeNetwork(chainID: 1)
        let transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x4", gas: "0x5208", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
        for elapsed in [deadline - 1, deadline, deadline + 1] {
            let clock = TestClock()
            let feeObservedAt = clock.instant
            let rpc = makeEIP1559RPCStub()
            rpc.onLatestBlock = { clock.advance(by: elapsed) }
            let ethereum = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
            let result = try await ethereum.preflightTransactionFee(transaction, network: network)
            if elapsed < deadline {
                guard case .safe(_, let observedAt) = result else { return XCTFail("A fresh fee quote must permit approval") }
                XCTAssertEqual(observedAt, feeObservedAt)
            } else {
                guard case .unavailable = result else { return XCTFail("An expired fee quote must stop approval") }
            }
            XCTAssertEqual(rpc.nonceCallCount, 0)
        }
    }

    func testPreparationFeeObservationMeasuresOnlyTheFeeLookup() async throws {
        let deadline: UInt64 = 30_000_000_000
        let network = makeNetwork(chainID: 1)
        for elapsed in [deadline - 1, deadline, deadline + 1] {
            let timely = elapsed < deadline
            let transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x4", gas: "0x5208", value: nil, data: "0x",
                                          preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: timely ? 227 : 10),
                                          feeSource: elapsed == deadline ? .dapp : .automatic)
            let clock = TestClock()
            let rpc = makeEIP1559RPCStub()
            rpc.onLatestBlock = { clock.advance(by: elapsed) }
            rpc.onGasEstimate = { _ in clock.advance(by: 10_000_000_000) }
            let ethereum = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
            var quote: GasEstimate?
            var ready = false
            var resolvedFee = false
            var failure: TransactionPreparationFailure?
            do {
                for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: true, network: network) {
                    if case .feeEstimate(let estimate) = event { quote = estimate }
                    if case .resolvedFee = event { resolvedFee = true }
                    if case .ready = event { ready = true }
                }
            } catch let error as TransactionPreparationFailure {
                failure = error
            }
            XCTAssertEqual(ready, timely)
            XCTAssertEqual(rpc.estimateGasCallCount, timely ? 2 : 0)
            if timely {
                XCTAssertTrue(try XCTUnwrap(quote).hasFeeObservation(for: transaction, on: network))
                XCTAssertNil(failure)
            } else {
                XCTAssertNil(quote)
                XCTAssertFalse(resolvedFee)
                XCTAssertEqual(failure, .gasPriceUnavailable)
            }
        }
    }

    func testPreflightDoesNotRefreshAnExpiredInitialFeeQuote() async throws {
        for source: TransactionFeeSource in [.dapp, .automatic] {
            let clock = TestClock()
            let rpc = makeEIP1559RPCStub(nonceResult: .success("0x1"))
            rpc.onLatestBlock = { clock.advance(by: 31_000_000_000) }
            let ethereum = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
            var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                          preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 10), feeSource: source)
            transaction.setSuggestedNonce("0x1")
            guard case .unavailable(let quote) = try await ethereum.preflightTransactionFee(transaction, network: makeNetwork(chainID: 1)) else {
                return XCTFail("An expired initial fee quote requires a fee retry")
            }
            assertExpiredFeeQuote(quote)
            XCTAssertEqual(rpc.nonceCallCount, 1)
            XCTAssertEqual(rpc.latestBlockCallCount, 1)
        }
    }

    private func assertExpiredFeeQuote(_ quote: GasEstimate, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(quote.lookupWasTimely, file: file, line: line)
        XCTAssertFalse(quote.carriesBaseFeeData, file: file, line: line)
        XCTAssertNil(quote.info, file: file, line: line)
        XCTAssertNil(quote.gasPrice, file: file, line: line)
        XCTAssertNil(quote.suggestedFee(for: .automatic), file: file, line: line)
        XCTAssertEqual(quote.endpointChainID, 1, file: file, line: line)
    }

    func testPreflightRefreshesTheNonceAndFeeConcurrentlyAndUsesTheRefreshedQuote() async throws {
        enum Outcome { case safe, unsafe, nonceChanged, nonceExpired, feeExpired }
        let scenarios: [(UInt64, UInt64, Outcome)] = [
            (20, 10, .safe), (20, 10, .unsafe), (20, 10, .nonceChanged), (30, 10, .nonceExpired), (10, 30, .feeExpired)
        ]
        let second: UInt64 = 1_000_000_000
        let network = makeNetwork(chainID: 1)
        var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                      preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227), feeSource: .dapp)
        transaction.setSuggestedNonce("0x1")
        for (nonceSeconds, feeSeconds, outcome) in scenarios {
            let clock = TestClock()
            let lastClockRead = Mutex(clock.instant)
            let rpc = makeEIP1559RPCStub(nonceResult: .success("0x1"))
            rpc.onNonceLookup = {
                if rpc.nonceCallCount == 1 {
                    clock.advance(by: 20 * second)
                    return
                }
                guard rpc.nonceCallCount == 2 else { throw StubError.expected }
                if outcome == .nonceChanged { rpc.nonceResult = .success("0x2") }
                try await clock.sleep(for: nonceSeconds * second)
            }
            rpc.onLatestBlock = {
                if rpc.latestBlockCallCount == 1 {
                    clock.advance(by: 10 * second)
                    return
                }
                guard rpc.latestBlockCallCount == 2 else { throw StubError.expected }
                let base = outcome == .unsafe || outcome == .feeExpired ? "0x100" : "0x80"
                rpc.latestBlockResult = .success(.init(number: "0x2", baseFeeField: .encoded(base)))
                rpc.feeHistoryResult = .success(.init(baseFeePerGas: self.fullBaseFees(current: base, next: base),
                                                     reward: self.fullRewards(["0x2", "0x4"])))
                try await clock.sleep(for: feeSeconds * second)
            }
            let ethereum = EthereumTransactionPreparation(rpc: rpc, now: {
                let instant = clock.instant
                lastClockRead.withLock { $0 = instant }
                return instant
            }, interpretTransaction: { _ in nil })
            let task = Task { try await ethereum.preflightTransactionFee(transaction, network: network) }
            defer {
                task.cancel()
                rpc.onNonceLookup = nil
                rpc.onLatestBlock = nil
            }
            guard await expectEventually({ clock.registrations.count == 2 }) else { return }
            let refreshStartedAt = clock.instant
            XCTAssertEqual(Set(clock.registrations.map(\.startedAt)), [clock.uptimeNanoseconds])
            let earlier = min(nonceSeconds, feeSeconds)
            clock.advance(by: earlier * second)
            if nonceSeconds < feeSeconds {
                guard await expectEventually({ lastClockRead.withLock { $0 } == clock.instant }) else { return }
            } else {
                guard await expectEventually({ rpc.feeHistoryCallCount == 2 }) else { return }
            }
            clock.advance(by: (max(nonceSeconds, feeSeconds) - earlier) * second)
            let result = try await task.value
            switch (outcome, result) {
            case (.safe, .safe(let quote, let observedAt)):
                XCTAssertEqual(quote.nextBaseFee, 128)
                XCTAssertEqual(observedAt, refreshStartedAt)
            case (.unsafe, .userControlledUnsafe(let quote)):
                XCTAssertEqual(quote.nextBaseFee, 256)
            case (.nonceChanged, .nonceChanged(let nonce, let quote, _, nil)):
                XCTAssertEqual(nonce, 2)
                XCTAssertEqual(quote.nextBaseFee, 128)
            case (.nonceExpired, .nonceUnavailable(let quote)), (.feeExpired, .unavailable(let quote)):
                assertExpiredFeeQuote(quote)
            default: XCTFail("Unexpected concurrent preflight result for \(outcome)")
            }
            XCTAssertEqual(rpc.nonceCallCount, 2)
            XCTAssertEqual(rpc.latestBlockCallCount, 2)
        }
    }

    func testPreparationPublishesOnlyATimelyAutomaticNonce() async throws {
        let deadline: UInt64 = 30_000_000_000
        let network = makeNetwork(chainID: 1)
        let transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                      preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
        for elapsed in [deadline - 1, deadline, deadline + 1] {
            let clock = TestClock()
            let rpc = makeEIP1559RPCStub(nonceResult: .success("0x1"))
            var receivedFee = false
            rpc.onNonceLookup = {
                guard await expectEventually({ receivedFee }) else { throw StubError.expected }
                clock.advance(by: elapsed)
            }
            let ethereum = EthereumTransactionPreparation(rpc: rpc, now: { clock.instant }, interpretTransaction: { _ in nil })
            var nonce: String?
            var ready = false
            var failure: TransactionPreparationFailure?
            do {
                for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                    if case .feeEstimate = event { receivedFee = true }
                    if case .nonce(let number) = event { nonce = number }
                    if case .ready = event { ready = true }
                }
            } catch let error as TransactionPreparationFailure {
                failure = error
            }
            XCTAssertEqual(nonce, elapsed < deadline ? "0x1" : nil)
            XCTAssertEqual(ready, elapsed < deadline)
            XCTAssertEqual(failure, elapsed < deadline ? nil : .nonceUnavailable)
            XCTAssertEqual(rpc.nonceCallCount, 1)
        }
    }
}

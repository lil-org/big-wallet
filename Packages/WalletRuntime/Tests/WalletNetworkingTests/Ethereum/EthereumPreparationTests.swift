import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumPreparationTests: EthereumNetworkingTestCase {
    func testNativeBalanceRequestPolicySkipsTempoNetworks() async throws {
        let rpc = EthereumCoreRPCStub()
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let fixtures: [(chainID: Int, requestsBalance: Bool)] = [
            (4_217, false), (31_318, false), (42_429, false), (42_431, false),
            (EthereumNetwork.ethMainnetChainId, true), (999_999, true)
        ]
        for fixture in fixtures {
            let initialCallCount = rpc.balanceCallCount
            let balance = try await ethereum.getBalance(
                network: makeNetwork(chainID: fixture.chainID),
                address: "0x0000000000000000000000000000000000000001"
            )
            XCTAssertEqual(rpc.balanceCallCount, initialCallCount + (fixture.requestsBalance ? 1 : 0))
            XCTAssertEqual(balance, fixture.requestsBalance ? BigUInt(0) : nil)
        }
        XCTAssertEqual(rpc.balanceCallCount, 2)
    }

    func testEthereumPreparationReportsNonceFailure() async {
        let gasPriceRelease = TestDeferred<Void>()
        defer { gasPriceRelease.resolve(.success(())) }
        let rpc = EthereumPreparationRPCStub(
            nonceResult: .failure(StubError.expected),
            gasPriceRelease: gasPriceRelease
        )

        await assertSinglePreparationFailure(
            using: rpc,
            transaction: TransactionDraft(
                from: "0x0",
                to: "",
                value: nil,
                data: "0x"
            ),
            expectedFailure: .nonceUnavailable
        )

        XCTAssertEqual(rpc.nonceCallCount, 1)
        XCTAssertLessThanOrEqual(rpc.gasPriceCallCount, 1, "Nonce failure may cancel fee discovery before its gas-price request.")
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testEthereumPreparationReportsGasPriceFailure() async {
        let rpc = EthereumPreparationRPCStub(
            gasPriceResult: .failure(StubError.expected)
        )

        await assertSinglePreparationFailure(
            using: rpc,
            transaction: TransactionDraft(
                from: "0x0",
                to: "",
                nonce: "0x1",
                value: nil,
                data: "0x"
            ),
            expectedFailure: .gasPriceUnavailable
        )

        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testEthereumPreparationReportsFirstGasEstimateFailure() async {
        let rpc = EthereumPreparationRPCStub(
            estimateGasResults: [.failure(StubError.expected)]
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

        await assertSinglePreparationFailure(
            using: rpc,
            transaction: transaction,
            expectedFailure: .gasEstimationFailed
        )

        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 1)
    }

    func testEthereumPreparationReportsSecondGasEstimateFailure() async {
        let rpc = EthereumPreparationRPCStub(
            estimateGasResults: [
                .success("0x5208"),
                .failure(StubError.expected)
            ]
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

        await assertSinglePreparationFailure(
            using: rpc,
            transaction: transaction,
            expectedFailure: .gasEstimationFailed
        )

        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 2)
    }

    func testEthereumPreparationRejectsZeroOrOversizedGasEstimates() async {
        for invalidGas in [
            "0x0",
            "0x00",
            "0x" + String(repeating: "f", count: 65),
        ] {
            let rpc = EthereumPreparationRPCStub(
                estimateGasResults: [.success(invalidGas)]
            )
            var transaction = TransactionDraft(
                from: "0x0",
                to: "",
                value: nil,
                data: "0x"
            )
            transaction.nonce = "0x1"
            transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

            await assertSinglePreparationFailure(
                using: rpc,
                transaction: transaction,
                expectedFailure: .gasEstimationFailed
            )
            XCTAssertEqual(rpc.estimateGasCallCount, 1)
        }

        let secondEstimateZeroRPC = EthereumPreparationRPCStub(
            estimateGasResults: [
                .success("0x5208"),
                .success("0x0"),
            ]
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

        await assertSinglePreparationFailure(
            using: secondEstimateZeroRPC,
            transaction: transaction,
            expectedFailure: .gasEstimationFailed
        )
        XCTAssertEqual(secondEstimateZeroRPC.estimateGasCallCount, 2)
    }

    func testEthereumPreparationReportsConcurrentFailuresOnlyOnce() async {
        let rpc = EthereumPreparationRPCStub(
            nonceResult: .failure(StubError.expected), gasPriceResult: .failure(StubError.expected))
        let transaction = TransactionDraft(from: "0x0", to: "", value: nil, data: "0x")
        do {
            for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(
                transaction, forceGasCheck: false, network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId))
            {
                if case .ready = event { XCTFail("Concurrent RPC failures cannot produce approval readiness") }
            }
            XCTFail("Expected preparation failure")
        } catch {
            let failure = error as? TransactionPreparationFailure
            XCTAssertTrue(failure == .nonceUnavailable || failure == .gasPriceUnavailable)
        }
        XCTAssertLessThanOrEqual(rpc.nonceCallCount, 1)
        XCTAssertLessThanOrEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testEthereumPreparationKeepsPublishingSuccessfulUpdates() async {
        let rpc = EthereumPreparationRPCStub()
        let publishedUpdate = expectation(description: "published preparation update")
        publishedUpdate.expectedFulfillmentCount = 3
        let terminalSuccess = expectation(
            description: "preparation reached terminal success"
        )
        let additionalTerminalResult = expectation(
            description: "preparation did not terminate more than once"
        )
        additionalTerminalResult.isInverted = true
        var latestTransaction: TransactionDraft?
        var terminalResultCount = 0

        Task { @MainActor in
            await observePreparation(
                TransactionDraft(
                    from: "0x0",
                    to: "",
                    value: nil,
                    data: "0x"
                ),
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId),
                onUpdate: { transaction in
                    XCTAssertTrue(Thread.isMainThread)
                    latestTransaction = transaction
                    publishedUpdate.fulfill()
                },
                completion: { result in
                    XCTAssertTrue(Thread.isMainThread)
                    terminalResultCount += 1
                    if terminalResultCount > 1 {
                        additionalTerminalResult.fulfill()
                    }
                    guard case .success(let transaction) = result else {
                        XCTFail("Expected terminal preparation success, got \(result)")
                        return
                    }
                    latestTransaction = transaction
                    terminalSuccess.fulfill()
                }
            )
        }

        await fulfillment(
            of: [
                publishedUpdate,
                terminalSuccess,
                additionalTerminalResult,
            ],
            timeout: 0.2
        )
        XCTAssertEqual(terminalResultCount, 1)
        XCTAssertEqual(latestTransaction?.nonce, "0x1")
        XCTAssertEqual(latestTransaction?.gasPrice, "0x64")
        XCTAssertEqual(latestTransaction?.gas, "0x5208")
        XCTAssertEqual(rpc.nonceCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 2)
    }

    func testContractCreationEstimatesGasOnlyAfterNonceAndFeeAreKnown() async throws {
        for feesArriveFirst in [true, false] {
            let release = TestDeferred<Void>()
            let firstUpdate = expectation(description: feesArriveFirst ? "fee resolved" : "nonce resolved")
            let rpc = EthereumPreparationRPCStub(
                nonceRelease: feesArriveFirst ? release : nil,
                gasPriceRelease: feesArriveFirst ? nil : release
            )
            let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
            let transaction = TransactionDraft(from: "0x0000000000000000000000000000000000000001", to: "", value: nil, data: "0x60")
            let network = makeNetwork(chainID: 1, rpcURL: rpcURL + "/creation-order")
            let consumer = Task {
                var events = [String]()
                for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                    switch event {
                    case .nonce:
                        events.append("nonce")
                        if !feesArriveFirst { firstUpdate.fulfill() }
                    case .resolvedFee:
                        events.append("fee")
                        if feesArriveFirst { firstUpdate.fulfill() }
                    case .gasLimit: events.append("gas")
                    case .ready: events.append("ready")
                    case .interpretation, .feeEstimate: break
                    }
                }
                return events
            }
            await fulfillment(of: [firstUpdate], timeout: 2)
            XCTAssertTrue(rpc.gasTransactions.isEmpty)
            release.resolve(.success(()))
            let events = try await consumer.value
            XCTAssertEqual(events, feesArriveFirst ? ["fee", "nonce", "gas", "ready"] : ["nonce", "fee", "gas", "ready"])
            XCTAssertEqual(rpc.gasTransactions.map(\.nonce), ["0x1", "0x1"])
            XCTAssertEqual(rpc.gasTransactions.map(\.gasPrice), ["0x64", "0x64"])
            XCTAssertEqual(rpc.gasTransactions.map(\.gas), [nil, "0x5208"])
        }
    }

    func testEthereumPreparationEmitsReadyOnlyOnce() async throws {
        let rpc = EthereumPreparationRPCStub()
        var readyCount = 0
        let transaction = TransactionDraft(from: "0x0", to: "", value: nil, data: "0x")
        for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(
            transaction, forceGasCheck: false, network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId))
        {
            if case .ready = event { readyCount += 1 }
        }
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(rpc.nonceCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 2)
    }

    func testCancellingEthereumPreparationPreventsSecondGasEstimate() async {
        let firstEstimateStarted = expectation(
            description: "first gas estimate started"
        )
        let unexpectedUpdate = expectation(
            description: "cancelled preparation emitted no update"
        )
        unexpectedUpdate.isInverted = true
        let unexpectedCompletion = expectation(
            description: "cancelled preparation did not complete"
        )
        unexpectedCompletion.isInverted = true
        let rpc = EthereumPreparationRPCStub(
            defersEstimateGasCompletions: true
        )
        rpc.onEstimateGasCall = {
            firstEstimateStarted.fulfill()
        }
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

        let cancellation = Task { @MainActor in
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId),
                forceGasCheck: true,
                onUpdate: { _ in
                    unexpectedUpdate.fulfill()
                },
                completion: { _ in
                    unexpectedCompletion.fulfill()
                }
            )
        }

        await fulfillment(of: [firstEstimateStarted], timeout: 2)
        cancellation.cancel()
        rpc.completeNextEstimateGas()

        await fulfillment(
            of: [unexpectedUpdate, unexpectedCompletion],
            timeout: 0.5
        )
        XCTAssertTrue(cancellation.isCancelled)
        XCTAssertEqual(rpc.estimateGasCallCount, 1)
    }

    func testEthereumPreparationRefreshesFeeForOtherwiseReadyTransaction() async {
        let rpc = EthereumPreparationRPCStub()
        let terminalSuccess = expectation(
            description: "ready transaction completed"
        )
        let unexpectedUpdate = expectation(
            description: "ready transaction emitted no partial update"
        )
        unexpectedUpdate.isInverted = true
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)
        transaction.gas = "0x5208"
        var didReturnFromPrepare = false

        Task { @MainActor in
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId),
                onUpdate: { _ in
                    unexpectedUpdate.fulfill()
                },
                completion: { result in
                    XCTAssertTrue(Thread.isMainThread)
                    XCTAssertTrue(didReturnFromPrepare)
                    guard case .success(let prepared) = result else {
                        XCTFail("Expected terminal preparation success")
                        return
                    }
                    XCTAssertEqual(prepared.id, transaction.id)
                    terminalSuccess.fulfill()
                }
            )
        }
        didReturnFromPrepare = true

        await fulfillment(
            of: [terminalSuccess, unexpectedUpdate],
            timeout: 0.2
        )
        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testEthereumPreparationDoesNotWaitForInspectionAndPublishesLateResult() async {
        let rpc = EthereumPreparationRPCStub()
        let terminalSuccess = expectation(
            description: "preparation completed without inspection"
        )
        let additionalTerminalResult = expectation(
            description: "inspection did not redeliver terminal result"
        )
        additionalTerminalResult.isInverted = true
        let lateInspectionUpdate = expectation(
            description: "late inspection remained a partial update"
        )
        let inspection = TestDeferred<String?>()
        var terminalResultCount = 0
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x12345678"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)
        transaction.gas = "0x5208"
        let ethereum = EthereumTransactionPreparation(
            rpc: rpc,
            interpretTransaction: { _ in try await inspection.value() }
        )

        Task { @MainActor in
            await observePreparation(
                transaction,
                using: ethereum,
                network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId),
                onUpdate: { updated in
                    if updated.interpretation == "late interpretation" {
                        lateInspectionUpdate.fulfill()
                    }
                },
                completion: { result in
                    terminalResultCount += 1
                    guard terminalResultCount == 1 else {
                        additionalTerminalResult.fulfill()
                        return
                    }
                    guard case .success = result else {
                        XCTFail("Expected terminal preparation success")
                        return
                    }
                    terminalSuccess.fulfill()
                }
            )
        }

        await fulfillment(of: [terminalSuccess], timeout: 0.2)
        inspection.resolve(.success("late interpretation"))
        await fulfillment(
            of: [lateInspectionUpdate, additionalTerminalResult],
            timeout: 0.2
        )
        XCTAssertEqual(terminalResultCount, 1)
        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testEthereumForcedPreparationRechecksPrefilledGasBeforeSuccess() async {
        let rpc = EthereumPreparationRPCStub()
        let terminalSuccess = expectation(
            description: "forced preparation completed"
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "",
            value: nil,
            data: "0x"
        )
        transaction.nonce = "0x1"
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)
        transaction.gas = "0xc350"

        Task { @MainActor in
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId),
                forceGasCheck: true,
                completion: { result in
                    guard case .success(let prepared) = result else {
                        XCTFail("Expected terminal preparation success")
                        return
                    }
                    XCTAssertEqual(prepared.gas, "0x5208")
                    terminalSuccess.fulfill()
                }
            )
        }

        await fulfillment(of: [terminalSuccess], timeout: 0.2)
        XCTAssertEqual(rpc.nonceCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 2)
    }

    func testEthereumPreparationRejectsMalformedNonceResponse() async {
        for nonce in ["0x" + String(repeating: "f", count: 65), "0xffffffffffffffff", "0x10000000000000000"] {
            let rpc = EthereumPreparationRPCStub(nonceResult: .success(nonce))
            await assertSinglePreparationFailure(
                using: rpc,
                transaction: TransactionDraft(from: "0x0", to: "", value: nil, data: "0x"),
                expectedFailure: .nonceUnavailable
            )
        }
    }

    private func assertSinglePreparationFailure(
        using rpc: EthereumPreparationRPCStub,
        transaction: TransactionDraft,
        expectedFailure: TransactionPreparationFailure,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(
                transaction, forceGasCheck: false, network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId))
            {
                if case .ready = event { XCTFail("Unexpected preparation success", file: file, line: line) }
            }
            XCTFail("Expected preparation to fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? TransactionPreparationFailure, expectedFailure, file: file, line: line)
        }
    }
}

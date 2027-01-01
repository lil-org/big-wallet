import Foundation
import Synchronization
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumGasEstimationTests: EthereumNetworkingTestCase {
    func testPreflightRechecksThePendingNonceOnlyWhileAutomatic() async throws {
        let pending = "0xfffffffffffffffe"
        let rpc = makeEIP1559RPCStub(nonceResult: .success(pending))
        let network = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        var transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
        guard case .safe = await preflight(transaction, using: ethereum, network: network) else {
            return XCTFail("Expected the explicitly supplied nonce to be preserved")
        }
        XCTAssertEqual(rpc.nonceCallCount, 0)

        transaction.setSuggestedNonce("0x2")
        guard case .nonceChanged(let updated, _, let gas, nil) = await preflight(transaction, using: ethereum, network: network) else {
            return XCTFail("Expected the new pending nonce")
        }
        XCTAssertEqual(updated.toHexString(withPrefix: true), pending)
        XCTAssertNil(gas)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
        transaction.setSuggestedNonce(pending)
        guard case .safe = await preflight(transaction, using: ethereum, network: network) else {
            return XCTFail("An unchanged pending nonce must allow approval")
        }
        XCTAssertEqual(rpc.nonceCallCount, 2)

        transaction.nonce = "0x0"
        guard case .safe = await preflight(transaction, using: ethereum, network: network) else {
            return XCTFail("Expected direct assignment to replace the nonce suggestion")
        }
        transaction.setSuggestedNonce(pending)
        let edits = try XCTUnwrap(transaction.edits(from: editedFields(for: transaction, nonce: "1"), on: network))
        XCTAssertTrue(transaction.apply(edits))
        guard case .safe = await preflight(transaction, using: ethereum, network: network) else {
            return XCTFail("Expected the user's replacement nonce to be preserved")
        }
        XCTAssertEqual(rpc.nonceCallCount, 2)
    }

    func testManualNonceEditReestimatesGasUsingTheOriginalCap() async throws {
        for cap in [nil, "0xc350"] as [String?] {
            let rpc = EthereumPreparationRPCStub(estimateGasResults: [.success("0xa000"), .success("0xa000")])
            let preparation = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
            let network = makeNetwork(chainID: 1)
            var transaction = TransactionDraft(from: "0x1", to: "", nonce: "0x1", gas: cap, value: nil, data: "0x60",
                                          preparedFee: .legacy(gasPrice: 100))
            transaction.estimatedGasLimit = "0x5208"
            XCTAssertTrue(transaction.apply(.init(nonce: 2)))
            var ready = false
            for try await event in preparation.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                if case .ready = event { ready = true }
            }
            XCTAssertTrue(ready)
            XCTAssertEqual(rpc.gasTransactions.map(\.nonce), ["2", "2"])
            XCTAssertEqual(rpc.gasTransactions.map(\.gas), [cap, "0xa000"])
            XCTAssertEqual(rpc.nonceCallCount, 0)
        }
    }

    func testChangedNonceReestimatesWalletGasWithoutReusingTheOldEstimateAsACap() async throws {
        for cap in [nil, "0xc350"] as [String?] {
            let rpc = EthereumPreparationRPCStub(nonceResult: .success("0x2"), estimateGasResults: [.success("0xa000"), .success("0xa000")])
            let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
            let network = makeNetwork(chainID: 1, rpcURL: rpcURL + "/nonce-gas")
            var transaction = TransactionDraft(from: "0x1", to: "", gas: cap, value: nil, data: "0x60",
                preparedFee: .legacy(gasPrice: 100))
            transaction.setSuggestedNonce("0x1")
            transaction.estimatedGasLimit = "0x5208"
            guard case .nonceChanged(let pending, _, let gas, nil) = await preflight(transaction, using: ethereum, network: network) else {
                return XCTFail("A changed nonce requires fresh review")
            }
            XCTAssertEqual(pending, 2)
            XCTAssertEqual(gas, "0xa000")
            XCTAssertEqual(rpc.gasTransactions.map(\.nonce), ["0x2", "0x2"])
            XCTAssertEqual(rpc.gasTransactions.map(\.gas), [cap, "0xa000"])
        }
    }

    func testGasRefreshForChangedNonceRefusesAnEstimateAboveTheOriginalCap() async {
        let rpc = EthereumPreparationRPCStub(nonceResult: .success("0x2"), estimateGasResults: [.success("0xa000"), .success("0xc351")])
        var transaction = TransactionDraft(from: "0x1", to: "", gas: "0xc350", value: nil, data: "0x60", preparedFee: .legacy(gasPrice: 100))
        transaction.setSuggestedNonce("0x1")
        transaction.estimatedGasLimit = "0x5208"
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        guard case .nonceChanged(let pending, _, let gas, nil) = await preflight(transaction, using: ethereum, network: makeNetwork(chainID: 1, rpcURL: rpcURL + "/nonce-gas")) else {
            return XCTFail("Approval must stop when the gas estimate exceeds the cap")
        }
        XCTAssertEqual(pending, 2)
        XCTAssertNil(gas)
    }

    func testGasEstimatePreservesReviewedNonceAcrossManualEdits() async throws {
        let confirmed = ["count pending", "head", "count 0x64"]
        try await assertGasEstimate(automatic: true, creation: false, expected: ["estimate pending"])
        let pendingCall = ["count pending", "estimate pending", "count pending"]
        try await assertGasEstimate(creation: false, expected: pendingCall)
        try await assertGasEstimate(nonce: "0x6", creation: false, expected: pendingCall)
        try await assertGasEstimate(pendingAfterEstimate: "0x6", creation: false, succeeds: false, expected: pendingCall)
        try await assertGasEstimate(nonce: "0x4", pending: "0x6", latest: "0x3", creation: false,
                                    succeeds: false, expected: confirmed)
        try await assertGasEstimate(nonce: "0x4", pending: "0x6", latest: "0x4", creation: false,
                                    expected: confirmed + ["estimate 0x64", "count 0x64"])
        try await assertGasEstimate(nonce: "0x3", creation: false, succeeds: false, expected: confirmed)
        try await assertGasEstimate(pending: nil, creation: false, succeeds: false, expected: ["count pending"])
    }

    func testDeploymentAtConfirmedNonceAvoidsTheCachedPendingState() async throws {
        let confirmed = ["head", "count 0x64"]
        for automatic in [true, false] {
            try await assertGasEstimate(automatic: automatic, pending: nil, latest: "0x5", estimateError: "execution reverted",
                                        expected: confirmed + ["estimate 0x64", "count 0x64"])
            try await assertGasEstimate(automatic: automatic, pending: "0x5", latest: "0x4", succeeds: false, expected: confirmed)
        }
        try await assertGasEstimate(latest: "0x6", succeeds: false, expected: confirmed)
    }

    func testDeploymentWithSuppliedGasDoesNotRequireWalletGasEstimation() async throws {
        let rpc = makeEIP1559RPCStub(nonceResult: .success("0x5"))
        let preparation = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let transaction = TransactionDraft(from: "0x0000000000000000000000000000000000000001", to: "", gas: "0x30d40", value: nil, data: "0x60006000f3")
        var ready = false
        for try await event in preparation.prepareTransaction(transaction, forceGasCheck: false, network: makeNetwork(chainID: 1)) {
            if case .ready = event { ready = true }
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(rpc.nonceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testConfirmedSenderNonceMustStillMatchAtTheSelectedHeightAfterEstimation() async throws {
        for creation in [true, false] {
            let prefix = creation ? [] : ["count pending"]
            try await assertGasEstimate(pending: "0x6", latest: "0x5", latestAfterEstimate: "0x4", creation: creation,
                                        succeeds: false, expected: prefix + ["head", "count 0x64", "estimate 0x64", "count 0x64"])
        }
    }

    func testHarmonyFallsBackOnlyWhenConfirmedStateMatchesTheReviewedNonce() async throws {
        for chainID in [1_666_600_000, 1_666_600_001, 1_666_700_000, 1_666_700_001, 1_666_900_000, 1_666_900_001] {
            try await assertGasEstimate(chainID: chainID, automatic: true, latest: "0x5", creation: false, estimateError: "not implemented",
                                        expected: ["estimate pending", "head", "count 0x64", "estimate 0x64", "count 0x64"])
        }
        try await assertGasEstimate(chainID: 1_666_600_000, automatic: true, latest: "0x4", creation: false,
                                    estimateError: "not implemented", succeeds: false, expected: ["estimate pending", "head", "count 0x64"])
        try await assertGasEstimate(chainID: 1_666_600_000, automatic: true, creation: false, estimateError: "execution reverted", succeeds: false,
                                    expected: ["estimate pending"])
        try await assertGasEstimate(automatic: true, creation: false, estimateError: "not implemented", succeeds: false, expected: ["estimate pending"])
    }

    func testManualNonceOnOfficialHyperEVMEstimatesOnlyAtVerifiedLatestState() async throws {
        for (id, endpointURL) in [(999, "https://rpc.hyperliquid.xyz/evm"), (998, "https://rpc.hyperliquid-testnet.xyz/evm")] {
            try await assertGasEstimate(chainID: id, endpointURL: endpointURL, latest: "0x5",
                                        expected: ["count latest", "estimate latest", "count latest"])
            try await assertGasEstimate(chainID: id, endpointURL: endpointURL, latest: "0x4", succeeds: false,
                                        expected: ["count latest"])
        }
        try await assertGasEstimate(chainID: 999, endpointURL: "https://rpc.hyperliquid.xyz/evm", latest: "0x5",
                                    latestAfterEstimate: "0x6", succeeds: false,
                                    expected: ["count latest", "estimate latest", "count latest"])
        try await assertGasEstimate(chainID: 999, latest: "0x5", expected: ["head", "count 0x64", "estimate 0x64", "count 0x64"])
    }

    func testUnsupportedPendingNonceOrEstimateRequiresAnExactConfirmedNonce() async throws {
        try await assertGasEstimate(pending: nil, latest: "0x5", creation: false, pendingCountError: "only the latest block is supported",
                                    expected: ["count pending", "count latest", "estimate latest", "count latest"])
        try await assertGasEstimate(pending: nil, latest: "0x5", latestAfterEstimate: "0x6", creation: false,
                                    pendingCountError: "pending block is not supported", succeeds: false,
                                    expected: ["count pending", "count latest", "estimate latest", "count latest"])
        try await assertGasEstimate(pending: nil, latest: "0x4", creation: false,
                                    pendingCountError: "pending state is not available", succeeds: false,
                                    expected: ["count pending", "count latest"])
        try await assertGasEstimate(latest: "0x5", creation: false, estimateError: "pending state is not available",
                                    expected: ["count pending", "estimate pending", "count latest", "estimate latest", "count latest"])
        let confirmed = ["head", "count 0x64"]
        let verifiedLatest = ["count latest", "estimate latest", "count latest"]
        try await assertGasEstimate(latest: "0x5", confirmedCountError: "only the latest block is supported", expected: confirmed + verifiedLatest)
        try await assertGasEstimate(latest: "0x5", estimateError: "only the latest block is supported", failedBlock: "0x64",
                                    expected: confirmed + ["estimate 0x64"] + verifiedLatest)
        try await assertGasEstimate(latest: "0x5", confirmedCountError: "internal server error", succeeds: false, expected: confirmed)
        try await assertGasEstimate(pending: nil, latest: "0x4", pendingCountError: "pending block is not supported", succeeds: false,
                                    expected: confirmed)
        try await assertGasEstimate(pending: nil, latest: "0x5", creation: false, pendingCountError: "internal server error",
                                    succeeds: false, expected: ["count pending"])
        try await assertGasEstimate(pending: "not a quantity", latest: "0x5", creation: false, succeeds: false, expected: ["count pending"])
    }

    func testUnsupportedPendingHeaderEstimateUsesNonceVerifiedLatest() async throws {
        let message = "fetching the pending header is not supported"
        let verified = ["estimate pending", "count latest", "estimate latest", "count latest"]
        try await assertGasEstimate(automatic: true, latest: "0x5", creation: false, estimateError: message, errorCode: -32_600,
                                    expected: verified)
        try await assertGasEstimate(automatic: true, latest: "0x4", creation: false, estimateError: message, errorCode: -32_600,
                                    succeeds: false, expected: ["estimate pending", "count latest"])
        try await assertGasEstimate(automatic: true, latest: "0x5", latestAfterEstimate: "0x6", creation: false, estimateError: message,
                                    errorCode: -32_600, succeeds: false, expected: verified)
        try await assertGasEstimate(automatic: true, creation: false, estimateError: "invalid request", errorCode: -32_600,
                                    succeeds: false, expectedError: .serverError(-32_600, "invalid request"), expected: ["estimate pending"])
        try await assertGasEstimate(automatic: true, creation: false, estimateError: message, errorCode: -32_000,
                                    succeeds: false, expectedError: .serverError(-32_000, message), expected: ["estimate pending"])
    }

    func testSingleArgumentGasEstimateRequiresMatchingLatestAndPendingNoncesBeforeAndAfterSimulation() async throws {
        let arity = "too many arguments, want at most 1"
        let before = ["estimate pending", "count latest", "count pending"]
        let after = before + ["estimate implicit", "count latest", "count pending"]
        for message in [arity, "Invalid params", "Invalid params: expected 1 parameter",
                        "Expected exactly one argument, got 2", "Invalid params: invalid length 2, expected fewer elements in array."] {
            for automatic in [true, false] {
                try await assertGasEstimate(automatic: automatic, latest: "0x5", creation: false, estimateError: message, errorCode: -32_602,
                                            expected: (automatic ? [] : ["count pending"]) + after)
            }
        }
        try await assertGasEstimate(automatic: true, latest: "0x4", creation: false, estimateError: "Invalid params", errorCode: -32_602,
                                    succeeds: false, expected: ["estimate pending", "count latest"])
        try await assertGasEstimate(automatic: true, pending: "0x6", latest: "0x5", creation: false, estimateError: arity,
                                    errorCode: -32_602, succeeds: false, expected: before)
        try await assertGasEstimate(automatic: true, latest: "0x5", latestAfterEstimate: "0x6", creation: false,
                                    estimateError: arity, errorCode: -32_602, succeeds: false, expected: Array(after.dropLast()))
        try await assertGasEstimate(automatic: true, latest: "0x5", pendingAfterEstimate: "0x6", creation: false,
                                    estimateError: arity, errorCode: -32_602, succeeds: false, expected: after)
    }

    func testSingleArgumentEstimateRequiresAKnownDefaultForDeploymentsAndReplacements() async throws {
        let arity = "too many arguments, want at most 1"
        for creation in [true, false] {
            let prefix = creation ? [] : ["count pending"]
            try await assertGasEstimate(pending: creation ? "0x5" : "0x6", latest: "0x5", creation: creation,
                                        estimateError: arity, failedBlock: "0x64", errorCode: -32_602, succeeds: false,
                                        expected: prefix + ["head", "count 0x64", "estimate 0x64"])
        }
        try await assertGasEstimate(latest: "0x5", confirmedCountError: "only the latest block is supported", estimateError: arity,
                                    failedBlock: "latest", errorCode: -32_602, succeeds: false,
                                    expected: ["head", "count 0x64", "count latest", "estimate latest"])
        let official = "https://rpc.hyperliquid.xyz/evm"
        for succeeds in [true, false] {
            try await assertGasEstimate(chainID: 999, endpointURL: official, pending: nil, latest: "0x5",
                                        latestAfterEstimate: succeeds ? "0x5" : "0x6", estimateError: arity, failedBlock: "latest",
                                        errorCode: -32_602, succeeds: succeeds, expected: ["count latest", "estimate latest", "estimate implicit", "count latest"])
        }
    }

    func testSingleArgumentGasEstimateIgnoresUnrelatedRPCErrors() async throws {
        let arity = "too many arguments, want at most 1"
        try await assertGasEstimate(automatic: true, creation: false, estimateError: arity, succeeds: false, expected: ["estimate pending"])
        try await assertGasEstimate(automatic: true, creation: false, estimateError: "invalid transaction argument", errorCode: -32_602,
                                    succeeds: false, expectedError: .serverError(-32_602, "invalid transaction argument"), expected: ["estimate pending"])
        try await assertGasEstimate(pending: nil, creation: false, pendingCountError: arity, errorCode: -32_602,
                                    succeeds: false, expected: ["count pending"])
    }

    private func assertGasEstimate(chainID: Int = 1, endpointURL: String? = nil, nonce: String = "0x05", automatic: Bool = false,
                                   pending: String? = "0x5", latest: String = "0x4", latestAfterEstimate: String? = nil,
                                   pendingAfterEstimate: String? = nil, creation: Bool = true, pendingCountError: String = "nonce unavailable",
                                   confirmedCountError: String? = nil, estimateError: String? = nil, failedBlock: String = "pending",
                                   errorCode: Int = -32_000, succeeds: Bool = true, expectedError: EthereumRPCError? = nil, expected: [String],
                                   file: StaticString = #filePath, line: UInt = #line) async throws {
        let endpointURL = endpointURL ?? rpcURL
        let session = makeRPCSession()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: endpointURL)
            session.invalidateAndCancel()
        }
        let calls = Mutex<[String]>([])
        let canonicalNonce = try XCTUnwrap(EthereumQuantity.parseUInt256(nonce), file: file, line: line).toHexString(withPrefix: true)
        GasServiceURLProtocol.setRequestHandler(for: endpointURL) { request in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any])
            let params = try XCTUnwrap(body["params"] as? [Any])
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": 1]
            switch try XCTUnwrap(body["method"] as? String) {
            case "eth_blockNumber":
                XCTAssertTrue(params.isEmpty, file: file, line: line)
                calls.withLock { $0.append("head") }
                reply["result"] = "0x64"
            case "eth_getTransactionCount":
                XCTAssertEqual(params.count, 2, file: file, line: line)
                let block = try XCTUnwrap(params.last as? String)
                let hasEstimated = calls.withLock { calls in
                    calls.append("count " + block)
                    return calls.contains { $0.hasPrefix("estimate ") && (estimateError == nil || $0 != "estimate " + failedBlock) }
                }
                let value: String?
                switch block {
                case "latest", "0x64": value = hasEstimated ? latestAfterEstimate ?? latest : latest
                default: value = hasEstimated ? pendingAfterEstimate ?? pending : pending
                }
                if block == "0x64", let confirmedCountError { reply["error"] = ["code": errorCode, "message": confirmedCountError] }
                else if let value { reply["result"] = value }
                else { reply["error"] = ["code": errorCode, "message": pendingCountError] }
            case "eth_estimateGas":
                XCTAssertTrue((1...2).contains(params.count), file: file, line: line)
                let block = try (params.count == 1 ? "implicit" : XCTUnwrap(params.last as? String))
                calls.withLock { $0.append("estimate " + block) }
                let transaction = try XCTUnwrap(params.first as? [String: Any])
                XCTAssertEqual(transaction["nonce"] as? String, canonicalNonce, file: file, line: line)
                XCTAssertEqual(transaction["to"] == nil, creation, file: file, line: line)
                if block == failedBlock, let estimateError { reply["error"] = ["code": errorCode, "message": estimateError] }
                else { reply["result"] = "0xa000" }
            default: throw StubError.expected
            }
            return (try Self.httpResponse(for: request, statusCode: 200), try JSONSerialization.data(withJSONObject: reply))
        }
        var transaction = TransactionDraft(from: "0x0000000000000000000000000000000000000001",
            to: creation ? "" : "0x0000000000000000000000000000000000000002", nonce: nonce, value: nil, data: "0x60")
        if automatic { transaction.setSuggestedNonce(nonce) }
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth())
        do {
            let result = try await rpc.estimateGas(network: makeNetwork(chainID: chainID, rpcURL: endpointURL), transaction: transaction)
            XCTAssertTrue(succeeds, "Unexpected gas estimate", file: file, line: line)
            XCTAssertEqual(result, "0xa000", file: file, line: line)
        } catch {
            XCTAssertFalse(succeeds, "Unexpected gas estimation failure: \(error)", file: file, line: line)
            if let expectedError { XCTAssertEqual(error as? EthereumRPCError, expectedError, file: file, line: line) }
        }
        XCTAssertEqual(calls.withLock { $0 }, expected, file: file, line: line)
    }
}

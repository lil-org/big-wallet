import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumRPCEncodingTests: EthereumNetworkingTestCase {
    func testLatestBlockBaseFeeDecodingPreservesExplicitFieldStates()
        async throws
    {
        let fixtures: [
            (json: String, expected: EthereumLatestBlock.BaseFeeField)
        ] = [
            (
                #"{"number":"0x1"}"#,
                .missing
            ),
            (
                #"{"number":"0x1","baseFeePerGas":null}"#,
                .null
            ),
            (
                #"{"number":"0x1","baseFeePerGas":"0x64"}"#,
                .encoded("0x64")
            ),
            (
                #"{"number":"0x1","baseFeePerGas":"not-a-quantity"}"#,
                .encoded("not-a-quantity")
            ),
        ]

        for fixture in fixtures {
            let block = try JSONDecoder().decode(
                EthereumLatestBlock.self,
                from: Data(fixture.json.utf8)
            )
            XCTAssertEqual(block.number, "0x1")
            XCTAssertEqual(block.baseFeeField, fixture.expected)
        }

        let malformedBlock = try JSONDecoder().decode(
            EthereumLatestBlock.self,
            from: Data(fixtures[3].json.utf8)
        )
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(malformedBlock)
        )
        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "malformed decoded block base fee"
        )

        XCTAssertEqual(estimate.support, .unknown)
        XCTAssertNil(estimate.currentBaseFee)
        XCTAssertTrue(rpc.feeHistoryCalls.isEmpty)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
    }

    func testLatestBlockBaseFeeDecodingRejectsNonStringValue() async {
        let data = Data(
            #"{"number":"0x1","baseFeePerGas":100}"#.utf8
        )

        XCTAssertThrowsError(
            try JSONDecoder().decode(
                EthereumLatestBlock.self,
                from: data
            )
        )
    }

    func testEthereumRPCEmitsAnchoredFeeHistoryRequestAndDecodesObjectResult() async throws {
        let session = makeRPCSession()
        let requestReceived = expectation(description: "request received")
        let completionReceived = expectation(description: "completion received")
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try Self.bodyData(from: request)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(object["jsonrpc"] as? String, "2.0")
            XCTAssertEqual(object["id"] as? Int, 1)
            XCTAssertEqual(object["method"] as? String, "eth_feeHistory")
            let params = try XCTUnwrap(object["params"] as? [Any])
            XCTAssertEqual(params[0] as? String, "0xa")
            XCTAssertEqual(params[1] as? String, "0xabc")
            XCTAssertEqual((params[2] as? [NSNumber])?.map(\.doubleValue), [10, 25, 50, 75])
            requestReceived.fulfill()

            let response = try Self.httpResponse(for: request, statusCode: 200)
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "result": [
                    "baseFeePerGas": ["0x1", "0x64"],
                    "reward": [["0x1", "0x2", "0x3", "0x4"]]
                ]
            ])
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchFeeHistory(
                    endpoint: endpoint(rpcURL), blockCount: 10, newestBlock: "0xabc",
                    rewardPercentiles: [10, 25, 50, 75])
            }
            switch result {
            case .success(let history):
                XCTAssertEqual(
                    history,
                    EthereumFeeHistory(
                        baseFeePerGas: ["0x1", "0x64"],
                        reward: [["0x1", "0x2", "0x3", "0x4"]]
                    )
                )
            case .failure(let error):
                XCTFail("Unexpected error: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [requestReceived, completionReceived], timeout: 1)
    }

    func testType2EstimateGasObjectIncludesDynamicFieldsAndAccessListOnly()
        async throws
    {
        let address = "0x" + String(repeating: "11", count: 20)
        let storageKey = "0x" + String(repeating: "00", count: 31) + "01"
        let entry = try XCTUnwrap(
            EthereumAccessListEntry(
                address: address,
                storageKeys: [storageKey]
            )
        )
        let transaction = TransactionDraft(
            from: "0xfrom",
            to: "",
            gas: "0x5208",
            value: "0x1",
            data: "0x1234",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 202
            ),
            accessList: [entry]
        )

        let object = EthereumRPC.estimateGasTransactionObject(
            for: transaction
        )

        XCTAssertEqual(object["type"] as? String, "0x2")
        XCTAssertEqual(object["maxPriorityFeePerGas"] as? String, "0x2")
        XCTAssertEqual(object["maxFeePerGas"] as? String, "0xca")
        XCTAssertNil(object["gasPrice"])
        XCTAssertNil(object["to"], "Contract creation must omit `to`")
        let accessList = try XCTUnwrap(
            object["accessList"] as? [[String: Any]]
        )
        XCTAssertEqual(accessList.count, 1)
        XCTAssertEqual(accessList[0]["address"] as? String, address)
        XCTAssertEqual(
            accessList[0]["storageKeys"] as? [String],
            [storageKey]
        )
    }

    func testLegacyEstimateGasObjectEmitsCanonicalFeeEncoding() async {
        let transaction = TransactionDraft(
            from: "0xfrom",
            to: "0xto",
            gasPrice: "0xAB",
            gas: "0x5208",
            value: "0x1",
            data: "0x"
        )

        let object = EthereumRPC.estimateGasTransactionObject(
            for: transaction
        )

        XCTAssertEqual(
            transaction.preparedFee,
            .legacy(gasPrice: 171)
        )
        XCTAssertEqual(
            transaction.gasPrice,
            "0xAB",
            "The stored raw encoding is preserved on the transaction"
        )
        XCTAssertEqual(
            object["gasPrice"] as? String,
            "0xab",
            "The RPC object always carries the canonical encoding"
        )
    }

    func testEthereumSendSubmitsOneType2PayloadAndPreservesRPCError()
        async throws
    {
        let rpcError = EthereumRPCError.serverError(
            -32_000,
            "FeeTooLow: EffectivePriorityFeePerGas too low 0 < 1, BaseFee: 306"
        )
        let rpc = EthereumSubmissionRPCStub(sendResult: .failure(rpcError))
        let completed = expectation(description: "type-2 send completed")
        var receivedFailure: EthereumSendFailure?

        let network = makeNetwork(
            chainID: 100,
            rpcURL: rpcURL + "/type-2-send"
        )
        let signedTransaction = NetworkTestVectors.signedEthereumType2Transaction
        Task { @MainActor in
            let result = await ethereumSendResult {
                try await EthereumBroadcastClient(rpc: rpc).sendSignedTransaction(signedTransaction, network: network)
            }
            switch result {
            case .success(let transactionHash):
                XCTFail("Unexpected transaction hash: \(transactionHash)")
            case .failure(let failure):
                receivedFailure = failure
            }
            completed.fulfill()
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(receivedFailure, .rpc(rpcError))
        XCTAssertEqual(rpc.submissions.count, 1)
        let submitted = try XCTUnwrap(rpc.submissions.first)
        XCTAssertTrue(submitted.signedTxData.hasPrefix("0x02"))
        XCTAssertEqual(submitted.signedTxData, signedTransaction)
        XCTAssertEqual(submitted.endpoint, network.rpcEndpoint)
    }

    func testMalformedRewardDecodingRetainsValidNextBaseFee() async throws {
        let malformedRewardRPCURL = rpcURL
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: malformedRewardRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: malformedRewardRPCURL) { request in
            _ = requestCount.increment()
            let response = try Self.httpResponse(for: request, statusCode: 200)
            let body = try Self.bodyData(from: request)
            let requestObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            let method = try XCTUnwrap(requestObject["method"] as? String)
            let result: Any
            switch method {
            case "eth_feeHistory":
                result = [
                    "baseFeePerGas":
                        Array(repeating: "0x1", count: 10) + ["0x64"],
                    "reward": [["0x1", 2]]
                ]
            case "eth_getBlockByNumber":
                result = ["number": "0x1", "baseFeePerGas": "0x1"]
            case "eth_maxPriorityFeePerGas":
                result = "0x1"
            default:
                throw StubError.expected
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "result": result
            ])
            return (response, data)
        }

        let estimate = await fetchEstimate(using: GasService(rpc: EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth())))

        XCTAssertEqual(requestCount.value, 3)
        XCTAssertEqual(curveValues(estimate.info), [1, 1, 1, 2])
        XCTAssertEqual(estimate.nextBaseFee, 100)
    }
}

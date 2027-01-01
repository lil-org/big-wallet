import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumFeeMarketTests: EthereumNetworkingTestCase {
    func testEstimateSuggestedFeeRespectsRequestedFeeModel() async {
        let dynamic = GasEstimate(
            info: GasPriceInfo(
                recommendedPriorityFee: 2,
                highPriorityFee: 4
            ),
            nextBaseFee: 110,
            currentBaseFee: 100,
            support: .eip1559,
            gasPrice: 999
        )

        XCTAssertEqual(
            dynamic.suggestedFee(for: .automatic),
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 222)
        )
        XCTAssertEqual(
            dynamic.suggestedFee(
                for: .eip1559(
                    maxPriorityFeePerGas: 99,
                    maxFeePerGas: 100
                )
            ),
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 222)
        )
        XCTAssertEqual(
            dynamic.suggestedFee(for: .legacy(gasPrice: nil)),
            .legacy(gasPrice: 125)
        )

        let legacy = GasEstimate(
            info: nil,
            nextBaseFee: nil,
            support: .legacy,
            gasPrice: 70
        )
        XCTAssertEqual(
            legacy.suggestedFee(for: .automatic),
            .legacy(gasPrice: 70)
        )
        XCTAssertNil(
            legacy.suggestedFee(
                for: .eip1559(
                    maxPriorityFeePerGas: nil,
                    maxFeePerGas: nil
                )
            )
        )
    }

    func testChainMismatchStopsBeforeEveryFeeMarketRPC() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x2"),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: fullRewards(["0x2", "0x4"])
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            ),
            gasPriceResult: .success("0x70")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: endpoint(rpcURL + "/wrong-chain"),
            chainID: 1,
            description: "chain mismatch"
        )

        XCTAssertEqual(estimate.support, .unknown)
        XCTAssertEqual(estimate.endpointChainID, 2)
        XCTAssertEqual(rpc.chainIDCallCount, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 0)
        XCTAssertEqual(rpc.feeHistoryCallCount, 0)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
    }

    func testUnparseableChainIdentityProceedsUnverifiedWithoutCaching() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/malformed-chain")
        let unparseableRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0xzz"),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: fullRewards(["0x2", "0x4"])
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            )
        )

        let unverified = await fetchEstimate(
            using: GasService(rpc: unparseableRPC),
            endpoint: target,
            chainID: 1,
            description: "unparseable chain identity"
        )
        XCTAssertEqual(unverified.support, .eip1559)
        XCTAssertNil(unverified.endpointChainID)
        XCTAssertEqual(unparseableRPC.chainIDCallCount, 1)
        XCTAssertEqual(unparseableRPC.latestBlockCallCount, 1)
        XCTAssertEqual(unparseableRPC.feeHistoryCallCount, 1)

        let legacyShapedRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x1"),
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let legacyDetection = await fetchEstimate(
            using: GasService(rpc: legacyShapedRPC),
            endpoint: target,
            chainID: 1,
            description: "post-unverified legacy detection"
        )
        XCTAssertEqual(legacyDetection.support, .legacy)
        XCTAssertEqual(legacyDetection.endpointChainID, 1)
        XCTAssertEqual(legacyShapedRPC.latestBlockCallCount, 1)
        XCTAssertEqual(legacyShapedRPC.feeHistoryCallCount, 1)
    }

    func testChainIdMethodMissingProceedsUnverifiedWithoutCaching() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/chain-id-method-missing")
        let noChainIDRPC = EthereumCoreRPCStub(
            chainIDResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: fullRewards(["0x2", "0x4"])
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            )
        )

        let unverified = await fetchEstimate(
            using: GasService(rpc: noChainIDRPC),
            endpoint: target,
            chainID: 1,
            description: "chain id method missing"
        )
        XCTAssertEqual(unverified.support, .eip1559)
        XCTAssertNil(unverified.endpointChainID)
        XCTAssertEqual(unverified.nextBaseFee, 110)
        XCTAssertEqual(noChainIDRPC.chainIDCallCount, 1)
        XCTAssertEqual(noChainIDRPC.latestBlockCallCount, 1)
        XCTAssertEqual(noChainIDRPC.feeHistoryCallCount, 1)

        let legacyShapedRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x1"),
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let legacyDetection = await fetchEstimate(
            using: GasService(rpc: legacyShapedRPC),
            endpoint: target,
            chainID: 1,
            description: "re-detection without cache"
        )
        XCTAssertEqual(legacyDetection.support, .legacy)
        XCTAssertEqual(legacyDetection.endpointChainID, 1)
        XCTAssertEqual(legacyDetection.gasPrice, 112)
    }

    func testChainIdTransientFailureProceedsUnverified() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .failure(StubError.expected),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: fullRewards(["0x2", "0x4"])
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            )
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: endpoint(rpcURL + "/chain-id-transient-failure"),
            chainID: 1,
            description: "transient chain id failure"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertNil(estimate.endpointChainID)
        XCTAssertEqual(estimate.info?.recommendedPriorityFee, 2)
        XCTAssertEqual(rpc.chainIDCallCount, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 1)
        XCTAssertEqual(rpc.feeHistoryCallCount, 1)
    }

    func testDappPricedTransactionSendsOnChainIdLessEndpoint() async throws {
        let chainID = 9_026
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x64")
        )
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/chain-id-less-send"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gasPrice: "0x64",
            gas: "0x5208",
            value: "0x0",
            data: "0x"
        )

        let prepared = await prepare(
            transaction,
            using: ethereum,
            network: network,
            description: "dapp-priced chain-id-less preparation"
        )
        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 100))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .dapp)

        let sender = EthereumSubmissionRPCStub(sendResult: .success("0xtransaction"))
        let sent = expectation(description: "chain-id-less send")
        let signedTransaction = NetworkTestVectors.signedEthereumLegacyTransaction
        Task { @MainActor in
            let result = await ethereumSendResult {
                try await EthereumBroadcastClient(rpc: sender).sendSignedTransaction(signedTransaction, network: network)
            }
            XCTAssertEqual(try? result.get(), "0xtransaction")
            sent.fulfill()
        }

        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(sender.submissions.map { $0.signedTxData }, [signedTransaction])
        XCTAssertEqual(sender.submissions.first?.endpoint, network.rpcEndpoint)
    }

    func testBlockFetchFailureFallsBackToLegacyGasPricing() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/block-fetch-legacy-fallback")
        let blocklessRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x1"),
            latestBlockResult: .failure(StubError.expected),
            gasPriceResult: .success("0x64")
        )

        let fallback = await fetchEstimate(
            using: GasService(rpc: blocklessRPC),
            endpoint: target,
            chainID: 1,
            description: "block fetch failure fallback"
        )
        XCTAssertEqual(fallback.support, .legacy)
        XCTAssertEqual(fallback.gasPrice, 100)
        XCTAssertEqual(fallback.endpointChainID, 1)
        XCTAssertNil(fallback.nextBaseFee)
        XCTAssertEqual(blocklessRPC.latestBlockCallCount, 1)
        XCTAssertEqual(blocklessRPC.feeHistoryCallCount, 0)

        let transientRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x1"),
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x2",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x65")
        )
        let transientProbe = await fetchEstimate(
            using: GasService(rpc: transientRPC),
            endpoint: target,
            chainID: 1,
            description: "uncached legacy fallback probe"
        )
        XCTAssertEqual(transientProbe.support, .unknown)

        let recoveredRPC = makeEIP1559RPCStub(chainID: 1)
        let recovered = await fetchEstimate(
            using: GasService(rpc: recoveredRPC),
            endpoint: target,
            chainID: 1,
            description: "eip1559 re-detection after fallback"
        )
        XCTAssertEqual(recovered.support, .eip1559)
        XCTAssertEqual(recoveredRPC.feeHistoryCallCount, 1)
    }

    func testBlockFetchFailureWithEIP1559HintStaysUnknown() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let url = URL(string: rpcURL + "/hinted-block-fetch-failure")!
        let target = EthereumRPCEndpoint.catalog(
            url,
            alchemyNetwork: nil,
            feeMarketHint: EthereumFeeMarketHint(
                support: .eip1559,
                checkedAt: ISO8601DateFormatter().string(from: Date()),
                observedEndpoint: url.absoluteString
            )
        )
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x1"),
            latestBlockResult: .failure(StubError.expected),
            gasPriceResult: .success("0x64")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: target,
            chainID: 1,
            description: "hinted block fetch failure"
        )

        XCTAssertEqual(
            estimate.support,
            .unknown,
            "A known fee-market chain is never legacy-priced off a failed block fetch"
        )
        XCTAssertEqual(estimate.endpointChainID, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 1)
        XCTAssertEqual(rpc.feeHistoryCallCount, 0)
    }

    func testNilExpectedChainDetectsWithoutIdentityCallOrCache() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/identity-compatibility")

        for index in 0..<2 {
            let rpc = FakeEthereumRPCClient(
                feeHistoryResult: .success(
                    EthereumFeeHistory(
                        baseFeePerGas: fullBaseFees(
                            current: "0x64",
                            next: "0x6e"
                        ),
                        reward: fullRewards(
                            ["0x2", "0x4"]
                        )
                    )
                )
            )
            let estimate = await fetchEstimate(
                using: GasService(rpc: rpc),
                endpoint: target,
                description: "compatibility detection \(index)"
            )

            XCTAssertEqual(estimate.support, .eip1559)
            XCTAssertNil(estimate.endpointChainID)
            XCTAssertEqual(rpc.chainIDCallCount, 0)
            XCTAssertEqual(rpc.latestBlockCallCount, 1)
            XCTAssertEqual(rpc.feeHistoryCalls.count, 1)
        }
    }

    func testCapabilityCacheIsKeyedByChainAndEndpoint() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let firstEndpoint = endpoint(rpcURL + "/capability-key-a")
        let secondEndpoint = endpoint(rpcURL + "/capability-key-b")
        let legacyRPC = EthereumCoreRPCStub(
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )

        let initial = await fetchEstimate(
            using: GasService(rpc: legacyRPC),
            endpoint: firstEndpoint,
            chainID: 1,
            description: "initial legacy detection"
        )
        XCTAssertEqual(initial.support, .legacy)
        XCTAssertEqual(initial.endpointChainID, 1)
        XCTAssertEqual(legacyRPC.chainIDCallCount, 1)
        XCTAssertEqual(legacyRPC.feeHistoryCallCount, 1)
        XCTAssertEqual(legacyRPC.latestBlockCallCount, 1)

        let eipRPC = makeEIP1559RPCStub(chainID: 2)
        let cached = await fetchEstimate(
            using: GasService(rpc: eipRPC),
            endpoint: firstEndpoint,
            chainID: 1,
            description: "cached legacy detection"
        )
        XCTAssertEqual(cached.support, .unknown)
        XCTAssertEqual(cached.endpointChainID, 2)
        XCTAssertEqual(eipRPC.chainIDCallCount, 1)
        XCTAssertEqual(eipRPC.feeHistoryCallCount, 0)
        XCTAssertEqual(eipRPC.latestBlockCallCount, 0)

        let otherChain = await fetchEstimate(
            using: GasService(rpc: eipRPC),
            endpoint: firstEndpoint,
            chainID: 2,
            description: "other-chain detection"
        )
        XCTAssertEqual(otherChain.support, .eip1559)
        XCTAssertEqual(otherChain.endpointChainID, 2)
        XCTAssertEqual(eipRPC.chainIDCallCount, 2)
        XCTAssertEqual(eipRPC.feeHistoryCallCount, 1)
        XCTAssertEqual(eipRPC.latestBlockCallCount, 1)

        let otherEndpointRPC = makeEIP1559RPCStub(chainID: 1)
        let otherEndpoint = await fetchEstimate(
            using: GasService(rpc: otherEndpointRPC),
            endpoint: secondEndpoint,
            chainID: 1,
            description: "other-endpoint detection"
        )
        XCTAssertEqual(otherEndpoint.support, .eip1559)
        XCTAssertEqual(otherEndpointRPC.feeHistoryCallCount, 1)
        XCTAssertEqual(otherEndpointRPC.latestBlockCallCount, 1)
    }

    func testCatalogCapabilityHintsNeverBypassChainIdentity() async {
        let checkedAt = ISO8601DateFormatter().string(from: Date())

        for support in [
            EthereumFeeMarketSupport.eip1559,
            EthereumFeeMarketSupport.legacy,
        ] {
            let url = URL(
                string: rpcURL + "/hint-identity-\(support.rawValue)"
            )!
            let target = EthereumRPCEndpoint.catalog(
                url,
                alchemyNetwork: nil,
                feeMarketHint: EthereumFeeMarketHint(
                    support: support,
                    checkedAt: checkedAt,
                    observedEndpoint: url.absoluteString
                )
            )
            let rpc = makeEIP1559RPCStub(chainID: 2)

            let estimate = await fetchEstimate(
                using: GasService(rpc: rpc),
                endpoint: target,
                chainID: 1,
                description: "\(support.rawValue) hint identity"
            )

            XCTAssertEqual(estimate.support, .unknown)
            XCTAssertEqual(estimate.endpointChainID, 2)
            XCTAssertEqual(rpc.chainIDCallCount, 1)
            XCTAssertEqual(rpc.latestBlockCallCount, 0)
            XCTAssertEqual(rpc.feeHistoryCallCount, 0)
            XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)
            XCTAssertEqual(rpc.gasPriceCallCount, 0)
        }
    }

    func testCatalogLegacyObservationIsRevalidatedAfterNetworkUpgrade() async {
        let url = URL(string: rpcURL + "/legacy-hint-upgrade")!
        let target = EthereumRPCEndpoint.catalog(
            url,
            alchemyNetwork: nil,
            feeMarketHint: EthereumFeeMarketHint(
                support: .legacy,
                checkedAt: ISO8601DateFormatter().string(from: Date()),
                observedEndpoint: url.absoluteString
            )
        )
        let rpc = makeEIP1559RPCStub(chainID: 1)

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: target,
            chainID: 1,
            description: "legacy hint live upgrade"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.endpointChainID, 1)
        XCTAssertEqual(rpc.chainIDCallCount, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 1)
        XCTAssertEqual(rpc.feeHistoryCallCount, 1)
    }

    func testCachedLegacyCapabilityIsRevalidatedAfterNetworkUpgrade() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/cached-legacy-upgrade")
        let legacyRPC = EthereumCoreRPCStub(
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let awaitedAssertion1 = await fetchEstimate(
                using: GasService(rpc: legacyRPC),
                endpoint: target,
                chainID: 1,
                description: "prime legacy capability"
        ).support
        XCTAssertEqual(awaitedAssertion1, .legacy)

        let upgradedRPC = makeEIP1559RPCStub(chainID: 1)
        let upgraded = await fetchEstimate(
            using: GasService(rpc: upgradedRPC),
            endpoint: target,
            chainID: 1,
            description: "revalidate legacy capability"
        )

        XCTAssertEqual(upgraded.support, .eip1559)
        XCTAssertEqual(upgraded.endpointChainID, 1)
        XCTAssertEqual(upgradedRPC.chainIDCallCount, 1)
        XCTAssertEqual(upgradedRPC.latestBlockCallCount, 1)
        XCTAssertEqual(upgradedRPC.feeHistoryCallCount, 1)
    }

    func testLegacyFallbackSurvivesTransientLiveHistoryFailure() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/cached-legacy-transient")
        let conclusiveLegacyRPC = EthereumCoreRPCStub(
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let awaitedAssertion2 = await fetchEstimate(
                using: GasService(rpc: conclusiveLegacyRPC),
                endpoint: target,
                chainID: 1,
                description: "prime transient fallback"
        ).support
        XCTAssertEqual(awaitedAssertion2, .legacy)
        let transientRPC = EthereumCoreRPCStub(
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x2",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x71")
        )

        let fallback = await fetchEstimate(
            using: GasService(rpc: transientRPC),
            endpoint: target,
            chainID: 1,
            description: "legacy transient fallback"
        )

        XCTAssertEqual(fallback.support, .legacy)
        XCTAssertEqual(fallback.endpointChainID, 1)
        XCTAssertEqual(fallback.gasPrice, 113)
        XCTAssertEqual(transientRPC.chainIDCallCount, 1)
        XCTAssertEqual(transientRPC.latestBlockCallCount, 1)
        XCTAssertEqual(transientRPC.feeHistoryCallCount, 1)
    }

    func testTransientCapabilityFailureIsNotCachedAsLegacy() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let target = endpoint(rpcURL + "/transient-capability")
        let transientRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x21"),
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )

        let unknown = await fetchEstimate(
            using: GasService(rpc: transientRPC),
            endpoint: target,
            chainID: 33,
            description: "transient unknown detection"
        )
        XCTAssertEqual(unknown.support, .unknown)

        let recoveredRPC = makeEIP1559RPCStub(chainID: 33)
        let recovered = await fetchEstimate(
            using: GasService(rpc: recoveredRPC),
            endpoint: target,
            chainID: 33,
            description: "recovered capability detection"
        )
        XCTAssertEqual(recovered.support, .eip1559)
        XCTAssertEqual(recoveredRPC.feeHistoryCallCount, 1)
        XCTAssertEqual(recoveredRPC.latestBlockCallCount, 1)
    }

    func testValidBaseFeeEstablishesEIP1559WhenFeeHistoryIsUnsupported() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x22"),
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x0")
                )
            ),
            maxPriorityFeeResult: .success("0x0")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: endpoint(rpcURL + "/base-fee-without-history"),
            chainID: 34,
            description: "base fee capability"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.currentBaseFee, 0)
        XCTAssertEqual(estimate.nextBaseFee, 0)
        XCTAssertEqual(estimate.info?.recommendedPriorityFee, 1)
        XCTAssertEqual(estimate.endpointChainID, 34)
    }

    func testContradictoryAndExplicitNullCapabilitySignalsRemainUnknown() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let validHistory = EthereumFeeHistory(
            baseFeePerGas: fullBaseFees(
                current: "0x64",
                next: "0x6e"
            ),
            reward: fullRewards(["0x2", "0x4"])
        )
        let contradictoryRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x2c"),
            feeHistoryResult: .success(validHistory),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let contradiction = await fetchEstimate(
            using: GasService(rpc: contradictoryRPC),
            endpoint: endpoint(rpcURL + "/contradictory-capability"),
            chainID: 44,
            description: "contradictory capability"
        )
        XCTAssertEqual(contradiction.support, .unknown)

        let explicitNullRPC = EthereumCoreRPCStub(
            chainIDResult: .success("0x2d"),
            feeHistoryResult: .failure(
                EthereumRPCError.serverError(
                    -32_601,
                    "Method not found"
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .null
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let explicitNull = await fetchEstimate(
            using: GasService(rpc: explicitNullRPC),
            endpoint: endpoint(rpcURL + "/null-capability"),
            chainID: 45,
            description: "explicit-null capability"
        )
        XCTAssertEqual(explicitNull.support, .unknown)
    }

    func testMissingOrMalformedBlockNumberNeverRequestsUnanchoredHistory() async {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let history = EthereumFeeHistory(
            baseFeePerGas: fullBaseFees(
                current: "0x64",
                next: "0x6e"
            ),
            reward: fullRewards(["0x2", "0x4"])
        )
        let fixtures: [(name: String, number: String?)] = [
            ("missing", nil),
            ("malformed", "latest"),
        ]

        for (index, fixture) in fixtures.enumerated() {
            let rpc = EthereumCoreRPCStub(
                chainIDResult: .success(
                    String.hex(100 + index, withPrefix: true)
                ),
                feeHistoryResult: .success(history),
                latestBlockResult: .success(
                    EthereumLatestBlock(
                        number: fixture.number,
                        baseFeeField: .encoded("0x64")
                    )
                ),
                gasPriceResult: .success("0x70")
            )
            let estimate = await fetchEstimate(
                using: GasService(rpc: rpc),
                endpoint: endpoint(
                    rpcURL + "/invalid-block-number-\(index)"
                ),
                chainID: 100 + index,
                description: fixture.name
            )

            XCTAssertEqual(estimate.support, .unknown, fixture.name)
            XCTAssertEqual(rpc.latestBlockCallCount, 1, fixture.name)
            XCTAssertEqual(rpc.feeHistoryCallCount, 0, fixture.name)
        }

        let paddedRPC = EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(110, withPrefix: true)),
            feeHistoryResult: .success(history),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x01",
                    baseFeeField: .encoded("0x64")
                )
            ),
            gasPriceResult: .success("0x70")
        )
        let anchored = await fetchEstimate(
            using: GasService(rpc: paddedRPC),
            endpoint: endpoint(rpcURL + "/padded-block-number"),
            chainID: 110,
            description: "padded block number"
        )

        XCTAssertEqual(paddedRPC.feeHistoryCallCount, 1)
        XCTAssertEqual(paddedRPC.feeHistoryNewestBlocks, ["0x1"])
        XCTAssertEqual(anchored.support, .eip1559)
        XCTAssertEqual(anchored.currentBaseFee, 100)
        XCTAssertEqual(anchored.nextBaseFee, 110)
        XCTAssertEqual(anchored.info?.recommendedPriorityFee, 2)
    }
}

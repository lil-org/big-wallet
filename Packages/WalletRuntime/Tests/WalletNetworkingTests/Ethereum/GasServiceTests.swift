import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class GasServiceTests: EthereumNetworkingTestCase {
    func testFetchEstimateRequestsExpectedHistoryAndUsesUpperMedianWithNextBaseFee() async {
        let first = ["0xa", "0x1e"]
        let second = ["0xd", "0x21"]
        let third = ["0xb", "0x1f"]
        let fourth = ["0xc", "0x20"]
        let history = EthereumFeeHistory(
            baseFeePerGas:
                Array(repeating: "0xffff", count: 9)
                    + ["0x3", "0x64"],
            reward: [
                first,
                second,
                third,
                fourth,
                first,
                second,
                third,
                fourth,
                first,
                second,
            ]
        )
        let rpc = FakeEthereumRPCClient(feeHistoryResult: .success(history))

        let estimate = await fetchEstimate(using: GasService(rpc: rpc))

        XCTAssertEqual(rpc.feeHistoryCalls.count, 1)
        XCTAssertEqual(rpc.feeHistoryCalls.first?.rpcURL, rpcURL)
        XCTAssertEqual(rpc.feeHistoryCalls.first?.blockCount, 10)
        XCTAssertEqual(rpc.feeHistoryCalls.first?.newestBlock, "0x1")
        XCTAssertEqual(rpc.feeHistoryCalls.first?.rewardPercentiles, [50, 95])
        XCTAssertEqual(rpc.feeHistoryCalls.first?.allowsAlchemyAuthorization, false)
        XCTAssertEqual(estimate.nextBaseFee, 100)
        XCTAssertEqual(estimate.currentBaseFee, 3)
        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(
            estimate.info,
            GasPriceInfo(
                recommendedPriorityFee: 12,
                highPriorityFee: 32
            )
        )
        XCTAssertEqual(curveValues(estimate.info), [6, 12, 32, 64])
    }

    func testFetchEstimatePropagatesTrustedAlchemyAuthorization() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: ["0x1", "0x64"],
            reward: [["0x1", "0x2"]]
        )
        let rpc = FakeEthereumRPCClient(feeHistoryResult: .success(history))

        _ = await fetchEstimate(
            using: GasService(rpc: rpc),
            endpoint: alchemyEndpoint
        )

        XCTAssertEqual(rpc.feeHistoryCalls.first?.allowsAlchemyAuthorization, true)
    }

    func testFeeHistoryRejectsAnyInvalidRowAndRetainsNextBaseFee() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: fullBaseFees(
                current: "0x3",
                next: "0x64"
            ),
            reward: [
                ["0x1", "0x2"],
                ["0x1", "not-hex"],
                ["0x5", "0x6"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
                ["0x1", "0x2"],
            ]
        )
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(history),
            maxPriorityFeeResult: .success("0x0")
        )

        let estimate = await fetchEstimate(using: GasService(rpc: rpc))

        XCTAssertEqual(curveValues(estimate.info), [1, 1, 1, 2])
        XCTAssertEqual(estimate.nextBaseFee, 100)
    }

    func testFeeHistoryAcceptsEqualPercentilesWithoutFallback() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: fullBaseFees(
                current: "0x1",
                next: "0x65"
            ),
            reward: fullRewards(["0x64", "0x64"])
        )
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(history),
            maxPriorityFeeResult: .success("0x0")
        )

        let estimate = await fetchEstimate(using: GasService(rpc: rpc))

        XCTAssertEqual(curveValues(estimate.info), [50, 100, 100, 200])
        XCTAssertEqual(estimate.nextBaseFee, 101)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)

        guard let info = estimate.info else {
            return XCTFail("Expected an editable equal-percentile curve")
        }
        let fixtures: [(Double, BigUInt)] = [
            (0, 50),
            (50, 75),
            (100, 100),
            (150, 150),
            (200, 200),
        ]
        for (position, expectedFee) in fixtures {
            XCTAssertEqual(
                TransactionDraft.priorityFee(
                    atSpeed: position,
                    inRelationTo: info
                ),
                expectedFee
            )
        }
    }

    func testGnosisIncidentZeroRewardsProduceOneWeiTipAnd613WeiCap() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: fullBaseFees(
                current: "0x132",
                next: "0x132"
            ),
            reward: fullRewards(["0x0", "0x0"])
        )
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(history),
            maxPriorityFeeResult: .success("0x0")
        )

        let estimate = await fetchEstimate(using: GasService(rpc: rpc))

        XCTAssertEqual(estimate.nextBaseFee, 306)
        XCTAssertEqual(estimate.info?.recommendedPriorityFee, 1)
        XCTAssertEqual(
            estimate.recommendedEIP1559Fee,
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 613)
        )
    }

    func testInvalidFeeRewardsRetainBaseAndUsePositiveFallback() async {
        let histories: [(String, EthereumFeeHistory)] = [
            (
                "malformed row",
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x1",
                        next: "0x64"
                    ),
                    reward: [["0x1"]]
                        + Array(
                            fullRewards(["0x1", "0x2"])
                                .dropLast()
                        )
                )
            ),
            (
                "descending row",
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x1",
                        next: "0x64"
                    ),
                    reward: [["0x3", "0x2"]]
                        + Array(
                            fullRewards(["0x1", "0x2"])
                                .dropLast()
                        )
                )
            ),
            (
                "invalid hex",
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x1",
                        next: "0x64"
                    ),
                    reward: [["0x1", "invalid"]]
                        + Array(
                            fullRewards(["0x1", "0x2"])
                                .dropLast()
                        )
                )
            ),
            (
                "missing rewards",
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x1",
                        next: "0x64"
                    ),
                    reward: nil
                )
            ),
        ]

        for (name, history) in histories {
            let rpc = FakeEthereumRPCClient(
                feeHistoryResult: .success(history),
                maxPriorityFeeResult: .success("0x0")
            )

            let estimate = await fetchEstimate(using: GasService(rpc: rpc), description: name)

            XCTAssertEqual(
                curveValues(estimate.info),
                [1, 1, 1, 2],
                name
            )
            XCTAssertEqual(
                estimate.nextBaseFee,
                BigUInt(hexString: history.baseFeePerGas.last ?? ""),
                name
            )
            XCTAssertEqual(rpc.feeHistoryCalls.count, 1, name)
            XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1, name)
        }
    }

    func testPriorityDiscoveryFailureDoesNotInventOneWeiSuggestion() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: nil
                )
            )
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "priority discovery failure"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.currentBaseFee, 100)
        XCTAssertEqual(estimate.nextBaseFee, 110)
        XCTAssertNil(estimate.info)
        XCTAssertNil(estimate.gasPrice)
        XCTAssertNil(estimate.recommendedEIP1559Fee)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
    }

    func testValidGasPriceAtOrBelowBaseProducesRealOneWeiFallback() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x64", "0x6e"],
                    reward: nil
                )
            ),
            gasPriceResult: .success("0x64")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "gas-price priority fallback"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.gasPrice, 100)
        XCTAssertEqual(curveValues(estimate.info), [1, 1, 1, 2])
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
    }

    func testGasPriceFallbackSubtractsCurrentBaseWhenNextBaseRises() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x64", "0x6e"],
                    reward: nil
                )
            ),
            gasPriceResult: .success("0x66")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "rising-base gas-price fallback"
        )

        XCTAssertEqual(estimate.currentBaseFee, 100)
        XCTAssertEqual(estimate.nextBaseFee, 110)
        XCTAssertEqual(curveValues(estimate.info), [1, 2, 2, 4])
        XCTAssertEqual(
            estimate.recommendedEIP1559Fee,
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 222)
        )
    }

    func testGasPriceFallbackSubtractsCurrentBaseWhenNextBaseFalls() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x64", "0x32"],
                    reward: nil
                )
            ),
            gasPriceResult: .success("0x66")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "falling-base gas-price fallback"
        )

        XCTAssertEqual(estimate.currentBaseFee, 100)
        XCTAssertEqual(estimate.nextBaseFee, 50)
        XCTAssertEqual(curveValues(estimate.info), [1, 2, 2, 4])
        XCTAssertEqual(
            estimate.recommendedEIP1559Fee,
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 102)
        )
    }

    func testUInt256MaximumAdoptedSuggestionIsCappedToAbsurdityFloor() async {
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let floor = BigUInt(1_000_000_000_000)
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x0", "0x0"],
                    reward: nil
                )
            ),
            maxPriorityFeeResult: .success(
                maximum.toHexString(withPrefix: true)
            ),
            gasPriceResult: .success(
                maximum.toHexString(withPrefix: true)
            )
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "overflowing priority suggestion"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertNil(estimate.gasPrice)
        XCTAssertEqual(estimate.info?.recommendedPriorityFee, floor)
        XCTAssertEqual(
            estimate.recommendedEIP1559Fee,
            .eip1559(
                maxPriorityFeePerGas: floor,
                maxFeePerGas: floor
            )
        )
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
    }

    func testAdoptedPriorityFeeSuggestionIsCapped() async {
        let gwei = BigUInt(1_000_000_000)
        let absurdTip = BigUInt(2_000_000) * gwei

        func estimate(
            currentBaseFee: BigUInt,
            maxPriorityFeeResult: Result<String, Error>,
            gasPriceResult: Result<String, Error> =
                .failure(StubError.expected),
            description: String
        ) async -> GasEstimate {
            let baseFeeHex = currentBaseFee.toHexString(withPrefix: true)
            let rpc = FakeEthereumRPCClient(
                feeHistoryResult: .success(
                    EthereumFeeHistory(
                        baseFeePerGas: fullBaseFees(
                            current: baseFeeHex,
                            next: baseFeeHex
                        ),
                        reward: nil
                    )
                ),
                maxPriorityFeeResult: maxPriorityFeeResult,
                gasPriceResult: gasPriceResult
            )
            return await fetchEstimate(
                using: GasService(rpc: rpc),
                description: description
            )
        }

        let flooredEstimate = await estimate(
            currentBaseFee: BigUInt(100),
            maxPriorityFeeResult: .success(
                absurdTip.toHexString(withPrefix: true)
            ),
            description: "floored absurd suggestion"
        )
        XCTAssertEqual(
            flooredEstimate.info?.recommendedPriorityFee,
            BigUInt(1_000) * gwei
        )
        XCTAssertEqual(
            curveValues(flooredEstimate.info),
            [
                BigUInt(500) * gwei,
                BigUInt(1_000) * gwei,
                BigUInt(1_000) * gwei,
                BigUInt(2_000) * gwei,
            ]
        )

        let largeBaseEstimate = await estimate(
            currentBaseFee: BigUInt(100) * gwei,
            maxPriorityFeeResult: .success(
                absurdTip.toHexString(withPrefix: true)
            ),
            description: "base-relative cap"
        )
        XCTAssertEqual(
            largeBaseEstimate.info?.recommendedPriorityFee,
            BigUInt(1_600) * gwei
        )

        let modestEstimate = await estimate(
            currentBaseFee: BigUInt(100),
            maxPriorityFeeResult: .success("0x2"),
            description: "modest suggestion"
        )
        XCTAssertEqual(curveValues(modestEstimate.info), [1, 2, 2, 4])

        let fallbackGasPrice = absurdTip + BigUInt(100)
        let fallbackEstimate = await estimate(
            currentBaseFee: BigUInt(100),
            maxPriorityFeeResult: .failure(StubError.expected),
            gasPriceResult: .success(
                fallbackGasPrice.toHexString(withPrefix: true)
            ),
            description: "capped gas-price fallback"
        )
        XCTAssertEqual(
            fallbackEstimate.info?.recommendedPriorityFee,
            BigUInt(1_000) * gwei
        )
        XCTAssertEqual(fallbackEstimate.gasPrice, fallbackGasPrice)

        let polygonEstimate = await estimate(
            currentBaseFee: BigUInt(30) * gwei,
            maxPriorityFeeResult: .success(
                (BigUInt(500) * gwei).toHexString(withPrefix: true)
            ),
            description: "polygon-shaped suggestion"
        )
        XCTAssertEqual(
            polygonEstimate.info?.recommendedPriorityFee,
            BigUInt(500) * gwei
        )
    }

    func testShortFeeHistoryUsesAvailableBlocksAndRewardRows() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: ["0x63", "0x64", "0x6e"],
            reward: [
                ["0x1", "0x4"],
                ["0x2", "0x5"],
            ]
        )
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(history),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            )
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "short fee history"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.currentBaseFee, 100)
        XCTAssertEqual(estimate.nextBaseFee, 110)
        XCTAssertEqual(curveValues(estimate.info), [1, 2, 5, 10])
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
    }

    func testGenesisFeeHistoryFallsBackFromMissingRewards() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x0", "0x1"],
                    reward: nil
                )
            ),
            maxPriorityFeeResult: .success("0x0")
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "genesis fee history"
        )

        XCTAssertEqual(estimate.support, .eip1559)
        XCTAssertEqual(estimate.currentBaseFee, 0)
        XCTAssertEqual(estimate.nextBaseFee, 1)
        XCTAssertEqual(estimate.info?.recommendedPriorityFee, 1)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
    }

    func testFeeHistoryRejectsTooFewOrTooManyBaseFees() async {
        let fixtures = [
            EthereumFeeHistory(
                baseFeePerGas: ["0x1"],
                reward: nil
            ),
            EthereumFeeHistory(
                baseFeePerGas: Array(repeating: "0x1", count: 12),
                reward: Array(
                    repeating: ["0x1", "0x2"],
                    count: 11
                )
            ),
        ]

        for (index, history) in fixtures.enumerated() {
            let rpc = FakeEthereumRPCClient(
                feeHistoryResult: .success(history),
                latestBlockResult: .success(
                    EthereumLatestBlock(
                        number: "0x1",
                        baseFeeField: .encoded("0x1")
                    )
                )
            )
            let estimate = await fetchEstimate(
                using: GasService(rpc: rpc),
                description: "invalid fee count \(index)"
            )

            XCTAssertEqual(estimate.support, .unknown)
            XCTAssertNil(estimate.info)
            XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)
        }
    }

    func testShortFeeHistoryStillRequiresLatestBlockAnchor() async {
        let rpc = FakeEthereumRPCClient(
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x63", "0x64", "0x6e"],
                    reward: [
                        ["0x1", "0x4"],
                        ["0x2", "0x5"],
                    ]
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x65")
                )
            )
        )

        let estimate = await fetchEstimate(
            using: GasService(rpc: rpc),
            description: "short history anchor mismatch"
        )

        XCTAssertEqual(estimate.support, .unknown)
        XCTAssertEqual(estimate.currentBaseFee, 101)
        XCTAssertNil(estimate.info)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 0)
    }

    func testInvalidNextBaseFeeRemainsUnknownAndUsesLatestBlockFallback() async {
        let history = EthereumFeeHistory(
            baseFeePerGas: ["0x1", "invalid"],
            reward: [["0x1", "0x2"]]
        )
        let rpc = FakeEthereumRPCClient(feeHistoryResult: .success(history))

        let estimate = await fetchEstimate(using: GasService(rpc: rpc))

        XCTAssertEqual(
            estimate,
            GasEstimate(
                info: nil,
                nextBaseFee: 1,
                currentBaseFee: 1,
                support: .unknown
            )
        )
    }

    func testFeeHistoryErrorReturnsUnknownEstimate() async {
        let rpc = FakeEthereumRPCClient(feeHistoryResult: .failure(StubError.expected))
        let estimate = await fetchEstimate(using: GasService(rpc: rpc))
        XCTAssertEqual(estimate, GasEstimate(info: nil, nextBaseFee: nil))
        XCTAssertEqual(rpc.feeHistoryCalls.count, 1)
    }
}

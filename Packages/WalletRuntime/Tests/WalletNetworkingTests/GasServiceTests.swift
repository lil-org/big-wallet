// ∅ 2026 lil org

import XCTest
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking

@MainActor
final class GasServiceTests: XCTestCase {

    private let rpcURL = "https://rpc.example/\(UUID().uuidString)"
    private let alchemyRPCURL = "https://eth-mainnet.g.alchemy.com/v2"
    private let fetchedInfo = GasPriceInfo(
        recommendedPriorityFee: 200,
        highPriorityFee: 300
    )

    private var alchemyEndpoint: EthereumRPCEndpoint {
        return .catalog(
            URL(string: alchemyRPCURL)!,
            alchemyNetwork: "eth-mainnet"
        )
    }

    private func endpoint(_ value: String) -> EthereumRPCEndpoint {
        return .unauthenticated(URL(string: value)!)
    }

    private func editedFields(
        for transaction: TransactionDraft,
        nonce: String? = nil,
        gasPrice: String? = nil,
        priority: String? = nil,
        cap: String? = nil
    ) -> TransactionDraft.EditableFields {
        let fields = transaction.editableFields
        return TransactionDraft.EditableFields(
            nonce: nonce ?? fields.nonce,
            gasPriceGwei: gasPrice ?? fields.gasPriceGwei,
            maxPriorityFeePerGasGwei: priority ?? fields.maxPriorityFeePerGasGwei,
            maxFeePerGasGwei: cap ?? fields.maxFeePerGasGwei
        )
    }

    private func fullBaseFees(
        current: String,
        next: String
    ) -> [String] {
        Array(repeating: current, count: 10) + [next]
    }

    private func fullRewards(_ row: [String]) -> [[String]] {
        Array(repeating: row, count: 10)
    }

    private func curveValues(_ info: GasPriceInfo?) -> [BigUInt]? {
        guard let info else { return nil }
        return [
            info.minimumSliderPriorityFee,
            info.recommendedPriorityFee,
            info.highPriorityFee,
            info.maximumSliderPriorityFee,
        ]
    }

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

    func testRelativeCurveUsesHalfAndDoubleReference() async {
        XCTAssertEqual(
            curveValues(GasPriceInfo.relative(to: 100)),
            [50, 100, 100, 200]
        )
        XCTAssertEqual(
            curveValues(GasPriceInfo.relative(to: 101)),
            [50, 101, 101, 202]
        )
    }

    func testRelativeCurveHandlesTinyReferences() async {
        XCTAssertEqual(curveValues(GasPriceInfo.relative(to: 1)), [1, 1, 1, 2])
        XCTAssertEqual(curveValues(GasPriceInfo.relative(to: 2)), [1, 2, 2, 4])
    }

    func testRelativeCurveRejectsZeroAndSaturatesAtUInt256Maximum() async {
        XCTAssertNil(GasPriceInfo.relative(to: 0))
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let expectedMinimum = maximum.quotientAndRemainder(
            dividingBy: 2
        ).quotient
        XCTAssertEqual(
            curveValues(GasPriceInfo.relative(to: maximum)),
            [expectedMinimum, maximum, maximum, maximum]
        )
        XCTAssertNil(GasPriceInfo.relative(to: maximum + BigUInt(1)))
    }

    func testSpeedPriorityFeeReportsKnownZeroForLegacyTransaction() async {
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .legacy(gasPrice: 100),
            currentBaseFeePerGas: 100
        )

        XCTAssertEqual(
            GasSpeedConfiguration().speedPriorityFeePerGas(
                for: transaction
            ),
            0
        )
    }

    func testGasSpeedConfigurationKeepsRPCInfoWhenItArrivesFirst() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        XCTAssertFalse(configuration.installTransactionFallback(feePerGas: 100))
        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertFalse(configuration.didUserSetFee)
    }

    func testGasSpeedConfigurationReplacesTransactionFallbackBeforeInteraction() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        XCTAssertEqual(curveValues(configuration.info), [50, 100, 100, 200])
        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        XCTAssertEqual(configuration.info, fetchedInfo)
    }

    func testGasSpeedConfigurationFreezesCurveWithoutCommittingGasPrice() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        configuration.markGasSliderInteraction()

        XCTAssertFalse(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        XCTAssertFalse(configuration.installTransactionFallback(feePerGas: 200))
        XCTAssertEqual(curveValues(configuration.info), [50, 100, 100, 200])
        XCTAssertFalse(configuration.didUserSetFee)
    }

    func testGasSpeedConfigurationDoesNotClampPriorityFallbackToBaseFee() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        XCTAssertFalse(configuration.applyFetchedEstimate(.init(info: nil, nextBaseFee: 90)))
        XCTAssertEqual(curveValues(configuration.info), [50, 100, 100, 200])
        XCTAssertFalse(configuration.didUserSetFee)
    }

    func testNilFetchedCurveClearsLiveCurveWithoutFallbackResurrection() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertNil(configuration.info)
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 200)
        )
        XCTAssertNil(configuration.info)

        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 120)
            )
        )
        XCTAssertEqual(configuration.info, fetchedInfo)
    }

    func testNilFetchedCurvePreservesIntentionalRelativeFallback() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(
            configuration.installTransactionFallback(feePerGas: 100)
        )
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertEqual(
            curveValues(configuration.info),
            [50, 100, 100, 200]
        )
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 200)
        )
        XCTAssertEqual(
            curveValues(configuration.info),
            [50, 100, 100, 200]
        )
    }

    func testFrozenNilFetchedCurvePreservesRelativeFallbackOnRelease() async {
        var configuration = GasSpeedConfiguration()
        XCTAssertTrue(
            configuration.installTransactionFallback(feePerGas: 100)
        )
        guard let relativeInfo = configuration.info else {
            return XCTFail("Expected the relative fallback curve")
        }
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        transaction.setFeeForSpeed(
            value: 0,
            inRelationTo: relativeInfo
        )
        configuration.recordSelectedSliderPosition(0, for: transaction)
        XCTAssertEqual(configuration.sliderPosition(for: transaction), 0)
        configuration.markGasSliderInteraction()

        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertEqual(
            curveValues(configuration.info),
            [50, 100, 100, 200]
        )

        XCTAssertTrue(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertEqual(
            curveValues(configuration.info),
            [50, 100, 100, 200]
        )
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 200)
        )
    }

    func testFrozenNilFetchedCurveClearsLiveCurveOnInteractionEnd() async {
        var configuration = GasSpeedConfiguration()
        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
        configuration.markGasSliderInteraction()

        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertEqual(configuration.info, fetchedInfo)

        XCTAssertTrue(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertNil(configuration.info)
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 200)
        )
    }

    func testManualGasCommitRecentersRelativeFallback() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        configuration.commitManualFee(.legacy(gasPrice: 140))

        XCTAssertEqual(curveValues(configuration.info), [70, 140, 140, 280])
        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertTrue(configuration.didUserSetFee)
    }

    func testManualLegacyCommitUsesEffectivePriorityForFallbackCurve()
        async throws
    {
        var configuration = GasSpeedConfiguration()
        XCTAssertTrue(
            configuration.installTransactionFallback(feePerGas: 100)
        )

        configuration.commitManualFee(
            .legacy(gasPrice: 140),
            baseFeePerGas: 100
        )

        let info = try XCTUnwrap(configuration.info)
        XCTAssertEqual(curveValues(info), [20, 40, 40, 80])
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .legacy(gasPrice: 140),
            feeSource: .manual,
            currentBaseFeePerGas: 100
        )
        transaction.setFeeForSpeed(
            value: 100,
            inRelationTo: info
        )
        XCTAssertEqual(
            transaction.preparedFee,
            .legacy(gasPrice: 140)
        )
    }

    func testManualLegacyCommitRejectsNonpositiveEffectivePriority() async {
        for gasPrice in [BigUInt(100), BigUInt(99)] {
            var configuration = GasSpeedConfiguration()
            XCTAssertTrue(
                configuration.installTransactionFallback(feePerGas: 100)
            )

            configuration.commitManualFee(
                .legacy(gasPrice: gasPrice),
                baseFeePerGas: 100
            )

            XCTAssertNil(configuration.info)
            XCTAssertTrue(configuration.didUserSetFee)
        }
    }

    func testManualFeeCommitUnfreezesAndAppliesPendingLiveCurve() async {
        var configuration = GasSpeedConfiguration()
        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        configuration.markGasSliderInteraction()
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )

        configuration.commitManualFee(.legacy(gasPrice: 140))

        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertTrue(configuration.didUserSetFee)
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
    }

    func testManualGasCommitPreservesLiveCurve() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        configuration.commitManualFee(.legacy(gasPrice: 1_000))

        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertTrue(configuration.didUserSetFee)
    }

    func testSuggestedFeeCommitClearsOverrideAndAdoptsPendingLiveCurve() async {
        var configuration = GasSpeedConfiguration()
        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        configuration.markGasSliderInteraction()
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
        configuration.markGasSliderFeeChange()

        XCTAssertTrue(configuration.commitSuggestedFee())
        XCTAssertFalse(configuration.didUserSetFee)
    }

    func testUnrepresentableManualGasCommitClearsRelativeFallback() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        configuration.commitManualFee(nil)

        XCTAssertNil(configuration.info)
        XCTAssertTrue(configuration.didUserSetFee)
    }

    func testUnrepresentableManualGasCommitPreservesLiveCurve() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        configuration.commitManualFee(nil)

        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertTrue(configuration.didUserSetFee)
    }

    func testNonceOnlyEditLeavesFallbackEligibleForLiveReplacement() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertTrue(configuration.installTransactionFallback(feePerGas: 100))
        XCTAssertTrue(configuration.applyFetchedEstimate(.init(info: fetchedInfo, nextBaseFee: 100)))
        XCTAssertEqual(configuration.info, fetchedInfo)
        XCTAssertFalse(configuration.didUserSetFee)
    }

    func testGasSpeedConfigurationRejectsInvalidTransactionGasPrices() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertFalse(configuration.installTransactionFallback(feePerGas: 0))
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        XCTAssertFalse(
            configuration.installTransactionFallback(
                feePerGas: maximum + BigUInt(1)
            )
        )
        XCTAssertNil(configuration.info)
    }

    func testGasSpeedConfigurationRepeatedStartsRetainLatestPendingCurve() async {
        let firstInfo = GasPriceInfo(
            recommendedPriorityFee: 20,
            highPriorityFee: 40
        )
        let latestInfo = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 400
        )
        var configuration = GasSpeedConfiguration()

        configuration.markGasSliderInteraction()
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: firstInfo, nextBaseFee: 100)
            )
        )
        configuration.markGasSliderInteraction()
        XCTAssertTrue(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertEqual(configuration.info, firstInfo)

        configuration.markGasSliderInteraction()
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: latestInfo, nextBaseFee: 120)
            )
        )
        configuration.markGasSliderInteraction()
        XCTAssertTrue(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertEqual(configuration.info, latestInfo)
    }

    func testVerifiedUnavailableCanReceiveAndRetainManualFallback() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 100)
            )
        )
        configuration.commitManualFee(.legacy(gasPrice: 140))
        XCTAssertEqual(
            curveValues(configuration.info),
            [70, 140, 140, 280]
        )
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertEqual(
            curveValues(configuration.info),
            [70, 140, 140, 280]
        )
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 200)
        )
    }

    func testGasSpeedConfigurationUnchangedOperationsReturnFalse() async {
        var configuration = GasSpeedConfiguration()

        XCTAssertFalse(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertFalse(configuration.commitSuggestedFee())
        XCTAssertTrue(
            configuration.installTransactionFallback(feePerGas: 100)
        )
        XCTAssertFalse(
            configuration.installTransactionFallback(feePerGas: 100)
        )
        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: fetchedInfo, nextBaseFee: 100)
            )
        )
        configuration.markGasSliderInteraction()
        XCTAssertFalse(
            configuration.endGasSliderInteraction(didChangeFee: false)
        )
        XCTAssertFalse(configuration.commitSuggestedFee())
        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
        XCTAssertFalse(
            configuration.applyFetchedEstimate(
                .init(info: nil, nextBaseFee: 110)
            )
        )
    }

    func testAutomaticRecommendationMapsToCenterPosition() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 1,
            highPriorityFee: 1
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 306)
        )
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 306
        )

        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            100,
            accuracy: 0.000_001
        )
    }

    func testSelectedContinuousSliderPositionsArePreserved() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 400
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 100)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 200,
                maxFeePerGas: 400
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        let positions = [0.0, 25, 50, 75, 100, 125, 150, 175, 200]

        for position in positions {
            transaction.setFeeForSpeed(
                value: position,
                inRelationTo: info
            )
            configuration.recordSelectedSliderPosition(
                position,
                for: transaction
            )
            XCTAssertEqual(
                configuration.sliderPosition(for: transaction),
                position,
                accuracy: 0.000_001
            )
        }
    }

    func testRefreshedCurveInvalidatesSelectionAndRederivesPosition() async {
        let originalInfo = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 400
        )
        let refreshedInfo = GasPriceInfo(
            recommendedPriorityFee: 300,
            highPriorityFee: 400
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: originalInfo, nextBaseFee: 100)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 200,
                maxFeePerGas: 400
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        transaction.setFeeForSpeed(value: 50, inRelationTo: originalInfo)
        configuration.recordSelectedSliderPosition(50, for: transaction)

        XCTAssertTrue(
            configuration.applyFetchedEstimate(
                .init(info: refreshedInfo, nextBaseFee: 100)
            )
        )
        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            0,
            accuracy: 0.000_001
        )
    }

    func testManualAndDappRecommendedFeesMapToCenterPosition() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 400
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 100)
        )

        for source in [TransactionFeeSource.manual, .dapp] {
            let transaction = TransactionDraft(
                from: "0x0",
                to: "0x1",
                value: nil,
                data: "0x",
                preparedFee: .eip1559(
                    maxPriorityFeePerGas: 200,
                    maxFeePerGas: 400
                ),
                feeSource: source,
                currentBaseFeePerGas: 100
            )
            XCTAssertEqual(
                configuration.sliderPosition(for: transaction),
                100,
                accuracy: 0.000_001
            )
        }
    }

    func testMixedProvenanceAutomaticPriorityMapsToCenterPosition() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 1,
            highPriorityFee: 1
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 306)
        )
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: 613
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            ),
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .automatic,
                maxFeePerGas: .dapp
            ),
            currentBaseFeePerGas: 306
        )

        XCTAssertEqual(transaction.feeSource, .dapp)
        XCTAssertEqual(transaction.speedPriorityFeeSource, .automatic)
        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            100,
            accuracy: 0.000_001
        )
    }

    func testMixedProvenanceSliderPriorityKeepsSelectedDuplicatePosition() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 1,
            highPriorityFee: 1
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 306)
        )
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            ),
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .slider,
                maxFeePerGas: .dapp
            ),
            currentBaseFeePerGas: 306
        )
        configuration.recordSelectedSliderPosition(20, for: transaction)

        XCTAssertEqual(transaction.feeSource, .dapp)
        XCTAssertEqual(transaction.speedPriorityFeeSource, .slider)
        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            20,
            accuracy: 0.000_001
        )
    }

    func testSelectedSliderPositionPersistsAcrossIntegerWeiDuplicates() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 1,
            highPriorityFee: 1
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 306)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 306
        )
        transaction.setFeeForSpeed(value: 20, inRelationTo: info)
        configuration.recordSelectedSliderPosition(20, for: transaction)

        XCTAssertEqual(
            transaction.currentFeeInRelationTo(info: info),
            100
        )
        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            20,
            accuracy: 0.000_001
        )
        configuration.synchronizeSelectedSliderPosition(with: transaction)
        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            20,
            accuracy: 0.000_001
        )
    }

    func testAuthoritativePreparedFeeInvalidatesStaleSliderSelection() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 300
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 100)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 200,
                maxFeePerGas: 400
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        transaction.setFeeForSpeed(value: 50, inRelationTo: info)
        configuration.recordSelectedSliderPosition(50, for: transaction)

        let authoritative = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 200,
                maxFeePerGas: 400
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        configuration.synchronizeSelectedSliderPosition(
            with: authoritative
        )

        XCTAssertEqual(
            configuration.sliderPosition(for: authoritative),
            100,
            accuracy: 0.000_001
        )
    }

    func testManualCommitClearsDuplicateWeiSliderSelection() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 1,
            highPriorityFee: 1
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 306)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 306
        )
        transaction.setFeeForSpeed(value: 20, inRelationTo: info)
        configuration.recordSelectedSliderPosition(20, for: transaction)
        configuration.commitManualFee(transaction.preparedFee)

        XCTAssertEqual(
            configuration.sliderPosition(for: transaction),
            100
        )
    }

    func testFallbackRecommendationIsAtSliderCenter() async throws {
        let info = try XCTUnwrap(GasPriceInfo.relative(to: 100))
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x")
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)

        XCTAssertEqual(
            transaction.currentFeeInRelationTo(info: info),
            100,
            accuracy: 0.000_001
        )
    }

    func testFallbackCurveRemainsEditableAcrossBothHalves() async throws {
        let info = try XCTUnwrap(GasPriceInfo.relative(to: 100))
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x")
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)
        let fixtures: [(Double, BigUInt)] = [
            (0, 50),
            (50, 75),
            (100, 100),
            (150, 150),
            (200, 200),
        ]

        for (position, expectedFee) in fixtures {
            transaction.setFeeForSpeed(value: position, inRelationTo: info)
            XCTAssertEqual(transaction.gasPriceValue, expectedFee)
        }
    }

    func testGasSliderInterpolationSaturatesAtUInt256Maximum() async throws {
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let info = GasPriceInfo(
            recommendedPriorityFee: maximum - BigUInt(2),
            highPriorityFee: maximum
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: String.hex(1),
            value: nil,
            data: "0x"
        )

        transaction.setFeeForSpeed(value: 0, inRelationTo: info)
        XCTAssertEqual(
            transaction.gasPriceValue,
            (maximum - BigUInt(2)).quotientAndRemainder(
                dividingBy: 2
            ).quotient
        )

        transaction.setFeeForSpeed(value: 100, inRelationTo: info)
        XCTAssertEqual(transaction.gasPriceValue, maximum - BigUInt(2))

        transaction.setFeeForSpeed(
            value: Double(100).nextDown,
            inRelationTo: info
        )
        let valueBelowRecommendation = try XCTUnwrap(transaction.gasPriceValue)
        XCTAssertLessThanOrEqual(
            valueBelowRecommendation,
            maximum - BigUInt(2)
        )

        transaction.setFeeForSpeed(value: 200, inRelationTo: info)
        XCTAssertEqual(transaction.gasPriceValue, maximum)
    }

    func testGasSliderInterpolationPreservesNormalFlooringAndRejectsInvalidValues() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 200,
            highPriorityFee: 400
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: String.hex(1),
            value: nil,
            data: "0x"
        )

        transaction.setFeeForSpeed(value: 50, inRelationTo: info)
        XCTAssertEqual(transaction.gasPriceValue, BigUInt(150))

        let validGasPrice = transaction.gasPrice
        for invalidValue in [Double.nan, Double.infinity, -Double.infinity, -1, 201] {
            transaction.setFeeForSpeed(
                value: invalidValue,
                inRelationTo: info
            )
            XCTAssertEqual(transaction.gasPrice, validGasPrice)
        }
    }

    func testSliderPositionClampsFeesOutsideCurve() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 100,
            highPriorityFee: 200
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: String.hex(49),
            value: nil,
            data: "0x"
        )

        XCTAssertEqual(transaction.currentFeeInRelationTo(info: info), 0)

        transaction.setPreparedFee(.legacy(gasPrice: 401), source: .dapp)
        XCTAssertEqual(transaction.currentFeeInRelationTo(info: info), 200)
    }

    func testSliderPositionRoundTripsNondivisibleFeesInBothHalves() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 11,
            highPriorityFee: 13
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: String.hex(6),
            value: nil,
            data: "0x"
        )

        let lowerPosition = transaction.currentFeeInRelationTo(info: info)
        XCTAssertGreaterThan(lowerPosition, 0)
        XCTAssertLessThan(lowerPosition, 100)
        XCTAssertEqual(
            TransactionDraft.priorityFee(
                atSpeed: lowerPosition,
                inRelationTo: info
            ),
            6
        )

        transaction.setPreparedFee(.legacy(gasPrice: 12), source: .dapp)
        let upperPosition = transaction.currentFeeInRelationTo(info: info)
        XCTAssertGreaterThan(upperPosition, 100)
        XCTAssertLessThan(upperPosition, 200)
        XCTAssertEqual(
            TransactionDraft.priorityFee(
                atSpeed: upperPosition,
                inRelationTo: info
            ),
            12
        )
    }

    func testSaturatedSliderEndpointLeavesEIP1559FeeAndPositionUnchanged() async {
        let maximum = TransactionDraft.maximumUInt256
        let info = GasPriceInfo(
            recommendedPriorityFee: maximum - BigUInt(2),
            highPriorityFee: maximum
        )
        var configuration = GasSpeedConfiguration()
        _ = configuration.applyFetchedEstimate(
            .init(info: info, nextBaseFee: 1)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 3
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 1
        )
        let originalFee = transaction.preparedFee

        transaction.setFeeForSpeed(value: 200, inRelationTo: info)
        configuration.recordSelectedSliderPosition(200, for: transaction)

        XCTAssertEqual(transaction.preparedFee, originalFee)
        XCTAssertEqual(transaction.feeSource, .automatic)
        XCTAssertEqual(configuration.sliderPosition(for: transaction), 0)
    }

    func testType2SpeedSliderMapsPriorityAndDerivesFreshFeeCap() async {
        let info = GasPriceInfo(
            recommendedPriorityFee: 20,
            highPriorityFee: 80
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 20,
                maxFeePerGas: 220
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )

        transaction.setFeeForSpeed(value: 0, inRelationTo: info)
        XCTAssertEqual(
            transaction.preparedFee,
            .eip1559(maxPriorityFeePerGas: 10, maxFeePerGas: 210)
        )
        transaction.setFeeForSpeed(value: 50, inRelationTo: info)
        XCTAssertEqual(
            transaction.preparedFee,
            .eip1559(maxPriorityFeePerGas: 15, maxFeePerGas: 215)
        )
        XCTAssertEqual(
            transaction.currentFeeInRelationTo(info: info),
            50,
            accuracy: 0.000_001
        )
        transaction.setFeeForSpeed(value: 100, inRelationTo: info)
        XCTAssertEqual(
            transaction.preparedFee,
            .eip1559(maxPriorityFeePerGas: 20, maxFeePerGas: 220)
        )
        transaction.setFeeForSpeed(value: 150, inRelationTo: info)
        XCTAssertEqual(
            transaction.preparedFee,
            .eip1559(maxPriorityFeePerGas: 90, maxFeePerGas: 290)
        )
        XCTAssertEqual(
            transaction.currentFeeInRelationTo(info: info),
            150,
            accuracy: 0.000_001
        )
        transaction.setFeeForSpeed(value: 200, inRelationTo: info)
        XCTAssertEqual(
            transaction.preparedFee,
            .eip1559(maxPriorityFeePerGas: 160, maxFeePerGas: 360)
        )
        XCTAssertEqual(
            transaction.currentFeeInRelationTo(info: info),
            200,
            accuracy: 0.000_001
        )
        XCTAssertEqual(transaction.feeSource, .slider)
    }

    func testExactGasPriceParserSupportsFractionalAndUIntOverflowValues() async throws {
        XCTAssertEqual(TransactionDraft.gasPriceWei(fromGwei: "1.5"), BigUInt(1_500_000_000))
        XCTAssertEqual(TransactionDraft.gasPriceWei(fromGwei: ".0000000015"), BigUInt(2))
        XCTAssertEqual(TransactionDraft.gasPriceWei(fromGwei: ".0000000025"), BigUInt(2))
        XCTAssertNil(TransactionDraft.gasPriceWei(fromGwei: ""))
        XCTAssertNil(TransactionDraft.gasPriceWei(fromGwei: "1.2.3"))
        XCTAssertNil(TransactionDraft.gasPriceWei(fromGwei: "not-a-number"))
        XCTAssertNil(TransactionDraft.gasPriceWei(fromGwei: "1.000000000١"))

        let largeGasPrice = try XCTUnwrap(TransactionDraft.gasPriceWei(fromGwei: "18446744074"))
        XCTAssertGreaterThan(largeGasPrice, BigUInt(UInt64.max))

        var transaction = TransactionDraft(
            from: "0x0", to: "0x1", gasPrice: largeGasPrice.hexString, value: nil, data: "0x",
            feeIntent: .automatic, feeSource: .automatic
        )
        XCTAssertEqual(transaction.gasPriceValue, largeGasPrice)
        XCTAssertEqual(TransactionDraft.gasPriceWei(fromGwei: try XCTUnwrap(transaction.editableGasPriceGwei)), largeGasPrice)

        transaction.setPreparedFee(.legacy(gasPrice: 1_234_567_890), source: .automatic)
        XCTAssertEqual(transaction.gasPriceGwei, "1\(Locale.current.decimalSeparator ?? ".")23456789")
        XCTAssertEqual(transaction.editableGasPriceGwei, "1.23456789")
    }

    func testTransactionEditableFieldsProjectCanonicalEditorValues() async {
        let empty = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x"
        )
        XCTAssertEqual(
            empty.editableFields,
            TransactionDraft.EditableFields(
                nonce: "",
                gasPriceGwei: "",
                maxPriorityFeePerGasGwei: "",
                maxFeePerGasGwei: ""
            )
        )

        let legacy = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x7",
            value: nil,
            data: "0x",
            preparedFee: .legacy(gasPrice: 1_234_567_890)
        )
        XCTAssertEqual(legacy.editableFields.nonce, "7")
        XCTAssertEqual(legacy.editableFields.gasPriceGwei, "1.23456789")

        let dynamic = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x8",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1_500_000_000,
                maxFeePerGas: 2_000_000_000
            )
        )
        XCTAssertEqual(dynamic.editableFields.nonce, "8")
        XCTAssertEqual(dynamic.editableFields.maxPriorityFeePerGasGwei, "1.5")
        XCTAssertEqual(dynamic.editableFields.maxFeePerGasGwei, "2")
    }

    func testEditorUsesFinalTextToPreserveOriginalFeeOwnership() async throws {
        let chain = makeNetwork(chainID: 1)
        for source in [TransactionFeeSource.automatic, .dapp, .slider, .manual] {
            let transaction = TransactionDraft(
                from: "0x0", to: "0x1", nonce: "0x7", value: nil, data: "0x",
                preparedFee: .legacy(gasPrice: 1_000_000_000),
                feeSource: source
            )
            let changed = try XCTUnwrap(transaction.edits(
                from: editedFields(for: transaction, gasPrice: "2"),
                on: chain
            ))
            XCTAssertEqual(changed.preparedFee, .legacy(gasPrice: 2_000_000_000))
            XCTAssertEqual(changed.replacementFeeProvenance, .init(gasPrice: .manual))
            XCTAssertFalse(changed.restoresSuggestedFee)
            XCTAssertEqual(
                transaction.edits(from: transaction.editableFields, on: chain),
                TransactionDraft.Edits()
            )
            XCTAssertEqual(transaction.feeSource, source)
            XCTAssertEqual(transaction.nonce, "0x7")
        }
    }

    func testEditorAllowsNonceOnlyChangesWithUnchangedInvalidFees() async throws {
        let chain = makeNetwork(chainID: 1)
        let invalidFees: [PreparedTransactionFee?] = [
            nil,
            .legacy(gasPrice: 0),
            .legacy(gasPrice: 1),
            .legacy(gasPrice: TransactionDraft.maximumUInt256),
            .eip1559(maxPriorityFeePerGas: 3, maxFeePerGas: 2),
        ]
        for fee in invalidFees {
            var transaction = TransactionDraft(
                from: "0x0", to: "0x1", nonce: "0x1", gas: "0x2",
                value: nil, data: "0x", preparedFee: fee,
                currentBaseFeePerGas: 2
            )
            XCTAssertFalse(transaction.isReadyForApproval(on: chain))
            XCTAssertEqual(
                transaction.edits(from: transaction.editableFields, on: chain),
                TransactionDraft.Edits()
            )
            let edits = try XCTUnwrap(transaction.edits(
                from: editedFields(for: transaction, nonce: "2"),
                on: chain
            ))
            XCTAssertEqual(edits, TransactionDraft.Edits(nonce: 2))
            XCTAssertTrue(transaction.apply(edits))
            XCTAssertEqual(transaction.preparedFee, fee)
            XCTAssertFalse(transaction.isReadyForApproval(on: chain))
        }
    }

    func testEditorAcceptsMaximumTransactionNonceAndRejectsOversizedEdits() async throws {
        let chain = makeNetwork(chainID: 1)
        let maximum = UInt64.max - 1
        var transaction = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x0",
            value: nil, data: "0x", preparedFee: .legacy(gasPrice: 1_000_000_000)
        )
        let maximumEdit = try XCTUnwrap(transaction.edits(from: editedFields(for: transaction, nonce: String(maximum)), on: chain))
        XCTAssertTrue(transaction.apply(maximumEdit))
        XCTAssertEqual(transaction.editableFields.nonce, String(maximum))
        let edits = try XCTUnwrap(transaction.edits(
            from: editedFields(for: transaction, gasPrice: "2"),
            on: chain
        ))
        XCTAssertNil(edits.nonce)
        XCTAssertEqual(edits.preparedFee, .legacy(gasPrice: 2_000_000_000))

        for nonce in ["", "-1", "abc", String(UInt64.max), "18446744073709551616"] {
            XCTAssertNil(transaction.edits(
                from: editedFields(for: transaction, nonce: nonce, gasPrice: "2"),
                on: chain
            ))
        }
        XCTAssertFalse(transaction.apply(.init(nonce: UInt.max)))
        XCTAssertEqual(transaction.decimalNonceString, String(maximum))
    }

    func testEditorRestoresAutomaticNonceOnlyForAnExplicitReset() async throws {
        let chain = makeNetwork(chainID: 1)
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x",
            preparedFee: .legacy(gasPrice: 1_000_000_000))
        transaction.setSuggestedNonce("0x7")
        let feeOnly = try XCTUnwrap(transaction.edits(from: editedFields(for: transaction, gasPrice: "2"), on: chain))
        XCTAssertTrue(transaction.apply(feeOnly))
        XCTAssertTrue(transaction.nonceIsAutomatic)
        let explicitCurrent = try XCTUnwrap(transaction.edits(from: transaction.editableFields, on: chain, nonceInput: .manual))
        XCTAssertTrue(transaction.apply(explicitCurrent))
        XCTAssertEqual(transaction.decimalNonceString, "7")
        XCTAssertFalse(transaction.nonceIsAutomatic)
        let manual = try XCTUnwrap(transaction.edits(from: editedFields(for: transaction, nonce: "3"), on: chain))
        XCTAssertTrue(transaction.apply(manual))
        XCTAssertFalse(transaction.nonceIsAutomatic)

        let typedSuggestion = try XCTUnwrap(transaction.edits(from: editedFields(for: transaction, nonce: "7"), on: chain))
        XCTAssertTrue(transaction.apply(typedSuggestion))
        XCTAssertFalse(transaction.nonceIsAutomatic)
        let reset = try XCTUnwrap(transaction.edits(from: transaction.editableFields, on: chain, nonceInput: .automatic))
        XCTAssertTrue(transaction.apply(reset))
        XCTAssertNil(transaction.nonce)
        XCTAssertTrue(transaction.nonceIsAutomatic)
        XCTAssertEqual(transaction.edits(from: transaction.editableFields, on: chain, nonceInput: .automatic), TransactionDraft.Edits())

        let large = BigUInt(UInt64.max - 1)
        transaction.setSuggestedNonce(large.toHexString(withPrefix: true))
        XCTAssertEqual(transaction.nonce, large.toHexString(withPrefix: true))
        XCTAssertTrue(transaction.nonceIsAutomatic)
        let explicitFullWidth = try XCTUnwrap(transaction.edits(from: transaction.editableFields, on: chain, nonceInput: .manual))
        XCTAssertTrue(transaction.apply(explicitFullWidth))
        XCTAssertEqual(transaction.editableFields.nonce, large.description)
        XCTAssertFalse(transaction.nonceIsAutomatic)
        transaction.estimatedGasLimit = "0xffff"
        let fetchPending = try XCTUnwrap(transaction.edits(from: transaction.editableFields, on: chain, nonceInput: .automatic))
        XCTAssertTrue(transaction.apply(fetchPending))
        XCTAssertNil(transaction.nonce)
        XCTAssertNil(transaction.estimatedGasLimit)
        XCTAssertTrue(transaction.nonceIsAutomatic)
    }

    func testEditorPreservesMixedFeeOwnershipAndRetiresSliderOwnershipTogether() async throws {
        let chain = makeNetwork(chainID: 1)
        var transaction = TransactionDraft(
            from: "0x0", to: "0x1", value: nil, data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1_000_000_000,
                maxFeePerGas: 3_000_000_000
            ),
            feeProvenance: .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .automatic)
        )
        let capEdit = try XCTUnwrap(transaction.edits(
            from: editedFields(for: transaction, cap: "4"), on: chain
        ))
        XCTAssertEqual(
            capEdit.replacementFeeProvenance,
            .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .manual)
        )
        let priorityEdit = try XCTUnwrap(transaction.edits(
            from: editedFields(for: transaction, priority: "2"), on: chain
        ))
        XCTAssertEqual(
            priorityEdit.replacementFeeProvenance,
            .init(maxPriorityFeePerGas: .manual, maxFeePerGas: .automatic)
        )
        XCTAssertEqual(
            transaction.edits(from: transaction.editableFields, on: chain),
            TransactionDraft.Edits()
        )

        for provenance in [
            TransactionFeeProvenance(maxPriorityFeePerGas: .slider, maxFeePerGas: .automatic),
            TransactionFeeProvenance(maxPriorityFeePerGas: .dapp, maxFeePerGas: .slider),
        ] {
            transaction.feeProvenance = provenance
            for fields in [
                editedFields(for: transaction, cap: "4"),
                editedFields(for: transaction, priority: "2"),
            ] {
                let edits = try XCTUnwrap(transaction.edits(from: fields, on: chain))
                XCTAssertEqual(
                    edits.replacementFeeProvenance,
                    .init(maxPriorityFeePerGas: .manual, maxFeePerGas: .manual)
                )
            }
            XCTAssertEqual(
                transaction.edits(from: transaction.editableFields, on: chain),
                TransactionDraft.Edits()
            )
        }
    }

    func testEditorExplicitResetRestoresOwnershipEvenAtSameFeeValues() async throws {
        let chain = makeNetwork(chainID: 1)
        for fee in [
            PreparedTransactionFee.legacy(gasPrice: 1_000_000_000),
            PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: 1_000_000_000,
                maxFeePerGas: 3_000_000_000
            ),
        ] {
            var transaction = TransactionDraft(
                from: "0x0", to: "0x1", value: nil, data: "0x",
                preparedFee: fee, feeSource: .manual
            )
            let edits = try XCTUnwrap(transaction.edits(
                from: transaction.editableFields, on: chain, resettingFeeTo: fee
            ))
            XCTAssertEqual(edits.preparedFee, fee)
            XCTAssertEqual(edits.feeSource, .automatic)
            XCTAssertEqual(edits.replacementFeeProvenance, .init(source: .automatic, for: fee))
            XCTAssertTrue(edits.restoresSuggestedFee)
            XCTAssertTrue(transaction.apply(edits))
            XCTAssertEqual(
                transaction.edits(
                    from: transaction.editableFields, on: chain, resettingFeeTo: fee
                ),
                TransactionDraft.Edits()
            )
        }
    }

    func testEditorResetThenPartialEditKeepsUntouchedSuggestedFieldsAutomatic() async throws {
        let chain = makeNetwork(chainID: 1)
        let transaction = TransactionDraft(
            from: "0x0", to: "0x1", value: nil, data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1_000_000_000,
                maxFeePerGas: 3_000_000_000
            ),
            feeSource: .slider
        )
        let suggestedFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2_000_000_000,
            maxFeePerGas: 4_000_000_000
        )
        let cases: [(String, String, TransactionFeeProvenance)] = [
            ("2", "5", .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: .manual)),
            ("3", "4", .init(maxPriorityFeePerGas: .manual, maxFeePerGas: .automatic)),
            ("2.0", "4", .init(maxPriorityFeePerGas: .manual, maxFeePerGas: .automatic)),
        ]
        for (priority, cap, provenance) in cases {
            let edits = try XCTUnwrap(transaction.edits(
                from: editedFields(for: transaction, priority: priority, cap: cap),
                on: chain, resettingFeeTo: suggestedFee
            ))
            XCTAssertEqual(edits.replacementFeeProvenance, provenance)
            XCTAssertFalse(edits.restoresSuggestedFee)
        }
        let restored = try XCTUnwrap(transaction.edits(
            from: editedFields(for: transaction, priority: "2", cap: "4"),
            on: chain, resettingFeeTo: suggestedFee
        ))
        XCTAssertTrue(restored.restoresSuggestedFee)
        XCTAssertEqual(restored.preparedFee, suggestedFee)
        XCTAssertEqual(restored.replacementFeeProvenance, .init(source: .automatic, for: suggestedFee))
    }

    func testEditorResetSelectsSuggestedFeeMode() async throws {
        let chain = makeNetwork(chainID: 1)
        let dynamic = TransactionDraft(
            from: "0x0", to: "0x1", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 2)
        )
        let legacyFee = PreparedTransactionFee.legacy(gasPrice: 1_000_000_000)
        let legacyEdit = try XCTUnwrap(dynamic.edits(
            from: editedFields(for: dynamic, gasPrice: "1", priority: "invalid", cap: "invalid"),
            on: chain, resettingFeeTo: legacyFee
        ))
        XCTAssertEqual(legacyEdit.preparedFee, legacyFee)
        XCTAssertTrue(legacyEdit.restoresSuggestedFee)

        let legacy = TransactionDraft(
            from: "0x0", to: "0x1", value: nil, data: "0x", preparedFee: legacyFee
        )
        let dynamicFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 1_000_000_000,
            maxFeePerGas: 2_000_000_000
        )
        let dynamicEdit = try XCTUnwrap(legacy.edits(
            from: editedFields(for: legacy, gasPrice: "invalid", priority: "1", cap: "2"),
            on: chain, resettingFeeTo: dynamicFee
        ))
        XCTAssertEqual(dynamicEdit.preparedFee, dynamicFee)
        XCTAssertTrue(dynamicEdit.restoresSuggestedFee)
    }

    func testEditorRejectsInvalidChangedFeesAndExplicitResetsAtomically() async {
        let chain = makeNetwork(chainID: 1)
        let invalidFees: [PreparedTransactionFee] = [
            .legacy(gasPrice: 0),
            .legacy(gasPrice: 1),
            .legacy(gasPrice: TransactionDraft.maximumUInt256),
            .eip1559(maxPriorityFeePerGas: 3, maxFeePerGas: 2),
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 1),
        ]
        for fee in invalidFees {
            let invalid = TransactionDraft(
                from: "0x0", to: "0x1", nonce: "0x1", gas: "0x2",
                value: nil, data: "0x", preparedFee: fee,
                currentBaseFeePerGas: 1, nextBaseFeePerGas: 2
            )
            let invalidFields = editedFields(for: invalid, nonce: "2")
            XCTAssertNil(invalid.edits(
                from: invalidFields, on: chain, resettingFeeTo: fee
            ))
            var valid = invalid
            valid.replacePreparedFee(
                fee.isEIP1559
                    ? .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 3)
                    : .legacy(gasPrice: 3),
                provenance: invalid.feeProvenance
            )
            XCTAssertNil(valid.edits(from: invalidFields, on: chain))
            XCTAssertEqual(valid.nonce, "0x1")
        }
    }

    func testEditorValidatesExactDecimalPrecisionAndChainZeroFeeRules() async throws {
        let mainnet = makeNetwork(chainID: 1)
        let transaction = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x1", gas: "0x1",
            value: nil, data: "0x", preparedFee: .legacy(gasPrice: 1_000_000_000)
        )
        for text in ["1.000000001", "1,000000001"] {
            let edits = try XCTUnwrap(transaction.edits(
                from: editedFields(for: transaction, nonce: "2", gasPrice: text),
                on: mainnet
            ))
            XCTAssertEqual(edits.preparedFee, .legacy(gasPrice: 1_000_000_001))
            XCTAssertEqual(edits.nonce, 2)
        }
        for text in ["1.0000000001", "1.2.3", "", "-1", "1e2"] {
            XCTAssertNil(transaction.edits(
                from: editedFields(for: transaction, nonce: "2", gasPrice: text),
                on: mainnet
            ))
        }
        let zeroFields = editedFields(for: transaction, gasPrice: "0")
        XCTAssertNil(transaction.edits(from: zeroFields, on: mainnet))
        XCTAssertEqual(
            transaction.edits(from: zeroFields, on: makeNetwork(chainID: 10))?.preparedFee,
            .legacy(gasPrice: 0)
        )
        let maximumText = try XCTUnwrap(TransactionDraft.editableGwei(fromWei: TransactionDraft.maximumUInt256))
        XCTAssertEqual(
            transaction.edits(
                from: editedFields(for: transaction, gasPrice: maximumText), on: mainnet
            )?.preparedFee,
            .legacy(gasPrice: TransactionDraft.maximumUInt256)
        )
        let overflowText = try XCTUnwrap(TransactionDraft.editableGwei(
            fromWei: TransactionDraft.maximumUInt256 + BigUInt(1)
        ))
        XCTAssertNil(transaction.edits(
            from: editedFields(for: transaction, gasPrice: overflowText), on: mainnet
        ))
    }

    func testTransactionEditsApplyOnlyChangedFieldsToLatestTransaction() async {
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x")
        transaction.setPreparedFee(.legacy(gasPrice: 100), source: .automatic)
        transaction.nonce = String.hex(1)
        let edits = TransactionDraft.Edits(gasPrice: BigUInt(200))

        transaction.nonce = String.hex(7)
        transaction.gas = "5208"
        transaction.interpretation = "latest interpretation"
        let oldID = transaction.id

        XCTAssertTrue(transaction.apply(edits))
        XCTAssertEqual(transaction.gasPriceValue, BigUInt(200))
        XCTAssertEqual(transaction.nonce, String.hex(7))
        XCTAssertEqual(transaction.gas, "5208")
        XCTAssertEqual(transaction.interpretation, "latest interpretation")
        XCTAssertNotEqual(transaction.id, oldID)

        let appliedID = transaction.id
        XCTAssertFalse(transaction.apply(TransactionDraft.Edits(gasPrice: BigUInt(200))))
        XCTAssertEqual(transaction.id, appliedID)
    }

    func testEIP1559IncidentFeeUsesPositivePriorityAndDoubleBaseHeadroom() async throws {
        let fee = try XCTUnwrap(
            PreparedTransactionFee.recommendedEIP1559(
                baseFeePerGas: BigUInt(306),
                maxPriorityFeePerGas: BigUInt(1)
            )
        )

        XCTAssertEqual(
            fee,
            .eip1559(
                maxPriorityFeePerGas: BigUInt(1),
                maxFeePerGas: BigUInt(613)
            )
        )
        XCTAssertEqual(
            fee.effectivePriorityFeePerGas(baseFeePerGas: BigUInt(306)),
            BigUInt(1)
        )
        XCTAssertTrue(fee.hasSufficientEffectivePriorityFee(baseFeePerGas: BigUInt(306)))
    }

    func testEIP1559FeeValidationRejectsInvertedCapAndUInt256Overflow() async throws {
        let maximum = try XCTUnwrap(
            BigUInt(hexString: String(repeating: "f", count: 64))
        )
        let overflow = try XCTUnwrap(
            BigUInt(hexString: "1" + String(repeating: "0", count: 64))
        )

        XCTAssertTrue(
            PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: BigUInt(),
                maxFeePerGas: BigUInt(1)
            ).isStructurallyValid,
            "A zero tip with a covering cap is structurally valid"
        )
        XCTAssertFalse(
            PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: BigUInt(2),
                maxFeePerGas: BigUInt(1)
            ).isStructurallyValid
        )
        XCTAssertFalse(
            PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: BigUInt(1),
                maxFeePerGas: overflow
            ).isStructurallyValid
        )
        XCTAssertNil(
            PreparedTransactionFee.recommendedEIP1559(
                baseFeePerGas: maximum,
                maxPriorityFeePerGas: BigUInt(1)
            )
        )
        XCTAssertTrue(
            TransactionFeeIntent.legacy(
                gasPrice: BigUInt()
            ).isStructurallyValid
        )
        XCTAssertTrue(
            TransactionFeeIntent.eip1559(
                maxPriorityFeePerGas: 0,
                maxFeePerGas: 1
            ).isStructurallyValid
        )
        XCTAssertFalse(
            TransactionFeeIntent.eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 1
            ).isStructurallyValid
        )
    }

    func testEIP1559EffectiveTipRespectsMaxFeeCap() async {
        let fee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: BigUInt(20),
            maxFeePerGas: BigUInt(110)
        )

        XCTAssertEqual(
            fee.effectivePriorityFeePerGas(baseFeePerGas: BigUInt(100)),
            BigUInt(10)
        )
        XCTAssertEqual(
            fee.effectiveGasPrice(baseFeePerGas: BigUInt(100)),
            BigUInt(110)
        )
        XCTAssertNil(fee.effectivePriorityFeePerGas(baseFeePerGas: BigUInt(111)))
    }

    func testEIP1559PreparedFeeEditsAreAtomicAndRecordManualSource() async {
        let originalFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: BigUInt(2),
            maxFeePerGas: BigUInt(202)
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x1",
            gas: "0x5208",
            value: nil,
            data: "0x",
            feeIntent: .automatic,
            preparedFee: originalFee,
            feeSource: .automatic,
            currentBaseFeePerGas: BigUInt(100)
        )
        let originalID = transaction.id

        XCTAssertFalse(
            transaction.apply(
                TransactionDraft.Edits(
                    preparedFee: .eip1559(
                        maxPriorityFeePerGas: BigUInt(5),
                        maxFeePerGas: BigUInt(4)
                    )
                )
            )
        )
        XCTAssertEqual(transaction.preparedFee, originalFee)
        XCTAssertEqual(transaction.id, originalID)

        let editedFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: BigUInt(3),
            maxFeePerGas: BigUInt(203)
        )
        XCTAssertTrue(transaction.apply(TransactionDraft.Edits(preparedFee: editedFee)))
        XCTAssertEqual(transaction.preparedFee, editedFee)
        XCTAssertNil(transaction.gasPrice)
        XCTAssertEqual(transaction.feeSource, .manual)
        XCTAssertNotEqual(transaction.id, originalID)
    }

    func testEIP1559EditPreservesUnchangedFieldProvenance() async {
        let originalFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 202
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: nil
            ),
            preparedFee: originalFee,
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .automatic
            )
        )

        XCTAssertTrue(
            transaction.apply(
                TransactionDraft.Edits(
                    preparedFee: .eip1559(
                        maxPriorityFeePerGas: 2,
                        maxFeePerGas: 250
                    ),
                    source: .manual
                )
            )
        )
        XCTAssertEqual(transaction.feeProvenance.maxPriorityFeePerGas, .dapp)
        XCTAssertEqual(transaction.feeProvenance.maxFeePerGas, .manual)
    }

    func testSuggestedFeeResetCanRestoreExactMixedProvenance() async {
        let suggestedFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 202
        )
        let suggestedProvenance = TransactionFeeProvenance(
            maxPriorityFeePerGas: .dapp,
            maxFeePerGas: .automatic
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: suggestedFee,
            feeSource: .manual
        )

        XCTAssertTrue(
            transaction.apply(
                TransactionDraft.Edits(
                    preparedFee: suggestedFee,
                    source: .automatic,
                    replacementFeeProvenance: suggestedProvenance
                )
            )
        )
        XCTAssertEqual(transaction.feeProvenance, suggestedProvenance)
    }

    func testPartialDappFeeProvenancePreservesRequestedAndAutomaticFields() async {
        let preparedFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: BigUInt(2),
            maxFeePerGas: BigUInt(202)
        )
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: BigUInt(2),
                maxFeePerGas: nil
            ),
            preparedFee: preparedFee,
            feeSource: .dapp
        )

        XCTAssertEqual(transaction.feeProvenance.maxPriorityFeePerGas, .dapp)
        XCTAssertEqual(transaction.feeProvenance.maxFeePerGas, .automatic)
        XCTAssertTrue(transaction.feeProvenance.containsUserControlledValue)
        XCTAssertEqual(transaction.feeSource, .dapp)
    }

    func testAutomaticPreparedFeeInitializerPreservesSliderSource() async {
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 202
            ),
            feeSource: .slider
        )

        XCTAssertEqual(transaction.feeSource, .slider)
        XCTAssertEqual(transaction.feeProvenance.maxPriorityFeePerGas, .slider)
        XCTAssertEqual(transaction.feeProvenance.maxFeePerGas, .slider)
    }

    func testAccessListValidationPreservesStorageKeyOrderAndLeadingZeros() async throws {
        let address = "0x" + String(repeating: "11", count: 20)
        let firstKey = "0x" + String(repeating: "00", count: 31) + "01"
        let secondKey = "0x" + String(repeating: "ff", count: 32)
        let entry = try XCTUnwrap(
            EthereumAccessListEntry(
                address: address,
                storageKeys: [firstKey, secondKey]
            )
        )

        XCTAssertEqual(entry.addressHexString, address)
        XCTAssertEqual(entry.storageKeyHexStrings, [firstKey, secondKey])
        XCTAssertNil(
            EthereumAccessListEntry(
                address: "0x" + String(repeating: "11", count: 19),
                storageKeys: []
            )
        )
        XCTAssertNil(
            EthereumAccessListEntry(
                address: address,
                storageKeys: ["0x01"]
            )
        )
        XCTAssertNil(
            EthereumAccessListEntry(
                address: "0X" + String(repeating: "11", count: 20),
                storageKeys: []
            )
        )
        XCTAssertNil(
            EthereumAccessListEntry(
                address: address,
                storageKeys: [String(repeating: "00", count: 32)]
            )
        )
    }

    func testLegacyFeeProductsFailClosedOnUInt256Overflow() async {
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: "0x2",
            gas: maximum.toHexString(withPrefix: true),
            value: nil,
            data: "0x"
        )

        XCTAssertNil(transaction.estimatedFeeValue)
        XCTAssertNil(transaction.maximumFeeValue)
        transaction.setPreparedFee(.legacy(gasPrice: 1), source: .dapp)
        XCTAssertEqual(transaction.maximumFeeValue, maximum)
    }

    func testEditorMaximumFeeProductUsesUInt256BoundaryForBothFeeModels() async {
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))

        XCTAssertTrue(
            PreparedTransactionFee.legacy(gasPrice: maximum).maximumNetworkFeeFitsUInt256(gasLimit: nil)
        )
        for fee in [
            PreparedTransactionFee.legacy(gasPrice: 1),
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 1),
        ] {
            XCTAssertTrue(fee.maximumNetworkFeeFitsUInt256(gasLimit: maximum))
        }
        for fee in [
            PreparedTransactionFee.legacy(gasPrice: 2),
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 2),
        ] {
            XCTAssertFalse(fee.maximumNetworkFeeFitsUInt256(gasLimit: maximum))
        }
    }

    func testEIP1559ReadinessRequiresCapAtLeastKnownBaseFee() async {
        let mainnet = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x0",
            gas: String.hex(21_000),
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: BigUInt(2),
                maxFeePerGas: BigUInt(202)
            ),
            feeSource: .automatic
        )

        XCTAssertTrue(transaction.isReadyForApproval(on: mainnet))
        XCTAssertNil(transaction.estimatedFeeValue)
        XCTAssertEqual(transaction.maximumFeeValue, BigUInt(4_242_000))

        transaction.currentBaseFeePerGas = BigUInt(100)
        XCTAssertTrue(transaction.isReadyForApproval(on: mainnet))
        XCTAssertEqual(transaction.estimatedFeeValue, BigUInt(2_142_000))
        XCTAssertEqual(transaction.maximumFeeValue, BigUInt(4_242_000))

        transaction.currentBaseFeePerGas = BigUInt(202)
        XCTAssertTrue(transaction.isReadyForApproval(on: mainnet))
        transaction.currentBaseFeePerGas = BigUInt(203)
        XCTAssertFalse(transaction.isReadyForApproval(on: mainnet))
    }







    func testPreparedFeeReplacementProjectsLegacyGasPrice() async {
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: "0x64",
            value: nil,
            data: "0x"
        )

        XCTAssertEqual(transaction.gasPrice, "0x64")
        XCTAssertEqual(transaction.preparedFee, .legacy(gasPrice: BigUInt(100)))
        XCTAssertEqual(transaction.feeIntent, .legacy(gasPrice: BigUInt(100)))

        transaction.replacePreparedFee(
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 201),
            provenance: .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .dapp)
        )
        XCTAssertNil(transaction.gasPrice)

        transaction.replacePreparedFee(.legacy(gasPrice: 101), provenance: .init(gasPrice: .dapp))
        XCTAssertEqual(transaction.preparedFee, .legacy(gasPrice: BigUInt(101)))
        XCTAssertEqual(transaction.gasPrice, "0x65")
        XCTAssertEqual(transaction.feeIntent, .legacy(gasPrice: 100))
    }

    func testPreparedFeeUpdatesTransitionProvenance() async {
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: "0x64",
            value: nil,
            data: "0x",
            feeSource: .dapp
        )

        transaction.setPreparedFee(
            .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 201),
            source: .dapp
        )
        XCTAssertEqual(
            transaction.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .dapp
            )
        )
        XCTAssertEqual(transaction.feeSource, .dapp)

        transaction.setPreparedFee(.legacy(gasPrice: 101), source: .dapp)
        XCTAssertEqual(
            transaction.feeProvenance,
            TransactionFeeProvenance(gasPrice: .dapp)
        )
        XCTAssertEqual(transaction.feeSource, .dapp)
    }

    func testPreparedFeeUpdatesPreserveMixedProvenance() async {
        let provenance = TransactionFeeProvenance(
            gasPrice: .slider,
            maxPriorityFeePerGas: .dapp,
            maxFeePerGas: .automatic
        )
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 201
            ),
            feeProvenance: provenance
        )

        transaction.setPreparedFee(
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 202),
            source: .automatic
        )

        XCTAssertEqual(
            transaction.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .automatic
            )
        )
    }

    func testPreparedFeeCompletionKeepsRequestedProvenance() async {
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            value: nil,
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: nil
            ),
            feeSource: .dapp
        )
        XCTAssertNil(transaction.preparedFee)
        XCTAssertEqual(
            transaction.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp
            )
        )

        transaction.setPreparedFee(
            .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 202),
            source: .automatic
        )

        XCTAssertEqual(
            transaction.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .automatic
            )
        )
    }

    func testFeeStatePreservesExactLegacyEncodingAndInvalidRawValue() async {
        var exact = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: "0xAB",
            value: nil,
            data: "0x",
            preparedFee: .legacy(gasPrice: 171)
        )

        XCTAssertEqual(exact.preparedFee, .legacy(gasPrice: 171))
        XCTAssertEqual(exact.gasPrice, "0xAB")

        exact.replacePreparedFee(.legacy(gasPrice: 172), provenance: .init(gasPrice: .dapp))
        XCTAssertEqual(
            exact.gasPrice,
            BigUInt(172).toHexString(withPrefix: true)
        )

        let paddedZero = "0x00"
        let initializedZero = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: paddedZero,
            value: nil,
            data: "0x"
        )
        XCTAssertEqual(initializedZero.preparedFee, .legacy(gasPrice: 0))
        XCTAssertEqual(initializedZero.gasPrice, paddedZero)
        XCTAssertEqual(initializedZero.feeProvenance, .init(gasPrice: .dapp))
        XCTAssertEqual(
            initializedZero.feeIntent,
            .legacy(gasPrice: 0)
        )

        let invalidRaw = "0xzz"
        let initializedInvalid = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: invalidRaw,
            value: nil,
            data: "0x"
        )
        XCTAssertNil(initializedInvalid.preparedFee)
        XCTAssertEqual(initializedInvalid.gasPrice, invalidRaw)
        XCTAssertEqual(initializedInvalid.feeProvenance, TransactionFeeProvenance())
        XCTAssertEqual(
            initializedInvalid.feeIntent,
            .legacy(gasPrice: nil)
        )
    }

    func testFeeStateInitializerPrecedenceKeepsInvalidPreparedState() async {
        let invalidFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 1
        )
        let provenance = TransactionFeeProvenance(
            maxPriorityFeePerGas: .dapp,
            maxFeePerGas: .automatic
        )
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x0",
            gasPrice: "0x64",
            gas: "0x5208",
            value: nil,
            data: "0x",
            feeIntent: .automatic,
            preparedFee: invalidFee,
            feeProvenance: provenance,
            currentBaseFeePerGas: 1
        )

        XCTAssertEqual(transaction.preparedFee, invalidFee)
        XCTAssertNil(transaction.gasPrice)
        XCTAssertEqual(transaction.feeIntent, .automatic)
        XCTAssertEqual(transaction.feeProvenance, provenance)
        XCTAssertFalse(invalidFee.isStructurallyValid)
        XCTAssertFalse(
            transaction.isReadyForApproval(
                on: makeNetwork(chainID: 10)
            )
        )
    }

    func testFeeAndMixedProvenanceReplacementIsAtomic() async {
        var transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            nonce: "0x1",
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 202
            ),
            feeSource: .automatic
        )
        let replacementFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 3,
            maxFeePerGas: 303
        )
        let mixedProvenance = TransactionFeeProvenance(
            maxPriorityFeePerGas: .dapp,
            maxFeePerGas: .automatic
        )

        XCTAssertTrue(
            transaction.apply(
                TransactionDraft.Edits(
                    preparedFee: replacementFee,
                    replacementFeeProvenance: mixedProvenance
                )
            )
        )
        XCTAssertEqual(transaction.preparedFee, replacementFee)
        XCTAssertEqual(transaction.feeProvenance, mixedProvenance)
        XCTAssertNil(transaction.gasPrice)

        let committedID = transaction.id
        XCTAssertFalse(
            transaction.apply(
                TransactionDraft.Edits(
                    preparedFee: .eip1559(
                        maxPriorityFeePerGas: 4,
                        maxFeePerGas: 3
                    ),
                    replacementFeeProvenance:
                        TransactionFeeProvenance(
                            maxPriorityFeePerGas: .manual,
                            maxFeePerGas: .manual
                        ),
                    nonce: 7
                )
            )
        )
        XCTAssertEqual(transaction.preparedFee, replacementFee)
        XCTAssertEqual(transaction.feeProvenance, mixedProvenance)
        XCTAssertEqual(transaction.nonce, "0x1")
        XCTAssertEqual(transaction.id, committedID)
    }

    func testFeeGweiParserEnforcesUInt256WithoutChangingLegacyExactParser() async throws {
        let overflowGwei = "1" + String(repeating: "0", count: 80)

        XCTAssertNil(TransactionDraft.feeWei(fromGwei: overflowGwei))
        XCTAssertNotNil(TransactionDraft.gasPriceWei(fromGwei: overflowGwei))
        XCTAssertEqual(
            TransactionDraft.feeWei(fromGwei: ".000000001"),
            BigUInt(1)
        )
        XCTAssertEqual(
            TransactionDraft.editableGwei(fromWei: BigUInt(1_234_567_890)),
            "1.23456789"
        )
    }

    func testExactFeeGweiParserGuardsThePopupEditorInput() async throws {
        XCTAssertEqual(
            TransactionDraft.exactFeeWei(fromGwei: "1.5"),
            BigUInt(1_500_000_000)
        )
        XCTAssertEqual(
            TransactionDraft.exactFeeWei(fromGwei: "1,5"),
            BigUInt(1_500_000_000)
        )
        XCTAssertEqual(
            TransactionDraft.exactFeeWei(fromGwei: "0.000000001"),
            BigUInt(1)
        )

        let maximum = TransactionDraft.maximumUInt256
        let maximumGwei = try XCTUnwrap(
            TransactionDraft.editableGwei(fromWei: maximum)
        )
        XCTAssertEqual(maximumGwei.utf8.count, 79)
        XCTAssertEqual(
            TransactionDraft.exactFeeWei(fromGwei: maximumGwei),
            maximum
        )
        XCTAssertEqual(
            TransactionDraft.exactFeeWei(
                fromGwei: maximumGwei.replacingOccurrences(
                    of: ".",
                    with: ","
                )
            ),
            maximum
        )

        let overflowGwei = try XCTUnwrap(
            TransactionDraft.editableGwei(fromWei: maximum + BigUInt(1))
        )
        XCTAssertEqual(overflowGwei.utf8.count, 79)
        XCTAssertNil(TransactionDraft.exactFeeWei(fromGwei: overflowGwei))
        XCTAssertNil(
            TransactionDraft.exactFeeWei(fromGwei: "0" + maximumGwei)
        )
        XCTAssertNil(TransactionDraft.exactFeeWei(fromGwei: "1.0000000001"))
        XCTAssertNil(TransactionDraft.exactFeeWei(fromGwei: "1.2.3"))
        XCTAssertNil(TransactionDraft.exactFeeWei(fromGwei: ""))
    }

    func testNonceOnlyEditPreservesLatestGasPrice() async {
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x")
        transaction.setPreparedFee(.legacy(gasPrice: 999), source: .automatic)

        XCTAssertTrue(transaction.apply(TransactionDraft.Edits(nonce: 3)))
        XCTAssertEqual(transaction.gasPriceValue, BigUInt(999))
        XCTAssertEqual(transaction.nonce, String.hex(3))
    }

    func testApprovalValidationAllowsLegacyZeroOffMainnetAndAllowsZeroPriority() async throws {
        let mainnet = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let otherNetwork = makeNetwork(chainID: 10)
        let largeGasPrice = try XCTUnwrap(BigUInt(decimalString: "18446744073709551616"))
        var transaction = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x0",
            gasPrice: largeGasPrice.hexString, gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, feeSource: .automatic
        )
        XCTAssertEqual(transaction.gasPriceValue, largeGasPrice)
        XCTAssertTrue(transaction.isReadyForApproval(on: mainnet))

        let maximumGasPrice = try XCTUnwrap(BigUInt(hexString: String(repeating: "f", count: 64)))
        let maximum = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x0",
            gasPrice: maximumGasPrice.hexString, gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, feeSource: .automatic
        )
        XCTAssertEqual(maximum.preparedFee, .legacy(gasPrice: maximumGasPrice))
        XCTAssertFalse(
            maximum.isReadyForApproval(on: mainnet),
            "The maximum fee product must fit uint256"
        )

        let uint256Overflow = try XCTUnwrap(BigUInt(hexString: "1" + String(repeating: "0", count: 64)))
        let overflowing = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x0",
            gasPrice: uint256Overflow.hexString, gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, feeSource: .automatic
        )
        XCTAssertFalse(TransactionDraft.isValidGasPrice(uint256Overflow, on: mainnet))
        XCTAssertNil(overflowing.preparedFee)
        XCTAssertEqual(overflowing.gasPrice, uint256Overflow.hexString)
        XCTAssertFalse(overflowing.isReadyForApproval(on: mainnet))
        XCTAssertFalse(overflowing.isReadyForApproval(on: otherNetwork))

        transaction.setPreparedFee(.legacy(gasPrice: 0), source: .automatic)
        XCTAssertFalse(transaction.isReadyForApproval(on: mainnet))
        XCTAssertTrue(transaction.isReadyForApproval(on: otherNetwork))

        transaction.replacePreparedFee(
            .eip1559(maxPriorityFeePerGas: 0, maxFeePerGas: 1),
            provenance: .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: .automatic)
        )
        transaction.currentBaseFeePerGas = 0
        transaction.nextBaseFeePerGas = 0
        XCTAssertTrue(
            transaction.isReadyForApproval(on: otherNetwork),
            "A zero tip whose cap covers the base fee is approvable"
        )
        XCTAssertTrue(transaction.isReadyForApproval(on: mainnet))

        let malformed = TransactionDraft(
            from: "0x0", to: "0x1", nonce: "0x0",
            gasPrice: "invalid", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, feeSource: .automatic,
            currentBaseFeePerGas: 0, nextBaseFeePerGas: 0
        )
        XCTAssertNil(malformed.preparedFee)
        XCTAssertEqual(malformed.gasPrice, "invalid")
        XCTAssertFalse(malformed.isReadyForApproval(on: mainnet))
        XCTAssertFalse(malformed.isReadyForApproval(on: otherNetwork))

        transaction.setPreparedFee(.legacy(gasPrice: 1), source: .automatic)
        transaction.gas = nil
        XCTAssertFalse(transaction.isReadyForApproval(on: mainnet))

        transaction.gas = "0x1" + String(repeating: "0", count: 64)
        XCTAssertFalse(transaction.isReadyForApproval(on: mainnet))
    }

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

    func testPreparedTransactionsRemainReadyOnTempoNetworks() async {
        var transaction = TransactionDraft(from: "0x0", to: "0x1", value: nil, data: "0x")
        transaction.nonce = String.hex(0)
        transaction.gas = String.hex(21_000)
        transaction.setPreparedFee(.legacy(gasPrice: 1), source: .automatic)

        for chainID in [4_217, 31_318, 42_429, 42_431] {
            let tempo = makeNetwork(chainID: chainID)
            XCTAssertTrue(transaction.isReadyForApproval(on: tempo))
        }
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
            let onUpdate: (TransactionDraft) -> Void = { transaction in
                XCTAssertTrue(Thread.isMainThread)
                latestTransaction = transaction
                publishedUpdate.fulfill()
            }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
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
            do {
                var observedTransaction = TransactionDraft(
                        from: "0x0",
                        to: "",
                        value: nil,
                        data: "0x"
                    )
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(chainID: EthereumNetwork.ethMainnetChainId))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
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
            let onUpdate: (TransactionDraft) -> Void = { _ in
                unexpectedUpdate.fulfill()
            }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { _ in
                unexpectedCompletion.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: true, network: makeNetwork(
                        chainID: EthereumNetwork.ethMainnetChainId
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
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

    func testEthereumRPCCancellationStopsActiveTaskWithoutRetry() async {
        let requestStarted = expectation(description: "RPC request started")
        let requestStopped = expectation(description: "RPC request stopped")
        let session = makeHangingRPCSession(onStart: { requestStarted.fulfill() }, onStop: { requestStopped.fulfill() })
        defer {
            session.invalidateAndCancel()
            HangingGasServiceURLProtocol.reset()
        }
        let endpoint = endpoint(rpcURL)
        let task = Task { try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint) }
        await fulfillment(of: [requestStarted], timeout: 2)
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("Expected task cancellation") }
        XCTAssertTrue(error is CancellationError)
        await fulfillment(of: [requestStopped], timeout: 2)
        XCTAssertEqual(HangingGasServiceURLProtocol.requestCount, 1)
    }

    func testEthereumRPCCancellationAfterCompletionDoesNotReplay() async throws {
        let session = makeRPCSession()
        let requestCount = LockedCounter()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }
        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            _ = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }
        let endpoint = endpoint(rpcURL)
        let task = Task { try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint) }
        let value = try await task.value
        task.cancel()
        XCTAssertEqual(value, "0x64")
        XCTAssertEqual(requestCount.value, 1)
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
            let onUpdate: (TransactionDraft) -> Void = { _ in
                unexpectedUpdate.fulfill()
            }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertTrue(didReturnFromPrepare)
                guard case .success(let prepared) = result else {
                    XCTFail("Expected terminal preparation success")
                    return
                }
                XCTAssertEqual(prepared.id, transaction.id)
                terminalSuccess.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: EthereumNetwork.ethMainnetChainId
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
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
            let onUpdate: (TransactionDraft) -> Void = { updated in
                if updated.interpretation == "late interpretation" {
                    lateInspectionUpdate.fulfill()
                }
            }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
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
            do {
                var observedTransaction = transaction
                for try await event in ethereum.prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: EthereumNetwork.ethMainnetChainId
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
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
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .success(let prepared) = result else {
                    XCTFail("Expected terminal preparation success")
                    return
                }
                XCTAssertEqual(prepared.gas, "0x5208")
                terminalSuccess.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: true, network: makeNetwork(
                        chainID: EthereumNetwork.ethMainnetChainId
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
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

















    func testPreparationFillsOnlyMissingType2FieldsAndPreservesProvenance() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_001)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: 9_001,
            rpcURL: rpcURL + "/partial-type-2"
        )
        let fixtures: [(
            intent: TransactionFeeIntent,
            expectedFee: PreparedTransactionFee,
            expectedProvenance: TransactionFeeProvenance
        )] = [
            (
                .eip1559(
                    maxPriorityFeePerGas: 7,
                    maxFeePerGas: nil
                ),
                .eip1559(
                    maxPriorityFeePerGas: 7,
                    maxFeePerGas: 227
                ),
                TransactionFeeProvenance(
                    maxPriorityFeePerGas: .dapp,
                    maxFeePerGas: .automatic
                )
            ),
            (
                .eip1559(
                    maxPriorityFeePerGas: nil,
                    maxFeePerGas: 300
                ),
                .eip1559(
                    maxPriorityFeePerGas: 2,
                    maxFeePerGas: 300
                ),
                TransactionFeeProvenance(
                    maxPriorityFeePerGas: .automatic,
                    maxFeePerGas: .dapp
                )
            ),
        ]

        for (index, fixture) in fixtures.enumerated() {
            let transaction = TransactionDraft(
                from: "0x0000000000000000000000000000000000000001",
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x0",
                gas: "0x5208",
                value: "0x0",
                data: "0x",
                feeIntent: fixture.intent,
                feeSource: .dapp
            )
            let prepared = await prepare(
                transaction,
                using: ethereum,
                network: network,
                description: "partial type-2 preparation \(index)"
            )

            XCTAssertEqual(prepared?.feeIntent, fixture.intent)
            XCTAssertEqual(prepared?.preparedFee, fixture.expectedFee)
            XCTAssertEqual(
                prepared?.feeProvenance,
                fixture.expectedProvenance
            )
        }
    }

    func testPreparationRefreshesOnlyWalletOwnedFieldAfterPartialManualEdit() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_002)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: 9_002,
            rpcURL: rpcURL + "/partial-manual-type-2"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: nil
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 9,
                maxFeePerGas: 205
            ),
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .manual,
                maxFeePerGas: .automatic
            )
        )

        let prepared = await prepare(
            transaction,
            using: ethereum,
            network: network,
            description: "partial manual type-2 preparation"
        )

        XCTAssertEqual(
            prepared?.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: 9,
                maxFeePerGas: 229
            )
        )
        XCTAssertEqual(
            prepared?.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .manual,
                maxFeePerGas: .automatic
            )
        )
    }

    func testExplicitLegacyWithoutGasPriceDerivesHeadroomedBasePlusRecommendedPriority() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_002)
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: nil),
            feeSource: .dapp
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: makeNetwork(
                chainID: 9_002,
                rpcURL: rpcURL + "/explicit-legacy"
            ),
            description: "explicit legacy preparation"
        )

        XCTAssertEqual(prepared?.feeIntent, .legacy(gasPrice: nil))
        XCTAssertEqual(
            prepared?.preparedFee,
            .legacy(gasPrice: 125)
        )
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .automatic)
    }

    func testUserLegacyGasPriceEqualToBaseFeeIsAccepted() async {
        let chainID = 9_021
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/legacy-at-base"
        )

        func transaction(gasPrice: String?) -> TransactionDraft {
            TransactionDraft(
                from: "0x0000000000000000000000000000000000000001",
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x0",
                gasPrice: gasPrice,
                gas: "0x5208",
                value: "0x0",
                data: "0x",
                feeIntent: .legacy(
                    gasPrice: gasPrice.flatMap {
                        EthereumQuantity.parseUInt256($0)
                    }
                ),
                feeSource: .dapp
            )
        }

        let atBase = await prepare(
            transaction(gasPrice: "0x6e"),
            using: EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil }),
            network: network,
            description: "dapp legacy gas price at base"
        )
        XCTAssertEqual(atBase?.preparedFee, .legacy(gasPrice: 110))
        XCTAssertEqual(atBase?.feeProvenance.gasPrice, .dapp)
        XCTAssertEqual(atBase?.isReadyForApproval(on: network), true)

        let derived = await prepare(
            transaction(gasPrice: nil),
            using: EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil }),
            network: network,
            description: "wallet-managed legacy derivation"
        )
        XCTAssertEqual(derived?.preparedFee, .legacy(gasPrice: 125))
        XCTAssertEqual(derived?.feeProvenance.gasPrice, .automatic)

        let completed = expectation(description: "below-base rejected")
        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("A below-base dapp gas price unexpectedly prepared")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(failure, .unsafeFees)
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction(gasPrice: "0x6d")
                for try await event in EthereumTransactionPreparation(
                    rpc: makeEIP1559RPCStub(chainID: chainID),
                    interpretTransaction: { _ in nil }
                ).prepareTransaction(observedTransaction, forceGasCheck: false, network: network) {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }
        await fulfillment(of: [completed], timeout: 2)
    }

    func testAutomaticLegacyPreparationSupportsGasFreeNetworks() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x232b"),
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
            gasPriceResult: .success("0x0")
        )
        let network = makeNetwork(
            chainID: 9_003,
            rpcURL: rpcURL + "/gas-free-legacy"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x"
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network,
            description: "gas-free legacy preparation"
        )

        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 0))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .automatic)
        XCTAssertEqual(prepared?.isReadyForApproval(on: network), true)
    }

    func testAutomaticLegacyPreparationRefreshesExistingWalletFee() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x232f"),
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
            gasPriceResult: .success("0x46")
        )
        let network = makeNetwork(
            chainID: 9_007,
            rpcURL: rpcURL + "/refresh-automatic-legacy"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .legacy(gasPrice: 10),
            feeSource: .automatic
        )
        let completed = expectation(description: "legacy fee refreshed")
        var prepared: TransactionDraft?
        var estimate: GasEstimate?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { estimate = $0 }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                if case .success(let transaction) = result {
                    prepared = transaction
                } else {
                    XCTFail("Expected fresh automatic legacy fee")
                }
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: network)
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 70))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .automatic)
        XCTAssertEqual(
            estimate?.suggestedFee(for: .automatic),
            .legacy(gasPrice: 70)
        )
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
    }

    func testAutomaticLegacyPreparationDoesNotReuseFeeAfterGasPriceFailure() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x2330"),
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
            gasPriceResult: .failure(StubError.expected)
        )
        let network = makeNetwork(
            chainID: 9_008,
            rpcURL: rpcURL + "/failed-automatic-legacy-refresh"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .legacy(gasPrice: 10),
            feeSource: .automatic
        )
        let completed = expectation(
            description: "stale automatic legacy fee rejected"
        )

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                if case .failure(let failure) = result {
                    XCTAssertEqual(failure, .gasPriceUnavailable)
                } else {
                    XCTFail("Expected gas-price discovery failure")
                }
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: network)
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
    }

    func testUserLegacyFeeRemainsAuthoritativeWithFreshSuggestion() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x2331"),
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
            gasPriceResult: .success("0x46")
        )
        let network = makeNetwork(
            chainID: 9_009,
            rpcURL: rpcURL + "/manual-legacy-suggestion"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: 10),
            preparedFee: .legacy(gasPrice: 10),
            feeSource: .manual
        )
        let completed = expectation(description: "manual legacy fee prepared")
        var prepared: TransactionDraft?
        var preparationEstimate: GasEstimate?

        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { preparationEstimate = $0 }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                if case .success(let transaction) = result {
                    prepared = transaction
                } else {
                    XCTFail("Expected manual legacy fee to remain valid")
                }
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in ethereum.prepareTransaction(observedTransaction, forceGasCheck: false, network: network)
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 10))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .manual)
        XCTAssertEqual(
            preparationEstimate?.suggestedFee(
                for: .legacy(gasPrice: 10)
            ),
            .legacy(gasPrice: 70)
        )

        guard let prepared else {
            XCTFail("Missing prepared transaction")
            return
        }
        switch await preflight(prepared, using: ethereum, network: network) {
        case .safe(let estimate, _):
            XCTAssertEqual(
                estimate.suggestedFee(for: prepared.feeIntent),
                .legacy(gasPrice: 70)
            )
        default:
            XCTFail("A suggestion must not replace a valid manual legacy fee")
        }
        XCTAssertEqual(rpc.gasPriceCallCount, 2)
    }

    func testSuppliedType2CapAtUInt256MaximumDoesNotRequireDerivedCap()
        async throws
    {
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let currentBase = maximum - BigUInt(2)
        let nextBase = maximum - BigUInt(1)
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x232d"),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: currentBase.toHexString(withPrefix: true),
                        next: nextBase.toHexString(withPrefix: true)
                    ),
                    reward: nil
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded(
                        currentBase.toHexString(withPrefix: true)
                    )
                )
            ),
            maxPriorityFeeResult: .success("0x1")
        )
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: 9_005,
            rpcURL: rpcURL + "/uint256-type-2-cap"
        )
        let fixtures: [TransactionFeeIntent] = [
            .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: maximum
            ),
            .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: maximum
            ),
        ]

        for (index, intent) in fixtures.enumerated() {
            let transaction = TransactionDraft(
                from: "0x0000000000000000000000000000000000000001",
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x0",
                gas: "0x1",
                value: "0x0",
                data: "0x",
                feeIntent: intent,
                feeSource: .dapp
            )
            let prepared = await prepare(
                transaction,
                using: ethereum,
                network: network,
                description: "uint256 type-2 cap \(index)"
            )

            XCTAssertEqual(
                prepared?.preparedFee,
                .eip1559(
                    maxPriorityFeePerGas: 1,
                    maxFeePerGas: maximum
                )
            )
            XCTAssertEqual(prepared?.currentBaseFeePerGas, currentBase)
            XCTAssertEqual(prepared?.nextBaseFeePerGas, nextBase)
            XCTAssertEqual(
                prepared?.feeProvenance.maxFeePerGas,
                .dapp
            )
        }
    }

    func testAutomaticGnosisPreparationRepairsZeroPrioritySuggestion() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x64"),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x132",
                        next: "0x132"
                    ),
                    reward: fullRewards(
                        ["0x0", "0x0"]
                    )
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x132")
                )
            ),
            maxPriorityFeeResult: .success("0x0"),
            gasPriceResult: .success("0x132")
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: makeNetwork(
                chainID: 100,
                rpcURL: rpcURL + "/gnosis-incident"
            ),
            description: "automatic Gnosis incident regression"
        )

        XCTAssertEqual(
            prepared?.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 613
            )
        )
        XCTAssertEqual(prepared?.feeSource, .automatic)
        XCTAssertEqual(prepared?.currentBaseFeePerGas, 306)
        XCTAssertEqual(prepared?.nextBaseFeePerGas, 306)
    }

    func testAutomaticPreparationFailsWhenEveryPrioritySourceFails() async {
        let chainID = 9_010
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: chainID)
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/missing-priority-suggestion"
        )
        let completed = expectation(
            description: "automatic priority remains unavailable"
        )
        var receivedEstimate: GasEstimate?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { receivedEstimate = $0 }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("Missing priority sources unexpectedly prepared")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(failure, .gasPriceUnavailable)
                completed.fulfill()
            }
            do {
                var observedTransaction = TransactionDraft(
                        from: "0x0000000000000000000000000000000000000001",
                        to: "0x0000000000000000000000000000000000000002",
                        nonce: "0x0",
                        gas: "0x5208",
                        value: "0x0",
                        data: "0x",
                        feeIntent: .automatic
                    )
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: network)
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(receivedEstimate?.support, .eip1559)
        XCTAssertEqual(receivedEstimate?.currentBaseFee, 100)
        XCTAssertEqual(receivedEstimate?.nextBaseFee, 110)
        XCTAssertNil(receivedEstimate?.info)
        XCTAssertNil(receivedEstimate?.recommendedEIP1559Fee)
        XCTAssertEqual(rpc.maxPriorityFeeCallCount, 1)
        XCTAssertEqual(rpc.gasPriceCallCount, 1)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testSuppliedPriorityCanDeriveCapWithoutSuggestedCurve() async {
        let chainID = 9_011
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: chainID)
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: nil
            ),
            feeSource: .dapp
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: makeNetwork(
                chainID: chainID,
                rpcURL: rpcURL + "/supplied-priority-without-curve"
            ),
            description: "supplied priority without curve"
        )

        XCTAssertEqual(
            prepared?.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: 227
            )
        )
        XCTAssertEqual(
            prepared?.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .automatic
            )
        )
    }

    func testLowSuppliedCapIsUnsafeWhenPrioritySuggestionIsUnavailable() async {
        let chainID = 9_012
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: chainID)
        let completed = expectation(description: "low cap remains editable")
        var latestUpdate: TransactionDraft?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { latestUpdate = $0 }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("Low supplied cap unexpectedly prepared")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(failure, .unsafeFees)
                completed.fulfill()
            }
            do {
                var observedTransaction = TransactionDraft(
                        from: "0x0000000000000000000000000000000000000001",
                        to: "0x0000000000000000000000000000000000000002",
                        nonce: "0x0",
                        gas: "0x5208",
                        value: "0x0",
                        data: "0x",
                        feeIntent: .eip1559(
                            maxPriorityFeePerGas: nil,
                            maxFeePerGas: 110
                        ),
                        feeSource: .dapp
                    )
                for try await event in EthereumTransactionPreparation(
                    rpc: rpc,
                    interpretTransaction: { _ in nil }
                ).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: chainID,
                        rpcURL: rpcURL + "/low-cap-without-curve"
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        latestUpdate = observedTransaction
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertNil(latestUpdate?.maxPriorityFeePerGasValue)
        XCTAssertEqual(latestUpdate?.maxFeePerGasValue, 110)
        XCTAssertEqual(latestUpdate?.currentBaseFeePerGas, 100)
        XCTAssertEqual(latestUpdate?.nextBaseFeePerGas, 110)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testDappZeroTipType2FeePreparesWithFreshSnapshot() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x64"),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x132",
                        next: "0x132"
                    ),
                    reward: fullRewards(
                        ["0x0", "0x0"]
                    )
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x132")
                )
            ),
            maxPriorityFeeResult: .success("0x0")
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 0,
                maxFeePerGas: 613
            ),
            feeSource: .dapp
        )
        let completed = expectation(description: "zero-tip fee prepared")
        var prepared: TransactionDraft?
        var receivedEstimate: GasEstimate?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { receivedEstimate = $0 }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .success(let transaction) = result else {
                    XCTFail("A covered zero-tip dapp fee must prepare")
                    completed.fulfill()
                    return
                }
                prepared = transaction
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(
                    rpc: rpc,
                    interpretTransaction: { _ in nil }
                ).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: 100,
                        rpcURL: rpcURL + "/zero-tip-dapp-type-2"
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(
            prepared?.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: 0,
                maxFeePerGas: 613
            )
        )
        XCTAssertEqual(
            prepared?.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .dapp
            )
        )
        XCTAssertEqual(prepared?.currentBaseFeePerGas, 306)
        XCTAssertEqual(prepared?.nextBaseFeePerGas, 306)
        XCTAssertEqual(receivedEstimate?.endpointChainID, 100)
        XCTAssertEqual(receivedEstimate?.nextBaseFee, 306)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testDappZeroTipWithoutCapStillRequiresFeeEdit() async {
        let chainID = 9_013
        let rpc = makeEIP1559RPCStub(chainID: chainID)
        let completed = expectation(description: "lone zero tip stays editable")
        var latestUpdate: TransactionDraft?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { latestUpdate = $0 }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("A lone zero tip unexpectedly prepared")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(failure, .unsafeFees)
                completed.fulfill()
            }
            do {
                var observedTransaction = TransactionDraft(
                        from: "0x0000000000000000000000000000000000000001",
                        to: "0x0000000000000000000000000000000000000002",
                        nonce: "0x0",
                        gas: "0x5208",
                        value: "0x0",
                        data: "0x",
                        feeIntent: .eip1559(
                            maxPriorityFeePerGas: 0,
                            maxFeePerGas: nil
                        ),
                        feeSource: .dapp
                    )
                for try await event in EthereumTransactionPreparation(
                    rpc: rpc,
                    interpretTransaction: { _ in nil }
                ).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: chainID,
                        rpcURL: rpcURL + "/lone-zero-tip"
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        latestUpdate = observedTransaction
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertNil(latestUpdate?.preparedFee)
        XCTAssertEqual(latestUpdate?.currentBaseFeePerGas, 100)
        XCTAssertEqual(latestUpdate?.nextBaseFeePerGas, 110)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

    func testPreparationPublishesFeeProvenanceOnlyChange() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_006)
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 222
            ),
            feeProvenance: TransactionFeeProvenance(),
            currentBaseFeePerGas: 100,
            nextBaseFeePerGas: 110
        )
        let completed = expectation(description: "provenance prepared")
        var updates = [TransactionDraft]()

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { updates.append($0) }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .success(let prepared) = result else {
                    XCTFail("Expected successful preparation")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(
                    prepared.feeProvenance,
                    TransactionFeeProvenance(
                        maxPriorityFeePerGas: .automatic,
                        maxFeePerGas: .automatic
                    )
                )
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(
                    rpc: rpc,
                    interpretTransaction: { _ in nil }
                ).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: 9_006,
                        rpcURL: rpcURL + "/provenance-only"
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(
            updates.first?.feeProvenance.maxPriorityFeePerGas,
            .automatic
        )
    }

    func testPreparationPreservesSliderPriorityWithManualFeeCap() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_009)
        let originalFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 7,
            maxFeePerGas: 227
        )
        let provenance = TransactionFeeProvenance(
            maxPriorityFeePerGas: .slider,
            maxFeePerGas: .manual
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: originalFee,
            feeProvenance: provenance,
            currentBaseFeePerGas: 100,
            nextBaseFeePerGas: 110
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: makeNetwork(
                chainID: 9_009,
                rpcURL: rpcURL + "/mixed-slider-manual-preparation"
            ),
            description: "mixed provenance preparation"
        )

        XCTAssertEqual(prepared?.preparedFee, originalFee)
        XCTAssertEqual(prepared?.feeProvenance, provenance)
        XCTAssertEqual(prepared?.speedPriorityFeeSource, .slider)
        XCTAssertEqual(prepared?.feeSource, .manual)
    }

    func testPreparationRejectsEndpointChainMismatchForLegacyFee() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x2"),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x64")
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "",
            nonce: "0x0",
            gasPrice: "0x64",
            gas: "0x5208",
            value: "0x0",
            data: "0x"
        )
        let completed = expectation(description: "wrong chain rejected")
        var receivedEstimate: GasEstimate?

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { receivedEstimate = $0 }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("Wrong-chain endpoint unexpectedly prepared")
                    completed.fulfill()
                    return
                }
                XCTAssertEqual(failure, .gasPriceUnavailable)
                completed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }).prepareTransaction(observedTransaction, forceGasCheck: false, network: makeNetwork(
                        chainID: 1,
                        rpcURL: rpcURL + "/wrong-chain-preparation"
                    ))
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertNil(receivedEstimate)
        XCTAssertEqual(rpc.chainIDCallCount, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 0)
        XCTAssertEqual(rpc.feeHistoryCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }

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

    func testPreflightBlocksWhenAnAutomaticNonceCannotBeVerified() async {
        let network = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227))
        transaction.setSuggestedNonce("0x0")
        let results: [Result<String, Error>] = [.failure(StubError.expected), .success("invalid"),
            .success("0xffffffffffffffff"), .success("0x10000000000000000")]
        for result in results {
            let rpc = makeEIP1559RPCStub(nonceResult: result)
            let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
            guard case .nonceUnavailable = await preflight(transaction, using: ethereum, network: network) else {
                return XCTFail("An unreadable pending nonce must stop approval")
            }
            XCTAssertEqual(rpc.nonceCallCount, 1)
        }
    }

    func testPreflightKeepsASafeAutomaticFeeWhenPreparationWouldRefreshIt() async {
        let network = makeNetwork(chainID: 1)
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(), interpretTransaction: { _ in nil })
        let reviewed = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, preparedFee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 111), currentBaseFeePerGas: 55)

        let prepared = await prepare(reviewed, using: ethereum, network: network, description: "safe automatic fee")
        XCTAssertEqual(prepared?.preparedFee, .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 222))
        guard case .safe(let estimate, _) = await preflight(reviewed, using: ethereum, network: network) else {
            return XCTFail("A new recommendation alone must not change a safe reviewed fee")
        }
        XCTAssertEqual(estimate.recommendedEIP1559Fee, prepared?.preparedFee)
    }

    func testPreflightRepricesReviewedLegacyFeeWhenAutomaticPreparationWouldSwitchToEIP1559() async {
        let network = makeNetwork(chainID: 1)
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(), interpretTransaction: { _ in nil })
        let reviewed = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .automatic, preparedFee: .legacy(gasPrice: 100))

        let prepared = await prepare(reviewed, using: ethereum, network: network, description: "automatic legacy fee")
        XCTAssertEqual(prepared?.preparedFee, .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 222))
        guard case .walletManagedUpdated(let update, _) = await preflight(reviewed, using: ethereum, network: network) else {
            return XCTFail("The stale legacy fee requires a new review")
        }
        XCTAssertEqual(update, TransactionFeeUpdate(preparedFee: .legacy(gasPrice: 125),
            provenance: .init(gasPrice: .automatic)))
    }

    func testPreparationAndPreflightReuseReviewedPrioritiesWithoutAFreshCurve() async {
        let network = makeNetwork(chainID: 1)
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: network.chainId)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let manual = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .eip1559(maxPriorityFeePerGas: 3, maxFeePerGas: nil),
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 107),
            feeProvenance: .init(maxPriorityFeePerGas: .manual, maxFeePerGas: .automatic), currentBaseFeePerGas: 50)
        let slider = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .legacy(gasPrice: nil), preparedFee: .legacy(gasPrice: 107),
            feeProvenance: .init(gasPrice: .slider), currentBaseFeePerGas: 90, nextBaseFeePerGas: 100)
        let cases: [(TransactionDraft, PreparedTransactionFee)] = [
            (manual, .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227)),
            (slider, .legacy(gasPrice: 117)),
        ]
        for (reviewed, expected) in cases {
            let prepared = await prepare(reviewed, using: ethereum, network: network,
                description: "reuse \(reviewed.feeSource) priority")
            XCTAssertEqual(prepared?.preparedFee, expected)
            XCTAssertEqual(prepared?.feeProvenance, reviewed.feeProvenance)
            let result = await preflight(reviewed, using: ethereum, network: network)
            guard case .walletManagedUpdated(let update, let estimate) = result else {
                return XCTFail("Expected to refresh the fee using the \(reviewed.feeSource) priority")
            }
            XCTAssertNil(estimate.info)
            XCTAssertEqual(update, TransactionFeeUpdate(preparedFee: expected, provenance: reviewed.feeProvenance))
        }
    }

    func testPreflightReturnsSafeUpdatesWalletFeesAndBlocksManualFees() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_003)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: 9_003,
            rpcURL: rpcURL + "/preflight"
        )
        let safeFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 7,
            maxFeePerGas: 227
        )
        let safe = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: 227
            ),
            preparedFee: safeFee,
            feeSource: .dapp,
            currentBaseFeePerGas: 100
        )
        switch await preflight(safe, using: ethereum, network: network) {
        case .safe(let estimate, _):
            XCTAssertEqual(estimate.endpointChainID, 9_003)
        default:
            XCTFail("Expected safe dapp fee")
        }

        let staleWalletFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 1,
            maxFeePerGas: 101
        )
        let automatic = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: staleWalletFee,
            feeSource: .automatic,
            currentBaseFeePerGas: 50
        )
        switch await preflight(automatic, using: ethereum, network: network) {
        case .walletManagedUpdated(let transaction, let estimate):
            XCTAssertEqual(
                transaction.preparedFee,
                .eip1559(
                    maxPriorityFeePerGas: 2,
                    maxFeePerGas: 222
                )
            )
            XCTAssertEqual(transaction.provenance.dominantSource(for: transaction.preparedFee), .automatic)
            XCTAssertEqual(estimate.currentBaseFee, 100)
            XCTAssertEqual(estimate.nextBaseFee, 110)
            XCTAssertEqual(estimate.endpointChainID, 9_003)
        default:
            XCTFail("Expected wallet-owned fee refresh")
        }

        let manual = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: staleWalletFee,
            feeSource: .manual,
            currentBaseFeePerGas: 50
        )
        switch await preflight(manual, using: ethereum, network: network) {
        case .userControlledUnsafe(let estimate):
            XCTAssertEqual(estimate.endpointChainID, 9_003)
        default:
            XCTFail("Expected unsafe manual fee to be blocked")
        }
    }

    func testPreflightRefreshesOnlyUnsafeWalletFieldInMixedDappFee() async {
        let rpc = makeEIP1559RPCStub(chainID: 9_004)
        let network = makeNetwork(
            chainID: 9_004,
            rpcURL: rpcURL + "/mixed-preflight"
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: nil
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: 107
            ),
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .automatic
            ),
            currentBaseFeePerGas: 50
        )

        switch await preflight(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .walletManagedUpdated(let updated, let estimate):
            XCTAssertEqual(
                updated.preparedFee,
                .eip1559(
                    maxPriorityFeePerGas: 7,
                    maxFeePerGas: 227
                )
            )
            XCTAssertEqual(estimate.endpointChainID, 9_004)
            XCTAssertEqual(
                updated.provenance,
                TransactionFeeProvenance(
                    maxPriorityFeePerGas: .dapp,
                    maxFeePerGas: .automatic
                )
            )
        default:
            XCTFail("Expected only the wallet-owned cap to refresh")
        }
    }

    func testPreflightReestimatesGasWithBothTheNewNonceAndTheUpdatedFee() async throws {
        let rpc = makeEIP1559RPCStub(nonceResult: .success("0x2"))
        let network = makeNetwork(chainID: 1)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let provenance = TransactionFeeProvenance(maxPriorityFeePerGas: .dapp, maxFeePerGas: .automatic)
        let refreshedFee = PreparedTransactionFee.eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 227)
        var transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0xc350", value: nil, data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 7, maxFeePerGas: 107), feeProvenance: provenance)
        transaction.setSuggestedNonce("0x1")
        rpc.onGasEstimate = { candidate in
            XCTAssertEqual(candidate.nonce, "0x2")
            XCTAssertEqual(candidate.preparedFee, refreshedFee)
        }
        for oldGas in [nil, "0xa000"] as [String?] {
            transaction.estimatedGasLimit = oldGas
            let result = try await ethereum.preflightTransactionFee(transaction, network: network)
            guard case .nonceChanged(let nonce, _, let gas, let update) = result else {
                return XCTFail("Expected both changes in the same review")
            }
            XCTAssertEqual(nonce, 2)
            XCTAssertEqual(update, TransactionFeeUpdate(preparedFee: refreshedFee, provenance: provenance))
            XCTAssertEqual(gas, oldGas == nil ? nil : "0x5208")
            XCTAssertEqual(rpc.estimateGasCallCount, oldGas == nil ? 0 : 2)
        }
    }

    func testPreflightReportsEndpointIdentityMismatchAsUnavailable() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success("0x2")
        )
        let network = makeNetwork(
            chainID: 9_007,
            rpcURL: rpcURL + "/preflight-chain-mismatch"
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 201
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )

        switch await preflight(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .unavailable(let estimate):
            XCTAssertEqual(estimate.endpointChainID, 2)
            XCTAssertEqual(estimate.support, .unknown)
        default:
            XCTFail("An endpoint mismatch is not an editable fee error")
        }
    }

    func testPreflightReportsUnknownFeeCapabilityAsUnavailable() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(9_008, withPrefix: true)),
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x64")
        )
        let network = makeNetwork(
            chainID: 9_008,
            rpcURL: rpcURL + "/preflight-unknown-capability"
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 201
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )

        switch await preflight(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .unavailable(let estimate):
            XCTAssertEqual(estimate.endpointChainID, 9_008)
            XCTAssertEqual(estimate.support, .unknown)
        default:
            XCTFail("Unknown capability is not an editable fee error")
        }
    }

    func testManualZeroTipPassesPreflight() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(9_022, withPrefix: true)),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x132",
                        next: "0x132"
                    ),
                    reward: fullRewards(
                        ["0x0", "0x0"]
                    )
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x132")
                )
            ),
            maxPriorityFeeResult: .success("0x0")
        )
        let network = makeNetwork(
            chainID: 9_022,
            rpcURL: rpcURL + "/manual-zero-tip-preflight"
        )
        let fee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 0,
            maxFeePerGas: 613
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            preparedFee: fee,
            feeSource: .manual,
            currentBaseFeePerGas: 306
        )

        switch await preflight(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .safe(let estimate, _):
            XCTAssertEqual(estimate.support, .eip1559)
            XCTAssertEqual(estimate.nextBaseFee, 306)
        default:
            XCTFail("A covered manual zero tip is safe to send")
        }
    }

    func testCompleteDappEIP1559FeeProceedsOnUnknownSupportEndpoint() async {
        let chainID = 9_023
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/unknown-support-dapp-type-2"
        )

        func makeContradictoryRPC() -> EthereumCoreRPCStub {
            EthereumCoreRPCStub(
                chainIDResult: .success(
                    String.hex(chainID, withPrefix: true)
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
                        baseFeeField: .missing
                    )
                )
            )
        }
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 200
            ),
            feeSource: .dapp
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: makeContradictoryRPC(), interpretTransaction: { _ in nil }),
            network: network,
            description: "complete dapp pair on unknown support"
        )

        XCTAssertEqual(
            prepared?.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: 2,
                maxFeePerGas: 200
            )
        )
        XCTAssertEqual(
            prepared?.feeProvenance,
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .dapp,
                maxFeePerGas: .dapp
            )
        )
        XCTAssertNil(prepared?.feeBasisBaseFeePerGas)
        XCTAssertEqual(prepared?.isReadyForApproval(on: network), true)

        guard let prepared else { return }
        switch await preflight(
            prepared,
            using: EthereumTransactionPreparation(rpc: makeContradictoryRPC(), interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .unavailable(let estimate):
            XCTAssertEqual(estimate.support, .unknown)
            XCTAssertFalse(estimate.carriesBaseFeeData)
        default:
            XCTFail("Preflight needs a current base fee to validate the dapp fee caps")
        }
    }

    func testManualFeeReachesReadyOnUnknownSupportEndpoint() async {
        let chainID = 9_024
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(chainID, withPrefix: true)),
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x64")
        )
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/unknown-support-manual-fee"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .legacy(gasPrice: 5),
            feeSource: .manual
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network,
            description: "manual fee on unknown support"
        )

        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 5))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .manual)
        XCTAssertEqual(prepared?.isReadyForApproval(on: network), true)
    }

    private func makeAnchorMismatchRPC(chainID: Int) -> EthereumCoreRPCStub {
        EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(chainID, withPrefix: true)),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: ["0x63", "0x64", "0x6e"],
                    reward: [
                        ["0x2", "0x4"],
                        ["0x3", "0x5"],
                    ]
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x65")
                )
            ),
            gasPriceResult: .success("0x64")
        )
    }

    private func makeCatalogHintedNetwork(
        chainID: Int,
        rpcURL: String
    ) throws -> EthereumNetwork {
        let url = try XCTUnwrap(URL(string: rpcURL))
        return EthereumNetwork(
            chainId: chainID,
            name: "Hinted",
            symbol: "ETH",
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .catalog(
                url,
                alchemyNetwork: nil,
                feeMarketHint: EthereumFeeMarketHint(
                    support: .eip1559,
                    checkedAt: ISO8601DateFormatter().string(from: Date()),
                    observedEndpoint: url.absoluteString
                )
            ),
            isTestnet: false,
            mightShowPrice: false,
            explorer: nil
        )
    }

    func testDappLegacyFeePreparesOnCatalogHintedChainWhenHistoryAnchorMismatches()
        async throws
    {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let chainID = 9_031
        let network = try makeCatalogHintedNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/hinted-anchor-mismatch"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: 150),
            feeSource: .dapp
        )

        let prepared = await prepare(
            transaction,
            using: EthereumTransactionPreparation(rpc: makeAnchorMismatchRPC(chainID: chainID), interpretTransaction: { _ in nil }),
            network: network,
            description: "dapp legacy fee on hinted chain"
        )

        XCTAssertEqual(prepared?.preparedFee, .legacy(gasPrice: 150))
        XCTAssertEqual(prepared?.feeProvenance.gasPrice, .dapp)
        XCTAssertEqual(prepared?.currentBaseFeePerGas, 101)
        XCTAssertNil(prepared?.nextBaseFeePerGas)
        XCTAssertEqual(prepared?.isReadyForApproval(on: network), true)
    }

    func testDappLegacyFeeBelowObservedUnknownBaseFeeRequiresFeeEdit()
        async throws
    {
        GasService.resetCapabilityCacheForTests()
        defer { GasService.resetCapabilityCacheForTests() }
        let chainID = 9_032
        let network = try makeCatalogHintedNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/hinted-below-basis"
        )
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: 50),
            feeSource: .dapp
        )
        let failed = expectation(description: "below-basis fee needs edit")

        Task { @MainActor in
            let onUpdate: (TransactionDraft) -> Void = { _ in }
            let onFeeEstimate: (GasEstimate) -> Void = { _ in }
            let completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void = { result in
                guard case .failure(let failure) = result else {
                    XCTFail("Unexpected preparation success")
                    return
                }
                XCTAssertEqual(failure, .unsafeFees)
                failed.fulfill()
            }
            do {
                var observedTransaction = transaction
                for try await event in EthereumTransactionPreparation(rpc: makeAnchorMismatchRPC(chainID: chainID), interpretTransaction: { _ in nil })
                    .prepareTransaction(observedTransaction, forceGasCheck: false, network: network)
                {
                    try Task.checkCancellation()
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        self.applyPreparationUpdate(event, to: &observedTransaction)
                        onUpdate(observedTransaction)
                    case .feeEstimate(let value):
                        value.applyBaseFeeContext(to: &observedTransaction)
                        onFeeEstimate(value)
                    case .ready: completion(.success(observedTransaction))
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
            }
        }

        await fulfillment(of: [failed], timeout: 2)
    }

    func testPreflightUnknownEstimateWithObservedBaseFeeValidatesUserFee() async {
        let chainID = 9_033
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-unknown-observed-basis"
        )

        func makeTransaction(gasPrice: BigUInt) -> TransactionDraft {
            TransactionDraft(
                from: "0x1",
                to: "0x2",
                gas: "0x5208",
                value: "0x0",
                data: "0x",
                feeIntent: .legacy(gasPrice: gasPrice),
                preparedFee: .legacy(gasPrice: gasPrice),
                feeSource: .dapp
            )
        }

        switch await preflight(
            makeTransaction(gasPrice: 150),
            using: EthereumTransactionPreparation(rpc: makeAnchorMismatchRPC(chainID: chainID), interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .safe(let estimate, _):
            XCTAssertEqual(estimate.support, .unknown)
        default:
            XCTFail("A user fee covering the observed basis is safe")
        }

        switch await preflight(
            makeTransaction(gasPrice: 50),
            using: EthereumTransactionPreparation(rpc: makeAnchorMismatchRPC(chainID: chainID), interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .userControlledUnsafe(let estimate):
            XCTAssertEqual(estimate.support, .unknown)
        default:
            XCTFail("A user fee below the observed basis stays editable")
        }
    }

    func testPreflightUnknownFeeMarketCannotRefreshARetainedBaseFee() async {
        let rpc = EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(9_034, withPrefix: true)),
            feeHistoryResult: .failure(StubError.expected),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .missing
                )
            ),
            gasPriceResult: .success("0x64")
        )
        let network = makeNetwork(
            chainID: 9_034,
            rpcURL: rpcURL + "/preflight-unknown-preserved-basis"
        )
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let fees: [PreparedTransactionFee] = [.legacy(gasPrice: 150), .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 150)]
        for fee in fees {
            let transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                          preparedFee: fee, feeSource: .dapp, currentBaseFeePerGas: 100)
            guard case .unavailable(let estimate) = await preflight(transaction, using: ethereum, network: network) else {
                return XCTFail("A retained base fee cannot supply a fresh preflight observation")
            }
            XCTAssertEqual(estimate.support, .unknown)
            XCTAssertFalse(estimate.carriesBaseFeeData)
        }
    }

    func testPreflightRequiresALiveGasPriceForAWalletManagedLegacyFee() async {
        let network = makeNetwork(chainID: 9_034, rpcURL: rpcURL + "/preflight-legacy-gas-price")
        let transaction = TransactionDraft(from: "0x1", to: "0x2", gas: "0x5208", value: nil, data: "0x",
                                      preparedFee: .legacy(gasPrice: 100), feeSource: .automatic)
        for gasPrice in [nil, "0x0"] as [String?] {
            let rpc = EthereumCoreRPCStub(chainIDResult: .success(network.chainIdHexString),
                                         gasPriceResult: gasPrice.map { .success($0) } ?? .failure(StubError.expected))
            let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
            let result = await preflight(transaction, using: ethereum, network: network)
            if gasPrice == nil {
                guard case .unavailable(let estimate) = result else { return XCTFail("Missing legacy gas price must block signing") }
                XCTAssertEqual(estimate.support, .legacy)
                XCTAssertNil(estimate.gasPrice)
            } else {
                guard case .safe(let estimate, _) = result else { return XCTFail("A live zero gas price is valid on a gas-free chain") }
                XCTAssertEqual(estimate.gasPrice, 0)
            }
        }
    }

    func testPreflightDoesNotInventPriorityWhenCurveIsUnavailable() async {
        let chainID = 9_013
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: chainID)
        let ethereum = EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-without-curve"
        )

        let safe = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 111
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        switch await preflight(safe, using: ethereum, network: network) {
        case .safe(let estimate, _):
            XCTAssertNil(estimate.info)
        default:
            XCTFail("An already-safe fee does not need a fresh curve")
        }

        let unsafeAutomatic = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 101
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 50
        )
        switch await preflight(
            unsafeAutomatic,
            using: ethereum,
            network: network
        ) {
        case .unavailable(let estimate):
            XCTAssertNil(estimate.info)
        default:
            XCTFail("An unsafe automatic fee needs a real priority curve")
        }

        let sliderPriority = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 7,
                maxFeePerGas: 107
            ),
            feeSource: .slider,
            currentBaseFeePerGas: 50
        )
        switch await preflight(
            sliderPriority,
            using: ethereum,
            network: network
        ) {
        case .walletManagedUpdated(let candidate, let estimate):
            XCTAssertEqual(
                candidate.preparedFee,
                .eip1559(
                    maxPriorityFeePerGas: 7,
                    maxFeePerGas: 227
                )
            )
            XCTAssertEqual(candidate.provenance.dominantSource(for: candidate.preparedFee), .slider)
            XCTAssertNil(estimate.info)
        default:
            XCTFail("Slider priority remains authoritative without a curve")
        }

        let lowUserCap = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: 105
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 1,
                maxFeePerGas: 105
            ),
            feeProvenance: TransactionFeeProvenance(
                maxPriorityFeePerGas: .automatic,
                maxFeePerGas: .dapp
            ),
            currentBaseFeePerGas: 50
        )
        switch await preflight(lowUserCap, using: ethereum, network: network) {
        case .userControlledUnsafe(let estimate):
            XCTAssertNil(estimate.info)
        default:
            XCTFail("A provably low user cap must remain editable")
        }
    }

    func testLegacySliderReusesItsPreviousPriorityWithoutCurve() async {
        let chainID = 9_014
        let rpc = makeEIP1559RPCStubWithoutFeeSuggestion(chainID: chainID)
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/legacy-slider-without-curve"
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: nil),
            preparedFee: .legacy(gasPrice: 107),
            feeProvenance: TransactionFeeProvenance(
                gasPrice: .slider
            ),
            currentBaseFeePerGas: 100
        )

        switch await preflight(
            transaction,
            using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
            network: network
        ) {
        case .walletManagedUpdated(let candidate, let estimate):
            XCTAssertEqual(
                candidate.preparedFee,
                .legacy(gasPrice: 117)
            )
            XCTAssertEqual(candidate.provenance.dominantSource(for: candidate.preparedFee), .slider)
            XCTAssertNil(estimate.info)
        default:
            XCTFail("The slider's known priority should be reusable")
        }
    }

    func testPreflightLegacyAutomaticRefreshIncludesHeadroom() async {
        let chainID = 9_025
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-legacy-headroom"
        )

        let automatic = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: nil),
            preparedFee: .legacy(gasPrice: 10),
            feeProvenance: TransactionFeeProvenance(
                gasPrice: .automatic
            ),
            currentBaseFeePerGas: 100
        )
        switch await preflight(automatic, using: ethereum, network: network) {
        case .walletManagedUpdated(let candidate, _):
            XCTAssertEqual(candidate.preparedFee, .legacy(gasPrice: 125))
            XCTAssertEqual(
                candidate.provenance,
                TransactionFeeProvenance(gasPrice: .automatic)
            )
        default:
            XCTFail("A stale automatic legacy fee refreshes with headroom")
        }

        let slider = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .legacy(gasPrice: nil),
            preparedFee: .legacy(gasPrice: 10),
            feeProvenance: TransactionFeeProvenance(
                gasPrice: .slider
            ),
            currentBaseFeePerGas: 100
        )
        switch await preflight(slider, using: ethereum, network: network) {
        case .walletManagedUpdated(let candidate, _):
            XCTAssertEqual(candidate.preparedFee, .legacy(gasPrice: 112))
            XCTAssertEqual(candidate.provenance.dominantSource(for: candidate.preparedFee), .slider)
        default:
            XCTFail("A stale slider legacy fee refreshes without headroom")
        }
    }

    func testPreflightRequiresCanonicalNonzeroGasLimit() async {
        let chainID = 9_015
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-gas-validation"
        )

        for gas in [nil, "0x0", "0x00", "not-hex"] as [String?] {
            let transaction = TransactionDraft(
                from: "0x1",
                to: "0x2",
                gas: gas,
                value: "0x0",
                data: "0x",
                preparedFee: .eip1559(
                    maxPriorityFeePerGas: 2,
                    maxFeePerGas: 222
                ),
                feeSource: .automatic,
                currentBaseFeePerGas: 100
            )

            switch await preflight(
                transaction,
                using: ethereum,
                network: network
            ) {
            case .unavailable:
                break
            default:
                XCTFail("Invalid gas unexpectedly passed preflight: \(gas ?? "nil")")
            }
        }
    }

    func testPreflightSafeFeeProductAcceptsBoundaryAndRejectsOneOver() async {
        let chainID = 9_016
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-safe-product"
        )
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let gasBoundary = maximum.quotientAndRemainder(
            dividingBy: 222
        ).quotient

        func transaction(gasLimit: BigUInt) -> TransactionDraft {
            TransactionDraft(
                from: "0x1",
                to: "0x2",
                gas: gasLimit.toHexString(withPrefix: true),
                value: "0x0",
                data: "0x",
                preparedFee: .eip1559(
                    maxPriorityFeePerGas: 2,
                    maxFeePerGas: 222
                ),
                feeSource: .automatic,
                currentBaseFeePerGas: 100
            )
        }

        switch await preflight(
            transaction(gasLimit: gasBoundary),
            using: ethereum,
            network: network
        ) {
        case .safe:
            break
        default:
            XCTFail("The maximum safe fee product was rejected")
        }

        switch await preflight(
            transaction(gasLimit: gasBoundary + BigUInt(1)),
            using: ethereum,
            network: network
        ) {
        case .unavailable:
            break
        default:
            XCTFail("A one-over-uint256 wallet fee product was accepted")
        }
    }

    func testPreflightPreservesOverflowingUserFeeForEditing() async {
        let chainID = 9_017
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-user-product"
        )
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let gasBoundary = maximum.quotientAndRemainder(
            dividingBy: 222
        ).quotient
        let fee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 222
        )
        let transaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: (gasBoundary + BigUInt(1)).toHexString(withPrefix: true),
            value: "0x0",
            data: "0x",
            preparedFee: fee,
            feeSource: .dapp,
            currentBaseFeePerGas: 100
        )

        switch await preflight(transaction, using: ethereum, network: network) {
        case .userControlledUnsafe:
            break
        default:
            XCTFail("An overflowing dapp fee should remain editable")
        }

        let mixedProvenance = TransactionFeeProvenance(
            maxPriorityFeePerGas: .manual,
            maxFeePerGas: .automatic
        )
        let mixedTransaction = TransactionDraft(
            from: "0x1",
            to: "0x2",
            gas: (gasBoundary + BigUInt(1)).toHexString(withPrefix: true),
            value: "0x0",
            data: "0x",
            preparedFee: fee,
            feeProvenance: mixedProvenance,
            currentBaseFeePerGas: 100
        )

        switch await preflight(
            mixedTransaction,
            using: ethereum,
            network: network
        ) {
        case .userControlledUnsafe:
            break
        default:
            XCTFail("A manual priority with a wallet cap should remain editable")
        }
    }

    func testPreflightWalletRefreshChecksFeeProductBoundary() async {
        let chainID = 9_018
        let ethereum = EthereumTransactionPreparation(rpc: makeEIP1559RPCStub(chainID: chainID), interpretTransaction: { _ in nil })
        let network = makeNetwork(
            chainID: chainID,
            rpcURL: rpcURL + "/preflight-refreshed-product"
        )
        let maximum = BigUInt(data: Data(repeating: 0xff, count: 32))
        let gasBoundary = maximum.quotientAndRemainder(
            dividingBy: 222
        ).quotient
        let staleFee = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 1,
            maxFeePerGas: 101
        )

        func transaction(gasLimit: BigUInt) -> TransactionDraft {
            TransactionDraft(
                from: "0x1",
                to: "0x2",
                gas: gasLimit.toHexString(withPrefix: true),
                value: "0x0",
                data: "0x",
                feeIntent: .automatic,
                preparedFee: staleFee,
                feeSource: .automatic,
                currentBaseFeePerGas: 50
            )
        }

        switch await preflight(
            transaction(gasLimit: gasBoundary),
            using: ethereum,
            network: network
        ) {
        case .walletManagedUpdated(let candidate, _):
            XCTAssertEqual(
                candidate.preparedFee,
                .eip1559(
                    maxPriorityFeePerGas: 2,
                    maxFeePerGas: 222
                )
            )
        default:
            XCTFail("A boundary-safe wallet refresh was rejected")
        }

        let overflowing = transaction(
            gasLimit: gasBoundary + BigUInt(1)
        )
        switch await preflight(
            overflowing,
            using: ethereum,
            network: network
        ) {
        case .unavailable:
            break
        default:
            XCTFail("An overflowing refreshed cap was accepted")
        }
    }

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

    func testEthereumRPCRetriesStructuredTransientHTTPFailuresThenSucceeds() async throws {
        try await assertStructuredTransientHTTPFailureRetries(statusCode: 429)
        try await assertStructuredTransientHTTPFailureRetries(statusCode: 503)
    }

    func testEthereumRPCDoesNotRetryPermanentClientHTTPFailure() async throws {
        let permanentFailureRPCURL = rpcURL + "/permanent-http"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry permanent HTTP failure")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: permanentFailureRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: permanentFailureRPCURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            let response = try Self.httpResponse(for: request, statusCode: 400)
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "error": ["code": -32_000, "message": "Permanent client error"]
            ])
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(permanentFailureRPCURL))
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1)
    }

    func testEthereumRPCDoesNotRetryTransientHTTPFailureWhenSendingTransaction() async {
        let sendRPCURL = rpcURL + "/send-transaction"
        await assertSendDoesNotRetry(rpcURL: sendRPCURL) { request in
            (try Self.httpResponse(for: request, statusCode: 503), Data())
        }
    }

    func testEthereumRPCDoesNotRetryTransportFailureWhenSendingTransaction() async {
        await assertSendDoesNotRetry(rpcURL: rpcURL + "/send-transport-error") { _ in
            throw StubError.expected
        }
    }

    func testEthereumRPCDoesNotRetryMalformedResponseWhenSendingTransaction() async {
        await assertSendDoesNotRetry(rpcURL: rpcURL + "/send-malformed-response") { request in
            (try Self.httpResponse(for: request, statusCode: 200), Data("{".utf8))
        }
    }

    func testEthereumRPCRawSendRejectsInvalidEnvelopesWithoutReplay() async throws {
        let bodies = [
            #"{"id":1,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"1.0","id":1,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":2,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":"1","result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":true,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":1.0000000000000001,"result":"0xaccepted"}"#,
            #"{"jsonrpc":"2.0","id":1.0000000000000001,"error":{"code":401,"message":"unauthorized"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":401.00000000000001,"message":"unauthorized"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":-32601.000000000001,"message":"failed"}}"#,
            #"{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted","error":null}"#,
            #"{"jsonrpc":"2.0","id":1,"result":null}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"message":"Missing code"}}"#,
        ]
        for statusCode in [200, 401] {
            for body in bodies {
                let requestCount = LockedCounter()
                let session = makeRPCSession()
                let authorization = EthereumAuthorizationProviderStub(
                    token: "current-token", replacementToken: "unused-token"
                )
                defer {
                    GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
                    session.invalidateAndCancel()
                }
                GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
                    _ = requestCount.increment()
                    return (try Self.httpResponse(for: request, statusCode: statusCode), Data(body.utf8))
                }

                let result = await asyncResult {
                    try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: authorization)
                        .sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
                }
                switch result {
                case .success(let hash):
                    XCTFail("Accepted invalid HTTP \(statusCode) reply: \(body), hash: \(hash)")
                case .failure(let error):
                    XCTAssertEqual(error as? EthereumRPCError, .unknown, body)
                }
                XCTAssertEqual(requestCount.value, 1, body)
                XCTAssertEqual(authorization.authorizationCallCount, 1, body)
                XCTAssertEqual(authorization.replacementCallCount, 0, body)
                XCTAssertEqual(authorization.invalidatedTokens, statusCode == 401 ? ["current-token"] : [], body)
            }
        }
    }

    func testEthereumRPCReadRetriesUncorrelatedErrorBeforeAcceptingValidReply() async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }
        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            let first = requestCount.increment() == 1
            let body = first
                ? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}"#
                : #"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#
            return (try Self.httpResponse(for: request, statusCode: first ? 500 : 200), Data(body.utf8))
        }

        let value = try await EthereumRPC(
            urlSession: session, authorizationProvider: RejectingRPCAuth(), waitForRetry: {}
        ).fetchGasPrice(endpoint: endpoint(rpcURL))

        XCTAssertEqual(value, "0x64")
        XCTAssertEqual(requestCount.value, 2)
    }

    func testEthereumRPCBlocksRawSendRedirectOnInjectedSession() async {
        let sourceURL = rpcURL + "/raw-send-redirect"
        let targetURL = rpcURL + "/raw-send-redirect-target"
        RedirectingGasServiceURLProtocol.configure(
            sourceURL: sourceURL,
            targetURL: targetURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            RedirectingGasServiceURLProtocol.self
        ]
        let session = URLSession(configuration: configuration)
        let completionReceived = expectation(
            description: "blocked raw-send redirect completed"
        )
        defer {
            session.invalidateAndCancel()
            RedirectingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(sourceURL), signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected redirected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestCount,
            1
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.targetRequestCount,
            0
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestBodies.count,
            1
        )
    }

    func testEthereumRPCBlocksReadRedirectOnInjectedSession() async {
        let sourceURL = rpcURL + "/read-redirect"
        let targetURL = rpcURL + "/read-redirect-target"
        RedirectingGasServiceURLProtocol.configure(
            sourceURL: sourceURL,
            targetURL: targetURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            RedirectingGasServiceURLProtocol.self
        ]
        let session = URLSession(configuration: configuration)
        let completionReceived = expectation(
            description: "blocked read redirect completed"
        )
        defer {
            session.invalidateAndCancel()
            RedirectingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(sourceURL))
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected redirected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.sourceRequestCount,
            1
        )
        XCTAssertEqual(
            RedirectingGasServiceURLProtocol.targetRequestCount,
            0
        )
    }

    func testEthereumRPCRawSendPreservesInjectedSessionDelegateCallbacks()
        async throws
    {
        let sendRPCURL = rpcURL + "/raw-send-session-delegate"
        let completionReceived = expectation(
            description: "raw-send completion received"
        )
        let sessionDelegate = RecordingRPCSessionDelegate()
        ChallengingGasServiceURLProtocol.configure(
            expectedURL: sendRPCURL
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [
            ChallengingGasServiceURLProtocol.self
        ]
        let session = URLSession(
            configuration: configuration,
            delegate: sessionDelegate,
            delegateQueue: nil
        )
        defer {
            session.invalidateAndCancel()
            ChallengingGasServiceURLProtocol.reset()
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(sendRPCURL), signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTAssertEqual(hash, "0xaccepted")
            case .failure(let error):
                XCTFail("Unexpected raw-send failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(
            ChallengingGasServiceURLProtocol.requestCount,
            1
        )
        XCTAssertEqual(sessionDelegate.challengeCount, 1)
    }

    func testEthereumRPCRetriesTransientAuthorizationAcquisitionFailure()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after authorization recovery"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .failure(StubError.expected),
                    .success("fresh-token"),
                ]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer fresh-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
    }

    func testEthereumRPCBoundsRepeatedAuthorizationAcquisitionFailures()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "bounded authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: Array(
                    repeating: Result<String?, Error>.failure(
                        StubError.expected
                    ),
                    count: 5
                )
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            if case .success(let gasPrice) = result {
                XCTFail("Unexpected gas price: \(gasPrice)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 0)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 5)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
    }

    func testEthereumRPCRetriesReadAfterReplacementAuthorizationFailure()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after replacement recovery"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .success("rejected-token"),
                    .success("fresh-token"),
                ],
                replacements: [.failure(StubError.expected)]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                attempt == 1
                    ? "Bearer rejected-token"
                    : "Bearer fresh-token"
            )
            if attempt == 1 {
                return (
                    try Self.httpResponse(for: request, statusCode: 401),
                    Data(#"{"error":"unauthorized"}"#.utf8)
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 2)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 1)
    }

    func testEthereumRPCSecond401IsTerminalAfterThrownReplacementFailure()
        async throws
    {
        try await assertSecond401IsTerminalAfterReplacementRecoveryFailure(
            .failure(StubError.expected)
        )
    }

    func testEthereumRPCSecond401IsTerminalAfterMissingReplacement()
        async throws
    {
        try await assertSecond401IsTerminalAfterReplacementRecoveryFailure(
            .success(nil)
        )
    }

    func testEthereumRPCCancelledNilReplacementAtRetryLimitRemainsCancellation() async throws {
        let requestCount = LockedCounter()
        let replacementStarted = expectation(description: "Final unauthorized replacement started")
        let gate = TestGate<Void>()
        func releaseReplacement() { gate.resolve(()) }
        let provider = SequencedEthereumAuthorizationProviderStub(
            authorizations: Array(repeating: .success("rejected-token"), count: 5),
            replacements: [.success(nil)],
            replacementPause: {
                replacementStarted.fulfill()
                await gate.wait()
            }
        )
        let session = makeRPCSession()
        defer {
            releaseReplacement()
            session.invalidateAndCancel()
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
        }
        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            return (
                try Self.httpResponse(for: request, statusCode: attempt < 5 ? 503 : 401),
                Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"unavailable"}}"#.utf8)
            )
        }
        let endpoint = alchemyEndpoint
        let rpc = EthereumRPC(urlSession: session, authorizationProvider: provider, waitForRetry: {})
        let task = Task { try await rpc.fetchGasPrice(endpoint: endpoint) }
        defer { task.cancel() }
        await fulfillment(of: [replacementStarted], timeout: 5)
        task.cancel()
        releaseReplacement()
        switch await task.result {
        case .success:
            XCTFail("Canceled replacement must not succeed")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Unexpected retry-limit error: \(error)")
        }
        XCTAssertEqual(requestCount.value, 5)
        XCTAssertEqual(provider.authorizationCallCount, 5)
        XCTAssertEqual(provider.replacementCallCount, 1)
        XCTAssertEqual(provider.invalidationCallCount, 0)
    }

    func testEthereumRPCInitialAuthorizationFailureDoesNotConsume401Recovery()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "gas price fetched after both recovery stages"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .failure(StubError.expected),
                    .success("rejected-token"),
                ],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                attempt == 1
                    ? "Bearer rejected-token"
                    : "Bearer replacement-token"
            )
            if attempt == 1 {
                return (
                    try Self.httpResponse(for: request, statusCode: 401),
                    Data(#"{"error":"unauthorized"}"#.utf8)
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64")
            case .failure(let error):
                XCTFail("Unexpected failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 2)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 2)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 1)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    func testEthereumRPCDoesNotSubmitWhenRawSendAuthorizationFails() async {
        let session = makeRPCSession()
        let unexpectedRequest = expectation(description: "raw transaction was not submitted")
        unexpectedRequest.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            unexpectedRequest.fulfill()
            return (
                try Self.httpResponse(for: request, statusCode: 200),
                Data(#"{"jsonrpc":"2.0","id":1,"result":"0xtransaction"}"#.utf8)
            )
        }

        let failures: [Result<String?, Error>] = [.failure(StubError.expected), .success(nil)]
        for failure in failures {
            let provider = SequencedEthereumAuthorizationProviderStub(authorizations: [failure])
            let client = EthereumSubmissionRPC(urlSession: session, authorizationProvider: provider)
            do {
                _ = try await client.sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
                XCTFail("Expected authorization failure")
            } catch {
                XCTAssertEqual(error as? EthereumRPCError, .notSubmitted)
            }
            XCTAssertEqual(provider.authorizationCallCount, 1)
            XCTAssertEqual(provider.replacementCallCount, 0)
        }
        await fulfillment(of: [unexpectedRequest], timeout: 1)
    }

    func testEthereumRPCClassifiesInvalidEndpointAsNotSubmitted() async {
        let completionReceived = expectation(
            description: "Invalid endpoint rejected before submission"
        )
        let invalidEndpoint = endpoint("rpc.example")
        XCTAssertNil(invalidEndpoint.url.scheme)

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(authorizationProvider: RejectingRPCAuth()).sendRawTransaction(endpoint: invalidEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(error as? EthereumRPCError, .notSubmitted)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 1)
    }

    func testEthereumRPCReturnsParsedRawSendResultFrom401WithoutReplay()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "accepted raw transaction result returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("unused-replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted"}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTAssertEqual(hash, "0xaccepted")
            case .failure(let error):
                XCTFail("Unexpected raw-send failure: \(error)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["rejected-token"]
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL]
        )
    }

    func testEthereumRPCNeverReplaysRawSendAfter401()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "raw transaction authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"FeeTooLow","data":null}}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(
                    error as? EthereumRPCError,
                    .serverError(
                        -32_000,
                        "FeeTooLow",
                        dataJSON: "null"
                    )
                )
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCNeverReplaysRawSendWhen401AlsoHasTransferError()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "HTTP 401 took precedence over transfer error"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.success("replacement-token")]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setResponseErrorHandler(
            for: alchemyRPCURL
        ) { response in
            response.statusCode == 401
                ? URLError(.networkConnectionLost)
                : nil
        }
        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                XCTAssertEqual(error as? EthereumRPCError, .unknown)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCInvalidatesFirstRejectedRawSendAuthorizationWithoutReplay()
        async throws
    {
        let requestCount = LockedCounter()
        let requestBodies = LockedDataRecorder()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "persistent authorization failure returned"
        )
        completionReceived.assertForOverFulfill = true
        let authorizationProvider = EthereumAuthorizationProviderStub(
            token: "rejected-token",
            replacementToken: "replacement-token"
        )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            requestBodies.append(try Self.bodyData(from: request))
            XCTAssertEqual(attempt, 1)
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            switch result {
            case .success(let hash):
                XCTFail("Unexpected transaction hash: \(hash)")
            case .failure(let error):
                guard case .unknown = error as? EthereumRPCError else {
                    XCTFail("Unexpected failure: \(error)")
                    completionReceived.fulfill()
                    return
                }
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(requestBodies.values.count, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["rejected-token"]
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL]
        )
    }

    func testEthereumRPCDoesNotRequestReplacementAuthorizationForRawSend()
        async throws
    {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "replacement authorization failure returned"
        )
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [.success("rejected-token")],
                replacements: [.failure(StubError.expected)]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer rejected-token"
            )
            _ = try Self.bodyData(from: request)
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.authorizationCallCount, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 1)
    }

    func testEthereumRPCDoesNotRefreshAuthorizationAfter403() async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "forbidden response returned")
        completionReceived.assertForOverFulfill = true
        let authorizationProvider = EthereumAuthorizationProviderStub(
            token: "current-token",
            replacementToken: "unused-token"
        )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            _ = requestCount.increment()
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer current-token"
            )
            return (
                try Self.httpResponse(for: request, statusCode: 403),
                Data(
                    #"{"jsonrpc":"2.0","id":1,"error":{"code":403,"message":"forbidden"}}"#.utf8
                )
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).sendRawTransaction(endpoint: alchemyEndpoint, signedTxData: "0x01")
            }
            if case .success(let hash) = result {
                XCTFail("Unexpected transaction hash: \(hash)")
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 1)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    func testEthereumRPCNeverAttachesAuthorizationToCustomOrKeyedURLs() async throws {
        let urls = [
            "https://rpc.example/custom",
            alchemyRPCURL,
            "https://eth-mainnet.g.alchemy.com/v2/embedded-key",
        ]
        let session = makeRPCSession()
        let authorizationProvider = EthereumAuthorizationProviderStub(token: "alchemy-only-token")
        defer {
            for url in urls {
                GasServiceURLProtocol.removeRequestHandler(for: url)
            }
            session.invalidateAndCancel()
        }

        for url in urls {
            let completionReceived = expectation(description: "request completed for \(url)")
            GasServiceURLProtocol.setRequestHandler(for: url) { request in
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (
                    try Self.httpResponse(for: request, statusCode: 200),
                    Data(#"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8)
                )
            }

            Task { @MainActor in
                let result = await asyncResult {
                    try await EthereumRPC(
                        urlSession: session,
                        authorizationProvider: authorizationProvider
                    ).fetchGasPrice(endpoint: endpoint(url))
                }
                if case .failure(let error) = result {
                    XCTFail("Unexpected failure: \(error)")
                }
                completionReceived.fulfill()
            }
            await fulfillment(of: [completionReceived], timeout: 2)
        }

        XCTAssertEqual(authorizationProvider.authorizationCallCount, 0)
        XCTAssertEqual(authorizationProvider.replacementCallCount, 0)
        XCTAssertEqual(authorizationProvider.invalidationCallCount, 0)
    }

    func testEthereumRPCPreservesRPCErrorFromNonSuccessHTTPResponse() async throws {
        let errorRPCURL = rpcURL + "/rpc-error"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry a valid RPC error")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: errorRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: errorRPCURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            let response = try Self.httpResponse(for: request, statusCode: 500)
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "error": [
                    "code": -32_601,
                    "message": "Method not found",
                    "data": [
                        "minimumPriorityFeePerGas": "0x1",
                        "baseFeePerGas": "0x132",
                    ],
                ],
            ])
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(errorRPCURL))
            }
            switch result {
            case .success(let gasPrice):
                XCTFail("Unexpected gas price: \(gasPrice)")
            case .failure(let error):
                guard let rpcError = error as? EthereumRPCError else {
                    XCTFail("Unexpected error: \(error)")
                    completionReceived.fulfill()
                    return
                }
                guard
                    case let .serverError(
                        code,
                        message,
                        dataJSON
                    ) = rpcError
                else {
                    XCTFail("Unexpected RPC error: \(rpcError)")
                    completionReceived.fulfill()
                    return
                }
                XCTAssertEqual(code, -32_601)
                XCTAssertEqual(message, "Method not found")
                XCTAssertEqual(
                    dataJSON,
                    #"{"baseFeePerGas":"0x132","minimumPriorityFeePerGas":"0x1"}"#
                )
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1)
    }

    private func makeEIP1559RPCStub(
        chainID: Int = EthereumNetwork.ethMainnetChainId,
        nonceResult: Result<String, Error> = .success("0x0")
    ) -> EthereumCoreRPCStub {
        EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(chainID, withPrefix: true)),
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
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            ),
            maxPriorityFeeResult: .success("0x2"),
            gasPriceResult: .success("0x70"),
            nonceResult: nonceResult
        )
    }

    private func makeEIP1559RPCStubWithoutFeeSuggestion(
        chainID: Int,
        currentBaseFee: String = "0x64",
        nextBaseFee: String = "0x6e"
    ) -> EthereumCoreRPCStub {
        EthereumCoreRPCStub(
            chainIDResult: .success(
                String.hex(chainID, withPrefix: true)
            ),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: currentBaseFee,
                        next: nextBaseFee
                    ),
                    reward: nil
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded(currentBaseFee)
                )
            )
        )
    }

    private func applyPreparationUpdate(_ event: TransactionPreparationEvent, to transaction: inout TransactionDraft) {
        switch event {
        case .nonce(let value): transaction.setSuggestedNonce(value)
        case .gasLimit(let value): transaction.estimatedGasLimit = value
        case .resolvedFee(let update): transaction.applyFeeUpdate(update)
        case .interpretation(let value): transaction.interpretation = value
        case .feeEstimate, .ready: XCTFail("Expected a prepared field update")
        }
    }

    private func prepare(
        _ transaction: TransactionDraft,
        using ethereum: EthereumTransactionPreparation,
        network: EthereumNetwork,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> TransactionDraft? {
        do {
            var prepared = transaction
            for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                switch event {
                case .ready: return prepared
                case .feeEstimate(let estimate): estimate.applyBaseFeeContext(to: &prepared)
                case .nonce, .gasLimit, .resolvedFee, .interpretation: applyPreparationUpdate(event, to: &prepared)
                }
            }
            XCTFail("Preparation ended without a ready transaction: \(description)", file: file, line: line)
        } catch {
            XCTFail("Unexpected preparation failure: \(error)", file: file, line: line)
        }
        return nil
    }

    private func preflight(
        _ transaction: TransactionDraft,
        using ethereum: EthereumTransactionPreparation,
        network: EthereumNetwork,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> TransactionFeePreflightResult {
        do { return try await ethereum.preflightTransactionFee(transaction, network: network) } catch {
            XCTFail("Unexpected preflight failure: \(error)", file: file, line: line)
            return .unavailable(GasEstimate(info: nil, nextBaseFee: nil))
        }
    }

    private func fetchEstimate(
        using service: GasService,
        endpoint: EthereumRPCEndpoint? = nil,
        chainID: Int? = nil,
        description: String = "gas estimate",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> GasEstimate {
        do {
            return try await service.fetchEstimate(endpoint: endpoint ?? self.endpoint(rpcURL), chainID: chainID)
        } catch {
            XCTFail("Unexpected estimate failure: \(error) (\(description))", file: file, line: line)
            return GasEstimate(info: nil, nextBaseFee: nil)
        }
    }

    private func assertStructuredTransientHTTPFailureRetries(
        statusCode: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let transientRPCURL = rpcURL + "/transient-\(statusCode)"
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completed after retrying HTTP \(statusCode)")
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: transientRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: transientRPCURL) { request in
            let attempt = requestCount.increment()
            let response = try Self.httpResponse(for: request, statusCode: attempt == 1 ? statusCode : 200)
            let data: Data
            if attempt == 1 {
                data = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0",
                    "id": 1,
                    "error": ["code": -32_000, "message": "Temporarily unavailable"]
                ])
            } else {
                data = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0",
                    "id": 1,
                    "result": "0x64"
                ])
            }
            return (response, data)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).fetchGasPrice(endpoint: endpoint(transientRPCURL))
            }
            switch result {
            case .success(let gasPrice):
                XCTAssertEqual(gasPrice, "0x64", file: file, line: line)
            case .failure(let error):
                XCTFail("Unexpected error after retry: \(error)", file: file, line: line)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 2)
        XCTAssertEqual(requestCount.value, 2, file: file, line: line)
    }

    private func assertSendDoesNotRetry(
        rpcURL: String,
        response: @escaping GasServiceURLProtocol.RequestHandler,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(description: "completion received")
        let unexpectedRetry = expectation(description: "did not retry transaction submission")
        unexpectedRetry.isInverted = true
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: rpcURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: rpcURL) { request in
            if requestCount.increment() > 1 {
                unexpectedRetry.fulfill()
            }
            return try response(request)
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumSubmissionRPC(urlSession: session, authorizationProvider: RejectingRPCAuth()).sendRawTransaction(
                    endpoint: endpoint(rpcURL), signedTxData: "0x01")
            }
            if case .success(let transactionHash) = result {
                XCTFail("Unexpected transaction hash: \(transactionHash)", file: file, line: line)
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived, unexpectedRetry], timeout: 1)
        XCTAssertEqual(requestCount.value, 1, file: file, line: line)
    }

    private func assertSecond401IsTerminalAfterReplacementRecoveryFailure(
        _ firstReplacement: Result<String?, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let requestCount = LockedCounter()
        let session = makeRPCSession()
        let completionReceived = expectation(
            description: "second unauthorized response returned"
        )
        completionReceived.assertForOverFulfill = true
        let authorizationProvider =
            SequencedEthereumAuthorizationProviderStub(
                authorizations: [
                    .success("rejected-token"),
                    .success("newer-token"),
                ],
                replacements: [
                    firstReplacement,
                    .success("unexpected-third-token"),
                ]
            )
        defer {
            GasServiceURLProtocol.removeRequestHandler(for: alchemyRPCURL)
            session.invalidateAndCancel()
        }

        GasServiceURLProtocol.setRequestHandler(for: alchemyRPCURL) { request in
            let attempt = requestCount.increment()
            let expectedAuthorization: String
            switch attempt {
            case 1:
                expectedAuthorization = "Bearer rejected-token"
            case 2:
                expectedAuthorization = "Bearer newer-token"
            default:
                expectedAuthorization = "Bearer unexpected-third-token"
            }
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                expectedAuthorization,
                file: file,
                line: line
            )
            guard attempt <= 2 else {
                return (
                    try Self.httpResponse(for: request, statusCode: 200),
                    Data(
                        #"{"jsonrpc":"2.0","id":1,"result":"0x64"}"#.utf8
                    )
                )
            }
            return (
                try Self.httpResponse(for: request, statusCode: 401),
                Data(#"{"error":"unauthorized"}"#.utf8)
            )
        }

        Task { @MainActor in
            let result = await asyncResult {
                try await EthereumRPC(
                    urlSession: session,
                    authorizationProvider: authorizationProvider
                ).fetchGasPrice(endpoint: alchemyEndpoint)
            }
            switch result {
            case .success(let gasPrice):
                XCTFail(
                    "Unexpected gas price: \(gasPrice)",
                    file: file,
                    line: line
                )
            case .failure(let error):
                guard case .unknown = error as? EthereumRPCError else {
                    XCTFail(
                        "Unexpected failure: \(error)",
                        file: file,
                        line: line
                    )
                    completionReceived.fulfill()
                    return
                }
            }
            completionReceived.fulfill()
        }

        await fulfillment(of: [completionReceived], timeout: 3)
        XCTAssertEqual(requestCount.value, 2, file: file, line: line)
        XCTAssertEqual(
            authorizationProvider.authorizationCallCount,
            2,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.replacementCallCount,
            1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidationCallCount,
            1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidatedTokens,
            ["newer-token"],
            file: file,
            line: line
        )
        XCTAssertEqual(
            authorizationProvider.invalidationURLs.map(\.absoluteString),
            [alchemyRPCURL],
            file: file,
            line: line
        )
    }

    private func makeRPCSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GasServiceURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeHangingRPCSession(
        onStart: @escaping @Sendable () -> Void,
        onStop: @escaping @Sendable () -> Void
    ) -> URLSession {
        HangingGasServiceURLProtocol.configure(
            onStart: onStart,
            onStop: onStop
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingGasServiceURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeNetwork(
        chainID: Int,
        rpcURL: String? = nil,
        mightShowPrice: Bool = false
    ) -> EthereumNetwork {
        EthereumNetwork(
            chainId: chainID,
            name: "Test",
            symbol: "ETH",
            nativeCurrencyDecimals: 18,
            rpcEndpoint: endpoint(rpcURL ?? self.rpcURL),
            isTestnet: false,
            mightShowPrice: mightShowPrice,
            explorer: nil
        )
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

    nonisolated private static func httpResponse(
        for request: URLRequest,
        statusCode: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> HTTPURLResponse {
        let url = try XCTUnwrap(request.url, file: file, line: line)
        return try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ),
            file: file,
            line: line
        )
    }

    nonisolated private static func bodyData(from request: URLRequest) throws -> Data {
        if let body = request.httpBody {
            return body
        }

        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                throw stream.streamError ?? StubError.expected
            }
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return body
    }
    private func asyncResult<Value: Sendable>(_ operation: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await operation()) } catch { return .failure(error) }
    }

    private func ethereumSendResult(_ operation: () async throws -> String) async -> Result<String, EthereumSendFailure>
    {
        do { return .success(try await operation()) } catch let error as EthereumSendFailure {
            return .failure(error)
        } catch { return .failure(.transport) }
    }

}

private enum StubError: Error {
    case expected
}

@MainActor
private final class FakeEthereumRPCClient: EthereumFeeRPCClient {

    struct FeeHistoryCall {
        let endpoint: EthereumRPCEndpoint
        let blockCount: UInt
        let newestBlock: String
        let rewardPercentiles: [Double]

        var rpcURL: String { return endpoint.url.absoluteString }
        var allowsAlchemyAuthorization: Bool {
            return endpoint.allowsAlchemyAuthorization
        }
    }

    private let feeHistoryResult: Result<EthereumFeeHistory, Error>
    private let chainIDResult: Result<String, Error>
    private let latestBlockResult: Result<EthereumLatestBlock, Error>?
    private let maxPriorityFeeResult: Result<String, Error>
    private let gasPriceResult: Result<String, Error>

    private(set) var feeHistoryCalls = [FeeHistoryCall]()
    private(set) var chainIDCallCount = 0
    private(set) var latestBlockCallCount = 0
    private(set) var maxPriorityFeeCallCount = 0
    private(set) var gasPriceCallCount = 0

    init(
        feeHistoryResult: Result<EthereumFeeHistory, Error>,
        chainIDResult: Result<String, Error> = .success("0x1"),
        latestBlockResult: Result<EthereumLatestBlock, Error>? = nil,
        maxPriorityFeeResult: Result<String, Error> =
            .failure(StubError.expected),
        gasPriceResult: Result<String, Error> = .failure(StubError.expected)
    ) {
        self.feeHistoryResult = feeHistoryResult
        self.chainIDResult = chainIDResult
        self.latestBlockResult = latestBlockResult
        self.maxPriorityFeeResult = maxPriorityFeeResult
        self.gasPriceResult = gasPriceResult
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        chainIDCallCount += 1
        return try chainIDResult.get()
    }

    @MainActor
    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint, blockCount: UInt, newestBlock: String, rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        feeHistoryCalls.append(
            FeeHistoryCall(
                endpoint: endpoint, blockCount: blockCount, newestBlock: newestBlock,
                rewardPercentiles: rewardPercentiles))
        return try feeHistoryResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        latestBlockCallCount += 1
        if let latestBlockResult { return try latestBlockResult.get() }
        switch feeHistoryResult {
        case .success(let history):
            let latestValue =
                history.baseFeePerGas.count >= 2
                ? history.baseFeePerGas[history.baseFeePerGas.count - 2] : history.baseFeePerGas.last
            let baseFee = latestValue.flatMap { BigUInt(hexString: $0) }.map { $0.toHexString(withPrefix: true) }
            return EthereumLatestBlock(
                number: "0x1", baseFeeField: baseFee.map(EthereumLatestBlock.BaseFeeField.encoded) ?? .missing)
        case .failure:
            return EthereumLatestBlock(number: "0x1", baseFeeField: .missing)
        }
    }

    @MainActor
    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        maxPriorityFeeCallCount += 1
        return try maxPriorityFeeResult.get()
    }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        return try gasPriceResult.get()
    }
}

@MainActor
private final class EthereumCoreRPCStub: EthereumReadRPCClient {

    private let chainIDResult: Result<String, Swift.Error>
    var feeHistoryResult: Result<EthereumFeeHistory, Swift.Error>
    var latestBlockResult: Result<EthereumLatestBlock, Swift.Error>
    private let maxPriorityFeeResult: Result<String, Swift.Error>
    private let gasPriceResult: Result<String, Swift.Error>
    var nonceResult: Result<String, Swift.Error>
    private let estimateGasResult: Result<String, Swift.Error>

    var onNonceLookup: (@MainActor () async throws -> Void)?
    var onLatestBlock: (@MainActor () async throws -> Void)?
    var onGasEstimate: ((TransactionDraft) -> Void)?
    private(set) var chainIDCallCount = 0
    private(set) var feeHistoryCallCount = 0
    private(set) var feeHistoryNewestBlocks = [String]()
    private(set) var latestBlockCallCount = 0
    private(set) var maxPriorityFeeCallCount = 0
    private(set) var gasPriceCallCount = 0
    private(set) var balanceCallCount = 0
    private(set) var nonceCallCount = 0
    private(set) var estimateGasCallCount = 0

    init(
        chainIDResult: Result<String, Swift.Error> = .success("0x1"),
        feeHistoryResult: Result<EthereumFeeHistory, Swift.Error> =
            .failure(StubError.expected),
        latestBlockResult: Result<EthereumLatestBlock, Swift.Error> =
            .failure(StubError.expected),
        maxPriorityFeeResult: Result<String, Swift.Error> =
            .failure(StubError.expected),
        gasPriceResult: Result<String, Swift.Error> =
            .failure(StubError.expected),
        nonceResult: Result<String, Swift.Error> = .success("0x0"),
        estimateGasResult: Result<String, Swift.Error> = .success("0x5208")
    ) {
        self.chainIDResult = chainIDResult
        self.feeHistoryResult = feeHistoryResult
        self.latestBlockResult = latestBlockResult
        self.maxPriorityFeeResult = maxPriorityFeeResult
        self.gasPriceResult = gasPriceResult
        self.nonceResult = nonceResult
        self.estimateGasResult = estimateGasResult
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        chainIDCallCount += 1
        return try chainIDResult.get()
    }

    @MainActor
    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint, blockCount: UInt, newestBlock: String, rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        feeHistoryCallCount += 1
        feeHistoryNewestBlocks.append(newestBlock)
        return try feeHistoryResult.get()
    }

    @MainActor
    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        maxPriorityFeeCallCount += 1
        return try maxPriorityFeeResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        latestBlockCallCount += 1
        try await onLatestBlock?()
        return try latestBlockResult.get()
    }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        return try gasPriceResult.get()
    }

    @MainActor
    func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        balanceCallCount += 1
        return "0x0"
    }

    @MainActor
    func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        nonceCallCount += 1
        try await onNonceLookup?()
        return try nonceResult.get()
    }

    @MainActor
    func estimateGas(network: EthereumNetwork, transaction: TransactionDraft) async throws -> String {
        estimateGasCallCount += 1
        onGasEstimate?(transaction)
        return try estimateGasResult.get()
    }
}

@MainActor
private final class EthereumSubmissionRPCStub: EthereumSubmissionRPCClient {
    private let sendResult: Result<String, Error>
    private(set) var submissions = [(endpoint: EthereumRPCEndpoint, signedTxData: String)]()

    init(sendResult: Result<String, Error>) {
        self.sendResult = sendResult
    }

    @MainActor
    func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String {
        submissions.append((endpoint, signedTxData))
        return try sendResult.get()
    }
}

@MainActor
private final class EthereumPreparationRPCStub: EthereumReadRPCClient {
    private let nonceResult: Result<String, Error>
    private let gasPriceResult: Result<String, Error>
    private var estimateGasResults: [Result<String, Error>]
    private let nonceRelease: TestDeferred<Void>?
    private let gasPriceRelease: TestDeferred<Void>?
    private let defersEstimateGasCompletions: Bool
    private var pendingEstimateGasCompletions = [TestGate<Void>]()
    private(set) var nonceCallCount = 0
    private(set) var gasPriceCallCount = 0
    private(set) var gasTransactions = [TransactionDraft]()
    var estimateGasCallCount: Int { gasTransactions.count }
    var onEstimateGasCall: (() -> Void)?

    init(
        nonceResult: Result<String, Error> = .success("0x1"),
        gasPriceResult: Result<String, Error> = .success("0x64"),
        estimateGasResults: [Result<String, Error>] = [.success("0x5208"), .success("0x5208")],
        nonceRelease: TestDeferred<Void>? = nil,
        gasPriceRelease: TestDeferred<Void>? = nil,
        defersEstimateGasCompletions: Bool = false
    ) {
        self.nonceResult = nonceResult
        self.gasPriceResult = gasPriceResult
        self.estimateGasResults = estimateGasResults
        self.nonceRelease = nonceRelease
        self.gasPriceRelease = gasPriceRelease
        self.defersEstimateGasCompletions = defersEstimateGasCompletions
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String { "0x1" }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        if let gasPriceRelease { try await gasPriceRelease.value() }
        return try gasPriceResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        EthereumLatestBlock(number: "0x1", baseFeeField: .missing)
    }

    @MainActor
    func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        throw StubError.expected
    }

    @MainActor
    func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        nonceCallCount += 1
        try await nonceRelease?.value()
        return try nonceResult.get()
    }

    @MainActor
    func estimateGas(network: EthereumNetwork, transaction: TransactionDraft) async throws -> String {
        gasTransactions.append(transaction)
        onEstimateGasCall?()
        guard !estimateGasResults.isEmpty else { throw StubError.expected }
        let result = estimateGasResults.removeFirst()
        if defersEstimateGasCompletions {
            let gate = TestGate<Void>()
            pendingEstimateGasCompletions.append(gate)
            await gate.wait()
        }
        return try result.get()
    }

    @MainActor
    func completeNextEstimateGas() {
        guard !pendingEstimateGasCompletions.isEmpty else { return }
        pendingEstimateGasCompletions.removeFirst().resolve(())
    }
}

private final class EthereumAuthorizationProviderStub: WalletNetworking.AlchemyAuthorizationProviding {
    private struct State: Sendable {
        var authorizationCallCount = 0
        var replacementCallCount = 0
        var invalidatedTokens = [String]()
        var invalidationURLs = [URL]()
    }
    private let state = Mutex(State())
    private let token: String?
    private let replacementToken: String?

    init(token: String? = nil, replacementToken: String? = nil) {
        self.token = token
        self.replacementToken = replacementToken
    }

    var authorizationCallCount: Int { state.withLock { $0.authorizationCallCount } }
    var replacementCallCount: Int { state.withLock { $0.replacementCallCount } }
    var invalidationCallCount: Int { state.withLock { $0.invalidatedTokens.count } }
    var invalidatedTokens: [String] { state.withLock { $0.invalidatedTokens } }
    var invalidationURLs: [URL] { state.withLock { $0.invalidationURLs } }

    func authorization(for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        state.withLock { $0.authorizationCallCount += 1 }
        guard WalletNetworking.AlchemyJWTProvider.isAlchemyRPCURL(url) else { return nil }
        return token.map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func replacementAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        state.withLock { $0.replacementCallCount += 1 }
        guard WalletNetworking.AlchemyJWTProvider.isAlchemyRPCURL(url) else { return nil }
        return replacementToken.map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func invalidateAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async {
        state.withLock { state in
            state.invalidatedTokens.append(rejected.token)
            state.invalidationURLs.append(url)
        }
    }
}

private final class SequencedEthereumAuthorizationProviderStub: WalletNetworking.AlchemyAuthorizationProviding {
    private struct State: Sendable {
        var authorizationResults: [Result<String?, Error>]
        var replacementResults: [Result<String?, Error>]
        var authorizationCallCount = 0
        var replacementCallCount = 0
        var invalidatedTokens = [String]()
        var invalidationURLs = [URL]()
    }
    private let state: Mutex<State>
    private let replacementPause: @Sendable () async -> Void

    init(
        authorizations: [Result<String?, Error>],
        replacements: [Result<String?, Error>] = [],
        replacementPause: @escaping @Sendable () async -> Void = {}
    ) {
        state = Mutex(State(authorizationResults: authorizations, replacementResults: replacements))
        self.replacementPause = replacementPause
    }

    var authorizationCallCount: Int { state.withLock { $0.authorizationCallCount } }
    var replacementCallCount: Int { state.withLock { $0.replacementCallCount } }
    var invalidationCallCount: Int { state.withLock { $0.invalidatedTokens.count } }
    var invalidatedTokens: [String] { state.withLock { $0.invalidatedTokens } }
    var invalidationURLs: [URL] { state.withLock { $0.invalidationURLs } }

    func authorization(for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        let result = state.withLock { state in
            state.authorizationCallCount += 1
            return state.authorizationResults.isEmpty ? .success(nil) : state.authorizationResults.removeFirst()
        }
        return try result.get().map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func replacementAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async throws -> WalletNetworking.AlchemyAuthorization? {
        let result = state.withLock { state in
            state.replacementCallCount += 1
            return state.replacementResults.isEmpty ? .success(nil) : state.replacementResults.removeFirst()
        }
        await replacementPause()
        return try result.get().map { WalletNetworking.AlchemyAuthorization(token: $0) }
    }

    func invalidateAuthorization(afterUnauthorized rejected: WalletNetworking.AlchemyAuthorization, for url: URL) async {
        state.withLock { state in
            state.invalidatedTokens.append(rejected.token)
            state.invalidationURLs.append(url)
        }
    }
}

private final class RecordingRPCSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let count = Mutex(0)
    var challengeCount: Int { count.withLock { $0 } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        count.withLock { $0 += 1 }
        completionHandler(.performDefaultHandling, nil)
    }
}

private final class RPCAuthenticationChallengeSender:
    NSObject,
    URLAuthenticationChallengeSender, Sendable
{

    private let resolution: Mutex<(@Sendable (Bool) -> Void)?>

    init(resolution: @escaping @Sendable (Bool) -> Void) {
        self.resolution = Mutex(resolution)
    }

    func use(
        _ credential: URLCredential,
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func continueWithoutCredential(
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func cancel(_ challenge: URLAuthenticationChallenge) {
        resolve(success: false)
    }

    func performDefaultHandling(
        for challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    func rejectProtectionSpaceAndContinue(
        with challenge: URLAuthenticationChallenge
    ) {
        resolve(success: true)
    }

    private func resolve(success: Bool) {
        let callback = resolution.withLock { value in
            let callback = value
            value = nil
            return callback
        }
        callback?(success)
    }
}

private final class ChallengingGasServiceURLProtocol: URLProtocol {
    // Foundation owns the loading object; its terminal callbacks share the mutex-protected completion gate.
    private final class ChallengeResolutionEndpoint: @unchecked Sendable {
        private weak var owner: ChallengingGasServiceURLProtocol?

        init(_ owner: ChallengingGasServiceURLProtocol) { self.owner = owner }

        func resolve(success: Bool) {
            guard let owner else { return }
            success ? owner.finishSuccessfully() : owner.fail()
        }
    }

    private struct Configuration: Sendable {
        var expectedURL: String?
        var requestCount = 0
    }
    private static let configuration = Mutex(Configuration())

    private struct LoadingState: Sendable {
        var challengeSender: RPCAuthenticationChallengeSender?
        var isFinished = false
    }
    private let loading = Mutex(LoadingState())

    static var requestCount: Int { configuration.withLock { $0.requestCount } }
    static func configure(expectedURL: String) { configuration.withLock { $0 = Configuration(expectedURL: expectedURL) } }
    static func reset() { configuration.withLock { $0 = Configuration() } }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(
        for request: URLRequest
    ) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            fail()
            return
        }

        let isExpected = Self.configuration.withLock { configuration in
            guard url.absoluteString == configuration.expectedURL else { return false }
            configuration.requestCount += 1
            return true
        }
        guard isExpected else {
            fail()
            return
        }

        let endpoint = ChallengeResolutionEndpoint(self)
        let sender = RPCAuthenticationChallengeSender { success in
            endpoint.resolve(success: success)
        }
        let canStart = loading.withLock { state in
            guard !state.isFinished else { return false }
            state.challengeSender = sender
            return true
        }
        guard canStart else { return }
        let protectionSpace = URLProtectionSpace(
            host: url.host ?? "rpc.example",
            port: url.port ?? 443,
            protocol: url.scheme,
            realm: "test",
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic
        )
        let challenge = URLAuthenticationChallenge(
            protectionSpace: protectionSpace,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: sender
        )
        client?.urlProtocol(
            self,
            didReceive: challenge
        )
    }

    override func stopLoading() {
        _ = claimCompletion()
    }

    private func finishSuccessfully() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            fail()
            return
        }
        guard claimCompletion() else { return }
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(
            self,
            didLoad: Data(
                #"{"jsonrpc":"2.0","id":1,"result":"0xaccepted"}"#.utf8
            )
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail() {
        guard claimCompletion() else { return }
        client?.urlProtocol(
            self,
            didFailWithError: URLError(.userAuthenticationRequired)
        )
    }
    private func claimCompletion() -> Bool {
        loading.withLock { state in
            guard !state.isFinished else { return false }
            state.isFinished = true
            state.challengeSender = nil
            return true
        }
    }

}

private final class RedirectingGasServiceURLProtocol: URLProtocol {

    private struct Configuration: Sendable {
        var sourceURL: String?
        var targetURL: String?
        var sourceRequestCount = 0
        var targetRequestCount = 0
        var sourceRequestBodies = [Data]()
    }
    private static let configuration = Mutex(Configuration())

    static var sourceRequestCount: Int { configuration.withLock { $0.sourceRequestCount } }
    static var targetRequestCount: Int { configuration.withLock { $0.targetRequestCount } }
    static var sourceRequestBodies: [Data] { configuration.withLock { $0.sourceRequestBodies } }

    static func configure(sourceURL: String, targetURL: String) {
        configuration.withLock { $0 = Configuration(sourceURL: sourceURL, targetURL: targetURL) }
    }

    static func reset() { configuration.withLock { $0 = Configuration() } }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(
        for request: URLRequest
    ) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestURL = request.url else {
            client?.urlProtocol(
                self,
                didFailWithError: StubError.expected
            )
            return
        }

        let body = request.httpBody ?? Data()
        let (sourceURL, targetURL) = Self.configuration.withLock { configuration in
            if requestURL.absoluteString == configuration.sourceURL {
                configuration.sourceRequestCount += 1
                configuration.sourceRequestBodies.append(body)
            } else if requestURL.absoluteString == configuration.targetURL {
                configuration.targetRequestCount += 1
            }
            return (configuration.sourceURL, configuration.targetURL)
        }

        if requestURL.absoluteString == sourceURL,
           let targetURL,
           let redirectURL = URL(string: targetURL),
           let response = HTTPURLResponse(
               url: requestURL,
               statusCode: 307,
               httpVersion: "HTTP/1.1",
               headerFields: ["Location": targetURL]
           ) {
            var redirectedRequest = request
            redirectedRequest.url = redirectURL
            client?.urlProtocol(
                self,
                wasRedirectedTo: redirectedRequest,
                redirectResponse: response
            )
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if requestURL.absoluteString == targetURL,
           let response = HTTPURLResponse(
               url: requestURL,
               statusCode: 200,
               httpVersion: "HTTP/1.1",
               headerFields: ["Content-Type": "application/json"]
           ) {
            client?.urlProtocol(
                self,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            client?.urlProtocol(
                self,
                didLoad: Data(
                    #"{"jsonrpc":"2.0","id":1,"result":"0xredirected"}"#.utf8
                )
            )
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        client?.urlProtocol(
            self,
            didFailWithError: StubError.expected
        )
    }

    override func stopLoading() {}
}

private final class GasServiceURLProtocol: URLProtocol {

    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    typealias ResponseErrorHandler = @Sendable (HTTPURLResponse) -> Error?

    private struct Registry: Sendable {
        var requestHandlers = [String: RequestHandler]()
        var responseErrorHandlers = [String: ResponseErrorHandler]()
    }
    private static let registry = Mutex(Registry())

    static func setRequestHandler(for url: String, handler: @escaping RequestHandler) {
        registry.withLock { $0.requestHandlers[url] = handler }
    }

    static func removeRequestHandler(for url: String) {
        registry.withLock { registry in
            registry.requestHandlers.removeValue(forKey: url)
            registry.responseErrorHandlers.removeValue(forKey: url)
        }
    }

    static func setResponseErrorHandler(for url: String, handler: @escaping ResponseErrorHandler) {
        registry.withLock { $0.responseErrorHandlers[url] = handler }
    }

    private static func requestHandler(for request: URLRequest) -> RequestHandler? {
        guard let url = request.url?.absoluteString else { return nil }
        return registry.withLock { $0.requestHandlers[url] }
    }

    private static func responseError(for request: URLRequest, response: HTTPURLResponse) -> Error? {
        guard let url = request.url?.absoluteString else { return nil }
        let handler = registry.withLock { $0.responseErrorHandlers[url] }
        return handler?(response)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler(for: request) else {
            client?.urlProtocol(self, didFailWithError: StubError.expected)
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            if let error = Self.responseError(
                for: request,
                response: response
            ) {
                client?.urlProtocol(self, didFailWithError: error)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class HangingGasServiceURLProtocol: URLProtocol {
    private struct State: Sendable {
        var onStart: (@Sendable () -> Void)?
        var onStop: (@Sendable () -> Void)?
        var requestCount = 0
    }
    private static let state = Mutex(State())
    static var requestCount: Int { state.withLock { $0.requestCount } }

    static func configure(onStart: @escaping @Sendable () -> Void, onStop: @escaping @Sendable () -> Void) {
        state.withLock { $0 = State(onStart: onStart, onStop: onStop) }
    }
    static func reset() { state.withLock { $0 = State() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let onStart = Self.state.withLock { state in
            state.requestCount += 1
            return state.onStart
        }
        onStart?()
    }

    override func stopLoading() { Self.state.withLock { $0.onStop }?() }
}

private final class LockedCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    @discardableResult
    func increment() -> Int {
        count.withLock {
            $0 += 1; return $0
        }
    }
}

private final class LockedDataRecorder: Sendable {
    private let data = Mutex([Data]())
    var values: [Data] { data.withLock { $0 } }
    func append(_ value: Data) { data.withLock { $0.append(value) } }
}

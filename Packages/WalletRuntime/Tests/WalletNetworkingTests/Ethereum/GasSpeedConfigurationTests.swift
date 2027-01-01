import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class GasSpeedConfigurationTests: EthereumNetworkingTestCase {
    private let fetchedInfo = GasPriceInfo(
        recommendedPriorityFee: 200,
        highPriorityFee: 300
    )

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
}

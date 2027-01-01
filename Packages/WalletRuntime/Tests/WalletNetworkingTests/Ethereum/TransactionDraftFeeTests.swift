import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class TransactionDraftFeeTests: EthereumNetworkingTestCase {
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
}

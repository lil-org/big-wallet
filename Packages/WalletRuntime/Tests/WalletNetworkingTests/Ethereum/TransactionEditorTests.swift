import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class TransactionEditorTests: EthereumNetworkingTestCase {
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
}

import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupTransactionEditingTests: XCTestCase, PopupTestSupport {
    func testCancelledTransactionSpeedLeavesFeeAndSelectionUnchanged() async throws {
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        let network = EthereumNetwork(
            chainId: EthereumNetwork.ethMainnetChainId,
            name: "Ethereum",
            symbol: "ETH",
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
            isTestnet: false,
            mightShowPrice: true,
            explorer: nil
        )
        let action = SendTransactionAction(
            transaction: transaction,
            resolvedNetwork: ResolvedEthereumNetwork(
                network: network,
                source: .custom
            ),
            walletId: "wallet",
            account: popupTestAccount()
        )
        var preparationCount = 0
        let operations = TransactionApprovalOperations(
            prepare: { _, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let session = PopupTransactionSession(
            action: action,
            operations: operations
        )
        session.start()
        let fee = session.snapshot.transaction.preparedFee
        let position = session.snapshot.gasSliderPosition
        let payloadData = try JSONSerialization.data(withJSONObject: [
            "interaction": "cancelled",
            "value": 200,
        ])
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: payloadData
        )

        session.setSpeed(payload)

        XCTAssertEqual(session.snapshot.transaction.preparedFee, fee)
        XCTAssertEqual(
            session.snapshot.gasSliderPosition,
            position
        )
        XCTAssertEqual(preparationCount, 1)
    }

    func testUnchangedPopupSpeedPreservesManualFeeCapAndReview() async throws {
        let fee = PreparedTransactionFee.eip1559(maxPriorityFeePerGas: 2_000_000_000, maxFeePerGas: 25_000_000_000)
        let transaction = TransactionDraft(
            from: popupTestAccount().address, to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0", gas: "0x5208", value: "0x0", data: "0x", preparedFee: fee, feeSource: .manual,
            currentBaseFeePerGas: 20_000_000_000
        )
        let session = await makeTransactionApprovalSession(transaction: transaction) { _, _ in .safe(popupTransactionEstimate()) }
        defer { session.invalidate() }
        let original = session.snapshot
        XCTAssertEqual(original.gasSliderPosition, 100)
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: JSONSerialization.data(withJSONObject: ["interaction": "ended", "value": original.gasSliderPosition])
        )

        session.setSpeed(payload)

        XCTAssertEqual(session.snapshot.transaction.preparedFee, fee)
        XCTAssertEqual(session.snapshot.transaction.feeProvenance, transaction.feeProvenance)
        XCTAssertEqual(session.snapshot.attemptID, original.attemptID)
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testCompletedPopupSpeedChangePublishesConsistentSelectionAndPreparesOnce() async throws {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0", gas: "0x5208", value: "0x0", data: "0x",
            feeIntent: .eip1559(maxPriorityFeePerGas: 100, maxFeePerGas: 300),
            preparedFee: .eip1559(maxPriorityFeePerGas: 100, maxFeePerGas: 300),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        let estimate = GasEstimate(
            info: .init(recommendedPriorityFee: 100, highPriorityFee: 200),
            nextBaseFee: 100, currentBaseFee: 100,
            support: .eip1559, endpointChainID: 10
        )
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.estimate(estimate)
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let selectedPosition = 137.5
        var observedPositions = [Double]()
        session.onChange = { [weak session] in
            guard let session else { return }
            if session.snapshot.transaction.speedPriorityFeeSource == .slider {
                observedPositions.append(session.snapshot.gasSliderPosition)
            }
        }
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: JSONSerialization.data(withJSONObject: [
                "interaction": "ended", "value": selectedPosition,
            ])
        )

        session.setSpeed(payload)
        await settleTransactionPreparation(session)

        XCTAssertEqual(preparationCount, 2)
        XCTAssertEqual(session.snapshot.phase, .ready)
        XCTAssertEqual(session.snapshot.transaction.speedPriorityFeeSource, .slider)
        XCTAssertFalse(observedPositions.isEmpty)
        XCTAssertTrue(observedPositions.allSatisfy { $0 == selectedPosition })
        XCTAssertEqual(session.snapshot.gasSliderPosition, selectedPosition)
    }

    func testPriorityFeeEditPreservesUntouchedFeeCapProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp] {
            let session = await makeFeeEditingSession(provenance: .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            ))

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "0",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.00000015",
                    maxFeePerGasGwei: "0.0000003"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.preparedFee, .eip1559(
                maxPriorityFeePerGas: 150,
                maxFeePerGas: 300
            ))
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                maxPriorityFeePerGas: .manual,
                maxFeePerGas: source
            ))
        }
    }

    func testFeeCapEditPreservesUntouchedPriorityFeeProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp] {
            let session = await makeFeeEditingSession(provenance: .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            ))

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "0",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.0000001",
                    maxFeePerGasGwei: "0.0000004"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.preparedFee, .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 400
            ))
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: .manual
            ))
        }
    }

    func testCustomFeeEditReplacesSliderProvenanceForBothFields() async {
        let provenances = [
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .slider,
                maxFeePerGas: .slider
            ),
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .slider,
                maxFeePerGas: .automatic
            ),
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .automatic,
                maxFeePerGas: .slider
            ),
        ]
        for provenance in provenances {
            for changesPriority in [true, false] {
                let session = await makeFeeEditingSession(provenance: provenance)

                XCTAssertTrue(session.applyEdits(
                    .custom(.init(
                        nonce: "0",
                        gasPriceGwei: nil,
                        maxPriorityFeePerGasGwei: changesPriority
                            ? "0.00000015" : "0.0000001",
                        maxFeePerGasGwei: changesPriority
                            ? "0.0000003" : "0.0000004"
                    )),
                    chain: popupTransactionNetwork()
                ))

                XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                    maxPriorityFeePerGas: .manual,
                    maxFeePerGas: .manual
                ))
            }
        }
    }

    func testNonceOnlyEditPreservesFeeProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp, .slider] {
            let provenance = TransactionFeeProvenance(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            )
            let session = await makeFeeEditingSession(provenance: provenance)

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "1",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.0000001",
                    maxFeePerGasGwei: "0.0000003"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "1")
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, provenance)
        }
    }

    func testNonceOnlyEditKeepsFailedTransactionUnapprovable() async {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic
        )
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { _, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.fail(.gasPriceUnavailable)
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()
                XCTFail("An invalid fee must not reach preflight")
                return try await source.value(cancellation: nil)
            }
        )

        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: "1",
                gasPriceGwei: "",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))

        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "1")
        XCTAssertNil(session.snapshot.transaction.preparedFee)
        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertFalse(session.snapshot.canApprove)
        XCTAssertEqual(preparationCount, 2)
    }

    func testSuggestedEditRestoresNonceAndOwnershipOfUnchangedFee() async {
        var transaction = popupReadyTransaction()
        transaction.setSuggestedNonce("0x0")
        transaction.replacePreparedFee(
            .legacy(gasPrice: 10),
            provenance: .init(gasPrice: .manual)
        )
        let pendingNonce = LockedTestValue<String?>(nil)
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                if transaction.nonce == nil {
                    guard let pendingNonce = pendingNonce.value else {
                        source.fail(.nonceUnavailable)
                        return source.stream
                    }
                    source.yield(.nonce(pendingNonce))
                }
                source.estimate(popupTransactionEstimate())
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: "7",
                gasPriceGwei: "0.00000001",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .manual)
        XCTAssertFalse(session.snapshot.transaction.nonceIsAutomatic)

        await settleTransactionPreparation(session)
        XCTAssertTrue(session.applyEdits(.suggested, chain: popupTransactionNetwork()))
        await settleTransactionPreparation(session)

        XCTAssertEqual(session.snapshot.transaction.manualNonceDecimalString, "7")
        XCTAssertEqual(session.snapshot.transaction.preparedFee, .legacy(gasPrice: 10))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .automatic)
        XCTAssertEqual(session.snapshot.suggestedNonce, "0")
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: popupTransactionNetwork()))
        XCTAssertNil(session.snapshot.suggestedNonce)
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertNil(session.snapshot.transaction.nonce)
        XCTAssertNil(session.snapshot.suggestedNonce)
        pendingNonce.value = "0x8"
        XCTAssertTrue(session.retryPreparation())
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        for nonce: String? in [nil, "8"] {
            XCTAssertTrue(session.applyEdits(
                .custom(.init(nonce: nonce, gasPriceGwei: "0.00000002", maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)),
                chain: popupTransactionNetwork()))
            await settleTransactionPreparation(session)
            XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
            XCTAssertEqual(session.snapshot.transaction.nonceIsAutomatic, nonce == nil)
        }
    }

    func testSuggestedFeesPreserveManualNonceAfterFailedLookup() async {
        var transaction = popupReadyTransaction()
        transaction.nonce = nil
        let pendingNonce = LockedTestValue<String?>(nil)
        let session = await makeTransactionApprovalSession(transaction: transaction, prepare: { current, _, _ in
            let source = PopupPreparationSource()
            source.estimate(popupTransactionEstimate())
            if current.nonce == nil {
                guard let pendingNonce = pendingNonce.value else {
                    source.fail(.nonceUnavailable)
                    return source.stream
                }
                source.yield(.nonce(pendingNonce))
            }
            source.ready()
            return source.stream
        }, preflight: { _, _ in .safe(popupTransactionEstimate()) })
        XCTAssertEqual(session.snapshot.phase, .failed)
        let network = popupTransactionNetwork()
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: "7", gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: network))
        await settleTransactionPreparation(session)
        XCTAssertNil(session.snapshot.suggestedNonce)
        XCTAssertTrue(session.applyEdits(.suggested, chain: network))
        await settleTransactionPreparation(session)
        XCTAssertTrue(session.snapshot.canApprove)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "7")
        XCTAssertFalse(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertTrue(session.snapshot.canResetNonce)

        pendingNonce.value = "0x8"
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: network))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertFalse(session.snapshot.canResetNonce)
    }

    func testLiveReviewCanResetManualNonceAfterAutomaticGasEstimationFails() async {
        var transaction = popupReadyTransaction()
        transaction.nonce = nil
        transaction.gas = nil
        let pendingNonce = LockedTestValue("0x5")
        let gasFails = LockedTestValue(true)
        var fetchedNonces = [String]()
        let session = await makeTransactionApprovalSession(transaction: transaction, prepare: { current, _, _ in
            let source = PopupPreparationSource()
            source.estimate(popupTransactionEstimate())
            if current.nonce == nil {
                let nonce = pendingNonce.value
                fetchedNonces.append(nonce)
                source.yield(.nonce(nonce))
            }
            if gasFails.value { source.fail(.gasEstimationFailed) }
            else {
                source.yield(.gasLimit("0x5208"))
                source.ready()
            }
            return source.stream
        }, preflight: { _, _ in
            XCTFail("Reset must return to review before approval")
            return .safe(popupTransactionEstimate())
        })
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.gasEstimationFailed))
        XCTAssertNil(session.snapshot.suggestedNonce)
        gasFails.value = false
        let chain = popupTransactionNetwork()
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: "7", gasPriceGwei: "0.00000001",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.manualNonceDecimalString, "7")
        XCTAssertTrue(session.snapshot.canResetNonce)
        pendingNonce.value = "0x9"
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(fetchedNonces, ["0x5", "0x9"])
        XCTAssertEqual(session.snapshot.suggestedNonce, "9")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testResetRestoredReplacementFetchesPendingNonceAfterGasEstimationFails() async {
        var pinned = popupReadyTransaction()
        pinned.nonce = "0x7"
        let chain = popupTransactionNetwork()
        let action = SendTransactionAction(transaction: pinned, resolvedNetwork: .init(network: chain, source: .custom),
            walletId: "wallet", account: popupTestAccount())
        var preparedNonces: [String?] = []
        let lookupFails = LockedTestValue(true)
        let session = PopupTransactionSession(action: action, operations: .init(prepare: { transaction, forceGasCheck, _ in
            XCTAssertTrue(forceGasCheck)
            let source = PopupPreparationSource()
            preparedNonces.append(transaction.nonce)
            if transaction.nonce != nil { source.fail(.gasEstimationFailed) }
            else if lookupFails.value { source.fail(.nonceUnavailable) }
            else {
                source.yield(.nonce("0x8"))
                source.yield(.gasLimit("0x5208"))
                source.ready()
            }
            return source.stream
        }, preflight: { _, _ in
            XCTFail("Reset must not initiate approval")
            return .safe(popupTransactionEstimate())
        }))
        session.start(forceGasCheck: true)
        await settleTransactionPreparation(session)
        XCTAssertTrue(session.snapshot.canResetNonce)
        XCTAssertNil(session.snapshot.latestWalletSuggestedFee)
        XCTAssertNil(session.snapshot.suggestedNonce)
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: nil, gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.nonce, "0x7")
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertEqual(session.snapshot.transaction.preparedFee, .legacy(gasPrice: 20))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .manual)
        XCTAssertNil(session.snapshot.transaction.nonce)
        XCTAssertFalse(session.snapshot.canApprove)
        lookupFails.value = false
        XCTAssertTrue(session.retryPreparation())
        await settleTransactionPreparation(session)
        XCTAssertEqual(preparedNonces, ["0x7", "0x7", nil, nil])
        XCTAssertEqual(session.snapshot.transaction.nonce, "0x8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertEqual(session.snapshot.suggestedNonce, "8")
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testInvalidCustomFeeDoesNotApplyNonceAndNoOpDoesNotRestartPreparation() async {
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let original = session.snapshot.transaction

        XCTAssertFalse(session.applyEdits(
            .custom(.init(
                nonce: "1",
                gasPriceGwei: "invalid",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))
        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: nil,
                gasPriceGwei: original.editableFields.gasPriceGwei,
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))

        XCTAssertEqual(session.snapshot.transaction.id, original.id)
        XCTAssertEqual(session.snapshot.transaction.nonce, original.nonce)
        XCTAssertEqual(preparationCount, 1)
    }

    private func makeFeeEditingSession(
        provenance: TransactionFeeProvenance
    ) async -> PopupTransactionSession {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            feeProvenance: provenance,
            currentBaseFeePerGas: 100
        )
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: popupTransactionNetwork(),
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            ),
            operations: TransactionApprovalOperations(
                prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    source.ready()
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()

                    return try await source.value(cancellation: nil)
                }
            )
        )
        session.start()
        await settleTransactionPreparation(session)
        return session
    }
}

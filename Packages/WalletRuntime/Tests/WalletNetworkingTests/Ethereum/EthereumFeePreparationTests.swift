import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumFeePreparationTests: EthereumNetworkingTestCase {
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
            await observePreparation(
                transaction(gasPrice: "0x6d"),
                using: EthereumTransactionPreparation(
                    rpc: makeEIP1559RPCStub(chainID: chainID),
                    interpretTransaction: { _ in nil }
                ),
                network: network,
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("A below-base dapp gas price unexpectedly prepared")
                        completed.fulfill()
                        return
                    }
                    XCTAssertEqual(failure, .unsafeFees)
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: network,
                onFeeEstimate: { value, _ in estimate = value },
                completion: { result in
                    if case .success(let transaction) = result {
                        prepared = transaction
                    } else {
                        XCTFail("Expected fresh automatic legacy fee")
                    }
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: network,
                completion: { result in
                    if case .failure(let failure) = result {
                        XCTAssertEqual(failure, .gasPriceUnavailable)
                    } else {
                        XCTFail("Expected gas-price discovery failure")
                    }
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                transaction,
                using: ethereum,
                network: network,
                onFeeEstimate: { value, _ in preparationEstimate = value },
                completion: { result in
                    if case .success(let transaction) = result {
                        prepared = transaction
                    } else {
                        XCTFail("Expected manual legacy fee to remain valid")
                    }
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                TransactionDraft(
                    from: "0x0000000000000000000000000000000000000001",
                    to: "0x0000000000000000000000000000000000000002",
                    nonce: "0x0",
                    gas: "0x5208",
                    value: "0x0",
                    data: "0x",
                    feeIntent: .automatic
                ),
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: network,
                onFeeEstimate: { value, _ in receivedEstimate = value },
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("Missing priority sources unexpectedly prepared")
                        completed.fulfill()
                        return
                    }
                    XCTAssertEqual(failure, .gasPriceUnavailable)
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                TransactionDraft(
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
                ),
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: chainID, rpcURL: rpcURL + "/low-cap-without-curve"),
                onUpdate: { latestUpdate = $0 },
                onFeeEstimate: { _, draft in latestUpdate = draft },
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("Low supplied cap unexpectedly prepared")
                        completed.fulfill()
                        return
                    }
                    XCTAssertEqual(failure, .unsafeFees)
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: 100, rpcURL: rpcURL + "/zero-tip-dapp-type-2"),
                onFeeEstimate: { value, _ in receivedEstimate = value },
                completion: { result in
                    guard case .success(let transaction) = result else {
                        XCTFail("A covered zero-tip dapp fee must prepare")
                        completed.fulfill()
                        return
                    }
                    prepared = transaction
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                TransactionDraft(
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
                ),
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: chainID, rpcURL: rpcURL + "/lone-zero-tip"),
                onUpdate: { latestUpdate = $0 },
                onFeeEstimate: { _, draft in latestUpdate = draft },
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("A lone zero tip unexpectedly prepared")
                        completed.fulfill()
                        return
                    }
                    XCTAssertEqual(failure, .unsafeFees)
                    completed.fulfill()
                }
            )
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: 9_006, rpcURL: rpcURL + "/provenance-only"),
                onUpdate: { updates.append($0) },
                completion: { result in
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
            )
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(rpc: rpc, interpretTransaction: { _ in nil }),
                network: makeNetwork(chainID: 1, rpcURL: rpcURL + "/wrong-chain-preparation"),
                onFeeEstimate: { value, _ in receivedEstimate = value },
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("Wrong-chain endpoint unexpectedly prepared")
                        completed.fulfill()
                        return
                    }
                    XCTAssertEqual(failure, .gasPriceUnavailable)
                    completed.fulfill()
                }
            )
        }

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertNil(receivedEstimate)
        XCTAssertEqual(rpc.chainIDCallCount, 1)
        XCTAssertEqual(rpc.latestBlockCallCount, 0)
        XCTAssertEqual(rpc.feeHistoryCallCount, 0)
        XCTAssertEqual(rpc.gasPriceCallCount, 0)
        XCTAssertEqual(rpc.estimateGasCallCount, 0)
    }
}

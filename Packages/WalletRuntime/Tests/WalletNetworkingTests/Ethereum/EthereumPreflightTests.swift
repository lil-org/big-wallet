import Foundation
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
final class EthereumPreflightTests: EthereumNetworkingTestCase {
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
            await observePreparation(
                transaction,
                using: EthereumTransactionPreparation(
                    rpc: makeAnchorMismatchRPC(chainID: chainID),
                    interpretTransaction: { _ in nil }
                ),
                network: network,
                completion: { result in
                    guard case .failure(let failure) = result else {
                        XCTFail("Unexpected preparation success")
                        return
                    }
                    XCTAssertEqual(failure, .unsafeFees)
                    failed.fulfill()
                }
            )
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
}

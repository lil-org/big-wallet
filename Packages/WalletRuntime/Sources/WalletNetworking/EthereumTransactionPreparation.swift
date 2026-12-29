// ∅ 2026 lil org

import Foundation
import WalletDomain

public struct EthereumTransactionPreparation: TransactionPreparing {

    public typealias TransactionInterpreter = @Sendable (String) async throws -> String?

    private let rpc: any EthereumReadRPCClient
    private let gasService: GasService
    private let interpretTransaction: TransactionInterpreter
    private let timing: HTTPResponseTiming

    public init(
        rpc: any EthereumReadRPCClient,
        interpretTransaction: @escaping TransactionInterpreter = TransactionInspector().interpret
    ) {
        self.init(rpc: rpc, now: { ContinuousClock.now }, interpretTransaction: interpretTransaction)
    }

    init(rpc: any EthereumReadRPCClient, now: @escaping @Sendable () -> ContinuousClock.Instant,
         sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = HTTPResponseTiming.live.sleepUntil,
         interpretTransaction: @escaping TransactionInterpreter) {
        self.rpc = rpc
        self.timing = HTTPResponseTiming(now: now, sleepUntil: sleepUntil)
        self.gasService = GasService(rpc: rpc)
        self.interpretTransaction = interpretTransaction
    }

    public func getBalance(network: EthereumNetwork, address: String) async throws -> BigUInt? {
        try Task.checkCancellation()
        guard network.supportsNativeBalance else { return nil }
        let encoded = try await rpc.getBalance(endpoint: network.rpcEndpoint, for: address)
        try Task.checkCancellation()
        guard let balance = EthereumQuantity.parseUInt256(encoded) else { throw EthereumRPCError.unknown }
        return balance
    }

    private func feeEstimate(network: EthereumNetwork, until deadline: ContinuousClock.Instant) async throws -> GasEstimate {
        let estimate = try await timing.lookup(until: deadline) { try await gasService.fetchEstimate(network: network) }
        guard let estimate, timing.now() < deadline else { return Self.expiredFeeEstimate(estimate) }
        return estimate
    }

    private enum PreparationStep: Sendable {
        case nonce(String)
        case estimate(GasEstimate)
        case gas(String)
        case interpretation(String?)
    }

    public func prepareTransaction(
        _ transaction: TransactionDraft,
        forceGasCheck: Bool,
        network: EthereumNetwork
    ) -> AsyncThrowingStream<TransactionPreparationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await withThrowingTaskGroup(of: PreparationStep.self) { group in
                    do {
                        try Task.checkCancellation()
                        guard transaction.feeIntent.isStructurallyValid else {
                            throw TransactionPreparationFailure.invalidTransaction
                        }
                        var current = transaction
                        var nonceIsReady = current.nonce != nil
                        var feeIsReady = false
                        var needsGasEstimate = current.gas == nil || forceGasCheck || current.requiresGasReestimation
                        var gasIsReady = !needsGasEstimate
                        var didBecomeReady = false

                        if !nonceIsReady {
                            group.addTask {
                                let deadline = TransactionApprovalOperations.decisionDeadline(for: timing.now())
                                let nonce = try await getNonce(network: network, from: transaction.from, until: deadline)
                                guard timing.now() < deadline else { throw TransactionPreparationFailure.nonceUnavailable }
                                return .nonce(nonce.toHexString(withPrefix: true))
                            }
                        }
                        group.addTask {
                            let deadline = TransactionApprovalOperations.decisionDeadline(for: timing.now())
                            let estimate = try await feeEstimate(network: network, until: deadline)
                            guard estimate.lookupWasTimely else { throw TransactionPreparationFailure.gasPriceUnavailable }
                            return .estimate(estimate)
                        }
                        if Self.shouldInspect(transaction) {
                            group.addTask {
                                .interpretation(try? await interpretTransaction(transaction.data))
                            }
                        }

                        while let step = try await group.next() {
                            try Task.checkCancellation()
                            switch step {
                            case .nonce(let nonce):
                                current.setSuggestedNonce(nonce)
                                nonceIsReady = true
                                continuation.yield(.nonce(nonce))
                            case .estimate(let estimate):
                                guard let policy = EthereumFeePolicy(network: network, estimate: estimate) else {
                                    throw TransactionPreparationFailure.gasPriceUnavailable
                                }
                                continuation.yield(.feeEstimate(estimate))
                                let resolution = try policy.prepare(current)
                                estimate.applyBaseFeeContext(to: &current)
                                if let update = resolution.update {
                                    current.applyFeeUpdate(update)
                                    continuation.yield(.resolvedFee(update))
                                }
                                if resolution.requiresEditing { throw TransactionPreparationFailure.unsafeFees }
                                feeIsReady = true
                            case .gas(let gas):
                                current.estimatedGasLimit = gas
                                gasIsReady = true
                                continuation.yield(.gasLimit(gas))
                            case .interpretation(let interpretation):
                                if let interpretation {
                                    current.interpretation = interpretation
                                    continuation.yield(.interpretation(interpretation))
                                }
                            }
                            if needsGasEstimate, nonceIsReady, feeIsReady {
                                needsGasEstimate = false
                                let prepared = current
                                group.addTask {
                                    var candidate = prepared
                                    candidate.estimatedGasLimit = nil
                                    return .gas(try await getGas(network: network, transaction: candidate))
                                }
                            }
                            if !didBecomeReady, nonceIsReady, feeIsReady, gasIsReady {
                                guard current.isReadyForApproval(on: network) else {
                                    throw TransactionPreparationFailure.invalidTransaction
                                }
                                didBecomeReady = true
                                continuation.yield(.ready)
                            }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                        group.cancelAll()
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func preflightTransactionFee(_ transaction: TransactionDraft, network: EthereumNetwork) async throws
        -> TransactionFeePreflightResult
    {
        var observedAt = timing.now()
        let nonceDeadline = TransactionApprovalOperations.decisionDeadline(for: observedAt)
        var pending: BigUInt?
        if transaction.nonceIsAutomatic {
            pending = try? await getNonce(network: network, from: transaction.from, until: nonceDeadline)
        }
        try Task.checkCancellation()
        let feeObservedAt = timing.now()
        if transaction.nonceIsAutomatic, pending == nil, feeObservedAt >= nonceDeadline {
            return .nonceUnavailable(Self.expiredFeeEstimate())
        }
        let feeDeadline = TransactionApprovalOperations.decisionDeadline(for: feeObservedAt)
        var estimate = try await feeEstimate(network: network, until: feeDeadline)
        guard estimate.lookupWasTimely else { return .unavailable(estimate) }
        if transaction.nonce != nil, transaction.nonceValue == nil { return .nonceUnavailable(estimate) }
        var fees = Self.evaluatePreflight(transaction, network: network, estimate: estimate,
                                          observedAt: transaction.nonceIsAutomatic ? observedAt : feeObservedAt)
        guard transaction.nonceIsAutomatic else { return fees }
        if pending != nil, timing.now() >= nonceDeadline {
            switch fees {
            case .safe, .walletManagedUpdated: break
            default: return fees
            }
            observedAt = timing.now()
            let retryDeadline = TransactionApprovalOperations.decisionDeadline(for: observedAt)
            async let refreshedEstimate = feeEstimate(network: network, until: retryDeadline)
            pending = try? await getNonce(network: network, from: transaction.from, until: retryDeadline)
            let nonceWasTimely = timing.now() < retryDeadline
            estimate = try await refreshedEstimate
            try Task.checkCancellation()
            guard nonceWasTimely else { return .nonceUnavailable(Self.expiredFeeEstimate(estimate)) }
            guard estimate.lookupWasTimely, timing.now() < retryDeadline else { return .unavailable(Self.expiredFeeEstimate(estimate)) }
            fees = Self.evaluatePreflight(transaction, network: network, estimate: estimate, observedAt: observedAt)
        }
        let feeUpdate: TransactionFeeUpdate?
        switch fees {
        case .safe: feeUpdate = nil
        case .walletManagedUpdated(let update, _): feeUpdate = update
        default: return fees
        }
        guard let pending else { return .nonceUnavailable(estimate) }
        guard pending != transaction.nonceValue else { return fees }
        guard transaction.estimatedGasLimit != nil else { return .nonceChanged(pending, estimate, feeUpdate: feeUpdate) }
        var candidate = transaction
        candidate.setSuggestedNonce(pending.toHexString(withPrefix: true))
        if let feeUpdate { candidate.applyFeeUpdate(feeUpdate) }
        let gas = try? await getGas(network: network, transaction: candidate)
        try Task.checkCancellation()
        return .nonceChanged(pending, estimate, estimatedGasLimit: gas, feeUpdate: feeUpdate)
    }

    private static func expiredFeeEstimate(_ estimate: GasEstimate? = nil) -> GasEstimate {
        var expired = GasEstimate(info: nil, nextBaseFee: nil, endpointChainID: estimate?.endpointChainID)
        expired.lookupWasTimely = false
        return expired
    }

    private static func evaluatePreflight(
        _ transaction: TransactionDraft, network: EthereumNetwork, estimate: GasEstimate, observedAt: ContinuousClock.Instant
    ) -> TransactionFeePreflightResult {
        guard let policy = EthereumFeePolicy(network: network, estimate: estimate) else { return .unavailable(estimate) }
        return policy.preflight(transaction, observedAt: observedAt)
    }

    public static func shouldInspect(_ transaction: TransactionDraft) -> Bool {
        return transaction.interpretation == nil && !transaction.to.isEmpty
    }

    private func getGas(network: EthereumNetwork, transaction: TransactionDraft) async throws -> String {
        let deadline = TransactionApprovalOperations.decisionDeadline(for: timing.now())
        let confirmed = try? await timing.lookup(until: deadline) {
            guard timing.now() < deadline else { throw TransactionPreparationFailure.gasEstimationFailed }
            let estimated = try await rpc.estimateGas(network: network, transaction: transaction)
            try Task.checkCancellation()
            guard timing.now() < deadline, let parsed = EthereumQuantity.parseUInt256(estimated), transaction.permitsGasLimit(parsed) else {
                throw TransactionPreparationFailure.gasEstimationFailed
            }
            var candidate = transaction
            candidate.gas = estimated
            return try await rpc.estimateGas(network: network, transaction: candidate)
        }
        try Task.checkCancellation()
        guard let confirmed, timing.now() < deadline, let confirmedValue = EthereumQuantity.parseUInt256(confirmed),
              transaction.permitsGasLimit(confirmedValue) else {
            throw TransactionPreparationFailure.gasEstimationFailed
        }
        return confirmed
    }

    private func getNonce(network: EthereumNetwork, from: String, until deadline: ContinuousClock.Instant) async throws -> BigUInt {
        do {
            let encoded = try await timing.lookup(until: deadline) { try await rpc.fetchNonce(endpoint: network.rpcEndpoint, for: from) }
            guard let nonce = TransactionDraft.parseNonce(encoded) else {
                throw TransactionPreparationFailure.nonceUnavailable
            }
            return nonce
        } catch {
            try Task.checkCancellation()
            throw TransactionPreparationFailure.nonceUnavailable
        }
    }
}

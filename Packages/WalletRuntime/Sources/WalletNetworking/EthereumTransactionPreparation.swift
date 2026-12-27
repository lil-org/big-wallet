// ∅ 2026 lil org

import Foundation
import WalletDomain

public struct EthereumTransactionPreparation: TransactionPreparing {

    private enum FeeResolutionOutcome: Sendable {
        case prepared(Transaction)
        case unsafeUserFee(Transaction)
        case unavailable(TransactionPreparationFailure)
    }

    public typealias TransactionInterpreter = @Sendable (String) async throws -> String?

    private let rpc: any EthereumRPCClient
    private let gasService: GasService
    private let interpretTransaction: TransactionInterpreter
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

    public init(
        rpc: any EthereumRPCClient,
        interpretTransaction: @escaping TransactionInterpreter = TransactionInspector().interpret
    ) {
        self.init(rpc: rpc, now: { ContinuousClock.now }, interpretTransaction: interpretTransaction)
    }

    init(rpc: any EthereumRPCClient, now: @escaping @Sendable () -> ContinuousClock.Instant,
         sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = HTTPResponseTiming.live.sleepUntil,
         interpretTransaction: @escaping TransactionInterpreter) {
        self.rpc = rpc
        self.now = now
        self.sleepUntil = sleepUntil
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

    private func lookup<Value: Sendable>(
        until deadline: ContinuousClock.Instant, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value? {
        try Task.checkCancellation()
        let (results, completion) = AsyncThrowingStream<Value, Error>.makeStream()
        // A cancelled RPC can still be waiting on a shared authorization refresh.
        let request = Task {
            do {
                try Task.checkCancellation()
                completion.yield(try await operation())
            } catch {
                completion.finish(throwing: error)
            }
        }
        let timer = Task {
            try await sleepUntil(deadline)
            completion.finish()
        }
        defer {
            completion.finish()
            request.cancel()
            timer.cancel()
        }
        var iterator = results.makeAsyncIterator()
        let value = try await iterator.next()
        try Task.checkCancellation()
        return value
    }

    private func feeEstimate(network: EthereumNetwork, until deadline: ContinuousClock.Instant) async throws -> GasEstimate {
        let estimate = try await lookup(until: deadline) { try await gasService.fetchEstimate(network: network) }
        guard let estimate, now() < deadline else { return Self.expiredFeeEstimate(estimate) }
        return estimate
    }

    private enum PreparationStep: Sendable {
        case nonce(String)
        case estimate(GasEstimate)
        case gas(String)
        case interpretation(String?)
    }

    public func prepareTransaction(
        _ transaction: Transaction,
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
                                let deadline = TransactionApprovalOperations.decisionDeadline(for: now())
                                let nonce = try await getNonce(network: network, from: transaction.from, until: deadline)
                                guard now() < deadline else { throw TransactionPreparationFailure.nonceUnavailable }
                                return .nonce(nonce.toHexString(withPrefix: true))
                            }
                        }
                        group.addTask {
                            let deadline = TransactionApprovalOperations.decisionDeadline(for: now())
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
                                if network.chainId > 0,
                                    estimate.endpointChainID == nil
                                        || estimate.endpointChainID == BigUInt(UInt64(network.chainId))
                                {
                                    continuation.yield(.feeEstimate(estimate))
                                }
                                let outcome = Self.resolveTransactionFee(current, network: network, estimate: estimate)
                                let resolved: Transaction
                                switch outcome {
                                case .prepared(let value), .unsafeUserFee(let value):
                                    resolved = value
                                case .unavailable(let failure):
                                    throw failure
                                }
                                let didChange =
                                    current.preparedFee != resolved.preparedFee
                                    || current.feeProvenance != resolved.feeProvenance
                                current.copyFeeState(from: resolved)
                                current.currentBaseFeePerGas = resolved.currentBaseFeePerGas
                                current.nextBaseFeePerGas = resolved.nextBaseFeePerGas
                                feeIsReady = true
                                if didChange, let fee = current.preparedFee {
                                    continuation.yield(.resolvedFee(.init(preparedFee: fee, provenance: current.feeProvenance)))
                                }
                                if case .unsafeUserFee = outcome { throw TransactionPreparationFailure.unsafeFees }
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

    public func preflightTransactionFee(_ transaction: Transaction, network: EthereumNetwork) async throws
        -> TransactionFeePreflightResult
    {
        var observedAt = now()
        let nonceDeadline = TransactionApprovalOperations.decisionDeadline(for: observedAt)
        var pending: BigUInt?
        if transaction.nonceIsAutomatic {
            pending = try? await getNonce(network: network, from: transaction.from, until: nonceDeadline)
        }
        try Task.checkCancellation()
        let feeObservedAt = now()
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
        if pending != nil, now() >= nonceDeadline {
            switch fees {
            case .safe, .walletManagedUpdated: break
            default: return fees
            }
            observedAt = now()
            let retryDeadline = TransactionApprovalOperations.decisionDeadline(for: observedAt)
            async let refreshedEstimate = feeEstimate(network: network, until: retryDeadline)
            pending = try? await getNonce(network: network, from: transaction.from, until: retryDeadline)
            let nonceWasTimely = now() < retryDeadline
            estimate = try await refreshedEstimate
            try Task.checkCancellation()
            guard nonceWasTimely else { return .nonceUnavailable(Self.expiredFeeEstimate(estimate)) }
            guard estimate.lookupWasTimely, now() < retryDeadline else { return .unavailable(Self.expiredFeeEstimate(estimate)) }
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
        if let feeUpdate { candidate.replacePreparedFee(feeUpdate.preparedFee, provenance: feeUpdate.provenance) }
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
        _ transaction: Transaction, network: EthereumNetwork, estimate: GasEstimate, observedAt: ContinuousClock.Instant
    ) -> TransactionFeePreflightResult {
        guard network.chainId > 0 else {
            return .unavailable(estimate)
        }
        if let endpointChainID = estimate.endpointChainID,
            endpointChainID != BigUInt(UInt64(network.chainId))
        {
            return .unavailable(estimate)
        }
        guard let preparedFee = transaction.preparedFee,
            preparedFee.isStructurallyValid
        else {
            return .unavailable(estimate)
        }
        guard !transaction.requiresGasReestimation, let gasLimit = transaction.gasLimitValue,
            !gasLimit.isZero
        else {
            return .unavailable(estimate)
        }

        guard preparedFee.maximumNetworkFee(gasLimit: gasLimit) != nil else {
            if transaction.feeProvenance.containsUserControlledValue(
                for: preparedFee
            ) {
                return .userControlledUnsafe(estimate)
            } else {
                return .unavailable(estimate)
            }
        }

        guard estimate.hasFeeObservation(for: transaction, on: network) else { return .unavailable(estimate) }
        if estimate.support == .legacy {
            return .safe(estimate, observedAt: observedAt)
        }
        guard let baseFee = estimate.nextBaseFee ?? estimate.currentBaseFee else { return .unavailable(estimate) }
        if preparedFee.hasSufficientEffectivePriorityFee(baseFeePerGas: baseFee) {
            return .safe(estimate, observedAt: observedAt)
        }
        guard estimate.support == .eip1559 else { return .userControlledUnsafe(estimate) }

        let updatedFee: PreparedTransactionFee?
        let updatedProvenance: TransactionFeeProvenance
        switch preparedFee {
        case .legacy(let existingGasPrice):
            let source =
                transaction.feeProvenance.gasPrice
                ?? transaction.feeSource
            guard source.isWalletManaged else {
                return .userControlledUnsafe(estimate)
            }
            let priority: BigUInt
            if source == .slider {
                if let previousBaseFee =
                    transaction.feeBasisBaseFeePerGas,
                    existingGasPrice > previousBaseFee
                {
                    priority = existingGasPrice - previousBaseFee
                } else {
                    guard let recommendedPriority =
                        estimate.info?.recommendedPriorityFee else {
                        return .unavailable(estimate)
                    }
                    priority = recommendedPriority
                }
            } else {
                guard
                    let recommendedPriority =
                        estimate.info?.recommendedPriorityFee
                else {
                    return .unavailable(estimate)
                }
                priority = recommendedPriority
            }
            let gasPrice: BigUInt?
            if source == .slider {
                let sliderGasPrice = baseFee + priority
                gasPrice =
                    Transaction.isValidUInt256(sliderGasPrice)
                    ? sliderGasPrice
                    : nil
            } else {
                gasPrice = GasFeeMath.suggestedLegacyGasPrice(
                    baseFeePerGas: baseFee,
                    priorityFeePerGas: priority
                )
            }
            updatedFee = gasPrice.map { .legacy(gasPrice: $0) }
            updatedProvenance = TransactionFeeProvenance(
                gasPrice: source
            )
        case .eip1559(
            let existingPriority,
            let existingMaxFee
        ):
            let prioritySource =
                transaction.feeProvenance.maxPriorityFeePerGas
                    ?? transaction.feeSource
            let maxFeeSource =
                transaction.feeProvenance.maxFeePerGas
                    ?? transaction.feeSource
            let priority: BigUInt
            if prioritySource.isUserControlled || prioritySource == .slider {
                priority = existingPriority
            } else {
                if maxFeeSource.isUserControlled,
                    existingMaxFee <= baseFee
                {
                    return .userControlledUnsafe(estimate)
                }
                guard
                    let recommendedPriority =
                        estimate.info?.recommendedPriorityFee
                else {
                    return .unavailable(estimate)
                }
                priority = recommendedPriority
            }

            let maxFee: BigUInt
            if maxFeeSource.isUserControlled {
                maxFee = existingMaxFee
            } else {
                guard
                    let recommended =
                        PreparedTransactionFee
                        .recommendedEIP1559(
                            baseFeePerGas: baseFee,
                            maxPriorityFeePerGas: priority
                        )
                else {
                    if prioritySource.isUserControlled {
                        return .userControlledUnsafe(estimate)
                    } else {
                        return .unavailable(estimate)
                    }
                }
                maxFee = recommended.feeCapPerGas
            }
            let fee = PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: priority,
                maxFeePerGas: maxFee
            )
            updatedFee =
                fee.hasSufficientEffectivePriorityFee(
                    baseFeePerGas: baseFee
                ) ? fee : nil
            updatedProvenance = TransactionFeeProvenance(
                maxPriorityFeePerGas: prioritySource,
                maxFeePerGas: maxFeeSource
            )
        }
        guard let updatedFee,
            updatedFee.isStructurallyValid
        else {
            if transaction.feeProvenance.containsUserControlledValue {
                return .userControlledUnsafe(estimate)
            } else {
                return .unavailable(estimate)
            }
        }
        guard updatedFee.maximumNetworkFee(gasLimit: gasLimit) != nil else {
            return .unavailable(estimate)
        }
        return .walletManagedUpdated(
            TransactionFeeUpdate(preparedFee: updatedFee, provenance: updatedProvenance), estimate
        )
    }


    public static func shouldInspect(_ transaction: Transaction) -> Bool {
        return transaction.interpretation == nil && !transaction.to.isEmpty
    }

    private func getGas(network: EthereumNetwork, transaction: Transaction) async throws -> String {
        do {
            let estimated = try await rpc.estimateGas(network: network, transaction: transaction)
            try Task.checkCancellation()
            guard let parsed = EthereumQuantity.parseUInt256(estimated), transaction.permitsGasLimit(parsed) else {
                throw TransactionPreparationFailure.gasEstimationFailed
            }
            var candidate = transaction
            candidate.gas = estimated
            let confirmed = try await rpc.estimateGas(network: network, transaction: candidate)
            try Task.checkCancellation()
            guard let confirmedValue = EthereumQuantity.parseUInt256(confirmed), transaction.permitsGasLimit(confirmedValue) else {
                throw TransactionPreparationFailure.gasEstimationFailed
            }
            return confirmed
        } catch {
            try Task.checkCancellation()
            throw TransactionPreparationFailure.gasEstimationFailed
        }
    }

    private static func resolveTransactionFee(
        _ transaction: Transaction, network: EthereumNetwork, estimate: GasEstimate
    ) -> FeeResolutionOutcome {
        guard transaction.feeIntent.isStructurallyValid else { return .unavailable(.invalidTransaction) }
        var resolved = transaction
        let previousBaseFee = transaction.feeBasisBaseFeePerGas
        let baseFee = estimate.nextBaseFee ?? estimate.currentBaseFee
        estimate.applyBaseFeeContext(to: &resolved)

        guard network.chainId > 0 else {
            return .unavailable(.gasPriceUnavailable)
        }
        if let endpointChainID = estimate.endpointChainID,
            endpointChainID != BigUInt(UInt64(network.chainId))
        {
            return .unavailable(.gasPriceUnavailable)
        }
        func apply(
            _ fee: PreparedTransactionFee,
            source: TransactionFeeSource,
            preservingExistingSources: Bool
        ) -> Bool {
            guard fee.isStructurallyValid else { return false }
            if resolved.preparedFee == fee {
                var provenance = resolved.feeProvenance
                if preservingExistingSources {
                    provenance.fillMissingSources(
                        for: fee,
                        with: source
                    )
                } else if resolved.feeSource != source {
                    provenance = TransactionFeeProvenance(
                        source: source,
                        for: fee
                    )
                }
                resolved.replaceFeeProvenance(provenance)
                return true
            }
            resolved.setPreparedFee(
                fee,
                source: source,
                preservingExistingSources: preservingExistingSources
            )
            return true
        }

        if resolved.feeSource == .slider,
            let sliderFee = resolved.preparedFee
        {
            let refreshedFee: PreparedTransactionFee?
            switch sliderFee {
            case .eip1559(let priorityFee, _):
                refreshedFee = baseFee.flatMap {
                    PreparedTransactionFee.recommendedEIP1559(
                        baseFeePerGas: $0,
                        maxPriorityFeePerGas: priorityFee
                    )
                }
            case .legacy(let gasPrice):
                if estimate.support == .legacy {
                    refreshedFee = .legacy(gasPrice: gasPrice)
                } else if estimate.support == .eip1559,
                    let baseFee
                {
                    let priorityFee: BigUInt
                    if let previousBaseFee,
                        gasPrice > previousBaseFee
                    {
                        priorityFee = gasPrice - previousBaseFee
                    } else {
                        guard let recommendedPriority =
                            estimate.info?.recommendedPriorityFee else {
                            return .unavailable(.gasPriceUnavailable)
                        }
                        priorityFee = recommendedPriority
                    }
                    let refreshedGasPrice = baseFee + priorityFee
                    refreshedFee =
                        Transaction.isValidUInt256(
                            refreshedGasPrice
                        ) ? .legacy(gasPrice: refreshedGasPrice) : nil
                } else {
                    refreshedFee = nil
                }
            }
            guard let refreshedFee,
                apply(
                    refreshedFee,
                    source: .slider,
                    preservingExistingSources: false
                )
            else {
                return .unavailable(.invalidTransaction)
            }
            return .prepared(resolved)
        }

        switch resolved.feeIntent {
        case .automatic:
            switch estimate.support {
            case .eip1559:
                guard let baseFee else {
                    return .unavailable(.gasPriceUnavailable)
                }
                if case .some(.legacy(let gasPrice)) =
                    resolved.preparedFee,
                    resolved.feeProvenance.gasPrice?
                        .isUserControlled == true
                {
                    guard
                        PreparedTransactionFee
                            .legacy(gasPrice: gasPrice)
                            .hasSufficientEffectivePriorityFee(
                                baseFeePerGas: baseFee
                            )
                    else {
                        return .unsafeUserFee(resolved)
                    }
                    break
                }

                let prioritySource =
                    resolved.feeProvenance.maxPriorityFeePerGas
                    ?? .automatic
                let maxFeeSource =
                    resolved.feeProvenance.maxFeePerGas ?? .automatic
                let priorityFee: BigUInt
                if prioritySource.isUserControlled
                    || prioritySource == .slider {
                    guard
                        let existingPriority =
                            resolved.maxPriorityFeePerGasValue
                    else {
                        return .unsafeUserFee(resolved)
                    }
                    priorityFee = existingPriority
                } else {
                    if maxFeeSource.isUserControlled,
                        let existingMaxFee =
                            resolved.maxFeePerGasValue,
                        existingMaxFee <= baseFee
                    {
                        return .unsafeUserFee(resolved)
                    }
                    guard let recommendedPriority =
                        estimate.info?.recommendedPriorityFee else {
                        return .unavailable(.gasPriceUnavailable)
                    }
                    priorityFee = recommendedPriority
                }

                let fee: PreparedTransactionFee
                if maxFeeSource.isUserControlled {
                    guard
                        let existingMaxFee =
                            resolved.maxFeePerGasValue
                    else {
                        return .unsafeUserFee(resolved)
                    }
                    fee = .eip1559(
                        maxPriorityFeePerGas: priorityFee,
                        maxFeePerGas: existingMaxFee
                    )
                } else {
                    guard
                        let recommended =
                            PreparedTransactionFee.recommendedEIP1559(
                                baseFeePerGas: baseFee,
                                maxPriorityFeePerGas: priorityFee
                        ) else {
                        if prioritySource.isUserControlled {
                            return .unsafeUserFee(resolved)
                        } else {
                            return .unavailable(.gasPriceUnavailable)
                        }
                    }
                    fee = recommended
                }
                guard fee.hasSufficientEffectivePriorityFee(
                    baseFeePerGas: baseFee
                ) else {
                    if prioritySource.isUserControlled
                        || maxFeeSource.isUserControlled {
                        return .unsafeUserFee(resolved)
                    } else {
                        return .unavailable(.gasPriceUnavailable)
                    }
                }
                guard apply(
                    fee,
                    source: .automatic,
                    preservingExistingSources: true
                ) else {
                    if prioritySource.isUserControlled
                        || maxFeeSource.isUserControlled {
                        return .unsafeUserFee(resolved)
                    } else {
                        return .unavailable(.gasPriceUnavailable)
                    }
                }
            case .legacy:
                if resolved.feeProvenance.gasPrice?
                    .isUserControlled == true,
                    let existingFee = resolved.preparedFee,
                    existingFee.gasPrice != nil
                {
                    guard existingFee.isStructurallyValid,
                        existingFee.gasPrice.map({
                            Transaction.isValidGasPrice($0, on: network)
                        }) == true
                    else {
                        return .unsafeUserFee(resolved)
                    }
                    break
                }
                guard let gasPrice = estimate.gasPrice,
                    apply(
                        .legacy(gasPrice: gasPrice),
                        source: .automatic,
                        preservingExistingSources: false
                    )
                else {
                    return .unavailable(.gasPriceUnavailable)
                }
            case .unknown:
                if let existingFee = resolved.preparedFee,
                    existingFee.isStructurallyValid,
                    resolved.feeProvenance.containsUserControlledValue(
                        for: existingFee
                    ),
                    existingFee.gasPrice.map({
                        Transaction.isValidGasPrice($0, on: network)
                    }) != false
                {
                    break
                }
                return .unavailable(.gasPriceUnavailable)
            }

        case .legacy(let requestedGasPrice):
            let gasPriceSource =
                resolved.feeProvenance.gasPrice
                ?? (requestedGasPrice == nil ? .automatic : .dapp)
            var candidateGasPrice: BigUInt?
            if gasPriceSource.isUserControlled {
                candidateGasPrice =
                    resolved.preparedFee?.gasPrice ?? requestedGasPrice
            } else if estimate.support == .eip1559,
                let baseFee
            {
                guard
                    let priorityFee =
                        estimate.info?.recommendedPriorityFee
                else {
                    return .unavailable(.gasPriceUnavailable)
                }
                guard
                    let derivedGasPrice =
                        GasFeeMath
                        .suggestedLegacyGasPrice(
                            baseFeePerGas: baseFee,
                            priorityFeePerGas: priorityFee
                        )
                else {
                    return .unavailable(.invalidTransaction)
                }
                candidateGasPrice = derivedGasPrice
            } else {
                candidateGasPrice = estimate.gasPrice
            }
            guard var gasPrice = candidateGasPrice else {
                return .unavailable(.gasPriceUnavailable)
            }

            if estimate.support == .eip1559 {
                guard let baseFee else {
                    return .unavailable(.gasPriceUnavailable)
                }
                if gasPriceSource.isWalletManaged {
                    let minimum =
                        baseFee
                        + PreparedTransactionFee.minimumPriorityFeePerGas
                    guard Transaction.isValidUInt256(minimum) else {
                        return .unavailable(.invalidTransaction)
                    }
                    if gasPrice < minimum {
                        gasPrice = minimum
                    }
                } else if gasPrice < baseFee {
                    return .unsafeUserFee(resolved)
                }
            }
            guard Transaction.isValidGasPrice(gasPrice, on: network) else {
                if gasPriceSource.isUserControlled {
                    return .unsafeUserFee(resolved)
                } else {
                    return .unavailable(.gasPriceUnavailable)
                }
            }
            guard
                apply(
                    .legacy(gasPrice: gasPrice),
                    source: gasPriceSource,
                    preservingExistingSources: true
                )
            else {
                if gasPriceSource.isUserControlled {
                    return .unsafeUserFee(resolved)
                } else {
                    return .unavailable(.invalidTransaction)
                }
            }

        case .eip1559(
            let requestedPriorityFee,
            let requestedMaxFee
        ):
            let prioritySource =
                resolved.feeProvenance.maxPriorityFeePerGas
                ?? (requestedPriorityFee == nil ? .automatic : .dapp)
            let maxFeeSource =
                resolved.feeProvenance.maxFeePerGas
                ?? (requestedMaxFee == nil ? .automatic : .dapp)
            guard estimate.support == .eip1559,
                let baseFee
            else {
                guard estimate.support == .unknown,
                    prioritySource.isUserControlled,
                    maxFeeSource.isUserControlled,
                    let priority =
                        resolved.preparedFee?.maxPriorityFeePerGas
                        ?? requestedPriorityFee,
                    let maxFee = resolved.preparedFee?.maxFeePerGas
                        ?? requestedMaxFee,
                    apply(
                        .eip1559(
                            maxPriorityFeePerGas: priority,
                            maxFeePerGas: maxFee
                        ),
                        source: .automatic,
                        preservingExistingSources: true
                    )
                else {
                    return .unavailable(.gasPriceUnavailable)
                }
                break
            }
            let priorityFee: BigUInt
            if prioritySource.isUserControlled
                || prioritySource == .slider
            {
                guard
                    let controlledPriority =
                        resolved.preparedFee?.maxPriorityFeePerGas
                        ?? requestedPriorityFee
                else {
                    return .unsafeUserFee(resolved)
                }
                priorityFee = controlledPriority
            } else {
                if maxFeeSource.isUserControlled,
                    let controlledMaxFee =
                        resolved.preparedFee?.maxFeePerGas
                        ?? requestedMaxFee,
                    controlledMaxFee <= baseFee
                {
                    return .unsafeUserFee(resolved)
                }
                guard
                    let recommendedPriority =
                        estimate.info?.recommendedPriorityFee
                else {
                    return .unavailable(.gasPriceUnavailable)
                }
                priorityFee = recommendedPriority
            }

            let maxFee: BigUInt
            if maxFeeSource.isUserControlled {
                guard
                    let controlledMaxFee =
                        resolved.preparedFee?.maxFeePerGas
                        ?? requestedMaxFee
                else {
                    return .unsafeUserFee(resolved)
                }
                maxFee = controlledMaxFee
            } else {
                guard
                    let recommended =
                        PreparedTransactionFee
                        .recommendedEIP1559(
                            baseFeePerGas: baseFee,
                            maxPriorityFeePerGas: priorityFee
                        )
                else {
                    if prioritySource.isUserControlled {
                        return .unsafeUserFee(resolved)
                    } else {
                        return .unavailable(.invalidTransaction)
                    }
                }
                maxFee = recommended.feeCapPerGas
            }
            let fee = PreparedTransactionFee.eip1559(
                maxPriorityFeePerGas: priorityFee,
                maxFeePerGas: maxFee
            )
            guard
                fee.hasSufficientEffectivePriorityFee(
                    baseFeePerGas: baseFee
                )
            else {
                if prioritySource.isUserControlled
                    || maxFeeSource.isUserControlled
                {
                    return .unsafeUserFee(resolved)
                } else {
                    return .unavailable(.invalidTransaction)
                }
            }
            guard
                apply(
                    fee,
                    source: .automatic,
                    preservingExistingSources: true
                )
            else {
                if prioritySource.isUserControlled
                    || maxFeeSource.isUserControlled
                {
                    return .unsafeUserFee(resolved)
                } else {
                    return .unavailable(.invalidTransaction)
                }
            }
        }

        if estimate.support == .unknown,
            let basis = resolved.feeBasisBaseFeePerGas,
            let resolvedFee = resolved.preparedFee,
            !resolvedFee.hasSufficientEffectivePriorityFee(
                baseFeePerGas: basis
            )
        {
            if resolved.feeProvenance.containsUserControlledValue(
                for: resolvedFee
            ) {
                return .unsafeUserFee(resolved)
            } else {
                return .unavailable(.gasPriceUnavailable)
            }
        }

        return .prepared(resolved)
    }

    private func getNonce(network: EthereumNetwork, from: String, until deadline: ContinuousClock.Instant) async throws -> BigUInt {
        do {
            let encoded = try await lookup(until: deadline) { try await rpc.fetchNonce(endpoint: network.rpcEndpoint, for: from) }
            guard let nonce = Transaction.parseNonce(encoded) else {
                throw TransactionPreparationFailure.nonceUnavailable
            }
            return nonce
        } catch {
            try Task.checkCancellation()
            throw TransactionPreparationFailure.nonceUnavailable
        }
    }
}

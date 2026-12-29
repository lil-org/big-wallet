import WalletDomain

struct EthereumFeePolicy {
    struct Preparation {
        let update: TransactionFeeUpdate?
        let requiresEditing: Bool
    }

    private let network: EthereumNetwork
    private let estimate: GasEstimate

    init?(network: EthereumNetwork, estimate: GasEstimate) {
        guard estimate.lookupWasTimely, estimate.matchesChain(of: network) else { return nil }
        self.network = network
        self.estimate = estimate
    }

    private var baseFee: BigUInt? { estimate.baseFeeForPricing }

    func prepare(_ transaction: TransactionDraft) throws(TransactionPreparationFailure) -> Preparation {
        guard transaction.feeIntent.isStructurallyValid else { throw .invalidTransaction }
        let candidate: TransactionFeeUpdate
        do throws(TransactionPreparationFailure) {
            candidate = try preparationFee(for: transaction)
        } catch .unsafeFees {
            return Preparation(update: nil, requiresEditing: true)
        }

        let changed = candidate.preparedFee != transaction.preparedFee || candidate.provenance != transaction.feeProvenance
        let update = changed ? candidate : nil
        if estimate.support == .unknown, let basis = baseFee ?? transaction.feeBasisBaseFeePerGas,
           !candidate.preparedFee.hasSufficientEffectivePriorityFee(baseFeePerGas: basis) {
            guard candidate.provenance.containsUserControlledValue(for: candidate.preparedFee) else {
                throw .gasPriceUnavailable
            }
            return Preparation(update: update, requiresEditing: true)
        }
        return Preparation(update: update, requiresEditing: false)
    }

    func preflight(_ transaction: TransactionDraft, observedAt: ContinuousClock.Instant) -> TransactionFeePreflightResult {
        guard let fee = transaction.preparedFee, fee.isStructurallyValid,
              !transaction.requiresGasReestimation, let gasLimit = transaction.gasLimitValue, !gasLimit.isZero else {
            return .unavailable(estimate)
        }
        guard fee.maximumNetworkFee(gasLimit: gasLimit) != nil else {
            return transaction.feeProvenance.containsUserControlledValue(for: fee)
                ? .userControlledUnsafe(estimate) : .unavailable(estimate)
        }
        guard estimate.hasFeeObservation(for: transaction, on: network) else { return .unavailable(estimate) }
        if estimate.support == .legacy { return .safe(estimate, observedAt: observedAt) }
        guard let baseFee else { return .unavailable(estimate) }
        if fee.hasSufficientEffectivePriorityFee(baseFeePerGas: baseFee) {
            return .safe(estimate, observedAt: observedAt)
        }
        guard estimate.support == .eip1559 else { return .userControlledUnsafe(estimate) }

        let update: TransactionFeeUpdate
        do throws(TransactionPreparationFailure) {
            update = try reprice(fee, for: transaction, baseFee: baseFee)
        } catch .unsafeFees {
            return .userControlledUnsafe(estimate)
        } catch .invalidTransaction where !fee.isEIP1559 && transaction.feeProvenance.containsUserControlledValue {
            return .userControlledUnsafe(estimate)
        } catch {
            return .unavailable(estimate)
        }
        guard update.preparedFee.maximumNetworkFee(gasLimit: gasLimit) != nil else { return .unavailable(estimate) }
        return .walletManagedUpdated(update, estimate)
    }

    private func reprice(_ fee: PreparedTransactionFee, for transaction: TransactionDraft, baseFee: BigUInt)
        throws(TransactionPreparationFailure) -> TransactionFeeUpdate
    {
        let source = transaction.feeSource
        switch fee {
        case .legacy:
            guard source.isWalletManaged else { throw .unsafeFees }
            let price = try legacyGasPrice(for: transaction, baseFee: baseFee)
            return TransactionFeeUpdate(preparedFee: .legacy(gasPrice: price), provenance: .init(gasPrice: source))
        case .eip1559:
            let prioritySource = transaction.feeProvenance.maxPriorityFeePerGas ?? source
            let capSource = transaction.feeProvenance.maxFeePerGas ?? source
            let updated = try dynamicFee(for: transaction, baseFee: baseFee, prioritySource: prioritySource, capSource: capSource)
            return TransactionFeeUpdate(preparedFee: updated,
                provenance: .init(maxPriorityFeePerGas: prioritySource, maxFeePerGas: capSource))
        }
    }

    private func preparationFee(for transaction: TransactionDraft) throws(TransactionPreparationFailure) -> TransactionFeeUpdate {
        if transaction.feeSource == .slider, let fee = transaction.preparedFee {
            let refreshed: PreparedTransactionFee
            switch fee {
            case .legacy:
                if estimate.support == .legacy {
                    refreshed = fee
                } else {
                    guard estimate.support == .eip1559, let baseFee else { throw .invalidTransaction }
                    refreshed = .legacy(gasPrice: try legacyGasPrice(for: transaction, baseFee: baseFee))
                }
            case .eip1559:
                guard let baseFee else { throw .invalidTransaction }
                refreshed = try dynamicFee(for: transaction, baseFee: baseFee, prioritySource: .slider, capSource: .slider)
            }
            return try replacement(refreshed, for: transaction, source: .slider)
        }

        switch transaction.feeIntent {
        case .automatic:
            return try automaticFee(for: transaction)
        case .legacy(let requested):
            let source = transaction.feeProvenance.gasPrice ?? (requested == nil ? .automatic : .dapp)
            let fee = try explicitLegacyFee(for: transaction, requested: requested, source: source)
            return try replacement(fee, for: transaction, source: source, preservingSources: true)
        case .eip1559(let requestedPriority, let requestedCap):
            let prioritySource = transaction.feeProvenance.maxPriorityFeePerGas ?? (requestedPriority == nil ? .automatic : .dapp)
            let capSource = transaction.feeProvenance.maxFeePerGas ?? (requestedCap == nil ? .automatic : .dapp)
            let fee: PreparedTransactionFee
            if estimate.support == .eip1559, let baseFee {
                fee = try dynamicFee(for: transaction, baseFee: baseFee, prioritySource: prioritySource, capSource: capSource)
            } else {
                guard estimate.support == .unknown, prioritySource.isUserControlled, capSource.isUserControlled,
                      let priority = transaction.maxPriorityFeePerGasValue, let cap = transaction.maxFeePerGasValue else {
                    throw .gasPriceUnavailable
                }
                fee = .eip1559(maxPriorityFeePerGas: priority, maxFeePerGas: cap)
                guard fee.isStructurallyValid else { throw .gasPriceUnavailable }
            }
            return try replacement(fee, for: transaction, source: .automatic, preservingSources: true)
        }
    }

    private func automaticFee(for transaction: TransactionDraft) throws(TransactionPreparationFailure) -> TransactionFeeUpdate {
        let provenance = transaction.feeProvenance
        let existing = transaction.preparedFee
        switch estimate.support {
        case .eip1559:
            guard let baseFee else { throw .gasPriceUnavailable }
            if let existing, existing.gasPrice != nil, provenance.gasPrice?.isUserControlled == true {
                guard existing.hasSufficientEffectivePriorityFee(baseFeePerGas: baseFee) else { throw .unsafeFees }
                return TransactionFeeUpdate(preparedFee: existing, provenance: provenance)
            }
            do throws(TransactionPreparationFailure) {
                let fee = try dynamicFee(for: transaction, baseFee: baseFee,
                                         prioritySource: provenance.maxPriorityFeePerGas ?? .automatic,
                                         capSource: provenance.maxFeePerGas ?? .automatic)
                return try replacement(fee, for: transaction, source: .automatic, preservingSources: true)
            } catch .invalidTransaction {
                throw .gasPriceUnavailable
            }
        case .legacy:
            if let existing, let price = existing.gasPrice, provenance.gasPrice?.isUserControlled == true {
                guard TransactionDraft.isValidGasPrice(price, on: network) else { throw .unsafeFees }
                return TransactionFeeUpdate(preparedFee: existing, provenance: provenance)
            }
            guard let price = estimate.gasPrice, TransactionDraft.isValidUInt256(price) else { throw .gasPriceUnavailable }
            return try replacement(.legacy(gasPrice: price), for: transaction, source: .automatic)
        case .unknown:
            guard let existing, existing.isStructurallyValid, provenance.containsUserControlledValue(for: existing),
                  existing.gasPrice.map({ TransactionDraft.isValidGasPrice($0, on: network) }) != false else {
                throw .gasPriceUnavailable
            }
            return TransactionFeeUpdate(preparedFee: existing, provenance: provenance)
        }
    }

    private func explicitLegacyFee(for transaction: TransactionDraft, requested: BigUInt?, source: TransactionFeeSource)
        throws(TransactionPreparationFailure) -> PreparedTransactionFee
    {
        let price: BigUInt
        if source.isUserControlled {
            guard let supplied = transaction.preparedFee?.gasPrice ?? requested else { throw .gasPriceUnavailable }
            price = supplied
        } else if estimate.support == .eip1559, let baseFee {
            let suggested = try legacyGasPrice(for: transaction, baseFee: baseFee)
            let minimum = baseFee + PreparedTransactionFee.minimumPriorityFeePerGas
            guard TransactionDraft.isValidUInt256(minimum) else { throw .invalidTransaction }
            price = max(suggested, minimum)
        } else {
            guard let suggested = estimate.gasPrice else { throw .gasPriceUnavailable }
            price = suggested
        }
        if estimate.support == .eip1559 {
            guard let baseFee else { throw .gasPriceUnavailable }
            guard price >= baseFee else { throw .unsafeFees }
        }
        guard TransactionDraft.isValidGasPrice(price, on: network) else {
            throw source.isUserControlled ? .unsafeFees : .gasPriceUnavailable
        }
        return .legacy(gasPrice: price)
    }

    private func legacyGasPrice(for transaction: TransactionDraft, baseFee: BigUInt)
        throws(TransactionPreparationFailure) -> BigUInt
    {
        if transaction.feeSource == .slider, let price = transaction.preparedFee?.gasPrice {
            let priority: BigUInt
            if let previous = transaction.feeBasisBaseFeePerGas, price > previous {
                priority = price - previous
            } else {
                guard let recommended = estimate.info?.recommendedPriorityFee else { throw .gasPriceUnavailable }
                priority = recommended
            }
            let refreshed = baseFee + priority
            guard TransactionDraft.isValidUInt256(refreshed) else { throw .invalidTransaction }
            return refreshed
        }
        guard let priority = estimate.info?.recommendedPriorityFee else { throw .gasPriceUnavailable }
        guard let price = GasFeeMath.suggestedLegacyGasPrice(baseFeePerGas: baseFee, priorityFeePerGas: priority) else {
            throw .invalidTransaction
        }
        return price
    }

    private func dynamicFee(for transaction: TransactionDraft, baseFee: BigUInt,
                            prioritySource: TransactionFeeSource, capSource: TransactionFeeSource)
        throws(TransactionPreparationFailure) -> PreparedTransactionFee
    {
        let priority: BigUInt
        if prioritySource.isUserControlled || prioritySource == .slider {
            guard let existing = transaction.maxPriorityFeePerGasValue else { throw .unsafeFees }
            priority = existing
        } else {
            if capSource.isUserControlled, let cap = transaction.maxFeePerGasValue, cap <= baseFee {
                throw .unsafeFees
            }
            guard let recommended = estimate.info?.recommendedPriorityFee else { throw .gasPriceUnavailable }
            priority = recommended
        }

        if !capSource.isUserControlled {
            guard let suggested = PreparedTransactionFee.recommendedEIP1559(
                baseFeePerGas: baseFee, maxPriorityFeePerGas: priority
            ) else {
                throw prioritySource.isUserControlled ? .unsafeFees : .invalidTransaction
            }
            return suggested
        }
        guard let cap = transaction.maxFeePerGasValue else { throw .unsafeFees }
        let fee = PreparedTransactionFee.eip1559(maxPriorityFeePerGas: priority, maxFeePerGas: cap)
        guard fee.hasSufficientEffectivePriorityFee(baseFeePerGas: baseFee) else { throw .unsafeFees }
        return fee
    }

    private func replacement(_ fee: PreparedTransactionFee, for transaction: TransactionDraft,
                             source: TransactionFeeSource, preservingSources: Bool = false)
        throws(TransactionPreparationFailure) -> TransactionFeeUpdate
    {
        guard fee.isStructurallyValid else { throw .invalidTransaction }
        var provenance = transaction.feeProvenance
        if preservingSources {
            provenance.fillMissingSources(for: fee, with: source)
        } else if fee != transaction.preparedFee || transaction.feeSource != source {
            provenance = TransactionFeeProvenance(source: source, for: fee)
        }
        return TransactionFeeUpdate(preparedFee: fee, provenance: provenance)
    }
}

import Foundation
import WalletDomain

public struct SignedBroadcastClient: SignedTransactionBroadcasting {
    private let ethereum: EthereumBroadcastClient
    private let solana: SolanaRPCClient

    public nonisolated init(ethereum: EthereumBroadcastClient, solana: SolanaRPCClient) {
        self.ethereum = ethereum
        self.solana = solana
    }

    public func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
        switch request {
        case .ethereum(let signedTransaction, let expectedHash, let network):
            do {
                let hash = try await ethereum.sendSignedTransaction(signedTransaction, network: network.network)
                guard hash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                    return .submissionUnknown(.ethereum(.transport))
                }
                return .accepted(expectedHash)
            } catch {
                let failure = error as? EthereumSendFailure ?? .transport
                switch failure {
                case .rpc(.notSubmitted):
                    return .notSubmitted(.ethereum(failure))
                case .rpc(.unknown), .transport:
                    return .submissionUnknown(.ethereum(failure))
                case .rpc(.serverError(-32_000, let message, _))
                    where message.range(of: "already known", options: .caseInsensitive) != nil
                        || message.range(of: "AlreadyKnown", options: .caseInsensitive) != nil
                        || message.caseInsensitiveCompare("Known transaction") == .orderedSame
                        || message.caseInsensitiveCompare("known transaction: 0x\(expectedHash.cleanHex)") == .orderedSame
                        || message.caseInsensitiveCompare("known transaction: \(expectedHash.cleanHex)") == .orderedSame:
                    return .submissionUnknown(.ethereum(failure))
                case .rpc(.serverError(1000, _, _)),
                     .rpc(.serverError(-32_603, "already known", _)),
                     .rpc(.serverError(-32_003, "transaction already imported", _)),
                     .rpc(.serverError(-32_010, "AlreadyKnown", _)),
                     .rpc(.serverError(-32_010, "Transaction with the same hash was already imported.", _)):
                    return .submissionUnknown(.ethereum(failure))
                case .rpc(.serverError):
                    return .rejected(.ethereum(failure))
                }
            }
        case .solana(let signedTransaction, let expectedSignature, _, let endpoint, let options):
            do {
                let signature = try await solana.sendSignedTransaction(signedTransaction, endpoint: endpoint, sendOptions: options)
                guard signature == expectedSignature else { return .submissionUnknown(.solana(.unknown)) }
                return .accepted(expectedSignature)
            } catch {
                let failure = error as? Solana.SendTransactionError ?? .unknown
                switch failure {
                case .notSubmitted:
                    return .notSubmitted(.solana(failure))
                case .unknown:
                    return .submissionUnknown(.solana(failure))
                case .confirmationFailed(let signature, _, _), .confirmationTimedOut(let signature):
                    guard signature == expectedSignature else { return .submissionUnknown(.solana(.unknown)) }
                    return .confirmationFailed(transactionID: signature, failure: .solana(failure))
                case .rpcError(let message, let code) where code == -32_002 &&
                    message.range(of: "already", options: .caseInsensitive) != nil &&
                    message.range(of: "processed", options: .caseInsensitive) != nil:
                    return .submissionUnknown(.solana(failure))
                case .invalidMessage, .invalidSendOptions, .blockhashNotFound,
                     .unsupportedMultiSignature, .rpcError, .rpcUnavailable:
                    return .rejected(.solana(failure))
                }
            }
        }
    }
}

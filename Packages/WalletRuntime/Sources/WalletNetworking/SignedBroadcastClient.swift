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
                case .rpc(.serverError(let code, let message, _))
                    where Self.isDefinitiveEthereumRejection(code: code, message: message):
                    return .rejected(.ethereum(failure))
                case .rpc(.serverError), .rpc(.unknown), .transport:
                    return .submissionUnknown(.ethereum(failure))
                }
            }
        case .solana(let signedTransaction, let expectedSignature, _, let endpoint, let options, let onConfirmationStart):
            do {
                let signature = try await solana.sendSignedTransaction(signedTransaction, expectedSignature: expectedSignature,
                    endpoint: endpoint, sendOptions: options, onConfirmationStart: onConfirmationStart)
                guard signature == expectedSignature else { return .submissionUnknown(.solana(.unknown)) }
                return .accepted(expectedSignature)
            } catch {
                let failure = error as? Solana.SendTransactionError ?? .unknown
                switch failure {
                case .notSubmitted:
                    return .notSubmitted(.solana(failure))
                case .unknown, .alreadyProcessed:
                    return .submissionUnknown(.solana(failure))
                case .confirmationFailed(let signature, _, _), .confirmationTimedOut(let signature):
                    guard signature == expectedSignature else { return .submissionUnknown(.solana(.unknown)) }
                    return .confirmationFailed(transactionID: signature, failure: .solana(failure))
                case .rpcError(let message, let code) where code == -32_002 &&
                    message.range(of: "already", options: .caseInsensitive) != nil &&
                    message.range(of: "processed", options: .caseInsensitive) != nil:
                    return .submissionUnknown(.solana(failure))
                case .rpcError(_, let code) where Self.isDefinitiveSolanaRejection(code: code):
                    return .rejected(.solana(failure))
                case .rpcError:
                    return .submissionUnknown(.solana(failure))
                case .authorizationRejected, .invalidMessage, .invalidSendOptions, .blockhashNotFound,
                     .unsupportedMultiSignature, .rpcUnavailable:
                    return .rejected(.solana(failure))
                }
            }
        }
    }

    private static func isDefinitiveSolanaRejection(code: Int?) -> Bool {
        guard let code else { return false }
        switch code {
        case -32_700, -32_600, -32_601, -32_602, -32_002, -32_003, -32_016:
            return true
        default:
            return false
        }
    }

    private static func isDefinitiveEthereumRejection(code: Int, message: String) -> Bool {
        switch code {
        case -32_700, -32_600, -32_601, -32_602:
            return true
        default:
            switch message.lowercased() {
            case "invalid sender", "invalid signature", "intrinsic gas too low",
                 "insufficient funds", "insufficient funds for transfer", "insufficient funds for gas * price + value",
                 "replacement transaction underpriced", "unknown transaction type", "transaction rejected":
                return true
            default:
                return false
            }
        }
    }
}

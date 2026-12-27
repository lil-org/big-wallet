import Foundation
import WalletDomain

package struct EthereumAddressRecovery: Sendable {
    package let request: SafariRequest
    private let profileIdentifier: UUID?
    private let privateBrowsing: Bool
    private let replayOnly: Bool
    private let window: ExtensionBridge.Ingress.ApprovalWindow
    private let clock: @Sendable () -> Date

    package init?(wire: WireProtocol.ValidatedObject, context: NativeRequestContext, receivedAt: ExtensionBridge.ReceiptTime) {
        guard case .site(_, let document) = context.source, document.isValid,
              let request = SafariRequest(wire: wire), request.workflowVersion == ExtensionBridge.workflowVersion,
              case .ethereum(let body) = request.body, body.method == .ecRecover, context.authorizes(request),
              let window = ExtensionBridge.Ingress.ApprovalWindow(raw: wire.json["approvalWindow"], request: request, receivedAt: receivedAt)
        else { return nil }
        self.request = request
        profileIdentifier = context.profileIdentifier
        privateBrowsing = context.privateBrowsing
        replayOnly = wire.json["replayOnly"] as? Bool ?? false
        self.window = window
        clock = receivedAt.clock
    }

    private var refusal: ProviderResponseError? {
        let now = clock()
        if replayOnly || window.cutoff(at: now) <= now { return .userRejected }
        switch ExtensionBridge.admissionDeadlineDisposition(request.admissionDeadline, now: now) {
        case .admissible: return nil
        case .expired: return .userRejected
        case .invalid: return .internalError
        }
    }

    @concurrent
    package func resolve(using bridge: any NativeMessageBridge) async -> (ResponseToExtension, RequestAuthoritySnapshot?)? {
        if privateBrowsing { return (.init(for: request, error: .privateBrowsingUnsupported), nil) }
        if let refusal { return (.init(for: request, error: refusal), nil) }
        guard !Task.isCancelled,
              case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: request.configurationKey,
                profileIdentifier: profileIdentifier, includeNonceEpoch: false),
              !Task.isCancelled else { return nil }
        if let refusal { return (.init(for: request, error: refusal), nil) }
        guard request.authority?.context == current.version.context else {
            return (.init(for: request, error: .init(messageKey: .providerNotReady, code: 4100)), current)
        }
        guard case .ethereum(let body) = request.body else { return nil }
        let result: ImmediateResolution
        if let (signature, message) = body.signatureAndMessage,
           let address = EthereumSigner.recover(signature: signature, message: message) {
            result = .ethereumRecoveredAddress(address)
        } else {
            result = .failure(.init(messageKey: .failedToVerify))
        }
        guard !Task.isCancelled, let response = result.response(for: request) else { return nil }
        if let refusal { return (.init(for: request, error: refusal), nil) }
        return (response, current)
    }
}

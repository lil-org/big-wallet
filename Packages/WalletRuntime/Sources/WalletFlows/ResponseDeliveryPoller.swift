import WalletAuthority
import WalletDomain
import Foundation

public struct ResponseDeliveryPoller: Sendable {
    public typealias Reconcile = @Sendable (RequestHandle, String) async -> NativeApprovalReconciliationResult

    private let bridge: ExtensionBridge
    private let reconcile: Reconcile?

    public init(bridge: ExtensionBridge, reconcile: Reconcile? = nil) {
        self.bridge = bridge
        self.reconcile = reconcile
    }

    public func poll(
        handle: RequestHandle,
        configurationKey: String,
        maintenance: ResponseMaintenance,
        document: NativeRequestContext.DocumentIdentity
    ) async -> ExtensionBridge.ResponseReadResult {
        guard !Task.isCancelled else { return .unavailable }
        var mode = maintenance
        if maintenance == .interactive, let reconcile {
            let access = NativeRequestContext.ResponseAccess.document(document)
            let ownership = await bridge.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: access)
            guard !Task.isCancelled else { return .unavailable }
            if ownership == .authorized {
                let result = await reconcile(handle, configurationKey)
                guard !Task.isCancelled else { return .unavailable }
                if case .opened = result { return .pending }
                if case .unavailable = result {
                    let receipt = await bridge.recoverMissingEthereumResponse(handle: handle, configurationKey: configurationKey, access: access)
                    guard !Task.isCancelled else { return .unavailable }
                    switch receipt {
                    case .response, .journalReceipt: return receipt
                    case .expired: return .missing
                    default: return .unavailable
                    }
                }
            }
            mode = .none
        }
        let reply = await bridge.pollResponse(handle: handle, configurationKey: configurationKey,
                                              maintenance: mode, document: document)
        return Task.isCancelled ? .unavailable : reply
    }
}

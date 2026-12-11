import WalletAuthority
import WalletDomain
import Foundation

public struct ResponseDeliveryPoller: Sendable {
    private let authorize: @Sendable (
        RequestHandle, String, NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseAccessResult
    private let responseStatus: @Sendable (
        RequestHandle, String, NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseStatusResult
    private let maintain: @Sendable (
        RequestHandle, String, ResponseMaintenance, NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseStatusResult
    private let prepareDelivery: @Sendable (
        RequestHandle, String, NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseReadResult
    private let recoverMissing: @Sendable (
        RequestHandle, String, NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseReadResult

    public init(
        authorize: @escaping @Sendable (
            RequestHandle, String, NativeRequestContext.ResponseAccess
        ) async -> ExtensionBridge.ResponseAccessResult,
        responseStatus: @escaping @Sendable (
            RequestHandle, String, NativeRequestContext.ResponseAccess
        ) async -> ExtensionBridge.ResponseStatusResult,
        maintain: @escaping @Sendable (
            RequestHandle, String, ResponseMaintenance, NativeRequestContext.ResponseAccess
        ) async -> ExtensionBridge.ResponseStatusResult,
        prepareDelivery: @escaping @Sendable (
            RequestHandle, String, NativeRequestContext.ResponseAccess
        ) async -> ExtensionBridge.ResponseReadResult,
        recoverMissing: @escaping @Sendable (
            RequestHandle, String, NativeRequestContext.ResponseAccess
        ) async -> ExtensionBridge.ResponseReadResult
    ) {
        self.authorize = authorize
        self.responseStatus = responseStatus
        self.maintain = maintain
        self.prepareDelivery = prepareDelivery
        self.recoverMissing = recoverMissing
    }

    public func poll(
        handle: RequestHandle,
        configurationKey: String,
        maintenance: ResponseMaintenance,
        access: NativeRequestContext.ResponseAccess
    ) async -> ExtensionBridge.ResponseReadResult {
        guard !Task.isCancelled else { return .unavailable }
        let status: ExtensionBridge.ResponseStatusResult
        if maintenance == .none {
            status = await responseStatus(handle, configurationKey, access)
        } else {
            switch await authorize(handle, configurationKey, access) {
            case .authorized:
                guard !Task.isCancelled else { return .unavailable }
                status = await maintain(handle, configurationKey, maintenance, access)
            case .missing: status = .missing
            case .unavailable: status = .unavailable
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        let delivery: ExtensionBridge.ResponseReadResult
        switch status {
        case .pending: return .pending
        case .ethereumTransfer: delivery = .pending
        case .missing: delivery = .missing
        case .unavailable: delivery = .unavailable
        case .ready:
            delivery = await prepareDelivery(handle, configurationKey, access)
        }
        guard !Task.isCancelled else { return .unavailable }
        guard case .document = access else { return delivery }
        switch delivery {
        case .missing, .unavailable: break
        case .pending where status == .ethereumTransfer: break
        case .expired: return .missing
        case .pending, .response, .journalReceipt: return delivery
        }
        let recovery = await recoverMissing(handle, configurationKey, access)
        guard !Task.isCancelled else { return .unavailable }
        switch (delivery, recovery) {
        case (_, .expired): return .missing
        case (.unavailable, .pending), (.unavailable, .missing): return .unavailable
        default: return recovery
        }
    }
}

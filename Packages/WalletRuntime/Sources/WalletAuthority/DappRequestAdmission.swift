import WalletDomain
import WalletStorageSupport
import Foundation

public enum DappAdmissionDisposition: Equatable, Sendable {
    case approvalRequired
    case responseReady
    case unavailable
}

@MainActor
public final class DappRequestAdmission {

    private let store: PopupRequestStore
    private let requestProcessor: DappRequestProcessing
    private let reviewCatalog: (() async -> WalletReviewCatalog?)?

    init(
        store: PopupRequestStore,
        requestProcessor: DappRequestProcessing,
        reviewCatalog: (() async -> WalletReviewCatalog?)? = nil
    ) {
        self.store = store
        self.requestProcessor = requestProcessor
        self.reviewCatalog = reviewCatalog
    }

    public func materialize(
        handle: RequestHandle
    ) async -> DappAdmissionDisposition {
        await materializeScoped(handle: handle)
    }

    private func materializeScoped(handle: RequestHandle) async -> DappAdmissionDisposition {
        let snapshot: ExtensionBridge.Snapshot
        switch await store.load(handle: handle) {
        case .found(let found):
            snapshot = found
        case .missing, .unavailable:
            return .unavailable
        }
        switch snapshot.state {
        case .responded:
            return .responseReady
        case .approving:
            return .approvalRequired
        case .queued(_, .unowned):
            break
        case .queued:
            return .approvalRequired
        }
        guard let binding = snapshot.requestBinding else { return .unavailable }
        guard await store.authorityIsCurrent(handle: handle) else { return .unavailable }
        let preparation: DappRequestPreparation
        let prepared = await requestProcessor.prepare(binding, loadingCatalog: {
            guard !binding.request.usesAccountSelectionContext else { return nil }
            return await reviewCatalog?()
        })
        guard !Task.isCancelled else { return .unavailable }
        switch prepared {
        case .catalogUnavailable:
            return await currentAdmissionDisposition(
                handle: handle,
                queued: .approvalRequired
            )
        case .prepared(let result, _):
            preparation = result
        }
        switch preparation {
        case .needsCatalog, .approval:
            return await currentAdmissionDisposition(
                handle: handle,
                queued: .approvalRequired
            )
        case .unavailable:
            return await currentAdmissionDisposition(
                handle: handle,
                queued: .unavailable
            )
        case .immediate(let response):
            switch await store.completeImmediate(handle: handle, expectedBinding: binding, resolution: response) {
            case .persisted:
                return .responseReady
            case .ownershipLost:
                return await currentAdmissionDisposition(
                    handle: handle,
                    queued: .unavailable
                )
            case .retryablePersistenceFailure:
                return .unavailable
            }
        }
    }

    private func currentAdmissionDisposition(
        handle: RequestHandle,
        queued: DappAdmissionDisposition
    ) async -> DappAdmissionDisposition {
        switch await store.load(handle: handle) {
        case .found(let snapshot):
            switch snapshot.state {
            case .queued(_, .unowned):
                return queued
            case .queued:
                return .approvalRequired
            case .approving:
                return .approvalRequired
            case .responded:
                return .responseReady
            }
        case .missing, .unavailable:
            return .unavailable
        }
    }

}

import Foundation
import WalletDomain
import WalletAuthority

public struct NativeMessageDispatcher: Sendable {
    private typealias Replies = WireProtocol.Replies

    public enum ApprovalPolicy: Equatable, Sendable {
        case native, popup
    }

    public struct ApprovalReference: Sendable {
        public let handle: RequestHandle
        public let configurationKey: String
        public let expectedNonce: NativeDeliveryNonce
        public let isToolbarAction: Bool

        public init(handle: RequestHandle, configurationKey: String, expectedNonce: NativeDeliveryNonce, isToolbarAction: Bool = false) {
            self.handle = handle
            self.configurationKey = configurationKey
            self.expectedNonce = expectedNonce
            self.isToolbarAction = isToolbarAction
        }

        public init(_ observation: ExtensionBridge.DeliveryObservation, isToolbarAction: Bool = false) {
            self.init(handle: observation.handle, configurationKey: observation.configurationKey,
                expectedNonce: observation.nativeDeliveryNonce, isToolbarAction: isToolbarAction)
        }
    }

    public enum ReconciliationIntent: Sendable {
        case admission, focus
    }

    public enum Error: LocalizedError, Equatable {
        case invalidMessage, unsupportedOperation, bridgeUnavailable

        public var errorDescription: String? {
            switch self {
            case .invalidMessage: "Invalid extension message"
            case .unsupportedOperation: "Unsupported extension operation"
            case .bridgeUnavailable: "Big Wallet extension bridge is unavailable"
            }
        }
    }

    public struct Dependencies: Sendable {
        public let bridge: any NativeMessageBridge
        public let materialize: @Sendable (RequestHandle) async -> DappAdmissionDisposition
        public let reconcile: @Sendable (
            ApprovalReference, ReconciliationIntent
            ) async -> NativeApprovalReconciliationResult
        public let hasAbsentExecutionOwner: @Sendable ([NativeDeliveryOwner]) async -> Bool
        public let pollResponse: @Sendable (
            RequestHandle, String, ResponseMaintenance, NativeRequestContext.DocumentIdentity
        ) async -> ExtensionBridge.ResponseReadResult
        public let rpc: any PublicRPCForwarding
        public let popup: @Sendable (InternalSafariRequest, UUID?) async -> PopupResponse
        public let privatePopup: @Sendable (InternalSafariRequest) async -> PopupResponse
        public let openApp: @Sendable () async -> Bool
        public let invalidateNetworkCache: @Sendable () -> Void

        public init(
            bridge: any NativeMessageBridge,
            materialize: @escaping @Sendable (RequestHandle) async -> DappAdmissionDisposition,
            reconcile: @escaping @Sendable ( ApprovalReference, ReconciliationIntent ) async -> NativeApprovalReconciliationResult,
            hasAbsentExecutionOwner: @escaping @Sendable ([NativeDeliveryOwner]) async -> Bool = { _ in false },
            pollResponse: @escaping @Sendable (RequestHandle, String, ResponseMaintenance, NativeRequestContext.DocumentIdentity) async -> ExtensionBridge.ResponseReadResult,
            rpc: any PublicRPCForwarding,
            popup: @escaping @Sendable (InternalSafariRequest, UUID?) async -> PopupResponse,
            privatePopup: @escaping @Sendable (InternalSafariRequest) async -> PopupResponse,
            openApp: @escaping @Sendable () async -> Bool,
            invalidateNetworkCache: @escaping @Sendable () -> Void
        ) {
            self.bridge = bridge
            self.materialize = materialize
            self.reconcile = reconcile
            self.hasAbsentExecutionOwner = hasAbsentExecutionOwner
            self.pollResponse = pollResponse
            self.rpc = rpc
            self.popup = popup
            self.privatePopup = privatePopup
            self.openApp = openApp
            self.invalidateNetworkCache = invalidateNetworkCache
        }
    }

    private let policy: ApprovalPolicy
    private let dependencies: Dependencies
    private let messages: AuthorityMessages

    public init(policy: ApprovalPolicy, dependencies: Dependencies, messages: AuthorityMessages) {
        self.policy = policy
        self.dependencies = dependencies
        self.messages = messages
    }

    private var internalError: ProviderResponseError { .init(message: messages[.somethingWentWrong], code: ProviderResponseError.internalErrorCode) }
    private var userRejected: ProviderResponseError { .init(message: messages[.canceled], code: ProviderResponseError.userRejectedCode) }
    private var privateBrowsingUnsupported: ProviderResponseError { .init(message: messages[.privateBrowsingUnsupported], code: 4200) }

    public func dispatch(_ admission: NativeIngressGate.Admission) async throws -> WireProtocol.ValidatedObject {
        switch admission.request {
        case .command(let request):
            let reply = try await handleInternal(
                request: request,
                context: admission.context,
                rpcAdmissionDecision: { admission.rpcAdmissionDecided() }
            )
            guard reply.contract == request.replyContract else { throw Error.invalidMessage }
            return reply
        case .dapp(let ingress):
            return try await handleDapp(ingress: ingress, context: admission.context)
        case .addressRecovery(let recovery):
            guard let (response, authority) = await recovery.resolve(using: dependencies.bridge) else { throw Error.bridgeUnavailable }
            let terminal = try boundedDappResponse(response, for: recovery.request)
            guard let authority else { return terminal }
            return try Self.delivery(terminal, authority: authority, id: recovery.request.id)
        }
    }

    private func handleInternal(
        request: InternalSafariRequest,
        context: NativeRequestContext,
        rpcAdmissionDecision: @escaping @Sendable () -> Void
    ) async throws -> WireProtocol.ValidatedObject {
        switch request.command {
        case .openApp:
            guard policy == .native else { throw Error.unsupportedOperation }
            guard await dependencies.openApp() else { throw Error.bridgeUnavailable }
            return try Replies.NativeOpenReply.opened(true).encode(id: request.id)
        case .page(let command):
            guard !context.privateBrowsing else { throw Error.unsupportedOperation }
            return try await handle(command, request: request, context: context, rpcAdmissionDecision: rpcAdmissionDecision)
        case .worker(let command):
            guard !context.privateBrowsing else { throw Error.unsupportedOperation }
            return try await handle(command, request: request, context: context)
        case .popup:
            guard policy == .popup else { throw Error.unsupportedOperation }
            let response = context.privateBrowsing
                ? await dependencies.privatePopup(request)
                : await dependencies.popup(request, context.profileIdentifier)
            return try PopupResponseEncoder.encode(response, for: request, messages: messages)
        }
    }

    private func handle(
        _ command: InternalSafariRequest.WorkerCommand,
        request: InternalSafariRequest,
        context: NativeRequestContext
    ) async throws -> WireProtocol.ValidatedObject {
        let profileIdentifier = context.profileIdentifier
        switch command {
        case .getRecoveryRequests, .maintainProfile:
            let maintaining: Bool
            if case .maintainProfile = command { maintaining = true } else { maintaining = false }
            var result = await dependencies.bridge.listRecoveryRequests(profileIdentifier: profileIdentifier, maintaining: maintaining)
            if maintaining, policy == .native {
                let owners: [NativeDeliveryOwner]
                switch result {
                case .available(let requests, _), .partial(let requests, _):
                    owners = requests.compactMap { request in
                        guard request.phase == .approving, request.handle.profileIdentifier == profileIdentifier else { return nil }
                        return request.nativeDeliveryReceipt?.owner
                    }
                case .unavailable: return try Replies.NativeRecoveryReply.unavailable.encode(id: request.id)
                }
                if !owners.isEmpty {
                    let ownerExited = await dependencies.hasAbsentExecutionOwner(owners)
                    guard !Task.isCancelled else { return try Replies.NativeRecoveryReply.unavailable.encode(id: request.id) }
                    if ownerExited {
                        // Only locked recovery can retire a claim after rechecking its operation lock.
                        result = await dependencies.bridge.listRecoveryRequests(profileIdentifier: profileIdentifier, maintaining: false)
                    }
                }
            }
            return try Self.recoveryReply(result, id: request.id)
        case .takeConfigurationNotifications(let includeRetries, let cycleToken):
            guard let batch = await dependencies.bridge.takeConfigurationNotifications(
                profileIdentifier: profileIdentifier,
                includeRetries: includeRetries,
                cycleToken: cycleToken
            ) else {
                return try Replies.NativeConfigurationNotificationsReply.unavailable.encode(id: request.id)
            }
            return try Replies.NativeConfigurationNotificationsReply.notifications(
                batch.map { .init(configurationKey: $0.configurationKey, token: $0.token) }
            ).encode(id: request.id)
        case .acknowledgeConfigurationNotifications(let tokens):
            let result = await dependencies.bridge.acknowledgeConfigurationNotifications(tokens, profileIdentifier: profileIdentifier)
            return try Self.acknowledgement(result, id: request.id)
        case .applyCompletedResponses(let items):
            guard policy == .popup else { throw Error.unsupportedOperation }
            guard let results = await dependencies.bridge.applyCompletedResponses(items, profileIdentifier: profileIdentifier),
                  results.count == items.count else { throw Error.bridgeUnavailable }
            if results.contains(.appliedWithNetworkChange) { dependencies.invalidateNetworkCache() }
            let reply = Replies.CompletionBatchReply.results(zip(items, results).map { item, result in
                let status: Replies.CompletionBatchReply.Status = switch result {
                case .applied, .appliedWithNetworkChange: .applied
                case .missing: .missing
                case .pending: .pending
                case .unavailable: .unavailable
                }
                return .init(requestToken: item.token.value, status: status)
            })
            return try reply.encode(id: request.id)
        case .confirmResponse(let identity):
            let handle = RequestHandle(id: request.id, token: identity.token, profileIdentifier: profileIdentifier)
            let status = await dependencies.bridge.confirmResponseStatus(
                handle: handle, configurationKey: identity.configurationKey, access: context.responseAccess
            )
            if status == .readyWithNetworkChange { dependencies.invalidateNetworkCache() }
            return try Self.status(status, id: request.id)
        case .pollResponse(let identity):
            guard case .site(_, let document) = context.source else { throw Error.invalidMessage }
            let handle = RequestHandle(
                id: request.id, token: identity.response.token, profileIdentifier: profileIdentifier
            )
            let result = await dependencies.pollResponse(
                handle, identity.response.configurationKey, identity.maintenance, document
            )
            let reply: Replies.NativeResponsePollReply
            switch result {
            case .response(let delivery):
                if delivery.addsEthereumChain { dependencies.invalidateNetworkCache() }
                reply = .delivery(response: delivery.response, state: try Self.state(delivery.state))
            case .journalReceipt(let receipt): reply = .journalReceipt(receipt)
            case .pending: reply = .pending
            case .expired, .missing: reply = .missing
            case .unavailable: reply = .unavailable
            }
            return try reply.encode(id: request.id)
        }
    }

    private static func recoveryReply(
        _ result: ExtensionBridge.RecoveryRequestsResult, id: Int
    ) throws -> WireProtocol.ValidatedObject {
        let requests: [RecoveryRequest]
        let deferred: Bool
        let notifications: Bool
        switch result {
        case .available(let items, let hasNotifications), .partial(let items, let hasNotifications):
            requests = items
            if case .partial = result { deferred = true } else { deferred = false }
            notifications = hasNotifications
        case .unavailable: return try Replies.NativeRecoveryReply.unavailable.encode(id: id)
        }
        var origins = Set<String>()
        var manual = [Replies.NativeRecoveryReply.ManualItem]()
        var active = false
        for item in requests {
            if item.phase != .responded {
                active = true
            } else if item.manual {
                manual.append(.init(id: item.handle.id, configurationKey: item.configurationKey,
                                    requestToken: item.handle.token.value))
            } else {
                origins.insert(item.configurationKey)
            }
        }
        return try Replies.NativeRecoveryReply.value(
            active: active, completedOrigins: origins.sorted(), manual: manual,
            hasDeferredRequests: deferred, hasNotifications: notifications
        ).encode(id: id)
    }

    private func handleDapp(
        ingress: ExtensionBridge.Ingress,
        context: NativeRequestContext
    ) async throws -> WireProtocol.ValidatedObject {
        let request = ingress.request
        func failure(_ error: ProviderResponseError) throws -> WireProtocol.ValidatedObject {
            try boundedDappResponse(.init(for: request, error: error), for: request)
        }
        func refusal(
            _ reason: WireProtocol.AdmissionRefusalReason, reply: WireProtocol.ValidatedObject
        ) throws -> WireProtocol.ValidatedObject {
            guard WireProtocol.isBroadcastRequest(provider: request.provider.rawValue, method: request.name) else { return reply }
            return try Self.encode(["admissionRefusal": reason.rawValue, "reply": reply.json], as: .nativeAdmissionRefusal)
        }
        if context.privateBrowsing {
            return try failure(privateBrowsingUnsupported)
        }
        switch await dependencies.bridge.enqueue(
            ingress: ingress,
            profileIdentifier: context.profileIdentifier,
            privateBrowsing: context.privateBrowsing
        ) {
        case .accepted(let handle, let approvalRequired, let authority, let admissionKind, let nativeDeliveryNonce):
            let reference = ApprovalReference(handle: handle, configurationKey: request.configurationKey,
                expectedNonce: nativeDeliveryNonce,
                isToolbarAction: context.source == .worker && request.provider == .unknown && request.name == "switchAccount")
            if !approvalRequired || admissionKind == .coalesced {
                if policy == .native, reference.isToolbarAction, admissionKind != .coalesced {
                    guard await dependencies.reconcile(reference, .admission) == .opened else { throw Error.bridgeUnavailable }
                }
                return try Self.admissionResponse(
                    handle: handle, approvalRequired: approvalRequired,
                    authority: authority, admissionKind: admissionKind
                )
            }
            switch await dependencies.materialize(handle) {
            case .approvalRequired:
                if policy == .native, !reference.isToolbarAction {
                    switch await dependencies.reconcile(
                        reference,
                        .admission
                    ) {
                    case .pending, .opened: break
                    case .responseReady:
                        return try Self.admissionResponse(
                            handle: handle, approvalRequired: false,
                            authority: authority, admissionKind: admissionKind
                        )
                    case .missing, .unavailable: throw Error.bridgeUnavailable
                    }
                }
                return try Self.admissionResponse(
                    handle: handle, approvalRequired: true,
                    authority: authority, admissionKind: admissionKind
                )
            case .responseReady:
                if policy == .native, reference.isToolbarAction {
                    guard await dependencies.reconcile(reference, .admission) == .opened else { throw Error.bridgeUnavailable }
                }
                return try Self.admissionResponse(
                    handle: handle, approvalRequired: false,
                    authority: authority, admissionKind: admissionKind
                )
            case .unavailable: throw Error.bridgeUnavailable
            }
        case .unauthorized(let authority, let staleNonceEpoch):
            let terminal = try failure(.init(message: messages[.providerNotReady], code: 4100))
            let reply = try Self.delivery(terminal, authority: authority, id: request.id)
            return try refusal(staleNonceEpoch ? .staleNonceEpoch : .unauthorized, reply: reply)
        case .rejected where ingress.replayOnly, .expired:
            return try refusal(.expired, reply: failure(userRejected))
        case .invalidTransaction(let error):
            return try failure(.init(message: messages[.somethingWentWrong], code: error.providerCode))
        case .submissionUnknown:
            return try failure(.init(
                message: messages[.transactionSubmissionUnknownWithoutID],
                code: ProviderResponseError.transactionSubmissionUnknownCode
            ))
        case .submissionRejected:
            return try failure(.init(message: messages[.failedToSend], code: ProviderResponseError.internalErrorCode))
        case .manualSwitchCapacityReached:
            return try failure(.init(
                message: messages[.manualSwitchCapacityReached],
                code: ProviderResponseError.internalErrorCode
            ))
        case .originCapacityReached:
            return try failure(.init(
                message: messages[.originCapacityReached], code: -32_005,
                context: .dataJSON(#"{"reason":"origin_capacity","dispatched":false}"#)
            ))
        case .rejected:
            return try failure(internalError)
        case .unavailable:
            throw Error.bridgeUnavailable
        }
    }

    private func handle(
        _ command: InternalSafariRequest.PageCommand,
        request: InternalSafariRequest,
        context: NativeRequestContext,
        rpcAdmissionDecision: @escaping @Sendable () -> Void
    ) async throws -> WireProtocol.ValidatedObject {
        let profileIdentifier = context.profileIdentifier
        switch command {
        case .getLatestConfiguration(let configurationKey):
            switch await dependencies.bridge.configurationSnapshot(
                configurationKey: configurationKey, profileIdentifier: profileIdentifier, includeNonceEpoch: true
            ) {
            case .snapshot(let snapshot):
                return try Replies.NativeConfigurationReply.state(Self.state(snapshot)).encode(id: request.id)
            case .unavailable:
                return try Replies.NativeConfigurationReply.unavailable.encode(id: request.id)
            }
        case .disconnect(let identity):
            switch await dependencies.bridge.revoke(
                configurationKey: identity.configurationKey,
                provider: identity.provider,
                attempt: identity.attempt,
                expected: identity.authority,
                profileIdentifier: profileIdentifier
            ) {
            case .revoked(let snapshot):
                return try Replies.NativeDisconnectReply.revoked(Self.state(snapshot)).encode(id: request.id)
            case .stale(let snapshot):
                return try Replies.NativeDisconnectReply.stale(Self.state(snapshot)).encode(id: request.id)
            case .unavailable:
                return try Replies.NativeDisconnectReply.unavailable.encode(id: request.id)
            }
        case .rpc(let body, let chainId):
            guard case .site(let site, _) = context.source else { throw Error.invalidMessage }
            return try await rpcRequest(
                id: request.id, chainId: chainId, body: body,
                scope: .init(profileIdentifier: profileIdentifier, origin: site.configurationKey),
                rpcAdmissionDecision: rpcAdmissionDecision
            )
        case .showApproval(let identity):
            guard policy == .native else { throw Error.unsupportedOperation }
            let handle = RequestHandle(id: request.id, token: identity.token, profileIdentifier: profileIdentifier)
            switch await dependencies.bridge.authorizeResponseAccess(
                handle: handle, configurationKey: identity.configurationKey, access: context.responseAccess
            ) {
            case .authorized: break
            case .missing: throw Error.invalidMessage
            case .unavailable: throw Error.bridgeUnavailable
            }
            guard case .found(let observation) = await dependencies.bridge.observeDelivery(handle: handle),
                  observation.handle == handle,
                  observation.configurationKey == identity.configurationKey else { throw Error.invalidMessage }
            let isToolbarAction = context.source == .worker && observation.isManualSwitch
            switch await dependencies.reconcile(.init(observation, isToolbarAction: isToolbarAction), .focus) {
            case .opened:
                return try Replies.NativeOpenReply.opened(true).encode(id: request.id)
            case .pending:
                return try Replies.NativeOpenReply.pending.encode(id: request.id)
            case .responseReady:
                return try Replies.NativeOpenReply.ready.encode(id: request.id)
            case .missing, .unavailable:
                return try Replies.NativeOpenReply.opened(false).encode(id: request.id)
            }
        case .acknowledgeResponse(let identity), .releaseResponse(let identity):
            let handle = RequestHandle(id: request.id, token: identity.token, profileIdentifier: profileIdentifier)
            let result: ExtensionBridge.StoreMutationResult
            if case .releaseResponse = command {
                result = await dependencies.bridge.releaseResponse(
                    handle: handle, configurationKey: identity.configurationKey, access: context.responseAccess
                )
            } else {
                result = await dependencies.bridge.acknowledgeResponse(
                    handle: handle, configurationKey: identity.configurationKey, access: context.responseAccess
                )
            }
            return try Self.acknowledgement(result, id: request.id)
        }
    }

    private static func acknowledgement(
        _ result: ExtensionBridge.StoreMutationResult, id: Int
    ) throws -> WireProtocol.ValidatedObject {
        switch result {
        case .persisted:
            return try Replies.NativeAcknowledgementReply.acknowledged.encode(id: id)
        case .ownershipLost:
            return try Replies.NativeAcknowledgementReply.missing.encode(id: id)
        case .retryablePersistenceFailure:
            throw Error.bridgeUnavailable
        }
    }

    private func rpcRequest(
        id: Int, chainId: String, body: String, scope: RPCScope,
        rpcAdmissionDecision: @escaping @Sendable () -> Void
    ) async throws -> WireProtocol.ValidatedObject {
        let reply = await dependencies.rpc.forward(id: id, chainId: chainId, body: body, scope: scope,
                                                   onAdmissionDecision: rpcAdmissionDecision)
        guard reply.id == id else { throw Error.invalidMessage }
        return reply.wire
    }

    private static func state(_ snapshot: RequestAuthoritySnapshot) throws -> WireProtocol.JSONObject {
        guard let state = WireProtocol.JSONObject(snapshot.json) else { throw Error.invalidMessage }
        return state
    }

    private static func delivery(
        _ terminal: WireProtocol.ValidatedObject, authority: RequestAuthoritySnapshot, id: Int
    ) throws -> WireProtocol.ValidatedObject {
        try Replies.NativeDelivery.delivery(response: terminal.object, state: state(authority)).encode(id: id)
    }

    private static func admissionResponse(
        handle: RequestHandle,
        approvalRequired: Bool,
        authority: RequestAuthoritySnapshot,
        admissionKind: ExtensionBridge.AdmissionKind
    ) throws -> WireProtocol.ValidatedObject {
        let kind: Replies.NativeEnqueueAcknowledgement.AdmissionKind = switch admissionKind {
        case .new: .new
        case .replay: .replay
        case .coalesced: .coalesced
        }
        return try Replies.NativeEnqueueAcknowledgement.value(
            requestToken: handle.token.value, approvalRequired: approvalRequired, admissionKind: kind,
            state: state(authority)
        ).encode(id: handle.id)
    }

    private static func status(
        _ status: ExtensionBridge.ResponseStatusResult, id: Int
    ) throws -> WireProtocol.ValidatedObject {
        let reply: Replies.NativeStatus = switch status {
        case .pending, .ethereumTransfer: .pending
        case .ready, .readyWithNetworkChange: .ready
        case .missing: .missing
        case .unavailable: .unavailable
        }
        return try reply.encode(id: id)
    }

    private static func encode(_ response: [String: Any], as contract: WireProtocol.Message) throws -> WireProtocol.ValidatedObject {
        guard let object = WireProtocol.object(contract, value: response) else { throw Error.invalidMessage }
        return object
    }

    private func boundedDappResponse(_ response: ResponseToExtension, for request: SafariRequest) throws -> WireProtocol.ValidatedObject {
        let json = response.json(messages: messages)
        if ExtensionBridge.isPayloadWithinLimit(json),
           let object = WireProtocol.object(.nativeResponse, value: json) {
            return object
        }
        let fallback = ResponseToExtension(for: request, error: internalError)
        var fallbackJSON = fallback.json(messages: messages)
        fallbackJSON["approvalCommitted"] = response.approvalCommitted
        if ExtensionBridge.isPayloadWithinLimit(fallbackJSON) { return try Self.encode(fallbackJSON, as: .nativeResponse) }
        fallbackJSON["name"] = request.provider == .unknown ? "switchAccount" : ""
        fallbackJSON["error"] = [
            "code": ProviderResponseError.internalErrorCode,
            "message": "Failed to process provider response",
        ]
        return try Self.encode(fallbackJSON, as: .nativeResponse)
    }
}

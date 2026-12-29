import WalletDomain
// ∅ 2026 lil org

import CryptoKit
import Foundation

public struct NativeRequestContext: Sendable {
    public struct SiteIdentity: Equatable, Sendable {
        public let host: String
        public let configurationKey: String

        static func host(for key: String) -> String {
            if key.hasPrefix("file:") { return key }
            guard let separator = key.range(of: "://") else { return "" }
            return String(key[separator.upperBound...])
        }

        static func validatedURL(for key: String) -> URL? {
            guard !key.isEmpty, let url = URL(string: key),
                  url.fragment == nil, url.query == nil else { return nil }
            if url.scheme == "file" { return url }
            guard url.scheme == "http" || url.scheme == "https", url.user == nil,
                  url.password == nil, url.path.isEmpty, !host(for: key).isEmpty else { return nil }
            return url
        }

        public init(
            host: String,
            configurationKey: String
        ) {
            self.host = host
            self.configurationKey = configurationKey
        }
    }

    public struct DocumentIdentity: Codable, Equatable, Sendable {
        public let tabID: Int
        public let frameID: Int
        public let documentID: String?
        public let documentSession: String

        public init(
            tabID: Int,
            frameID: Int,
            documentID: String?,
            documentSession: String
        ) {
            self.tabID = tabID
            self.frameID = frameID
            self.documentID = documentID
            self.documentSession = documentSession
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.tabID == rhs.tabID, lhs.frameID == rhs.frameID,
                  lhs.documentSession == rhs.documentSession else { return false }
            switch (lhs.documentID, rhs.documentID) {
            case (.none, .none): return true
            case (.some(let lhs), .some(let rhs)): return lhs.utf8.elementsEqual(rhs.utf8)
            default: return false
            }
        }

        var isValid: Bool {
            tabID >= 0 && tabID <= 9_007_199_254_740_991 && frameID == 0 &&
                WireProtocol.validate(.privateToken, value: documentSession) &&
                documentID.map { !$0.isEmpty && $0.utf16.count <= 128 } != false
        }
    }

    enum ResponseOwner: Codable, Equatable, Sendable {
        case document(DocumentIdentity)
        case worker

        var isValid: Bool {
            if case .document(let identity) = self { return identity.isValid }
            return true
        }

        func digest(configurationKey: String) throws -> Data {
            struct Identity: Encodable {
                let configurationKey: String
                let owner: ResponseOwner
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return Data(SHA256.hash(data: try encoder.encode(Identity(configurationKey: configurationKey, owner: self))))
        }
    }

    public enum ResponseAccess: Equatable, Sendable {
        case document(DocumentIdentity)
        case popup
        case worker

        func authorizes(_ record: ExtensionRequestProfile.Record) -> Bool {
            switch self {
            case .document(let document):
                guard document.isValid,
                      let digest = try? ResponseOwner.document(document).digest(configurationKey: record.configurationKey)
                else { return false }
                return digest == record.responseOwnerDigest
            case .popup, .worker: return true
            }
        }
    }

    public enum Source: Equatable, Sendable {
        case site(SiteIdentity, DocumentIdentity)
        case popup
        case worker
    }

    public let source: Source
    public let privateBrowsing: Bool
    public let profileIdentifier: UUID?

    public var responseAccess: ResponseAccess {
        switch source {
        case .site(_, let document): .document(document)
        case .popup: .popup
        case .worker: .worker
        }
    }

    var responseOwner: ResponseOwner? {
        switch source {
        case .site(_, let document): .document(document)
        case .popup: nil
        case .worker: .worker
        }
    }

    private init?(_ wire: WireProtocol.ValidatedObject, profileIdentifier: UUID?) {
        guard wire.contract == .nativeTransportContext,
              let source = wire.json["source"] as? String,
              let privateBrowsing = wire.json["privateBrowsing"] as? Bool else { return nil }
        switch source {
        case "site":
            guard let site = wire.json["site"] as? [String: Any],
                  let host = site["host"] as? String,
                  let configurationKey = site["configurationKey"] as? String,
                  ExtensionBridge.isValidIdentity(host: host, configurationKey: configurationKey),
                  let document = wire.json["document"] as? [String: Any],
                  let tabID = document["tabId"] as? Int,
                  let frameID = document["frameId"] as? Int,
                  let documentSession = document["documentSession"] as? String else { return nil }
            self.source = .site(
                SiteIdentity(host: host, configurationKey: configurationKey),
                DocumentIdentity(tabID: tabID, frameID: frameID, documentID: document["documentId"] as? String,
                    documentSession: documentSession)
            )
        case "popup":
            self.source = .popup
        case "worker":
            self.source = .worker
        default:
            return nil
        }
        self.privateBrowsing = privateBrowsing
        self.profileIdentifier = profileIdentifier
    }

    public static func extract(
        from message: Any,
        profileIdentifier: UUID?
    ) -> (message: WireProtocol.JSONObject, context: NativeRequestContext)? {
        guard let snapshot = WireProtocol.JSONObject(message) else { return nil }
        return extract(from: snapshot, profileIdentifier: profileIdentifier)
    }

    public static func extract(
        from snapshot: WireProtocol.JSONObject,
        profileIdentifier: UUID?
    ) -> (message: WireProtocol.JSONObject, context: NativeRequestContext)? {
        guard let rawContext = snapshot.objectValue(forKey: WireProtocol.nativeContextKey),
              let wire = WireProtocol.object(.nativeTransportContext, snapshot: rawContext),
              let context = NativeRequestContext(wire, profileIdentifier: profileIdentifier) else { return nil }
        return (snapshot.removingValue(forKey: WireProtocol.nativeContextKey), context)
    }

    public func authorizes(_ request: SafariRequest) -> Bool {
        switch source {
        case .site(let site, _):
            return request.host.utf8.elementsEqual(site.host.utf8) && request.configurationKey.utf8.elementsEqual(site.configurationKey.utf8)
        case .popup:
            return false
        case .worker:
            guard case .unknown(let body) = request.body else { return false }
            return body.method == .switchAccount
        }
    }

    public func authorizes(_ request: InternalSafariRequest) -> Bool {
        switch request.command {
        case .openApp:
            return source == .worker
        case .popup:
            return source == .popup
        case .worker(.getRecoveryRequests), .worker(.maintainProfile),
             .worker(.takeConfigurationNotifications), .worker(.acknowledgeConfigurationNotifications):
            return source == .worker
        case .worker(.confirmResponse(let identity)):
            return matches(configurationKey: identity.configurationKey)
        case .worker(.applyCompletedResponses):
            return source == .popup && !privateBrowsing
        case .worker(.pollResponse(let identity)):
            guard case .site = source else { return false }
            return matches(configurationKey: identity.response.configurationKey)
        case .page(let command):
            switch command {
            case .rpc:
                if case .site = source { return true }
                return false
            case .getLatestConfiguration(let configurationKey):
                return matches(configurationKey: configurationKey)
            case .disconnect(let identity):
                guard case .site = source else { return false }
                return matches(configurationKey: identity.configurationKey)
            case .releaseResponse(let identity):
                guard case .site = source else { return false }
                return matches(configurationKey: identity.configurationKey)
            case .acknowledgeResponse(let identity):
                return matches(configurationKey: identity.configurationKey)
            case .showApproval(let identity):
                return source != .popup && matches(configurationKey: identity.configurationKey)
            }
        }
    }

    private func matches(configurationKey: String) -> Bool {
        guard case .site(let site, _) = source else { return true }
        return site.configurationKey.utf8.elementsEqual(configurationKey.utf8)
    }
}

public enum NativeApprovalReconciliationResult: Equatable, Sendable {
    case pending, responseReady, opened, missing, unavailable
}

public protocol NativeMessageBridge: Sendable {
    func enqueue(
        ingress: ExtensionBridge.Ingress,
        profileIdentifier: UUID?,
        privateBrowsing: Bool
    ) async -> ExtensionBridge.EnqueueResult
    func configurationSnapshot(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) async -> ExtensionBridge.AuthorityReadResult
    func revoke(
        configurationKey: String,
        provider: InpageProvider,
        attempt: String,
        expected: RequestAuthorityVersion,
        profileIdentifier: UUID?
    ) async -> ExtensionBridge.AuthorityMutationResult
    func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool) async -> ExtensionBridge.RecoveryRequestsResult
    func takeConfigurationNotifications(
        profileIdentifier: UUID?,
        includeRetries: Bool,
        cycleToken: String
    ) async -> [ConfigurationNotification]?
    func acknowledgeConfigurationNotifications(_ tokens: [UUID], profileIdentifier: UUID?) async -> ExtensionBridge.StoreMutationResult
    func confirmResponseStatus(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseStatusResult
    func applyCompletedResponses(_ items: [InternalSafariRequest.CompletionIdentity], profileIdentifier: UUID?) async -> [ExtensionBridge.CompletionResult]?
    func releaseResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult
    func observeDelivery(handle: RequestHandle) async -> ExtensionBridge.DeliveryObservationResult
    func authorizeResponseAccess(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseAccessResult
    func acknowledgeResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult
}

extension ExtensionBridge: NativeMessageBridge {}

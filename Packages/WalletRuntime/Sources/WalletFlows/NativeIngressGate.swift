import CoreFoundation
import Foundation
import Synchronization
import WalletAuthority
import WalletDomain

public final class NativeIngressGate: Sendable {
    public static let shared = NativeIngressGate()

    struct Limits: Sendable {
        var maximumDepth = 64
        var maximumPayloadBytes = 262_144
        var maximumPayloadTextBytes = 262_144
        var maximumContextTextBytes = 16_384
        var maximumNodes = 262_656
        var maximumRPCBodyBytes = 4_194_304
        var maximumRPCMetadataNodes = 512
        var ordinaryInspectionSlots = 4
        var reservedInspectionSlots = 2
        var ordinaryRetainedBytes = 16_777_216
        var reservedRetainedBytes = 524_288
        var ordinaryProcessSlots = 8
        var ordinaryProfileSlots = 4
        var siteConfigurationProfileSlots = 3
        var ordinaryScopeSlots = 2
        var rejectionSlots = 1
        var revocationSlots = 1
        var completionProcessSlots = 4
        var completionProfileSlots = 2
        var completionScopeSlots = 2
    }

    public enum RejectionReason: String, Sendable {
        case busy
        case requestTooLarge = "request_too_large"
        case requestTooComplex = "request_too_complex"
    }

    public struct Rejection: Sendable {
        public let id: Int
        public let reason: RejectionReason

        public var response: WireProtocol.ValidatedObject? {
            var value: [String: Any] = [
                "id": id, "workflowVersion": WireProtocol.workflowVersion,
                "nativeAdmissionRejected": true, "reason": reason.rawValue,
                "code": -32_005, "dispatched": false,
            ]
            if reason == .busy { value["retryAfterMilliseconds"] = 500 }
            return WireProtocol.object(.nativeAdmissionRejection, value: value)
        }
    }

    public enum Failure: Swift.Error, Sendable {
        case invalidMessage
        case rejected(Rejection)
    }

    enum Request: Sendable {
        case command(InternalSafariRequest)
        case addressRecovery(EthereumAddressRecovery)
        case dapp(ExtensionBridge.Ingress)
    }

    public struct Admission: Sendable {
        let request: Request
        public let context: NativeRequestContext
        private let lease: Lease

        public var id: Int {
            switch request {
            case .command(let request): request.id
            case .addressRecovery(let recovery): recovery.request.id
            case .dapp(let ingress): ingress.request.id
            }
        }

        fileprivate init(request: Request, context: NativeRequestContext, lease: Lease) {
            self.request = request
            self.context = context
            self.lease = lease
        }

        func rpcAdmissionDecided() { lease.handoffRPC() }
        public func finish() { lease.finish() }
    }

    struct Statistics: Equatable {
        let inspecting: Int
        let retainedBytes: Int
        let ordinary: Int
        let rejection: Int
        let revocation: Int
        let completion: Int
        let scopes: Int
        let profiles: Int
    }

    private enum Pool { case ordinary, reserved }
    private enum Lane { case ordinary, rejection, revocation, completion, rpc }

    private struct Scope: Hashable {
        let profile: UUID?
        let source: String
        let origin: String?
        let tabID: Int?
        let frameID: Int?
        let documentID: Data?
        let documentSession: String?

        init(_ context: NativeRequestContext) {
            profile = context.profileIdentifier
            switch context.source {
            case .site(let site, let document):
                source = "site"
                origin = site.configurationKey
                tabID = document.tabID
                frameID = document.frameID
                documentID = document.documentID.map { Data($0.utf8) }
                documentSession = document.documentSession
            case .popup, .worker:
                source = context.source == .popup ? "popup" : "worker"
                origin = nil
                tabID = nil
                frameID = nil
                documentID = nil
                documentSession = nil
            }
        }
    }

    private struct Record {
        let pool: Pool
        var inspecting = true
        var chargedBytes = 0
        var lane: Lane?
        var scope: Scope?
        var siteConfigurationRead = false
    }

    private struct State {
        var records = [UUID: Record]()
    }

    fileprivate final class Lease: Sendable {
        let gate: NativeIngressGate
        let id: UUID

        init(gate: NativeIngressGate, id: UUID) {
            self.gate = gate
            self.id = id
        }

        func handoffRPC() {
            gate.state.withLock { state in
                guard state.records[id]?.lane == .rpc else { return }
                state.records.removeValue(forKey: id)
            }
        }

        func finish() { gate.state.withLock { _ = $0.records.removeValue(forKey: id) } }
        deinit { finish() }
    }

    private let limits: Limits
    private let receiptTime: @Sendable () -> ExtensionBridge.ReceiptTime
    private let state = Mutex(State())

    public convenience init() { self.init(limits: Limits()) }
    init(limits: Limits, clock: @escaping @Sendable () -> Date = Date.init,
         monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.limits = limits
        receiptTime = { .init(clock: clock, monotonicClock: monotonicClock) }
    }

    var statistics: Statistics {
        state.withLock { state in
            let records = Array(state.records.values)
            let scopes = Set(records.compactMap(\.scope))
            return Statistics(
                inspecting: records.filter(\.inspecting).count,
                retainedBytes: records.reduce(0) { $0 + $1.chargedBytes },
                ordinary: records.filter { $0.lane == .ordinary }.count,
                rejection: records.filter { $0.lane == .rejection }.count,
                revocation: records.filter { $0.lane == .revocation }.count,
                completion: records.filter { $0.lane == .completion }.count,
                scopes: scopes.count,
                profiles: Set(scopes.map(\.profile)).count
            )
        }
    }

    public func admit(_ raw: Any, profileIdentifier: UUID?) throws -> Admission {
        let receivedAt = receiptTime()
        guard let object = raw as? NSDictionary else { throw Failure.invalidMessage }
        let correlation = Self.correlationID(object)
        let provisionalLane = Self.provisionalLane(object)
        let pool: Pool = Self.isReserved(provisionalLane) ? .reserved : .ordinary
        let lease: Lease
        do {
            lease = try reserveInspection(pool: pool)
        } catch {
            throw Self.failure(.busy, id: correlation)
        }
        do {
            var inspection = Inspection(limits: limits, rpc: provisionalLane == .rpc)
            try inspection.visitRoot(object)
            guard reserveBytes(inspection.charge, lease: lease) else {
                throw InspectionFailure.rejected(.busy)
            }
            guard let snapshot = WireProtocol.JSONObject(object),
                  let ingress = NativeRequestContext.extract(from: snapshot, profileIdentifier: profileIdentifier)
            else { throw Failure.invalidMessage }
            if provisionalLane != .rpc {
                guard let encoded = ExtensionBridge.payloadData(ingress.message.json) else { throw Failure.invalidMessage }
                guard encoded.count <= limits.maximumPayloadBytes else {
                    throw InspectionFailure.rejected(.requestTooLarge)
                }
            }
            let (request, lane) = try Self.validatedRequest(message: ingress.message, context: ingress.context, receivedAt: receivedAt)
            guard lane == provisionalLane else { throw Failure.invalidMessage }
            guard reserveDispatch(request: request, lane: lane, context: ingress.context, lease: lease) else {
                throw InspectionFailure.rejected(.busy)
            }
            return Admission(request: request, context: ingress.context, lease: lease)
        } catch {
            lease.finish()
            if case InspectionFailure.rejected(let reason) = error {
                throw Self.failure(reason, id: correlation)
            }
            throw Failure.invalidMessage
        }
    }

    private func reserveInspection(pool: Pool) throws -> Lease {
        let id = UUID()
        let accepted = state.withLock { state in
            let count = state.records.values.filter { $0.pool == pool && $0.inspecting }.count
            let maximum = pool == .ordinary ? limits.ordinaryInspectionSlots : limits.reservedInspectionSlots
            guard count < maximum else { return false }
            state.records[id] = Record(pool: pool)
            return true
        }
        guard accepted else { throw Failure.invalidMessage }
        return Lease(gate: self, id: id)
    }

    private func reserveBytes(_ bytes: Int, lease: Lease) -> Bool {
        state.withLock { state in
            guard var record = state.records[lease.id] else { return false }
            let used = state.records.values.filter { $0.pool == record.pool }.reduce(0) { $0 + $1.chargedBytes }
            let maximum = record.pool == .ordinary ? limits.ordinaryRetainedBytes : limits.reservedRetainedBytes
            guard bytes <= maximum - used else { return false }
            record.chargedBytes = bytes
            state.records[lease.id] = record
            return true
        }
    }

    private func reserveDispatch(request: Request, lane: Lane, context: NativeRequestContext, lease: Lease) -> Bool {
        state.withLock { state in
            guard var record = state.records[lease.id] else { return false }
            if lane == .rpc {
                record.lane = lane
                state.records[lease.id] = record
                return true
            }
            let scope = Scope(context)
            let occupied = state.records.values.filter { $0.lane == lane }
            switch lane {
            case .ordinary, .completion:
                let ordinary = lane == .ordinary
                let inProfile = occupied.filter { $0.scope?.profile == scope.profile }
                guard occupied.count < (ordinary ? limits.ordinaryProcessSlots : limits.completionProcessSlots),
                      inProfile.count < (ordinary ? limits.ordinaryProfileSlots : limits.completionProfileSlots),
                      inProfile.filter({ $0.scope == scope }).count <
                        (ordinary ? limits.ordinaryScopeSlots : limits.completionScopeSlots) else { return false }
                if case .site = context.source, case .command(let message) = request,
                   case .page(.getLatestConfiguration) = message.command {
                    guard inProfile.filter(\.siteConfigurationRead).count < limits.siteConfigurationProfileSlots else { return false }
                    record.siteConfigurationRead = true
                }
            case .rejection:
                guard occupied.count < limits.rejectionSlots else { return false }
            case .revocation:
                guard occupied.count < limits.revocationSlots else { return false }
            case .rpc:
                return false
            }
            record.inspecting = false
            record.lane = lane
            record.scope = scope
            state.records[lease.id] = record
            return true
        }
    }

    private static func isReserved(_ lane: Lane) -> Bool {
        lane == .rejection || lane == .revocation || lane == .completion
    }

    private static func provisionalLane(_ object: NSDictionary) -> Lane {
        guard let raw = smallString(object.object(forKey: "subject"), limit: WireProtocol.NativeCommandSubject.maximumLength),
              let subject = WireProtocol.NativeCommandSubject(rawValue: raw) else { return .ordinary }
        switch subject {
        case .rpc: return .rpc
        case .rejectRequest: return .rejection
        case .disconnect: return .revocation
        case .acknowledgeResponse, .confirmResponse, .applyCompletedResponses, .releaseResponse, .getPendingRequests, .getRecoveryRequests,
             .takeConfigurationNotifications, .acknowledgeConfigurationNotifications: return .completion
        case .pollResponse:
            let passive = ResponseMaintenance.none.rawValue
            return smallString(object.object(forKey: "maintenance"), limit: passive.utf16.count) == passive ? .completion : .ordinary
        case .openApp, .getLatestConfiguration, .showApproval, .getApprovalState, .retryApproval, .approveRequest,
             .setTransactionSpeed, .applyTransactionEdits, .retryTransaction, .maintainProfile: return .ordinary
        }
    }

    private static func validatedRequest(
        message: WireProtocol.JSONObject,
        context: NativeRequestContext,
        receivedAt: ExtensionBridge.ReceiptTime
    ) throws -> (Request, Lane) {
        if message["subject"] == nil {
            guard let wire = WireProtocol.object(.dappRequest, snapshot: message) else { throw Failure.invalidMessage }
            if message["name"] as? String == SafariRequest.Ethereum.Method.ecRecover.rawValue {
                guard let recovery = EthereumAddressRecovery(wire: wire, context: context, receivedAt: receivedAt)
                else { throw Failure.invalidMessage }
                return (.addressRecovery(recovery), .ordinary)
            }
            switch ExtensionBridge.admittedIngress(wire: wire, context: context, receivedAt: receivedAt) {
            case .accepted(let ingress): return (.dapp(ingress), .ordinary)
            case .payloadTooLarge: throw InspectionFailure.rejected(.requestTooLarge)
            case .invalid: throw Failure.invalidMessage
            }
        }
        guard let wire = WireProtocol.object(.nativeCommand, snapshot: message),
              let request = try? InternalSafariRequest(wire: wire), context.authorizes(request) else { throw Failure.invalidMessage }
        let lane: Lane = switch request.command {
        case .page(.rpc): .rpc
        case .page(.disconnect): .revocation
        case .page(.acknowledgeResponse), .page(.releaseResponse), .worker(.confirmResponse), .worker(.applyCompletedResponses),
             .worker(.takeConfigurationNotifications), .worker(.acknowledgeConfigurationNotifications),
             .worker(.getRecoveryRequests), .popup(.getPendingRequests): .completion
        case .worker(.pollResponse(let identity)) where identity.maintenance == .none: .completion
        case .popup(.rejectRequest): .rejection
        default: .ordinary
        }
        return (.command(request), lane)
    }

    private static func smallString(_ value: Any?, limit: Int) -> String? {
        guard let string = value as? NSString, string.length <= limit else { return nil }
        return string as String
    }

    private static func correlationID(_ object: NSDictionary) -> Int? {
        guard let rawID = object.object(forKey: "id") as? NSNumber,
              CFGetTypeID(rawID) != CFBooleanGetTypeID(),
              let rawVersion = object.object(forKey: "workflowVersion") as? NSNumber,
              CFGetTypeID(rawVersion) != CFBooleanGetTypeID(),
              rawVersion == NSNumber(value: WireProtocol.workflowVersion),
              WireProtocol.validate(.requestID, value: rawID),
              let id = Int(exactly: rawID.doubleValue) else { return nil }
        return id
    }

    private static func failure(_ reason: RejectionReason, id: Int?) -> Failure {
        id.map { .rejected(Rejection(id: $0, reason: reason)) } ?? .invalidMessage
    }

    private enum InspectionFailure: Swift.Error {
        case invalid
        case rejected(RejectionReason)
    }

    private struct Inspection {
        let limits: Limits
        let rpc: Bool
        var nodes = 0
        var payloadBytes = 0
        var contextBytes = 0
        var rpcBodyBytes = 0
        var path = Set<ObjectIdentifier>()

        var charge: Int { payloadBytes + contextBytes + rpcBodyBytes + nodes * 64 }

        mutating func visitRoot(_ object: NSDictionary) throws {
            try visit(object, depth: 0, context: false, root: true)
        }

        mutating func countNode() throws {
            let maximum = rpc ? limits.maximumRPCMetadataNodes : limits.maximumNodes
            guard nodes < maximum else { throw InspectionFailure.rejected(.requestTooComplex) }
            nodes += 1
        }

        mutating func countString(_ string: NSString, context: Bool, body: Bool = false) throws {
            let maximum: Int
            let used: Int
            if body { maximum = limits.maximumRPCBodyBytes; used = rpcBodyBytes }
            else if rpc { maximum = limits.maximumContextTextBytes; used = payloadBytes + contextBytes }
            else if context { maximum = limits.maximumContextTextBytes; used = contextBytes }
            else { maximum = limits.maximumPayloadTextBytes; used = payloadBytes }
            let remaining = maximum - used
            guard string.length <= remaining else { throw InspectionFailure.rejected(.requestTooLarge) }
            let bytes = (string as String).utf8.prefix(remaining + 1).count
            guard bytes <= remaining else { throw InspectionFailure.rejected(.requestTooLarge) }
            if body { rpcBodyBytes += bytes }
            else if context { contextBytes += bytes }
            else { payloadBytes += bytes }
        }

        mutating func visit(_ value: Any, depth: Int, context: Bool, root: Bool = false) throws {
            try countNode()
            if value is NSNull { return }
            if let string = value as? NSString {
                try countString(string, context: context)
                return
            }
            if let number = value as? NSNumber {
                guard number.doubleValue.isFinite else { throw InspectionFailure.invalid }
                return
            }
            guard depth < limits.maximumDepth else { throw InspectionFailure.rejected(.requestTooComplex) }
            if let array = value as? NSArray {
                guard array.count <= (rpc ? limits.maximumRPCMetadataNodes : limits.maximumNodes) - nodes else {
                    throw InspectionFailure.rejected(.requestTooComplex)
                }
                let identity = ObjectIdentifier(array)
                guard path.insert(identity).inserted else { throw InspectionFailure.invalid }
                defer { path.remove(identity) }
                for index in 0..<array.count {
                    try visit(array.object(at: index), depth: depth + 1, context: context)
                }
                return
            }
            guard let object = value as? NSDictionary else { throw InspectionFailure.invalid }
            let remainingNodes = (rpc ? limits.maximumRPCMetadataNodes : limits.maximumNodes) - nodes
            guard object.count <= remainingNodes / 2 else { throw InspectionFailure.rejected(.requestTooComplex) }
            let identity = ObjectIdentifier(object)
            guard path.insert(identity).inserted else { throw InspectionFailure.invalid }
            defer { path.remove(identity) }
            for rawKey in object.keyEnumerator() {
                guard let key = rawKey as? NSString, let item = object.object(forKey: rawKey) else {
                    throw InspectionFailure.invalid
                }
                try countNode()
                let isTransportContext = root && key.isEqual(to: WireProtocol.nativeContextKey)
                try countString(key, context: context || isTransportContext)
                if root, rpc, key.isEqual(to: "body") {
                    try countNode()
                    guard let body = item as? NSString else { throw InspectionFailure.invalid }
                    try countString(body, context: false, body: true)
                } else {
                    try visit(item, depth: depth + 1,
                              context: context || isTransportContext)
                }
            }
        }
    }
}

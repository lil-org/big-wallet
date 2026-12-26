import Foundation
import Synchronization
import WalletDomain

public enum WalletSecretExport: Equatable, Sendable {
    case mnemonic, privateKey
}

struct WalletSecretExportBinding: Equatable, Sendable {
    let account: WalletAccountDescriptor?
    let kind: WalletSecretExport
    let credentialDigest: Data
    let validity: WalletStoreValidity.ExportToken

    var walletID: String { validity.record.wallet.id }
    var sourceDigest: Data { validity.record.sourceDigest }
}

struct TransactionAuthenticationBinding: Equatable, Sendable {
    let account: WalletAccountDescriptor
    let nonce: BigUInt
    let nonceIsAutomatic: Bool
    let gasLimit: BigUInt
    let fee: PreparedTransactionFee
    let network: DappApprovalDecision.NetworkIdentity

    init(_ execution: DappApprovalDecision.TransactionExecution) {
        account = execution.approvedAccount
        nonce = execution.nonce
        nonceIsAutomatic = execution.nonceIsAutomatic
        gasLimit = execution.gasLimit
        fee = execution.fee
        network = execution.reviewedNetwork
    }
}

struct WalletCredentialIdentity: Sendable {
    enum Status: Equatable, Sendable { case current, changed, unavailable }
    let status: @Sendable () -> Status
}

public final class WalletAuthenticationChallenge: Sendable {
    enum Purpose: Equatable, Sendable {
        case walletAccess(UUID)
        case message(review: UUID, cluster: Solana.Cluster?)
        case transaction(review: UUID, binding: TransactionAuthenticationBinding)
        case secretExport(WalletSecretExportBinding)
    }

    private enum State: Sendable {
        case pending, issued(UUID), consumed, invalidated
    }

    let authorityID: UUID
    let purpose: Purpose
    static let standaloneLifetime = Duration.seconds(150)
    private let withinDeadline: @Sendable () -> Bool
    private let state = Mutex(State.pending)

    init(
        authorityID: UUID,
        purpose: Purpose,
        deadline: ContinuousClock.Instant,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.authorityID = authorityID
        self.purpose = purpose
        withinDeadline = { clock() < deadline }
    }

    init(authorityID: UUID, purpose: Purpose, approvalDeadline: NativeApprovalDeadline) {
        self.authorityID = authorityID
        self.purpose = purpose
        withinDeadline = { approvalDeadline.remaining > 0 }
    }

    func isPending(for authorityID: UUID) -> Bool {
        guard self.authorityID == authorityID else { return false }
        return state.withLock { state in
            guard lifetimeIsCurrent(state: &state) else { return false }
            if case .pending = state { return true }
            return false
        }
    }

    func issueGrant(
        for authorityID: UUID,
        credentialIdentity: WalletCredentialIdentity
    ) -> WalletAuthenticationGrant? {
        try? issueGrantCheckingCredential(for: authorityID, credentialIdentity: credentialIdentity)
    }

    func issueGrantCheckingCredential(
        for authorityID: UUID,
        credentialIdentity: WalletCredentialIdentity
    ) throws -> WalletAuthenticationGrant? {
        guard isPending(for: authorityID) else { return nil }
        let status = credentialIdentity.status()
        let identifier = UUID()
        let issued = try state.withLock { state in
            guard lifetimeIsCurrent(state: &state), case .pending = state else { return false }
            if status == .unavailable { throw WalletCredentialError.credentialUnavailable }
            guard status == .current else { return false }
            state = .issued(identifier)
            return true
        }
        guard issued else { return nil }
        return WalletAuthenticationGrant(challenge: self, identifier: identifier, credentialIdentity: credentialIdentity)
    }

    fileprivate func consume(_ grant: WalletAuthenticationGrant) -> Bool {
        guard grant.challenge === self else { return false }
        return state.withLock { state in
            guard lifetimeIsCurrent(state: &state),
                  case .issued(let identifier) = state, identifier == grant.identifier else { return false }
            state = .consumed
            return true
        }
    }

    public func invalidate() {
        state.withLock { $0 = .invalidated }
    }

    private func lifetimeIsCurrent(state: inout State) -> Bool {
        if case .secretExport(let binding) = purpose, !binding.validity.isCurrent {
            state = .invalidated
            return false
        }
        guard withinDeadline() else {
            state = .invalidated
            return false
        }
        return true
    }
}

public final class WalletAuthenticationGrant: Sendable {
    fileprivate let challenge: WalletAuthenticationChallenge
    fileprivate let identifier: UUID
    fileprivate let credentialIdentity: WalletCredentialIdentity

    fileprivate init(
        challenge: WalletAuthenticationChallenge,
        identifier: UUID,
        credentialIdentity: WalletCredentialIdentity
    ) {
        self.challenge = challenge
        self.identifier = identifier
        self.credentialIdentity = credentialIdentity
    }

    func consume(
        authorityID: UUID,
        purpose: WalletAuthenticationChallenge.Purpose
    ) -> Bool {
        consumeCredentialStatus(authorityID: authorityID, purpose: purpose) == .current
    }

    private func consumeCredentialStatus(authorityID: UUID, purpose: WalletAuthenticationChallenge.Purpose) -> WalletCredentialIdentity.Status? {
        guard challenge.authorityID == authorityID, challenge.purpose == purpose else {
            invalidate()
            return nil
        }
        let status = credentialIdentity.status()
        return challenge.consume(self) ? status : nil
    }

    struct ExportCredentialFailure: Error {
        let sourceDigest: Data
        let reason: WalletsManager.Error
    }

    func consumeExport(
        authorityID: UUID,
        walletID: String,
        account: WalletAccountDescriptor?,
        kind: WalletSecretExport,
        validating isCurrent: (WalletSecretExportBinding) -> Bool
    ) throws -> WalletSecretExportBinding? {
        guard case .secretExport(let binding) = challenge.purpose,
              binding.walletID == walletID, binding.account == account, binding.kind == kind,
              let status = consumeCredentialStatus(authorityID: authorityID, purpose: .secretExport(binding)),
              isCurrent(binding) else { return nil }
        switch status {
        case .current: return binding
        case .changed:
            binding.validity.credentialDidChange()
            throw ExportCredentialFailure(sourceDigest: binding.sourceDigest, reason: .keychainAccessFailure)
        case .unavailable: throw ExportCredentialFailure(sourceDigest: binding.sourceDigest, reason: .unreadableBackup)
        }
    }

    func accessSession(
        authorityID: UUID,
        accessClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> WalletAccessSession? {
        try? checkedAccessSession(authorityID: authorityID, accessClock: accessClock)
    }

    func checkedAccessSession(
        authorityID: UUID,
        accessClock: @escaping @Sendable () -> ContinuousClock.Instant
    ) throws -> WalletAccessSession? {
        guard case .walletAccess = challenge.purpose,
              let status = consumeCredentialStatus(authorityID: authorityID, purpose: challenge.purpose) else { return nil }
        if status == .unavailable { throw WalletCredentialError.credentialUnavailable }
        guard status == .current else { return nil }
        return WalletAccessSession(authorityID: authorityID, credentialIdentity: credentialIdentity, clock: accessClock)
    }

    public func invalidate() {
        challenge.invalidate()
    }
}

public final class WalletAccessSession: Sendable {
    private static let inactivityLifetime = Duration.seconds(15 * 60)
    private let authorityID: UUID
    private let credentialIdentity: WalletCredentialIdentity
    private let clock: @Sendable () -> ContinuousClock.Instant
    private struct State {
        var deadline: ContinuousClock.Instant?
        var creationToken: WalletStoreValidity.Token?
        var invalidationObservers = [UUID: @Sendable () -> Void]()

        func activeDeadline(at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
            guard let deadline, now < deadline, creationToken?.credentialIsCurrent != false else { return nil }
            return deadline
        }
    }
    private let state: Mutex<State>

    fileprivate init(
        authorityID: UUID,
        credentialIdentity: WalletCredentialIdentity,
        clock: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.authorityID = authorityID
        self.credentialIdentity = credentialIdentity
        self.clock = clock
        state = Mutex(State(deadline: clock() + Self.inactivityLifetime))
    }

    func validateCredentials(for authorityID: UUID) -> Bool {
        credentialStatus(for: authorityID) == .current
    }

    func bindCreationCredential(_ token: WalletStoreValidity.Token) {
        state.withLock { state in
            if state.deadline != nil, state.creationToken == nil { state.creationToken = token }
        }
    }

    func credentialStatus(for authorityID: UUID) -> WalletCredentialIdentity.Status {
        guard remainingLifetime(for: authorityID) != nil else { return .unavailable }
        let status = credentialIdentity.status()
        if status == .changed {
            invalidate()
            return .changed
        }
        return remainingLifetime(for: authorityID) != nil ? status : .unavailable
    }

    func permitsAuthenticatedPresentation(for authorityID: UUID) -> Bool {
        remainingLifetime(for: authorityID) != nil
    }

    func recordInteraction(for authorityID: UUID) -> Duration? {
        guard self.authorityID == authorityID else { return nil }
        let recorded = state.withLock { state in
            let now = clock()
            guard state.activeDeadline(at: now) != nil else { return false }
            state.deadline = now + Self.inactivityLifetime
            return true
        }
        if !recorded { invalidate() }
        return recorded ? Self.inactivityLifetime : nil
    }

    func remainingLifetime(for authorityID: UUID) -> Duration? {
        guard self.authorityID == authorityID else { return nil }
        return remainingLifetime()
    }

    private func remainingLifetime() -> Duration? {
        let remaining = state.withLock { state -> Duration? in
            let now = clock()
            guard let current = state.activeDeadline(at: now) else { return nil }
            return now.duration(to: current)
        }
        if remaining == nil { invalidate() }
        return remaining
    }

    func observeInvalidation(for authorityID: UUID, _ observer: @escaping @Sendable () -> Void) -> UUID? {
        guard self.authorityID == authorityID else { observer(); return nil }
        let identifier = UUID()
        let installed = state.withLock { state in
            guard state.activeDeadline(at: clock()) != nil else { return false }
            state.invalidationObservers[identifier] = observer
            return true
        }
        guard installed else { invalidate(); observer(); return nil }
        return identifier
    }

    func removeInvalidationObserver(_ identifier: UUID) {
        state.withLock { $0.invalidationObservers[identifier] = nil }
    }

    public func invalidate() {
        let observers = state.withLock { state in
            state.deadline = nil
            state.creationToken = nil
            let observers = Array(state.invalidationObservers.values)
            state.invalidationObservers.removeAll()
            return observers
        }
        for observer in observers { observer() }
    }

    deinit { invalidate() }
}

public enum WalletAuthenticationResult: Sendable {
    case granted(WalletAuthenticationGrant)
    case cancelled
    case failed
    case interactionUnavailable

    public var grant: WalletAuthenticationGrant? {
        guard case .granted(let grant) = self else { return nil }
        return grant
    }
}

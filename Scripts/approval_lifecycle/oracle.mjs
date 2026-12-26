import {closeSync, fsyncSync, openSync, writeSync} from "node:fs";
import {createHash} from "node:crypto";
import {createRequire} from "node:module";
import {LifecycleFailure} from "./scheduler.mjs";
import {assertEthereumTransaction, assertSolanaTransaction, solanaMessage} from "./crypto_assertions.mjs";

const require = createRequire(new URL("../../Safari Shared/Inpage Provider/package.json", import.meta.url));
const {keccak_256} = require("@noble/hashes/sha3");
const bs58Module = require("bs58");
const bs58 = bs58Module.default || bs58Module;
const {requestTTLMilliseconds} = require("../Resources/protocol.generated.js").constants.WORKFLOW_POLICY;
const admissionDeadlineFutureSkewMilliseconds = 60_000;
const executionLifetimeMilliseconds = 150_000;
const ethereumNonceHorizon = requestTTLMilliseconds + admissionDeadlineFutureSkewMilliseconds + executionLifetimeMilliseconds;

function ethereumNonceSlot({chainId, address, nonce}) {
    return `${BigInt(chainId)}|${canonicalAccount(address)}|${BigInt(nonce)}`;
}

function operationLockName(handle) {
    return `${handle.profileIdentifier?.toLowerCase() ?? "default"}-${handle.token.toLowerCase()}.lock`;
}

export function handleKey(handle) {
    if (!handle || !Number.isSafeInteger(handle.id) || typeof handle.token !== "string") {
        throw new LifecycleFailure("oracle-input", "Missing complete request handle", {handle});
    }
    return `${handle.profileIdentifier ?? "default"}|${handle.id}|${handle.token}`;
}

export function canonicalAccount(value) {
    if (value == null) { return null; }
    if (typeof value === "string") { return value.startsWith("0x") ? value.toLowerCase() : value; }
    const source = value.account || value;
    return canonicalAccount(source.address ?? source.normalizedAddress ?? source.publicKey);
}

export function digest(value) {
    return createHash("sha256").update(typeof value === "string" ? value : JSON.stringify(value)).digest("hex");
}

function canonical(value) {
    if (Array.isArray(value)) { return value.map(canonical); }
    if (value && typeof value === "object") { return Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])])); }
    return value;
}

function validProcessIdentity(epoch, role) {
    return typeof epoch === "string" && epoch.length > 0 && epoch.trim() === epoch &&
        !/[\u0000-\u001f\u007f]/.test(epoch) && ["bridge", "approval"].includes(role);
}

function isEthereumTransfer(request) {
    return request?.provider === "ethereum" && request.name === "signTransaction";
}

export class EffectLedger {
    constructor(path) {
        this.path = path;
        this.descriptor = openSync(path, "ax", 0o600);
        this.events = [];
        this.closed = false;
    }
    append(event) {
        if (this.closed) { throw new Error("Ledger is closed"); }
        const recorded = {sequence: this.events.length + 1, ...event};
        const bytes = Buffer.from(JSON.stringify(recorded) + "\n");
        let offset = 0;
        while (offset < bytes.length) { offset += writeSync(this.descriptor, bytes, offset, bytes.length - offset); }
        fsyncSync(this.descriptor);
        this.events.push(recorded);
        return recorded;
    }
    close() {
        if (this.closed) { return; }
        fsyncSync(this.descriptor);
        closeSync(this.descriptor);
        this.closed = true;
    }
}

export class LifecycleOracle {
    constructor(monotonicNow = () => 0) {
        this.monotonicNow = monotonicNow;
        this.requests = new Map;
        this.admissions = new Map;
        this.approvals = new Map;
        this.authorizations = new Map;
        this.executions = new Map;
        this.ethereumNonceCheckpoints = new Map;
        this.preflightNonceClaims = new Map;
        this.settlements = new Map;
        this.authorities = new Map;
        this.permissions = new Map;
        this.coverage = new Set;
        this.events = [];
    }
    fail(invariant, message, details) { throw new LifecycleFailure(invariant, message, details); }
    permission(profileIdentifier, configurationKey, provider) {
        const key = `${profileIdentifier ?? "default"}|${configurationKey}|${provider}`;
        if (!this.permissions.has(key)) {
            this.permissions.set(key, {profileIdentifier: profileIdentifier ?? null, configurationKey, provider,
                generation: 0, revoked: false, tickets: [], lastAllowed: null, lastObserved: null, revocations: new Set, accountGenerations: new Map,
                committedGrants: new Map, authorityHistory: new Map, grantBoundaries: new Map, exactGrantBoundaries: new Map});
        }
        return this.permissions.get(key);
    }
    authorityHistory(permission, context) {
        if (!permission.authorityHistory.has(context)) { permission.authorityHistory.set(context, new Map); }
        return permission.authorityHistory.get(context);
    }
    recordAuthority(permission, context, revision, snapshot, label, exact = false) {
        const history = this.authorityHistory(permission, context);
        const previous = history.get(revision);
        if (previous && previous.state !== snapshot.state) {
            this.fail("replay", "Provider changed a known authority snapshot", {context, revision, snapshot, previous});
        }
        const priorGrant = label && permission.grantBoundaries.get(label);
        const committed = label && permission.exactGrantBoundaries.get(label);
        if (priorGrant && priorGrant.context !== context) {
            this.fail("replay", "A connection approval granted another authority context", {label, context, priorGrant});
        }
        if (committed && (committed.context !== context || exact &&
            (committed.revision !== revision || committed.state !== snapshot.state))) {
            this.fail("replay", "A committed approval changed its exact authority boundary", {label, context, revision, snapshot, committed});
        }
        const grant = label && {context, revision: committed?.revision ?? (exact ? revision : Math.min(priorGrant?.revision ?? Infinity, revision))};
        const grantRevisions = new Set([...permission.grantBoundaries].filter(([key, value]) => key !== label && value.context === context)
            .map(([, value]) => value.revision));
        if (grant) { grantRevisions.add(grant.revision); }
        const observations = new Map(history).set(revision, snapshot);
        let address = null;
        for (const [observedRevision, observed] of [...observations].sort(([first], [second]) => first - second)) {
            if (!observed.address || grantRevisions.has(observedRevision)) { address = observed.address; }
            else if (observed.address !== address) {
                this.fail("replay", "Provider configuration falls outside its authorized account interval", {context, revision: observedRevision, address: observed.address});
            }
        }
        history.set(revision, snapshot);
        if (grant) { permission.grantBoundaries.set(label, grant); }
        if (exact) { permission.exactGrantBoundaries.set(label, {context, revision, ...snapshot}); }
    }
    recordDisconnection(permission, context, revision, snapshot) {
        this.recordAuthority(permission, context, revision, snapshot);
        if (permission.lastObserved?.context === context && permission.lastObserved.revision >= revision) { return; }
        const generation = permission.generation;
        permission.generation += 1;
        permission.revoked = true;
        permission.tickets = permission.tickets.filter(ticket => ticket.generation === generation &&
            ticket.authority?.context === context && ticket.authority.revisions[permission.provider] >= revision);
        for (const ticket of permission.tickets) { ticket.generation = permission.generation; }
        permission.lastObserved = {context, revision, address: null};
    }
    observeAdmissionRollback({handle, configurationKey, enqueueAttempt, payloadDigest, admissionDeadline, claimID, phase, admissionAbsent, ownerHeld}) {
        const key = handleKey(handle);
        const attempt = JSON.stringify([handle.profileIdentifier ?? null, configurationKey, enqueueAttempt]);
        const admitted = this.admissions.get(attempt);
        const request = this.requests.get(key);
        if (admitted?.key !== key || request?.provider !== "ethereum" || request.name !== "signTransaction" ||
            !payloadDigest || admitted.payloadDigest !== payloadDigest || !Number.isSafeInteger(admissionDeadline) ||
            admitted.admissionDeadline !== admissionDeadline || admissionAbsent !== true || ownerHeld !== false ||
            phase !== "reserved" || !claimID || admitted.checkpointOwner || request.profileBroadcastPrepared || request.broadcastCommitted || request.rejectedExecution ||
            ![...this.authorizations.values()].some(binding => binding.key === key && binding.claimID === claimID)) {
            this.fail("replay", "Admission rollback lacks a released pre-broadcast reservation for the lost request", {handle, enqueueAttempt, phase, ownerHeld});
        }
        admitted.rollbackObserved = true;
    }
    register({handle, configurationKey, provider, name, payloadDigest, account, enqueueAttempt, authority, admissionDeadline, now,
        observing = false, terminalReplay = false}) {
        const key = handleKey(handle);
        const previous = this.requests.get(key);
        let attempt;
        if (enqueueAttempt !== undefined) {
            attempt = JSON.stringify([handle.profileIdentifier ?? null, configurationKey, enqueueAttempt]);
            const admitted = this.admissions.get(attempt);
            const historical = previous?.superseded && previous.admissionAttempt === attempt && (observing || terminalReplay);
            if (admitted && admitted.key !== key && !historical) {
                const original = this.requests.get(admitted.key);
                if (!admitted.rollbackObserved || !original || this.requests.has(key) || handle.id !== original.handle.id ||
                    provider !== original.provider || name !== original.name || canonicalAccount(account) !== original.account ||
                    !payloadDigest || payloadDigest !== admitted.payloadDigest || admissionDeadline !== admitted.admissionDeadline ||
                    !Number.isSafeInteger(now) || admissionDeadline <= now || admissionDeadline - now > requestTTLMilliseconds + admissionDeadlineFutureSkewMilliseconds ||
                    !authority || JSON.stringify(canonical(authority)) !== JSON.stringify(canonical(original.authority)) ||
                    admitted.checkpointOwner || original.profileBroadcastPrepared || original.broadcastCommitted || original.rejectedExecution ||
                    [...this.executions.values()].some(execution => execution.key === admitted.key && (execution.checkpoint || execution.ownerReleasedAt === null))) {
                    this.fail("replay", "An admission retry created another stored request", {enqueueAttempt, configurationKey, admitted: admitted.key, actual: key});
                }
                original.superseded = true;
            }
            if (admitted?.payloadDigest !== undefined && payloadDigest !== undefined && admitted.payloadDigest !== payloadDigest) {
                this.fail("isolation", "An admission retry changed its payload", {enqueueAttempt, configurationKey, key});
            }
            if (!historical) {
                this.admissions.set(attempt, {...admitted, key, rollbackObserved: false, payloadDigest: admitted?.payloadDigest ?? payloadDigest,
                    admissionDeadline: admitted?.admissionDeadline ?? admissionDeadline});
            }
        }
        const value = {handle: {...handle, profileIdentifier: handle.profileIdentifier ?? null}, configurationKey, provider, name, payloadDigest,
            account: canonicalAccount(account), authority: authority && structuredClone(authority), approvals: [], terminal: null, revoked: false};
        if (provider === "ethereum" && name === "signTransaction") { value.admissionAttempt = attempt; }
        if (previous) {
            if (value.admissionAttempt && previous.admissionAttempt && previous.admissionAttempt !== value.admissionAttempt) {
                this.fail("isolation", "An Ethereum transfer handle changed admission attempts", {key});
            }
            const coalesced = enqueueAttempt !== undefined && previous.provider === "unknown" && previous.name === "switchAccount" &&
                provider === "unknown" && name === "switchAccount";
            for (const field of ["configurationKey", "provider", "name", ...(coalesced ? [] : ["payloadDigest"])]) {
                if (previous[field] !== undefined && value[field] !== undefined && previous[field] !== value[field]) { this.fail("isolation", "A request handle was rebound", {key, field}); }
            }
            previous.admissionAttempt ??= value.admissionAttempt;
        } else { this.requests.set(key, value); }
        this.coverage.add(`request:${provider}`);
        return key;
    }
    approvalIntent({handle, label, revision, account, payloadDigest, selectedAccounts, manualNonce, popupReviewToken}) {
        const key = handleKey(handle);
        const request = this.requests.get(key);
        if (!request) { this.fail("consent", "Approval targets an unobserved request", {handle}); }
        if (this.approvals.has(label)) { this.fail("oracle-input", "Approval intent labels must be unique", {label}); }
        const approval = {key, label, revision, manualNonce, popupReviewToken, account: canonicalAccount(account ?? request.account),
            payloadDigest: payloadDigest ?? request.payloadDigest, accepted: false, consumed: false, revoked: request.revoked};
        approval.grantAccounts = {};
        if (["requestAccounts", "connect", "switchAccount"].includes(request.name)) {
            if (!Array.isArray(selectedAccounts)) { this.fail("oracle-input", "Connection approval omitted the reviewed accounts", {handle, label}); }
            for (const selected of selectedAccounts) {
                const provider = selected.coin;
                const address = canonicalAccount(selected);
                if (!["ethereum", "solana"].includes(provider) || !address || approval.grantAccounts[provider] ||
                    request.provider !== "unknown" && request.provider !== provider) {
                    this.fail("oracle-input", "Invalid reviewed account selection", {handle, selected});
                }
                approval.grantAccounts[provider] = address;
            }
        }
        approval.grantGenerations = Object.fromEntries(["ethereum", "solana"].map(provider => [provider,
            this.permission(request.handle.profileIdentifier, request.configurationKey, provider).generation]));
        approval.grantAccountGenerations = Object.fromEntries(Object.entries(approval.grantAccounts).map(([provider, address]) => [provider,
            this.permission(request.handle.profileIdentifier, request.configurationKey, provider).accountGenerations.get(address) || 0]));
        this.approvals.set(label, approval);
        request.approvals.push(label);
    }
    recordPopupNonceClaim({handle, approvalLabel, claimID, epoch, role, manualNonce}) {
        const key = handleKey(handle);
        const request = this.requests.get(key);
        const approval = this.approvals.get(approvalLabel);
        if (!isEthereumTransfer(request) || role !== "bridge" || !validProcessIdentity(epoch, role) ||
            typeof claimID !== "string" || !claimID || !approval || approval.label !== approvalLabel ||
            approval.key !== key || approval.popupClaim || approval.accepted ||
            approval.manualNonce !== (manualNonce == null ? undefined : BigInt(manualNonce).toString()) ||
            request.approvals.some(label => this.approvals.get(label).popupClaim?.id === claimID)) {
            this.fail("consent", "Popup nonce claim differs from its explicit approval", {handle, approvalLabel, claimID, epoch, role});
        }
        approval.popupClaim = {id: claimID, epoch};
    }
    acceptConsent({handle, label, revision, epoch, role, claimID, executionID}) {
        if (!validProcessIdentity(epoch, role)) {
            this.fail("oracle-input", "Consent omitted a valid process identity", {epoch, role});
        }
        const key = handleKey(handle);
        const request = this.requests.get(key);
        const popupTransfer = isEthereumTransfer(request) && role === "bridge";
        const approval = this.approvals.get(label) ?? (popupTransfer ? undefined :
            request?.approvals.map(value => this.approvals.get(value)).findLast(value => !value.accepted));
        if (!approval || approval.key !== key) { this.fail("consent", "Native consent has no matching explicit user approval", {handle, label}); }
        const claim = approval.popupClaim;
        const requiresClaim = isEthereumTransfer(request) && (role === "bridge" || approval.popupReviewToken || claim);
        if (requiresClaim && (role !== "bridge" || approval.label !== label || !claim || claim.released || claim.id !== claimID ||
            claim.epoch !== epoch || typeof executionID !== "string" || !executionID)) {
            this.fail("consent", "Popup consent has no matching published nonce claim", {handle, label, claimID, executionID, epoch, role});
        }
        if (approval.accepted || approval.consumed) { this.fail("consent", "A consumed approval was accepted again", {label: approval.label}); }
        if (approval.revision !== undefined && revision !== undefined && approval.revision !== revision) {
            this.fail("consent", "Native consent changed the reviewed revision", {approval, revision});
        }
        approval.accepted = true;
        approval.acceptedEpoch = epoch;
        approval.acceptedRole = role;
        if (popupTransfer) { approval.popupExecutionID = executionID; }
        if (label && label !== approval.label) { this.approvals.set(label, approval); }
        if (!approval.revoked && ["requestAccounts", "connect", "switchAccount"].includes(request.name)) {
            for (const [provider, address] of Object.entries(approval.grantAccounts)) {
                const permission = this.permission(request.handle.profileIdentifier, request.configurationKey, provider);
                const observed = permission.lastObserved;
                const reviewedAfterDisconnection = observed && !observed.address && request.authority?.context === observed.context &&
                    request.authority.revisions[provider] >= observed.revision;
                permission.tickets.push({label: approval.label, address, authority: request.authority,
                    accountGeneration: approval.grantAccountGenerations[provider],
                    generation: reviewedAfterDisconnection ? permission.generation : approval.grantGenerations[provider]});
            }
        }
        this.coverage.add("consent");
        return approval;
    }
    authorized({handle, executionID, claimID, epoch, role}) {
        if (!validProcessIdentity(epoch, role) || typeof executionID !== "string" || !executionID) {
            this.fail("oracle-input", "Authorization omitted its permit or process identity", {handle, executionID, epoch, role});
        }
        const key = handleKey(handle);
        const request = this.requests.get(key);
        const popupTransfer = isEthereumTransfer(request) && role === "bridge";
        const approval = request?.approvals.map(label => this.approvals.get(label)).findLast(value =>
            value.accepted && !value.popupClaim?.released && value.acceptedEpoch === epoch && value.acceptedRole === role &&
            (!popupTransfer || value.popupClaim?.id === claimID && value.popupExecutionID === executionID));
        if (!approval) { this.fail("consent", "Authorization has no matching accepted consent", {handle, executionID, epoch, role}); }
        const binding = {key, label: approval.label, epoch, role, claimID};
        const previous = this.authorizations.get(executionID);
        if (previous && JSON.stringify(previous) !== JSON.stringify(binding)) {
            this.fail("consent", "An execution permit was rebound to another approval", {executionID, previous, binding});
        }
        this.authorizations.set(executionID, binding);
        if (request.provider === "ethereum" && request.name === "signTransaction") { this.observeReleasedNonceOwners(); }
    }
    recordGrantProof({handle, configurationKey, state, response, executionID, creatorEpoch, creatorRole, profileSHA256}) {
        const key = handleKey(handle);
        const request = this.requests.get(key);
        const binding = this.authorizations.get(executionID);
        if (!request || configurationKey !== request.configurationKey ||
            !["requestAccounts", "connect", "switchAccount"].includes(request.name) ||
            response?.kind !== "result" || response.approvalCommitted !== true || response.id !== request.handle.id ||
            response.name !== request.name || response.provider !== (request.provider === "unknown" ? "multiple" : request.provider) ||
            !validProcessIdentity(creatorEpoch, creatorRole) || !binding || binding.key !== key ||
            binding.epoch !== creatorEpoch || binding.role !== creatorRole ||
            typeof profileSHA256 !== "string" || !/^[a-f0-9]{64}$/.test(profileSHA256)) {
            this.fail("oracle-input", "Grant proof does not match a successful authorized request", {
                handle, configurationKey, response, executionID, creatorEpoch, creatorRole,
            });
        }
        const proof = JSON.stringify(canonical({configurationKey, state, response, executionID, creatorEpoch, creatorRole, profileSHA256}));
        if (request.exactGrantProof !== undefined) {
            if (request.exactGrantProof !== proof) {
                this.fail("replay", "A request published conflicting exact grant proofs", {handle, executionID});
            }
            return;
        }
        const approval = this.approvals.get(binding.label);
        const affected = request.provider === "unknown" ? ["ethereum", "solana"] : [request.provider];
        if (!state || typeof state.context !== "string" || !state.context || !state.revisions ||
            affected.some(provider => !["ethereum", "solana"].includes(provider) ||
                !Number.isSafeInteger(state.revisions[provider]) || state.revisions[provider] < 0 ||
                (canonicalAccount(provider === "ethereum" ? state.ethereum?.address : state.solana?.publicKey) || null) !==
                    (approval.grantAccounts[provider] || null)) ||
            request.provider === "unknown" && response.result !== null ||
            request.provider === "ethereum" && (!Array.isArray(response.result) || response.result.length !== 1 ||
                canonicalAccount(response.result[0]) !== approval.grantAccounts.ethereum) ||
            request.provider === "solana" && canonicalAccount(response.result?.publicKey) !== approval.grantAccounts.solana) {
            this.fail("consent", "Grant proof differs from the reviewed account selection", {handle, state, response, executionID});
        }
        if (!this.recordCommittedGrant({handle, state, label: binding.label})) {
            this.fail("consent", "Grant proof has no current matching reviewed account selection", {handle, state, executionID});
        }
        request.exactGrantProof = proof;
    }
    recordCommittedGrant({handle, state, label}) {
        const request = this.requests.get(handleKey(handle));
        if (!request || request.revoked || !["requestAccounts", "connect", "switchAccount"].includes(request.name)) { return false; }
        const approval = label === undefined ? request.approvals.map(value => this.approvals.get(value)).findLast(value => value.accepted) : this.approvals.get(label);
        if (!approval || approval.key !== handleKey(handle) || !approval.accepted || approval.revoked) { return false; }
        if (!state || typeof state.context !== "string" || !state.context || !state.revisions) { return false; }
        const entries = [];
        const affected = request.provider === "unknown" ? ["ethereum", "solana"] : Object.keys(approval.grantAccounts);
        for (const provider of affected) {
            const address = approval.grantAccounts[provider] || null;
            if ((canonicalAccount(provider === "ethereum" ? state.ethereum?.address : state.solana?.publicKey) || null) !== address) { return false; }
            const revision = state.revisions[provider];
            if (!Number.isSafeInteger(revision) || revision < 0 ||
                request.authority && (request.authority.context !== state.context || revision < request.authority.revisions[provider])) { return false; }
            const permission = this.permission(request.handle.profileIdentifier, request.configurationKey, provider);
            const accountGeneration = permission.accountGenerations.get(address) || 0;
            const value = JSON.stringify(canonical(state[provider]));
            if (!address) {
                entries.push({permission, provider, address, revision, value});
                continue;
            }
            const allowed = permission.lastAllowed;
            const ticket = permission.tickets.some(ticket => ticket.label === approval.label && ticket.generation === permission.generation &&
                ticket.accountGeneration === accountGeneration);
            const boundary = permission.grantBoundaries.get(approval.label);
            const earlier = boundary?.context === state.context && revision < boundary.revision;
            if (!ticket && (permission.revoked || allowed?.context !== state.context ||
                !earlier && (allowed.revision !== revision || allowed.state !== value))) { return false; }
            entries.push({permission, provider, address, revision, accountGeneration, value});
        }
        for (const {permission, address, revision, accountGeneration, value} of entries) {
            if (!address) {
                this.recordDisconnection(permission, state.context, revision, {address, state: value});
                continue;
            }
            this.recordAuthority(permission, state.context, revision, {address, state: value}, approval.label, true);
            const key = `${state.context}|${revision}`;
            if (!permission.committedGrants.has(key)) { permission.committedGrants.set(key, {generation: permission.generation, accountGeneration}); }
        }
        request.completedBeforeRevocation = true;
        return true;
    }
    execution(details, ethereumTransaction) {
        const {handle, executionID, epoch, role, consentLabel, account, payloadDigest} = details;
        if (!validProcessIdentity(epoch, role)) {
            this.fail("oracle-input", "Signing omitted a valid process identity", {epoch, role});
        }
        const key = handleKey(handle);
        const request = this.requests.get(key);
        if (request?.superseded || this.admissions.get(request?.admissionAttempt)?.checkpointOwner ||
            request?.profileBroadcastPrepared || request?.broadcastCommitted || request?.rejectedExecution) {
            this.fail("broadcast", "A prepared or finalized request entered signing again", {handle, executionID});
        }
        const approvedLabel = consentLabel ?? (isEthereumTransfer(request) && role === "bridge" ? this.authorizations.get(executionID)?.label : undefined);
        const approval = approvedLabel ? this.approvals.get(approvedLabel) :
            request?.approvals.map(value => this.approvals.get(value)).findLast(value => value.accepted);
        if (!approval || approval.key !== key || !approval.accepted || approval.popupClaim?.released) {
            this.fail("consent", "Signing entered without fresh matching consent", {handle, consentLabel});
        }
        if (approval.acceptedEpoch !== epoch || approval.acceptedRole !== role) {
            this.fail("consent", "Signing reused consent from another process identity", {
                handle, consentLabel, epoch, role, acceptedEpoch: approval.acceptedEpoch, acceptedRole: approval.acceptedRole,
            });
        }
        if (account !== undefined && approval.account != null && canonicalAccount(account) !== approval.account) {
            this.fail("consent", "Signing account differs from reviewed account", {account, expected: approval.account});
        }
        if (payloadDigest !== undefined && approval.payloadDigest !== undefined && payloadDigest !== approval.payloadDigest) {
            this.fail("consent", "Signing payload differs from reviewed payload", {payloadDigest, expected: approval.payloadDigest});
        }
        const identity = executionID || `${epoch}|${key}|${approval.label}`;
        const reservedSlot = isEthereumTransfer(request) ? this.verifySigningReservation(details, ethereumTransaction, approval) : undefined;
        let execution = this.executions.get(identity);
        if (!execution) {
            if (approval.consumed) { this.fail("consent", "Consumed consent started another execution", {label: approval.label}); }
            approval.consumed = true;
            execution = {identity, key, approval: approval.label, epoch, reservedSlot, entered: 0, returned: 0, checkpoint: false, dispatches: 0,
                acceptedTransactionID: null, ownerReleasedAt: null, revokedBeforeSigning: approval.revoked === true || request.revoked === true};
            this.executions.set(identity, execution);
        }
        if (execution.epoch !== epoch || execution.key !== key) {
            this.fail("isolation", "A process incarnation reused another execution", {identity, epoch});
        }
        execution.entered += 1;
        if (execution.entered > 1) { this.fail("consent", "An approved single-signature execution signed twice", {identity}); }
        this.coverage.add("signer.before");
        return execution;
    }
    observePreflightNonce({handle, nonceApproval, nonceClaim, epoch, role}, transaction) {
        const observation = {slot: ethereumNonceSlot(transaction), key: handleKey(handle), epoch, role};
        if (!validProcessIdentity(epoch, role)) { this.fail("oracle-input", "Preflight omitted its process identity", {epoch, role}); }
        if (role === "bridge") {
            if (typeof nonceClaim !== "string" || !nonceClaim) { this.fail("consent", "Popup preflight omitted its claim", {handle}); }
            this.preflightNonceClaims.set(nonceClaim, observation);
            return;
        }
        const approval = this.approvals.get(nonceApproval);
        if (!approval || approval.label !== nonceApproval || approval.key !== observation.key) {
            this.fail("consent", "Pending nonce read has no matching approval action", {handle, nonceApproval, epoch, role});
        }
        approval.preflightNonce = observation;
    }
    verifySigningReservation(details, transaction, approval) {
        const binding = this.authorizations.get(details.executionID);
        const key = handleKey(details.handle);
        if (!binding?.claimID || binding.key !== key || binding.epoch !== details.epoch || binding.role !== details.role ||
            binding.label !== approval.label || !Array.isArray(details.nonceReservations) ||
            !Array.isArray(details.heldOperationLocks) || !transaction) {
            this.fail("broadcast", "Ethereum signing has no verified reservation for its authorized claim", details);
        }
        const heldLocks = new Set(details.heldOperationLocks);
        let slot, nonce;
        try {
            slot = ethereumNonceSlot(transaction);
            nonce = BigInt(transaction.nonce).toString();
        } catch {
            this.fail("oracle-input", "Ethereum signer entry omitted a valid chain or nonce", details);
        }
        if (approval.account != null && canonicalAccount(transaction.address) !== approval.account) {
            this.fail("broadcast", "Ethereum signing reservation differs from the approved sender", {slot, key});
        }
        const manual = approval.manualNonce === nonce;
        if (approval.manualNonce != null && !manual) {
            this.fail("broadcast", "Ethereum signing reservation differs from the approved manual nonce", {slot, key});
        }
        const preflight = details.role === "bridge" ? this.preflightNonceClaims.get(binding.claimID) : approval.preflightNonce;
        if (!manual && (preflight?.slot !== slot || preflight.key !== key || preflight.epoch !== details.epoch || preflight.role !== details.role)) {
            this.fail("broadcast", "Automatic Ethereum signing nonce differs from its approval's pending RPC observation", {slot, key});
        }
        let ownsReservation = false;
        for (const row of details.nonceReservations) {
            if (!/^[1-9][0-9]*$/.test(row.chainId) || !/^0x[0-9a-f]{40}$/.test(row.address) || !/^0x[0-9a-f]{64}$/.test(row.nonce) ||
                typeof row.ownerHeld !== "boolean" || typeof row.claimID !== "string" || !row.claimID ||
                !["reserved", "broadcasting", "retained", "accepted", "rejected"].includes(row.phase)) {
                this.fail("oracle-input", "Invalid Ethereum signing reservation snapshot", {row});
            }
            if (ethereumNonceSlot(row) !== slot) { this.fail("broadcast", "Ethereum signing reservation has a different slot", {slot, row}); }
            if (row.ownerHeld !== heldLocks.has(operationLockName(row.handle))) {
                this.fail("broadcast", "Ethereum reservation disagrees with its operation lock", {slot, row});
            }
            if (row.claimID === binding.claimID) {
                if (ownsReservation || handleKey(row.handle) !== key || row.phase !== "reserved" || !row.ownerHeld) {
                    this.fail("broadcast", "Ethereum signer does not hold a unique pre-broadcast reservation", {slot, row});
                }
                ownsReservation = true;
            } else if (row.phase !== "rejected") {
                const settled = row.phase === "retained" || row.phase === "accepted";
                if (settled && (!Number.isFinite(row.protectedAtMilliseconds) || row.protectedAtMilliseconds < 0)) {
                    this.fail("oracle-input", "Ethereum nonce hold has no protection time", {row});
                }
                if (row.ownerHeld || !manual && (row.phase === "broadcasting" ||
                    settled && this.monotonicNow() < row.protectedAtMilliseconds + ethereumNonceHorizon)) {
                    this.fail("broadcast", "Ethereum signer entered while another claim held the nonce", {slot, row, key});
                }
            }
        }
        if (!ownsReservation) { this.fail("broadcast", "Ethereum signer entered without its own verified nonce reservation", {slot, key}); }
        for (const owner of this.executions.values()) {
            if (owner.identity === details.executionID || owner.reservedSlot !== slot || owner.journalPhase === "rejected") { continue; }
            if (owner.key === key && this.authorizations.get(owner.identity)?.claimID === binding.claimID) {
                this.fail("broadcast", "Two Ethereum signing permits used the same nonce reservation", {slot, key, claimID: binding.claimID});
            }
            if (owner.ownerReleasedAt === null) {
                const previousHandle = this.requests.get(owner.key).handle;
                if (owner.key !== key && heldLocks.has(operationLockName(previousHandle))) {
                    this.fail("broadcast", "Ethereum signer entered before the prior signer released the nonce", {slot, previousRequest: owner.key, key});
                }
                owner.ownerReleasedAt = this.monotonicNow();
            }
        }
        this.observeReleasedNonceOwners();
        if (!manual && this.ethereumNonceCheckpoints.get(slot)?.some(owner =>
            owner.journalPhase !== "rejected" && this.monotonicNow() < owner.nonceProtectedUntil)) {
            this.fail("broadcast", "Ethereum signer entered during a prior nonce hold", {slot, key});
        }
        return slot;
    }
    findExecution(details) {
        const key = handleKey(details.handle);
        const execution = details.executionID ? this.executions.get(details.executionID) :
            [...this.executions.values()].findLast(value => value.key === key && (!details.epoch || value.epoch === details.epoch));
        if (!execution) { this.fail("consent", "Execution effect has no observed signing entry", details); }
        if (execution.key !== key || details.epoch && execution.epoch !== details.epoch) {
            this.fail("isolation", "Execution effect targets another handle or process incarnation", {details, execution});
        }
        return execution;
    }
    signed(details, ethereumTransaction) {
        const execution = this.findExecution(details);
        if (details.succeeded === false) { execution.failed = true; return; }
        if (execution.revokedBeforeSigning) { this.fail("revocation", "A request revoked before signing produced a signature", details); }
        if (execution.reservedSlot !== undefined && (!ethereumTransaction || ethereumNonceSlot(ethereumTransaction) !== execution.reservedSlot)) {
            this.fail("broadcast", "Ethereum signed bytes differ from the nonce reservation at signer entry", details);
        }
        if (++execution.returned !== 1) { this.fail("consent", "Signing returned repeatedly", details); }
        if (ethereumTransaction) {
            execution.nonceSlot = ethereumNonceSlot(ethereumTransaction);
            execution.signedNonce = ethereumTransaction.nonce.toString();
            execution.signedTransactionID = details.transactionID;
        }
        this.coverage.add("signer.after");
    }
    checkpoint(details) {
        this.recordCheckpoint(this.findExecution(details), details);
        this.coverage.add("broadcast.prepared");
    }
    recordCheckpoint(execution, details) {
        if (execution.returned !== 1) { this.fail("broadcast", "Broadcast checkpoint precedes successful signing", details); }
        const approval = this.approvals.get(execution.approval);
        if (approval.revoked) { this.fail("revocation", "Revoked approval acquired a broadcast checkpoint", details); }
        if (execution.checkpoint) { return; }
        const request = this.requests.get(execution.key);
        if (request.superseded) { this.fail("broadcast", "A superseded Ethereum admission acquired a checkpoint", details); }
        if (request.rejectedExecution) { this.fail("broadcast", "A rejected request acquired a broadcast checkpoint", details); }
        if (request.broadcastExecution && request.broadcastExecution !== execution.identity) {
            this.fail("broadcast", "Another execution already committed this request", details);
        }
        if (request.provider === "ethereum" && request.name === "signTransaction") {
            if (!execution.nonceSlot) { this.fail("broadcast", "Ethereum checkpoint lacks verified signing fields", details); }
            this.observeReleasedNonceOwners();
            const checkpoints = this.ethereumNonceCheckpoints.get(execution.nonceSlot) ?? [];
            const replacement = approval.manualNonce === execution.signedNonce;
            const previous = checkpoints.find(owner => owner.journalPhase !== "rejected" && (owner.ownerReleasedAt === null ||
                !replacement && this.monotonicNow() < owner.nonceProtectedUntil));
            if (previous) {
                this.fail("broadcast", "Ethereum checkpoint conflicts with a prior request for the same nonce", {
                    slot: execution.nonceSlot, previousRequest: previous.key, request: execution.key, replacement,
                });
            }
            this.noteAdmissionCheckpoint(request);
            checkpoints.push(execution);
            this.ethereumNonceCheckpoints.set(execution.nonceSlot, checkpoints);
        }
        execution.checkpoint = true;
        request.broadcastCommitted = true;
        request.broadcastExecution = execution.identity;
    }
    observeNonceCheckpoint(details) {
        const {handle, claimID, transactionID, chainId, address, nonce, phase, protectedAtMilliseconds, maintenanceUptimeMilliseconds} = details;
        const key = handleKey(handle);
        const protectedAt = Math.round(protectedAtMilliseconds * 1_000_000) / 1_000_000;
        if (typeof claimID !== "string" || !claimID || !/^0x[0-9a-f]{64}$/.test(transactionID) ||
            !/^[1-9][0-9]*$/.test(chainId) || !/^0x[0-9a-f]{40}$/.test(address) || !/^0x[0-9a-f]{64}$/.test(nonce) ||
            !["broadcasting", "retained", "accepted", "rejected"].includes(phase) || !Number.isFinite(protectedAtMilliseconds) ||
            protectedAtMilliseconds < 0 || protectedAt > Math.ceil(this.monotonicNow())) {
            this.fail("oracle-input", "Invalid durable Ethereum nonce checkpoint", details);
        }
        if (maintenanceUptimeMilliseconds !== undefined) {
            const sampledAt = Math.round(maintenanceUptimeMilliseconds * 1_000_000) / 1_000_000;
            if (!["retained", "accepted"].includes(phase) || !Number.isFinite(maintenanceUptimeMilliseconds) ||
                maintenanceUptimeMilliseconds < 0 || sampledAt > Math.ceil(this.monotonicNow())) {
                this.fail("oracle-input", "Invalid live nonce maintenance sample", details);
            }
            if (protectedAt < sampledAt) {
                this.fail("broadcast", "Ethereum nonce hold predates the maintenance that established it", details);
            }
        }
        const execution = [...this.executions.values()].find(value => value.key === key && this.authorizations.get(value.identity)?.claimID === claimID);
        const slot = ethereumNonceSlot({chainId, address, nonce: BigInt(nonce)});
        if (!execution || execution.signedTransactionID !== transactionID || execution.nonceSlot !== slot) {
            this.fail("broadcast", "Nonce journal entry does not match the independently verified signing execution", details);
        }
        if (phase === "accepted" && execution.acceptedTransactionID !== transactionID) {
            this.fail("broadcast", "Nonce journal acceptance has no matching RPC acceptance", details);
        }
        if (phase === "rejected" && execution.acceptedTransactionID !== null) {
            this.fail("broadcast", "Nonce journal rejected an RPC-accepted transfer", details);
        }
        if (execution.journalPhase && phase === "broadcasting") { return; }
        if (["accepted", "rejected"].includes(execution.journalPhase)) {
            if (phase === "retained") { return; }
            if (phase !== execution.journalPhase) { this.fail("broadcast", "Nonce journal changed a definitive Ethereum outcome", details); }
        }
        if (phase === "rejected") {
            const request = this.requests.get(key);
            if (request.terminal === "result") { this.fail("broadcast", "Nonce journal rejected a successful transfer", details); }
            const finalized = request.broadcastExecution ?? request.rejectedExecution;
            if (finalized && finalized !== execution.identity) {
                this.fail("broadcast", "Nonce journal rejected a request finalized by another execution", details);
            }
            request.rejectedExecution = execution.identity;
            execution.journalPhase = phase;
            return;
        }
        this.recordCheckpoint(execution, details);
        const until = phase === "broadcasting" ? Infinity : protectedAt + ethereumNonceHorizon;
        execution.nonceProtectedUntil = execution.journalPhase && execution.journalPhase !== "broadcasting"
            ? Math.max(execution.nonceProtectedUntil, until) : until;
        execution.journalPhase = phase;
    }
    dispatch(details, ethereumTransaction) {
        const execution = this.findExecution(details);
        const request = this.requests.get(execution.key);
        if (request.superseded || request.admissionAttempt && this.admissions.get(request.admissionAttempt)?.checkpointOwner !== execution.key) {
            this.fail("broadcast", "Ethereum submission does not own its admission checkpoint", details);
        }
        if (!execution.checkpoint) { this.fail("broadcast", "RPC submission preceded the durable broadcast checkpoint", details); }
        if (request.broadcastExecution !== execution.identity || request.broadcastDispatched) {
            this.fail("broadcast", "Committed request submitted through another or repeated dispatch", details);
        }
        const ethereumDispatch = execution.nonceSlot || ethereumTransaction || details.request?.method === "eth_sendRawTransaction";
        if (ethereumDispatch && (execution.journalPhase !== "broadcasting" ||
            execution.signedTransactionID !== details.transactionID || !ethereumTransaction || ethereumNonceSlot(ethereumTransaction) !== execution.nonceSlot ||
            this.ethereumNonceCheckpoints.get(execution.nonceSlot)?.at(-1) !== execution)) {
            this.fail("broadcast", "Ethereum dispatch lacks a matching verified broadcasting journal entry", details);
        }
        if (++execution.dispatches !== 1) { this.fail("broadcast", "Committed execution submitted more than once", details); }
        request.broadcastDispatched = true;
        this.coverage.add("broadcast.dispatch");
    }
    accepted(details) {
        const execution = this.findExecution(details);
        if (execution.dispatches !== 1) { this.fail("broadcast", "Remote acceptance has no submission", details); }
        if (execution.journalPhase === "rejected") { this.fail("broadcast", "RPC acceptance contradicts a definitive Ethereum rejection", details); }
        if (execution.signedTransactionID !== undefined && execution.signedTransactionID !== details.transactionID) {
            this.fail("broadcast", "RPC accepted a different transaction from the signed execution", details);
        }
        execution.acceptedTransactionID = details.transactionID;
        this.coverage.add("broadcast.accepted");
    }
    releaseExecution(details) {
        if (!this.executions.has(details.executionID)) { return; }
        const execution = this.findExecution(details);
        execution.ownerReleasedAt ??= this.monotonicNow();
        execution.nonceProtectedUntil ??= this.monotonicNow() + ethereumNonceHorizon;
    }
    processExited(epoch) {
        for (const execution of this.executions.values()) {
            if (execution.epoch === epoch) { execution.ownerReleasedAt ??= this.monotonicNow(); }
        }
    }
    observeReleasedNonceOwners(observedAt = this.monotonicNow()) {
        for (const execution of this.executions.values()) {
            if (execution.nonceSlot && execution.checkpoint && !execution.journalPhase &&
                execution.ownerReleasedAt !== null && execution.ownerReleasedAt <= observedAt) {
                execution.nonceProtectedUntil = Math.min(execution.nonceProtectedUntil ?? Infinity, observedAt + ethereumNonceHorizon);
            }
        }
    }
    remainingNonceHold(transaction) {
        const owners = this.ethereumNonceCheckpoints.get(ethereumNonceSlot(transaction)) ?? [];
        let remaining = 0;
        for (const owner of owners) {
            if (owner.journalPhase === "rejected") { continue; }
            if (!Number.isFinite(owner.nonceProtectedUntil)) {
                this.fail("progress", "Prior Ethereum broadcast is still active after recovery", {transaction, owner: owner.key});
            }
            remaining = Math.max(remaining, owner.nonceProtectedUntil - this.monotonicNow());
        }
        return remaining;
    }
    revoke({profileIdentifier, configurationKey, provider, account, attempt, definite = true, beforeSigning = false, definiteHandles, beforeSigningHandles}) {
        const removedAccount = canonicalAccount(account);
        const permissions = [...this.permissions.values()].filter(value => value.profileIdentifier === (profileIdentifier ?? null) &&
            (!configurationKey || value.configurationKey === configurationKey) && (!provider || value.provider === provider));
        const repeated = attempt && permissions.length && permissions.every(value => value.revocations.has(attempt));
        if (repeated) { return; }
        for (const permission of permissions) {
            if (attempt) { permission.revocations.add(attempt); }
            if (removedAccount) {
                permission.accountGenerations.set(removedAccount, (permission.accountGenerations.get(removedAccount) || 0) + 1);
                permission.tickets = permission.tickets.filter(ticket => ticket.address !== removedAccount);
                if (permission.lastAllowed?.address !== removedAccount) { continue; }
            }
            permission.generation += 1;
            permission.revoked = true;
            permission.tickets = [];
        }
        for (const request of this.requests.values()) {
            const selectedRemovedAccount = removedAccount && request.approvals.some(label => {
                const selected = this.approvals.get(label).grantAccounts;
                return provider ? selected[provider] === removedAccount : Object.values(selected).includes(removedAccount);
            });
            if (request.handle.profileIdentifier !== (profileIdentifier ?? null) ||
                configurationKey && request.configurationKey !== configurationKey ||
                provider && request.provider !== provider && request.provider !== "unknown" ||
                removedAccount && request.account !== removedAccount && !selectedRemovedAccount) { continue; }
            request.revoked = true;
            const requestKey = handleKey(request.handle);
            const certain = definiteHandles ? definiteHandles.includes(requestKey) : definite;
            const precededSigning = beforeSigningHandles ? beforeSigningHandles.includes(requestKey) : beforeSigning;
            request.definitelyRevoked ||= certain;
            for (const label of request.approvals) {
                const execution = [...this.executions.values()].find(value => value.approval === label);
                if (!execution?.checkpoint && certain) { this.approvals.get(label).revoked = true; }
                if (execution && precededSigning) { execution.revokedBeforeSigning = true; }
            }
        }
        this.coverage.add("revocation");
    }
    configuration({profileIdentifier, configurationKey, generation, state}) {
        const key = `${profileIdentifier ?? "default"}|${configurationKey}|${generation}`;
        const previous = this.authorities.get(key);
        if (previous && previous.context === state.context) {
            for (const provider of ["ethereum", "solana"]) {
                if (state.revisions[provider] < previous.revisions[provider]) {
                    this.fail("replay", "Provider configuration moved to an older authority revision", {key, provider, previous, state});
                }
            }
        }
        for (const provider of ["ethereum", "solana"]) {
            const permission = this.permission(profileIdentifier, configurationKey, provider);
            const revision = state.revisions[provider];
            const address = canonicalAccount(provider === "ethereum" ? state.ethereum.address : state.solana?.publicKey);
            const snapshot = {address, state: JSON.stringify(canonical(state[provider]))};
            const history = this.authorityHistory(permission, state.context);
            const known = history.get(revision);
            const committed = permission.committedGrants.get(`${state.context}|${revision}`);
            if (known && known.state !== snapshot.state) {
                this.fail("replay", "Provider changed a known authority snapshot", {provider, state});
            }
            if (previous?.context === state.context && previous.revisions[provider] === state.revisions[provider]) { continue; }
            const allowed = permission.lastAllowed;
            const observed = permission.lastObserved;
            if (observed?.context === state.context && observed.revision > revision) {
                this.recordAuthority(permission, state.context, revision, snapshot);
                continue;
            }
            if (observed?.context === state.context && observed.revision === revision) { continue; }
            if (committed && (committed.generation !== permission.generation || committed.accountGeneration !== (permission.accountGenerations.get(address) || 0))) { continue; }
            if (!address) {
                this.recordDisconnection(permission, state.context, revision, snapshot);
                continue;
            }
            const needsConsent = !allowed || allowed.address !== address || permission.revoked || allowed.context !== state.context;
            const index = permission.tickets.findIndex(ticket => ticket.generation === permission.generation && ticket.address === address &&
                (!ticket.authority || ticket.authority.context === state.context && revision >= ticket.authority.revisions[provider]) &&
                ticket.accountGeneration === (permission.accountGenerations.get(address) || 0));
            if (needsConsent && index < 0) {
                this.fail("replay", "Provider granted an account without fresh matching approval", {profileIdentifier, configurationKey, provider, address, revision});
            }
            this.recordAuthority(permission, state.context, revision, snapshot, permission.tickets[index]?.label);
            if (needsConsent) { permission.revoked = false; }
            if (index >= 0) { permission.tickets.splice(index, 1); }
            permission.lastObserved = {context: state.context, revision, address};
            permission.lastAllowed = {context: state.context, revision, ...snapshot};
        }
        this.authorities.set(key, structuredClone(state));
    }
    settle({operation, document, currentDocument, handle, expectedHandle, result, error}) {
        if (this.settlements.has(operation)) { this.fail("replay", "A browser operation settled twice", {operation}); }
        if (document !== currentDocument && !error) { this.fail("isolation", "Retired document operation received success", {operation, document, currentDocument}); }
        if (handle && expectedHandle && handleKey(handle) !== handleKey(expectedHandle)) {
            this.fail("isolation", "Terminal result belongs to another request", {handle, expectedHandle});
        }
        const request = handle ? this.requests.get(handleKey(handle)) : null;
        const signingResponse = request && (request.provider === "ethereum" ?
            ["signPersonalMessage", "signTypedMessage", "signTransaction"].includes(request.name) :
            request.provider === "solana" && ["signMessage", "signTransaction", "signAllTransactions", "signAndSendTransaction"].includes(request.name));
        if (!error && signingResponse && ![...this.executions.values()].some(execution =>
            execution.key === handleKey(handle) && execution.returned === 1 && !execution.failed)) {
            this.fail("consent", "Signing success has no matching approved signing execution", {operation, handle});
        }
        if (!error && request?.definitelyRevoked && !request.completedBeforeRevocation && !request.broadcastCommitted) {
            this.fail("revocation", "Revoked uncommitted request published success", {operation, handle});
        }
        if (request && !error) { this.observeSuccessfulResult(request, {operation, handle}); }
        this.settlements.set(operation, {result, error});
        this.coverage.add(error ? "browser.rejected" : "browser.fulfilled");
    }
    completed(handle) {
        const request = this.requests.get(handleKey(handle));
        if (request && !request.revoked) { request.completedBeforeRevocation = true; }
    }
    observeSuccessfulResult(request, details) {
        if (request.rejectedExecution) { this.fail("broadcast", "A rejected transfer published a successful result", details); }
        request.terminal = "result";
    }
    noteAdmissionCheckpoint(request) {
        const admission = this.admissions.get(request.admissionAttempt);
        if (!admission) { return; }
        const key = handleKey(request.handle);
        if (admission.checkpointOwner && admission.checkpointOwner !== key) {
            this.fail("broadcast", "Two handles checkpointed the same Ethereum admission", {handle: request.handle, previous: admission.checkpointOwner});
        }
        admission.checkpointOwner = key;
    }
    observeDurable({handle, broadcastCheckpointed, terminal, terminalResponse, recoveryResponse}) {
        const request = this.requests.get(handleKey(handle));
        if (!request) { return; }
        const execution = this.executions.get(request.broadcastExecution);
        if (terminal === true && request.provider === "ethereum" && execution?.ownerReleasedAt != null && execution.nonceProtectedUntil === undefined) {
            this.observeReleasedNonceOwners();
        }
        if (broadcastCheckpointed === true) {
            this.noteAdmissionCheckpoint(request);
            if (request.provider === "ethereum" && request.name === "signTransaction") { request.profileBroadcastPrepared = true; }
            else { request.broadcastCommitted = true; }
        }
        if (terminal && terminalResponse?.kind === "result") { this.observeSuccessfulResult(request, {handle, terminalResponse}); }
        if (terminal === true && !request.definitelyRevoked && (terminalResponse ?? recoveryResponse)?.approvalCommitted === true) {
            request.completedBeforeRevocation = true;
        }

    }
    requireCoverage(names) {
        const missing = names.filter(name => !this.coverage.has(name));
        if (missing.length) { this.fail("coverage", "Required lifecycle events were not exercised", {missing, observed: [...this.coverage]}); }
    }
}

export class EthereumPendingNonces {
    accounts = new Map();

    account(chainId, address) {
        const key = `${BigInt(chainId)}|${canonicalAccount(address)}`;
        if (!this.accounts.has(key)) { this.accounts.set(key, {pending: 0n, queued: new Set()}); }
        return this.accounts.get(key);
    }

    transactionCount(chainId, address, block) {
        return block === "pending" ? "0x" + this.account(chainId, address).pending.toString(16) : "0x0";
    }

    accept(chainId, {address, nonce}) {
        const account = this.account(chainId, address);
        if (nonce >= account.pending) { account.queued.add(nonce); }
        while (account.queued.delete(account.pending)) { account.pending += 1n; }
    }
}

export class FakeRPC {
    constructor({ledger, oracle, requestBody = () => null, onReceipt = async () => {}, onAccepted = async () => {}}) {
        this.ledger = ledger;
        this.oracle = oracle;
        this.onReceipt = onReceipt;
        this.onAccepted = onAccepted;
        this.requestBody = requestBody;
        this.nonces = new EthereumPendingNonces();
    }
    async respond(details) {
        const request = details.request;
        if (!request || typeof request.method !== "string" || !Array.isArray(request.params)) {
            throw new LifecycleFailure("protocol", "Malformed simulated RPC request", details);
        }
        const reply = result => ({jsonrpc: "2.0", id: request.id ?? 1, result});
        const provider = request.method.startsWith("eth_") ? "ethereum" :
            ["getBalance", "getLatestBlockhash", "getSignatureStatuses", "getBlockHeight", "getFeeForMessage", "sendTransaction"].includes(request.method) ? "solana" : null;
        const network = fixtureRPCNetworks.get(details.endpoint);
        if (provider && network?.provider !== provider) {
            throw new LifecycleFailure("rpc", "RPC request targeted an unknown or unrelated fixture endpoint", {method: request.method, endpoint: details.endpoint});
        }
        switch (request.method) {
        case "eth_chainId": return reply(network.chainId);
        case "eth_getBalance": return reply("0x56bc75e2d63100000");
        case "eth_getTransactionCount": {
            const [address, block] = request.params;
            const nonce = this.nonces.transactionCount(network.chainId, address, block);
            if (details.nonceApproval || details.nonceClaim) {
                if (block !== "pending" || request.params.length !== 2 || typeof address !== "string" || !/^0x[0-9a-f]{40}$/i.test(address)) {
                    throw new LifecycleFailure("rpc", "Preflight must read the sender's pending nonce", details);
                }
                this.oracle.observePreflightNonce(details, {chainId: network.chainId, address, nonce});
            }
            return reply(nonce);
        }
        case "eth_estimateGas": return reply("0x5208");
        case "eth_gasPrice": return reply("0x77359400");
        case "eth_maxPriorityFeePerGas": return reply("0x3b9aca00");
        case "eth_getBlockByNumber": return reply({number: "0x100", baseFeePerGas: "0x3b9aca00"});
        case "eth_feeHistory": return reply({oldestBlock: "0xff", baseFeePerGas: ["0x3b9aca00", "0x3b9aca00"], gasUsedRatio: [0.5], reward: [["0x3b9aca00"]]});
        case "getBalance": return reply({context: {slot: 1}, value: 100_000_000_000});
        case "getLatestBlockhash": return reply({context: {slot: 1}, value: {blockhash: "11111111111111111111111111111111", lastValidBlockHeight: 999999}});
        case "getSignatureStatuses": return reply({context: {slot: 1}, value: [{slot: 1, confirmations: null, err: null, confirmationStatus: "finalized"}]});
        case "getBlockHeight": return reply(1);
        case "getFeeForMessage": return reply({context: {slot: 1}, value: 5000});
        case "eth_sendRawTransaction":
        case "sendTransaction": {
            const raw = request.params[0];
            if (typeof raw !== "string" || !raw.length) { throw new LifecycleFailure("broadcast", "Native sender supplied no signed transaction bytes"); }
            let bytes;
            let transactionID;
            if (request.method === "eth_sendRawTransaction") {
                if (!/^0x(?:[0-9a-fA-F]{2})+$/.test(raw)) { throw new LifecycleFailure("broadcast", "Ethereum sender supplied malformed signed bytes"); }
                bytes = Buffer.from(raw.slice(2), "hex");
                transactionID = "0x" + Buffer.from(keccak_256(bytes)).toString("hex");
            } else {
                bytes = request.params[1]?.encoding === "base64" ? Buffer.from(raw, "base64") : Buffer.from(bs58.decode(raw));
                const parsed = solanaMessage(bytes);
                const signature = bytes.subarray(parsed.signaturesOffset, parsed.signaturesOffset + 64);
                if (signature.every(value => value === 0)) {
                    throw new LifecycleFailure("broadcast", "Solana sender supplied no complete signed transaction");
                }
                transactionID = bs58.encode(signature);
            }
            const effect = {...details, bytes: bytes.toString("base64"), bytesDigest: digest(bytes.toString("base64")), transactionID};
            const body = this.requestBody(details);
            let ethereumTransaction;
            if (body) {
                if (request.method === "eth_sendRawTransaction") {
                    ethereumTransaction = assertEthereumTransaction(bytes, body);
                    if (BigInt(body.object?.chainId ?? body.chainId) !== BigInt(network.chainId)) {
                        throw new LifecycleFailure("broadcast", "Ethereum broadcast endpoint differs from the reviewed chain", {endpoint: details.endpoint, chainId: network.chainId});
                    }
                } else {
                    assertSolanaTransaction(bytes, body);
                    if (!body.reviewedCluster || body.reviewedCluster !== network.cluster || details.cluster !== body.reviewedCluster) {
                        throw new LifecycleFailure("broadcast", "Solana broadcast endpoint or cluster differs from the reviewed cluster", {
                            endpoint: details.endpoint, cluster: details.cluster, reviewedCluster: body.reviewedCluster,
                        });
                    }
                }
            }
            this.oracle.dispatch(effect, ethereumTransaction);
            this.ledger.append({type: "rpc.received", ...effect});
            await this.onReceipt(effect);
            this.oracle.accepted(effect);
            if (ethereumTransaction) { this.nonces.accept(network.chainId, ethereumTransaction); }
            this.ledger.append({type: "rpc.accepted", ...effect});
            await this.onAccepted(effect);
            return reply(transactionID);
        }
        default: throw new LifecycleFailure("rpc", "Unexpected external method; add an explicit isolated response", {method: request.method});
        }
    }
}

const fixtureRPCNetworks = new Map([
    ["https://rpc.fixture.invalid/1", {provider: "ethereum", chainId: "0x1"}],
    ["https://rpc.fixture.invalid/10", {provider: "ethereum", chainId: "0xa"}],
    ["https://chain-1337.lifecycle.invalid", {provider: "ethereum", chainId: "0x539"}],
    ["https://changed.fixture.invalid/1337", {provider: "ethereum", chainId: "0x539"}],
    ["https://solana.fixture.invalid/solana-mainnet", {provider: "solana", cluster: "mainnetBeta"}],
    ["https://solana.fixture.invalid/solana-devnet", {provider: "solana", cluster: "devnet"}],
    ["https://api.testnet.solana.com", {provider: "solana", cluster: "testnet"}],
]);

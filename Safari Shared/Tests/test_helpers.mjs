// ∅ 2026 lil org

export function deferred() {
    let resolve;
    let reject;
    const promise = new Promise((resolvePromise, rejectPromise) => {
        resolve = resolvePromise;
        reject = rejectPromise;
    });
    return { promise, reject, resolve };
}

export function normalized(value) {
    return JSON.parse(JSON.stringify(value));
}

function ethereumNonceRow(execution, transaction) {
    return {handle: execution.handle, claimID: execution.claimID,
        chainId: transaction.chainId.toString(), address: transaction.address.toLowerCase(),
        nonce: "0x" + transaction.nonce.toString(16).padStart(64, "0")};
}

export function ethereumReservationRow(execution, transaction, ownerHeld = true) {
    return {...ethereumNonceRow(execution, transaction), phase: "reserved", protectedAtMilliseconds: 0, ownerHeld};
}

export function heldOperationLocks(...claims) {
    return claims.map(({handle}) => `${handle.profileIdentifier?.toLowerCase() ?? "default"}-${handle.token.toLowerCase()}.lock`);
}

export function ethereumBroadcastRow(execution, transaction, protectedAtMilliseconds = 0) {
    return {...ethereumNonceRow(execution, transaction), transactionID: execution.transactionID,
        phase: "broadcasting", protectedAtMilliseconds};
}

export function nativeResult({id, name, provider, result, approvalCommitted = false}) {
    return {id, name, provider, kind: "result", result, approvalCommitted};
}

export function nativeError({id, name, provider, error, approvalCommitted = false, authorizationFailure = false}) {
    return {id, name, provider, kind: "error", error, approvalCommitted, authorizationFailure};
}

export function nativeAdmissionRejection(id, reason = "busy") {
    return {id, workflowVersion: 4, nativeAdmissionRejected: true, reason, code: -32005, dispatched: false,
        ...(reason === "busy" ? {retryAfterMilliseconds: 500} : {})};
}

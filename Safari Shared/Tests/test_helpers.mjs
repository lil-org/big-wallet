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
    return {id, workflowVersion: 5, nativeAdmissionRejected: true, reason, code: -32005, dispatched: false,
        ...(reason === "busy" ? {retryAfterMilliseconds: 500} : {})};
}

export function popupQueueSnapshot(requests = [], completedResponses = [], tracked) {
    const currentReviewPending = requests.some(request =>
        tracked?.id === request.id && tracked.requestToken === request.requestToken);
    const response = {pendingCount: requests.length, currentReviewPending, completedResponses};
    if (!currentReviewPending && requests.length) { response.currentRequest = requests[0]; }
    return response;
}

export function notificationFixture(initial = [], fallback) {
    const pending = new Map();
    const attempts = [];
    const acknowledged = [];
    let serial = 0;
    function enqueue({configurationKey, token = "00000000-0000-4000-8000-" + String(++serial).padStart(12, "0")}) {
        pending.delete(configurationKey);
        pending.set(configurationKey, {token, attemptedCycles: new Set()});
        return token;
    }
    initial.forEach(enqueue);
    return {
        enqueue, pending, attempts, acknowledged,
        recoveryNative: ({id}) => ({id, active: false, manual: [], completedOrigins: [],
            ...(pending.size ? {hasNotifications: true} : {})}),
        native(message) {
            const {id, subject} = message;
            if (subject === "takeConfigurationNotifications") {
                const notifications = [];
                for (const [configurationKey, item] of [...pending]) {
                    if (item.attemptedCycles.has(message.cycleToken) ||
                        item.attemptedCycles.size && !message.includeRetries) { continue; }
                    attempts.push(item.token);
                    notifications.push({configurationKey, token: item.token});
                    item.attemptedCycles.add(message.cycleToken);
                    pending.delete(configurationKey);
                    if (item.attemptedCycles.size < 3) { pending.set(configurationKey, item); }
                    if (notifications.length === 16) { break; }
                }
                return {id, notifications};
            }
            if (subject === "acknowledgeConfigurationNotifications") {
                acknowledged.push(...message.tokens);
                for (const [key, item] of pending) {
                    if (message.tokens.includes(item.token)) { pending.delete(key); }
                }
                return {id, acknowledged: true};
            }
            if (fallback) { return fallback(message); }
            throw new Error("Unexpected native command " + subject);
        },
    };
}

(function (root, factory) {
    if (typeof module === "object" && module.exports) {
        module.exports = factory(require("./bridge_wire.js"));
    } else {
        root.BigWalletRequestRecovery = factory(root.BigWalletBridgeWire);
    }
})(globalThis, function (wire) {
    "use strict";

    const transportTimeout = 5000;
    const responsePollTimeout = transportTimeout * 4;
    const initialRetryDelay = 500;
    const {requestTTLMilliseconds, responseExpiryMilliseconds} = wire.WORKFLOW_POLICY;

    function initial({message, authority, enqueueAttempt}, {now, elapsed}) {
        const needsEpoch = message.provider === "ethereum" && wire.isBroadcastRequest(message);
        return {
            phase: needsEpoch && !authority.ethereumNonceEpoch ? "awaitingNonceEpoch" : "enqueuing",
            operation: {kind: "idle"},
            message, authority, enqueueAttempt,
            admissionDeadline: now + requestTTLMilliseconds,
            monotonicAdmissionDeadline: elapsed + requestTTLMilliseconds,
            retryDelay: initialRetryDelay,
            enqueueSent: false,
            replayOnly: false,
            draining: false,
        };
    }

    function admissionRemaining(model, {now, elapsed}) {
        return Math.min(model.admissionDeadline - now, model.monotonicAdmissionDeadline - elapsed);
    }

    function recoveryRemaining(model, remaining) {
        return remaining + (model.message.name === "ecRecover" ? 0 : responseExpiryMilliseconds);
    }

    function isSentBroadcast(model) {
        return model.enqueueSent && wire.isBroadcastRequest(model.message);
    }

    function errorResponse(id, provider, name, message = "Failed to communicate with Big Wallet") {
        return {kind: "error", id, provider, name, state: null, error: {code: -32603, message}};
    }

    function terminal(response, id) {
        const decoded = wire.decodePageResponse(response, id);
        if (decoded?.kind === "result" || decoded?.kind === "error") { return decoded; }
        if (wire.isRecord(response) && response.id === id &&
            (response.kind === "result" || response.kind === "error")) {
            return errorResponse(id, response.provider === "solana" ? "solana" : "ethereum",
                typeof response.name === "string" ? response.name : null, "Failed to process provider response");
        }
        return null;
    }

    function deliver(model, response = null, options = {}) {
        const {id, provider, name} = model.message;
        return {
            phase: "delivered", message: {id, provider, name},
            requestToken: model.requestToken, enqueueSent: model.enqueueSent,
            operation: {kind: "deliver", response, unknownSubmission: !response && isSentBroadcast(model), ...options},
        };
    }

    function schedule(model, delay, refreshConfiguration = false) {
        return {...model, operation: {kind: "scheduled", delay, refreshConfiguration}};
    }

    function retryAdmission(model, remaining, retryAfter = 0) {
        if (model.draining || remaining <= 0) { return deliver(model); }
        const delay = Math.min(remaining, Math.max(model.retryDelay, retryAfter));
        return schedule({...model, retryDelay: Math.min(model.retryDelay * 2, 5000)},
            delay, model.phase === "awaitingNonceEpoch");
    }

    function enqueue(model, context) {
        const admission = Math.floor(admissionRemaining(model, context));
        const remaining = recoveryRemaining(model, admission);
        if (remaining <= 0 || (!model.enqueueSent && admission <= 0)) { return deliver(model); }
        const replayOnly = model.replayOnly || admission <= 0;
        const budget = replayOnly ? 0 : admission;
        const {admissionDeadline, authority, message, enqueueAttempt} = model;
        const request = {
            subject: "message-to-wallet", admissionDeadline, authority, message, enqueueAttempt,
            approvalWindow: {deadline: Math.min(admissionDeadline, context.now + budget), remaining: budget},
            ...(replayOnly ? {replayOnly: true} : {}),
            workflowVersion: wire.WORKFLOW_VERSION,
        };
        return {...model, replayOnly, operation: {kind: "enqueue", request,
            previouslySent: model.enqueueSent, timeout: Math.min(transportTimeout, remaining)}};
    }

    function awaitEpoch(model, context) {
        const remaining = admissionRemaining(model, context);
        const configuration = context.configuration;
        if (remaining <= 0 || !configuration || configuration.context !== model.authority.context) { return deliver(model); }
        const {ethereumNonceEpoch} = configuration;
        if (!ethereumNonceEpoch) { return retryAdmission(model, remaining); }
        return enqueue({...model, phase: "enqueuing", retryDelay: initialRetryDelay,
            authority: {...model.authority, ethereumNonceEpoch}}, context);
    }

    function acknowledge(model, response) {
        const {id, provider, name} = model.message;
        return {
            phase: "waiting", message: {id, provider, name},
            operation: {kind: "publish", configuration: response.state},
            admissionDeadline: model.admissionDeadline, monotonicAdmissionDeadline: model.monotonicAdmissionDeadline,
            requestToken: response.requestToken, enqueueSent: true, draining: model.draining,
            approvalPending: response.approvalRequired, expiring: response.approvalRequired && model.replayOnly,
            responseFailureMilliseconds: 0, lastResponseFailureAt: null, pollAgain: false,
        };
    }

    function enqueueReply(model, response, context) {
        const remaining = recoveryRemaining(model, admissionRemaining(model, context));
        if (remaining <= 0) { return deliver(model); }
        const {previouslySent} = model.operation;
        const {id, provider, name} = model.message;
        const rejection = wire.decodeNativeAdmissionRejection(response, id);
        if (rejection) {
            if (previouslySent) { return retryAdmission(model, remaining, rejection.retryAfterMilliseconds); }
            return deliver(model, {...errorResponse(id, provider, name), error: wire.nativeAdmissionError(rejection)});
        }
        if (wire.isNativeEnqueueAcknowledgement(response, id)) { return acknowledge(model, response); }
        const result = wire.hasAdmissionRefusal(response)
            ? wire.decodeAdmissionRefusal("PageAdmissionRefusal", response, model.message)
            : {terminal: terminal(response, id)};
        if (!result?.terminal) { return retryAdmission(model, remaining); }
        const reply = result.terminal;
        return deliver(model, reply, {
            unknownSubmission: previouslySent && Boolean(result.admissionRefusal),
            staleNonceEpoch: result.admissionRefusal === "staleNonceEpoch" ? model.authority.ethereumNonceEpoch : null,
            firstAdmissionError: !previouslySent && wire.isBroadcastRequest(model.message) &&
                reply.provider === provider && reply.name === name && reply.kind === "error",
        });
    }

    function expiryDue(model, context) {
        return model.expiring || (model.approvalPending && admissionRemaining(model, context) < 1);
    }

    function poll(model, context) {
        const expiring = expiryDue(model, context);
        const request = {
            subject: expiring ? "expireResponse" : "getResponse", id: model.message.id,
            requestToken: model.requestToken, workflowVersion: wire.WORKFLOW_VERSION,
        };
        return {...model, expiring, pollAgain: false,
            operation: {kind: "poll", request, startedAt: context.now, timeout: responsePollTimeout}};
    }

    function pollReply(model, response, context) {
        const {id} = model.message;
        const status = wire.decodeMessage("NativeStatus", response);
        const current = status?.id === id ? status : null;
        if (current?.missing) { return deliver(model); }
        const result = terminal(response, id);
        if (result) { return deliver(model, result); }

        // Offset unavailable polls from the native claim observer's one-second storage checks.
        const delay = (context.visible ? 1000 : 5000) + (current?.unavailable ? 250 : 0);
        if (current?.pending) {
            model = {...model, responseFailureMilliseconds: 0, lastResponseFailureAt: null};
            if (!model.expiring && expiryDue(model, context)) { return poll(model, context); }
        } else {
            const since = model.lastResponseFailureAt ?? model.operation.startedAt;
            const failed = model.responseFailureMilliseconds +
                Math.min(Math.max(0, context.now - since), responsePollTimeout + delay);
            if (failed >= responseExpiryMilliseconds) { return deliver(model); }
            model = {...model, responseFailureMilliseconds: failed, lastResponseFailureAt: context.now};
        }
        return model.pollAgain ? poll(model, context) : schedule(model, delay);
    }

    function wake(model, context) {
        if (model.phase === "awaitingNonceEpoch") { return awaitEpoch(model, context); }
        if (model.phase !== "waiting" || model.operation.kind === "publish") { return model; }
        if (model.operation.kind === "poll") { return {...model, pollAgain: true}; }
        return schedule(model, 0);
    }

    function transition(model, event, context) {
        const {phase, operation} = model;
        if (phase === "delivered") { return model; }
        switch (event.type) {
        case "start":
            if (operation.kind !== "idle") { return model; }
            return phase === "awaitingNonceEpoch" ? awaitEpoch(model, context) : enqueue(model, context);
        case "timer":
            if (event.operation !== operation || operation.kind !== "scheduled") { return model; }
            if (phase === "waiting") { return poll(model, context); }
            return phase === "awaitingNonceEpoch" ? awaitEpoch(model, context) : enqueue(model, context);
        case "sent":
            return event.operation === operation && operation.kind === "enqueue" ? {...model, enqueueSent: true} : model;
        case "published":
            if (event.operation !== operation || operation.kind !== "publish") { return model; }
            return model.draining || !model.approvalPending || expiryDue(model, context)
                ? poll(model, context) : schedule(model, 1000);
        case "reply":
            if (event.operation !== operation) { return model; }
            if (operation.kind === "enqueue") { return enqueueReply(model, event.response, context); }
            if (operation.kind === "poll") { return pollReply(model, event.response, context); }
            return model;
        case "wake": return wake(model, context);
        case "replace":
            if (!isSentBroadcast(model)) { return deliver(model); }
            if (phase === "enqueuing" && operation.kind !== "enqueue") { return deliver(model); }
            return wake({...model, draining: true}, context);
        case "fail": return deliver(model);
        default: return model;
        }
    }

    function prepareDelivery(model, delivery) {
        const {message, requestToken, operation} = model;
        const {response, unknownSubmission} = operation;
        const matches = requestToken && response?.provider === message.provider && response.name === message.name;
        const broadcast = wire.isBroadcastRequest(message);
        if (delivery?.response) {
            return {response: delivery.response, unknownSubmission, release: Boolean(matches && response.state && !broadcast)};
        }
        const receipt = matches && broadcast && (response.kind === "error" ||
            (response.approvalCommitted === true && typeof response.result === "string" &&
                (message.provider === "ethereum" ? /^0x[0-9a-f]{64}$/i : /^[1-9A-HJ-NP-Za-km-z]{64,88}$/).test(response.result)));
        if (receipt || operation.firstAdmissionError || (delivery?.replacing && response?.kind === "error")) {
            return {response: {...response, state: null}, unknownSubmission, release: false};
        }
        return {response: errorResponse(message.id, message.provider, message.name),
            unknownSubmission: isSentBroadcast(model), release: false};
    }

    return Object.freeze({
        initial, transition, isSentBroadcast, prepareDelivery, terminal, errorResponse, transportTimeout, responsePollTimeout,
    });
});

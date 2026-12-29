// ∅ 2026 lil org

var bigWalletWire = BigWalletBridgeWire;
var bigWalletRecovery = BigWalletRequestRecovery;
var bigWalletWorkflowVersion = bigWalletWire.WORKFLOW_VERSION;
var bigWalletPageDirection = bigWalletWire.PAGE_TO_CONTENT_DIRECTION;
var bigWalletContentDirection = bigWalletWire.CONTENT_TO_PAGE_DIRECTION;
var bigWalletRequests;
var bigWalletRPCBudget;
var bigWalletDocumentSession;
var bigWalletProviderGeneration;
var bigWalletProviderGenerationSerial;
var bigWalletContentInstalled;
var bigWalletConfigurationState;
var bigWalletConfigurationFlight;
var bigWalletConfigurationRefreshQueued;
var bigWalletConfigurationRefreshSerial;
var bigWalletProviderReplacement;
var bigWalletConfigurationRetryDelays = [1000, 5000];
if (!Number.isSafeInteger(bigWalletConfigurationRefreshSerial)) { bigWalletConfigurationRefreshSerial = 0; }
var bigWalletTransportTimeout = bigWalletRecovery.transportTimeout;
var bigWalletDisconnectTimeout = bigWalletTransportTimeout * 3;
var bigWalletResponsePollTimeout = bigWalletRecovery.responsePollTimeout;
var bigWalletNativeOperationRelayTimeout = 190 * 1000;

if (!(bigWalletRequests instanceof Map)) { bigWalletRequests = new Map; }
if (!bigWalletWire.isMessage("PrivateToken", bigWalletDocumentSession)) {
    bigWalletDocumentSession = bigWalletWire.genPrivateToken();
}
if (!bigWalletRPCBudget) {
    bigWalletRPCBudget = bigWalletWire.createRPCRequestBudget(bigWalletWire.RPC_POLICY.maximumOutstandingPerOrigin);
}
if (!Number.isSafeInteger(bigWalletProviderGenerationSerial)) {
    bigWalletProviderGenerationSerial = 0;
}

if (bigWalletContentInstalled !== true) {
    bigWalletContentInstalled = true;
    const contentBuildVersion = bigWalletWire.BUILD_VERSION;
    const runtimeMessage = bigWalletRuntimeMessage;
    browser.runtime.onMessage.addListener((request, sender, sendResponse) => {
        const senderContext = bigWalletWire.authorizeRuntimeMessage(
            "content", request, sender, browser.runtime
        );
        if (!senderContext) { return false; }
        return runtimeMessage(
            request,
            senderContext,
            sendResponse,
            contentBuildVersion
        );
    });
    window.addEventListener("message", bigWalletPageMessage);
    window.addEventListener(bigWalletWire.PROVIDER_READY_EVENT, bigWalletStartProvider);
    window.addEventListener("focus", bigWalletVisibilityChanged);
    document.addEventListener("visibilitychange", bigWalletVisibilityChanged);
}
if (typeof bigWalletProviderGeneration !== "string" && bigWalletShouldInstallProvider()) {
    window.dispatchEvent(new Event(bigWalletWire.PROVIDER_QUERY_EVENT));
}

function bigWalletStartProvider(event) {
    if (typeof bigWalletProviderGeneration === "string" || !bigWalletShouldInstallProvider()) { return; }
    const serial = event.detail;
    if (!Number.isSafeInteger(serial) || serial < 0 || serial >= Number.MAX_SAFE_INTEGER) { return; }
    // The page can outlive this isolated content script.
    bigWalletProviderGenerationSerial = Math.max(bigWalletProviderGenerationSerial, serial);
    const candidateGeneration = bigWalletNextGeneration();
    bigWalletProviderGeneration = candidateGeneration;
    if (bigWalletInstallProvider(candidateGeneration)) {
        bigWalletLoadConfiguration(candidateGeneration, 0);
    } else {
        bigWalletProviderGeneration = undefined;
    }
}

function bigWalletCurrentIdentity() {
    return bigWalletWire.configurationIdentityForURL(window.location.href);
}

function bigWalletSendRuntimeMessage(request) {
    return browser.runtime.sendMessage({...request, documentSession: bigWalletDocumentSession});
}

function bigWalletNextGeneration() {
    bigWalletProviderGenerationSerial += 1;
    return `inpage:${bigWalletProviderGenerationSerial}:${bigWalletWire.genPrivateToken()}`;
}

function bigWalletMatchesGeneration(value) {
    return typeof value === "string" && value === bigWalletProviderGeneration && !bigWalletProviderReplacement;
}

function bigWalletHasAcceptedConfiguration(generation, configurationKey) {
    return bigWalletConfigurationState?.providerGeneration === generation &&
        bigWalletConfigurationState.configurationKey === configurationKey;
}

function bigWalletPageResponse(response) {
    if (!response.state) { return response; }
    const {ethereum, solana, revisions} = response.state;
    return {...response, state: {
        ethereum: {address: ethereum.address, chainId: ethereum.chainId},
        solana: solana ? {publicKey: solana.publicKey} : null,
        revisions: {ethereum: revisions.ethereum, solana: revisions.solana},
    }};
}

function bigWalletSubmissionUnknownMessage() {
    try {
        const message = browser.i18n.getMessage("transaction_submission_unknown");
        if (message) { return message; }
    } catch {}
    return "Transaction submission status is unknown.";
}

function bigWalletQueueProviderReplacement(configurationKey, generation, chainId) {
    const waiting = new Set([...bigWalletRequests.values()].filter(request => request.generation === generation &&
        request.configurationKey === configurationKey && request.model.phase !== "delivered" &&
        bigWalletRecovery.isSentBroadcast(request.model)));
    const replacement = {token: bigWalletWire.genPrivateToken(), generation, waiting, attempts: 0};
    bigWalletProviderReplacement = replacement;
    // Clear the old generation's cached reads before its verified transfer replies drain.
    const state = {revisions: {ethereum: Number.MAX_SAFE_INTEGER, solana: Number.MAX_SAFE_INTEGER},
        ethereum: {address: "", chainId}, solana: null};
    bigWalletConfigurationState = undefined;
    window.postMessage({direction: bigWalletContentDirection, kind: "response", response: bigWalletPageResponse({kind: "configuration", state}),
        providerGeneration: generation, id: bigWalletWire.genId()}, "*");
    if (waiting.size === 0) {
        Promise.resolve().then(() => bigWalletPostReplacementMarker(replacement));
        return;
    }
    replacement.timer = setTimeout(() => {
        for (const request of waiting) { bigWalletDispatch(request, {type: "fail"}); }
    }, bigWalletResponsePollTimeout);
    for (const request of waiting) { bigWalletDispatch(request, {type: "replace"}); }
}

function bigWalletPostReplacementMarker(replacement) {
    if (bigWalletProviderReplacement !== replacement || replacement.attempts !== 0) { return; }
    // Same-window messages dispatch in order, so the old provider sees the terminal replies first.
    window.postMessage({direction: bigWalletContentDirection, kind: "replaceProvider", token: replacement.token}, "*");
    replacement.timer = setTimeout(() => bigWalletPostReplacementMarker(replacement), bigWalletTransportTimeout);
}

function bigWalletFinishedTransfer(request) {
    const replacement = bigWalletProviderReplacement;
    if (replacement?.waiting.delete(request) && replacement.waiting.size === 0) {
        clearTimeout(replacement.timer);
        Promise.resolve().then(() => bigWalletPostReplacementMarker(replacement));
    }
}

function bigWalletFinishProviderReplacement(replacement) {
    if (bigWalletProviderReplacement !== replacement || bigWalletProviderGeneration !== replacement.generation) { return; }
    clearTimeout(replacement.timer);
    const next = bigWalletNextGeneration();
    replacement.attempts += 1;
    for (const request of bigWalletRequests.values()) { bigWalletDispatch(request, {type: "fail"}); }
    if (!bigWalletInstallProvider(next)) {
        const delay = bigWalletConfigurationRetryDelays[replacement.attempts - 1];
        if (delay !== undefined) {
            replacement.timer = setTimeout(() => bigWalletFinishProviderReplacement(replacement), delay);
        } else {
            replacement.retryOnFocus = true;
        }
        return;
    }
    bigWalletProviderGeneration = next;
    bigWalletProviderReplacement = null;
    void bigWalletLoadConfiguration(next, 0, true);
}

function bigWalletConfigurationDelivery(
    decoded,
    configurationKey,
    providerGeneration,
    terminal,
    fromConfigurationRead = false
) {
    if (!decoded || (terminal
        ? decoded.kind !== "result" && decoded.kind !== "error"
        : decoded.kind !== "configuration")) {
        return null;
    }
    if (bigWalletProviderReplacement?.generation === providerGeneration) { return {replacing: true}; }
    if (decoded.state) {
        const previous = bigWalletConfigurationState;
        if (previous?.providerGeneration === providerGeneration &&
            previous.configurationKey === configurationKey && previous.state.context !== decoded.state.context) {
            bigWalletQueueProviderReplacement(configurationKey, providerGeneration, decoded.state.ethereum.chainId);
            return {replacing: true};
        }
        const current = bigWalletHasAcceptedConfiguration(providerGeneration, configurationKey) &&
            bigWalletConfigurationState.state.context === decoded.state.context ? bigWalletConfigurationState.state : null;
        const {ethereumNonceEpoch, ...configuration} = decoded.state;
        let state = configuration;
        if (current) {
            const ethereum = state.revisions.ethereum >= current.revisions.ethereum;
            const solana = state.revisions.solana >= current.revisions.solana;
            if (state.revisions.ethereum === current.revisions.ethereum &&
                (state.ethereum.address !== current.ethereum.address || state.ethereum.chainId !== current.ethereum.chainId) ||
                state.revisions.solana === current.revisions.solana && state.solana?.publicKey !== current.solana?.publicKey) {
                return null;
            }
            state = {...state, ethereum: ethereum ? state.ethereum : current.ethereum,
                solana: solana ? state.solana : current.solana,
                revisions: {ethereum: Math.max(state.revisions.ethereum, current.revisions.ethereum),
                    solana: Math.max(state.revisions.solana, current.revisions.solana)}};
        }
        const acceptedEpoch = fromConfigurationRead ? ethereumNonceEpoch : current?.ethereumNonceEpoch;
        if (acceptedEpoch) { state.ethereumNonceEpoch = acceptedEpoch; }
        bigWalletConfigurationState = {configurationKey, providerGeneration, state};
        if (fromConfigurationRead && acceptedEpoch) {
            for (const request of bigWalletRequests.values()) {
                if (request.model.phase === "awaitingNonceEpoch") { bigWalletDispatch(request, {type: "wake"}); }
            }
        }
    }
    return {response: decoded, providerGeneration};
}

function bigWalletShouldInstallProvider() {
    const path = window.location.pathname;
    const documentName = document.documentElement?.nodeName?.toLowerCase();
    return (!document.doctype || document.doctype.name === "html") &&
        !/\.(pdf|xml)$/u.test(path) && (!documentName || documentName === "html");
}

function bigWalletInstallProvider(providerGeneration) {
    try {
        // Either world can start first. MAIN cancels the event after installing this generation.
        return !window.dispatchEvent(new CustomEvent(bigWalletWire.INSTALL_PROVIDER_EVENT, {
            cancelable: true,
            detail: providerGeneration,
        }));
    } catch (error) {
        console.error("Big Wallet: failed to install provider", error);
        return false;
    }
}

function bigWalletPageMessage(event) {
    if (event.source === window && bigWalletProviderReplacement?.attempts === 0 &&
        event.data?.direction === bigWalletContentDirection && event.data.kind === "replaceProvider" &&
        event.data.token === bigWalletProviderReplacement.token) {
        bigWalletFinishProviderReplacement(bigWalletProviderReplacement);
        return;
    }
    if (event.source !== window || !bigWalletWire.isRecord(event.data) ||
        event.data.direction !== bigWalletPageDirection) {
        return;
    }
    const envelope = bigWalletWire.decodeMessage("PageToContent", event.data);
    if (!envelope) {
        const {message, kind, providerGeneration: generation} = event.data;
        if (!bigWalletMatchesGeneration(generation) || !bigWalletWire.isRecord(message) ||
            !bigWalletWire.isValidRequestId(message.id)) { return; }
        if (kind === "rpc") {
            bigWalletPostRPC(message.id, undefined, generation);
        } else if (["ethereum", "solana"].includes(message.provider)) {
            if (kind === "request" && typeof message.name === "string") {
                bigWalletDeliverFailure(message, generation);
            } else if (kind === "disconnect") {
                bigWalletPostDisconnect(message, undefined, generation);
            }
        }
        return;
    }
    if (envelope.kind === "rpc") {
        bigWalletRPC(envelope);
    } else if (envelope.kind === "request") {
        bigWalletEnqueue(envelope);
    } else if (envelope.kind === "disconnect") {
        bigWalletDisconnect(envelope);
    }
}

function bigWalletRPC({message, providerGeneration: generation}) {
    if (!bigWalletMatchesGeneration(generation)) {
        bigWalletPostRPC(message.id, bigWalletRecovery.errorResponse(message.id, "ethereum", null), generation);
        return;
    }
    const bytes = bigWalletWire.rpcRequestByteCount(message.body);
    const release = bytes === null ? null : bigWalletRPCBudget.reserve("document", bytes);
    if (!release) {
        bigWalletPostRPC(message.id, {
            ...bigWalletRecovery.errorResponse(message.id, "ethereum", null),
            error: bigWalletWire.rpcAdmissionError(bytes === null ? "request_too_large" : "busy"),
        }, generation);
        return;
    }
    let pending;
    try {
        pending = bigWalletWire.withTimeout(
            bigWalletSendRuntimeMessage({
                subject: "rpc",
                id: message.id,
                chainId: message.chainId,
                body: message.body,
                workflowVersion: bigWalletWorkflowVersion,
            }),
            bigWalletNativeOperationRelayTimeout
        );
    } catch {
        release();
        bigWalletPostRPC(message.id, undefined, generation);
        return;
    }
    Promise.resolve(pending).then(
        response => bigWalletPostRPC(message.id, response, generation),
        () => bigWalletPostRPC(message.id, undefined, generation)
    ).finally(release);
}

function bigWalletPostRPC(id, response, generation) {
    if (bigWalletProviderReplacement?.generation === generation) { response = undefined; }
    window.postMessage({
        direction: bigWalletContentDirection,
        kind: "rpc",
        response: bigWalletPageResponse(bigWalletRecovery.terminal(response, id) || bigWalletRecovery.errorResponse(id, "ethereum", null)),
        id,
        providerGeneration: generation,
    }, "*");
}

function bigWalletEnqueue({message, providerGeneration: generation, observedRevision}) {
    if (!bigWalletMatchesGeneration(generation)) {
        bigWalletDeliverFailure(message, generation);
        return;
    }
    const identity = bigWalletCurrentIdentity();
    if (!identity) {
        bigWalletDeliverFailure(message, generation);
        return;
    }
    const cached = bigWalletConfigurationState;
    if (cached?.providerGeneration !== generation || cached.configurationKey !== identity.configurationKey) {
        bigWalletDeliverFailure(message, generation);
        return;
    }
    const authority = {context: cached.state.context,
        revisions: {...cached.state.revisions, [message.provider]: observedRevision}};
    const key = `${generation}:${message.provider}:${message.id}`;
    const existing = bigWalletRequests.get(key);
    if (existing) { return; }
    if (bigWalletRequests.size >=
        bigWalletWire.WORKFLOW_POLICY.maximumRequestsPerHost) {
        bigWalletDeliverFailure(message, generation);
        return;
    }
    const projection = bigWalletWire.approvalBody(message);
    if (projection.error) {
        window.postMessage({
            direction: bigWalletContentDirection, kind: "response", id: message.id, providerGeneration: generation,
            response: {...bigWalletRecovery.errorResponse(message.id, message.provider, message.name), error: projection.error},
        }, "*");
        return;
    }
    const model = bigWalletRecovery.initial({
        message: {body: projection.body, id: message.id, name: message.name, provider: message.provider},
        authority, enqueueAttempt: bigWalletWire.genPrivateToken(),
    }, {now: Date.now(), elapsed: performance.now()});
    const request = {key, generation, configurationKey: identity.configurationKey, model, timer: null};
    bigWalletRequests.set(key, request);
    bigWalletDispatch(request, {type: "start"});
}

function bigWalletDispatch(request, event) {
    if (bigWalletRequests.get(request.key) !== request) { return; }
    const {generation, configurationKey, model} = request;
    const blocked = bigWalletProviderReplacement && !bigWalletProviderReplacement.waiting.has(request);
    if (blocked && event.type !== "reply" && event.type !== "fail") { return; }
    const configuration = model.phase === "awaitingNonceEpoch" && bigWalletMatchesGeneration(generation) &&
        bigWalletCurrentIdentity()?.configurationKey === configurationKey &&
        bigWalletHasAcceptedConfiguration(generation, configurationKey) ? bigWalletConfigurationState.state : null;
    const next = bigWalletRecovery.transition(model, event, {
        now: Date.now(), elapsed: performance.now(), visible: document.visibilityState === "visible", configuration,
    });
    request.model = next;
    const {operation} = next;
    if (operation === model.operation) { return; }
    clearTimeout(request.timer);
    request.timer = null;

    if (blocked && operation.kind !== "deliver") { return; }
    switch (operation.kind) {
    case "publish":
        bigWalletPublishConfiguration(operation.configuration, configurationKey, generation);
        bigWalletDispatch(request, {type: "published", operation});
        break;
    case "scheduled":
        request.timer = setTimeout(() => bigWalletDispatch(request, {type: "timer", operation}), operation.delay);
        if (operation.refreshConfiguration) { void bigWalletLoadConfiguration(generation, 0); }
        break;
    case "enqueue":
    case "poll":
        void bigWalletSendOperation(request, operation);
        break;
    case "deliver":
        bigWalletDeliver(request);
        break;
    }
}

async function bigWalletSendOperation(request, operation) {
    let response;
    try {
        const pending = bigWalletSendRuntimeMessage(operation.request);
        if (operation.kind === "enqueue") { bigWalletDispatch(request, {type: "sent", operation}); }
        response = await bigWalletWire.withTimeout(pending, operation.timeout);
    } catch {}
    bigWalletDispatch(request, {type: "reply", operation, response});
}

function bigWalletDeliver(request) {
    const {key, generation, configurationKey, model} = request;
    const {message, requestToken, operation} = model;
    const {response, staleNonceEpoch} = operation;
    if (staleNonceEpoch && bigWalletHasAcceptedConfiguration(generation, configurationKey) &&
        bigWalletConfigurationState.state.ethereumNonceEpoch === staleNonceEpoch) {
        delete bigWalletConfigurationState.state.ethereumNonceEpoch;
        if (bigWalletConfigurationFlight) { bigWalletConfigurationRefreshSerial += 1; }
        void bigWalletLoadConfiguration(generation, 0, true);
    }
    const delivery = generation === bigWalletProviderGeneration
        ? bigWalletConfigurationDelivery(response, configurationKey, generation, true)
        : {response};
    const prepared = bigWalletRecovery.prepareDelivery(model, delivery);
    const result = prepared.unknownSubmission
        ? {...prepared.response, error: {code: -32603, message: bigWalletSubmissionUnknownMessage()}}
        : prepared.response;
    window.postMessage({
        direction: bigWalletContentDirection, kind: "response",
        response: bigWalletPageResponse(result), id: message.id,
        providerGeneration: delivery?.providerGeneration || generation,
    }, "*");
    if (prepared.release && generation === bigWalletProviderGeneration) {
        try {
            Promise.resolve(bigWalletSendRuntimeMessage({
                subject: "releaseResponse", id: message.id, requestToken, workflowVersion: bigWalletWorkflowVersion,
            })).catch(() => {});
        } catch {}
    }
    bigWalletRequests.delete(key);
    bigWalletFinishedTransfer(request);
}

function bigWalletDeliverFailure(message, generation) {
    const response = bigWalletRecovery.errorResponse(message.id, message.provider, message.name);
    window.postMessage({
        direction: bigWalletContentDirection,
        kind: "response",
        response,
        id: message.id,
        providerGeneration: generation,
    }, "*");
}

function bigWalletDisconnect({message, providerGeneration: generation, observedRevision}) {
    const identity = bigWalletCurrentIdentity();
    const cached = bigWalletConfigurationState;
    if (!bigWalletMatchesGeneration(generation) || cached?.providerGeneration !== generation ||
        cached.configurationKey !== identity?.configurationKey) {
        bigWalletPostDisconnect(message, undefined, generation);
        return;
    }
    const id = typeof message.id === "undefined" ? bigWalletWire.genId() : message.id;
    const request = {
        subject: "disconnect", id, provider: message.provider,
        attempt: bigWalletWire.genPrivateToken(),
        authority: {context: cached.state.context,
            revisions: {...cached.state.revisions, [message.provider]: observedRevision}},
        workflowVersion: bigWalletWorkflowVersion,
    };
    void (async () => {
        let terminal = null;
        let lostReplies = 0;
        for (;;) {
            let response;
            try { response = await bigWalletWire.withTimeout(bigWalletSendRuntimeMessage(request), bigWalletDisconnectTimeout); } catch {}
            const rejection = bigWalletWire.decodeNativeAdmissionRejection(response, id);
            if (rejection) {
                terminal = lostReplies === 0 ? {
                    ...bigWalletRecovery.errorResponse(id, message.provider, "revokePermissions"),
                    error: bigWalletWire.nativeAdmissionError(rejection),
                } : null;
                break;
            }
            terminal = bigWalletRecovery.terminal(response, id);
            if (!bigWalletMatchesGeneration(generation)) { break; }
            if (!terminal) {
                if (lostReplies++ === 0) { continue; }
                break;
            }
            break;
        }
        bigWalletPostDisconnect({...message, id}, terminal, generation, identity.configurationKey);
    })();
}

function bigWalletPostDisconnect(message, terminal, generation, configurationKey) {
    if (typeof message.id === "undefined") {
        bigWalletLoadConfiguration(bigWalletProviderGeneration, 0);
        return;
    }
    const valid = terminal?.name === "revokePermissions" && terminal.provider === message.provider;
    const prepared = valid ? terminal : bigWalletRecovery.errorResponse(
        message.id, message.provider, "revokePermissions", "Failed to revoke permissions"
    );
    const delivery = generation !== bigWalletProviderGeneration
        ? {response: prepared}
        : bigWalletConfigurationDelivery(
            prepared, configurationKey, generation, true
        );
    const response = delivery?.replacing ? {...prepared, state: null} : delivery?.response || prepared;
    window.postMessage({
        direction: bigWalletContentDirection,
        kind: "response",
        response: bigWalletPageResponse(response),
        id: message.id,
        providerGeneration: delivery?.providerGeneration || generation,
    }, "*");
}

function bigWalletPublishConfiguration(validatedState, configurationKey, generation, fromConfigurationRead = false) {
    if (!bigWalletMatchesGeneration(generation)) { return false; }
    const response = {kind: "configuration", state: validatedState};
    const delivery = bigWalletConfigurationDelivery(response, configurationKey, generation, false, fromConfigurationRead);
    if (delivery?.replacing) { return true; }
    if (!delivery?.response) { return false; }
    window.postMessage({direction: bigWalletContentDirection, kind: "response",
        response: bigWalletPageResponse(delivery.response), id: bigWalletWire.genId(),
        providerGeneration: delivery.providerGeneration}, "*");
    return true;
}

function bigWalletLoadConfiguration(generation, attempt, followup = false) {
    if (!bigWalletMatchesGeneration(generation)) { return Promise.resolve(); }
    if (bigWalletConfigurationFlight) {
        if (!followup) { return bigWalletConfigurationFlight; }
        if (!bigWalletConfigurationRefreshQueued) {
            const refresh = () => {
                bigWalletConfigurationRefreshQueued = null;
                return bigWalletLoadConfiguration(bigWalletProviderGeneration, 0);
            };
            bigWalletConfigurationRefreshQueued = bigWalletConfigurationFlight.then(refresh, refresh);
        }
        return bigWalletConfigurationRefreshQueued;
    }
    if (attempt === 0) { bigWalletConfigurationRefreshSerial += 1; }
    const pending = bigWalletReadConfiguration(generation, attempt, bigWalletConfigurationRefreshSerial);
    bigWalletConfigurationFlight = pending;
    const finish = () => {
        if (bigWalletConfigurationFlight === pending) { bigWalletConfigurationFlight = null; }
    };
    pending.then(finish, finish);
    return pending;
}

async function bigWalletReadConfiguration(generation, attempt, serial) {
    const baseline = bigWalletConfigurationState;
    const identity = bigWalletCurrentIdentity();
    let response;
    try {
        response = await bigWalletWire.withTimeout(bigWalletSendRuntimeMessage({
            subject: "getLatestConfiguration", workflowVersion: bigWalletWorkflowVersion,
        }), bigWalletTransportTimeout);
    } catch {}
    if (!bigWalletMatchesGeneration(generation) || bigWalletConfigurationRefreshSerial !== serial) { return; }
    const decoded = bigWalletWire.decodePageResponse(response);
    if (identity && decoded?.kind === "configuration") {
        if (bigWalletPublishConfiguration(decoded.state, identity.configurationKey, generation, true)) { return true; }
        if (baseline && baseline === bigWalletConfigurationState && !bigWalletConfigurationRefreshQueued) {
            bigWalletQueueProviderReplacement(identity.configurationKey, generation, decoded.state.ethereum.chainId);
            return;
        }
    }
    const unsupported = decoded?.kind === "configurationError" && decoded.error.code === 4200;
    if (!unsupported && attempt < bigWalletConfigurationRetryDelays.length) {
        setTimeout(() => {
            if (bigWalletConfigurationRefreshSerial === serial) { void bigWalletLoadConfiguration(generation, attempt + 1); }
        }, bigWalletConfigurationRetryDelays[attempt]);
        return;
    }
    if (bigWalletHasAcceptedConfiguration(generation, identity?.configurationKey)) { return; }
    window.postMessage({direction: bigWalletContentDirection, kind: "response",
        response: unsupported ? decoded : {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}},
        providerGeneration: generation}, "*");
}

function bigWalletRuntimeMessage(
    request,
    senderContext,
    sendResponse,
    contentBuildVersion
) {

    request = bigWalletWire.decodeMessage(senderContext.kind === "worker" ? "WorkerToContent" : "PopupToContent", request);
    if (!request) { sendResponse(); return true; }
    if (request.subject === "workflowProbe" &&
        typeof contentBuildVersion === "string" &&
        contentBuildVersion.length > 0) {
        sendResponse({
            buildVersion: contentBuildVersion,
            nonce: request.nonce,
            subject: "workflowProbe",
            workflowVersion: bigWalletWorkflowVersion,
        });
        return true;
    }
    if (request.subject === "configurationInvalidated" || request.subject === "responsesReady") {
        const identity = bigWalletCurrentIdentity();
        const generation = bigWalletProviderGeneration;
        if (identity?.configurationKey === request.configurationKey && typeof generation === "string") {
            const refresh = request.subject === "configurationInvalidated"
                ? bigWalletLoadConfiguration(generation, 0, true) : null;
            if (request.subject === "responsesReady" || request.responsesReady) {
                for (const pending of bigWalletRequests.values()) {
                    if (pending.model.phase === "waiting" && pending.configurationKey === identity.configurationKey) {
                        bigWalletDispatch(pending, {type: "wake"});
                    }
                }
            }
            if (refresh) {
                refresh.then(applied => sendResponse(applied === true && bigWalletMatchesGeneration(generation) &&
                    bigWalletCurrentIdentity()?.configurationKey === request.configurationKey), () => sendResponse(false));
                return true;
            }
        }
        sendResponse();
        return true;
    }
    if (request?.subject === bigWalletWire.MANUAL_SWITCH_INTENT_SUBJECT) {
        const identity = bigWalletCurrentIdentity();
        if (request.configurationKey !== identity?.configurationKey ||
            !bigWalletMatchesGeneration(bigWalletProviderGeneration)) {
            sendResponse();
            return true;
        }
        let pending;
        try {
            pending = bigWalletSendRuntimeMessage({
                subject: bigWalletWire.MANUAL_SWITCH_INTENT_SUBJECT,
                workflowVersion: bigWalletWorkflowVersion,
            });
        } catch {
            sendResponse();
            return true;
        }
        Promise.resolve(pending).then(sendResponse, () => sendResponse());
        return true;
    }
    sendResponse();
    return true;
}

function bigWalletVisibilityChanged(event) {
    if (event?.isTrusted === false) { return; }
    if (document.visibilityState !== "visible") { return; }
    if (bigWalletProviderReplacement?.retryOnFocus) {
        bigWalletProviderReplacement.retryOnFocus = false;
        bigWalletProviderReplacement.attempts = 0;
        bigWalletFinishProviderReplacement(bigWalletProviderReplacement);
        return;
    }
    for (const request of bigWalletRequests.values()) {
        if (request.model.phase === "waiting") { bigWalletDispatch(request, {type: "wake"}); }
    }
    const generation = bigWalletProviderGeneration;
    if (bigWalletMatchesGeneration(generation)) {
        void bigWalletLoadConfiguration(generation, 0, true);
    }
}

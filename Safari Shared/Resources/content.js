// ∅ 2026 lil org

var bigWalletWire = BigWalletBridgeWire;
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
var bigWalletTransportTimeout = 5000;
var bigWalletDisconnectTimeout = bigWalletTransportTimeout * 3;
var bigWalletResponsePollTimeout = bigWalletTransportTimeout * 4;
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
        request.configurationKey === configurationKey && !request.delivered && request.enqueueSent && bigWalletWire.isBroadcastRequest(request.message)));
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
        for (const request of waiting) { bigWalletFail(request); }
    }, bigWalletResponsePollTimeout);
    for (const request of waiting) {
        if (request.phase === "waiting") { bigWalletSchedule(request, 0); }
        else if (!request.running) { bigWalletFail(request); }
    }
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
    for (const request of bigWalletRequests.values()) { bigWalletFail(request); }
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
                if (request.phase === "awaitingNonceEpoch") { bigWalletRun(request); }
            }
        }
    }
    return {response: decoded, providerGeneration};
}

function bigWalletErrorResponse(id, provider, name, message = "Failed to communicate with Big Wallet") {
    return {
        kind: "error", id, provider, name, state: null,
        error: {code: -32603, message},
    };
}

function bigWalletTerminal(response, id) {
    const decoded = bigWalletWire.decodePageResponse(response, id);
    if (decoded?.kind === "result" || decoded?.kind === "error") { return decoded; }
    if (bigWalletWire.isRecord(response) && response.id === id &&
        (response.kind === "result" || response.kind === "error")) {
        return bigWalletErrorResponse(id,
            response.provider === "solana" ? "solana" : "ethereum",
            typeof response.name === "string" ? response.name : null,
            "Failed to process provider response");
    }
    return null;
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
        bigWalletPostRPC(message.id, bigWalletErrorResponse(message.id, "ethereum", null), generation);
        return;
    }
    const bytes = bigWalletWire.rpcRequestByteCount(message.body);
    const release = bytes === null ? null : bigWalletRPCBudget.reserve("document", bytes);
    if (!release) {
        bigWalletPostRPC(message.id, {
            ...bigWalletErrorResponse(message.id, "ethereum", null),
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
        response: bigWalletPageResponse(bigWalletTerminal(response, id) || bigWalletErrorResponse(id, "ethereum", null)),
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
    const needsNonceEpoch = message.provider === "ethereum" && bigWalletWire.isBroadcastRequest(message);
    if (needsNonceEpoch && cached.state.ethereumNonceEpoch) {
        authority.ethereumNonceEpoch = cached.state.ethereumNonceEpoch;
    }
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
            response: {...bigWalletErrorResponse(message.id, message.provider, message.name), error: projection.error},
        }, "*");
        return;
    }
    const requestLifetime = bigWalletWire.WORKFLOW_POLICY.requestTTLMilliseconds;
    const admissionDeadline = Date.now() + requestLifetime;
    const state = {
        configurationKey: identity.configurationKey,
        admissionDeadline,
        monotonicAdmissionDeadline: performance.now() + requestLifetime,
        replayOnly: false,
        delivered: false,
        generation,
        key,
        message: {
            body: projection.body,
            id: message.id,
            name: message.name,
            provider: message.provider,
        },
        phase: needsNonceEpoch && !authority.ethereumNonceEpoch ? "awaitingNonceEpoch" : "enqueuing",
        requestToken: null,
        responseFailureMilliseconds: 0,
        lastResponseFailureAt: null,
        enqueueSent: false,
        authority,
        rerunRequested: false,
        retryDelay: 500,
        running: false,
        timer: null,
    };
    state.enqueueAttempt = bigWalletWire.genPrivateToken();
    bigWalletRequests.set(key, state);
    bigWalletRun(state);
}

function bigWalletAdmissionRemaining(state, now = Date.now()) {
    return Math.min(state.admissionDeadline - now, state.monotonicAdmissionDeadline - performance.now());
}

function bigWalletRecoveryRemaining(state, admissionRemaining = bigWalletAdmissionRemaining(state)) {
    return admissionRemaining + (state.message.name === "ecRecover" ? 0 : bigWalletWire.WORKFLOW_POLICY.responseExpiryMilliseconds);
}

function bigWalletRun(state) {
    if (state.delivered || bigWalletRequests.get(state.key) !== state ||
        (bigWalletProviderReplacement && (state.phase !== "waiting" || !bigWalletProviderReplacement.waiting.has(state)))) {
        return;
    }
    if (state.phase === "awaitingNonceEpoch") {
        const remaining = bigWalletAdmissionRemaining(state);
        if (remaining <= 0 || !bigWalletMatchesGeneration(state.generation) ||
            bigWalletCurrentIdentity()?.configurationKey !== state.configurationKey ||
            !bigWalletHasAcceptedConfiguration(state.generation, state.configurationKey) ||
            bigWalletConfigurationState.state.context !== state.authority.context) {
            bigWalletFail(state);
            return;
        }
        const epoch = bigWalletConfigurationState.state.ethereumNonceEpoch;
        if (!epoch) {
            bigWalletSchedule(state, Math.min(state.retryDelay, remaining));
            state.retryDelay = Math.min(state.retryDelay * 2, 5000);
            void bigWalletLoadConfiguration(state.generation, 0);
            return;
        }
        clearTimeout(state.timer);
        state.timer = null;
        state.authority.ethereumNonceEpoch = epoch;
        state.phase = "enqueuing";
        state.retryDelay = 500;
    }
    if (state.phase === "enqueuing" && bigWalletRecoveryRemaining(state) <= 0) {
        bigWalletFail(state);
        return;
    }
    if (state.running) {
        state.rerunRequested = true;
        return;
    }
    state.running = true;
    const operation = state.phase === "enqueuing"
        ? bigWalletSendEnqueue(state)
        : bigWalletReadResponse(state);
    Promise.resolve(operation).finally(() => {
        state.running = false;
        if (state.rerunRequested) {
            state.rerunRequested = false;
            clearTimeout(state.timer);
            state.timer = null;
            bigWalletRun(state);
        }
    });
}

function bigWalletSendAttempt(state, now, budget) {
    return bigWalletSendRuntimeMessage({
        admissionDeadline: state.admissionDeadline,
        approvalWindow: {deadline: Math.min(state.admissionDeadline, now + budget), remaining: budget},
        authority: state.authority,
        subject: "message-to-wallet",
        message: state.message,
        enqueueAttempt: state.enqueueAttempt,
        ...(budget === 0 ? {replayOnly: true} : {}),
        workflowVersion: bigWalletWorkflowVersion,
    });
}

function bigWalletBeginExpiry(state) {
    if (state.expiring || !state.approvalPending || bigWalletAdmissionRemaining(state) >= 1) { return false; }
    state.expiring = true;
    return true;
}

async function bigWalletSendEnqueue(state) {
    const now = Date.now();
    const admissionRemaining = Math.floor(bigWalletAdmissionRemaining(state, now));
    const remaining = bigWalletRecoveryRemaining(state, admissionRemaining);
    if (remaining <= 0 || (!state.enqueueSent && admissionRemaining <= 0)) {
        bigWalletFail(state);
        return;
    }
    const previouslySent = state.enqueueSent;
    if (admissionRemaining <= 0) { state.replayOnly = true; }
    const budget = state.replayOnly ? 0 : admissionRemaining;
    let response;
    try {
        const pending = bigWalletSendAttempt(state, now, budget);
        state.enqueueSent = true;
        response = await bigWalletWire.withTimeout(pending, Math.min(bigWalletTransportTimeout, remaining));
    } catch {}
    if (!bigWalletIsCurrent(state, "enqueuing")) { return; }
    if (bigWalletRecoveryRemaining(state) <= 0) {
        bigWalletFail(state);
        return;
    }
    const rejection = bigWalletWire.decodeNativeAdmissionRejection(response, state.message.id);
    if (rejection) {
        if (!previouslySent) {
            bigWalletDeliver(state, {
                ...bigWalletErrorResponse(state.message.id, state.message.provider, state.message.name),
                error: bigWalletWire.nativeAdmissionError(rejection),
            });
            return;
        }
        bigWalletSchedule(state, Math.max(state.retryDelay, rejection.retryAfterMilliseconds || 0));
        state.retryDelay = Math.min(state.retryDelay * 2, 5000);
        return;
    }
    if (bigWalletWire.isNativeEnqueueAcknowledgement(response, state.message.id)) {
        state.requestToken = response.requestToken;
        state.phase = "waiting";
        state.approvalPending = response.approvalRequired;
        state.expiring = response.approvalRequired && state.replayOnly;
        const {id, provider, name} = state.message;
        state.message = {id, provider, name};
        state.authority = null;
        state.enqueueAttempt = null;
        bigWalletPublishConfiguration(response.state, state.configurationKey, state.generation);
        if (bigWalletIsCurrent(state, "waiting")) {
            bigWalletBeginExpiry(state);
            const immediate = state.expiring || !state.approvalPending || bigWalletProviderReplacement;
            bigWalletSchedule(state, immediate ? 0 : 1000);
        }
        return;
    }
    const delivery = bigWalletWire.hasAdmissionRefusal(response)
        ? bigWalletWire.decodeAdmissionRefusal("PageAdmissionRefusal", response, state.message)
        : {terminal: bigWalletTerminal(response, state.message.id)};
    if (delivery?.terminal) {
        const {admissionRefusal, terminal} = delivery;
        const broadcast = bigWalletWire.isBroadcastRequest(state.message) &&
            terminal.provider === state.message.provider && terminal.name === state.message.name;
        if (admissionRefusal === "staleNonceEpoch" && bigWalletHasAcceptedConfiguration(state.generation, state.configurationKey) &&
            bigWalletConfigurationState.state.ethereumNonceEpoch === state.authority.ethereumNonceEpoch) {
            delete bigWalletConfigurationState.state.ethereumNonceEpoch;
            if (bigWalletConfigurationFlight) { bigWalletConfigurationRefreshSerial += 1; }
            void bigWalletLoadConfiguration(state.generation, 0, true);
        }
        const result = previouslySent && admissionRefusal
            ? {...terminal, error: {code: -32603, message: bigWalletSubmissionUnknownMessage()}}
            : terminal;
        bigWalletDeliver(state, result, broadcast && !previouslySent && terminal.kind === "error");
        return;
    }
    bigWalletSchedule(state, state.retryDelay);
    state.retryDelay = Math.min(state.retryDelay * 2, 5000);
}

async function bigWalletReadResponse(state) {
    const startedAt = Date.now();
    bigWalletBeginExpiry(state);
    let response;
    try {
        response = await bigWalletWire.withTimeout(bigWalletSendRuntimeMessage({
            subject: state.expiring ? "expireResponse" : "getResponse",
            id: state.message.id,
            requestToken: state.requestToken,
            workflowVersion: bigWalletWorkflowVersion,
        }), bigWalletResponsePollTimeout);
    } catch {}
    if (!bigWalletIsCurrent(state, "waiting")) { return; }
    const rejection = bigWalletWire.decodeNativeAdmissionRejection(response, state.message.id);
    if (rejection) {
        bigWalletRetryResponse(state, null, startedAt);
        return;
    }
    const status = bigWalletWire.decodeMessage("NativeStatus", response);
    const correlatedStatus = status?.id === state.message.id ? status : null;
    if (correlatedStatus?.missing === true) {
        bigWalletFail(state);
        return;
    }
    const terminal = bigWalletTerminal(response, state.message.id);
    if (terminal) {
        bigWalletDeliver(state, terminal);
        return;
    }
    bigWalletRetryResponse(state, correlatedStatus, startedAt);
}

function bigWalletRetryResponse(state, status, startedAt) {
    // Avoid repeatedly colliding with the native claim observer's one-second storage checks.
    const retryDelay = (document.visibilityState === "visible" ? 1000 : 5000) + (status?.unavailable ? 250 : 0);
    if (status?.pending) {
        state.responseFailureMilliseconds = 0;
        state.lastResponseFailureAt = null;
        if (bigWalletBeginExpiry(state)) {
            bigWalletSchedule(state, 0);
            return;
        }
    } else {
        const now = Date.now();
        state.responseFailureMilliseconds += Math.min(
            Math.max(0, now - (state.lastResponseFailureAt ?? startedAt)),
            bigWalletResponsePollTimeout + retryDelay
        );
        state.lastResponseFailureAt = now;
        if (state.responseFailureMilliseconds >=
            bigWalletWire.WORKFLOW_POLICY.responseExpiryMilliseconds) {
            bigWalletFail(state);
            return;
        }
    }
    bigWalletSchedule(state, retryDelay);
}

function bigWalletSchedule(state, delay) {
    if (state.phase === "enqueuing") {
        if (bigWalletProviderReplacement?.waiting.has(state)) {
            bigWalletFail(state);
            return;
        }
        const remaining = bigWalletRecoveryRemaining(state);
        if (remaining <= 0) {
            bigWalletFail(state);
            return;
        }
        delay = Math.min(delay, remaining);
    }
    if (delay === 0 && state.running) {
        bigWalletRun(state);
        return;
    }
    clearTimeout(state.timer);
    state.timer = setTimeout(() => {
        state.timer = null;
        bigWalletRun(state);
    }, delay);
}

function bigWalletIsCurrent(state, phase) {
    return !state.delivered && state.phase === phase &&
        bigWalletRequests.get(state.key) === state;
}

function bigWalletDeliver(state, response, firstAdmissionError = false) {
    if (state.delivered || bigWalletRequests.get(state.key) !== state) { return; }
    state.delivered = true;
    state.phase = "delivered";
    clearTimeout(state.timer);
    const delivery = state.generation === bigWalletProviderGeneration
        ? bigWalletConfigurationDelivery(response, state.configurationKey, state.generation, true)
        : {response};
    let prepared = delivery?.response;
    const broadcastReceipt = !prepared && state.requestToken && bigWalletWire.isBroadcastRequest(state.message) &&
        response.provider === state.message.provider && response.name === state.message.name &&
        (response.kind === "error" || (response.approvalCommitted === true && typeof response.result === "string" &&
            (response.provider === "ethereum" ? /^0x[0-9a-f]{64}$/i : /^[1-9A-HJ-NP-Za-km-z]{64,88}$/).test(response.result)));
    if (broadcastReceipt || (!prepared && firstAdmissionError) || (delivery?.replacing && response.kind === "error")) {
        prepared = {...response, state: null};
    }
    prepared ??= bigWalletRequestFailure(state);
    const envelope = {
        direction: bigWalletContentDirection,
        kind: "response",
        response: bigWalletPageResponse(prepared),
        id: state.message.id,
        providerGeneration: delivery?.providerGeneration || state.generation,
    };
    window.postMessage(envelope, "*");
    if (state.requestToken && prepared === response && response.state && !bigWalletWire.isBroadcastRequest(state.message) &&
        response.provider === state.message.provider && response.name === state.message.name &&
        state.generation === bigWalletProviderGeneration) {
        try {
            Promise.resolve(bigWalletSendRuntimeMessage({
                subject: "releaseResponse", id: state.message.id, requestToken: state.requestToken,
                workflowVersion: bigWalletWorkflowVersion,
            })).catch(() => {});
        } catch {}
    }
    bigWalletRequests.delete(state.key);
    bigWalletFinishedTransfer(state);
}

function bigWalletRequestFailure(state) {
    const reason = state.enqueueSent && bigWalletWire.isBroadcastRequest(state.message) ? bigWalletSubmissionUnknownMessage() : undefined;
    return bigWalletErrorResponse(state.message.id, state.message.provider, state.message.name, reason);
}

function bigWalletFail(state) {
    bigWalletDeliver(state, bigWalletRequestFailure(state));
}

function bigWalletDeliverFailure(message, generation) {
    const response = bigWalletErrorResponse(message.id, message.provider, message.name);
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
                    ...bigWalletErrorResponse(id, message.provider, "revokePermissions"),
                    error: bigWalletWire.nativeAdmissionError(rejection),
                } : null;
                break;
            }
            terminal = bigWalletTerminal(response, id);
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
    const prepared = valid ? terminal : bigWalletErrorResponse(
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
                for (const state of bigWalletRequests.values()) {
                    if (state.phase === "waiting" && state.configurationKey === identity.configurationKey) {
                        bigWalletSchedule(state, 0);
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
    for (const state of bigWalletRequests.values()) {
        if (state.phase === "waiting") {
            bigWalletSchedule(state, 0);
        }
    }
    const generation = bigWalletProviderGeneration;
    if (bigWalletMatchesGeneration(generation)) {
        void bigWalletLoadConfiguration(generation, 0, true);
    }
}

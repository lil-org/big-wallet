// ∅ 2026 lil org

importScripts("protocol.generated.js", "bridge_wire.js");

const WIRE = BigWalletBridgeWire;
const WORKFLOW_VERSION = WIRE.WORKFLOW_VERSION;
const APPLICATION_ID = "org.lil.wallet";
const UPDATE_RECOVERY_STORAGE_KEY = "workflowUpdateRecoveryNeeded";
const TRANSPORT_TIMEOUT = 5000;
const TAB_QUERY_TIMEOUT = 1000;
const NATIVE_APPROVAL_TRANSPORT_TIMEOUT = 15 * 1000;
const NATIVE_OPERATION_TIMEOUT = 180 * 1000;
const MANUAL_SWITCH_RECOVERY_ALARM = "manualSwitchRecovery";
const RECOVERY_INTERVAL_MINUTES = 1;
const REQUEST_MAINTENANCE_INTERVAL = 30 * 1000;
const requestMaintenanceTimes = new Map;
const toolbarClicks = new Map;
const rpcBudget = WIRE.createRPCRequestBudget();
let recoveryFlight = null;
let recoveryQueued = false;
let updateRecoveryStorageFlight = Promise.resolve();

const sendNativeMessage = WIRE.createTrustedNativeMessageSender({
    sendRawNativeMessage: message => browser.runtime.sendNativeMessage(APPLICATION_ID, message),
});

function privateBrowsingUnsupportedMessage() {
    try {
        const message = browser.i18n.getMessage("private_browsing_unsupported");
        if (message) { return message; }
    } catch {}
    return "Big Wallet requests are unavailable in Private Browsing.";
}

async function selectedTabIdentity(target) {
    try {
        const tab = await WIRE.withTimeout(browser.tabs.get(target.tabId), TAB_QUERY_TIMEOUT);
        const identity = WIRE.configurationIdentityForURL(tab?.url);
        return tab?.id === target.tabId && tab.incognito === false &&
            identity?.configurationKey === target.configurationKey ? identity : null;
    } catch { return null; }
}

function nativeRequestIdentity(request) {
    return {id: request.id, configurationKey: request.configurationKey,
        requestToken: request.requestToken, workflowVersion: WORKFLOW_VERSION};
}

function pageFailure(id, provider, name, message = "Failed to communicate with Big Wallet", code = -32603) {
    return {kind: "error", id, provider, name, state: null, error: {code, message}};
}

function pageConfigurationFailure() {
    return {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}};
}

function decodedNativeDelivery(response, id) {
    const delivery = WIRE.decodeMessage("NativeDelivery", response);
    if (delivery?.id === id && delivery.response.id === id) {
        return {terminal: delivery.response, state: delivery.state};
    }
    const terminal = WIRE.decodeNativeResponse(response, id);
    return terminal?.kind === "error" ? {terminal, state: null} : null;
}

function pageResponse({terminal, state}) {
    if (terminal.provider === "multiple") {
        return terminal.kind === "error" ? {kind: "configurationError", error: terminal.error}
            : {kind: "configuration", state};
    }
    const base = {id: terminal.id, provider: terminal.provider, name: terminal.name, state};
    return terminal.kind === "error" ? {...base, kind: "error", error: terminal.error}
        : {...base, kind: "result", result: terminal.result, approvalCommitted: terminal.approvalCommitted};
}

async function readNativeConfiguration(configurationKey, nativeContext) {
    const id = WIRE.genId();
    const response = await WIRE.withTimeout(sendNativeMessage({
        subject: "getLatestConfiguration", id, configurationKey, workflowVersion: WORKFLOW_VERSION,
    }, nativeContext), TRANSPORT_TIMEOUT);
    const rejection = WIRE.decodeNativeAdmissionRejection(response, id);
    if (rejection) { return rejection; }
    const decoded = WIRE.decodeMessage("NativeConfigurationReply", response);
    return decoded?.id === id ? decoded.state ?? null : null;
}

async function latestConfiguration(request, nativeContext) {
    if (!nativeContext) { return pageConfigurationFailure(); }
    if (nativeContext.privateBrowsing) {
        return {kind: "configurationError", error: {code: 4200, message: privateBrowsingUnsupportedMessage()}};
    }
    const identity = nativeContext.source === "site" ? nativeContext.site
        : nativeContext.source === "popup" ? await selectedTabIdentity(request.target) : null;
    if (!identity) { return pageConfigurationFailure(); }
    try {
        const state = await readNativeConfiguration(identity.configurationKey, nativeContext);
        if (state?.nativeAdmissionRejected) {
            return {kind: "configurationError", error: WIRE.nativeAdmissionError(state)};
        }
        return state ? {kind: "configuration", state} : pageConfigurationFailure();
    } catch { return pageConfigurationFailure(); }
}

async function handleDappRequest(request, nativeContext) {
    const message = request.message;
    const identity = nativeContext?.source === "site" ? nativeContext.site : null;
    if (!identity || !["ethereum", "solana"].includes(message.provider)) {
        return pageFailure(message.id, message.provider, message.name);
    }
    if (nativeContext.privateBrowsing) {
        return pageFailure(message.id, message.provider, message.name, privateBrowsingUnsupportedMessage(), 4200);
    }
    if (message.provider === "solana") {
        const params = message.body.object.params;
        const onlyIfTrusted = WIRE.isRecord(params) ? params.onlyIfTrusted : undefined;
        if (onlyIfTrusted !== undefined && typeof onlyIfTrusted !== "boolean") {
            return pageFailure(message.id, message.provider, message.name, "onlyIfTrusted must be a boolean", -32602);
        }
    }
    const response = await sendNativeAdmission({
        ...message, ...identity, authority: request.authority,
        admissionDeadline: request.admissionDeadline, enqueueAttempt: request.enqueueAttempt,
        approvalWindow: request.approvalWindow,
        replayOnly: request.replayOnly === true,
        workflowVersion: WORKFLOW_VERSION,
    }, nativeContext);
    const rejection = WIRE.decodeNativeAdmissionRejection(response, message.id);
    if (rejection) { return rejection; }
    if (WIRE.isNativeEnqueueAcknowledgement(response, message.id)) {
        if (response.approvalRequired) { notifyPendingRequestAvailable(); cuePopup(); }
        return response;
    }
    const refusal = response?.admissionRefusal;
    if (refusal !== undefined && (!WIRE.hasExactKeys(response, ["admissionRefusal", "reply"]) ||
        !["expired", "unauthorized", "staleNonceEpoch"].includes(refusal))) { return undefined; }
    const delivery = decodedNativeDelivery(refusal ? response.reply : response, message.id);
    if (!delivery) { return undefined; }
    if (refusal) {
        const {terminal, state} = delivery;
        const ethereum = message.provider === "ethereum" && message.name === "signTransaction";
        const solana = message.provider === "solana" && message.name === "signAndSendTransaction";
        if (!(ethereum || solana) || terminal.provider !== message.provider || terminal.name !== message.name ||
            terminal.kind !== "error" || terminal.approvalCommitted || terminal.authorizationFailure ||
            (refusal === "expired") !== (state === null) || (refusal === "staleNonceEpoch" && !ethereum)) { return undefined; }
    }
    if (delivery.state) { void broadcastConfigurationInvalidated(identity.configurationKey); }
    const reply = pageResponse(delivery);
    return refusal ? {admissionRefusal: refusal, reply} : reply;
}

async function handleGetResponse(request, nativeContext) {
    if (nativeContext?.source !== "site" || nativeContext.privateBrowsing) { return undefined; }
    request = {...request, configurationKey: nativeContext.site.configurationKey};
    const now = Date.now();
    const maintain = now >= (requestMaintenanceTimes.get(request.requestToken) ?? 0);
    if (maintain) {
        requestMaintenanceTimes.delete(request.requestToken);
        requestMaintenanceTimes.set(request.requestToken, now + REQUEST_MAINTENANCE_INTERVAL);
        if (requestMaintenanceTimes.size > WIRE.WORKFLOW_POLICY.maximumRetainedRequests) {
            requestMaintenanceTimes.delete(requestMaintenanceTimes.keys().next().value);
        }
    }
    const completed = await consumeStoredResponse(request, nativeContext, maintain ? "interactive" : "none");
    return completed?.rejection || (completed?.delivery ? pageResponse(completed.delivery) : completed?.status);
}

async function acknowledgeCompletedResponse(request, nativeContext) {
    const response = await WIRE.withTimeout(sendNativeMessage({
        ...nativeRequestIdentity(request), subject: "acknowledgeResponse",
    }, nativeContext), TRANSPORT_TIMEOUT);
    return WIRE.decodeNativeAdmissionRejection(response, request.id) ||
        (WIRE.isMessage("NativeAcknowledgementReply", response) && response.id === request.id &&
            (response.acknowledged === true || response.missing === true));
}

function isBroadcastReceipt(receipt) {
    const ethereum = receipt?.provider === "ethereum" && receipt.name === "signTransaction";
    const solana = receipt?.provider === "solana" && receipt.name === "signAndSendTransaction";
    if (!ethereum && !solana) { return false; }
    if (receipt.kind === "error") {
        const hashlessUnknown = ethereum && receipt.error.code === -32603 && receipt.error.data === undefined;
        return !receipt.authorizationFailure && (receipt.approvalCommitted || hashlessUnknown);
    }
    return receipt.approvalCommitted && typeof receipt.result === "string" &&
        (ethereum ? /^0x[0-9a-f]{64}$/i : /^[1-9A-HJ-NP-Za-km-z]{64,88}$/).test(receipt.result);
}

async function pollStoredResponse(request, nativeContext, maintenance) {
    const response = await WIRE.withTimeout(sendNativeMessage({
        ...nativeRequestIdentity(request), subject: "pollResponse", maintenance,
    }, nativeContext), TRANSPORT_TIMEOUT);
    const rejection = WIRE.decodeNativeAdmissionRejection(response, request.id);
    if (rejection) { return {rejection}; }
    const reply = WIRE.decodeMessage("NativeResponsePollReply", response);
    if (!reply && nativeContext.source === "site") {
        const terminal = WIRE.decodeNativeResponse(response, request.id);
        if (terminal?.provider === "ethereum" && isBroadcastReceipt(terminal)) {
            return {delivery: {terminal, state: null}};
        }
    }
    if (reply?.id !== request.id) { return undefined; }
    if (!reply.response) { return {status: reply}; }
    if (reply.response.id !== request.id) { return undefined; }
    return {delivery: {terminal: reply.response, state: reply.state}};
}

async function markBroadcastSeen(request, nativeContext) {
    const acknowledge = () => acknowledgeCompletedResponse(request, nativeContext).catch(() => false);
    const result = await acknowledge();
    if (result !== true) {
        setTimeout(acknowledge, Math.max(REQUEST_MAINTENANCE_INTERVAL, result?.retryAfterMilliseconds || 0));
    }
}

async function consumeStoredResponse(request, nativeContext, maintenance = "none") {
    const polled = await pollStoredResponse(request, nativeContext, maintenance);
    if (!polled?.delivery?.state) { return polled; }
    const terminal = polled.delivery.terminal;
    if (nativeContext.source === "site" && isBroadcastReceipt(terminal)) {
        void markBroadcastSeen(request, nativeContext);
        void broadcastConfigurationInvalidated(request.configurationKey);
        return terminal.approvalCommitted ? polled : {delivery: {terminal, state: null}};
    }
    const acknowledged = await acknowledgeCompletedResponse(request, nativeContext);
    if (acknowledged?.nativeAdmissionRejected) { return {rejection: acknowledged}; }
    if (!acknowledged) { return; }
    await broadcastConfigurationInvalidated(request.configurationKey);
    return polled;
}

async function applyCompletedResponse(request, nativeContext) {
    if (nativeContext?.source !== "popup" || nativeContext.privateBrowsing ||
        WIRE.configurationIdentityForURL(request.configurationKey)?.configurationKey !== request.configurationKey) { return undefined; }
    const completed = await consumeStoredResponse(request, nativeContext);
    return completed?.rejection || (completed?.delivery ? {applied: true}
        : completed?.status?.missing ? completed.status : undefined);
}

async function disconnect(request, nativeContext) {
    if (nativeContext?.source !== "site" || nativeContext.privateBrowsing) { return undefined; }
    const configurationKey = nativeContext.site.configurationKey;
    const response = await WIRE.withTimeout(sendNativeMessage({
        subject: "disconnect", id: request.id, provider: request.provider,
        configurationKey, attempt: request.attempt, authority: request.authority,
        workflowVersion: WORKFLOW_VERSION,
    }, nativeContext), TRANSPORT_TIMEOUT);
    const rejection = WIRE.decodeNativeAdmissionRejection(response, request.id);
    if (rejection) { return rejection; }
    const decoded = WIRE.decodeMessage("NativeDisconnectReply", response);
    const state = decoded?.state;
    if (decoded?.id !== request.id || !state) { return pageFailure(request.id, request.provider, "revokePermissions"); }
    if (decoded.revoked === true) {
        await broadcastConfigurationInvalidated(configurationKey);
        return {id: request.id, provider: request.provider, name: "revokePermissions",
            kind: "result", result: null, approvalCommitted: false, state};
    }
    if (decoded.stale === true) {
        return {...pageFailure(request.id, request.provider, "revokePermissions", "Authorization changed while the request was pending", 4100), state};
    }
    return pageFailure(request.id, request.provider, "revokePermissions");
}

async function handleRPC(request, nativeContext) {
    if (nativeContext?.source !== "site" || nativeContext.privateBrowsing) {
        return pageFailure(request?.id, "ethereum", null);
    }
    const bytes = WIRE.rpcRequestByteCount(request.body);
    const release = bytes === null ? null : rpcBudget.reserve(nativeContext.site.configurationKey, bytes);
    if (!release) {
        return {...pageFailure(request.id, "ethereum", null),
            error: WIRE.rpcAdmissionError(bytes === null ? "request_too_large" : "busy")};
    }
    try {
        const response = await WIRE.withTimeout(sendNativeMessage({
            subject: request.subject, id: request.id, chainId: request.chainId,
            body: request.body, workflowVersion: request.workflowVersion,
        }, nativeContext), NATIVE_OPERATION_TIMEOUT);
        const rejection = WIRE.decodeNativeAdmissionRejection(response, request.id);
        if (rejection) {
            return {...pageFailure(request.id, "ethereum", null), error: WIRE.nativeAdmissionError(rejection)};
        }
        if (!WIRE.isCorrelatedRPCResponse(response, request.id)) { return pageFailure(request.id, "ethereum", null); }
        const base = {id: request.id, provider: "ethereum", name: null, state: null};
        if (Object.prototype.hasOwnProperty.call(response, "error")) {
            if (Object.prototype.hasOwnProperty.call(response, "result")) { return pageFailure(request.id, "ethereum", null); }
            const raw = response.error;
            return WIRE.decodePageResponse({...base, kind: "error", error: {
                code: Number.isFinite(raw?.code) ? raw.code : -32603,
                message: typeof raw?.message === "string" ? raw.message : typeof raw === "string" ? raw : "Failed to process RPC response",
                ...(raw && typeof raw === "object" && Object.prototype.hasOwnProperty.call(raw, "data") ? {data: raw.data} : {}),
            }}, request.id) || pageFailure(request.id, "ethereum", null);
        }
        return WIRE.decodePageResponse({...base, kind: "result", result: response.result, approvalCommitted: false}, request.id)
            || pageFailure(request.id, "ethereum", null);
    } catch { return pageFailure(request.id, "ethereum", null); }
    finally { release(); }
}

async function ensureRecoveryAlarm() {
    const context = WIRE.workerNativeContext(browser.extension?.inIncognitoContext);
    if (!context || context.privateBrowsing) { return; }
    try {
        const alarm = await WIRE.withTimeout(
            browser.alarms.get(MANUAL_SWITCH_RECOVERY_ALARM), TRANSPORT_TIMEOUT
        );
        if (alarm?.periodInMinutes === RECOVERY_INTERVAL_MINUTES && Number.isFinite(alarm.scheduledTime) &&
            alarm.scheduledTime <= Date.now() + RECOVERY_INTERVAL_MINUTES * 60 * 1000) { return; }
        await WIRE.withTimeout(browser.alarms.create(MANUAL_SWITCH_RECOVERY_ALARM, {
            delayInMinutes: RECOVERY_INTERVAL_MINUTES, periodInMinutes: RECOVERY_INTERVAL_MINUTES,
        }), TRANSPORT_TIMEOUT);
    } catch {}
}

async function sendNativeAdmission(message, nativeContext, timeout = TRANSPORT_TIMEOUT) {
    void ensureRecoveryAlarm();
    try {
        return await WIRE.withTimeout(sendNativeMessage(message, nativeContext), timeout);
    } finally {
        void recoverRequests().catch(() => {});
    }
}

function validRecoveryRequest(request) {
    return WIRE.configurationIdentityForURL(request.configurationKey)?.configurationKey === request.configurationKey;
}

function recoverRequests() {
    const nativeContext = WIRE.workerNativeContext(browser.extension?.inIncognitoContext);
    if (!nativeContext || nativeContext.privateBrowsing) { return Promise.resolve(); }
    if (recoveryFlight) { recoveryQueued = true; return recoveryFlight; }
    const pending = (async () => {
        void ensureRecoveryAlarm();
        const id = WIRE.genId();
        const rawResponse = await WIRE.withTimeout(sendNativeMessage({
            subject: "getRecoveryRequests", id, workflowVersion: WORKFLOW_VERSION,
        }, nativeContext), TRANSPORT_TIMEOUT);
        const response = WIRE.decodeMessage("NativeRecoveryReply", rawResponse);
        if (response?.id !== id || !response.requests?.every(validRecoveryRequest)) { return; }
        let activeCount = response.requests.filter(request => request.state !== "completed").length;
        const ready = [];
        for (const request of response.requests) {
            try {
                if (request.state !== "completed" || request.manual) {
                    const polled = await pollStoredResponse(request, nativeContext, request.state === "completed" ? "none" : "quiet");
                    if (request.state !== "completed" && (polled?.delivery || polled?.status?.missing === true)) {
                        activeCount -= 1;
                    }
                    if (!polled?.delivery) { continue; }
                    if (request.manual) {
                        await broadcastConfigurationInvalidated(request.configurationKey);
                        await acknowledgeCompletedResponse(request, nativeContext);
                        continue;
                    }
                }
                await broadcastConfigurationInvalidated(request.configurationKey);
                ready.push(request.id);
            } catch {}
        }
        if (ready.length) { await sendResponseReady({subject: "responseReady", ids: ready, workflowVersion: WORKFLOW_VERSION}); }
        if (hasConfiguredPopup()) {
            Promise.resolve(setPendingBadge(activeCount > 0 || response.hasDeferredRequests === true)).catch(() => {});
        }
    })();
    recoveryFlight = pending;
    const clear = () => {
        if (recoveryFlight === pending) { recoveryFlight = null; }
        if (recoveryQueued) { recoveryQueued = false; void recoverRequests().catch(() => {}); }
    };
    pending.then(clear, clear);
    return pending;
}

function beginManualSwitch(identity, nativeContext, isCurrent = () => true) {
    const pending = (async () => {
        if (!isCurrent()) { return undefined; }
        let state = await readNativeConfiguration(identity.configurationKey, nativeContext);
        if (!isCurrent()) { return undefined; }
        if (!state) { return undefined; }
        if (state.nativeAdmissionRejected) { return state; }
        const admissionDeadline = Date.now() + WIRE.WORKFLOW_POLICY.requestTTLMilliseconds;
        let completionDrainUsed = false;
        let previousID = 0;
        for (let attempt = 0; attempt < 2; attempt += 1) {
            if (!isCurrent() || Date.now() >= admissionDeadline) { return undefined; }
            const id = Math.max(WIRE.genId(), previousID + 1);
            previousID = id;
            const response = await sendNativeAdmission({
                ...identity, id, name: "switchAccount", provider: "unknown", body: {},
                authority: {context: state.context, revisions: state.revisions},
                admissionDeadline, enqueueAttempt: WIRE.genPrivateToken(), workflowVersion: WORKFLOW_VERSION,
            }, nativeContext, NATIVE_APPROVAL_TRANSPORT_TIMEOUT);
            if (!isCurrent()) { return undefined; }
            const rejection = WIRE.decodeNativeAdmissionRejection(response, id);
            if (rejection) { return rejection; }
            if (WIRE.isNativeEnqueueAcknowledgement(response, response?.id) && response.state.context === state.context &&
                (response.admissionKind === "coalesced" || response.id === id)) {
                if (!response.approvalRequired && response.admissionKind === "coalesced") {
                    if (completionDrainUsed) { return undefined; }
                    completionDrainUsed = true;
                    const completed = await consumeStoredResponse({...response, configurationKey: identity.configurationKey}, nativeContext);
                    if (!isCurrent()) { return undefined; }
                    if (completed?.rejection) { return completed.rejection; }
                    if (!completed?.delivery && !completed?.status?.missing) { return undefined; }
                    const refreshed = await readNativeConfiguration(identity.configurationKey, nativeContext);
                    if (!isCurrent()) { return undefined; }
                    if (refreshed?.nativeAdmissionRejected) { return refreshed; }
                    if (!refreshed || refreshed.context !== state.context) { return undefined; }
                    state = refreshed;
                    continue;
                }
                if (response.approvalRequired) { notifyPendingRequestAvailable(); cuePopup(); }
                return {id: response.id, requestToken: response.requestToken,
                    approvalRequired: response.approvalRequired, state: response.state,
                    configurationKey: identity.configurationKey,
                    subject: WIRE.MANUAL_SWITCH_ACKNOWLEDGED_SUBJECT, workflowVersion: WORKFLOW_VERSION};
            }
            const delivery = decodedNativeDelivery(response, id);
            if (delivery?.state) { await broadcastConfigurationInvalidated(identity.configurationKey); }
            return delivery?.terminal;
        }
    })();
    return pending;
}

async function handleManualSwitchIntent(request, nativeContext) {
    if (nativeContext?.source !== "site" || nativeContext.privateBrowsing) { return undefined; }
    return beginManualSwitch(nativeContext.site, nativeContext);
}

function cuePopup() {
    if (!hasConfiguredPopup()) {
        clearBadgeWithoutPopup();
        return;
    }
    try { Promise.resolve(browser.action?.openPopup?.()).catch(() => {}); } catch {}
}

function notifyPendingRequestAvailable() {
    try {
        Promise.resolve(browser.runtime.sendMessage({
            subject: "pendingRequestAvailable",
            workflowVersion: WORKFLOW_VERSION,
        })).catch(() => {});
    } catch {}
}

function updateBadge(context) {
    if (context.privacy === "private") { return undefined; }
    if (!hasConfiguredPopup()) { return clearBadgeWithoutPopup(); }
    void recoverRequests().catch(() => {});
}

function setPendingBadge(hasPendingRequests) {
    try {
        return browser.action?.setBadgeText?.({text: hasPendingRequests ? "•" : ""});
    } catch {
        return undefined;
    }
}

function clearBadgeWithoutPopup() {
    if (hasConfiguredPopup()) { return undefined; }
    try {
        return browser.action?.setBadgeText?.({text: ""});
    } catch {
        return undefined;
    }
}

function hasConfiguredPopup() {
    try {
        const manifest = browser.runtime.getManifest?.();
        const popup = manifest?.action?.default_popup ||
            manifest?.browser_action?.default_popup;
        return typeof popup === "string" && popup.length > 0;
    } catch {
        return false;
    }
}

async function openNativeWallet(nativeContext) {
    try {
        await WIRE.withTimeout(sendNativeMessage({
            subject: "openApp",
            id: WIRE.genId(),
            workflowVersion: WORKFLOW_VERSION,
        }, nativeContext), NATIVE_APPROVAL_TRANSPORT_TIMEOUT);
    } catch {}
}

function setToolbarFailure(tabId, failed, reloadRequired = false) {
    let title = failed ? reloadRequired
        ? "Big Wallet was updated. Reload this website to switch accounts."
        : "Unable to switch accounts. Click to try again." : null;
    try {
        if (failed) {
            title = browser.i18n.getMessage(reloadRequired ? "toolbar_reload_required" : "toolbar_switch_failed") || title;
        }
    } catch {}
    try {
        Promise.resolve(browser.action?.setBadgeText?.({tabId, text: failed ? "!" : null})).catch(() => {});
    } catch {}
    try { Promise.resolve(browser.action?.setTitle?.({tabId, title})).catch(() => {}); } catch {}
}

async function toolbarContentState(tabId) {
    const nonce = WIRE.genPrivateToken();
    try {
        const response = await WIRE.withTimeout(browser.tabs.sendMessage(tabId, {
            subject: "workflowProbe", nonce, workflowVersion: WORKFLOW_VERSION,
        }), TRANSPORT_TIMEOUT);
        if (response === undefined) { return "reload"; }
        const reply = WIRE.decodeMessage("WorkflowProbeReply", response);
        if (reply?.nonce !== nonce) { return "unavailable"; }
        return reply.buildVersion === WIRE.BUILD_VERSION ? "current" : "reload";
    } catch { return "unavailable"; }
}

async function showManualSwitchApproval(response, configurationKey, nativeContext, isCurrent = () => true) {
    const request = {
        subject: "showApproval", id: response.id, configurationKey,
        requestToken: response.requestToken, workflowVersion: WORKFLOW_VERSION,
    };
    for (let attempt = 0; attempt < 2; attempt += 1) {
        if (!isCurrent()) { return false; }
        try {
            const opened = await WIRE.withTimeout(sendNativeMessage(request, nativeContext), NATIVE_APPROVAL_TRANSPORT_TIMEOUT);
            if (!isCurrent()) { return false; }
            if (WIRE.decodeNativeAdmissionRejection(opened, response.id)) { return false; }
            const status = WIRE.decodeMessage("NativeOpenReply", opened);
            if (status?.id !== response.id) { continue; }
            if (status.opened === true) {
                return true;
            }
            if (status?.pending) { return true; }
            if (status?.ready) {
                void recoverRequests().catch(() => {});
                return true;
            }
        } catch {}
    }
    return false;
}

async function handleToolbarClick(tab) {
    if (hasConfiguredPopup()) { return; }
    const privacy = WIRE.privacyForTab(tab, browser.extension?.inIncognitoContext);
    const nativeContext = WIRE.workerNativeContext(privacy === "unknown" ? undefined : privacy === "private");
    if (!nativeContext) {
        if (Number.isSafeInteger(tab?.id) && tab.id >= 0) { setToolbarFailure(tab.id, true); }
        return;
    }
    const identity = WIRE.configurationIdentityForURL(tab?.url || tab?.pendingUrl);
    if (!identity || !Number.isSafeInteger(tab?.id) || tab.id < 0 || nativeContext.privateBrowsing) {
        if (Number.isSafeInteger(tab?.id) && tab.id >= 0) {
            toolbarClicks.delete(tab.id);
            setToolbarFailure(tab.id, false);
        }
        await openNativeWallet(nativeContext);
        return;
    }
    const click = {url: tab.url || tab.pendingUrl};
    toolbarClicks.set(tab.id, click);
    const isCurrent = () => toolbarClicks.get(tab.id) === click;
    const updateFailure = (failed, reloadRequired = false) => {
        if (isCurrent()) { setToolbarFailure(tab.id, failed, reloadRequired); }
    };
    updateFailure(false);
    try {
        const contentState = await toolbarContentState(tab.id);
        if (!isCurrent()) { return; }
        if (contentState !== "current") {
            updateFailure(true, contentState === "reload");
            return;
        }
        const response = await beginManualSwitch(identity, nativeContext, isCurrent);
        if (!isCurrent()) { return; }
        const acknowledged = WIRE.isManualSwitchAcknowledgement(response, response?.id, identity.configurationKey);
        const terminal = WIRE.isManualSwitchTerminalResponse(response, response?.id);
        const succeeded = acknowledged ? !response.approvalRequired ||
            await showManualSwitchApproval(response, identity.configurationKey, nativeContext, isCurrent)
            : terminal && response.kind !== "error";
        updateFailure(!succeeded);
    } catch {
        updateFailure(true);
    } finally {
        if (toolbarClicks.get(tab.id) === click) { toolbarClicks.delete(tab.id); }
    }
}

async function boundedTabsQuery() {
    try { return await WIRE.withTimeout(browser.tabs.query({}), TAB_QUERY_TIMEOUT); } catch { return null; }
}

async function broadcastConfigurationInvalidated(configurationKey) {
    const tabs = await boundedTabsQuery();
    for (const tab of tabs || []) {
        if (tab?.incognito === true || !Number.isSafeInteger(tab?.id) ||
            WIRE.configurationIdentityForURL(tab.url)?.configurationKey !== configurationKey) { continue; }
        try { Promise.resolve(browser.tabs.sendMessage(tab.id, {
            subject: "configurationInvalidated", configurationKey, workflowVersion: WORKFLOW_VERSION,
        })).catch(() => {}); } catch {}
    }
}

async function sendResponseReady(request) {
    const tabs = await boundedTabsQuery();
    for (const tab of tabs || []) {
        if (tab?.incognito === true || !Number.isSafeInteger(tab?.id)) { continue; }
        try { Promise.resolve(browser.tabs.sendMessage(tab.id, request)).catch(() => {}); } catch {}
    }
}

function shippedConnection(value) {
    if (!WIRE.isRecord(value)) { return false; }
    const keys = Object.keys(value).sort().join(",");
    return value.provider === "ethereum" && keys === "chainId,provider,results" &&
        typeof value.chainId === "string" && Array.isArray(value.results) && value.results.every(address => typeof address === "string") ||
        value.provider === "solana" && keys === "provider,publicKey" && typeof value.publicKey === "string";
}

function shippedHostConnections(key, value) {
    if (key === UPDATE_RECOVERY_STORAGE_KEY || !["http:", "https:"].some(protocol => {
        try {
            const url = new URL(`${protocol}//${key}`);
            return url.host === key && !url.username && !url.password && url.pathname === "/" && !url.search && !url.hash;
        } catch { return false; }
    })) { return false; }
    if (Array.isArray(value)) { return value.length > 0 && value.every(shippedConnection); }
    if (WIRE.isRecord(value) && Object.keys(value).length === 1 && Array.isArray(value.latestConfigurations)) {
        return value.latestConfigurations.length > 0 && value.latestConfigurations.every(shippedConnection);
    }
    return shippedConnection(value);
}

function queueUpdateRecoveryStorage(operation) {
    const pending = updateRecoveryStorageFlight.then(operation);
    updateRecoveryStorageFlight = pending.catch(() => {});
    return pending;
}

function persistUpdateRecovery(details) {
    if (details?.reason !== "update") { return; }
    return queueUpdateRecoveryStorage(async () => {
        try { await browser.storage.local.set({[UPDATE_RECOVERY_STORAGE_KEY]: true}); } catch {}
        const stored = await browser.storage.local.get(null);
        const obsolete = Object.entries(stored).filter(([key, value]) => shippedHostConnections(key, value)).map(([key]) => key);
        if (obsolete.length) { await browser.storage.local.remove(obsolete); }
    });
}

function clearUpdateRecovery() {
    return queueUpdateRecoveryStorage(() => browser.storage.local.remove(UPDATE_RECOVERY_STORAGE_KEY));
}

async function handleMessage(request, context) {
    if (context.kind === "content" && request.subject === "getLatestConfiguration" && request.workflowVersion === undefined) {
        return {latestConfigurations: []};
    }
    if (request.subject === "getResponse" && request.workflowVersion === undefined) {
        if (!Number.isFinite(request.id)) { return undefined; }
        return {id: request.id, provider: "multiple", bodies: ["ethereum", "solana"].map(provider => ({
            provider, error: "Big Wallet was updated. Reload this page to continue.", errorCode: -32603,
        })), providersToDisconnect: []};
    }
    const decoded = WIRE.decodeMessage(context.kind === "content" ? "ContentToWorker" : "PopupToWorker", request);
    if (!decoded) {
        return request.subject === "rpc" && WIRE.isValidRequestId(request.id)
            ? pageFailure(request.id, "ethereum", null) : undefined;
    }
    request = decoded;
    const nativeContext = WIRE.runtimeNativeContext(context, request);
    switch (request.subject) {
    case "rpc": return handleRPC(request, nativeContext);
    case "message-to-wallet": return handleDappRequest(request, nativeContext);
    case WIRE.MANUAL_SWITCH_INTENT_SUBJECT: return handleManualSwitchIntent(request, nativeContext);
    case "getResponse": return handleGetResponse(request, nativeContext);
    case "getLatestConfiguration": return latestConfiguration(request, nativeContext);
    case "applyCompletedResponse": return applyCompletedResponse(request, nativeContext);
    case "disconnect": return disconnect(request, nativeContext);
    case "updatePendingRequestBadge": await updateBadge(context); return undefined;
    case "responseReady":
        if (context.privacy !== "private") {
            await sendResponseReady(request);
            await recoverRequests();
        }
        return undefined;
    default: return undefined;
    }
}

browser.runtime.onMessage.addListener((request, sender, sendResponse) => {
    const context = WIRE.authorizeRuntimeMessage("worker", request, sender, browser.runtime);
    if (!context) { return false; }
    Promise.resolve(handleMessage(request, context)).then(sendResponse, () => sendResponse());
    return true;
});

try {
    browser.runtime.onInstalled?.addListener?.(details => {
        const storage = Promise.resolve(persistUpdateRecovery(details)).catch(() => {});
        Promise.resolve(clearBadgeWithoutPopup()).catch(() => {});
        void recoverRequests().catch(() => {});
        return storage;
    });
    browser.runtime.onStartup?.addListener?.(() => {
        const storage = Promise.resolve(clearUpdateRecovery()).catch(() => {});
        Promise.resolve(clearBadgeWithoutPopup()).catch(() => {});
        void recoverRequests().catch(() => {});
        return storage;
    });
    Promise.resolve(clearBadgeWithoutPopup()).catch(() => {});
    void recoverRequests().catch(() => {});
    browser.alarms.onAlarm.addListener(alarm => alarm?.name === MANUAL_SWITCH_RECOVERY_ALARM
        ? recoverRequests() : undefined);
    browser.tabs.onUpdated?.addListener?.((tabId, changes) => {
        if (changes.status === "loading" ||
            typeof changes.url === "string" && changes.url !== toolbarClicks.get(tabId)?.url) {
            toolbarClicks.delete(tabId);
        }
    });
    browser.tabs.onRemoved?.addListener?.(tabId => { toolbarClicks.delete(tabId); });
    browser.action?.onClicked?.addListener?.(tab => {
        Promise.resolve(handleToolbarClick(tab)).catch(() => {});
    });
} catch {}

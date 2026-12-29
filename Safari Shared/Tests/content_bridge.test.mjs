// ∅ 2026 lil org

import assert from "node:assert/strict";
import {webcrypto} from "node:crypto";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";
import {deferred, nativeError, nativeAdmissionRejection} from "./test_helpers.mjs";

const [bridgeSource, protocolSource, recoverySource, contentSource] = await Promise.all([
    readFile(new URL("../Resources/bridge_wire.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/protocol.generated.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/request_recovery.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/content.js", import.meta.url), "utf8"),
]);
const wireSource = protocolSource + "\n" + bridgeSource;
const requestToken = "123e4567-e89b-12d3-a456-426614174000";
const probeNonce = "00000001000000020000000300000004";
const workerSender = {
    id: "wallet-extension",
    url: "safari-web-extension://wallet",
};
const popupSender = {...workerSender, url: "safari-web-extension://wallet/popup.html"};
const packagedBuildVersion = wireSource.match(
    /const BUILD_VERSION = "([^"\n]+)";/
)?.[1];
assert.match(packagedBuildVersion, /^.+\+[0-9]+$/);

function wireSourceWithBuildVersion(buildVersion) {
    let replacements = 0;
    const result = wireSource.replace(
        /const BUILD_VERSION = "[^"\n]*";/g,
        () => {
            replacements += 1;
            return `const BUILD_VERSION = ${JSON.stringify(buildVersion)};`;
        }
    );
    assert.equal(replacements, 1);
    return result;
}

function clone(value) {
    return typeof value === "undefined" ? undefined : JSON.parse(JSON.stringify(value));
}

async function settle() {
    for (let index = 0; index < 80; index += 1) { await Promise.resolve(); }
}

test("document sessions survive reinjection and provider resets without reaching the page", async () => {
    const harness = makeHarness();
    await settle();
    const session = harness.context.bigWalletDocumentSession;
    assert.match(session, /^[0-9a-f]{32}$/);
    const generation = harness.generation();
    harness.reevaluate();
    harness.context.bigWalletProviderGeneration = undefined;
    harness.reevaluate();
    harness.show();
    await settle();
    assert.notEqual(harness.generation(), generation);
    assert.equal(harness.context.bigWalletDocumentSession, session);
    assert.ok(harness.runtimeMessages.every(message => message.documentSession === session));
    assert.equal(JSON.stringify(harness.postedMessages).includes(session), false);
    assert.equal(harness.installedGenerations.some(generation => generation.includes(session)), false);
    const replacement = makeHarness();
    assert.notEqual(replacement.context.bigWalletDocumentSession, session);
});

test("content transport always stamps its own document session", async () => {
    const harness = makeHarness();
    await settle();
    await harness.context.bigWalletSendRuntimeMessage({
        subject: "getLatestConfiguration", workflowVersion: 5, documentSession: "f".repeat(32),
    });
    assert.equal(harness.runtimeMessages.at(-1).documentSession, harness.context.bigWalletDocumentSession);
});

test("website configuration excludes internal fields even when new nested fields appear", async () => {
    const harness = makeHarness();
    await settle();
    const state = {
        ...configurationState(),
        ethereumNonceEpoch: "e".repeat(64),
        internal: true,
        ethereum: {address: "", chainId: "0x1", internal: true},
        solana: {publicKey: "1".repeat(32), internal: true},
        revisions: {ethereum: 1, solana: 2, internal: 3},
    };
    const response = harness.context.bigWalletPageResponse({kind: "configuration", state});
    assert.deepEqual(clone(response.state), {
        ethereum: {address: "", chainId: "0x1"},
        solana: {publicKey: "1".repeat(32)},
        revisions: {ethereum: 1, solana: 2},
    });
    assert.ok(state.ethereumNonceEpoch);
    assert.equal(state.internal, true);
});

function makeHarness({
    buildVersion = packagedBuildVersion,
    configurationResponse,
    failInstallation = () => false,
    providerReady = true,
    sendMessage,
    url = "https://wallet.example/dapp",
} = {}) {
    const runtimeMessages = [];
    const runtimeDeliveries = [];
    const postedMessages = [];
    const timers = [];
    const installedGenerations = [];
    const pageListeners = [];
    const runtimeListeners = [];
    const focusListeners = [];
    const visibilityListeners = [];
    let installationAttempts = 0;
    let clock = 1_700_000_000_000;
    let monotonic = 0;
    function advance(milliseconds) {
        clock += milliseconds;
        monotonic += Math.max(0, milliseconds);
    }
    let evaluatedWireSource = wireSourceWithBuildVersion(buildVersion);
    const document = {
        doctype: {name: "html"},
        documentElement: {nodeName: "HTML"},
        visibilityState: "visible",
        addEventListener(name, listener) {
            if (name === "visibilitychange") { visibilityListeners.push(listener); }
        },
    };
    const pageURL = new URL(url);
    const window = new class extends EventTarget {
        document = document;
        location = {href: pageURL.href, pathname: pageURL.pathname};
        addEventListener(name, listener) {
            if (name === "message") { pageListeners.push(listener); }
            else if (name === "focus") { focusListeners.push(listener); }
            else { super.addEventListener(name, listener); }
        }
        postMessage(message, target) {
            const data = clone(message);
            postedMessages.push({message: data, target});
            queueMicrotask(() => {
                for (const listener of pageListeners) { listener({source: window, data}); }
            });
        }
    };
    let installedSerial = 0;
    window.addEventListener("big-wallet:query-provider", () => {
        if (providerReady) {
            window.dispatchEvent(new CustomEvent("big-wallet:provider-ready", {detail: installedSerial}));
        }
    });
    window.addEventListener("big-wallet:install-provider", event => {
        installationAttempts += 1;
        if (!providerReady || failInstallation(installationAttempts)) { return; }
        installedSerial = Number(event.detail.split(":")[1]);
        installedGenerations.push(event.detail);
        event.preventDefault();
    });
    const browser = {
        runtime: {
            id: "wallet-extension",
            getManifest() { return {version: packagedBuildVersion.split("+")[0]}; },
            getURL(path) { return `safari-web-extension://wallet/${path}`; },
            onMessage: {addListener(listener) { runtimeListeners.push(listener); }},
            sendMessage(message) {
                runtimeMessages.push(clone(message));
                if (message.subject === "getLatestConfiguration") {
                    return Promise.resolve(
                        typeof configurationResponse === "function"
                            ? configurationResponse(message)
                            : configurationResponse || {
                                kind: "configuration",
                                state: {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
                            }
                    );
                }
                return Promise.resolve(sendMessage?.(message));
            },
        },
    };
    class CustomEvent extends Event {
        constructor(type, options) {
            super(type, options);
            this.detail = options.detail;
        }
    }
    class FixedDate extends Date {
        constructor(...values) { super(values.length ? values[0] : clock); }
        static now() { return clock; }
    }
    const context = vm.createContext({
        browser,
        console: {error() {}},
        crypto: webcrypto,
        CustomEvent,
        Event,
        Date: FixedDate,
        performance: {now: () => monotonic},
        document,
        Map,
        Promise,
        Set,
        URL,
        window,
        clearTimeout(timer) { if (timer) { timer.cancelled = true; } },
        setTimeout(callback, delay) {
            const timer = {callback, delay, due: monotonic + delay, cancelled: false};
            timers.push(timer);
            return timer;
        },
    });
    function reevaluate() {
        new vm.Script(evaluatedWireSource).runInContext(context);
        new vm.Script(recoverySource).runInContext(context);
        new vm.Script(contentSource).runInContext(context);
    }
    reevaluate();
    return {
        context,
        installedGenerations,
        postedMessages,
        runtimeMessages,
        runtimeDeliveries,
        timerHistory: timers,
        generation: () => context.bigWalletProviderGeneration,
        installationAttempts: () => installationAttempts,
        announceProviderReady(serial = installedSerial) {
            providerReady = true;
            window.dispatchEvent(new CustomEvent("big-wallet:provider-ready", {detail: serial}));
        },
        listenerCounts: () => ({
            focus: focusListeners.length,
            page: pageListeners.length,
            runtime: runtimeListeners.length,
            visibility: visibilityListeners.length,
        }),
        pendingTimers: () => timers.filter(timer => !timer.cancelled).length,
        nextTimerDelay() {
            const timer = timers.filter(value => !value.cancelled)
                .sort((left, right) => left.due - right.due)[0];
            return timer ? Math.max(0, timer.due - monotonic) : null;
        },
        now: () => clock,
        adjustWall(milliseconds) { clock += milliseconds; },
        dispatchPage(kind, message, generation = context.bigWalletProviderGeneration,
            observedRevision = context.bigWalletConfigurationState?.state.revisions[message.provider]) {
            for (const listener of pageListeners) {
                listener({
                    source: window,
                    data: {
                        direction: "big-wallet-provider-v1",
                        kind,
                        message: kind === "rpc" || kind === "disconnect" ? {subject: kind, ...message} : message,
                        ...(kind === "request" || kind === "disconnect" ? {observedRevision} : {}),
                        providerGeneration: generation,
                    },
                });
            }
        },
        dispatchRuntime(message, sender = workerSender) {
            return new Promise(resolve => {
                const delivery = {returns: [], responses: []};
                runtimeDeliveries.push(delivery);
                for (const listener of runtimeListeners) {
                    delivery.returns.push(listener(message, sender, response => {
                        delivery.responses.push(response);
                        resolve(response);
                    }));
                }
                if (!delivery.returns.includes(true)) { resolve(undefined); }
            });
        },
        reevaluate,
        focus(event = {isTrusted: true}) {
            focusListeners.forEach(listener => listener(event));
        },
        async runTimer() {
            const timer = timers.filter(value => !value.cancelled)
                .sort((left, right) => left.due - right.due)[0];
            if (!timer) { return false; }
            timer.cancelled = true;
            advance(Math.max(0, timer.due - monotonic));
            timer.callback();
            await settle();
            return true;
        },
        advance,
        show(event = {isTrusted: true}) {
            document.visibilityState = "visible";
            visibilityListeners.forEach(listener => listener(event));
        },
        setBuildVersion(value) {
            evaluatedWireSource = wireSourceWithBuildVersion(value);
        },
    };
}

function configurationState(revisions = {ethereum: 0, solana: 0}, context = "a".repeat(64)) {
    return {context, revisions, ethereum: {address: "", chainId: "0x1"}, solana: null};
}

function publicConfiguration({ethereum, solana, revisions}) {
    return {ethereum, solana, revisions};
}

function isResponsePoll(message) {
    return message.subject === "getResponse" || message.subject === "expireResponse";
}

function dappRequest(id = 7) {
    return {
        id,
        name: "requestAccounts",
        provider: "ethereum",
        body: {address: "", chainId: "0x1"},
    };
}

function assertAdmissionRetry(first, retry, now) {
    const remaining = first.admissionDeadline - now;
    assert.ok(remaining > 0 && remaining < first.approvalWindow.remaining);
    assert.deepEqual(retry, {...first, approvalWindow: {deadline: first.admissionDeadline, remaining}});
}

test("content projects requests again before admitting page messages", async () => {
    for (const [provider, name, body, expected] of [
        ["ethereum", "requestAccounts", {address: "", object: {extra: 1}}, {address: "", object: {}}],
        ["ethereum", "switchEthereumChain", {address: "", object: {chainId: "0xa", extra: 1}},
            {address: "", object: {chainId: "0xa"}}],
        ["solana", "connect", {publicKey: "", object: {params: {message: "01", onlyIfTrusted: true}}},
            {publicKey: "", object: {params: {onlyIfTrusted: true}}}],
        ["solana", "signMessage", {publicKey: "", object: {params: {message: "01", options: {extra: 1}}}},
            {publicKey: "", object: {params: {message: "01"}}}],
    ]) {
        const harness = makeHarness();
        await settle();
        harness.dispatchPage("request", {id: 7, provider, name, body});
        await settle();
        const admission = harness.runtimeMessages.find(message => message.subject === "message-to-wallet");
        assert.deepEqual(admission.message.body, expected);
    }
});

test("isolated content applies the same Ethereum approval cases as native admission", async () => {
    const fixtures = JSON.parse(await readFile(new URL(
        "../../Packages/WalletRuntime/Tests/Support/Fixtures/ethereum_approval.json", import.meta.url
    ), "utf8"));
    for (const {name, source, expected, error} of fixtures) {
        const state = {...configurationState(), ethereumNonceEpoch: "a".repeat(64)};
        const harness = makeHarness({configurationResponse: {kind: "configuration", state}});
        await settle();
        harness.dispatchPage("request", {id: 7, provider: "ethereum", name,
            body: {address: "", chainId: "0x1", object: source}});
        await settle();
        const sent = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        if (error) {
            assert.equal(sent.length, 0);
            assert.equal(harness.context.bigWalletRequests.size, 0);
            assert.equal(harness.postedMessages.at(-1).message.response.error.code, error);
        } else {
            assert.equal(sent.length, 1);
            assert.deepEqual(sent[0].message.body.object, expected);
            await harness.runTimer();
            assert.deepEqual(harness.runtimeMessages.at(-1).message.body.object, expected);
        }
    }
});

test("a definite native admission rejection fails once without enqueue retries", async () => {
    for (const reason of ["busy", "request_too_large", "request_too_complex"]) {
        const harness = makeHarness({sendMessage: message => nativeAdmissionRejection(message.message.id, reason)});
        await settle();
        harness.dispatchPage("request", dappRequest());
        await settle();
        const response = harness.postedMessages.find(value => value.message.response?.id === 7)?.message.response;
        assert.equal(response?.error.code, -32005);
        assert.deepEqual(response.error.data, {reason, dispatched: false});
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 1);
        assert.equal(harness.nextTimerDelay(), null);
    }
});

test("busy after a lost enqueue acknowledgement preserves the original uncertain attempt", async () => {
    let enqueues = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            enqueues += 1;
            if (enqueues === 1) { return undefined; }
            if (enqueues === 2) { return nativeAdmissionRejection(message.message.id); }
            return {id: 7, requestToken, admissionKind: "replay", approvalRequired: true, state: configurationState()};
        }
        return {kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
            result: [], approvalCommitted: false, state: configurationState()};
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    assert.equal(enqueues, 2);
    assert.equal(harness.context.bigWalletRequests.size, 1);
    assert.equal(harness.postedMessages.some(value => value.message.response?.id === 7), false);
    await harness.runTimer();
    const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.equal(attempts.length, 3);
    assert.ok(attempts.every(message => message.enqueueAttempt === attempts[0].enqueueAttempt &&
        message.admissionDeadline === attempts[0].admissionDeadline));
    await harness.runTimer();
    const responses = harness.postedMessages.filter(value => value.message.response?.id === 7);
    assert.equal(responses.length, 1);
    assert.equal(responses[0].message.response.kind, "result");
});

test("native polling overload keeps the request waiting without acknowledging or failing it", async () => {
    let polls = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
        }
        if (message.subject === "releaseResponse") { return; }
        assert.equal(message.subject, "getResponse");
        polls += 1;
        if (polls === 1) { return nativeAdmissionRejection(7); }
        return {kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
            result: [], approvalCommitted: false, state: configurationState()};
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    const state = [...harness.context.bigWalletRequests.values()][0];
    assert.equal(state.model.phase, "waiting");
    assert.equal(state.model.responseFailureMilliseconds, 0);
    assert.equal(harness.postedMessages.some(value => value.message.response?.id === 7), false);
    await harness.runTimer();
    assert.equal(polls, 2);
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("native revocation overload is not retried or reported as revoked", async () => {
    const harness = makeHarness({sendMessage: message => nativeAdmissionRejection(message.id)});
    await settle();
    harness.dispatchPage("disconnect", {id: 7, provider: "ethereum"});
    await settle();
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "disconnect").length, 1);
    const response = harness.postedMessages.find(value => value.message.response?.id === 7)?.message.response;
    assert.equal(response?.kind, "error");
    assert.equal(response.error.code, -32005);
});

for (const {kind, message, responseName, replies = true} of [
    {kind: "rpc", message: {id: 7, chainId: 1, body: "{}"}, responseName: null},
    {kind: "request", message: {...dappRequest(), body: null}, responseName: "requestAccounts"},
    {kind: "disconnect", message: {id: 7, provider: "ethereum", unexpected: true}, responseName: "revokePermissions"},
    {kind: "request", message: {...dappRequest(), id: "7"}, replies: false},
    {kind: "request", message: {...dappRequest(), provider: "unknown"}, replies: false},
    {kind: "disconnect", message: {provider: "ethereum"}, replies: false},
]) {
    test(`raw ${kind} boundary rejects ${JSON.stringify(message)}`, async () => {
        const harness = makeHarness();
        await settle();
        const posted = harness.postedMessages.length;
        const timers = harness.pendingTimers();
        harness.dispatchPage(kind, message, harness.generation(), 0);
        await settle();
        assert.equal(harness.runtimeMessages.filter(value =>
            ["rpc", "message-to-wallet", "disconnect"].includes(value.subject)).length, 0);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.pendingTimers(), timers);
        assert.equal(harness.postedMessages.length, posted + Number(replies));
        if (replies) {
            const response = harness.postedMessages.at(-1).message.response;
            assert.equal(response.id, 7);
            assert.equal(response.error.code, -32603);
            assert.equal(response.name, responseName);
        }
    });
}

for (const {kind, message} of [
    {kind: "rpc", message: {id: 7, chainId: "0x1", body: "{}"}},
    {kind: "disconnect", message: {id: 7, provider: "ethereum"}},
]) {
    test(`stale ${kind} generation cannot enter the runtime relay`, async () => {
        const harness = makeHarness();
        await settle();
        harness.dispatchPage(kind, message, "stale-generation", 0);
        await settle();
        assert.equal(harness.runtimeMessages.filter(value => value.subject === kind).length, 0);
        const response = harness.postedMessages.at(-1).message;
        assert.equal(response.providerGeneration, "stale-generation");
        assert.equal(response.response.id, 7);
        assert.equal(response.response.error.code, -32603);
    });
}

test("Solana disconnect without an ID receives a generated relay ID", async () => {
    const harness = makeHarness();
    await settle();
    harness.dispatchPage("disconnect", {provider: "solana"});
    await settle();
    const sent = harness.runtimeMessages.filter(message => message.subject === "disconnect");
    assert.ok(sent.length > 0);
    assert.ok(Number.isSafeInteger(sent[0].id));
    assert.ok(sent[0].id > 0);
    assert.equal(sent[0].provider, "solana");
    assert.ok(sent.every(message => message.id === sent[0].id));
});

test("content rejects unauthorized runtime messages without effects or a response channel", async () => {
    const harness = makeHarness({sendMessage: message => message.subject === "message-to-wallet" ? {
        id: 7,
        requestToken,
        admissionKind: "new", approvalRequired: true,
        state: configurationState(),
    } : undefined});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    const messages = [
        {subject: "workflowProbe", nonce: probeNonce, workflowVersion: 5},
        {subject: "manualSwitchIntent", configurationKey: "https://wallet.example", workflowVersion: 5},
        {subject: "configurationInvalidated", configurationKey: "https://wallet.example", responsesReady: true, workflowVersion: 5},
        {subject: "responsesReady", configurationKey: "https://wallet.example", workflowVersion: 5},
        {
            subject: "configurationChanged",
            configurationKey: "https://wallet.example",
            workflowVersion: 5,
            state: {context: "a".repeat(64), revisions: {ethereum: 1, solana: 0}, ethereum: {address: "", chainId: "0x2"}, solana: null},
        },
    ];
    const deniedSenders = [
        null,
        {},
        {url: workerSender.url},
        {...workerSender, id: ""},
        {...workerSender, id: "foreign-extension"},
        {id: workerSender.id},
        {...workerSender, url: "safari-web-extension://wallet/unknown.html"},
        {...workerSender, url: `${workerSender.url}?spoof=1`},
        {...workerSender, tab: {id: 3}},
        {...popupSender, url: `${popupSender.url}#spoof`},
        {...workerSender, url: "data:text/html,hello"},
        {...workerSender, url: "https://wallet.example", tab: {id: 3}, frameId: 0},
        {...workerSender, url: "https://wallet.example", tab: {id: 3}, frameId: 1},
    ];
    const snapshot = () => clone({
        configuration: harness.context.bigWalletConfigurationState,
        generation: harness.generation(),
        postedMessages: harness.postedMessages,
        runtimeMessages: harness.runtimeMessages,
        requests: [...harness.context.bigWalletRequests.values()],
        timers: harness.timerHistory,
    });
    const before = snapshot();
    const denied = deniedSenders.flatMap(sender => messages.map(message => ({sender, message})));
    denied.push(...messages.slice(2).map(message => ({sender: popupSender, message})));
    denied.push(...[
        "rpc", "message-to-wallet", "getResponse", "getLatestConfiguration", "disconnect",
        "approveRequestWithCurrentRevisions", "applyCompletedResponses", "updatePendingRequestBadge",
        "pendingRequestAvailable", "unknown",
    ].map(subject => ({sender: workerSender, message: {subject, workflowVersion: 5}})));
    denied.push({sender: workerSender, message: null});
    for (const {sender, message} of denied) {
        assert.equal(await harness.dispatchRuntime(message, sender), undefined);
        assert.deepEqual(harness.runtimeDeliveries.at(-1), {returns: [false], responses: []});
    }
    await settle();
    assert.deepEqual(snapshot(), before);
});

test("content accepts popup probes and manual switch intents", async () => {
    const expected = {kind: "accepted", configurationKey: "https://wallet.example"};
    const harness = makeHarness({sendMessage: message =>
        message.subject === "manualSwitchIntent" ? expected : undefined});
    await settle();
    assert.deepEqual(clone(await harness.dispatchRuntime({
        subject: "workflowProbe", nonce: probeNonce, workflowVersion: 5,
    }, popupSender)), {
        buildVersion: packagedBuildVersion,
        nonce: probeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    });
    assert.deepEqual(clone(await harness.dispatchRuntime({
        subject: "manualSwitchIntent", configurationKey: "https://wallet.example", workflowVersion: 5,
    }, popupSender)), expected);
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "manualSwitchIntent").length, 1);
});

test("content reevaluation keeps one provider lifecycle and request bridge", async () => {
    const harness = makeHarness();
    await settle();
    const firstGeneration = harness.generation();
    assert.equal(typeof firstGeneration, "string");
    assert.equal(harness.runtimeMessages[0].subject, "getLatestConfiguration");
    assert.equal(harness.runtimeMessages[0].workflowVersion, 5);
    assert.deepEqual(harness.postedMessages[0].message.response.state.ethereum, {address: "", chainId: "0x1"});
    harness.reevaluate();
    await settle();
    assert.equal(harness.generation(), firstGeneration);
    assert.equal(harness.installedGenerations.length, 1);
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 1);
});

test("content scripts publish their captured per-build version", async () => {
    const harness = makeHarness();
    await settle();
    const runtimeMessageCount = harness.runtimeMessages.length;
    assert.deepEqual(clone(await harness.dispatchRuntime({
        nonce: probeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    })), {
        buildVersion: packagedBuildVersion,
        nonce: probeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    });
    assert.equal(harness.runtimeMessages.length, runtimeMessageCount);

    const nextBuildVersion = packagedBuildVersion.replace(
        /[0-9]+$/,
        value => String(Number(value) + 1)
    );
    harness.setBuildVersion(nextBuildVersion);
    harness.reevaluate();
    assert.deepEqual(clone(await harness.dispatchRuntime({
        nonce: probeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    })), {
        buildVersion: packagedBuildVersion,
        nonce: probeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    });

    for (const probe of [
        {subject: "workflowProbe", workflowVersion: 5},
        {nonce: "forged", subject: "workflowProbe", workflowVersion: 5},
        {nonce: probeNonce, subject: "workflowProbe", workflowVersion: 2},
        {
            nonce: probeNonce,
            subject: "workflowProbe",
            workflowVersion: 5,
            extra: true,
        },
    ]) {
        assert.equal(await harness.dispatchRuntime(probe), undefined);
    }
});

test("a late page provider starts the bridge once when it signals readiness", async () => {
    const harness = makeHarness({providerReady: false});
    await settle();
    assert.equal(harness.installationAttempts(), 0);
    assert.equal(harness.generation(), undefined);
    assert.deepEqual(harness.runtimeMessages, []);

    harness.announceProviderReady();
    const generation = harness.generation();
    assert.equal(typeof generation, "string");
    assert.deepEqual(harness.installedGenerations, [generation]);
    harness.announceProviderReady();
    await settle();
    assert.equal(harness.generation(), generation);
    assert.equal(harness.installationAttempts(), 1);
    assert.deepEqual(harness.runtimeMessages.map(message => message.subject), ["getLatestConfiguration"]);
    assert.equal(harness.postedMessages[0].message.providerGeneration, generation);
});

test("only a valid page serial can start a new bridge and an old readiness event cannot roll it back", async () => {
    const harness = makeHarness({providerReady: false, failInstallation: attempt => attempt === 1});
    for (const invalid of [null, -1, 0.5, "42", {}, Number.MAX_SAFE_INTEGER, Infinity]) {
        harness.announceProviderReady(invalid);
    }
    assert.equal(harness.installationAttempts(), 0);
    assert.equal(harness.generation(), undefined);
    harness.announceProviderReady(42);
    assert.equal(harness.installationAttempts(), 1);
    assert.equal(harness.generation(), undefined);
    harness.announceProviderReady(0);
    await settle();
    assert.match(harness.generation(), /^inpage:44:[0-9a-f]{32}$/u);
    assert.deepEqual(harness.runtimeMessages.map(message => message.subject), ["getLatestConfiguration"]);
});

test("provider readiness never starts the bridge on PDF or XML documents", async () => {
    for (const extension of ["pdf", "xml"]) {
        const harness = makeHarness({url: `https://wallet.example/document.${extension}`});
        harness.announceProviderReady();
        await settle();
        assert.equal(harness.installationAttempts(), 0);
        assert.equal(harness.generation(), undefined);
        assert.deepEqual(harness.runtimeMessages, []);
    }
});

test("content reevaluation retries only a failed provider installation", async () => {
    const harness = makeHarness({failInstallation: attempt => attempt === 1});
    await settle();
    assert.equal(harness.generation(), undefined);
    assert.equal(harness.installationAttempts(), 1);
    assert.deepEqual(harness.listenerCounts(), {
        focus: 1,
        page: 1,
        runtime: 1,
        visibility: 1,
    });

    harness.reevaluate();
    await settle();
    assert.equal(typeof harness.generation(), "string");
    assert.equal(harness.installationAttempts(), 2);
    assert.equal(harness.installedGenerations.length, 1);
    assert.deepEqual(harness.listenerCounts(), {
        focus: 1,
        page: 1,
        runtime: 1,
        visibility: 1,
    });
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 1);
});

test("three failed configuration reads emit one bootstrap failure", async () => {
    const harness = makeHarness({
        configurationResponse: {
            kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"},
        },
    });
    await settle();
    await harness.runTimer();
    await harness.runTimer();

    const failures = harness.postedMessages.filter(value => {
        return value.message.response?.kind === "configurationError";
    });
    assert.deepEqual(failures, [{
        message: {
            direction: "big-wallet-content-v1",
            kind: "response",
            response: {kind: "configurationError", error: {
                code: 4900, message: "Failed to communicate with Big Wallet",
            }},
            providerGeneration: harness.generation(),
        },
        target: "*",
    }]);
    assert.equal(await harness.runTimer(), false);
});

test("unsupported bootstrap preserves its explanation without retries", async () => {
    const response = {kind: "configurationError", error: {code: 4200, message: "Localized Private Browsing explanation"}};
    const harness = makeHarness({configurationResponse: response});
    await settle();

    assert.deepEqual(harness.postedMessages, [{message: {
        direction: "big-wallet-content-v1", kind: "response", response,
        providerGeneration: harness.generation(),
    }, target: "*"}]);
    assert.equal(harness.runtimeMessages.length, 1);
    assert.equal(harness.context.bigWalletConfigurationState, undefined);
    assert.equal(await harness.runTimer(), false);
});

test("unsupported warm refresh preserves the accepted snapshot without retries", async () => {
    let reads = 0;
    const state = configurationState({ethereum: 3, solana: 0});
    const harness = makeHarness({configurationResponse: () => ++reads === 1
        ? {kind: "configuration", state}
        : {kind: "configurationError", error: {code: 4200, message: "Unsupported"}}});
    await settle();
    harness.focus();
    await settle();

    assert.equal(reads, 2);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
    assert.equal(harness.postedMessages.some(value => value.message.response.kind === "configurationError"), false);
    assert.equal(await harness.runTimer(), false);
});

test("failed bootstrap retries on focus or visibility without reinstalling the provider", async () => {
    for (const trigger of ["focus", "show"]) {
        let nativeAvailable = false;
        let resolveRecovery;
        const harness = makeHarness({configurationResponse: () => nativeAvailable
            ? new Promise(resolve => { resolveRecovery = resolve; })
            : {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
        const generation = harness.generation();
        await settle();
        await harness.runTimer();
        await harness.runTimer();
        assert.equal(harness.runtimeMessages.length, 3);

        nativeAvailable = true;
        harness.reevaluate();
        harness[trigger]({isTrusted: false});
        assert.equal(harness.runtimeMessages.length, 3);
        harness[trigger]();
        harness.focus();
        harness.show();
        assert.equal(harness.runtimeMessages.length, 4);

        const configuration = {
            kind: "configuration",
            state: {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
        };
        resolveRecovery(configuration);
        await settle();
        assert.equal(harness.runtimeMessages.length, 5);
        resolveRecovery(configuration);
        await settle();
        assert.equal(harness.postedMessages.at(-1).message.kind, "response");
        assert.deepEqual(harness.postedMessages.at(-1).message.response,
            {kind: "configuration", state: publicConfiguration(configuration.state)});
        assert.equal(harness.generation(), generation);
        assert.equal(harness.installationAttempts(), 1);
        assert.equal(await harness.runTimer(), false);
    }
});

test("a configuration broadcast recovers an exhausted bootstrap", async () => {
    const harness = makeHarness({configurationResponse: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    await settle();
    await harness.runTimer();
    await harness.runTimer();

    harness.context.bigWalletPublishConfiguration({context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null}, "https://wallet.example", harness.generation());
    assert.equal(harness.postedMessages.at(-1).message.kind, "response");
    assert.equal(harness.postedMessages.at(-1).message.providerGeneration, harness.generation());
    assert.equal(harness.runtimeMessages.length, 3);
    assert.equal(harness.installationAttempts(), 1);
});

test("an undefined configuration response follows the existing retry path", async () => {
    const harness = makeHarness({configurationResponse: () => undefined});
    await settle();
    assert.equal(harness.postedMessages.length, 0);
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 1);

    await harness.runTimer();
    await harness.runTimer();
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 3);
    assert.equal(harness.postedMessages.at(-1).message.response.kind, "configurationError");
});

test("malformed configuration responses follow the existing retry path", async () => {
    for (const response of [null, {}]) {
        const harness = makeHarness({configurationResponse: () => response});
        await settle();
        assert.equal(harness.postedMessages.length, 0);

        await harness.runTimer();
        await harness.runTimer();
        assert.equal(harness.runtimeMessages.filter(message => {
            return message.subject === "getLatestConfiguration";
        }).length, 3);
        assert.equal(harness.postedMessages.at(-1).message.response.kind, "configurationError");
    }
});

test("an invalidation hint rereads native rather than supplying accounts", async () => {
    let reads = 0;
    const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: configurationState({ethereum: reads++, solana: 0})})});
    await settle();
    await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5});
    await settle();
    assert.equal(reads, 2);
    assert.equal(harness.postedMessages.at(-1).message.response.state.revisions.ethereum, 1);
    await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5, state: configurationState()});
    assert.equal(reads, 2);
});

test("invalidation during bootstrap confirms only the shared post-invalidation read", async () => {
    let resolveFirst;
    let reads = 0;
    const harness = makeHarness({configurationResponse: () => ++reads === 1 ? new Promise(resolve => {resolveFirst = resolve;})
        : {kind: "configuration", state: configurationState({ethereum: 1, solana: 0})}});
    const hint = {subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5};
    const first = harness.dispatchRuntime(hint);
    const second = harness.dispatchRuntime(hint);
    await settle();
    assert.deepEqual(harness.runtimeDeliveries.map(item => item.responses), [[], []]);
    resolveFirst({kind: "configuration", state: configurationState()});
    assert.deepEqual(await Promise.all([first, second]), [true, true]);
    await settle();
    assert.equal(reads, 2);
    assert.equal(harness.context.bigWalletConfigurationState.state.revisions.ethereum, 1);
});

test("a successful in-flight read cannot confirm an invalidation if its follow-up fails", async () => {
    const original = deferred();
    let reads = 0;
    const harness = makeHarness({configurationResponse: () => ++reads === 1 ? original.promise : undefined});
    const result = harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5});
    original.resolve({kind: "configuration", state: configurationState()});
    assert.equal(await result, false);
    assert.equal(reads, 2);
    assert.equal(harness.nextTimerDelay(), 1000);
});

test("focus and visibility coalesce into one follow-up native refresh", async () => {
    let reads = 0;
    let finish;
    const harness = makeHarness({configurationResponse: () => ++reads === 2
        ? new Promise(resolve => {finish = resolve;})
        : {kind: "configuration", state: configurationState()}});
    await settle();
    harness.focus(); harness.show(); harness.focus(); harness.show();
    assert.equal(reads, 2);
    finish({kind: "configuration", state: configurationState()});
    await settle();
    assert.equal(reads, 3);
    assert.equal(await harness.runTimer(), false);
});

test("foreground transition rereads native after an older refresh completes", async () => {
    let reads = 0;
    let finish;
    const connected = configurationState({ethereum: 1, solana: 0});
    connected.ethereum.address = "0x0000000000000000000000000000000000000001";
    let nativeState = connected;
    const harness = makeHarness({configurationResponse: () => ++reads === 2
        ? new Promise(resolve => {finish = resolve;})
        : {kind: "configuration", state: nativeState}});
    await settle();
    harness.focus();
    harness.context.document.visibilityState = "hidden";
    nativeState = configurationState({ethereum: 2, solana: 0});
    harness.show();
    assert.equal(reads, 2);

    finish({kind: "configuration", state: connected});
    await settle();

    assert.equal(reads, 3);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), nativeState);
    assert.deepEqual(harness.postedMessages.at(-1).message.response.state, publicConfiguration(nativeState));
    assert.equal(await harness.runTimer(), false);
});

test("foreground transition also refreshes a pending initial snapshot", async () => {
    let reads = 0;
    let finish;
    const oldState = configurationState({ethereum: 1, solana: 0});
    oldState.ethereum.address = "0x0000000000000000000000000000000000000001";
    const currentState = configurationState({ethereum: 2, solana: 0});
    const harness = makeHarness({configurationResponse: () => ++reads === 1
        ? new Promise(resolve => {finish = resolve;})
        : {kind: "configuration", state: currentState}});
    harness.context.document.visibilityState = "hidden";
    harness.show();
    finish({kind: "configuration", state: oldState});
    await settle();

    assert.equal(reads, 2);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), currentState);
});

test("focus and visibility reconcile configuration after a missed broadcast", async () => {
    let ethereumRevision = 0;
    const harness = makeHarness({configurationResponse: () => ({
        kind: "configuration",
        state: {context: "a".repeat(64), revisions: {ethereum: ethereumRevision, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
    })});
    await settle();

    ethereumRevision = 1;
    harness.focus();
    await settle();
    assert.deepEqual(harness.postedMessages.at(-1).message.response.state.revisions, {
        ethereum: 1,
        solana: 0,
    });

    ethereumRevision = 2;
    harness.show();
    await settle();
    assert.deepEqual(harness.postedMessages.at(-1).message.response.state.revisions, {
        ethereum: 2,
        solana: 0,
    });
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 3);
});

test("focus discovers lazy revocation without replacing the generation or cancelling another provider request", async () => {
    const connected = {
        ...configurationState({ethereum: 1, solana: 1}),
        ethereum: {address: "0x0000000000000000000000000000000000000001", chainId: "0x1"},
        solana: {publicKey: "11111111111111111111111111111111"},
    };
    let current = connected;
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state: current}),
        sendMessage: message => message.subject === "message-to-wallet"
            ? {id: 8, requestToken, admissionKind: "new", approvalRequired: true, state: connected}
            : message.subject === "getResponse"
                ? {kind: "result", id: 8, provider: "solana", name: "connect",
                    result: {publicKey: connected.solana.publicKey}, approvalCommitted: false, state: current}
                : undefined,
    });
    await settle();
    const generation = harness.generation();
    harness.dispatchPage("request", {
        id: 8, provider: "solana", name: "connect",
        body: {publicKey: connected.solana.publicKey, object: {}},
    });
    await settle();
    assert.equal(harness.context.bigWalletRequests.size, 1);

    current = {...connected, revisions: {ethereum: 2, solana: 1},
        ethereum: {address: "", chainId: "0x1"}};
    harness.focus();
    await settle();
    assert.equal(harness.generation(), generation);
    assert.equal(harness.installedGenerations.length, 1);
    assert.equal(harness.context.bigWalletRequests.size, 1);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), current);
    harness.context.bigWalletPublishConfiguration(connected, "https://wallet.example", generation);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), current);

    await harness.runTimer();
    const terminal = harness.postedMessages.at(-1).message;
    assert.equal(terminal.response.kind, "result");
    assert.equal(terminal.response.id, 8);
    assert.equal(terminal.providerGeneration, generation);
    assert.deepEqual(terminal.response.state, publicConfiguration(current));
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("late enqueue acknowledgement after provider replacement preserves current configuration and both request lifetimes", async () => {
    const initial = configurationState({ethereum: 1, solana: 5});
    const current = configurationState({ethereum: 1, solana: 6});
    const currentToken = "123e4567-e89b-12d3-a456-426614174001";
    let configuration = initial;
    let finishEnqueue;
    let admissions = 0;
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state: configuration}),
        sendMessage: message => {
            if (message.subject === "message-to-wallet") {
                admissions += 1;
                if (admissions === 1) { return new Promise(resolve => { finishEnqueue = resolve; }); }
                return {id: 7, requestToken: currentToken, admissionKind: "new", approvalRequired: true, state: current};
            }
            if (message.subject === "getResponse") {
                return {kind: "result", id: 7, provider: "ethereum", name: "requestAccounts", result: [],
                    approvalCommitted: false, state: message.requestToken === requestToken ? initial : current};
            }
            throw new Error(`Unexpected message ${message.subject}`);
        },
    });
    await settle();
    const oldGeneration = harness.generation();
    harness.dispatchPage("request", dappRequest());
    await settle();
    assert.equal(typeof finishEnqueue, "function");
    const oldRequest = [...harness.context.bigWalletRequests.values()][0];
    assert.equal(oldRequest.model.phase, "enqueuing");

    configuration = current;
    vm.runInContext(`{
        const generation = bigWalletNextGeneration();
        bigWalletProviderGeneration = generation;
        if (!bigWalletInstallProvider(generation)) { throw new Error("Provider replacement failed"); }
        bigWalletConfigurationState = undefined;
        void bigWalletLoadConfiguration(generation, 0, true);
    }`, harness.context);
    await settle();
    const currentGeneration = harness.generation();
    assert.notEqual(currentGeneration, oldGeneration);
    const expectedCache = {configurationKey: "https://wallet.example", providerGeneration: currentGeneration, state: current};
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState), expectedCache);
    const published = harness.postedMessages.length;

    finishEnqueue({id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: initial});
    await settle();
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState), expectedCache);
    assert.equal(harness.postedMessages.length, published);
    assert.equal(oldRequest.model.requestToken, requestToken);
    assert.equal(oldRequest.model.phase, "waiting");

    harness.dispatchPage("request", dappRequest(), currentGeneration);
    await settle();
    assert.equal(admissions, 2);
    assert.equal(harness.context.bigWalletRequests.size, 2);
    const enqueued = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.equal(enqueued[1].authority.revisions.solana, 6);
    assert.notEqual(enqueued[0].enqueueAttempt, enqueued[1].enqueueAttempt);
    await harness.runTimer();
    await harness.runTimer();
    const polls = harness.runtimeMessages.filter(message => message.subject === "getResponse");
    assert.deepEqual(polls.map(message => message.requestToken), [requestToken, currentToken]);
    const terminals = harness.postedMessages.filter(({message}) => message.response?.kind === "result").map(({message}) => message);
    assert.deepEqual(terminals.map(message => message.providerGeneration), [oldGeneration, currentGeneration]);
    assert.equal(terminals.every(message => message.id === 7), true);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState), expectedCache);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("synthetic focus and visibility events do not reconcile configuration", async () => {
    const harness = makeHarness();
    await settle();

    harness.focus({isTrusted: false});
    harness.show({isTrusted: false});
    await settle();

    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "getLatestConfiguration";
    }).length, 1);
});

test("a replacement generation accepts its own lower revision baseline", async () => {
    let readCount = 0;
    const harness = makeHarness({configurationResponse() {
        readCount += 1;
        return {
            kind: "configuration",
            state: {context: "a".repeat(64), revisions: {ethereum: readCount === 1 ? 5 : 1, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
        };
    }});
    await settle();

    const replacementGeneration = "inpage:replacement";
    harness.context.bigWalletProviderGeneration = replacementGeneration;
    await harness.context.bigWalletLoadConfiguration(replacementGeneration, 0);
    assert.equal(readCount, 2);
    assert.deepEqual(harness.postedMessages.at(-1).message, {
        direction: "big-wallet-content-v1",
        kind: "response",
        response: {
            kind: "configuration",
            state: {revisions: {ethereum: 1, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
        },
        id: harness.postedMessages.at(-1).message.id,
        providerGeneration: replacementGeneration,
    });

    await harness.context.bigWalletLoadConfiguration(replacementGeneration, 1);
    assert.equal(readCount, 3);
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.kind === "configurationError";
    }), false);
});

test("a new native context replaces the provider generation before publishing accounts", async () => {
    let context = "a".repeat(64);
    const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: configurationState({ethereum: 0, solana: 0}, context)})});
    await settle();
    const previous = harness.generation();
    context = "b".repeat(64);
    harness.focus();
    await settle();
    assert.notEqual(harness.generation(), previous);
    assert.equal(harness.installedGenerations.length, 2);
    assert.equal(harness.postedMessages.at(-1).message.providerGeneration, harness.generation());
    assert.equal(harness.context.bigWalletConfigurationState.state.context, context);
    const configurations = harness.postedMessages.filter(({message}) => message.response?.kind === "configuration");
    assert.ok(configurations.some(({message}) => message.response.state.revisions.ethereum === Number.MAX_SAFE_INTEGER));
    for (const {message} of configurations) {
        assert.deepEqual(Object.keys(message.response.state).sort(), ["ethereum", "revisions", "solana"]);
        assert.equal(harness.context.BigWalletProtocol.isValid("ContentToPage", message), true);
    }
});

test("provider replacement only starts polls for transfers when ordinary acknowledgements arrive", async () => {
    const ethereum = {address: "0x" + "1".repeat(40), chainId: "0x1"};
    const accounts = {...dappRequest(), body: {...ethereum, object: {}}};
    const transaction = {from: ethereum.address, to: "0x" + "2".repeat(40), value: "0x1", data: "0x"};
    const transfer = {id: 8, provider: "ethereum", name: "signTransaction", body: {...ethereum, object: transaction}};
    for (const trigger of ["refresh", "acknowledgement"]) {
        const initial = {...configurationState({ethereum: 1, solana: 0}), ethereum, ethereumNonceEpoch: "b".repeat(64)};
        const replacement = configurationState(undefined, "c".repeat(64));
        const ordinary = deferred();
        let state = initial;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state}),
            sendMessage: request => {
                if (request.subject === "message-to-wallet") {
                    return request.message.id === 7 ? ordinary.promise :
                        {id: 8, requestToken, admissionKind: "new", approvalRequired: true, state: initial};
                }
                if (isResponsePoll(request)) { return {id: request.id, missing: true}; }
            },
        });
        await settle();
        const original = harness.generation();
        harness.dispatchPage("request", accounts);
        harness.dispatchPage("request", transfer);
        await settle();
        const enqueues = harness.runtimeMessages.filter(request => request.subject === "message-to-wallet");
        assert.deepEqual(enqueues.map(request => request.message), [accounts, transfer]);
        state = replacement;
        if (trigger === "refresh") {
            harness.focus();
            await settle();
        }
        ordinary.resolve({id: 7, requestToken: "223e4567-e89b-12d3-a456-426614174000",
            admissionKind: "replay", approvalRequired: false, state: trigger === "refresh" ? initial : replacement});
        await settle();
        await harness.runTimer();
        assert.deepEqual(harness.runtimeMessages.filter(isResponsePoll).map(request => request.id), [8]);
        assert.notEqual(harness.generation(), original);
        assert.equal(harness.context.bigWalletRequests.size, 0);
    }
});

test("a recovered hash and a transfer in uncertain enqueue backoff both reach the page before replacement", async () => {
    let state = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const hash = "0x" + "ab".repeat(32);
    const unknown = "Transaktionsstatus unbekannt.";
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state}),
        sendMessage: message => {
            if (message.subject === "message-to-wallet" && message.message.id === 9) {
                return {id: 9, requestToken, admissionKind: "new", approvalRequired: true, state};
            }
            if (message.subject === "getResponse" && message.id === 9) {
                return {kind: "result", id: 9, provider: "ethereum", name: "signTransaction", result: hash, approvalCommitted: true, state};
            }
        },
    });
    await settle();
    harness.context.browser.i18n = {getMessage: key => key === "transaction_submission_unknown" ? unknown : ""};
    const original = harness.generation();
    harness.dispatchPage("request", {...dappRequest(), name: "signTransaction"});
    harness.dispatchPage("request", {...dappRequest(9), name: "signTransaction"});
    await settle();
    const [{model: transfer}] = harness.context.bigWalletRequests.values();
    assert.equal(transfer.enqueueSent, true);
    assert.equal(transfer.operation.kind, "scheduled");
    assert.ok(harness.nextTimerDelay() > 0);

    state = {...state, context: "c".repeat(64)};
    await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", responsesReady: true, workflowVersion: 5});
    for (let step = 0; step < 12 && harness.generation() === original; step++) {
        assert.equal(await harness.runTimer(), true);
    }

    assert.notEqual(harness.generation(), original);
    const messages = harness.postedMessages.map(({message}) => message);
    const terminals = messages.filter(message => message.providerGeneration === original && message.response?.id === transfer.message.id);
    assert.equal(terminals.length, 1);
    assert.equal(terminals[0].response.error.code, -32603);
    assert.equal(terminals[0].response.error.message, unknown);
    assert.equal(terminals[0].response.error.data, undefined);
    const replacement = messages.findIndex(message => message.kind === "replaceProvider");
    assert.ok(messages.indexOf(terminals[0]) < replacement);
    const confirmed = messages.filter(message => message.providerGeneration === original && message.response?.id === 9);
    assert.equal(confirmed.length, 1);
    assert.equal(confirmed[0].response.result, hash);
    assert.ok(messages.indexOf(confirmed[0]) < replacement);
    const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet" && message.message.id === transfer.message.id);
    assert.ok(attempts.every(message => message.enqueueAttempt === transfer.enqueueAttempt && message.authority.context !== state.context));
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("a conflicting configuration cannot discard an acknowledged broadcast receipt or change the cached authority", async () => {
    const initial = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const conflict = {...initial, ethereum: {...initial.ethereum, chainId: "0x2"}};
    const hash = "0x" + "ab".repeat(32);
    const signature = "2".repeat(88);
    const unknown = {code: -32603, message: "Transaction submission status is unknown.", data: {transactionHash: hash}};
    const failure = {code: -32603, message: "Transaction submission status is unknown."};
    const unauthorized = {code: 4100, message: "Account changed"};
    for (const [provider, acknowledged, terminal, expected] of [
        ["ethereum", true, {result: hash}, hash],
        ["solana", true, {result: signature}, signature],
        ["ethereum", true, {kind: "error", error: unknown}, unknown],
        ["ethereum", false, {kind: "error", error: unauthorized}, unauthorized],
        ["ethereum", true, {result: hash, approvalCommitted: false}, failure],
        ["ethereum", true, {result: hash, name: "personalSign"}, failure],
        ["ethereum", true, {result: "invalid"}, failure],
        ["ethereum", false, {result: hash}, failure],
    ]) {
        const id = provider === "ethereum" ? 7 : 8;
        const name = provider === "ethereum" ? "signTransaction" : "signAndSendTransaction";
        const reply = terminal.kind === "error"
            ? {id, name, provider, state: conflict, ...terminal}
            : {id, name, provider, state: conflict, kind: "result", approvalCommitted: true, ...terminal};
        const harness = makeHarness({
            configurationResponse: {kind: "configuration", state: initial},
            sendMessage: message => {
                if (message.subject === "message-to-wallet") {
                    return acknowledged ? {id, requestToken, admissionKind: "new", approvalRequired: false, state: initial} : reply;
                }
                if (message.subject === "getResponse") { return reply; }
            },
        });
        await settle();
        const generation = harness.generation();
        const body = provider === "ethereum" ? dappRequest().body : {publicKey: "11111111111111111111111111111111", object: {}};
        harness.dispatchPage("request", {id, name, provider, body});
        await settle();
        if (acknowledged) { await harness.runTimer(); }
        const replies = harness.postedMessages.filter(({message}) => message.response?.id === id);
        assert.equal(replies.length, 1);
        const {response, providerGeneration} = replies[0].message;
        assert.equal(providerGeneration, generation);
        assert.equal(response.state, null);
        assert.deepEqual(clone(response.result ?? response.error), expected);
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), initial);
        assert.equal(harness.installationAttempts(), 1);
    }
});

test("a fresh configuration confirms a revision conflict and restores the nonce epoch in a new provider", async () => {
    let state = configurationState();
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state}),
        sendMessage: ({message}) => message && nativeAdmissionRejection(message.id),
    });
    await settle();
    const original = harness.generation();
    state = {...state, solana: {publicKey: "11111111111111111111111111111111"}, ethereumNonceEpoch: "b".repeat(64)};
    harness.dispatchPage("request", {...dappRequest(7), name: "signTransaction"});
    await settle();
    assert.equal(harness.installationAttempts(), 2);
    assert.notEqual(harness.generation(), original);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
    harness.dispatchPage("request", {...dappRequest(9), name: "signTransaction"});
    await settle();
    const enqueues = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.deepEqual(enqueues.map(message => [message.message.id, message.authority.ethereumNonceEpoch]), [[9, state.ethereumNonceEpoch]]);
    assert.equal(await harness.runTimer(), false);
});

test("a stale configuration read cannot replace a provider whose cached authority changed during the read", async () => {
    const baseline = configurationState(), current = configurationState({ethereum: 1, solana: 0});
    let reads = 0, finish;
    const harness = makeHarness({
        configurationResponse: () => ++reads === 2 ? new Promise(resolve => { finish = resolve; })
            : {kind: "configuration", state: reads === 1 ? baseline : current},
        sendMessage: ({message}) => message && {kind: "result", id: message.id, provider: "ethereum", name: "requestAccounts",
            approvalCommitted: false, result: [], state: current},
    });
    await settle();
    harness.focus();
    harness.dispatchPage("request", dappRequest());
    await settle();
    finish({kind: "configuration", state: {...current, ethereum: {...current.ethereum, chainId: "0x2"}}});
    await settle();
    assert.equal(harness.installationAttempts(), 1);
    assert.equal(await harness.runTimer(), true);
    assert.equal(reads, 3);
    assert.equal(harness.installationAttempts(), 1);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), current);
});

test("a pending admission retry stays uncertain while a confirmed conflict replaces its provider", async () => {
    const publicKey = "11111111111111111111111111111111";
    const name = "signAndSendTransaction";
    let state = {...configurationState(), solana: {publicKey}}, attempts = 0, finish;
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state}),
        sendMessage: ({message}) => {
            if (message && ++attempts === 2) { return new Promise(resolve => { finish = resolve; }); }
        },
    });
    await settle();
    const original = harness.generation();
    harness.dispatchPage("request", {id: 8, name, provider: "solana", body: {publicKey, object: {}}});
    await settle();
    await harness.runTimer();
    state = {...state, solana: null};
    harness.focus();
    await settle();
    finish({admissionRefusal: "unauthorized", reply: {
        kind: "error", id: 8, name, provider: "solana", state, error: {code: 4100, message: "Changed"},
    }});
    await settle();
    const replies = harness.postedMessages.filter(({message}) => message.providerGeneration === original && message.response?.id === 8);
    assert.equal(replies.length, 1);
    assert.deepEqual(replies[0].message.response.error, {code: -32603, message: "Transaction submission status is unknown."});
    assert.notEqual(harness.generation(), original);
});

test("replacement delivers only the committed Solana broadcast signature to the original generation", async () => {
    for (const [refreshFirst, committed] of [[false, true], [true, true], [true, false]]) {
        const id = 8;
        const publicKey = "11111111111111111111111111111111";
        const signature = "2".repeat(88);
        let state = {...configurationState(), solana: {publicKey}};
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state}),
            sendMessage: message => {
                if (message.subject === "message-to-wallet") {
                    return {id, requestToken, admissionKind: "new", approvalRequired: true, state};
                }
                if (message.subject === "getResponse") {
                    return {kind: "result", id, provider: "solana", name: "signAndSendTransaction",
                        result: signature, approvalCommitted: committed, state};
                }
            },
        });
        await settle();
        const original = harness.generation();
        harness.dispatchPage("request", {id, provider: "solana", name: "signAndSendTransaction",
            body: {publicKey, object: {}}});
        await settle();
        state = configurationState(undefined, "b".repeat(64));
        if (refreshFirst) { harness.focus(); await settle(); }
        else { await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", responsesReady: true, workflowVersion: 5}); }
        for (let step = 0; step < 12 && harness.generation() === original; step++) { await harness.runTimer(); }

        assert.notEqual(harness.generation(), original);
        const messages = harness.postedMessages.map(({message}) => message);
        const replies = messages.filter(message => message.providerGeneration === original && message.response?.id === id);
        assert.equal(replies.length, 1);
        assert.ok(messages.indexOf(replies[0]) < messages.findIndex(message => message.kind === "replaceProvider"));
        assert.equal(replies[0].response.state, null);
        assert.equal(replies[0].response.kind, committed ? "result" : "error");
        assert.equal(replies[0].response.result, committed ? signature : undefined);
    }
});

for (const persistent of [false, true]) {
    test(persistent ? "persistent provider replacement failure stops retrying and keeps old authority disabled"
        : "a failed provider replacement blocks old authority and recovers without another focus", async () => {
        let state = configurationState();
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state}),
            failInstallation: attempt => persistent ? attempt > 1 : attempt === 2,
            sendMessage: message => nativeAdmissionRejection(message.message.id),
        });
        await settle();
        const original = harness.generation();
        state = configurationState(undefined, "c".repeat(64));
        harness.focus();
        await settle();
        assert.equal(harness.installationAttempts(), 2);

        async function assertOldRequestIsBlocked(id) {
            harness.dispatchPage("request", dappRequest(id), original, 0);
            await settle();
            assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
            assert.equal(harness.postedMessages.find(({message}) => message.providerGeneration === original &&
                message.response?.id === id)?.message.response.kind, "error");
        }

        await assertOldRequestIsBlocked(11);
        for (let step = 0; step < 12 && harness.pendingTimers(); step++) { await harness.runTimer(); }
        assert.equal(harness.pendingTimers(), 0);
        assert.ok(harness.installationAttempts() > 2);
        if (persistent) {
            assert.equal(harness.installedGenerations.length, 1);
            await assertOldRequestIsBlocked(13);
            assert.equal(harness.pendingTimers(), 0);
        } else {
            assert.notEqual(harness.generation(), original);
            assert.equal(harness.installedGenerations.length, 2);
            assert.equal(harness.context.bigWalletConfigurationState.state.context, state.context);
            harness.dispatchPage("request", dappRequest(13));
            await settle();
            const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
            assert.equal(attempts.length, 1);
            assert.equal(attempts[0].authority.context, state.context);
        }
    });
}

test("a stuck transfer poll bounds how long the old provider can survive a profile reset", async () => {
    let state = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state}),
        sendMessage: message => message.subject === "message-to-wallet"
            ? {id: message.message.id, requestToken, admissionKind: "new", approvalRequired: true, state}
            : new Promise(() => {}),
    });
    await settle();
    const previous = harness.generation();
    harness.dispatchPage("request", {...dappRequest(), name: "signTransaction"});
    await settle();
    state = {...state, context: "c".repeat(64)};
    harness.focus();
    await settle();
    while (harness.nextTimerDelay() === 0) { await harness.runTimer(); }
    assert.equal(harness.generation(), previous);
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "getResponse").length, 1);
    assert.equal(harness.nextTimerDelay(), harness.context.bigWalletResponsePollTimeout);
    harness.advance(harness.context.bigWalletResponsePollTimeout);
    while (harness.nextTimerDelay() === 0) { await harness.runTimer(); }
    assert.notEqual(harness.generation(), previous);
    assert.equal(harness.context.bigWalletConfigurationState.state.context, state.context);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    const terminal = harness.postedMessages.find(({message}) => message.providerGeneration === previous &&
        message.response?.id === 7 && message.response.name === "signTransaction");
    assert.equal(terminal.message.response.error.code, -32603);
    assert.match(terminal.message.response.error.message, /submission status is unknown/i);
    assert.equal(terminal.message.response.error.data, undefined);
});

test("stale terminal snapshots reach the provider with their original revisions", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    const harness = makeHarness({sendMessage: message => {
        if (message.subject !== "message-to-wallet") { return undefined; }
        return {
            kind: "result",
            id: 7,
            name: "requestAccounts",
            provider: "ethereum",
            state: {context: "a".repeat(64), revisions: {ethereum: 1, solana: 0}, ethereum: {address: address, chainId: "0x1"}, solana: null},
            result: [address],
            approvalCommitted: false,
        };
    }});
    await settle();
    harness.context.bigWalletPublishConfiguration({context: "a".repeat(64), revisions: {ethereum: 2, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null}, "https://wallet.example", harness.generation());
    harness.dispatchPage("request", dappRequest(7));
    await settle();

    const terminal = harness.postedMessages.at(-1).message;
    assert.equal(terminal.response.id, 7);
    assert.deepEqual(terminal.response.state, {
        revisions: {ethereum: 1, solana: 0},
        ethereum: {address, chainId: "0x1"}, solana: null,
    });
    assert.equal(terminal.response.configurationMatch, undefined);
    assert.equal(terminal.suppressProviderUpdate, undefined);
});

test("mixed provider revisions cross the content relay unchanged", async () => {
    const harness = makeHarness({configurationResponse: {
        kind: "configuration",
        state: {
            context: "a".repeat(64),
            revisions: {ethereum: 5, solana: 2},
            ethereum: {address: "", chainId: "0x2"},
            solana: null,
        },
    }});
    await settle();
    const state = {
        context: "a".repeat(64),
        revisions: {ethereum: 4, solana: 3},
        ethereum: {address: "", chainId: "0x1"},
        solana: {publicKey: "11111111111111111111111111111111"},
    };
    harness.context.bigWalletPublishConfiguration(state, "https://wallet.example", harness.generation());
    assert.deepEqual(harness.postedMessages.at(-1).message.response, {
        kind: "configuration", state: publicConfiguration(state),
    });
    assert.equal(harness.postedMessages.length, 2);
});

test("a malformed revisioned terminal fails closed", async () => {
    for (const delivery of ["immediate", "retained"]) {
        const response = {
            kind: "result",
            id: 7,
            name: "requestAccounts",
            provider: "ethereum",
            state: {context: "a".repeat(64), ethereum: {address: "0x0000000000000000000000000000000000000001", chainId: "0x1"}, solana: null},
            result: ["0x0000000000000000000000000000000000000001"],
            approvalCommitted: false,
        };
        const harness = makeHarness({sendMessage: message => {
            if (message.subject === "message-to-wallet") {
                return delivery === "immediate" ? response : {
                    id: 7,
                    requestToken,
                    admissionKind: "new", approvalRequired: false,
                    state: configurationState(),
                };
            }
            return message.subject === "getResponse" ? response : undefined;
        }});
        await settle();
        harness.dispatchPage("request", dappRequest(7));
        await settle();
        if (delivery === "retained") { await harness.runTimer(); }

        const terminal = harness.postedMessages.at(-1).message;
        assert.equal(terminal.response.id, 7);
        assert.equal(terminal.response.error?.code, -32603);
        assert.equal(terminal.response.result, undefined);
        assert.equal(terminal.response.state, null);
        assert.equal(terminal.response.configurationMatch, undefined);
        assert.equal(terminal.suppressProviderUpdate, undefined);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("page-authored unknown provider requests never enter the relay", async () => {
    const harness = makeHarness();
    await settle();
    harness.dispatchPage("request", {
        id: 6,
        name: "switchAccount",
        provider: "unknown",
        body: {
            kind: "configuration",
            state: {context: "a".repeat(64), ethereum: {address: "", chainId: "0x1"}, solana: null},
        },
    });
    await settle();
    assert.equal(harness.runtimeMessages.some(message => {
        return message.subject === "message-to-wallet";
    }), false);
});

test("enqueues a trusted transient request with one generated attempt", async () => {
    const harness = makeHarness({sendMessage: message => message.subject ===
        "message-to-wallet" ? {
            id: 7,
            requestToken,
            admissionKind: "new", approvalRequired: true,
            state: configurationState(),
        } : undefined});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    const enqueue = harness.runtimeMessages.find(message => {
        return message.subject === "message-to-wallet";
    });
    assert.equal(Object.hasOwn(enqueue, "host"), false);
    assert.equal(Object.hasOwn(enqueue, "configurationKey"), false);
    assert.match(enqueue.enqueueAttempt, /^[0-9a-f]{32}$/);
    assert.equal(
        enqueue.admissionDeadline - harness.now(),
        15 * 60 * 1000
    );
    assert.equal(Number.isSafeInteger(enqueue.admissionDeadline), true);
    assert.deepEqual(enqueue.approvalWindow, {deadline: enqueue.admissionDeadline, remaining: 900_000});
    assert.deepEqual(enqueue.message, dappRequest());
});

test("a lost transaction acknowledgement retains one projected attempt and expires with only a handle", async () => {
    const state = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    let admissions = 0;
    const harness = makeHarness({
        configurationResponse: () => ({kind: "configuration", state}),
        sendMessage(message) {
            if (message.subject === "message-to-wallet" && ++admissions === 2) {
                return {id: 7, requestToken, admissionKind: "replay", approvalRequired: true, state};
            }
            if (message.subject === "expireResponse") { return {id: 7, missing: true}; }
        },
    });
    await settle();
    const to = "0x" + "12".repeat(20);
    const data = "0x" + "ab".repeat(2048);
    const source = {to, input: data, traceMetadata: "x".repeat(8192), nonce: "0x7"};
    harness.dispatchPage("request", {...dappRequest(), name: "signTransaction",
        body: {address: "", chainId: "0x1", object: source}});
    await settle();
    await harness.runTimer();
    const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.equal(attempts.length, 2);
    assertAdmissionRetry(attempts[0], attempts[1], harness.now());
    assert.deepEqual(attempts[0].message.body.object, {to, data});
    const [waiting] = harness.context.bigWalletRequests.values();
    assert.equal(Object.hasOwn(waiting.model.message, "body"), false);
    harness.advance(900_000);
    await harness.runTimer();
    const expiry = harness.runtimeMessages.at(-1);
    assert.equal(expiry.subject, "expireResponse");
    assert.equal(expiry.requestToken, requestToken);
    const size = value => Buffer.byteLength(JSON.stringify(value));
    assert.ok(size(expiry) < 256);
    assert.ok(size(attempts[0]) < size(source));
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("a lost enqueue reply retries the identical attempt", async () => {
    let calls = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject !== "message-to-wallet") { return undefined; }
        calls += 1;
        return calls === 1 ? undefined : {
            id: 8,
            requestToken,
            admissionKind: "new", approvalRequired: true,
            state: configurationState(),
        };
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(8));
    await settle();
    await harness.runTimer();
    const enqueues = harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet";
    });
    assert.equal(enqueues.length, 2);
    assertAdmissionRetry(enqueues[0], enqueues[1], harness.now());
});

test("replacement generations do not alias an old pending request ID", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    const originalGeneration = harness.generation();
    const request = dappRequest(23);
    harness.dispatchPage("request", request, originalGeneration);
    await settle();

    harness.reevaluate();
    harness.dispatchPage("request", request, originalGeneration);
    await settle();
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet" && message.message.id === 23;
    }).length, 1);

    const replacementGeneration =
        "inpage:replacement:00000001000000020000000300000004";
    harness.context.bigWalletProviderGeneration = replacementGeneration;
    await harness.context.bigWalletLoadConfiguration(replacementGeneration, 0);
    harness.dispatchPage("request", request, replacementGeneration);
    await settle();

    const enqueues = harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet" && message.message.id === 23;
    });
    assert.equal(enqueues.length, 2);
    assert.notEqual(enqueues[0].enqueueAttempt, enqueues[1].enqueueAttempt);
    assert.deepEqual(
        Array.from(
            harness.context.bigWalletRequests.values(),
            state => state.generation
        ).sort(),
        [originalGeneration, replacementGeneration].sort()
    );
});

test("Ethereum transactions keep their original nonce epoch across admission retries", async () => {
    const issued = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const refreshed = {...configurationState(), ethereumNonceEpoch: "e".repeat(64)};
    for (const initial of [configurationState(), issued]) {
        let latest = initial;
        let attempts = 0;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state: latest}),
            sendMessage: message => {
                if (message.subject !== "message-to-wallet" || ++attempts === 1) { return undefined; }
                return {id: message.message.id, requestToken, admissionKind: "replay", approvalRequired: true, state: initial};
            },
        });
        await settle();
        harness.dispatchPage("request", {...dappRequest(10), name: "signTransaction"});
        await settle();
        if (!initial.ethereumNonceEpoch) {
            assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
            latest = issued;
            await harness.runTimer();
        }
        latest = refreshed;
        harness.focus();
        await settle();
        await harness.runTimer();
        harness.dispatchPage("request", {...dappRequest(11), name: "signTransaction"});
        harness.dispatchPage("request", {...dappRequest(12), name: "signPersonalMessage"});
        await settle();

        const enqueues = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.deepEqual(enqueues.map(message => message.message.id), [10, 10, 11, 12]);
        assertAdmissionRetry(enqueues[0], enqueues[1], harness.now());
        assert.equal(enqueues[0].authority.ethereumNonceEpoch, issued.ethereumNonceEpoch);
        assert.equal(enqueues[2].authority.ethereumNonceEpoch, refreshed.ethereumNonceEpoch);
        assert.equal(Object.hasOwn(enqueues[3].authority, "ethereumNonceEpoch"), false);
        assert.ok(harness.postedMessages.every(({message}) => !Object.hasOwn(message.response?.state ?? {}, "ethereumNonceEpoch")));
    }
});

test("invalid refusal envelopes retry the same admission without retiring the nonce epoch", async () => {
    const state = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const request = {...dappRequest(10), name: "signTransaction"};
    const reply = {kind: "error", id: 10, name: request.name, provider: request.provider, state,
        error: {code: 4100, message: "Changed"}};
    for (const invalid of [
        {admissionRefusal: "unknown", reply},
        {admissionRefusal: "expired", reply},
        {admissionRefusal: "staleNonceEpoch", reply, extra: true},
        {admissionRefusal: "staleNonceEpoch", reply: {...reply, id: 11}},
        {admissionRefusal: "staleNonceEpoch", reply: {...reply, name: "signPersonalMessage"}},
        {admissionRefusal: "staleNonceEpoch", reply: {...reply, provider: "solana"}},
        {admissionRefusal: "staleNonceEpoch", reply: {...reply, state: null}},
    ]) {
        const harness = makeHarness({configurationResponse: {kind: "configuration", state}, sendMessage: () => invalid});
        await settle();
        harness.dispatchPage("request", request);
        await settle();
        assert.equal(harness.nextTimerDelay(), 500);
        await harness.runTimer();
        const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(attempts.length, 2);
        assertAdmissionRetry(attempts[0], attempts[1], harness.now());
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "getLatestConfiguration").length, 1);
        assert.equal(harness.context.bigWalletConfigurationState.state.ethereumNonceEpoch, state.ethereumNonceEpoch);
        assert.equal(harness.postedMessages.some(({message}) => message.response?.id === request.id), false);
    }
});

test("a rejected nonce epoch waits for a fresh configuration without a worker notification", async () => {
    const issued = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    const reported = {...issued, ethereumNonceEpoch: "c".repeat(64)};
    const verified = {...issued, ethereumNonceEpoch: "e".repeat(64)};
    for (const overlap of [false, true]) {
        let reads = 0, finishEarlierRead, finishFreshRead;
        const harness = makeHarness({
            configurationResponse: () => {
                if (++reads === 1) { return {kind: "configuration", state: issued}; }
                if (overlap && reads === 2) { return new Promise(resolve => { finishEarlierRead = resolve; }); }
                return new Promise(resolve => { finishFreshRead = resolve; });
            },
            sendMessage: ({message}) => message?.id === 10
                ? {admissionRefusal: "staleNonceEpoch", reply: {
                    kind: "error", id: 10, name: "signTransaction", provider: "ethereum", state: reported, error: {code: 4100, message: "Changed"},
                }}
                : undefined,
        });
        await settle();
        if (overlap) { harness.focus(); }
        harness.dispatchPage("request", {...dappRequest(10), name: "signTransaction"});
        await settle();
        const enqueues = () => harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(harness.postedMessages.find(({message}) => message.id === 10).message.response.error.code, 4100);
        harness.dispatchPage("request", {...dappRequest(11), name: "signTransaction"});
        await settle();
        if (overlap) {
            finishEarlierRead({kind: "configuration", state: issued});
            await settle();
        }
        assert.deepEqual(enqueues().map(({message}) => message.id), [10]);
        finishFreshRead({kind: "configuration", state: verified});
        await settle();
        assert.deepEqual(enqueues().map(({message, authority}) => [message.id, authority.ethereumNonceEpoch]),
            [[10, issued.ethereumNonceEpoch], [11, verified.ethereumNonceEpoch]]);
    }
});

test("a stale authority rejection after a lost acknowledgement reports unknown and preserves the original retry identity", async () => {
    const issued = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
    for (const change of ["new epoch", "already refreshed", "new context"]) {
        const reported = {...issued, context: change === "new context" ? "d".repeat(64) : issued.context, ethereumNonceEpoch: "c".repeat(64)};
        const verified = {...reported, ethereumNonceEpoch: "e".repeat(64)};
        let reads = 0, sends = 0, finishRetry;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state: ++reads === 1 ? issued : verified}),
            sendMessage: ({message}) => {
                if (message?.id === 10 && ++sends === 2) { return new Promise(resolve => { finishRetry = resolve; }); }
            },
        });
        await settle();
        harness.dispatchPage("request", {...dappRequest(10), name: "signTransaction"});
        await settle();
        await harness.runTimer();
        if (change === "already refreshed") {
            await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5});
            await settle();
        }
        finishRetry({admissionRefusal: change === "new context" ? "unauthorized" : "staleNonceEpoch", reply: {
            kind: "error", id: 10, name: "signTransaction", provider: "ethereum", state: reported, error: {code: 4100, message: "Changed"},
        }});
        await settle();
        const replies = harness.postedMessages.filter(({message}) => message.response?.id === 10);
        assert.equal(replies.length, 1);
        assert.deepEqual(replies[0].message.response.error, {code: -32603, message: "Transaction submission status is unknown."});
        harness.dispatchPage("request", {...dappRequest(11), name: "signTransaction"});
        await settle();
        const enqueues = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.deepEqual(enqueues.map(({message}) => message.id), [10, 10, 11]);
        assertAdmissionRetry(enqueues[0], enqueues[1], harness.now());
        assert.equal(enqueues[2].authority.ethereumNonceEpoch, verified.ethereumNonceEpoch);
        assert.equal(reads, 2);
    }
});

test("Solana admission retries report unknown submission when the broadcast authority changed", async () => {
    const publicKey = "11111111111111111111111111111111";
    const issued = {...configurationState(), solana: {publicKey}, ethereumNonceEpoch: "b".repeat(64)};
    const newContext = {...issued, context: "d".repeat(64)};
    const revoked = {...issued, solana: null, revisions: {...issued.revisions, solana: 1}};
    const rolledBack = {...issued, solana: null};
    const ethereumChanged = {...issued, revisions: {...issued.revisions, ethereum: 1}, ethereumNonceEpoch: "c".repeat(64)};
    for (const [name, loseAck, reported, expectedCode] of [
        ["signAndSendTransaction", true, newContext, -32603],
        ["signAndSendTransaction", false, newContext, 4100],
        ["signAndSendTransaction", true, revoked, -32603],
        ["signAndSendTransaction", true, rolledBack, -32603],
        ["signAndSendTransaction", false, revoked, 4100],
        ["signAndSendTransaction", true, ethereumChanged, 4100],
        ["signTransaction", true, newContext, 4100],
    ]) {
        let attempts = 0;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state: issued}),
            sendMessage: ({message}) => {
                if (!message || (++attempts === 1 && loseAck)) { return; }
                const reply = {kind: "error", id: message.id, provider: "solana", name, state: reported, error: {code: 4100, message: "Changed"}};
                return name === "signAndSendTransaction" && reported !== ethereumChanged ? {admissionRefusal: "unauthorized", reply} : reply;
            },
        });
        await settle();
        const generation = harness.generation();
        harness.dispatchPage("request", {id: 8, provider: "solana", name, body: {publicKey, object: {}}});
        await settle();
        if (loseAck) { await harness.runTimer(); }
        const replies = harness.postedMessages.filter(({message}) => message.providerGeneration === generation && message.response?.id === 8);
        assert.equal(replies.length, 1);
        assert.deepEqual(replies[0].message.response.error, {code: expectedCode,
            message: expectedCode === 4100 ? "Changed" : "Transaction submission status is unknown."});
        const enqueues = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(enqueues.length, loseAck ? 2 : 1);
        if (loseAck) { assertAdmissionRetry(enqueues[0], enqueues[1], harness.now()); }
    }
});

test("an expired Solana admission retry cannot reject a possibly submitted payment", async () => {
    const publicKey = "11111111111111111111111111111111";
    const state = {...configurationState(), solana: {publicKey}};
    const name = "signAndSendTransaction";
    const rejected = {kind: "error", id: 8, provider: "solana", name, state: null, error: {code: 4001, message: "Canceled"}};
    for (const outcome of ["first rejection", "expired retry", "definitive rejection", "stored rejection"]) {
        let attempts = 0;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state}),
            sendMessage: message => {
                if (message.subject === "getResponse") { return {...rejected, state}; }
                if (message.subject !== "message-to-wallet") { return; }
                if (++attempts === 1 && outcome !== "first rejection") { return; }
                if (outcome === "stored rejection") {
                    return {id: 8, requestToken, admissionKind: "replay", approvalRequired: false, state};
                }
                return outcome === "definitive rejection" ? rejected : {admissionRefusal: "expired", reply: rejected};
            },
        });
        await settle();
        harness.dispatchPage("request", {id: 8, provider: "solana", name, body: {publicKey, object: {}}});
        await settle();
        if (outcome !== "first rejection") {
            harness.advance(-60 * 60 * 1000);
            harness.advance(61 * 60 * 1000);
            await harness.runTimer();
            const retries = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
            assert.equal(retries[1].replayOnly, true);
            assert.deepEqual(retries[1].approvalWindow, {deadline: harness.now(), remaining: 0});
        }
        const replies = harness.postedMessages.filter(({message}) => message.response?.id === 8);
        assert.equal(replies.length, 1);
        assert.deepEqual(replies[0].message.response.error, outcome === "expired retry"
            ? {code: -32603, message: "Transaction submission status is unknown."} : rejected.error);
    }
});

test("an unstamped transfer retains its identity and deadline through a configuration notification", async () => {
    let latest = configurationState();
    const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: latest})});
    await settle();
    const {requestTTLMilliseconds} = harness.context.bigWalletWire.WORKFLOW_POLICY;
    const deadline = harness.now() + requestTTLMilliseconds;
    const transfer = {...dappRequest(10), name: "signTransaction"};
    harness.dispatchPage("request", transfer);
    harness.dispatchPage("request", transfer);
    harness.dispatchPage("request", dappRequest(11));
    await settle();
    const enqueues = () => harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.deepEqual(enqueues().map(message => message.message.id), [11]);
    const waiting = [...harness.context.bigWalletRequests.values()].find(request => request.model.message.id === transfer.id);
    const token = waiting.model.enqueueAttempt;
    const documentSession = harness.context.bigWalletDocumentSession;
    harness.context.bigWalletPublishConfiguration({...latest, ethereumNonceEpoch: "c".repeat(64)},
        "https://wallet.example", harness.generation());
    assert.equal(harness.context.bigWalletConfigurationState.state.ethereumNonceEpoch, undefined);
    harness.reevaluate();
    harness.advance(8_000);
    latest = {...configurationState({ethereum: 2, solana: 1}), ethereumNonceEpoch: "b".repeat(64)};
    await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5});
    await settle();
    assert.deepEqual(enqueues().map(message => message.message.id), [11, 10]);
    const transferMessage = enqueues()[1];
    assert.equal(transferMessage.admissionDeadline, deadline);
    assert.deepEqual(transferMessage.approvalWindow, {deadline, remaining: requestTTLMilliseconds - 8_000});
    assert.equal(transferMessage.enqueueAttempt, token);
    assert.equal(transferMessage.documentSession, documentSession);
    assert.deepEqual(transferMessage.authority, {context: latest.context, revisions: {ethereum: 0, solana: 0},
        ethereumNonceEpoch: latest.ethereumNonceEpoch});
});

test("waiting for a nonce epoch respects request capacity and never admits after expiry or a context change", async () => {
    for (const expires of [true, false]) {
        let latest = configurationState();
        const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: latest})});
        await settle();
        const {maximumRequestsPerHost, requestTTLMilliseconds} = harness.context.bigWalletWire.WORKFLOW_POLICY;
        const generation = harness.generation();
        for (let id = 1; id <= maximumRequestsPerHost + 1; id++) {
            harness.dispatchPage("request", {...dappRequest(id), name: "signTransaction"});
        }
        await settle();
        assert.equal(harness.context.bigWalletRequests.size, maximumRequestsPerHost);
        const errors = () => harness.postedMessages.map(({message}) => message).filter(message => message.response?.kind === "error");
        assert.deepEqual(errors().map(message => message.id), [maximumRequestsPerHost + 1]);
        if (expires) {
            harness.advance(requestTTLMilliseconds);
            latest = {...latest, ethereumNonceEpoch: "b".repeat(64)};
        } else {
            latest = {...configurationState(undefined, "c".repeat(64)), ethereumNonceEpoch: "e".repeat(64)};
        }
        harness.focus();
        await settle();
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
        assert.equal(new Set(errors().map(message => message.id)).size, maximumRequestsPerHost + 1);
        assert.ok(errors().every(message => message.providerGeneration === generation));
        assert.ok(errors().every(message => message.response.error.message === "Failed to communicate with Big Wallet"));
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("a stalled configuration read cannot keep an unsent transfer alive past its admission deadline", async () => {
    let read = {kind: "configuration", state: configurationState()};
    const harness = makeHarness({configurationResponse: () => read});
    await settle();
    let releaseRead;
    read = new Promise(resolve => { releaseRead = resolve; });
    harness.dispatchPage("request", {...dappRequest(10), name: "signTransaction"});
    await settle();
    harness.advance(harness.context.bigWalletWire.WORKFLOW_POLICY.requestTTLMilliseconds);
    await harness.runTimer();
    assert.equal(harness.context.bigWalletRequests.size, 0);
    releaseRead({kind: "configuration", state: {...configurationState(), ethereumNonceEpoch: "b".repeat(64)}});
    await settle();
    assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
    assert.equal(harness.postedMessages.filter(({message}) => message.id === 10 && message.response.kind === "error").length, 1);
});

test("a wall clock rollback cannot extend an unsent transfer's wait for its nonce epoch", async () => {
    for (const finishWithStamp of [false, true]) {
        let latest = configurationState();
        const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: latest})});
        await settle();
        harness.dispatchPage("request", {...dappRequest(10), name: "signTransaction"});
        await settle();
        const {requestTTLMilliseconds} = harness.context.bigWalletWire.WORKFLOW_POLICY;
        harness.advance(-2 * requestTTLMilliseconds);
        harness.advance(requestTTLMilliseconds - 1);
        await harness.runTimer();
        assert.equal(harness.context.bigWalletRequests.size, 1);
        assert.equal(harness.nextTimerDelay(), 1);

        if (finishWithStamp) {
            harness.advance(1);
            latest = {...latest, ethereumNonceEpoch: "b".repeat(64)};
            harness.focus();
            await settle();
        } else {
            await harness.runTimer();
        }
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
        assert.equal(harness.postedMessages.filter(({message}) => message.id === 10 && message.response.kind === "error").length, 1);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("an unstamped configuration read makes new transfers wait while an earlier attempt keeps its stamp", async () => {
    const stamp = "b".repeat(64);
    let latest = {...configurationState(), ethereumNonceEpoch: stamp};
    const harness = makeHarness({configurationResponse: () => ({kind: "configuration", state: latest})});
    await settle();
    const originalGeneration = harness.generation();
    const admissions = () => harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    harness.dispatchPage("request", {...dappRequest(13), name: "signTransaction"});
    await settle();
    latest = configurationState({ethereum: 2, solana: 3});
    harness.focus();
    await settle();
    const refreshed = harness.context.bigWalletConfigurationState.state;
    assert.deepEqual(clone(refreshed.revisions), latest.revisions);
    assert.equal(refreshed.ethereumNonceEpoch, undefined);
    harness.dispatchPage("request", {...dappRequest(14), name: "signTransaction"});
    await settle();
    await harness.runTimer();
    assert.deepEqual(admissions().map(message => message.message.id), [13, 13]);
    assert.equal(admissions()[0].authority.ethereumNonceEpoch, stamp);
    assertAdmissionRetry(admissions()[0], admissions()[1], harness.now());
    latest = {...latest, ethereumNonceEpoch: "d".repeat(64)};
    harness.focus();
    await settle();
    assert.deepEqual(admissions().map(message => message.message.id), [13, 13, 14]);
    assert.equal(admissions()[2].authority.ethereumNonceEpoch, latest.ethereumNonceEpoch);

    latest = configurationState({ethereum: 0, solana: 0}, "c".repeat(64));
    harness.focus();
    await settle();
    assert.notEqual(harness.generation(), originalGeneration);
    assert.equal(harness.context.bigWalletConfigurationState.state.ethereumNonceEpoch, undefined);
    assert.ok(harness.postedMessages.every(({message}) => !Object.hasOwn(message.response?.state ?? {}, "ethereumNonceEpoch")));
});

test("an unacknowledged enqueue retries past its admission deadline", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    harness.dispatchPage("request", dappRequest(19));
    await settle();
    const first = harness.runtimeMessages.find(message => {
        return message.subject === "message-to-wallet";
    });

    harness.advance(15 * 60 * 1000);
    await harness.runTimer();
    await harness.runTimer();

    const enqueues = harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet";
    });
    assert.equal(enqueues.length, 3);
    assert.deepEqual(enqueues.map(message => message.replayOnly), [undefined, true, true]);
    for (const retry of enqueues.slice(1)) {
        assert.deepEqual(retry.approvalWindow, {deadline: first.admissionDeadline, remaining: 0});
    }
    assert.equal(harness.now() > first.admissionDeadline, true);
    assert.equal(enqueues.every(message => {
        return message.enqueueAttempt === first.enqueueAttempt &&
            message.admissionDeadline === first.admissionDeadline;
    }), true);
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 19;
    }), false);
});

test("an enqueue first reaching the wallet after a clock rollback has only its last second left", async () => {
    let sends = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject !== "message-to-wallet" || ++sends === 1) { return undefined; }
        return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    harness.advance(899_000);
    harness.advance(-900_000);
    await harness.runTimer();
    const [first, retry] = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.equal(first.admissionDeadline - harness.now(), 901_000);
    assert.deepEqual(first.approvalWindow, {deadline: first.admissionDeadline, remaining: 900_000});
    assert.deepEqual(retry, {...first, approvalWindow: {deadline: harness.now() + 1_000, remaining: 1_000}});
    assert.equal([...harness.context.bigWalletRequests.values()][0].model.phase, "waiting");
});

test("a late pending acknowledgement expires its attempt without losing a committed transfer during replacement", async () => {
    for (const approvalRequired of [false, true]) {
        const ack = deferred();
        const initial = {...configurationState(), ethereumNonceEpoch: "b".repeat(64)};
        const hash = "0x" + "ab".repeat(32);
        let configuration = initial;
        let sends = 0;
        const harness = makeHarness({
            configurationResponse: () => ({kind: "configuration", state: configuration}),
            sendMessage: message => {
                if (message.subject === "message-to-wallet") {
                    return ++sends === 1 ? undefined : ack.promise;
                }
                if (message.subject === "getResponse" || message.subject === "expireResponse") {
                    return {kind: "result", id: 7, provider: "ethereum", name: "signTransaction",
                        result: hash, approvalCommitted: true, state: initial};
                }
            },
        });
        await settle();
        const generation = harness.generation();
        harness.dispatchPage("request", {...dappRequest(), name: "signTransaction"});
        await settle();
        harness.advance(899_000);
        await harness.runTimer();
        harness.advance(1_500);
        harness.advance(-10_000);
        configuration = configurationState(undefined, "c".repeat(64));
        harness.focus();
        await settle();
        ack.resolve({id: 7, requestToken, admissionKind: "new", approvalRequired, state: initial});
        await settle();
        const attempts = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(attempts[1].approvalWindow.remaining, 1_000);
        assert.equal(attempts.length, 2);
        const reads = harness.runtimeMessages.filter(message => ["getResponse", "expireResponse"].includes(message.subject));
        assert.deepEqual(reads.map(message => message.subject), [approvalRequired ? "expireResponse" : "getResponse"]);
        assert.equal(reads[0].requestToken, requestToken);
        assert.equal(Object.hasOwn(reads[0], "message"), false);
        const replies = harness.postedMessages.filter(({message}) => message.response?.id === 7);
        assert.equal(replies.length, 1);
        assert.equal(replies[0].message.providerGeneration, generation);
        assert.equal(replies[0].message.response.result, hash);
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), configuration);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("after admission the document drops the request body and retries expiry by handle", async () => {
    let corrections = 0;
    const state = configurationState();
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state};
        }
        if (message.subject === "expireResponse") {
            if (++corrections === 1) { return nativeAdmissionRejection(7); }
            if (corrections === 2) { throw new Error("Transport failed"); }
            if (corrections === 3) { return {id: 7, pending: true}; }
            return {kind: "error", id: 7, provider: "ethereum",
                name: "requestAccounts", state, error: {code: 4001, message: "Canceled"}};
        }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    const [waiting] = harness.context.bigWalletRequests.values();
    assert.deepEqual(Object.keys(waiting.model.message).sort(), ["id", "name", "provider"]);
    harness.advance(900_000);
    harness.advance(-60_000);
    for (const expected of [1, 2, 3, 4]) {
        assert.equal(await harness.runTimer(), true);
        assert.equal(corrections, expected);
    }
    const reads = harness.runtimeMessages.filter(message => message.subject === "expireResponse");
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 1);
    for (const read of reads) {
        assert.deepEqual(Object.keys(read).sort(), ["documentSession", "id", "requestToken", "subject", "workflowVersion"]);
        assert.equal(read.requestToken, requestToken);
    }
    assert.equal(harness.postedMessages.at(-1).message.response.error.code, 4001);
    assert.equal(harness.pendingTimers(), 0);
});

for (const [clock, visibility, retryDelay] of [["wall", "visible", 1000], ["elapsed", "hidden", 5000]]) {
    test(`a pending poll crossing the ${clock} deadline in a ${visibility} tab immediately expires once`, async () => {
        const read = deferred();
        const harness = makeHarness({sendMessage(message) {
            if (message.subject === "message-to-wallet") {
                return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
            }
            if (message.subject === "getResponse") { return read.promise; }
            if (message.subject === "expireResponse") { return {id: 7, pending: true}; }
        }});
        await settle();
        harness.context.document.visibilityState = visibility;
        harness.dispatchPage("request", dappRequest());
        await settle();
        const lifetime = harness.context.bigWalletWire.WORKFLOW_POLICY.requestTTLMilliseconds;
        if (clock === "elapsed") {
            harness.adjustWall(-10_000);
            harness.advance(lifetime - 100);
        }
        await harness.runTimer();
        const polls = () => harness.runtimeMessages.filter(isResponsePoll);
        assert.deepEqual(polls().map(message => message.subject), ["getResponse"]);
        if (clock === "wall") { harness.adjustWall(lifetime); }
        else { harness.advance(200); }
        read.resolve({id: 7, pending: true});
        await settle();
        const [original, correction] = polls();
        assert.deepEqual(correction, {...original, subject: "expireResponse"});
        assert.equal(correction.requestToken, requestToken);
        assert.equal(Object.hasOwn(correction, "message"), false);
        assert.equal(polls().length, 2);
        assert.equal(harness.nextTimerDelay(), retryDelay);
        if (clock === "wall") { harness.adjustWall(-lifetime); }
        await harness.runTimer();
        assert.deepEqual(polls(), [original, correction, correction]);
        assert.equal(harness.nextTimerDelay(), retryDelay);
        assert.equal(harness.pendingTimers(), 1);
    });
}

test("a lost expiry poll cannot resume approval after a wall clock rewind", async () => {
    const harness = makeHarness({sendMessage(message) {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
        }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    harness.adjustWall(900_000);
    await harness.runTimer();
    harness.adjustWall(-900_000);
    await harness.runTimer();
    const polls = harness.runtimeMessages.filter(message => message.requestToken === requestToken);
    assert.deepEqual(polls.map(message => message.subject), ["expireResponse", "expireResponse"]);
});

test("clock rollback allows only recovery after the original elapsed admission interval", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    harness.dispatchPage("request", dappRequest(19));
    await settle();
    const {requestTTLMilliseconds, responseExpiryMilliseconds} = harness.context.bigWalletWire.WORKFLOW_POLICY;
    const enqueues = () => harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    const [first] = enqueues();
    harness.advance(-requestTTLMilliseconds);
    harness.advance(requestTTLMilliseconds - 1);
    await harness.runTimer();
    assert.deepEqual(enqueues()[1], {...first, approvalWindow: {deadline: harness.now() + 1, remaining: 1}});
    harness.advance(1);
    await harness.runTimer();
    assert.ok(harness.now() < first.admissionDeadline);
    assert.deepEqual(enqueues()[2], {...first, approvalWindow: {deadline: harness.now(), remaining: 0}, replayOnly: true});
    harness.advance(-responseExpiryMilliseconds);
    harness.advance(responseExpiryMilliseconds);
    await harness.runTimer();
    assert.equal(enqueues().length, 3);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.postedMessages.filter(({message}) => message.response?.id === 19).length, 1);
});

test("a fractional millisecond left on the elapsed clock permits only recovery", async () => {
    const harness = makeHarness();
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    harness.advance(899_999.5);
    harness.advance(-0.5);
    await harness.runTimer();
    const [first, retry] = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
    assert.equal(first.admissionDeadline - harness.now(), 1);
    assert.deepEqual(retry, {...first, approvalWindow: {deadline: harness.now(), remaining: 0}, replayOnly: true});
});

test("enqueue recovery fails once at the retained-response horizon", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    harness.dispatchPage("request", dappRequest(20));
    await settle();

    harness.advance(75 * 60 * 1000 - 100);
    await harness.runTimer();
    assert.equal(harness.nextTimerDelay(), 100);
    await harness.runTimer();

    const responses = harness.postedMessages.filter(value => {
        return value.message.response?.id === 20;
    });
    assert.equal(responses.length, 1);
    assert.deepEqual(responses[0].message.response.error, {code: -32603, message: "Failed to communicate with Big Wallet"});
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
    assert.equal(await harness.runTimer(), false);
});

test("local recovery ends with unknown submission for a broadcast sent before suspension", async () => {
    const publicKey = "11111111111111111111111111111111";
    const state = {...configurationState(), solana: {publicKey}};
    const request = {id: 8, provider: "solana", name: "signAndSendTransaction", body: {publicKey, object: {}}};
    for (const scenario of ["lost acknowledgement", "enqueue in flight", "missing receipt"]) {
        const harness = makeHarness({
            configurationResponse: {kind: "configuration", state},
            sendMessage: message => {
                if (isResponsePoll(message)) { return {id: request.id, missing: true}; }
                if (message.subject !== "message-to-wallet") { return; }
                if (scenario === "enqueue in flight") { return new Promise(() => {}); }
                if (scenario === "missing receipt") {
                    return {id: request.id, requestToken, admissionKind: "new", approvalRequired: true, state};
                }
            },
        });
        await settle();
        harness.dispatchPage("request", request);
        await settle();
        harness.advance(76 * 60 * 1000);
        await harness.runTimer();

        const replies = harness.postedMessages.filter(({message}) => message.response?.id === request.id);
        assert.equal(replies.length, 1);
        assert.deepEqual(replies[0].message.response.error, {code: -32603, message: "Transaction submission status is unknown."});
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 1);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("a hung enqueue transport cannot deliver after horizon cleanup", async () => {
    let resolveEnqueue;
    let enqueueCalls = 0;
    const enqueue = new Promise(resolve => { resolveEnqueue = resolve; });
    const harness = makeHarness({sendMessage: message => {
        if (message.subject !== "message-to-wallet") { return undefined; }
        enqueueCalls += 1;
        return enqueueCalls === 1 ? undefined : enqueue;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(21));
    await settle();

    harness.advance(75 * 60 * 1000 - 100);
    await harness.runTimer();
    assert.equal(harness.nextTimerDelay(), 100);
    await harness.runTimer();
    resolveEnqueue({
        id: 21,
        requestToken,
        admissionKind: "new", approvalRequired: true,
        state: configurationState(),
    });
    await settle();

    assert.equal(harness.postedMessages.filter(value => {
        return value.message.response?.id === 21;
    }).length, 1);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("enqueue results arriving at the recovery deadline fail closed", async () => {
    const cases = [
        {
            id: 22,
            response: {
                id: 22,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            },
        },
        {
            id: 23,
            response: {
                kind: "result",
                id: 23,
                name: "requestAccounts",
                provider: "ethereum",
                state: null,
                result: [],
                approvalCommitted: false,
            },
        },
    ];
    for (const value of cases) {
        let resolveEnqueue;
        const harness = makeHarness({sendMessage: message => {
            if (message.subject !== "message-to-wallet") { return undefined; }
            return new Promise(resolve => { resolveEnqueue = resolve; });
        }});
        await settle();
        harness.dispatchPage("request", dappRequest(value.id));
        await settle();

        harness.advance(75 * 60 * 1000);
        resolveEnqueue(value.response);
        await settle();

        const responses = harness.postedMessages.filter(entry => {
            return entry.message.response?.id === value.id;
        });
        assert.equal(responses.length, 1);
        assert.equal(responses[0].message.response.error?.code, -32603);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("horizon cleanup releases all per-host request slots", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    for (let id = 40; id < 44; id += 1) {
        harness.dispatchPage("request", dappRequest(id));
    }
    await settle();

    harness.advance(75 * 60 * 1000);
    for (let index = 0; index < 4; index += 1) {
        assert.equal(await harness.runTimer(), true);
    }
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);

    harness.dispatchPage("request", dappRequest(44));
    await settle();
    assert.equal(harness.context.bigWalletRequests.size, 1);
    assert.equal(harness.runtimeMessages.some(message =>
        message.subject === "message-to-wallet" && message.message.id === 44
    ), true);
});

test("persistent failed response reads release acknowledged request slots", async () => {
    let resolveRead;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: message.message.id,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        if (message.subject === "getResponse") {
            if (message.id === 41) { return {}; }
            if (message.id === 42) { throw new Error("unavailable"); }
            if (message.id === 43) {
                return new Promise(resolve => { resolveRead = resolve; });
            }
        }
        return undefined;
    }});
    await settle();
    harness.context.document.visibilityState = "hidden";
    for (let id = 40; id < 44; id += 1) {
        harness.dispatchPage("request", dappRequest(id));
    }
    await settle();

    const startedAt = harness.now();
    while (harness.context.bigWalletRequests.size > 0) {
        assert.equal(await harness.runTimer(), true);
        assert.ok(harness.now() - startedAt <= 61 * 60 * 1000);
    }
    assert.ok(harness.now() - startedAt >= 60 * 60 * 1000);
    resolveRead({
        kind: "result",
        id: 43,
        name: "requestAccounts",
        provider: "ethereum",
        state: null,
        result: [],
        approvalCommitted: false,
    });
    await settle();

    for (let id = 40; id < 44; id += 1) {
        const responses = harness.postedMessages.filter(value => {
            return value.message.response?.id === id;
        });
        assert.equal(responses.length, 1);
        assert.equal(responses[0].message.response.error?.code, -32603);
    }
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);

    harness.dispatchPage("request", dappRequest(44));
    await settle();
    assert.equal(harness.context.bigWalletRequests.size, 1);
    assert.equal(harness.runtimeMessages.some(message =>
        message.subject === "message-to-wallet" && message.message.id === 44
    ), true);
});

test("new content attempts fail without allocation at the per-host limit", async () => {
    const harness = makeHarness({sendMessage: () => undefined});
    await settle();
    for (let id = 30; id < 34; id += 1) {
        harness.dispatchPage("request", dappRequest(id));
    }
    await settle();

    assert.equal(harness.context.bigWalletRequests.size, 4);
    assert.equal(harness.pendingTimers(), 4);
    assert.deepEqual(harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet";
    }).map(message => message.message.id), [30, 31, 32, 33]);

    harness.dispatchPage("request", dappRequest(34));
    await settle();
    assert.equal(harness.context.bigWalletRequests.size, 4);
    assert.equal(harness.pendingTimers(), 4);
    assert.equal(harness.runtimeMessages.some(message => {
        return message.subject === "message-to-wallet" && message.message.id === 34;
    }), false);
    assert.deepEqual(harness.postedMessages.at(-1).message.response, {
        kind: "error",
        id: 34,
        name: "requestAccounts",
        provider: "ethereum",
        state: null,
        error: {code: -32603, message: "Failed to communicate with Big Wallet"},
    });

    harness.dispatchPage("request", dappRequest(30));
    await settle();
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet" && message.message.id === 30;
    }).length, 1);
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 30;
    }), false);

    const first = harness.runtimeMessages.find(message => {
        return message.subject === "message-to-wallet" && message.message.id === 30;
    });
    harness.advance(15 * 60 * 1000 + 1);
    await harness.runTimer();
    const retries = harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet" && message.message.id === 30;
    });
    assert.equal(retries.length, 2);
    assert.equal(harness.now() > first.admissionDeadline, true);
    assert.equal(retries[1].enqueueAttempt, first.enqueueAttempt);
    assert.equal(retries[1].admissionDeadline, first.admissionDeadline);
});

test("reads and delivers one retained response", async () => {
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 9,
                requestToken,
                admissionKind: "new", approvalRequired: false,
                state: configurationState(),
            };
        }
        if (message.subject === "getResponse") {
            return {
                kind: "result",
                id: 9,
                name: "requestAccounts",
                provider: "ethereum",
                state: null,
                result: [],
                approvalCommitted: false,
            };
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(9));
    await settle();
    await harness.runTimer();
    const delivery = harness.postedMessages.find(value => {
        return value.message.response?.id === 9;
    });
    assert.equal(delivery.message.kind, "response");
    assert.deepEqual(harness.runtimeMessages.map(message => message.subject), [
        "getLatestConfiguration", "message-to-wallet", "getResponse",
    ]);
    assert.equal("revisions" in harness.runtimeMessages[2], false);
});

test("response polling allows twenty seconds for native status preparation and acknowledgement", async () => {
    const result = {
        kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
        state: null, result: [], approvalCommitted: true,
    };
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: false, state: configurationState()};
        }
        if (message.subject === "getResponse") {
            return new Promise(resolve => harness.context.setTimeout(() => resolve(result), 16_000));
        }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    assert.deepEqual(harness.postedMessages.at(-1).message.response, result);
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "getResponse").length, 1);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("response polling times out at twenty seconds and ignores a late reply before retrying", async () => {
    const result = {
        kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
        state: null, result: [], approvalCommitted: true,
    };
    let resolveFirstRead;
    let reads = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: false, state: configurationState()};
        }
        if (message.subject === "getResponse") {
            reads += 1;
            return reads === 1 ? new Promise(resolve => { resolveFirstRead = resolve; }) : result;
        }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    const startedAt = harness.now();
    assert.equal(harness.nextTimerDelay(), 20_000);
    harness.advance(19_999);
    assert.equal(harness.nextTimerDelay(), 1);
    assert.equal(harness.postedMessages.some(value => value.message.response?.id === 7), false);

    await harness.runTimer();
    assert.equal(harness.now() - startedAt, 20_000);
    assert.equal(harness.nextTimerDelay(), 1000);
    assert.equal(harness.context.bigWalletRequests.size, 1);
    resolveFirstRead(result);
    await settle();
    assert.equal(harness.postedMessages.some(value => value.message.response?.id === 7), false);

    await harness.runTimer();
    assert.equal(reads, 2);
    assert.deepEqual(harness.postedMessages.at(-1).message.response, result);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("an evicted retained response fails immediately", async () => {
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 18,
                requestToken,
                admissionKind: "new", approvalRequired: false,
                state: configurationState(),
            };
        }
        if (message.subject === "getResponse") {
            return {id: 18, missing: true};
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(18));
    await settle();
    await harness.runTimer();

    const response = harness.postedMessages.at(-1).message.response;
    assert.equal(response.id, 18);
    assert.equal(response.error?.code, -32603);
    assert.equal(await harness.runTimer(), false);
});

test("response-ready hints wake a waiting request", async () => {
    let ready = false;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 10,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        if (message.subject === "getResponse" && ready) {
            return {
                kind: "result",
                id: 10,
                name: "requestAccounts",
                provider: "ethereum",
                state: null,
                result: [],
                approvalCommitted: false,
            };
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(10));
    await settle();
    ready = true;
    const reads = harness.runtimeMessages.filter(message => message.subject === "getLatestConfiguration").length;
    await harness.dispatchRuntime({
        subject: "responsesReady", configurationKey: "https://wallet.example",
        workflowVersion: 5,
    });
    await harness.runTimer();
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "getLatestConfiguration").length, reads);
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 10;
    }), true);
});

test("response-ready hints rerun an active response read", async () => {
    let resolveFirstRead;
    let resolveSecondRead;
    let reads = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 11,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        if (message.subject === "getResponse") {
            reads += 1;
            if (reads === 1) {
                return new Promise(resolve => { resolveFirstRead = resolve; });
            }
            if (reads === 2) {
                return new Promise(resolve => { resolveSecondRead = resolve; });
            }
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(11));
    await settle();
    await harness.runTimer();
    await harness.dispatchRuntime({
        subject: "configurationInvalidated", configurationKey: "https://wallet.example", responsesReady: true,
        workflowVersion: 5,
    });

    resolveFirstRead();
    await settle();
    assert.equal(reads, 2);
    assert.equal(harness.pendingTimers(), 1);
    resolveSecondRead({
        kind: "result", id: 11, name: "requestAccounts", provider: "ethereum",
        state: null, result: [], approvalCommitted: false,
    });
    await settle();
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 11;
    }), true);
    assert.equal(await harness.runTimer(), false);
});

test("late enqueue acknowledgement preserves native-owned work past the recovery horizon", async () => {
    let ready = false;
    let enqueueCalls = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            enqueueCalls += 1;
            if (enqueueCalls === 1) { return undefined; }
            return {
                id: 15,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        if (isResponsePoll(message)) {
            return ready ? {
                kind: "result", id: 15, name: "requestAccounts", provider: "ethereum",
                state: null, result: [], approvalCommitted: false,
            } : {id: 15, pending: true};
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(15));
    await settle();
    harness.advance(15 * 60 * 1000 + 1);
    await harness.runTimer();
    assert.equal(enqueueCalls, 2);
    harness.advance(60 * 60 * 1000);
    await harness.runTimer();
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 15;
    }), false);
    const reads = harness.runtimeMessages.filter(isResponsePoll);
    assert.ok(reads.length > 0);
    assert.ok(reads.every(message => message.subject === "expireResponse" && message.requestToken === requestToken));
    ready = true;
    await harness.runTimer();
    assert.equal(harness.postedMessages.at(-1).message.response.id, 15);
    assert.equal(harness.postedMessages.at(-1).message.response.error?.code, undefined);
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("native results survive suspension past the recovery horizon", async () => {
    for (const delivery of ["ready", "inFlight", "timeoutFirst"]) {
        let resolveRead;
        let reads = 0;
        const response = {
            kind: "result",
            id: 17,
            name: "signTransaction",
            provider: "ethereum",
            state: null,
            result: ["0xtransactionHash"],
            approvalCommitted: false,
        };
        const harness = makeHarness({configurationResponse: {kind: "configuration",
            state: {...configurationState(), ethereumNonceEpoch: "b".repeat(64)}}, sendMessage: message => {
            if (message.subject === "message-to-wallet") {
                return {
                    id: 17, requestToken, admissionKind: "new", approvalRequired: true,
                    state: configurationState(),
                };
            }
            if (!isResponsePoll(message)) { return undefined; }
            reads += 1;
            return delivery !== "ready" && reads === 1
                ? new Promise(resolve => { resolveRead = resolve; })
                : response;
        }});
        await settle();
        harness.dispatchPage("request", {...dappRequest(17), name: "signTransaction"});
        await settle();
        if (delivery !== "ready") { await harness.runTimer(); }
        harness.advance(76 * 60 * 1000);
        if (delivery === "timeoutFirst") {
            await harness.runTimer();
            assert.equal(harness.context.bigWalletRequests.size, 1);
        }
        if (delivery !== "ready") {
            resolveRead(response);
            await settle();
        } else {
            await harness.runTimer();
        }
        if (delivery === "timeoutFirst") { await harness.runTimer(); }
        assert.deepEqual(harness.postedMessages.at(-1).message.response, response);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("unavailable polls move off the native claim observer's one-second schedule", async () => {
    for (const visibility of ["visible", "hidden"]) {
        const polls = [];
        const harness = makeHarness({sendMessage(message) {
            if (message.subject === "message-to-wallet") {
                return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
            }
            if (!isResponsePoll(message)) { return; }
            polls.push(message);
            if (harness.now() % 1000 === 0) { return {id: 7, unavailable: true}; }
            return {id: 7, kind: "result", provider: "ethereum", name: "requestAccounts",
                result: [], approvalCommitted: false, state: configurationState()};
        }});
        await settle();
        harness.context.document.visibilityState = visibility;
        harness.dispatchPage("request", dappRequest());
        await settle();
        await harness.runTimer();
        assert.equal(harness.context.bigWalletRequests.size, 1);
        assert.equal(polls.length, 1);
        await harness.runTimer();
        assert.equal(polls.length, 2);
        assert.deepEqual(polls[1], polls[0]);
        assert.equal(harness.postedMessages.at(-1).message.response.kind, "result");
        assert.equal(harness.context.bigWalletRequests.size, 0);
    }
});

test("native pending replies reset the communication failure budget", async () => {
    let pending = false;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 18, requestToken, admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        return pending ? {id: 18, pending: true} : undefined;
    }});
    await settle();
    harness.context.document.visibilityState = "hidden";
    harness.dispatchPage("request", dappRequest(18));
    await settle();

    async function pollFor(milliseconds) {
        const until = harness.now() + milliseconds;
        while (harness.now() < until && harness.context.bigWalletRequests.size > 0) {
            assert.equal(await harness.runTimer(), true);
        }
    }

    await pollFor(59 * 60 * 1000);
    pending = true;
    await harness.runTimer();
    assert.equal(harness.context.bigWalletRequests.size, 1);

    pending = false;
    await pollFor(59 * 60 * 1000);
    assert.equal(harness.context.bigWalletRequests.size, 1);
    await pollFor(2 * 60 * 1000);
    assert.equal(harness.postedMessages.at(-1).message.response.error?.code, -32603);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("transport and delivery failures share one budget while terminal success still completes", async () => {
    for (const succeeds of [false, true]) {
        let response;
        const harness = makeHarness({sendMessage: message => {
            if (message.subject === "message-to-wallet") {
                return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
            }
            if (isResponsePoll(message)) { return response; }
        }});
        await settle();
        harness.context.document.visibilityState = "hidden";
        harness.dispatchPage("request", dappRequest());
        await settle();
        const startedAt = harness.now();
        while (harness.now() - startedAt < 59 * 60 * 1000) {
            assert.equal(await harness.runTimer(), true);
        }
        response = {id: 7, unavailable: true};
        while (harness.now() - startedAt < 60 * 60 * 1000 - 5000) {
            assert.equal(await harness.runTimer(), true);
        }
        assert.equal(harness.context.bigWalletRequests.size, 1);
        if (succeeds) {
            response = {
                kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
                state: null, result: [], approvalCommitted: true,
            };
        }
        while (harness.context.bigWalletRequests.size > 0) {
            assert.equal(await harness.runTimer(), true);
            assert.ok(harness.now() - startedAt <= 61 * 60 * 1000);
        }
        const terminal = harness.postedMessages.filter(value => value.message.response?.id === 7);
        assert.equal(terminal.length, 1);
        assert.equal(terminal[0].message.response.kind, succeeds ? "result" : "error");
        assert.equal(harness.pendingTimers(), 0);
    }
});

test("an unresolved response read cannot end a native-owned request", async () => {
    let resolveRead;
    let reads = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {
                id: 16,
                requestToken,
                admissionKind: "new", approvalRequired: true,
                state: configurationState(),
            };
        }
        if (isResponsePoll(message)) {
            reads += 1;
            if (reads === 1) {
                return new Promise(resolve => { resolveRead = resolve; });
            }
            return {
                kind: "result",
                id: 16,
                name: "requestAccounts",
                provider: "ethereum",
                state: null,
                result: [],
                approvalCommitted: false,
            };
        }
        return undefined;
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(16));
    await settle();
    await harness.runTimer();
    harness.advance(15 * 60 * 1000);
    await harness.runTimer();
    assert.equal(harness.postedMessages.some(value => {
        return value.message.response?.id === 16;
    }), false);
    await harness.runTimer();
    assert.equal(harness.postedMessages.at(-1).message.response.id, 16);

    resolveRead({
        kind: "result",
        id: 16,
        name: "requestAccounts",
        provider: "ethereum",
        state: null,
        result: [],
        approvalCommitted: false,
    });
    await settle();
    assert.equal(harness.postedMessages.filter(value => {
        return value.message.response?.id === 16;
    }).length, 1);
});

test("stale generations fail visibly without entering the relay", async () => {
    const harness = makeHarness({sendMessage: () => {
        throw new Error("must not send");
    }});
    await settle();
    harness.dispatchPage("request", dappRequest(11), "stale");
    await settle();
    assert.equal(harness.postedMessages.at(-1).message.response.error?.code, -32603);
    assert.equal(harness.runtimeMessages.filter(message => {
        return message.subject === "message-to-wallet";
    }).length, 0);
});

test("RPC responses reserve enough nesting for the content delivery envelope", async () => {
    for (const depth of [62, 63]) {
        let result = "leaf";
        for (let level = 0; level < depth; level += 1) { result = {nested: result}; }
        const harness = makeHarness({sendMessage: message => message.subject === "rpc"
            ? {
                kind: "result", id: message.id, provider: "ethereum", name: null,
                state: null, result, approvalCommitted: false,
            }
            : undefined});
        await settle();
        harness.dispatchPage("rpc", {id: 19, chainId: "0x1", body: "{}"});
        await settle();
        const delivered = harness.postedMessages.at(-1).message;
        assert.equal(delivered.id, 19);
        assert.equal(delivered.providerGeneration, harness.generation());
        assert.equal(harness.context.BigWalletProtocol.isValid("ContentToPage", delivered), true);
        if (depth === 62) {
            assert.equal(delivered.response.kind, "result");
            assert.deepEqual(delivered.response.result, result);
        } else {
            assert.equal(delivered.response.kind, "error");
            assert.equal(delivered.response.error.code, -32603);
            assert.equal(Object.hasOwn(delivered.response, "result"), false);
        }
    }
});

function rpcPageResult(id) {
    return {kind: "result", id, provider: "ethereum", name: null,
        state: null, result: "ok", approvalCommitted: false};
}

test("content bounds RPC per document across reinjection without consuming approval capacity", async () => {
    const pending = new Map;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "rpc") {
            return new Promise(resolve => pending.set(message.id, resolve));
        }
        return {kind: "error", id: message.message.id, provider: "ethereum", name: "requestAccounts",
            state: null, error: {code: 4001, message: "Rejected"}};
    }});
    await settle();
    const maximum = harness.context.BigWalletBridgeWire.RPC_POLICY.maximumOutstandingPerOrigin;
    for (let id = 1; id <= maximum; id += 1) {
        harness.dispatchPage("rpc", {id, chainId: "0x1", body: "{}"});
    }
    harness.reevaluate();
    harness.dispatchPage("rpc", {id: maximum + 1, chainId: "0x1", body: "{}"});
    await settle();
    assert.equal(pending.size, maximum);
    const rejected = harness.postedMessages.find(({message}) => message.id === maximum + 1).message.response;
    assert.equal(rejected.error.code, -32005);
    assert.deepEqual(rejected.error.data, {reason: "busy", dispatched: false});
    harness.dispatchPage("request", dappRequest(1000));
    await settle();
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 1);

    pending.get(1)(rpcPageResult(1));
    await settle();
    harness.dispatchPage("rpc", {id: maximum + 2, chainId: "0x1", body: "{}"});
    await settle();
    assert.equal(pending.has(maximum + 2), true);
    for (const [id, resolve] of pending) { resolve(rpcPageResult(id)); }
    await settle();
});

test("content rejects oversized UTF-8 RPC and bounds retained request bytes", async () => {
    const pending = new Map;
    const harness = makeHarness({sendMessage: message => new Promise(resolve => pending.set(message.id, resolve))});
    await settle();
    const policy = harness.context.BigWalletBridgeWire.RPC_POLICY;
    harness.dispatchPage("rpc", {id: 1, chainId: "0x1", body: "é".repeat(policy.maximumRequestBytes / 2) + "x"});
    assert.equal(pending.size, 0);
    assert.deepEqual(harness.postedMessages.at(-1).message.response.error.data,
        {reason: "request_too_large", dispatched: false});
    const body = "x".repeat(policy.maximumRequestBytes);
    const capacity = policy.maximumRetainedRequestBytes / policy.maximumRequestBytes;
    for (let index = 0; index < capacity; index += 1) {
        harness.dispatchPage("rpc", {id: index + 2, chainId: "0x1", body});
    }
    harness.dispatchPage("rpc", {id: 100, chainId: "0x1", body: "{}"});
    assert.equal(pending.size, capacity);
    assert.deepEqual(harness.postedMessages.at(-1).message.response.error.data, {reason: "busy", dispatched: false});
    pending.get(2)(rpcPageResult(2));
    await settle();
    harness.dispatchPage("rpc", {id: 101, chainId: "0x1", body});
    assert.equal(pending.has(101), true);
    for (const [id, resolve] of pending) { resolve(rpcPageResult(id)); }
    await settle();
});

test("content releases RPC admission after synchronous, rejected and malformed replies", async () => {
    for (const failure of ["throw", "reject", "malformed"]) {
        const harness = makeHarness({sendMessage: () => {
            if (failure === "throw") { throw new Error("transport failed"); }
            if (failure === "reject") { return Promise.reject(new Error("transport failed")); }
            return {};
        }});
        await settle();
        const maximum = harness.context.BigWalletBridgeWire.RPC_POLICY.maximumOutstandingPerOrigin;
        for (let id = 1; id <= maximum + 1; id += 1) {
            harness.dispatchPage("rpc", {id, chainId: "0x1", body: "{}"});
            await settle();
            assert.equal(harness.postedMessages.at(-1).message.response.error.code, -32603, failure);
        }
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "rpc").length, maximum + 1);
    }
});

test("content frees a timed-out RPC slot without double-releasing its late reply", async () => {
    const pending = new Map;
    const harness = makeHarness({sendMessage: message => new Promise(resolve => pending.set(message.id, resolve))});
    await settle();
    const maximum = harness.context.BigWalletBridgeWire.RPC_POLICY.maximumOutstandingPerOrigin;
    for (let id = 1; id <= maximum; id += 1) {
        harness.dispatchPage("rpc", {id, chainId: "0x1", body: "{}"});
    }
    await settle();
    assert.equal(await harness.runTimer(), true);
    harness.dispatchPage("rpc", {id: maximum + 1, chainId: "0x1", body: "{}"});
    assert.equal(pending.has(maximum + 1), true);
    pending.get(1)(rpcPageResult(1));
    await settle();
    harness.dispatchPage("rpc", {id: maximum + 2, chainId: "0x1", body: "{}"});
    assert.equal(pending.has(maximum + 2), false);
    assert.deepEqual(harness.postedMessages.at(-1).message.response.error.data, {reason: "busy", dispatched: false});
    for (const [id, resolve] of pending) { resolve(rpcPageResult(id)); }
    await settle();
});

test("ordinary RPC fails after the long content relay timeout", async () => {
    let resolveRPC;
    const harness = makeHarness({sendMessage: message => message.subject === "rpc"
        ? new Promise(resolve => { resolveRPC = resolve; })
        : undefined});
    await settle();
    harness.dispatchPage("rpc", {
        id: 18,
        chainId: "0x1",
        body: "{}",
    });
    await settle();
    const timeoutStartedAt = harness.now();
    assert.equal(await harness.runTimer(), true);
    assert.equal(harness.now() - timeoutStartedAt, 190_000);
    assert.deepEqual(harness.postedMessages.at(-1).message.response, {
        kind: "error",
        id: 18,
        provider: "ethereum",
        name: null,
        state: null,
        error: {code: -32603, message: "Failed to communicate with Big Wallet"},
    });

    resolveRPC({
        kind: "result",
        id: 18,
        result: "ok",
        provider: "ethereum",
        name: null,
        state: null,
        approvalCommitted: false,
    });
    await settle();
    assert.deepEqual(harness.postedMessages.at(-1).message.response, {
        kind: "error",
        id: 18,
        provider: "ethereum",
        name: null,
        state: null,
        error: {code: -32603, message: "Failed to communicate with Big Wallet"},
    });
});

test("overdeep page requests receive a failure without native admission", async () => {
    const harness = makeHarness();
    await settle();
    let nested = null;
    for (let depth = 0; depth < 300; depth += 1) { nested = {nested}; }
    const request = dappRequest(23);
    request.body.object = {nested};
    harness.dispatchPage("request", request);
    await settle();
    const response = harness.postedMessages.at(-1).message;
    assert.equal(response.id, request.id);
    assert.equal(response.providerGeneration, harness.generation());
    assert.equal(response.response.kind, "error");
    assert.equal(response.response.error.code, -32603);
    assert.equal(harness.runtimeMessages.some(message => message.subject === "message-to-wallet"), false);
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("relays correlated disconnects with trusted page identity", async () => {
    const harness = makeHarness({sendMessage: message => message.subject === "disconnect"
        ? {
            kind: "result",
            id: 12,
            name: "revokePermissions",
            provider: "ethereum",
            result: null,
            state: {context: "a".repeat(64), revisions: {ethereum: 1, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
            approvalCommitted: false,
        }
        : undefined});
    await settle();
    harness.dispatchPage("disconnect", {id: 12, provider: "ethereum"});
    await settle();
    const disconnect = harness.runtimeMessages.find(message => {
        return message.subject === "disconnect";
    });
    assert.equal(Object.hasOwn(disconnect, "host"), false);
    assert.equal(Object.hasOwn(disconnect, "configurationKey"), false);
    assert.equal(harness.postedMessages.at(-1).message.response.result, null);
    const before = harness.postedMessages.length;
    harness.context.bigWalletPublishConfiguration({context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "0x0000000000000000000000000000000000000001", chainId: "0x1"}, solana: null}, "https://wallet.example", harness.generation());
    assert.equal(harness.postedMessages.length, before + 1);
});

test("disconnect waits for native revocation and tab notification", async () => {
    const connected = {...configurationState({ethereum: 1, solana: 0}),
        ethereum: {address: "0x0000000000000000000000000000000000000001", chainId: "0x1"}};
    const result = {
        kind: "result", id: 12, name: "revokePermissions", provider: "ethereum",
        result: null, state: configurationState({ethereum: 2, solana: 0}), approvalCommitted: false,
    };
    const harness = makeHarness({
        configurationResponse: {kind: "configuration", state: connected},
        sendMessage: async message => {
            if (message.subject !== "disconnect") { return undefined; }
            await new Promise(resolve => harness.context.setTimeout(resolve, 4500));
            await new Promise(resolve => harness.context.setTimeout(resolve, 1000));
            return result;
        },
    });
    await settle();
    harness.dispatchPage("disconnect", {id: 12, provider: "ethereum"});
    await settle();
    await harness.runTimer();
    await harness.runTimer();
    assert.deepEqual(harness.postedMessages.at(-1).message.response, {...result, state: publicConfiguration(result.state)});
    assert.equal(harness.context.bigWalletConfigurationState.state.ethereum.address, "");
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "disconnect").length, 1);
    assert.equal(harness.pendingTimers(), 0);
});

test("delayed disconnect snapshots reach the provider for ordered reconciliation", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    const configuration = revision => ({
        kind: "configuration",
        state: {context: "a".repeat(64), revisions: {ethereum: revision, solana: 0}, ethereum: {address: address, chainId: "0x1"}, solana: null},
    });
    let resolveDisconnect;
    const harness = makeHarness({
        configurationResponse: configuration(0),
        sendMessage: message => message.subject === "disconnect"
            ? new Promise(resolve => { resolveDisconnect = resolve; })
            : undefined,
    });
    await settle();
    harness.dispatchPage("disconnect", {id: 12, provider: "ethereum"});
    await settle();
    harness.context.bigWalletPublishConfiguration(configuration(2).state, "https://wallet.example", harness.generation());
    const before = harness.postedMessages.length;
    const revokedState = {
        kind: "configuration",
        state: {context: "a".repeat(64), revisions: {ethereum: 1, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null},
    };
    harness.context.bigWalletPublishConfiguration(revokedState.state, "https://wallet.example", harness.generation());
    assert.equal(harness.postedMessages.length, before + 1);
    resolveDisconnect({
        kind: "result",
        id: 12,
        name: "revokePermissions",
        provider: "ethereum",
        result: null,
        state: revokedState.state,
        approvalCommitted: false,
    });
    await settle();
    const terminal = harness.postedMessages.at(-1).message;
    assert.equal(terminal.response.result, null);
    assert.deepEqual(terminal.response.state, publicConfiguration(revokedState.state));
    assert.equal(terminal.response.configurationMatch, undefined);
    assert.equal(terminal.suppressProviderUpdate, undefined);
});

test("disconnect failures do not revoke local authorization", async () => {
    for (const failure of ["timeout", "malformed"]) {
        const harness = makeHarness({
            configurationResponse: {
                kind: "configuration",
                state: {
                    context: "a".repeat(64),
                    revisions: {ethereum: 2, solana: 0},
                    ethereum: {
                        address: "0x0000000000000000000000000000000000000001",
                        chainId: "0x1",
                    },
                    solana: null,
                },
            },
            sendMessage: message => {
                if (message.subject !== "disconnect") { return undefined; }
                return failure === "timeout" ? new Promise(() => {}) : {
                    kind: "result",
                    id: 14,
                    name: "revokePermissions",
                    provider: "ethereum",
                    state: {context: "a".repeat(64), ethereum: {address: "", chainId: "0x1"}, solana: null},
                    result: null,
                    approvalCommitted: false,
                };
            },
        });
        await settle();
        const configuration = clone(harness.context.bigWalletConfigurationState);

        harness.dispatchPage("disconnect", {id: 14, provider: "ethereum"});
        await settle();
        if (failure === "timeout") { assert.equal(await harness.runTimer(), true); assert.equal(await harness.runTimer(), true); }

        assert.deepEqual(harness.postedMessages.at(-1).message.response, {
            kind: "error",
            id: 14,
            name: "revokePermissions",
            provider: "ethereum",
            state: null,
            error: {
                code: -32603,
                message: failure === "timeout"
                    ? "Failed to revoke permissions"
                    : "Failed to process provider response",
            },
        });
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState), configuration);
    }
});

test("manual switch intent forwards exact trusted identity and worker status", async () => {
    const responses = [
        {kind: "accepted", configurationKey: "https://wallet.example"},
        {kind: "error", message: "Canceled"},
    ];
    for (const expected of responses) {
        const harness = makeHarness({sendMessage: message =>
            message.subject === "manualSwitchIntent" ? expected : undefined});
        await settle();
        const response = await harness.dispatchRuntime({
            configurationKey: "https://wallet.example",
            subject: "manualSwitchIntent",
            workflowVersion: 5,
        });

        assert.deepEqual(clone(response), expected);
        assert.deepEqual(harness.runtimeMessages.filter(message =>
            message.subject === "manualSwitchIntent"
        ), [{
            subject: "manualSwitchIntent",
            workflowVersion: 5,
            documentSession: harness.context.bigWalletDocumentSession,
        }]);
    }
});

test("manual switch intent rejects mismatched and inexact messages", async () => {
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "manualSwitchIntent") {
            assert.fail("untrusted manual intent must not reach the worker");
        }
    }});
    await settle();
    const base = {
        configurationKey: "https://wallet.example",
        subject: "manualSwitchIntent",
        workflowVersion: 5,
    };
    for (const message of [
        {...base, extra: true},
        {...base, configurationKey: "https://other.example"},
        {...base, workflowVersion: 2},
        {subject: "manualSwitchIntent", workflowVersion: 5},
        {name: "switchAccount", id: 31},
    ]) {
        assert.equal(await harness.dispatchRuntime(message), undefined);
    }
    assert.equal(harness.runtimeMessages.some(message =>
        message.subject === "manualSwitchIntent"
    ), false);

    const unavailable = makeHarness({
        failInstallation: attempt => attempt === 1,
        sendMessage: () => assert.fail("missing provider must not forward"),
    });
    await settle();
    assert.equal(await unavailable.dispatchRuntime(base), undefined);
});

test("legacy manual-switch result broadcasts are ignored", async () => {
    const harness = makeHarness();
    await settle();
    const before = harness.postedMessages.length;
    assert.equal(await harness.dispatchRuntime({
        configurationKey: "https://wallet.example",
        response: {
            id: 31,
            name: "switchAccount",
            provider: "multiple",
            latestConfigurations: [],
            revisions: {ethereum: 1, solana: 0},
        },
        subject: "manualSwitchResult",
        workflowVersion: 5,
    }), undefined);
    assert.equal(harness.postedMessages.length, before);
});

test("manual switch adapter remains single across content reevaluation", async () => {
    const status = {kind: "accepted", configurationKey: "https://wallet.example"};
    const harness = makeHarness({sendMessage: message =>
        message.subject === "manualSwitchIntent" ? status : undefined});
    await settle();
    harness.reevaluate();
    harness.reevaluate();
    const response = await harness.dispatchRuntime({
        configurationKey: "https://wallet.example",
        subject: "manualSwitchIntent",
        workflowVersion: 5,
    });

    assert.deepEqual(clone(response), status);
    assert.equal(harness.listenerCounts().runtime, 1);
    assert.equal(harness.runtimeMessages.filter(message =>
        message.subject === "manualSwitchIntent"
    ).length, 1);
});

test("file pages use a query-and-fragment-free configuration identity", async () => {
    const harness = makeHarness({
        url: "file:///tmp/dapp.html?profile=one#section",
        sendMessage: message => message.subject === "message-to-wallet" ? {
            id: 14,
            requestToken,
            admissionKind: "new", approvalRequired: true,
            state: configurationState(),
        } : undefined,
    });
    await settle();
    harness.dispatchPage("request", dappRequest(14));
    await settle();
    const enqueue = harness.runtimeMessages.find(message => {
        return message.subject === "message-to-wallet";
    });
    assert.equal(Object.hasOwn(enqueue, "configurationKey"), false);
});

test("only an ordinary reply handed to the original page triggers a document receipt", async () => {
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
        }
        if (message.subject === "getResponse") {
            return {kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
                state: configurationState(), result: [], approvalCommitted: true};
        }
        if (message.subject === "releaseResponse") { throw new Error("lost receipt"); }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    const receipts = harness.runtimeMessages.filter(message => message.subject === "releaseResponse");
    assert.deepEqual(clone(receipts), [{subject: "releaseResponse", id: 7, requestToken,
        documentSession: harness.context.bigWalletDocumentSession, workflowVersion: 5}]);
    assert.equal(harness.postedMessages.filter(item => item.message.response?.kind === "result").length, 1);
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("response polling delivers a terminal payload without another worker operation", async () => {
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState()};
        }
        if (message.subject === "getResponse") {
            return {
                kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
                state: null, result: [], approvalCommitted: true,
            };
        }
        throw new Error("unexpected mutation");
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    assert.equal(harness.postedMessages.filter(value => value.message.response?.id === 7).length, 1);
    assert.deepEqual(harness.runtimeMessages.map(value => value.subject), [
        "getLatestConfiguration", "message-to-wallet", "getResponse",
    ]);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
    const query = harness.runtimeMessages.at(-1);
    assert.deepEqual(Object.keys(query).sort(), [
        "documentSession", "id", "requestToken", "subject", "workflowVersion",
    ]);
    assert.equal(query.documentSession, harness.context.bigWalletDocumentSession);
});

test("response polling retries the same identity and waits for the explicit delivery result", async () => {
    let resolveCompletion;
    let completions = 0;
    const harness = makeHarness({sendMessage: message => {
        if (message.subject === "message-to-wallet") {
            return {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configurationState({ethereum: 4, solana: 2})};
        }
        if (message.subject === "getResponse") {
            completions += 1;
            if (completions === 1) { throw new Error("lost delivery reply"); }
            return new Promise(resolve => { resolveCompletion = resolve; });
        }
    }});
    await settle();
    harness.dispatchPage("request", dappRequest());
    await settle();
    await harness.runTimer();
    assert.equal([...harness.context.bigWalletRequests.values()][0].model.phase, "waiting");
    assert.equal(harness.postedMessages.some(value => value.message.response?.id === 7), false);
    await harness.runTimer();
    assert.equal(completions, 2);
    assert.equal(harness.runtimeMessages.filter(value => value.subject === "getResponse").length, 2);
    for (const completion of harness.runtimeMessages.filter(value => value.subject === "getResponse")) {
        assert.equal(completion.requestToken, requestToken);
        assert.equal(Object.hasOwn(completion, "configurationKey"), false);
        assert.equal("revisions" in completion, false);
    }
    await harness.dispatchRuntime({subject: "configurationInvalidated", configurationKey: "https://wallet.example", responsesReady: true, workflowVersion: 5});
    const result = {
        kind: "result", id: 7, name: "requestAccounts", provider: "ethereum",
        state: null, result: [], approvalCommitted: true,
    };
    resolveCompletion(result);
    await settle();
    assert.equal(completions, 2);
    assert.deepEqual(harness.postedMessages.at(-1).message.response, result);
    assert.equal(harness.context.bigWalletRequests.size, 0);
    assert.equal(harness.pendingTimers(), 0);
});

test("content has no execution-liveness protocol after native approval", async () => {
    const harness = makeHarness();
    await settle();
    const before = harness.runtimeMessages.length;
    assert.equal(await harness.dispatchRuntime({subject: "requestActive", id: 7, requestToken,
        configurationKey: "https://wallet.example", workflowVersion: 5}), undefined);
    assert.equal(harness.runtimeMessages.length, before);
});

test("failed warm refresh retains the last snapshot and retries a bounded number of times", async () => {
    let reads = 0;
    const state = configurationState({ethereum: 3, solana: 0});
    const harness = makeHarness({configurationResponse: () => ++reads === 1
        ? {kind: "configuration", state} : {kind: "configurationError", error: {code: 4900, message: "Offline"}}});
    await settle();
    assert.equal(harness.nextTimerDelay(), null);
    harness.focus();
    await settle();
    await harness.runTimer();
    await harness.runTimer();
    assert.equal(reads, 4);
    assert.equal(harness.nextTimerDelay(), null);
    assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
    assert.equal(harness.postedMessages.some(value => value.message.response.kind === "configurationError"), false);
});

for (const [provider, name] of [
    ["ethereum", "requestAccounts"], ["ethereum", "switchEthereumChain"],
    ["ethereum", "addEthereumChain"], ["solana", "connect"],
]) {
    test(`${provider} ${name} returns changed authority and waits for an explicit new request`, async () => {
        const state = configurationState({ethereum: 1, solana: 1});
        const error = {code: 4100, message: "Changed"};
        let admissions = 0;
        const harness = makeHarness({sendMessage: message => {
            if (message.subject !== "message-to-wallet") { return undefined; }
            return ++admissions === 1 ? {kind: "error", id: message.message.id, provider, name, state, error}
                : {id: message.message.id, requestToken, admissionKind: "new", approvalRequired: true, state};
        }});
        await settle();
        const request = {...dappRequest(), provider, name};
        if (provider === "solana") { request.body = {publicKey: "", object: {params: {}}}; }
        else if (name !== "requestAccounts") { request.body.object = {chainId: "0xa"}; }
        harness.dispatchPage("request", request);
        await settle();
        const first = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(first.length, 1);
        assert.deepEqual(first[0].message, request);
        assert.deepEqual(clone(harness.postedMessages.at(-1).message.response),
            {kind: "error", id: request.id, provider, name, state: publicConfiguration(state), error});
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
        assert.equal(harness.context.bigWalletRequests.size, 0);
        assert.equal(harness.nextTimerDelay(), null);

        harness.dispatchPage("request", {...request, id: request.id + 2});
        await settle();
        const sent = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(sent.length, 2);
        assert.notEqual(sent[0].enqueueAttempt, sent[1].enqueueAttempt);
        assert.deepEqual(sent[1].authority, {context: state.context, revisions: state.revisions});
        assert.equal([...harness.context.bigWalletRequests.values()][0].model.phase, "waiting");
    });
}

for (const address of ["0x" + "2".repeat(40), ""]) {
    test(`chain-switch failure does not rewrite the request after ${address ? "an account change" : "disconnect"}`, async () => {
        const initial = {...configurationState(), ethereum: {address: "0x" + "1".repeat(40), chainId: "0x1"}};
        const state = {...configurationState({ethereum: 1, solana: 0}), ethereum: {address, chainId: "0x1"}};
        const harness = makeHarness({configurationResponse: {kind: "configuration", state: initial}, sendMessage: message => {
            if (message.subject !== "message-to-wallet") { return undefined; }
            return {kind: "error", id: message.message.id, provider: "ethereum",
                name: "switchEthereumChain", state, error: {code: 4100, message: "Changed"}};
        }});
        await settle();
        const request = {...dappRequest(), name: "switchEthereumChain",
            body: {...initial.ethereum, object: {chainId: "0xa"}}};
        harness.dispatchPage("request", request);
        await settle();
        const sent = harness.runtimeMessages.filter(message => message.subject === "message-to-wallet");
        assert.equal(sent.length, 1);
        assert.deepEqual(sent[0].message, request);
        assert.equal(request.body.address, initial.ethereum.address);
        assert.equal(harness.postedMessages.at(-1).message.response.error.code, 4100);
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
        assert.equal(harness.nextTimerDelay(), null);
    });
}

test("raw Ethereum signing cannot enter the content relay", async () => {
    const harness = makeHarness();
    await settle();
    harness.dispatchPage("request", {...dappRequest(), name: "signMessage"});
    await settle();
    assert.equal(harness.runtimeMessages.filter(value => value.subject === "message-to-wallet").length, 0);
    assert.equal(harness.context.bigWalletRequests.size, 0);
});

test("signing and ambiguous admissions never retry with refreshed authority", async () => {
    const harness = makeHarness({sendMessage: message => message.subject === "message-to-wallet" ? {
        kind: "error", id: message.message.id, provider: "ethereum", name: "signPersonalMessage",
        state: configurationState({ethereum: 1, solana: 0}), error: {code: 4100, message: "Changed"},
    } : undefined});
    await settle();
    harness.dispatchPage("request", {...dappRequest(), name: "signPersonalMessage"});
    await settle();
    assert.equal(harness.runtimeMessages.filter(value => value.subject === "message-to-wallet").length, 1);
    assert.equal(harness.postedMessages.at(-1).message.response.error.code, 4100);
});

for (const provider of ["ethereum", "solana"]) {
    for (const outcome of ["stale", "lost-then-success", "lost-then-stale"]) {
        test(`${provider} disconnect ${outcome} never replaces its authority or identity`, async () => {
            let calls = 0;
            const state = configurationState({ethereum: 3, solana: 3});
            const error = {code: 4100, message: "Changed"};
            const succeeds = outcome === "lost-then-success";
            const harness = makeHarness({sendMessage: message => {
                if (message.subject !== "disconnect") { return undefined; }
                calls += 1;
                if (calls === 1 && outcome !== "stale") { return undefined; }
                const base = {id: message.id, provider, name: "revokePermissions", state};
                return succeeds ? {...base, kind: "result", result: null, approvalCommitted: false}
                    : {...base, kind: "error", error};
            }});
            await settle();
            harness.dispatchPage("disconnect", {id: 7, provider});
            await settle();
            const sent = harness.runtimeMessages.filter(value => value.subject === "disconnect");
            assert.equal(sent.length, outcome === "stale" ? 1 : 2);
            if (sent.length === 2) { assert.deepEqual(sent[1], sent[0]); }
            assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), state);
            const terminal = harness.postedMessages.at(-1).message.response;
            assert.equal(terminal.kind, succeeds ? "result" : "error");
            if (!succeeds) { assert.deepEqual(clone(terminal.error), error); }
            assert.equal(harness.nextTimerDelay(), null);
        });
    }
}

test("disconnect never retries a precondition from another native context", async () => {
    const harness = makeHarness({sendMessage: message => message.subject === "disconnect" ? {
        id: message.id, provider: "ethereum", name: "revokePermissions", kind: "error",
        error: {code: 4100, message: "Different context"}, state: configurationState({ethereum: 1, solana: 0}, "b".repeat(64)),
    } : undefined});
    await settle();
    const generation = harness.generation();
    harness.dispatchPage("disconnect", {id: 7, provider: "ethereum"});
    await settle();
    assert.equal(harness.runtimeMessages.filter(value => value.subject === "disconnect").length, 1);
    assert.notEqual(harness.generation(), generation);
    const terminal = harness.postedMessages.map(value => value.message).findLast(message =>
        message.response?.id === 7 && message.response.name === "revokePermissions");
    assert.equal(terminal.providerGeneration, generation);
    assert.equal(terminal.response.state, null);
});

for (const provider of ["ethereum", "solana"]) {
    test(`${provider} queued page disconnect keeps its observed revision after same-account revoke and regrant`, async () => {
        const observed = 1;
        const current = 3;
        const initialState = {
            ...configurationState({ethereum: observed, solana: observed}),
            ethereum: {address: "0x0000000000000000000000000000000000000001", chainId: "0x1"},
            solana: {publicKey: "11111111111111111111111111111111"},
        };
        const refreshedState = {...initialState, revisions: {ethereum: current, solana: current}};
        const harness = makeHarness({configurationResponse: {kind: "configuration", state: initialState},
            sendMessage: message => message.subject === "disconnect" ? {
                kind: "error", id: message.id, provider, name: "revokePermissions",
                state: refreshedState, error: {code: 4100, message: "Authorization changed"},
            } : undefined});
        await settle();
        const generation = harness.generation();
        const queued = {id: 7, provider};
        harness.context.bigWalletPublishConfiguration(refreshedState, "https://wallet.example", generation);
        harness.dispatchPage("disconnect", queued, generation, observed);
        await settle();
        const sent = harness.runtimeMessages.filter(message => message.subject === "disconnect");
        assert.equal(sent.length, 1);
        assert.equal(sent[0].authority.revisions[provider], observed);
        assert.equal(sent[0].authority.revisions[provider === "ethereum" ? "solana" : "ethereum"], current);
        assert.deepEqual(clone(harness.context.bigWalletConfigurationState.state), refreshedState);
        assert.equal(harness.postedMessages.at(-1).message.response.error.code, 4100);
    });

    test(`${provider} queued page signing keeps its observed revision after same-account revoke and regrant`, async () => {
        const observed = 1;
        const current = 3;
        const initialState = configurationState({ethereum: 1, solana: 1});
        const refreshedState = configurationState({ethereum: 3, solana: 3});
        const harness = makeHarness({configurationResponse: {kind: "configuration", state: initialState},
            sendMessage: message => {
                if (message.subject !== "message-to-wallet") { return undefined; }
                assert.equal(message.authority.revisions[provider], observed);
                assert.equal(message.authority.revisions[provider === "ethereum" ? "solana" : "ethereum"], current);
                assert.deepEqual(Object.keys(message.message).sort(), ["body", "id", "name", "provider"]);
                return {kind: "error", id: message.message.id, provider, name: message.message.name,
                    state: refreshedState, error: {code: 4100, message: "Authorization changed"}};
            }});
        await settle();
        const generation = harness.generation();
        const queued = {id: 7, provider, name: provider === "ethereum" ? "signPersonalMessage" : "signMessage", body: provider === "ethereum"
            ? {address: "", chainId: "0x1", object: {data: "0x01"}}
            : {publicKey: "", object: {params: {message: "2"}}}};
        harness.context.bigWalletPublishConfiguration(refreshedState, "https://wallet.example", generation);
        harness.dispatchPage("request", queued, generation, observed);
        await settle();
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 1);
        assert.equal(harness.postedMessages.at(-1).message.response.error.code, 4100);
    });
}

test("page requests reject missing malformed and overflowing observed revisions", async () => {
    const harness = makeHarness();
    await settle();
    for (const observedRevision of [null, -1, 1.5, "1", Number.MAX_SAFE_INTEGER + 1]) {
        harness.dispatchPage("request", dappRequest(), harness.generation(), observedRevision);
    }
    harness.context.bigWalletPageMessage({
        source: harness.context.window,
        data: {
            direction: "big-wallet-provider-v1",
            kind: "request",
            message: dappRequest(),
            providerGeneration: harness.generation(),
        },
    });
    await settle();
    assert.equal(harness.runtimeMessages.filter(message => message.subject === "message-to-wallet").length, 0);
});

for (const provider of ["ethereum", "solana"]) {
    test(`${provider} disconnect rejects missing malformed and overflowing observed revisions`, async () => {
        const harness = makeHarness();
        await settle();
        const before = harness.postedMessages.length;
        const message = {id: 7, provider};
        for (const observedRevision of [null, -1, 1.5, "1", Number.MAX_SAFE_INTEGER + 1]) {
            harness.dispatchPage("disconnect", message, harness.generation(), observedRevision);
        }
        harness.context.bigWalletPageMessage({
            source: harness.context.window,
            data: {
                direction: "big-wallet-provider-v1",
                kind: "disconnect",
                message: {subject: "disconnect", ...message},
                providerGeneration: harness.generation(),
            },
        });
        await settle();
        assert.equal(harness.runtimeMessages.filter(message => message.subject === "disconnect").length, 0);
        const failures = harness.postedMessages.slice(before);
        assert.equal(failures.length, 6);
        for (const {message: {response}} of failures) {
            assert.equal(response.id, 7);
            assert.equal(response.provider, provider);
            assert.equal(response.error.code, -32603);
        }
    });
}

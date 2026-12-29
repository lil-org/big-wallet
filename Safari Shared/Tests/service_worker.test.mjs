// ∅ 2026 lil org

import assert from "node:assert/strict";
import {webcrypto} from "node:crypto";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";
import {deferred, nativeResult, nativeError, nativeAdmissionRejection, notificationFixture} from "./test_helpers.mjs";

const [wireSource, protocolSource, workerSource, sharedManifestSource, macManifestSource] =
    await Promise.all([
    readFile(new URL("../Resources/bridge_wire.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/protocol.generated.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/service_worker.js", import.meta.url), "utf8"),
    readFile(new URL("../Resources/manifest.json", import.meta.url), "utf8"),
    readFile(new URL("../../Safari macOS/Resources/manifest.json", import.meta.url), "utf8"),
    ]);
const requestToken = "123e4567-e89b-12d3-a456-426614174000";
const attempt = "00000001000000020000000300000004";
const documentSession = "0123456789abcdef0123456789abcdef";
const admissionDeadline = 1_700_000_900_000;
const wireContext = vm.createContext({URL, crypto: webcrypto, clearTimeout, setTimeout});
new vm.Script(protocolSource).runInContext(wireContext);
new vm.Script(wireSource).runInContext(wireContext);
const packagedBuildVersion = wireContext.BigWalletBridgeWire.BUILD_VERSION;
assert.match(packagedBuildVersion, /^.+\+[0-9]+$/);
const packagedMarketingVersion = packagedBuildVersion.split("+")[0];
const previousBuildVersion = packagedBuildVersion.replace(
    /[0-9]+$/,
    value => String(Math.max(0, Number(value) - 1))
);
const recoveryAlarmName = "manualSwitchRecovery";
function clone(value) {
    return typeof value === "undefined" ? undefined : JSON.parse(JSON.stringify(value));
}

test("worker rejects missing or malformed document sessions before native dispatch", async () => {
    const harness = makeHarness();
    for (const documentSession of [undefined, null, "", "0".repeat(31), "A".repeat(32)]) {
        assert.equal(await harness.dispatch(request(7, {documentSession})), undefined);
    }
    assert.equal(harness.nativeMessages.length, 0);
});

function snapshot({ethereum = {address: "", chainId: "0x1"}, solana = null, revisions = {ethereum: 0, solana: 0}} = {}) {
    return {context: "a".repeat(64), revisions, ethereum, solana};
}

function ethereumState(address, chainId = "0x1") {
    return {address, chainId};
}

function makeHarness({
    acknowledgeResponse = message => ({id: message.id, acknowledged: true}),
    cancelTimeout,
    alarms = new Map,
    configuredPopup = true,
    badgeRejects = false,
    createAlarm,
    getAlarm,
    dateNow,
    monotonicNow = () => 0,
    storage = new Map,
    storageGet,
    native,
    observeNativeReply,
    recoveryNative,
    pollNative,
    localizedMessages = {},
    openPopupMissing = false,
    openPopupRejects = false,
    privateBrowsing = false,
    queryTabs,
    getTab = id => ({id, url: "https://wallet.example/dapp", incognito: false}),
    runtimeSendMessage,
    scheduleTimeout,
    sendTabMessage,
    tabs = [{id: 3}, {id: 4}],
    storageBeforeRemove,
    storageBeforeSet,
    workerPrivateBrowsing = false,
} = {}) {
    const maintenanceMessages = [];
    const nativeMessages = [];
    const pollMessages = [];
    const recoveryMessages = [];
    const alarmGets = [];
    const alarmCreates = [];
    const alarmClears = [];
    const badgeTexts = [];
    const badgeDetails = [];
    const titles = [];
    const popupCalls = [];
    const runtimeMessages = [];
    const runtimeDeliveries = [];
    const tabMessages = [];
    const storageReads = [];
    const storageWrites = [];
    const storageRemovals = [];
    const timerDelays = [];
    const timers = new Map;
    let tabQueries = 0;
    let alarmListener;
    let installedListener;
    let listener;
    let startupListener;
    let toolbarListener;
    let tabActivatedListener;
    let tabUpdatedListener;
    let tabRemovedListener;
    const browser = {
        extension: {inIncognitoContext: workerPrivateBrowsing},
        alarms: {
            get(name) {
                alarmGets.push(name);
                return Promise.resolve(getAlarm
                    ? getAlarm(name, clone(alarms.get(name)))
                    : clone(alarms.get(name)));
            },
            clear(name) {
                alarmClears.push(name);
                return Promise.resolve(alarms.delete(name));
            },
            create(name, options) {
                alarmCreates.push({name, options: clone(options)});
                return Promise.resolve(createAlarm ? createAlarm(name, clone(options)) : undefined)
                    .then(() => { alarms.set(name, {
                        name,
                        scheduledTime: options.when ?? (dateNow?.() ?? Date.now()) +
                            (options.delayInMinutes ?? options.periodInMinutes ?? 0) * 60 * 1000,
                        ...(options.periodInMinutes === undefined ? {} : {periodInMinutes: options.periodInMinutes}),
                    }); });
            },
            onAlarm: {addListener(value) { alarmListener = value; }},
        },
        runtime: {
            id: "extension-id",
            getManifest() {
                return configuredPopup
                    ? {
                        action: {default_popup: "popup.html"},
                        version: packagedMarketingVersion,
                    }
                    : {action: {}, version: packagedMarketingVersion};
            },
            getURL(path) { return `safari-web-extension://extension-id/${path}`; },
            onInstalled: {addListener(value) { installedListener = value; }},
            onMessage: {addListener(value) { listener = value; }},
            onStartup: {addListener(value) { startupListener = value; }},
            sendNativeMessage(application, message) {
                if (["getRecoveryRequests", "maintainProfile"].includes(message.subject)) {
                    const messages = message.subject === "getRecoveryRequests" ? recoveryMessages : maintenanceMessages;
                    messages.push({application, message: clone(message)});
                    return Promise.resolve(recoveryNative ? recoveryNative(message) : recoveryReply(message.id));
                }
                if (["getExecutionStatus", "executeNativeApproval"].includes(message.subject)) {
                    assert.fail("Worker must not drive native execution");
                }
                nativeMessages.push({application, message: clone(message)});
                if (message.subject === "pollResponse") {
                    pollMessages.push({application, message: clone(message)});
                    if (pollNative) { return Promise.resolve(pollNative(message)); }
                    if (message.maintenance !== "none") {
                        return Promise.resolve({id: message.id, pending: true});
                    }
                }
                return Promise.resolve(message.subject === "acknowledgeResponse"
                    ? acknowledgeResponse(message)
                    : native ? native(message) : message.subject === "getLatestConfiguration"
                        ? {id: message.id, state: snapshot()} : undefined);
            },
            sendMessage(message) {
                runtimeMessages.push(clone(message));
                return runtimeSendMessage
                    ? Promise.resolve().then(() => runtimeSendMessage(message))
                    : Promise.resolve();
            },
        },
        i18n: {
            getMessage(key) { return localizedMessages[key] || ""; },
        },
        storage: {
            local: {
                get(keys) {
                    storageReads.push(clone(keys));
                    const values = {};
                    for (const key of keys === null ? storage.keys() : Array.isArray(keys) ? keys : [keys]) {
                        if (storage.has(key)) { values[key] = clone(storage.get(key)); }
                    }
                    return storageGet
                        ? Promise.resolve(storageGet(keys, values))
                        : Promise.resolve(values);
                },
                async set(values) {
                    await storageBeforeSet?.(clone(values));
                    storageWrites.push(clone(values));
                    for (const [key, value] of Object.entries(values)) {
                        storage.set(key, clone(value));
                    }
                },
                async remove(keys) {
                    await storageBeforeRemove?.(clone(keys));
                    storageRemovals.push(clone(keys));
                    for (const key of Array.isArray(keys) ? keys : [keys]) { storage.delete(key); }
                },
            },
        },
        action: {
            onClicked: {addListener(value) { toolbarListener = value; }},
            setBadgeText(value) {
                badgeTexts.push(value.text);
                badgeDetails.push(clone(value));
                return badgeRejects ? Promise.reject(new Error("badge unavailable")) : Promise.resolve();
            },
            setTitle(value) {
                titles.push(clone(value));
                return Promise.resolve();
            },
            openPopup() {
                popupCalls.push(true);
                return openPopupRejects
                    ? Promise.reject(new Error("popup unavailable"))
                    : Promise.resolve();
            },
        },
        tabs: {
            get(id) { return Promise.resolve(getTab(id)); },
            onActivated: {addListener(value) { tabActivatedListener = value; }},
            onUpdated: {addListener(value) { tabUpdatedListener = value; }},
            onRemoved: {addListener(value) { tabRemovedListener = value; }},
            query() {
                tabQueries += 1;
                return queryTabs ? Promise.resolve(queryTabs()) : Promise.resolve(tabs);
            },
            sendMessage(id, message) {
                tabMessages.push({id, message: clone(message)});
                return sendTabMessage
                    ? Promise.resolve(sendTabMessage(id, message))
                    : Promise.resolve(message.subject === "workflowProbe" ? {
                        subject: "workflowProbe", nonce: message.nonce,
                        buildVersion: packagedBuildVersion, workflowVersion: 5,
                    } : message.subject === "configurationInvalidated" ? true : undefined);
            },
        },
    };
    if (openPopupMissing) { delete browser.action.openPopup; }
    const HarnessDate = dateNow ? class extends Date {
        constructor(...values) {
            super(values.length > 0 ? values[0] : dateNow());
        }
        static now() { return dateNow(); }
    } : Date;
    const context = vm.createContext({
        browser,
        crypto: webcrypto,
        console,
        Date: HarnessDate,
        performance: {now: monotonicNow},
        importScripts(...names) {
            const sources = {"protocol.generated.js": protocolSource, "bridge_wire.js": wireSource};
            for (const name of names) {
                assert.ok(Object.hasOwn(sources, name), name);
                new vm.Script(sources[name]).runInContext(context);
                if (name === "protocol.generated.js" && observeNativeReply) {
                    const protocol = context.BigWalletProtocol;
                    context.BigWalletProtocol = {...protocol, decodeNativeReply(subject, value, id) {
                        const reply = protocol.decodeNativeReply(subject, value, id);
                        observeNativeReply(subject, reply);
                        return reply;
                    }};
                }
            }
        },
        Map,
        Object,
        Promise,
        Set,
        URL,
        clearTimeout(id) {
            timers.delete(id);
            cancelTimeout?.(id);
        },
        setTimeout(callback, delay) {
            timerDelays.push(delay);
            if (scheduleTimeout) { return scheduleTimeout(callback, delay); }
            const id = timerDelays.length;
            timers.set(id, {callback, delay});
            return id;
        },
    });
    new vm.Script(workerSource).runInContext(context);
    const defaultSender = {
        id: "extension-id",
        frameId: 0,
        url: "https://wallet.example/dapp",
        tab: {
            id: 9,
            url: "https://wallet.example/dapp",
            incognito: privateBrowsing,
        },
    };
    return {
        alarms,
        alarmGets,
        alarmClears,
        alarmCreates,
        badgeTexts,
        badgeDetails,
        titles,
        nativeMessages,
        pollMessages,
        recoveryMessages,
        maintenanceMessages,
        popupCalls,
        runtimeMessages,
        runtimeDeliveries,
        storage,
        storageReads,
        storageRemovals,
        storageWrites,
        tabMessages,
        tabQueries() { return tabQueries; },
        timerDelays,
        read(expression) {
            return vm.runInContext(expression, context);
        },
        install(details) {
            return installedListener(details);
        },
        clickToolbar(tab) {
            toolbarListener(tab);
        },
        activateTab(tabId, windowId) {
            tabActivatedListener({tabId, windowId});
        },
        updateTab(id, changes) {
            tabUpdatedListener?.(id, changes);
        },
        removeTab(id) {
            tabRemovedListener?.(id);
        },
        async fireAlarm(name = recoveryAlarmName) {
            const alarm = alarms.get(name);
            if (!alarm) { return; }
            if (alarm.periodInMinutes === undefined) {
                alarms.delete(name);
            } else {
                alarms.set(name, {...alarm,
                    scheduledTime: (dateNow?.() ?? Date.now()) + alarm.periodInMinutes * 60 * 1000});
            }
            await alarmListener?.(clone(alarm));
            await settle();
        },
        async runTimer(delay = 1000) {
            const entry = [...timers].find(([, value]) => value.delay === delay);
            if (!entry) { return false; }
            const [id, timer] = entry;
            timers.delete(id);
            await timer.callback();
            await settle();
            return true;
        },
        startup() {
            return startupListener();
        },
        dispatch(request, sender = defaultSender) {
            if (sender?.tab) { request = {documentSession, ...request}; }
            return new Promise(resolve => {
                const delivery = {handled: null, replies: []};
                runtimeDeliveries.push(delivery);
                delivery.handled = listener(request, sender, response => {
                    delivery.replies.push(clone(response));
                    resolve(response);
                });
                if (delivery.handled === false) { resolve(undefined); }
                else { assert.equal(delivery.handled, true); }
            });
        },
    };
}

async function settle() {
    await new Promise(setImmediate);
}

function request(id = 7, overrides = {}) {
    const {message: messageOverrides = {}, ...requestOverrides} = overrides;
    return {
        admissionDeadline,
        approvalWindow: {deadline: admissionDeadline, remaining: 900_000},
        authority: {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}},
        subject: "message-to-wallet",
        message: {
            id,
            name: "requestAccounts",
            provider: "ethereum",
            body: {address: "", chainId: "0x1"},
            ...messageOverrides,
        },
        enqueueAttempt: attempt,
        workflowVersion: 5,
        ...requestOverrides,
    };
}

test("worker relays exact native admission rejections without opening approval UI", async () => {
    const harness = makeHarness({native: message => nativeAdmissionRejection(message.id)});
    const response = await harness.dispatch(request());
    assert.deepEqual(clone(response), nativeAdmissionRejection(7));
    assert.equal(harness.nativeMessages.length, 1);
    assert.deepEqual(harness.popupCalls, []);
    assert.deepEqual(harness.tabMessages, []);
});

test("worker maps native RPC overload to a correlated provider limit error", async () => {
    const harness = makeHarness({native: message => nativeAdmissionRejection(message.id)});
    const response = await harness.dispatch({subject: "rpc", id: 7, body: "{}", chainId: "0x1", workflowVersion: 5});
    assert.equal(response.id, 7);
    assert.equal(response.kind, "error");
    assert.equal(response.error.code, -32005);
    assert.deepEqual(clone(response.error.data), {reason: "busy", dispatched: false});
    assert.equal(harness.nativeMessages.length, 1);
});

test("poll and acknowledgement overload never publish successful completion", async () => {
    for (const stage of ["poll", "acknowledge"]) {
        const harness = makeHarness({
            pollNative: message => stage === "poll" ? nativeAdmissionRejection(message.id) : {
                id: message.id, state: snapshot(), response: nativeResult({
                    id: message.id, provider: "ethereum", name: "requestAccounts", result: [],
                }),
            },
            acknowledgeResponse: message => nativeAdmissionRejection(message.id),
        });
        const response = await harness.dispatch(responseRequest("getResponse"));
        assert.deepEqual(clone(response), nativeAdmissionRejection(7));
        assert.deepEqual(harness.tabMessages, []);
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject),
            stage === "poll" ? ["pollResponse"] : ["pollResponse", "acknowledgeResponse"]);
    }
});

function manualSwitchIntent(overrides = {}) {
    return {
        subject: "manualSwitchIntent",
        workflowVersion: 5,
        ...overrides,
    };
}

function manualSwitchDenial(id, state) {
    return {id, state, response: nativeError({
        id, name: "switchAccount", provider: "multiple",
        error: {code: 4100, message: "Authorization changed while the request was pending"},
    })};
}

function recoveryReply(id, {active = false, manual = [], completedOrigins = [], ...fields} = {}) {
    return {id, active, manual, completedOrigins, ...fields};
}

const manualCompletion = {id: 31, requestToken, configurationKey: "https://wallet.example"};
const switchAccepted = {kind: "accepted", configurationKey: "https://wallet.example"};

function contentSender(tab = {}) {
    return {
        id: "extension-id",
        frameId: 0,
        url: tab.url || "https://wallet.example/dapp",
        tab: {
            id: 9,
            url: "https://wallet.example/dapp",
            incognito: false,
            ...tab,
        },
    };
}


function popupSender(overrides = {}) {
    return {id: "extension-id", url: "safari-web-extension://extension-id/popup.html", ...overrides};
}
function configurationRequest() {
    return {subject: "getLatestConfiguration", workflowVersion: 5};
}
function popupConfigurationRequest(tabId = 9, configurationKey = "https://wallet.example") {
    return {...configurationRequest(), target: {tabId, configurationKey},
        __bwContext: {source: "popup", privateBrowsing: false}};
}
function responseRequest(subject = "getResponse") {
    return {subject, id: 7, requestToken, workflowVersion: 5};
}
function completionRequest(items = [{id: 7, requestToken, configurationKey: "https://wallet.example"}]) {
    return {subject: "applyCompletedResponses", id: 91, items, workflowVersion: 5,
        __bwContext: {source: "popup", privateBrowsing: false}};
}
function completionReply({id, items}, statuses = []) {
    return {id, results: items.map(({requestToken}, index) => ({requestToken, status: statuses[index] ?? "applied"}))};
}
function delivery(id = 7, state = snapshot(), result = []) {
    return {id, state, response: nativeResult({id, name: "requestAccounts", provider: "ethereum", result})};
}

test("bootstrap reads native and ignores all old browser authority", async () => {
    const state = snapshot({ethereum: ethereumState("0x01")});
    const harness = makeHarness({storage: new Map([["https://wallet.example", {bad: "cached grant"}],
        ["providerApprovalLease:wallet.example", {bad: "lease"}], ["nativeExecutionJobs", ["untrusted"]]]),
        native: message => ({id: message.id, state})});
    await settle();
    assert.deepEqual(clone(await harness.dispatch(configurationRequest())), {kind: "configuration", state});
    assert.deepEqual(harness.storageReads, []);
    assert.deepEqual(harness.storageWrites, []);
    assert.deepEqual(harness.storageRemovals, []);
    assert.equal(harness.nativeMessages.at(-1).message.subject, "getLatestConfiguration");
});

test("extension update removes shipped host connections without importing grants or deleting unrelated storage", async () => {
    const ethereum = {provider: "ethereum", results: [`0x${"1".repeat(40)}`], chainId: "0x1"};
    const solana = {provider: "solana", publicKey: "11111111111111111111111111111111"};
    const obsolete = new Map([
        ["wallet.example", [ethereum, solana]],
        ["localhost:8080", [ethereum]],
        ["wallet.example:80", [solana]],
        ["wallet.example:443", [ethereum]],
        ["[::1]:8080", [solana]],
        ["single.example", ethereum],
        ["wrapped.example", {latestConfigurations: [solana]}],
    ]);
    const preserved = new Map([
        ["workflowUpdateRecoveryNeeded", true],
        ["preferences", {theme: "dark"}],
        ["settings", []],
        ["disconnected.example", []],
        ["empty-wrapper.example", {latestConfigurations: []}],
        ["notes.example", {notes: "Keep this"}],
        ["mixed.example", [ethereum, {notes: "Keep this too"}]],
        ["wrapped-settings.example", {latestConfigurations: [solana], theme: "dark"}],
        ["https://wallet.example", {permissions: "unrelated record"}],
        ["https://origin.example", [ethereum]],
        ["wallet.example/path", [solana]],
        ["providerApprovalLease:wallet.example", {token: "unrelated"}],
        ["nativeExecutionJobs", {jobs: []}],
    ]);
    const storage = new Map([...obsolete, ...preserved]);
    const harness = makeHarness({storage});
    await settle();

    await harness.install({reason: "update", previousVersion: "1.0.98"});

    assert.deepEqual([...storage], [...preserved]);
    assert.deepEqual(harness.storageReads, [null]);
    assert.deepEqual(harness.storageRemovals, [[...obsolete.keys()]]);
    assert.deepEqual(harness.storageWrites, [{workflowUpdateRecoveryNeeded: true}]);
    assert.deepEqual(clone(await harness.dispatch(configurationRequest())), {kind: "configuration", state: snapshot()});
    assert.deepEqual(harness.nativeMessages.map(({message}) => message.subject), ["getLatestConfiguration"]);
    await harness.install({reason: "update", previousVersion: packagedMarketingVersion});
    assert.deepEqual([...storage], [...preserved]);
    assert.deepEqual(harness.storageRemovals, [[...obsolete.keys()]]);
});

test("fresh installation and browser startup leave host records untouched", async () => {
    const saved = ["wallet.example", [{provider: "ethereum", results: ["0x01"], chainId: "0x1"}]];
    const storage = new Map([saved, ["workflowUpdateRecoveryNeeded", true], ["preferences", {theme: "dark"}]]);
    const harness = makeHarness({storage});
    await settle();
    await harness.install({reason: "install"});
    assert.equal(storage.get("workflowUpdateRecoveryNeeded"), true);
    await harness.startup();
    assert.deepEqual([...storage], [saved, ["preferences", {theme: "dark"}]]);
    assert.deepEqual(harness.storageReads, []);
    assert.deepEqual(harness.storageRemovals, ["workflowUpdateRecoveryNeeded"]);
});

test("update cleanup follows recovery-marker persistence and finishes before a queued startup clears it", async () => {
    let finishMarker;
    let finishRemoval;
    const storage = new Map([["wallet.example", [{provider: "solana", publicKey: "11111111111111111111111111111111"}]]]);
    const harness = makeHarness({storage,
        storageBeforeSet: () => new Promise(resolve => { finishMarker = resolve; }),
        storageBeforeRemove: keys => Array.isArray(keys) ? new Promise(resolve => { finishRemoval = resolve; }) : undefined,
    });
    await settle();
    const updating = harness.install({reason: "update"});
    const starting = harness.startup();
    await settle();
    assert.deepEqual(harness.storageReads, []);
    assert.deepEqual(harness.storageRemovals, []);
    finishMarker();
    await settle();
    assert.deepEqual(harness.storageReads, [null]);
    assert.equal(storage.get("workflowUpdateRecoveryNeeded"), true);
    assert.equal(storage.has("wallet.example"), true);
    finishRemoval();
    await Promise.all([updating, starting]);
    assert.equal(storage.size, 0);
    assert.deepEqual(harness.storageRemovals, [["wallet.example"], "workflowUpdateRecoveryNeeded"]);
});

for (const failure of ["read", "remove"]) {
    test(`failed update cleanup ${failure} preserves recovery and does not block native requests`, async () => {
        const record = [{provider: "solana", publicKey: "11111111111111111111111111111111"}];
        const storage = new Map([["wallet.example", record], ["preferences", {theme: "dark"}]]);
        const harness = makeHarness({storage,
            storageGet: (keys, values) => {
                if (failure === "read" && keys === null) { throw new Error("storage unavailable"); }
                return values;
            },
            storageBeforeRemove: keys => {
                if (failure === "remove" && Array.isArray(keys)) { throw new Error("storage unavailable"); }
            },
        });
        await settle();
        const discoveries = harness.recoveryMessages.length;
        await harness.install({reason: "update"});
        await settle();
        assert.deepEqual(storage.get("wallet.example"), record);
        assert.equal(storage.get("workflowUpdateRecoveryNeeded"), true);
        assert.deepEqual(storage.get("preferences"), {theme: "dark"});
        assert.ok(harness.recoveryMessages.length > discoveries);
        assert.deepEqual(clone(await harness.dispatch(configurationRequest())), {kind: "configuration", state: snapshot()});
        await harness.startup();
        assert.equal(storage.has("workflowUpdateRecoveryNeeded"), false);
    });
}

test("unreadable browser records cannot block configuration or account switching across origins and worker restarts", async () => {
    const origins = ["https://wallet.example", "https://other.example", "http://wallet.example"];
    const storage = new Map([
        [origins[0], "unreadable permission record"],
        [origins[1], {schemaVersion: Number.MAX_SAFE_INTEGER, grants: ["opaque"]}],
        [origins[2], null],
        ["wallet.example", {permissions: false}],
        ["other.example", [null]],
        ["providerApprovalLease:wallet.example", {token: "invalid"}],
        ["providerApprovalLease:other.example", "unreadable lease"],
        ["nativeExecutionJobs", {jobs: "unreadable"}],
    ]);
    const originalStorage = clone([...storage]);
    const states = new Map(origins.map((origin, index) => [origin, {
        ...snapshot({
            ethereum: index === 0 ? ethereumState(`0x${"1".repeat(40)}`) : ethereumState(""),
            revisions: {ethereum: index + 2, solana: index + 5},
        }),
        context: "abc"[index].repeat(64),
    }]));
    for (let restart = 0; restart < 2; restart += 1) {
        const harness = makeHarness({storage,
            getTab: id => ({id, url: `${origins[id - 9]}/dapp`, incognito: false}),
            storageGet: (keys, values) => {
                assert.equal(keys, "workflowUpdateRecoveryNeeded");
                return values;
            },
            native: message => {
                const state = states.get(message.configurationKey);
                assert.ok(state);
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
                assert.equal(message.name, "switchAccount");
                assert.equal(message.host, new URL(message.configurationKey).host);
                assert.deepEqual(clone(message.authority), {context: state.context, revisions: state.revisions});
                assert.deepEqual(clone(message.body), {});
                return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state};
            },
        });
        await settle();
        for (const [index, origin] of origins.entries()) {
            const sender = contentSender({id: index + 9, url: `${origin}/dapp`});
            for (const configurationSender of [sender, popupSender()]) {
                const command = configurationSender === sender ? configurationRequest()
                    : popupConfigurationRequest(index + 9, origin);
                assert.deepEqual(clone(await harness.dispatch(command, configurationSender)),
                    configurationSender === sender ? {kind: "configuration", state: states.get(origin)}
                        : {kind: "configuration", ethereumAddress: states.get(origin).ethereum.address,
                            solanaPublicKey: states.get(origin).solana?.publicKey ?? null});
            }
            const response = await harness.dispatch(manualSwitchIntent(), sender);
            assert.deepEqual(clone(response), {kind: "accepted", configurationKey: origin});
        }
        assert.equal(harness.nativeMessages.filter(({message}) => message.name === "switchAccount").length, origins.length);
        assert.equal(harness.popupCalls.length, origins.length);
        assert.deepEqual(harness.storageReads, []);
        assert.deepEqual(harness.storageWrites, []);
        assert.deepEqual(harness.storageRemovals, []);
        assert.deepEqual(clone([...storage]), originalStorage);
    }
});

test("every bootstrap reaches native, including same-origin callers sharing a worker", async () => {
    let profile = "a";
    const harness = makeHarness({native: message => ({id: message.id, state: {...snapshot(), context: profile.repeat(64)}})});
    const first = await harness.dispatch(configurationRequest());
    profile = "b";
    const second = await harness.dispatch(configurationRequest(), contentSender({id: 10}));
    assert.equal(first.state.context, "a".repeat(64));
    assert.equal(second.state.context, "b".repeat(64));
});

test("RPC carries immutable browser-derived site and document provenance", async () => {
    const harness = makeHarness({native: message => ({id: message.id, result: "0x1"})});
    const sender = {...contentSender(), origin: "https://wallet.example", documentId: "document-one"};
    const pending = harness.dispatch({subject: "rpc", id: 7, body: "{}", chainId: "0x1", workflowVersion: 5}, sender);
    sender.url = "https://changed.example";
    sender.tab.id = 99;
    sender.tab.incognito = true;
    sender.documentId = "document-two";
    assert.equal((await pending).kind, "result");
    assert.deepEqual(harness.nativeMessages[0].message.__bwContext, {
        source: "site", privateBrowsing: false,
        site: {host: "wallet.example", configurationKey: "https://wallet.example"},
        document: {documentSession, tabId: 9, frameId: 0, documentId: "document-one"},
    });
});

test("unknown content privacy never reaches native wallet operations", async () => {
    for (const incognito of [undefined, null, "false"]) {
        const harness = makeHarness({native: () => assert.fail("Unknown content privacy reached native")});
        const sender = contentSender({incognito});
        assert.equal((await harness.dispatch(configurationRequest(), sender)).kind, "configurationError");
        assert.equal((await harness.dispatch(request(), sender)).kind, "error");
        assert.equal((await harness.dispatch({subject: "rpc", id: 7, body: "{}", chainId: "0x1", workflowVersion: 5}, sender)).kind, "error");
        assert.equal(await harness.dispatch(responseRequest(), sender), undefined);
        assert.equal(await harness.dispatch(manualSwitchIntent(), sender), undefined);
        assert.equal(await harness.dispatch({subject: "disconnect", id: 7, provider: "ethereum", attempt,
            authority: request().authority, workflowVersion: 5}, sender), undefined);
        assert.deepEqual(harness.nativeMessages, []);
    }
    const harness = makeHarness();
    const sender = {...contentSender(), incognito: "false"};
    assert.equal(await harness.dispatch(configurationRequest(), sender), undefined);
    assert.deepEqual(harness.nativeMessages, []);
});

test("content cannot provide native provenance or duplicate site identity", async () => {
    const harness = makeHarness();
    for (const fields of [
        {host: "wallet.example"}, {configurationKey: "https://wallet.example"},
        {__bwContext: {source: "popup", privateBrowsing: false}},
    ]) {
        assert.equal(await harness.dispatch({...configurationRequest(), ...fields}), undefined);
        assert.equal(await harness.dispatch(request(7, fields)), undefined);
    }
    assert.deepEqual(harness.nativeMessages, []);
});

test("popup configuration revalidates its selected target without impersonating the site", async () => {
    const harness = makeHarness();
    assert.equal((await harness.dispatch(popupConfigurationRequest(), popupSender())).kind, "configuration");
    assert.deepEqual(harness.nativeMessages[0].message.__bwContext, {source: "popup", privateBrowsing: false});
    assert.equal(harness.nativeMessages[0].message.configurationKey, "https://wallet.example");
    for (const tab of [
        {id: 9, url: "https://changed.example", incognito: false},
        {id: 9, url: "https://wallet.example", incognito: true},
        {id: 9, url: "https://wallet.example"},
        {id: 8, url: "https://wallet.example", incognito: false},
        null,
    ]) {
        const invalid = makeHarness({getTab: () => tab});
        assert.equal((await invalid.dispatch(popupConfigurationRequest(), popupSender())).kind, "configurationError");
        assert.deepEqual(invalid.nativeMessages, []);
    }
    for (const context of [undefined, {source: "worker", privateBrowsing: false}]) {
        const invalid = makeHarness();
        assert.equal(await invalid.dispatch({...popupConfigurationRequest(), __bwContext: context}, popupSender()), undefined);
        assert.deepEqual(invalid.nativeMessages, []);
    }
});

test("worker recovery uses its own known privacy independently of tabs", async () => {
    const normal = makeHarness({tabs: [], queryTabs: () => assert.fail("Empty recovery must not inspect tabs")});
    await settle();
    assert.deepEqual(normal.recoveryMessages[0].message.__bwContext, {source: "worker", privateBrowsing: false});
    for (const workerPrivateBrowsing of [true, null, "false"]) {
        const blocked = makeHarness({workerPrivateBrowsing});
        await settle();
        assert.deepEqual(blocked.recoveryMessages, []);
        assert.deepEqual(blocked.nativeMessages, []);
    }
});

test("cold native unavailability never becomes an empty grant", async () => {
    for (const native of [() => undefined, () => { throw new Error("offline"); }, message => ({id: message.id, unavailable: true})]) {
        const harness = makeHarness({native});
        assert.equal((await harness.dispatch(configurationRequest())).kind, "configurationError");
    }
});

test("admission relays native authority preconditions and obtains native ACK", async () => {
    const state = snapshot();
    const harness = makeHarness({native: message => ({id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state})});
    const response = await harness.dispatch(request());
    assert.deepEqual(clone(response), {id: 7, admissionKind: "new", approvalRequired: true, requestToken, state});
    const message = harness.nativeMessages.at(-1).message;
    assert.deepEqual(message.authority, request().authority);
    assert.deepEqual(message.approvalWindow, request().approvalWindow);
    assert.equal(message.host, "wallet.example");
    assert.equal(message.configurationKey, "https://wallet.example");
    assert.deepEqual(message.__bwContext, {source: "site", privateBrowsing: false,
        site: {host: "wallet.example", configurationKey: "https://wallet.example"}, document: {documentSession, tabId: 9, frameId: 0}});
    assert.equal(Object.hasOwn(message, "revisions"), false);
    assert.equal(message.replayOnly, false);
    assert.equal(harness.popupCalls.length, 1);
    assert.equal(harness.alarms.has(recoveryAlarmName), true);
    assert.deepEqual(harness.storageWrites, []);
});

test("worker forwards a shortened approval window without changing the original attempt", async () => {
    const harness = makeHarness({native: message => ({
        id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot(),
    })});
    const approvalWindow = {deadline: admissionDeadline - 900_000, remaining: 1_000};
    const response = await harness.dispatch(request(7, {approvalWindow}));
    assert.equal(response.requestToken, requestToken);
    const message = harness.nativeMessages.at(-1).message;
    assert.deepEqual(message.approvalWindow, approvalWindow);
    assert.equal(message.admissionDeadline, admissionDeadline);
    assert.equal(message.enqueueAttempt, attempt);
    assert.equal(message.replayOnly, false);
});

test("late document retries forward a recovery-only lookup for the original attempt", async () => {
    const harness = makeHarness({native: message => ({
        id: message.id, admissionKind: "replay", approvalRequired: false, requestToken, state: snapshot(),
    })});
    for (const replayOnly of [false, "true", null]) {
        assert.equal(await harness.dispatch(request(7, {replayOnly})), undefined);
    }
    assert.equal(harness.nativeMessages.some(({message}) => message.enqueueAttempt === attempt), false);
    await harness.dispatch(request());
    const approvalWindow = {deadline: admissionDeadline - 900_000, remaining: 0};
    const response = await harness.dispatch(request(7, {approvalWindow, replayOnly: true}));
    assert.equal(response.admissionKind, "replay");
    const [{message: original}, {message}] = harness.nativeMessages.filter(({message}) => message.enqueueAttempt === attempt);
    assert.deepEqual(message, {...original, approvalWindow, replayOnly: true});
    assert.ok(Buffer.byteLength(JSON.stringify(message)) <= Buffer.byteLength(JSON.stringify(original)));
    assert.equal(message.replayOnly, true);
    assert.equal(message.admissionDeadline, admissionDeadline);
    assert.equal(message.__bwContext.document.documentSession, documentSession);
    assert.equal(harness.popupCalls.length, 0);
});

test("raw Ethereum signing cannot reach native messaging", async () => {
    const harness = makeHarness();
    await settle();
    const nativeCalls = harness.nativeMessages.length;
    const response = await harness.dispatch(request(7, {message: {name: "signMessage"}}));
    assert.equal(response, undefined);
    assert.equal(harness.nativeMessages.length, nativeCalls);
    assert.equal(harness.popupCalls.length, 0);
});

test("native rejection wins over a cached account and carries a fresh snapshot", async () => {
    const state = snapshot({revisions: {ethereum: 9, solana: 0}});
    const harness = makeHarness({native: message => ({id: message.id, state, response: nativeError({
        id: message.id, name: message.name, provider: message.provider, error: {code: 4100, message: "Revoked"},
    })})});
    const response = await harness.dispatch(request(7, {message: {name: "signPersonalMessage", body: {address: "0x01"}}}));
    assert.equal(response.error.code, 4100);
    assert.deepEqual(clone(response.state), state);
    assert.deepEqual(harness.storageWrites, []);
});

test("broadcast admission relays correlated native refusals independently of provider error data", async () => {
    const state = snapshot(), name = "signTransaction", provider = "ethereum", id = 7;
    const error = {code: 4001, message: "Canceled", data: {admissionRefusal: "expired"}};
    const terminal = nativeError({id, name, provider, error});
    const page = {kind: "error", id, name, provider, error, state: null};
    const delivery = {id, response: terminal, state};
    for (const [native, expected] of [
        [terminal, page],
        [{admissionRefusal: "expired", reply: terminal}, {admissionRefusal: "expired", reply: page}],
        [{admissionRefusal: "staleNonceEpoch", reply: delivery}, {admissionRefusal: "staleNonceEpoch", reply: {...page, state}}],
        [{admissionRefusal: "unauthorized", reply: {...delivery, id: 8}}, undefined],
        [{admissionRefusal: "unauthorized", reply: {...delivery, response: {...terminal, id: 8}}}, undefined],
        [{admissionRefusal: "unauthorized", reply: {...delivery, id: 8, response: {...terminal, id: 8}}}, undefined],
        [{admissionRefusal: "unauthorized", reply: terminal}, undefined],
        [{admissionRefusal: "expired", reply: delivery}, undefined],
        [{admissionRefusal: "expired", reply: {...terminal, name: "signPersonalMessage"}}, undefined],
        [{admissionRefusal: "expired", reply: {...terminal, approvalCommitted: true}}, undefined],
        [{admissionRefusal: "expired", reply: {...terminal, authorizationFailure: true}}, undefined],
        [{admissionRefusal: "expired", reply: terminal, extra: true}, undefined],
        [{admissionRefusal: "unknown", reply: terminal}, undefined],
    ]) {
        const harness = makeHarness({native: () => native});
        const response = await harness.dispatch(request(id, {message: {name, body: {address: "", chainId: "0x1", object: {}}}}));
        assert.deepEqual(clone(response), expected);
    }
});

test("only Solana broadcasts can receive a refusal and never for an Ethereum nonce", async () => {
    const provider = "solana", id = 7, state = snapshot(), error = {code: 4100, message: "Changed"};
    for (const [name, admissionRefusal, accepted] of [
        ["signAndSendTransaction", "unauthorized", true],
        ["signAndSendTransaction", "staleNonceEpoch", false],
        ["signTransaction", "unauthorized", false],
    ]) {
        const response = nativeError({id, provider, name, error});
        const harness = makeHarness({native: () => ({admissionRefusal, reply: {id, state, response}})});
        const result = await harness.dispatch(request(id, {message: {provider, name, body: {publicKey: "", object: {}}}}));
        assert.equal(harness.nativeMessages.length, 1);
        assert.deepEqual(clone(result), accepted
            ? {admissionRefusal, reply: {id, provider, name, state, kind: "error", error}}
            : undefined);
    }
});

test("malformed Solana trust options return a correlated error without native admission", async () => {
    const harness = makeHarness({native: () => assert.fail("must not reach native")});
    await settle();
    const alarmGets = harness.alarmGets.length;
    for (const name of ["connect", "signMessage", "signTransaction", "signAllTransactions", "signAndSendTransaction"]) {
        for (const onlyIfTrusted of [null, "true", 1, [], {}]) {
            const response = await harness.dispatch(request(7, {message: {
                name, provider: "solana", body: {publicKey: "", object: {params: {onlyIfTrusted}}},
            }}));
            assert.deepEqual(clone(response), {kind: "error", id: 7, provider: "solana", name,
                state: null, error: {code: -32602, message: "onlyIfTrusted must be a boolean"}});
        }
    }
    assert.equal(harness.nativeMessages.length, 0);
    assert.equal(harness.pollMessages.length, 0);
    assert.equal(harness.alarmGets.length, alarmGets);
});

test("Solana trust options accept booleans and absent fields but reject explicit undefined", async () => {
    const harness = makeHarness({native: message => ({id: message.id, admissionKind: "new", approvalRequired: false, requestToken, state: snapshot()})});
    const inherited = Object.create({onlyIfTrusted: "invalid inherited value"});
    for (const params of [undefined, {}, {onlyIfTrusted: false}, {onlyIfTrusted: true}, inherited]) {
        const response = await harness.dispatch(request(7, {message: {
            name: "connect", provider: "solana", body: {publicKey: "", object: params === undefined ? {} : {params}},
        }}));
        assert.equal(response.requestToken, requestToken);
    }
    assert.equal(harness.nativeMessages.length, 5);
    assert.equal(await harness.dispatch(request(7, {message: {
        name: "connect", provider: "solana", body: {publicKey: "", object: {params: {onlyIfTrusted: undefined}}},
    }})), undefined);
    assert.equal(harness.nativeMessages.length, 5);
});

test("sender identity and strict native authority schema precede admission", async () => {
    const harness = makeHarness({native: () => assert.fail("must not reach native")});
    await settle();
    for (const changed of [{authority: undefined}, {authority: {context: "a".repeat(64), revisions: {ethereum: -1, solana: 0}}},
        {host: "forged.example"}, {configurationKey: "https://forged.example"}, {revisions: {ethereum: 0, solana: 0}},
        {approvalWindow: undefined}, {approvalWindow: {deadline: admissionDeadline, remaining: -1}},
        {approvalWindow: {deadline: admissionDeadline, remaining: 900_001}},
        {enqueueAttempt: "bad"}, {workflowVersion: 3}]) {
        assert.equal(await harness.dispatch(request(7, changed)), undefined);
    }
    for (const sender of [null, {}, popupSender(), {...contentSender(), id: "foreign"},
        {...contentSender(), frameId: 1}, {...contentSender(), url: "data:text/html,hello"}]) {
        assert.equal(await harness.dispatch(request(), sender), undefined);
    }
    assert.equal(harness.nativeMessages.length, 0);
});

test("private browsing never admits or returns a grant", async () => {
    for (const localized of [undefined, "Localized Private Browsing explanation"]) {
        const harness = makeHarness({privateBrowsing: true,
            localizedMessages: {private_browsing_unsupported: localized},
            native: () => assert.fail("private native request")});
        const error = {code: 4200, message: localized ?? "Big Wallet requests are unavailable in Private Browsing."};
        assert.deepEqual(clone((await harness.dispatch(request())).error), error);
        assert.deepEqual(clone(await harness.dispatch(configurationRequest())), {kind: "configurationError", error});
        assert.equal(harness.nativeMessages.length, 0);
    }
});

test("a committed response wakes the independent notification queue after acknowledgement", async () => {
    const queue = notificationFixture();
    const state = snapshot({ethereum: ethereumState("0x01"), revisions: {ethereum: 1, solana: 0}});
    const harness = makeHarness({
        ...queue, pollNative: () => { queue.enqueue(firstChange); return delivery(7, state, ["0x01"]); },
        tabs: [{id: 3, incognito: false, url: "https://wallet.example/a"}, {id: 4, url: "https://other.example"},
            {id: 5, url: "https://wallet.example/b", incognito: true}]});
    const response = await harness.dispatch(responseRequest());
    assert.deepEqual(clone(response.state), state);
    assert.deepEqual(clone(response.result), ["0x01"]);
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), [
        "pollResponse", "acknowledgeResponse", "takeConfigurationNotifications", "acknowledgeConfigurationNotifications",
    ]);
    assert.equal(harness.pollMessages[0].message.maintenance, "interactive");
    assert.deepEqual(harness.storageWrites, []);
    assert.deepEqual(harness.tabMessages, [{id: 3, message: {
        subject: "configurationInvalidated", configurationKey: "https://wallet.example", workflowVersion: 5,
    }}]);
});

test("a lost acknowledgement retries the same delivery with a passive poll", async () => {
    let count = 0;
    const harness = makeHarness({
        pollNative: () => delivery(),
        acknowledgeResponse: message => ++count === 1
        ? undefined : {id: message.id, acknowledged: true}});
    assert.equal(await harness.dispatch(responseRequest()), undefined);
    assert.equal((await harness.dispatch(responseRequest())).kind, "result");
    assert.equal(count, 2);
    assert.deepEqual(harness.pollMessages.map(value => value.message.maintenance), ["interactive", "none"]);
    assert.deepEqual(harness.pollMessages.map(value => value.message.requestToken), [requestToken, requestToken]);
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), [
        "pollResponse", "acknowledgeResponse", "pollResponse", "acknowledgeResponse",
    ]);
    assert.deepEqual(harness.storageWrites, []);
});

test("response delivery waits for its poll and acknowledgement before publishing", async () => {
    let resolvePoll;
    let resolveAcknowledgement;
    const harness = makeHarness({
        pollNative: () => new Promise(resolve => { resolvePoll = resolve; }),
        acknowledgeResponse: () => new Promise(resolve => { resolveAcknowledgement = resolve; }),
        tabs: [{id: 3, incognito: false, url: "https://wallet.example/dapp"}],
    });
    await settle();
    const pending = harness.dispatch(responseRequest());
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["pollResponse"]);
    assert.deepEqual(harness.runtimeDeliveries.at(-1).replies, []);

    resolvePoll(delivery());
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), [
        "pollResponse", "acknowledgeResponse",
    ]);
    assert.deepEqual(harness.runtimeDeliveries.at(-1).replies, []);
    assert.equal(harness.tabQueries(), 0);

    resolveAcknowledgement({id: 7, acknowledged: true});
    assert.equal((await pending).kind, "result");
    assert.equal(harness.runtimeDeliveries.at(-1).replies.length, 1);
    assert.equal(harness.tabMessages.length, 0);
});

test("response polling forwards nonterminal statuses without acknowledgement", async () => {
    for (const status of ["pending", "missing", "unavailable"]) {
        const response = {id: 7, [status]: true};
        const harness = makeHarness({pollNative: () => response});
        assert.deepEqual(clone(await harness.dispatch(responseRequest())), response);
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["pollResponse"]);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("site broadcast receipts are delivered while acknowledgement is pending and cleanup retries the same handle", async () => {
    const ethereum = {id: 7, provider: "ethereum", name: "signTransaction", approvalCommitted: true};
    const receipts = [
        nativeResult({...ethereum, result: "0x" + "ab".repeat(32)}),
        nativeError({...ethereum, error: {code: -32000, message: "invalid sender"}}),
        nativeError({...ethereum, approvalCommitted: false, error: {code: -32603, message: "Transaction submission status is unknown."}}),
        nativeResult({id: 8, name: "signAndSendTransaction", provider: "solana", approvalCommitted: true, result: "2".repeat(88)}),
    ];
    for (const terminal of receipts) {
        const state = snapshot();
        let finish, attempts = 0;
        const harness = makeHarness({
            pollNative: () => ({id: terminal.id, state, response: terminal}),
            acknowledgeResponse: () => ++attempts === 1 ? new Promise(resolve => { finish = resolve; }) : undefined,
        });
        const response = await harness.dispatch({...responseRequest(), id: terminal.id});
        assert.deepEqual(clone(response.state), terminal.approvalCommitted ? state : null);
        assert.deepEqual(clone(response.result ?? response.error), terminal.result ?? terminal.error);
        assert.equal(attempts, 1);
        finish(nativeAdmissionRejection(terminal.id));
        await settle();
        assert.equal(await harness.runTimer(30_000), true);
        const messages = harness.nativeMessages.map(value => value.message);
        assert.deepEqual(messages.map(message => message.subject), ["pollResponse", "acknowledgeResponse", "acknowledgeResponse"]);
        assert.deepEqual(messages[2], messages[1]);
        assert.equal(await harness.runTimer(30_000), false);
        assert.equal(harness.runtimeDeliveries.at(-1).replies.length, 1);
    }
});

test("authority-changing completions still require acknowledgement", async () => {
    const transfer = {id: 7, provider: "ethereum", name: "signTransaction", approvalCommitted: true};
    const accepted = nativeResult({...transfer, result: "0x" + "ab".repeat(32)});
    for (const terminal of [delivery().response, {...accepted, approvalCommitted: false}, nativeError({...transfer,
        authorizationFailure: true, error: {code: 4100, message: "Changed"}})]) {
        const site = makeHarness({pollNative: () => ({id: 7, state: snapshot(), response: terminal}), acknowledgeResponse: () => undefined});
        assert.equal(await site.dispatch(responseRequest()), undefined);
    }
});

test("only the requesting site receives a journal receipt without configuration or acknowledgement", async () => {
    const hash = "0x" + "ab".repeat(32);
    const transfer = {id: 7, provider: "ethereum", name: "signTransaction", approvalCommitted: true};
    const accepted = nativeResult({...transfer, result: hash});
    const rejected = nativeError({...transfer, error: {code: -32000, message: "invalid sender"}});
    const unknown = nativeError({...transfer, approvalCommitted: false, error: {code: -32603, message: "Transaction submission status is unknown."}});
    for (const receipt of [accepted, rejected, unknown]) {
        const envelope = {id: receipt.id, journalReceipt: receipt};
        const harness = makeHarness({pollNative: () => envelope, native: () => envelope});
        const response = await harness.dispatch(responseRequest());
        assert.equal(response.state, null);
        assert.equal(response.kind, receipt.kind);
        assert.deepEqual(clone(response.error ?? response.result), receipt.error ?? receipt.result);
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["pollResponse"]);
        assert.equal(harness.tabQueries(), 0);
        assert.equal(await harness.dispatch({...completionRequest(), id: receipt.id}, popupSender()), undefined);
        assert.equal(harness.tabQueries(), 0);
    }
    const invalidReceipts = [
        {...accepted, id: 8}, {...accepted, approvalCommitted: false}, {...accepted, provider: "solana"},
        {...accepted, name: "personalSign"}, {...accepted, result: []}, {...accepted, result: hash.slice(0, -1)},
        {...unknown, authorizationFailure: true}, {...unknown, error: {...unknown.error, data: {transactionHash: hash}}},
        {...unknown, error: {code: 4001, message: "Canceled"}},
    ];
    for (const invalid of [accepted, {id: 8, journalReceipt: {...accepted, id: 8}},
        {id: 7, journalReceipt: accepted, state: snapshot()}, {id: 7, journalReceipt: accepted, pending: true},
        ...invalidReceipts.map(journalReceipt => ({id: 7, journalReceipt}))]) {
        const harness = makeHarness({pollNative: () => invalid});
        assert.equal(await harness.dispatch(responseRequest()), undefined);
        assert.deepEqual(harness.nativeMessages.map(({message}) => message.subject), ["pollResponse"]);
    }
});

test("each native delivery stage times out without advancing or publishing a late response", async () => {
    for (const stage of ["poll", "acknowledgement"]) {
        let resolveHungStage;
        const hung = () => new Promise(resolve => { resolveHungStage = resolve; });
        const harness = makeHarness({
            pollNative: () => stage === "poll" ? hung() : delivery(),
            acknowledgeResponse: () => stage === "acknowledgement" ? hung() : {id: 7, acknowledged: true},
        });
        await settle();
        const pending = harness.dispatch(responseRequest());
        await settle();
        const expected = stage === "poll" ? ["pollResponse"] : ["pollResponse", "acknowledgeResponse"];
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), expected);
        assert.equal(await harness.runTimer(5000), true);
        assert.equal(await pending, undefined);

        resolveHungStage(stage === "poll" ? delivery() : {id: 7, acknowledged: true});
        await settle();
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), expected);
        assert.deepEqual(harness.runtimeDeliveries.at(-1).replies, [undefined]);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("a lost poll reply can be retried without acknowledging its late delivery", async () => {
    let resolveLostPoll;
    let polls = 0;
    const retained = delivery();
    const harness = makeHarness({pollNative: () => ++polls === 1
        ? new Promise(resolve => { resolveLostPoll = resolve; }) : retained});
    await settle();
    const first = harness.dispatch(responseRequest());
    await settle();
    assert.equal(await harness.runTimer(5000), true);
    assert.equal(await first, undefined);
    const replay = await harness.dispatch(responseRequest());
    assert.deepEqual(clone(replay.state), retained.state);
    assert.deepEqual(clone(replay.result), retained.response.result);
    resolveLostPoll(retained);
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), [
        "pollResponse", "pollResponse", "acknowledgeResponse",
    ]);
    assert.equal(harness.tabQueries(), 0);
});

test("acknowledged delivery does not wait for a tab query timeout", async () => {
    const queue = notificationFixture();
    const harness = makeHarness({...queue,
        pollNative: () => { queue.enqueue(firstChange); return delivery(); },
        queryTabs: () => new Promise(() => {}),
    });
    await settle();
    const result = await harness.dispatch(responseRequest());
    assert.equal(result.kind, "result");
    await settle();
    assert.equal(await harness.runTimer(1000), true);
    assert.equal(queue.pending.size, 1);
});

test("a lost combined reply can replay its acknowledged completion after worker restart", async () => {
    const retained = delivery();
    let acknowledgements = 0;
    const options = {
        pollNative: () => retained,
        acknowledgeResponse: () => { acknowledgements += 1; return {id: 7, acknowledged: true}; },
    };
    const original = makeHarness(options);
    await original.dispatch(responseRequest());
    const restarted = makeHarness(options);
    const replay = await restarted.dispatch(responseRequest());
    assert.equal(replay.kind, "result");
    assert.deepEqual(clone(replay.state), retained.state);
    assert.deepEqual(clone(replay.result), retained.response.result);
    assert.equal(acknowledgements, 2);
    assert.deepEqual(restarted.nativeMessages.map(value => value.message.subject), [
        "pollResponse", "acknowledgeResponse",
    ]);
    assert.deepEqual(original.storageWrites, []);
    assert.deepEqual(restarted.storageWrites, []);
});

test("delivery accepts only exact correlated acknowledgement or missing replies", async () => {
    for (const [acknowledgement, accepted] of [
        [{id: 7, acknowledged: true}, true], [{id: 7, missing: true}, true],
        [{id: 8, acknowledged: true}, false], [{id: 7, acknowledged: false}, false],
        [{id: 7, acknowledged: true, missing: true}, false], [undefined, false],
    ]) {
        const harness = makeHarness({
            pollNative: () => delivery(),
            acknowledgeResponse: () => acknowledgement,
        });
        const response = await harness.dispatch(responseRequest());
        assert.equal(response?.kind, accepted ? "result" : undefined);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("malformed or cross-correlated poll replies are never acknowledged", async () => {
    for (const response of [delivery(8), {...delivery(), state: {...snapshot(), context: "wrong"}},
        {...delivery(), response: {...delivery().response, id: 8}},
        {...delivery(), response: {...delivery().response, mutation: null}},
        {...delivery(), pending: true}, {id: 7, ready: true}, {id: 8, pending: true},
        {id: 7, pending: true, missing: true},
        nativeResult({id: 7, name: "requestAccounts", provider: "ethereum", result: []}),
        nativeError({id: 7, name: "requestAccounts", provider: "ethereum", error: {code: 4001, message: "Canceled"}})]) {
        const harness = makeHarness({pollNative: () => response});
        assert.equal(await harness.dispatch(responseRequest()), undefined);
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["pollResponse"]);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("disconnect relays the exact idempotent native CAS and invalidates only on success", async () => {
    const state = snapshot({revisions: {ethereum: 2, solana: 0}});
    const harness = makeHarness({native: message => ({id: message.id, state, revoked: true})});
    const response = await harness.dispatch({subject: "disconnect", id: 7, provider: "ethereum", attempt,
        authority: request().authority, workflowVersion: 5});
    assert.equal(response.kind, "result");
    assert.equal(harness.nativeMessages.at(-1).message.attempt, attempt);
    assert.deepEqual(harness.nativeMessages.at(-1).message.authority, request().authority);
    assert.deepEqual(clone(response.state), state);
    assert.deepEqual(harness.storageWrites, []);
});

test("stale native disconnect returns current state without inventing authority", async () => {
    const state = snapshot({revisions: {ethereum: 2, solana: 0}});
    const harness = makeHarness({native: message => ({id: message.id, state, stale: true})});
    const response = await harness.dispatch({subject: "disconnect", id: 7, provider: "ethereum", attempt,
        authority: request().authority, workflowVersion: 5});
    assert.equal(response.error.code, 4100);
    assert.deepEqual(clone(response.state), state);
    assert.equal(harness.nativeMessages.length, 1);
});

test("only canonical, bounded popup completion batches reach native without revision or deadline authority", async () => {
    const harness = makeHarness({native: completionReply});
    const command = completionRequest();
    const [item] = command.items;
    const items = Array.from({length: 17}, (_, index) =>
        ({...item, requestToken: "123e4567-e89b-42d3-a456-" + String(index).padStart(12, "0")}));
    for (const changed of [
        {items: []}, {items}, {items: [item, {...item, id: 8}]}, {items: [{...item, requestToken: "invalid"}]},
        {items: [item, {...items[1], configurationKey: "https://other.example/path"}]},
        {items: [{...item, configurationKey: "file:///tmp/a.html#fragment"}]},
        {items: [{...item, approvalWindow: {deadline: admissionDeadline, remaining: 10}}]},
        {revisions: {ethereum: 0, solana: 0}}, {workflowVersion: 3}, {__bwContext: {source: "popup", privateBrowsing: true}},
    ]) {
        assert.equal(await harness.dispatch({...command, ...changed}, popupSender()), undefined);
    }
    assert.equal(await harness.dispatch(command, popupSender({incognito: true})), undefined);
    assert.equal(await harness.dispatch({subject: "approveRequestWithCurrentRevisions"}, popupSender()), undefined);
    assert.deepEqual(harness.nativeMessages, []);
    const maximum = completionRequest(items.slice(0, 16));
    assert.deepEqual(clone(await harness.dispatch(maximum, popupSender())), completionReply(maximum));
    assert.deepEqual(harness.nativeMessages.map(({message}) => message), [maximum]);
});

test("recovery uses one status and one maintenance call regardless of active queue length", async () => {
    const harness = makeHarness({tabs: [], recoveryNative: message => recoveryReply(message.id, {active: true})});
    await settle();
    await harness.fireAlarm();
    assert.equal(harness.recoveryMessages.length, 2);
    assert.deepEqual(harness.maintenanceMessages.map(value => value.message.subject), ["maintainProfile", "maintainProfile"]);
    assert.deepEqual(harness.nativeMessages, []);
    assert.equal(harness.tabQueries(), 0);
    assert.equal(harness.badgeTexts.at(-1), "•");
    assert.deepEqual(harness.popupCalls, []);
});

test("recovery groups ready hints by site and acknowledges only manual switches", async () => {
    const harness = makeHarness({
        tabs: [{id: 3, incognito: false, url: "https://wallet.example/dapp"},
            {id: 4, incognito: false, url: "https://other.example"},
            {id: 5, incognito: true, url: "https://wallet.example/dapp"}],
        recoveryNative: message => message.subject === "getRecoveryRequests"
            ? recoveryReply(message.id, {active: true})
            : recoveryReply(message.id, {manual: [manualCompletion], completedOrigins: [manualCompletion.configurationKey]}),
    });
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["acknowledgeResponse"]);
    assert.equal(harness.nativeMessages[0].message.id, manualCompletion.id);
    assert.equal(harness.tabQueries(), 1);
    assert.deepEqual(harness.tabMessages, [{id: 3, message: {subject: "responsesReady",
        configurationKey: manualCompletion.configurationKey, workflowVersion: 5}}]);
    assert.equal(harness.badgeTexts.at(-1), "");
});

const firstChange = {configurationKey: manualCompletion.configurationKey, token: "123e4567-e89b-42d3-a456-426614174011"};
const secondChange = {configurationKey: "https://other.example", token: "123e4567-e89b-42d3-a456-426614174012"};

test("invalid completed and manual sites cannot block valid notifications, wakeups or badge updates", async () => {
    const invalid = "https://unrelated.example:443";
    const queue = notificationFixture([firstChange]);
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey},
            {id: 2, incognito: false, url: secondChange.configurationKey},
            {id: 3, incognito: false, url: "https://unrelated.example"}],
        recoveryNative: message => ({...queue.recoveryNative(message), active: true,
            completedOrigins: [invalid, secondChange.configurationKey],
            manual: [{...manualCompletion, id: 32, configurationKey: invalid, requestToken: secondChange.token}, manualCompletion],
        }),
    });
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "•");
    assert.deepEqual(queue.acknowledged, [firstChange.token]);
    const manual = harness.nativeMessages.filter(item => item.message.subject === "acknowledgeResponse");
    assert.deepEqual(manual.map(item => item.message.id), [manualCompletion.id]);
    assert.deepEqual(harness.tabMessages.map(({id, message}) => [id, message.subject]).sort(),
        [[1, "configurationInvalidated"], [2, "responsesReady"]]);
});

test("a file change refreshes only normal file tabs and waits for every confirmation", async () => {
    for (const confirmed of [true, false]) {
        const queue = notificationFixture([{...firstChange, configurationKey: "local-files"}]);
        const harness = makeHarness({...queue, tabs: [
            {id: 1, incognito: false, url: "file:///tmp/a.html?query#part"},
            {id: 2, incognito: false, url: "file:///tmp/b.html"},
            {id: 3, incognito: true, url: "file:///tmp/a.html"},
            {id: 4, incognito: false, url: "https://wallet.example"},
        ], sendTabMessage: id => id === 1 || confirmed});
        await settle();
        assert.deepEqual(harness.tabMessages.map(({message}) => message.configurationKey),
            ["file:///tmp/a.html", "file:///tmp/b.html"]);
        assert.deepEqual(queue.acknowledged, confirmed ? [firstChange.token] : []);
    }
});

test("expiry uses the site and private document of the sending tab", async () => {
    const harness = makeHarness({pollNative: message => ({id: message.id, pending: true})});
    const command = responseRequest("expireResponse");
    await harness.dispatch(command);
    const poll = harness.nativeMessages.find(({message}) => message.subject === "pollResponse").message;
    assert.equal(poll.maintenance, "expire");
    assert.equal(poll.requestToken, command.requestToken);
    assert.equal(poll.configurationKey, "https://wallet.example");
    assert.equal(poll.__bwContext.document.documentSession, documentSession);
});

test("a busy expiry can still deliver a receipt through reserved completion capacity", async () => {
    const receipt = nativeResult({id: 7, provider: "ethereum", name: "signTransaction",
        result: "0x" + "ab".repeat(32), approvalCommitted: true});
    const harness = makeHarness({pollNative: message => message.maintenance === "none"
        ? {id: message.id, journalReceipt: receipt} : nativeAdmissionRejection(message.id)});
    const response = await harness.dispatch(responseRequest("expireResponse"));
    assert.deepEqual(clone(response), {...receipt, state: null});
    const polls = harness.pollMessages.map(({message}) => message);
    assert.equal(polls[0].maintenance, "expire");
    assert.deepEqual(polls, [polls[0], {...polls[0], maintenance: "none"}]);
});

test("a passive pending reply leaves expiry due and a busy acknowledgement does not repeat delivery", async () => {
    const harness = makeHarness({
        pollNative: message => {
            if (message.maintenance === "none") { return {id: message.id, pending: true}; }
            return harness.pollMessages.length === 1 ? nativeAdmissionRejection(message.id) : delivery();
        },
        acknowledgeResponse: message => nativeAdmissionRejection(message.id),
    });
    const command = responseRequest("expireResponse");
    assert.deepEqual(clone(await harness.dispatch(command)), {id: command.id, pending: true});
    assert.deepEqual(clone(await harness.dispatch(command)), nativeAdmissionRejection(command.id));
    assert.deepEqual(harness.pollMessages.map(({message}) => message.maintenance), ["expire", "none", "expire"]);
    assert.equal(harness.nativeMessages.filter(({message}) => message.subject === "acknowledgeResponse").length, 1);
});

test("expiry falls back at most once and only for a busy poll", async () => {
    for (const reason of ["busy", "request_too_complex", "request_too_large"]) {
        const harness = makeHarness({pollNative: message => nativeAdmissionRejection(message.id, reason)});
        const command = responseRequest("expireResponse");
        assert.deepEqual(clone(await harness.dispatch(command)), nativeAdmissionRejection(command.id, reason));
        assert.deepEqual(harness.pollMessages.map(({message}) => message.maintenance),
            reason === "busy" ? ["expire", "none"] : ["expire"]);
    }
});

test("a lost release reply gets one retry with the same handle", async () => {
    const harness = makeHarness({native: () => undefined});
    await harness.dispatch(responseRequest("releaseResponse"));
    const attempts = harness.nativeMessages.filter(({message}) => message.subject === "releaseResponse");
    assert.equal(attempts.length, 2);
    assert.deepEqual(attempts[0].message, attempts[1].message);
});

test("a Mac update cleans old connections without writing a popup recovery flag", async () => {
    const storage = new Map([["wallet.example", [{provider: "solana", publicKey: "11111111111111111111111111111111"}]]]);
    const harness = makeHarness({configuredPopup: false, storage});
    await harness.install({reason: "update"});
    assert.deepEqual(harness.storageWrites, []);
    assert.equal(storage.size, 0);
});

test("every matching tab must confirm a refresh before the change is acknowledged", async () => {
    for (const reply of [undefined, false, {refreshed: true}]) {
        const queue = notificationFixture([firstChange]);
        const harness = makeHarness({...queue,
            tabs: [1, 2].map(id => ({id, incognito: false, url: firstChange.configurationKey})),
            sendTabMessage: id => id === 1 || queue.attempts.length > 1 ? true : reply,
        });
        await settle();
        assert.deepEqual(queue.acknowledged, []);
        await harness.fireAlarm();
        assert.deepEqual(queue.acknowledged, [firstChange.token]);
    }
});

test("large revocations bound native reads and keep making progress around a slow read", async () => {
    const sites = Array.from({length: 17}, (_, index) => "https://site-" + index + ".example");
    const queue = notificationFixture(sites.map(configurationKey => ({configurationKey})));
    const slow = deferred();
    let active = 0, peak = 0;
    const harness = makeHarness({...queue,
        tabs: sites.map((url, index) => ({id: index + 1, incognito: false, url})),
        native: async message => {
            if (message.subject !== "getLatestConfiguration") { return queue.native(message); }
            peak = Math.max(peak, ++active);
            if (message.configurationKey === sites[0]) { await slow.promise; }
            await Promise.resolve();
            active--;
            return {id: message.id, state: snapshot()};
        },
        sendTabMessage: async (id, {configurationKey}) => {
            const reply = await harness.dispatch(configurationRequest(), contentSender({id, url: configurationKey}));
            return reply.kind === "configuration";
        },
    });
    await settle();
    assert.equal(harness.tabMessages.length, 17);
    const reads = harness.nativeMessages.filter(({message}) => message.subject === "getLatestConfiguration");
    assert.deepEqual(reads.map(({message}) => message.configurationKey), sites);
    assert.equal(active, 1);
    assert.ok(peak > 1 && peak < 4);
    slow.resolve();
    await settle();
    assert.equal(queue.pending.size, 0);
});

test("a worker restart cannot spend the last attempt on a site behind three unresponsive tabs", async () => {
    const changes = [firstChange, secondChange];
    const queue = notificationFixture(changes);
    const delivered = [];
    for (let wake = 1; wake <= 3; wake++) {
        const harness = makeHarness({...queue,
            tabs: [1, 2, 3, 4].map(id => ({id, incognito: false,
                url: id === 4 ? secondChange.configurationKey : firstChange.configurationKey})),
            sendTabMessage: id => {
                if (id !== 4) { return new Promise(() => {}); }
                delivered.push(wake);
                return true;
            },
        });
        await settle();
        assert.equal(harness.tabMessages.length, 4);
        if (wake === 3) {
            assert.equal(await harness.runTimer(1000), true);
            assert.equal(await harness.runTimer(1000), false);
        }
    }
    assert.deepEqual(delivered, [1, 2, 3]);
    assert.deepEqual(queue.acknowledged, [secondChange.token]);
});

for (const outcome of ["success", "failure"]) {
    test(`a site read keeps its slot after the caller times out until native ${outcome}`, async () => {
        let now = 0;
        const reads = [];
        const harness = makeHarness({monotonicNow: () => now, native: async message => {
            if (message.__bwContext.source === "site") {
                const gate = deferred();
                reads.push(gate);
                await gate.promise;
            }
            return {id: message.id, state: snapshot()};
        }});
        await settle();
        const read = id => harness.dispatch(configurationRequest(), contentSender({id}));
        const first = read(1);
        now = 1000;
        const second = read(2);
        const third = read(3);
        now = 4500;
        const fourth = read(4);
        now = 5000;
        assert.equal(await harness.runTimer(5000), true);
        assert.equal((await first).kind, "configurationError");
        assert.equal(reads.length, 3);
        assert.equal((await harness.dispatch(popupConfigurationRequest(), popupSender())).kind, "configuration");

        now = 5200;
        if (outcome === "failure") { reads[0].reject(new Error("Late failure")); }
        else { reads[0].resolve(); }
        await settle();
        assert.equal(reads.length, 4);
        assert.equal(harness.timerDelays.at(-1), 4300);
        for (const gate of reads.slice(1)) { gate.resolve(); }
        const results = await Promise.all([second, third, fourth]);
        assert.ok(results.every(reply => reply.kind === "configuration"));
        assert.equal(harness.runtimeDeliveries[0].replies.length, 1);
        assert.equal(harness.read("activeSiteReads"), 0);
    });
}

test("a queued configuration read expires without dispatching later or blocking interactive reads", async () => {
    const slow = deferred();
    let now = 0;
    const harness = makeHarness({monotonicNow: () => now, native: async message => {
        if (message.__bwContext.source === "site") { await slow.promise; }
        return {id: message.id, state: snapshot()};
    }});
    const active = [1, 2, 3].map(id => harness.dispatch(configurationRequest(), contentSender({id})));
    const queued = harness.dispatch(configurationRequest(), contentSender({id: 4}));
    assert.equal(harness.nativeMessages.length, 3);
    assert.equal((await harness.dispatch(popupConfigurationRequest(), popupSender())).kind, "configuration");
    now = 5000;
    for (let i = 0; i < 4; i++) { assert.equal(await harness.runTimer(5000), true); }
    assert.equal((await queued).kind, "configurationError");
    slow.resolve();
    await Promise.all(active);
    assert.equal(harness.nativeMessages.length, 4);
    assert.equal((await harness.dispatch(configurationRequest())).kind, "configuration");
    assert.equal(harness.nativeMessages.length, 5);
});

test("lost native replies cannot stall the worker queue or free the same slot twice", async () => {
    let now = 0;
    const lost = deferred();
    const harness = makeHarness({monotonicNow: () => now, native: async message => {
        if (message.__bwContext.document.tabId <= 3) { await lost.promise; }
        return {id: message.id, state: snapshot()};
    }});
    await settle();
    const read = id => harness.dispatch(configurationRequest(), contentSender({id}));
    const active = [1, 2, 3].map(read);
    now = 5000;
    for (const request of active) {
        assert.equal(await harness.runTimer(5000), true);
        assert.equal((await request).kind, "configurationError");
    }
    now = 6000;
    const retry = read(4);
    assert.equal(harness.nativeMessages.length, 3);
    now = 10000;
    for (let i = 0; i < 3; i++) { assert.equal(await harness.runTimer(10000), true); }
    assert.equal((await retry).kind, "configuration");
    assert.equal(harness.nativeMessages.length, 4);
    lost.resolve();
    await settle();
    assert.equal(harness.read("activeSiteReads"), 0);
    assert.ok(harness.runtimeDeliveries.every(delivery => delivery.replies.length === 1));
});

test("queued reads have the remaining transport time even after the notification deadline", async () => {
    let now = 0;
    const pending = [];
    const harness = makeHarness({monotonicNow: () => now, native: message => {
        const gate = deferred();
        pending.push(() => gate.resolve({id: message.id, state: snapshot()}));
        return gate.promise;
    }});
    await settle();
    const requests = Array.from({length: 10}, (_, i) =>
        harness.dispatch(configurationRequest(), contentSender({id: i + 1})));
    for (let wave = 0; wave < 4; wave++) {
        assert.equal(pending.length, wave === 3 ? 1 : 3);
        assert.equal(harness.timerDelays.at(-1), 5000 - now);
        now += 1100;
        for (const finish of pending.splice(0)) { finish(); }
        await settle();
    }
    assert.ok((await Promise.all(requests)).every(reply => reply.kind === "configuration"));
    assert.equal(await harness.runTimer(5000), false);
});

test("worker startup and its due alarm share one attempt even if the alarm arrives after startup completes", async () => {
    for (const delayed of [false, true]) {
        const queue = notificationFixture([firstChange]);
        queue.native({id: 1, subject: "takeConfigurationNotifications", includeRetries: false, cycleToken: "a".repeat(32)});
        const alarms = new Map([[recoveryAlarmName, {
            name: recoveryAlarmName, periodInMinutes: 1, scheduledTime: Date.now(),
        }]]);
        let offline = true;
        const harness = makeHarness({...queue, alarms,
            tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
            sendTabMessage: async () => {
                if (offline) { throw new Error("Tab loading"); }
                return true;
            },
        });
        if (delayed) { await settle(); }
        await harness.fireAlarm();
        assert.equal(harness.tabMessages.length, 1);
        assert.equal(queue.pending.get(firstChange.configurationKey).attemptedCycles.size, 2);
        offline = false;
        await harness.fireAlarm();
        assert.equal(harness.tabMessages.length, 2);
        assert.deepEqual(queue.acknowledged, [firstChange.token]);
    }
});

test("overlapping alarms discover new changes without retrying the change still in flight", async () => {
    const queue = notificationFixture();
    const first = deferred();
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey},
            {id: 2, incognito: false, url: secondChange.configurationKey}],
        sendTabMessage: id => id === 1 ? first.promise : true,
    });
    await settle();
    queue.enqueue(firstChange);
    const active = harness.fireAlarm();
    await settle();
    assert.deepEqual(queue.attempts, [firstChange.token]);
    queue.enqueue(secondChange);
    const joined = harness.fireAlarm();
    first.reject(new Error("No receiver"));
    await Promise.all([active, joined]);
    assert.deepEqual(queue.attempts, [firstChange.token, secondChange.token]);
    assert.deepEqual(queue.acknowledged, [secondChange.token]);
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2]);
});

test("an alarm joining a new-change refresh waits for retries and skips the failed new change", async () => {
    const queue = notificationFixture([firstChange]);
    const fresh = deferred();
    const retry = deferred();
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey},
            {id: 2, incognito: false, url: secondChange.configurationKey}],
        sendTabMessage: async id => {
            if (id === 2) { return fresh.promise; }
            if (queue.attempts.length === 1) { throw new Error("First send failed"); }
            return retry.promise;
        },
    });
    await settle();
    queue.enqueue(secondChange);
    await harness.dispatch({subject: "updatePendingRequestBadge", workflowVersion: 5}, popupSender());
    await settle();
    assert.deepEqual(queue.attempts, [firstChange.token, secondChange.token]);
    let done = false;
    const alarm = harness.fireAlarm().then(() => { done = true; });
    fresh.reject(new Error("Second site offline"));
    await settle();
    await settle();
    assert.equal(done, false);
    assert.deepEqual(queue.attempts, [firstChange.token, secondChange.token, firstChange.token]);
    retry.resolve(true);
    await alarm;
    assert.deepEqual(queue.acknowledged, [firstChange.token]);
    assert.deepEqual([...queue.pending.keys()], [secondChange.configurationKey]);
    const takes = harness.nativeMessages.map(entry => entry.message).filter(m => m.subject === "takeConfigurationNotifications");
    assert.deepEqual(takes.map(m => m.includeRetries), [true, false, true]);
    assert.notEqual(takes[0].cycleToken, takes[1].cycleToken);
    assert.equal(takes[1].cycleToken, takes[2].cycleToken);
});

test("a later alarm can retry a startup failure while follow-up refreshes are still running", async () => {
    const queue = notificationFixture([firstChange]);
    const refreshing = deferred();
    let discoveries = 0;
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
        recoveryNative: async message => {
            if (++discoveries === 2) { await refreshing.promise; }
            return queue.recoveryNative(message);
        },
        sendTabMessage: async () => {
            if (discoveries === 1) { throw new Error("No receiver yet"); }
            return true;
        },
    });
    const pending = harness.read("recoverRequests()");
    await settle();
    assert.equal(discoveries, 2);
    assert.deepEqual(queue.attempts, [firstChange.token]);
    const alarm = harness.fireAlarm();
    refreshing.resolve();
    await Promise.all([pending, alarm]);
    assert.deepEqual(queue.attempts, [firstChange.token, firstChange.token]);
    assert.deepEqual(queue.acknowledged, [firstChange.token]);
});

test("a full outbox drains in bounded pages with one tab query per wake and wire-sized acknowledgements", async () => {
    const queue = notificationFixture();
    const sites = Array.from({length: 512}, (_, index) => "https://site-" + index + ".example");
    const tokens = sites.map(configurationKey => queue.enqueue({configurationKey}));
    let offline = true;
    const harness = makeHarness({...queue,
        tabs: sites.map((url, index) => ({id: index + 1, incognito: false, url})),
        sendTabMessage: async () => {
            if (offline) { throw new Error("No receiver"); }
            return true;
        },
    });
    await settle();
    assert.deepEqual(queue.attempts, tokens);
    assert.equal(harness.tabQueries(), 1);
    assert.equal(harness.tabMessages.length, sites.length);
    assert.equal(harness.nativeMessages.length, 32);
    offline = false;
    await harness.fireAlarm();
    assert.equal(harness.tabQueries(), 2);
    assert.equal(harness.tabMessages.length, sites.length * 2);
    assert.deepEqual(queue.attempts, [...tokens, ...tokens]);
    assert.deepEqual(queue.acknowledged, tokens);
    assert.equal(queue.pending.size, 0);
    const messages = harness.nativeMessages.map(entry => entry.message);
    assert.equal(messages.length, 96);
    for (const offset of [0, 32]) {
        const page = messages.slice(offset, offset + 32);
        assert.equal(new Set(page.map(message => message.cycleToken)).size, 1);
        assert.match(page[0].cycleToken, /^[0-9a-f]{32}$/);
    }
    assert.ok(messages.slice(64).every(message => message.subject === "acknowledgeConfigurationNotifications" &&
        message.tokens.length === 16));
});

test("noncanonical sites cannot redirect notifications or hide healthy sites in this or the next batch", async () => {
    const queue = notificationFixture([firstChange]);
    for (let index = 0; index < 14; index++) { queue.enqueue({configurationKey: "https://site-" + index + ".example"}); }
    const invalid = queue.enqueue({configurationKey: "https://other.example:443"});
    const last = queue.enqueue({configurationKey: "https://last.example"});
    const harness = makeHarness({...queue, tabs: [
        {id: 1, incognito: false, url: firstChange.configurationKey},
        {id: 2, incognito: false, url: "https://other.example"},
        {id: 3, incognito: false, url: "https://last.example"},
    ]});
    await settle();
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 3]);
    assert.equal(harness.tabQueries(), 1);
    assert.equal(queue.acknowledged.length, 16);
    assert.equal(queue.acknowledged[0], firstChange.token);
    assert.equal(queue.acknowledged.at(-1), last);
    assert.equal(queue.acknowledged.includes(invalid), false);
    assert.deepEqual([...queue.pending.keys()], ["https://other.example:443"]);
});

test("only the failed site retries and a different site can acknowledge its configuration independently", async () => {
    const queue = notificationFixture([firstChange, secondChange]);
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey},
            {id: 2, incognito: false, url: firstChange.configurationKey},
            {id: 3, incognito: false, url: secondChange.configurationKey}],
        sendTabMessage: async id => {
            if (id === 2 && queue.pending.size === 2) { throw new Error("Message channel unavailable"); }
            return true;
        },
    });
    await settle();
    assert.deepEqual([...queue.pending.keys()], [firstChange.configurationKey]);
    assert.deepEqual(harness.nativeMessages.at(-1).message.tokens, [secondChange.token]);
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2, 3]);
    await harness.fireAlarm();
    assert.equal(queue.pending.size, 0);
    assert.deepEqual(harness.nativeMessages.at(-1).message.tokens, [firstChange.token]);
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2, 3, 1, 2]);
    assert.equal(harness.tabQueries(), 2);
    assert.ok(harness.nativeMessages.every(({message}) => message.__bwContext.source === "worker"));
});

test("retry rechecks tab privacy and origin after a synchronous send failure", async () => {
    const site = {id: 1, incognito: false, url: firstChange.configurationKey};
    const other = {...site, id: 2};
    const queue = notificationFixture([firstChange]);
    const harness = makeHarness({...queue, tabs: [site, other],
        sendTabMessage: () => { throw new Error("Tab unavailable"); },
    });
    await settle();
    assert.equal(queue.pending.size, 1);
    site.incognito = true;
    other.url = "https://other.example";
    await harness.fireAlarm();
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2]);
    assert.equal(queue.pending.size, 0);
});

test("a failed tab has one attempt and two retries across cold starts even when response acknowledgement is busy", async () => {
    const queue = notificationFixture([firstChange]);
    const acknowledgementPasses = [];
    let done = false;
    const sends = [];
    for (let pass = 1; pass <= 5; pass++) {
        const harness = makeHarness({...queue,
            tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
            recoveryNative: message => ({...queue.recoveryNative(message), manual: done ? [] : [manualCompletion]}),
            sendTabMessage: async () => {
                sends.push(pass);
                throw new Error("No receiver");
            },
            acknowledgeResponse: message => {
                acknowledgementPasses.push(pass);
                if (pass <= 3) { return nativeAdmissionRejection(message.id); }
                done = true;
                return {id: message.id, acknowledged: true};
            },
        });
        await settle();
        assert.deepEqual(harness.storageWrites, []);
    }
    assert.deepEqual(sends, [1, 2, 3]);
    assert.deepEqual(acknowledgementPasses, [1, 2, 3, 4]);
});

test("a badge refresh sends new changes without spending another site's retries", async () => {
    const queue = notificationFixture([firstChange]);
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey},
            {id: 2, incognito: false, url: secondChange.configurationKey}],
        sendTabMessage: async id => {
            if (id === 1) { throw new Error("Unavailable"); }
            return true;
        },
    });
    await settle();
    queue.enqueue(secondChange);
    await harness.dispatch({subject: "updatePendingRequestBadge", workflowVersion: 5}, popupSender());
    await settle();
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2]);
    assert.equal(queue.pending.get(firstChange.configurationKey).attemptedCycles.size, 1);
    await harness.fireAlarm();
    assert.deepEqual(harness.tabMessages.map(item => item.id), [1, 2, 1]);
});

test("uncollected replies can wake their document without extending the configuration retry budget", async () => {
    const queue = notificationFixture([firstChange]);
    const {configurationKey} = firstChange;
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: configurationKey}],
        recoveryNative: message => ({...queue.recoveryNative(message), completedOrigins: [configurationKey]}),
        sendTabMessage: async () => { throw new Error("No receiver"); },
    });
    await settle();
    await harness.fireAlarm();
    await harness.fireAlarm();
    await harness.fireAlarm();
    const messages = harness.tabMessages.map(entry => entry.message);
    assert.equal(messages.length, 4);
    for (const message of messages.slice(0, 3)) {
        assert.deepEqual(message, {subject: "configurationInvalidated", configurationKey, responsesReady: true, workflowVersion: 5});
    }
    assert.deepEqual(messages[3], {subject: "responsesReady", configurationKey, workflowVersion: 5});
    assert.deepEqual(queue.attempts, Array(3).fill(firstChange.token));
});

test("a new change for the same site survives a late acknowledgement", async () => {
    const queue = notificationFixture([firstChange]);
    let finish;
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
        sendTabMessage: () => finish ? true : new Promise(resolve => { finish = resolve; }),
    });
    await settle();
    queue.enqueue({...firstChange, token: secondChange.token});
    finish(true);
    await settle();
    assert.deepEqual(harness.nativeMessages.at(-1).message.tokens, [firstChange.token]);
    assert.equal(queue.pending.size, 1);
    await harness.fireAlarm();
    assert.deepEqual(harness.nativeMessages.at(-1).message.tokens, [secondChange.token]);
    assert.equal(queue.pending.size, 0);
});

test("an ambiguous configuration acknowledgement retries the token batch without resending", async () => {
    const queue = notificationFixture([firstChange]);
    let acks = 0;
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
        native: message => {
            const reply = queue.native(message);
            if (message.subject === "acknowledgeConfigurationNotifications" && ++acks === 1) { return undefined; }
            return reply;
        },
    });
    await settle();
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(acks, 2);
    assert.deepEqual(harness.nativeMessages[1].message, harness.nativeMessages[2].message);
    assert.equal(queue.pending.size, 0);
});

test("a stalled acknowledgement channel shares one timeout budget across batches", async () => {
    const queue = notificationFixture();
    const tokens = Array.from({length: 33}, (_, index) => queue.enqueue({configurationKey: "https://site-" + index + ".example"}));
    let stalled = true;
    const harness = makeHarness({...queue, native: message => {
        if (stalled && message.subject === "acknowledgeConfigurationNotifications") { return new Promise(() => {}); }
        return queue.native(message);
    }});
    await settle();
    assert.deepEqual(queue.attempts, tokens);
    const refresh = harness.read("recoverRequests()");
    assert.equal(await harness.runTimer(5000), true);
    assert.equal(await harness.runTimer(5000), true);
    assert.equal(await harness.runTimer(5000), false);
    await refresh;
    assert.equal(harness.recoveryMessages.length, 2);
    assert.equal(queue.pending.size, tokens.length);
    stalled = false;
    await harness.fireAlarm();
    assert.deepEqual(queue.acknowledged, tokens);
});

test("tab timeouts do not hold the document reply or the popup acknowledgement", async () => {
    const queue = notificationFixture([firstChange]);
    let finish;
    const harness = makeHarness({...queue,
        tabs: [{id: 1, incognito: false, url: firstChange.configurationKey}],
        native: message => message.subject === "applyCompletedResponses" ? completionReply(message) : queue.native(message),
        pollNative: () => delivery(),
        sendTabMessage: () => finish ? true : new Promise(resolve => { finish = resolve; }),
    });
    await settle();
    assert.equal((await harness.dispatch(responseRequest())).kind, "result");
    assert.deepEqual(clone(await harness.dispatch(completionRequest(), popupSender())), completionReply(completionRequest()));
    assert.equal(await harness.runTimer(1000), true);
    finish();
    await settle();
    assert.equal(queue.pending.size, 1);
    await harness.fireAlarm();
    assert.equal(queue.pending.size, 0);
    assert.deepEqual(harness.tabMessages.map(item => item.message.subject),
        ["configurationInvalidated", "responsesReady", "configurationInvalidated"]);
});

test("a tab query timeout leaves configuration changes queued independently of manual acknowledgements", async () => {
    const queue = notificationFixture([firstChange, secondChange]);
    let stalled = true;
    let done = false;
    const harness = makeHarness({...queue,
        queryTabs: () => stalled ? new Promise(() => {}) : [firstChange, secondChange].map(({configurationKey}, index) =>
            ({id: index + 1, incognito: false, url: configurationKey})),
        recoveryNative: message => ({...queue.recoveryNative(message), manual: done ? [] : [manualCompletion]}),
        acknowledgeResponse: message => { done = true; return {id: message.id, acknowledged: true}; },
    });
    await settle();
    assert.equal(done, true);
    assert.equal(await harness.runTimer(1000), true);
    assert.equal(queue.pending.size, 2);
    assert.deepEqual(harness.tabMessages, []);
    stalled = false;
    await harness.fireAlarm();
    assert.deepEqual(harness.tabMessages.map(({message}) => message.configurationKey), [firstChange.configurationKey, secondChange.configurationKey]);
    assert.equal(queue.pending.size, 0);
    assert.equal(harness.nativeMessages.filter(({message}) => message.subject === "acknowledgeResponse").length, 1);
});

test("invalid notification batches cannot wake tabs or acknowledge changes", async () => {
    for (const invalid of [id => ({id: id + 1, notifications: [firstChange]}), id => ({id, unavailable: true}),
        id => ({id, notifications: [firstChange, {...secondChange, token: firstChange.token}]}),
        id => ({id, notifications: [firstChange, {...firstChange, token: secondChange.token}]}),
        id => ({id, notifications: [{...firstChange, configurationKey: "https://wallet.example/path"}]}),
        id => ({id, notifications: [{...firstChange, extra: true}]}), id => nativeAdmissionRejection(id)]) {
        const harness = makeHarness({
            recoveryNative: message => recoveryReply(message.id, {hasNotifications: true}),
            native: message => invalid(message.id),
        });
        await settle();
        assert.deepEqual(harness.nativeMessages.map(({message}) => message.subject), ["takeConfigurationNotifications"]);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("one popup batch wakes each normal tab for applied sites once without waiting for tab discovery", async () => {
    const tabs = deferred();
    const site = "https://wallet.example";
    const file = "file:///tmp/a.html";
    const origins = [site, site, file, "https://missing.example", "https://pending.example", "https://unavailable.example"];
    const command = completionRequest(origins.map((configurationKey, index) =>
        ({id: 7, requestToken: "123e4567-e89b-42d3-a456-" + String(index).padStart(12, "0"), configurationKey})));
    const reply = completionReply(command, ["applied", "applied", "applied", "missing", "pending", "unavailable"]);
    const harness = makeHarness({native: () => reply, queryTabs: () => tabs.promise});
    assert.deepEqual(clone(await harness.dispatch(command, popupSender())), reply);
    assert.deepEqual(harness.nativeMessages.map(({message}) => message), [command]);
    assert.equal(harness.tabQueries(), 1);
    tabs.resolve([
        {id: 1, incognito: false, url: site + "/dapp"},
        {id: 2, incognito: true, url: site},
        {id: 3, incognito: false, url: "https://other.example"},
        {id: 4, url: site},
        {id: 5, incognito: false, url: file + "#fragment"},
        {id: 6, incognito: false, url: site + "/second"},
        ...origins.slice(3).map((url, index) => ({id: index + 7, incognito: false, url})),
    ]);
    await settle();
    assert.deepEqual(harness.tabMessages, [[1, site], [5, file], [6, site]].map(([id, configurationKey]) =>
        ({id, message: {subject: "responsesReady", configurationKey, workflowVersion: 5}})));
});

test("only a fully correlated popup batch reply can trigger a wakeup", async () => {
    const command = completionRequest([manualCompletion, {id: 9, requestToken: secondChange.token, configurationKey: secondChange.configurationKey}]);
    const {id} = command;
    const [first, second] = completionReply(command).results;
    for (const response of [undefined, {id, unavailable: true}, {id: id + 1, results: [first, second]},
        {id, results: [first]}, {id, results: [first, second, first]}, {id, results: [first, first]},
        {id, results: [second, first]}, {id, results: [first, {...second, status: "ready"}]},
        {id, results: [first, {...second, response: delivery().response}]}, nativeAdmissionRejection(id + 1)]) {
        const harness = makeHarness({native: () => response});
        assert.equal(await harness.dispatch(command, popupSender()), undefined);
        assert.deepEqual(harness.nativeMessages.map(({message}) => message), [command]);
        assert.equal(harness.tabQueries(), 0);
    }
    for (const response of [completionReply(command, ["missing", "unavailable"]),
        completionReply(command, ["pending", "missing"]), nativeAdmissionRejection(id)]) {
        const harness = makeHarness({native: () => response});
        assert.deepEqual(clone(await harness.dispatch(command, popupSender())), response);
        assert.equal(harness.tabQueries(), 0);
    }
});

test("a lost batch reply never triggers worker retries or late wakeups", async () => {
    const command = completionRequest();
    const late = deferred();
    const harness = makeHarness({native: () => late.promise});
    await settle();
    const pending = harness.dispatch(command, popupSender());
    await settle();
    assert.equal(await harness.runTimer(5000), true);
    assert.equal(await pending, undefined);
    late.resolve(completionReply(command));
    await settle();
    assert.deepEqual(harness.nativeMessages.map(({message}) => message), [command]);
    assert.equal(harness.tabQueries(), 0);
});

test("only content can release a response and the worker derives its site and document", async () => {
    const harness = makeHarness({native: message => ({id: message.id, acknowledged: true})});
    const command = responseRequest("releaseResponse");
    await harness.dispatch(command, popupSender());
    await harness.dispatch({...command, configurationKey: "https://other.example"});
    assert.deepEqual(harness.nativeMessages, []);
    await harness.dispatch(command);
    const [release] = harness.nativeMessages;
    assert.equal(release.message.subject, "releaseResponse");
    assert.equal(release.message.__bwContext.document.documentSession, documentSession);
    assert.equal(release.message.configurationKey, "https://wallet.example");
    assert.equal(release.message.requestToken, command.requestToken);
});

test("a lost manual acknowledgement reply never repeats a delivered notification", async () => {
    const queue = notificationFixture([firstChange]);
    let acks = 0;
    const options = {...queue,
        tabs: [{id: 3, incognito: false, url: firstChange.configurationKey}],
        recoveryNative: message => ({...queue.recoveryNative(message), manual: acks ? [] : [manualCompletion]}),
        acknowledgeResponse: () => { acks++; return undefined; },
    };
    const harness = makeHarness(options);
    await settle();
    await harness.fireAlarm();
    const restarted = makeHarness(options);
    await settle();
    await restarted.fireAlarm();
    assert.equal(acks, 1);
    assert.deepEqual(harness.tabMessages.map(value => value.message.subject), ["configurationInvalidated"]);
    assert.deepEqual(restarted.nativeMessages, []);
    assert.deepEqual(restarted.tabMessages, []);
});

test("failed maintenance keeps the last discovery without inventing completions", async () => {
    for (const result of [undefined, {id: 1, ready: true}, delivery(9), {id: 7, unavailable: true}]) {
        const harness = makeHarness({recoveryNative: message => message.subject === "maintainProfile" ? result
            : recoveryReply(message.id, {active: true})});
        await settle();
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.tabMessages, []);
        assert.equal(harness.badgeTexts.at(-1), "•");
    }
});

test("live content polls permit exact native redelivery at most once every thirty seconds", async () => {
    let now = 1_700_000_000_000;
    const descriptor = {...manualCompletion, id: 7};
    const harness = makeHarness({tabs: [], dateNow: () => now,
        recoveryNative: message => recoveryReply(message.id, {active: true}),
        pollNative: message => ({id: message.id, pending: true})});
    await settle();
    assert.deepEqual(clone(await harness.dispatch(responseRequest("getResponse"))), {id: 7, pending: true});
    assert.deepEqual(harness.pollMessages.map(value => value.message.maintenance), ["interactive"]);
    assert.deepEqual(harness.pollMessages[0].message, {
        subject: "pollResponse", id: descriptor.id, requestToken: descriptor.requestToken,
        configurationKey: descriptor.configurationKey, workflowVersion: 5,
        maintenance: "interactive", __bwContext: {source: "site", privateBrowsing: false,
            site: {host: "wallet.example", configurationKey: "https://wallet.example"}, document: {documentSession, tabId: 9, frameId: 0}},
    });
    now += 29_999;
    assert.deepEqual(clone(await harness.dispatch(responseRequest("getResponse"))), {id: 7, pending: true});
    assert.deepEqual(harness.pollMessages.map(value => value.message.maintenance), ["interactive", "none"]);
    now += 1;
    assert.deepEqual(clone(await harness.dispatch(responseRequest("getResponse"))), {id: 7, pending: true});
    assert.deepEqual(harness.pollMessages.map(value => value.message.maintenance), ["interactive", "none", "interactive"]);
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), Array(3).fill("pollResponse"));
    assert.deepEqual(harness.tabMessages, []);
});

test("unauthorized and malformed status polls never enable native redelivery", async () => {
    for (const [command, sender] of [
        [responseRequest("getResponse"), popupSender()],
        [{...responseRequest("getResponse"), configurationKey: "https://other.example"}, contentSender()],
        [responseRequest("getResponse"), contentSender({incognito: true})],
        [{...responseRequest("getResponse"), requestToken: "invalid"}, contentSender()],
        ...["none", "quiet", "interactive"].map(maintenance => [
            {...responseRequest("getResponse"), maintenance}, contentSender(),
        ]),
        [{...responseRequest("pollResponse"), maintenance: "interactive"}, contentSender()],
        [{...responseRequest("pollResponse"), maintenance: "interactive"}, popupSender()],
    ]) {
        const harness = makeHarness();
        await settle();
        assert.equal(await harness.dispatch(command, sender), undefined);
        assert.deepEqual(harness.pollMessages, []);
    }
});

test("popup badge refresh reads the authoritative queue and rejects supplied counts", async () => {
    let active = true;
    const harness = makeHarness({recoveryNative: message => recoveryReply(message.id, {active})});
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "•");
    active = false;
    const refresh = {subject: "updatePendingRequestBadge", workflowVersion: 5};
    await harness.dispatch({...refresh, hasPendingRequests: false}, popupSender());
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "•");
    await harness.dispatch(refresh, popupSender());
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "");
});

test("deferred transactions keep the badge while other responses are delivered", async () => {
    let response = {hasDeferredRequests: true};
    const harness = makeHarness({
        tabs: [{id: 3, incognito: false, url: "https://wallet.example/dapp"}],
        recoveryNative: message => recoveryReply(message.id, response),
    });
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "•");
    response = {completedOrigins: [manualCompletion.configurationKey], hasDeferredRequests: true};
    await harness.fireAlarm();
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(harness.tabMessages[0].message.subject, "responsesReady");
    assert.equal(harness.badgeTexts.at(-1), "•");
    response = {};
    await harness.fireAlarm();
    assert.equal(harness.badgeTexts.at(-1), "");
});

test("failed discovery preserves the last authoritative badge", async () => {
    let outcome = "active";
    const harness = makeHarness({tabs: [], recoveryNative: message => {
        if (outcome === "rejected") { return Promise.reject(new Error("native unavailable")); }
        if (outcome === "unavailable") { return {id: message.id, unavailable: true}; }
        if (outcome === "malformed") { return {id: message.id + 1, requests: []}; }
        return recoveryReply(message.id, {active: outcome === "active"});
    }});
    await settle();
    assert.equal(harness.badgeTexts.at(-1), "•");
    for (outcome of ["rejected", "unavailable", "malformed"]) {
        await harness.fireAlarm().catch(() => {});
        assert.equal(harness.badgeTexts.at(-1), "•");
    }
    outcome = "empty";
    await harness.fireAlarm();
    assert.equal(harness.badgeTexts.at(-1), "");
    assert.deepEqual(harness.popupCalls, []);
});

test("idle recovery keeps a one-minute baseline without browser storage or polling timers", async () => {
    const harness = makeHarness({
        storageGet: () => assert.fail("recovery must not read browser storage"),
        storageBeforeSet: () => assert.fail("recovery must not write browser storage"),
    });
    await settle();
    assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
    await harness.fireAlarm();
    assert.equal(harness.recoveryMessages.length, 2);
    assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
    assert.deepEqual(harness.alarmClears, []);
    assert.equal(await harness.runTimer(1000), false);
    assert.equal(await harness.runTimer(5000), false);
});

test("worker evaluation startup and installation repair missing or slow recovery alarms", async () => {
    const harness = makeHarness();
    await settle();
    assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
    for (const wake of [() => harness.startup(), () => harness.install({reason: "install"})]) {
        for (const slow of [false, true]) {
            harness.alarms.delete(recoveryAlarmName);
            if (slow) { harness.alarms.set(recoveryAlarmName, {
                name: recoveryAlarmName, periodInMinutes: 5, scheduledTime: Date.now() + 300_000,
            }); }
            wake();
            await settle();
            assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        }
    }
    assert.equal(harness.recoveryMessages.length, 5);
    assert.deepEqual(harness.alarmClears, []);
});

test("private workers do not establish recovery alarms or query native requests", async () => {
    const harness = makeHarness({workerPrivateBrowsing: true});
    harness.startup();
    harness.install({reason: "install"});
    await settle();
    assert.deepEqual(harness.alarmGets, []);
    assert.deepEqual(harness.alarmCreates, []);
    assert.deepEqual(harness.recoveryMessages, []);
});

test("queue changes retain the fixed cadence without postponing an existing wakeup", async () => {
    let now = admissionDeadline - 900_000;
    let active = true;
    const harness = makeHarness({dateNow: () => now,
        recoveryNative: message => recoveryReply(message.id, {active})});
    await settle();
    assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
    const scheduledTime = harness.alarms.get(recoveryAlarmName).scheduledTime;
    const creations = harness.alarmCreates.length;
    now += 30_000;
    harness.startup();
    await settle();
    assert.equal(harness.alarmCreates.length, creations);
    assert.equal(harness.alarms.get(recoveryAlarmName).scheduledTime, scheduledTime);
    active = false;
    await harness.fireAlarm();
    assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
    const idleTime = harness.alarms.get(recoveryAlarmName).scheduledTime;
    now += 30_000;
    harness.startup();
    await settle();
    assert.equal(harness.alarms.get(recoveryAlarmName).scheduledTime, idleTime);
    assert.deepEqual(harness.alarmClears, []);
});

for (const [kind, command] of [["dapp", request], ["manual", manualSwitchIntent]]) {
    test(`${kind} admission keeps one-minute recovery without browser storage`, async () => {
        let active = false;
        const harness = makeHarness({
            storageGet: () => { throw new Error("browser storage unavailable"); },
            storageBeforeSet: () => { throw new Error("browser storage unavailable"); },
            recoveryNative: message => recoveryReply(message.id, {active}),
            native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
                active = true;
                return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
            },
        });
        await settle();
        assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        assert.deepEqual(clone(await harness.dispatch(command())), kind === "manual" ? switchAccepted : {id: 7, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()});
        await settle();
        assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        assert.deepEqual(harness.storageReads, []);
        assert.deepEqual(harness.storageWrites, []);
    });

    for (const api of ["getAlarm", "createAlarm"]) {
        for (const failure of ["throw", "reject", "hang"]) {
            test(`${kind} admission and discovery continue when ${api} ${failure}s`, async () => {
                let unavailable = true;
                let active = true;
                const harness = makeHarness({
                    [api]: (_name, value) => {
                        if (!unavailable) { return api === "getAlarm" ? value : undefined; }
                        if (failure === "throw") { throw new Error("alarm unavailable"); }
                        return failure === "reject" ? Promise.reject(new Error("alarm unavailable")) : new Promise(() => {});
                    },
                    recoveryNative: message => recoveryReply(message.id, {active}),
                    native: message => message.subject === "getLatestConfiguration"
                        ? {id: message.id, state: snapshot()}
                        : {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()},
                });
                await settle();
                assert.deepEqual(clone(await harness.dispatch(command())), kind === "manual" ? switchAccepted : {id: 7, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()});
                assert.equal(harness.nativeMessages.filter(({message}) => !message.subject).length, 1);
                assert.ok(harness.recoveryMessages.length >= 1);
                assert.ok(harness.maintenanceMessages.length >= 1);
                while (await harness.runTimer(5000)) {}
                unavailable = false;
                active = false;
                harness.startup();
                await settle();
                assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
                assert.deepEqual(harness.alarmClears, []);
            });
        }
    }

    test(`overlapping ${kind} admission and popup hints converge through coalesced recovery`, async () => {
        let finishDiscovery;
        let active = false;
        const harness = makeHarness({
            recoveryNative: message => finishDiscovery
                ? recoveryReply(message.id, {active})
                : new Promise(resolve => { finishDiscovery = () => resolve(recoveryReply(message.id)); }),
            native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
                active = true;
                return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
            },
        });
        await settle();
        await harness.dispatch(command());
        for (let index = 0; index < 2; index += 1) {
            await harness.dispatch({subject: "updatePendingRequestBadge", workflowVersion: 5}, popupSender());
        }
        finishDiscovery();
        await settle();
        assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        assert.equal(harness.recoveryMessages.length, 2);
        assert.equal(harness.badgeTexts.at(-1), "•");
        assert.equal(harness.maintenanceMessages.length, 1);
        await harness.fireAlarm();
        assert.equal(harness.maintenanceMessages.length, 2);
        assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        assert.deepEqual(harness.alarmClears, []);
    });

    for (const failure of ["timeout", "transport error", "lost reply"]) {
        test(`${kind} late admission is recovered after ${failure} and worker restart`, async () => {
            const alarms = new Map;
            let active = false;
            let commitAdmission;
            const dateNow = () => admissionDeadline - 900_000;
            const recoveryNative = message => recoveryReply(message.id, {active});
            const first = makeHarness({alarms, dateNow, recoveryNative, native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
                commitAdmission = () => { active = true; };
                return failure === "timeout" ? new Promise(() => {})
                    : failure === "transport error" ? Promise.reject(new Error("native reply lost")) : undefined;
            }});
            await settle();
            const admission = first.dispatch(command());
            await settle();
            if (failure === "timeout") { assert.equal(await first.runTimer(kind === "manual" ? 15000 : 5000), true); }
            assert.equal(await admission, undefined);
            const restarted = makeHarness({alarms, dateNow, recoveryNative});
            await settle();
            assert.equal(alarms.get(recoveryAlarmName).periodInMinutes, 1);
            commitAdmission();
            await restarted.fireAlarm();
            assert.equal(restarted.maintenanceMessages.length, 1);
            assert.equal(restarted.pollMessages.length, 0);
            assert.equal(alarms.get(recoveryAlarmName).periodInMinutes, 1);
            assert.equal(restarted.badgeTexts.at(-1), "•");
            assert.deepEqual(first.popupCalls, []);
            assert.deepEqual(restarted.popupCalls, []);
            assert.deepEqual(restarted.storageReads, []);
            assert.deepEqual(restarted.storageWrites, []);
        });
    }
}

test("unavailable recovery discovery completes an alarm without polling or acknowledging", async () => {
    const harness = makeHarness({recoveryNative: message => ({id: message.id, unavailable: true})});
    await settle();
    await harness.fireAlarm();
    assert.equal(harness.pollMessages.length, 0);
    assert.equal(harness.nativeMessages.filter(({message}) => message.subject === "acknowledgeResponse").length, 0);
    assert.equal(harness.alarms.has(recoveryAlarmName), true);
    assert.deepEqual(harness.alarmClears, []);
});

test("clock jumps retain recovery and repair a far-future active alarm", async () => {
    let now = admissionDeadline - 900_000;
    const alarms = new Map([[recoveryAlarmName, {
        name: recoveryAlarmName, scheduledTime: now + 60_000, periodInMinutes: 1,
    }]]);
    const harness = makeHarness({alarms, dateNow: () => now, recoveryNative: () => undefined});
    await settle();
    assert.equal(harness.alarmCreates.length, 0);
    now -= 86_400_000;
    harness.startup();
    await settle();
    assert.equal(alarms.get(recoveryAlarmName).scheduledTime, now + 60_000);
    assert.equal(alarms.get(recoveryAlarmName).periodInMinutes, 1);
    const beforeAlarm = harness.recoveryMessages.length;
    now += 172_800_000;
    await harness.fireAlarm();
    assert.equal(harness.recoveryMessages.length, beforeAlarm + 1);
    assert.equal(alarms.get(recoveryAlarmName).periodInMinutes, 1);
    assert.deepEqual(harness.alarmClears, []);
});

test("manual switches bootstrap separately even when same-origin callers share the worker", async () => {
    let reads = 0;
    const harness = makeHarness({native: message => message.subject === "getLatestConfiguration"
        ? {id: message.id, state: {...snapshot(), context: (++reads === 1 ? "a" : "b").repeat(64)}}
        : {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: {...snapshot(), ...message.authority}}});
    const values = await Promise.all([harness.dispatch(manualSwitchIntent()), harness.dispatch(manualSwitchIntent(), contentSender({id: 10}))]);
    assert.equal(reads, 2);
    assert.deepEqual(clone(values), [switchAccepted, switchAccepted]);
    const switches = harness.nativeMessages.filter(value => value.message.name === "switchAccount");
    assert.equal(switches.length, 2);
    assert.notEqual(switches[0].message.authority.context, switches[1].message.authority.context);
    assert.deepEqual(switches[0].message.body, {});
});

test("manual recovery consumes native completion without requiring the original tab", async () => {
    const descriptor = manualCompletion;
    const harness = makeHarness({tabs: [], recoveryNative: message => recoveryReply(message.id, {manual: [descriptor]}),
        native: message => ({id: message.id, state: snapshot(), response: nativeResult({id: message.id, name: "switchAccount", provider: "multiple", result: null})})});
    await settle();
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["acknowledgeResponse"]);
});

test("native RPC relays preserve error data and reject uncorrelated results", async () => {
    const command = {subject: "rpc", id: 7, body: '{"method":"eth_call"}', chainId: "0x1", workflowVersion: 5};
    const error = {code: -32000, message: "revert", data: {reason: "0xab"}};
    const harness = makeHarness({native: () => ({id: 7, error})});
    assert.deepEqual(clone((await harness.dispatch(command)).error), error);
    const wrong = makeHarness({native: () => ({id: 8, result: "0x1"})});
    assert.equal((await wrong.dispatch(command)).kind, "error");
});

function rpcCommand(id, body = JSON.stringify({jsonrpc: "2.0", id, method: "eth_blockNumber"})) {
    return {subject: "rpc", id, body, chainId: "0x1", workflowVersion: 5};
}

function rpcSender(origin, tabId = 9) {
    const url = `${origin}/dapp`;
    return {id: "extension-id", url, frameId: 0, tab: {id: tabId, url, incognito: false}};
}

for (const [kind, nativeReply, payload, envelopeDepth] of [
    ["result", result => ({id: 7, result}), reply => reply.result, 1],
    ["error", data => ({id: 7, error: {code: -32000, message: "revert", data}}), reply => reply.error.data, 2],
]) {
    test(`worker reuses the detached native RPC ${kind} payload`, async () => {
        const source = {logs: [{data: "0xab"}]};
        const decoded = [];
        const harness = makeHarness({
            native: () => nativeReply(source),
            observeNativeReply(subject, reply) {
                if (subject === "rpc") { decoded.push(reply); }
            },
        });
        const response = await harness.dispatch(rpcCommand(7));
        assert.equal(response.kind, kind);
        assert.ok(wireContext.BigWalletProtocol.isValid("PageResponse", response));
        assert.ok(Object.isFrozen(response));
        if (kind === "error") { assert.ok(Object.isFrozen(response.error)); }
        assert.equal(decoded.length, 1);
        const value = payload(response);
        assert.equal(value, payload(decoded[0]));
        assert.notEqual(value, source);
        assert.ok(Object.isFrozen(value));
        source.logs[0].data = "changed";
        assert.equal(value.logs[0].data, "0xab");
    });

    test(`worker enforces JSON depth and validity for RPC ${kind} payloads`, async () => {
        const limit = wireContext.BigWalletProtocol.maximumJSONDepth("RPCResponse");
        let nested = "leaf";
        for (let depth = envelopeDepth; depth < limit; depth++) { nested = [nested]; }
        let reply = nativeReply(nested);
        const harness = makeHarness({native: () => reply});
        assert.deepEqual(clone(payload(await harness.dispatch(rpcCommand(7)))), nested);
        for (const invalid of [[nested], {value: Infinity}]) {
            reply = nativeReply(invalid);
            const failure = await harness.dispatch(rpcCommand(7));
            assert.equal(failure.error.code, -32603);
            assert.equal(Object.hasOwn(failure.error, "data"), false);
        }
    });
}

test("worker preserves wide RPC error codes and rejects invalid finite codes", async () => {
    const error = {code: 2 ** 53, message: "revert", data: "0xab"};
    const harness = makeHarness({native: () => ({id: 7, error})});
    assert.deepEqual(clone((await harness.dispatch(rpcCommand(7))).error), error);
    for (const code of [1.5, 2 ** 64]) {
        error.code = code;
        const failure = await harness.dispatch(rpcCommand(7));
        assert.equal(failure.error.code, -32603);
        assert.equal(Object.hasOwn(failure.error, "data"), false);
    }
});

test("worker RPC capacity is shared across same-origin tabs and bounded globally", async () => {
    const pending = new Map;
    const harness = makeHarness({native: message => message.subject === "rpc"
        ? new Promise(resolve => pending.set(message.id, resolve))
        : {id: message.id, state: snapshot()}});
    const policy = wireContext.BigWalletBridgeWire.RPC_POLICY;
    const first = rpcSender("https://first.example");
    const second = rpcSender("https://second.example");
    const requests = [];
    for (let id = 1; id <= policy.maximumOutstandingPerOrigin; id += 1) {
        requests.push(harness.dispatch(rpcCommand(id), first));
    }
    const sameOrigin = await harness.dispatch(rpcCommand(1000), rpcSender("https://first.example", 10));
    assert.equal(sameOrigin.error.code, -32005);
    assert.deepEqual(clone(sameOrigin.error.data), {reason: "busy", dispatched: false});
    for (let id = policy.maximumOutstandingPerOrigin + 1; id <= policy.maximumOutstandingRequests; id += 1) {
        requests.push(harness.dispatch(rpcCommand(id), second));
    }
    const third = rpcSender("https://third.example");
    const full = await harness.dispatch(rpcCommand(1001), third);
    assert.deepEqual(clone(full.error.data), {reason: "busy", dispatched: false});
    assert.equal(pending.size, policy.maximumOutstandingRequests);
    const configuration = await harness.dispatch({subject: "getLatestConfiguration", workflowVersion: 5}, first);
    assert.equal(configuration.kind, "configuration");

    pending.get(1)({id: 1, result: "first"});
    await requests[0];
    requests.push(harness.dispatch(rpcCommand(1002), third));
    assert.equal(pending.has(1002), true);
    for (const [id, resolve] of pending) { resolve({id, result: "ok"}); }
    assert.equal((await Promise.all(requests)).every(response => response.kind === "result"), true);
});

test("worker rejects oversized UTF-8 RPC and bounds retained bytes across origins", async () => {
    const pending = new Map;
    const harness = makeHarness({native: message => new Promise(resolve => pending.set(message.id, resolve))});
    const policy = wireContext.BigWalletBridgeWire.RPC_POLICY;
    const oversized = await harness.dispatch(rpcCommand(1, "é".repeat(policy.maximumRequestBytes / 2) + "x"));
    assert.equal(oversized.error.code, -32005);
    assert.deepEqual(clone(oversized.error.data), {reason: "request_too_large", dispatched: false});
    assert.equal(pending.size, 0);
    const body = "x".repeat(policy.maximumRequestBytes);
    const capacity = policy.maximumRetainedRequestBytes / policy.maximumRequestBytes;
    const requests = [];
    for (let index = 0; index < capacity; index += 1) {
        requests.push(harness.dispatch(rpcCommand(index + 2, body), rpcSender(`https://origin-${index}.example`)));
    }
    const full = await harness.dispatch(rpcCommand(100), rpcSender("https://other.example"));
    assert.equal(pending.size, capacity);
    assert.deepEqual(clone(full.error.data), {reason: "busy", dispatched: false});
    pending.get(2)({id: 2, result: "ok"});
    await requests[0];
    requests.push(harness.dispatch(rpcCommand(101, body), rpcSender("https://other.example")));
    assert.equal(pending.has(101), true);
    for (const [id, resolve] of pending) { resolve({id, result: "ok"}); }
    assert.equal((await Promise.all(requests)).every(response => response.kind === "result"), true);
});

test("worker frees RPC admission after synchronous, rejected and malformed native replies", async () => {
    for (const failure of ["throw", "reject", "malformed"]) {
        const harness = makeHarness({native: () => {
            if (failure === "throw") { throw new Error("transport failed"); }
            if (failure === "reject") { return Promise.reject(new Error("transport failed")); }
            return {};
        }});
        const maximum = wireContext.BigWalletBridgeWire.RPC_POLICY.maximumOutstandingPerOrigin;
        for (let id = 1; id <= maximum + 1; id += 1) {
            assert.equal((await harness.dispatch(rpcCommand(id))).error.code, -32603, failure);
        }
        assert.equal(harness.nativeMessages.filter(({message}) => message.subject === "rpc").length, maximum + 1);
    }
});

test("worker frees timed-out RPC capacity without double-releasing a late native reply", async () => {
    const pending = new Map;
    const harness = makeHarness({native: message => new Promise(resolve => pending.set(message.id, resolve))});
    const maximum = wireContext.BigWalletBridgeWire.RPC_POLICY.maximumOutstandingPerOrigin;
    const requests = [];
    for (let id = 1; id <= maximum; id += 1) { requests.push(harness.dispatch(rpcCommand(id))); }
    assert.equal(await harness.runTimer(180_000), true);
    assert.equal((await requests[0]).error.code, -32603);
    requests.push(harness.dispatch(rpcCommand(maximum + 1)));
    assert.equal(pending.has(maximum + 1), true);
    pending.get(1)({id: 1, result: "late"});
    await settle();
    const full = await harness.dispatch(rpcCommand(maximum + 2));
    assert.equal(pending.has(maximum + 2), false);
    assert.deepEqual(clone(full.error.data), {reason: "busy", dispatched: false});
    for (const [id, resolve] of pending) { resolve({id, result: "ok"}); }
    await Promise.all(requests);
});

test("released pages get a reload error without reading old grants", async () => {
    const harness = makeHarness();
    const response = await harness.dispatch({subject: "getResponse", id: 7});
    assert.equal(response.provider, "multiple");
    assert.ok(response.bodies.every(value => /Reload/.test(value.error)));
    assert.deepEqual(harness.storageReads, []);
});

test("released page bootstrap completes without reading grants before the reload fallback", async () => {
    const harness = makeHarness({native: () => assert.fail("released pages must not reach native authority")});
    const bootstrap = await harness.dispatch({
        subject: "getLatestConfiguration", host: "wallet.example", navigate: false, confirm: false,
        documentSession: undefined,
    });
    assert.deepEqual(clone(bootstrap), {latestConfigurations: []});
    const enqueue = await harness.dispatch({
        subject: "message-to-wallet", host: "wallet.example", navigate: false, confirm: false,
        message: {id: 7, provider: "ethereum", name: "requestAccounts", body: {}},
        documentSession: undefined,
    });
    assert.equal(enqueue, undefined);
    const response = await harness.dispatch({
        subject: "getResponse", id: 7, host: "wallet.example", navigate: false, confirm: false,
        documentSession: undefined,
    });
    assert.equal(response.id, 7);
    assert.ok(response.bodies.every(value => /Reload this page/.test(value.error)));
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.storageReads, []);
});

test("toolbar requires released pages to reload before admitting a switch", async () => {
    for (const reply of [() => undefined, message => ({
        subject: "workflowProbe", nonce: message.nonce,
        buildVersion: previousBuildVersion, workflowVersion: 5,
    })]) {
        const harness = makeHarness({configuredPopup: false,
            sendTabMessage: (_id, message) => reply(message),
            native: () => assert.fail("stale content must not admit a switch"),
            localizedMessages: {toolbar_reload_required: "Reload this website to continue."},
        });
        harness.read("globalThis.reloads = 0; browser.tabs.reload = () => { reloads += 1; }");
        await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
        assert.equal(harness.tabMessages.length, 1);
        assert.equal(harness.tabMessages[0].message.subject, "workflowProbe");
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: "!"});
        assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: "Reload this website to continue."});
        assert.equal(harness.read("reloads"), 0);
    }
});

test("toolbar requires a correlated content probe before native admission", async () => {
    for (const reply of [() => null, () => { throw new Error("no receiver"); }, message => ({
        subject: "workflowProbe", nonce: "0".repeat(32),
        buildVersion: packagedBuildVersion, workflowVersion: message.workflowVersion,
    })]) {
        const harness = makeHarness({configuredPopup: false,
            sendTabMessage: (_id, message) => reply(message),
            native: () => assert.fail("unverified content must not admit a switch"),
        });
        await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: "Unable to switch accounts. Click to try again."});
    }
});

test("toolbar discards a content probe after the tab navigates", async () => {
    let finishProbe;
    const harness = makeHarness({configuredPopup: false,
        sendTabMessage: (_id, message) => new Promise(resolve => {
            finishProbe = () => resolve({subject: "workflowProbe", nonce: message.nonce,
                buildVersion: packagedBuildVersion, workflowVersion: 5});
        }),
        native: () => assert.fail("navigation must discard the toolbar intent"),
    });
    const pending = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    harness.updateTab(3, {status: "loading"});
    const badges = clone(harness.badgeDetails);
    finishProbe();
    await pending;
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.badgeDetails, badges);
});

for (const [name, invalidate] of [
    ["navigation", harness => harness.updateTab(3, {url: "https://new.example"})],
    ["reload", harness => harness.updateTab(3, {status: "loading"})],
    ["tab removal", harness => harness.removeTab(3)],
    ["switching away and back", harness => { harness.activateTab(4, 1); harness.activateTab(3, 1); }],
    ["a newer click", harness => harness.read('toolbarClicks.set(3, {url: "https://wallet.example/dapp"})')],
    ["a same-tab click with unknown privacy", harness => harness.clickToolbar({
        id: 3, windowId: 1, url: "https://wallet.example/dapp",
    })],
]) {
    test(`toolbar discards a configuration read after ${name}`, async () => {
        let finishConfiguration;
        const harness = makeHarness({configuredPopup: false, native: message => {
            assert.equal(message.subject, "getLatestConfiguration");
            return new Promise(resolve => {
                finishConfiguration = () => resolve({id: message.id, state: snapshot()});
            });
        }});
        const pending = harness.read('handleToolbarClick({id: 3, windowId: 1, incognito: false, url: "https://wallet.example/dapp"})');
        await settle();
        invalidate(harness);
        const badges = clone(harness.badgeDetails);
        finishConfiguration();
        await pending;
        assert.deepEqual(harness.nativeMessages.map(value => value.message.subject), ["getLatestConfiguration"]);
        assert.deepEqual(harness.badgeDetails, badges);
    });

    test(`toolbar leaves an admitted request recoverable without focusing after ${name}`, async () => {
        let finishAdmission;
        let admitted;
        let committed = false;
        const harness = makeHarness({configuredPopup: false, native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            assert.equal(message.name, "switchAccount");
            admitted = clone(message);
            return new Promise(resolve => {
                finishAdmission = () => {
                    committed = true;
                    resolve({id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()});
                };
            });
        }, recoveryNative: message => recoveryReply(message.id, {active: committed})});
        const pending = harness.read('handleToolbarClick({id: 3, windowId: 1, incognito: false, url: "https://wallet.example/dapp"})');
        await settle();
        assert.equal(admitted.name, "switchAccount");
        invalidate(harness);
        const badges = clone(harness.badgeDetails);
        finishAdmission();
        await pending;
        await harness.read("recoverRequests()");
        assert.deepEqual(harness.nativeMessages.filter(value => value.message.subject !== "pollResponse")
            .map(value => value.message.subject ?? value.message.name),
            ["getLatestConfiguration", "switchAccount"]);
        assert.deepEqual(harness.badgeDetails, badges);
        assert.ok(harness.maintenanceMessages.length > 0);
        assert.equal(harness.pollMessages.length, 0);
    });

    test(`toolbar does not retry focusing an admitted request after ${name}`, async () => {
        let finishPresentation;
        const harness = makeHarness({configuredPopup: false, native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "showApproval") {
                return new Promise(resolve => { finishPresentation = () => resolve({id: message.id, opened: false}); });
            }
            assert.equal(message.name, "switchAccount");
            return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
        }});
        const pending = harness.read('handleToolbarClick({id: 3, windowId: 1, incognito: false, url: "https://wallet.example/dapp"})');
        await settle();
        invalidate(harness);
        const badges = clone(harness.badgeDetails);
        finishPresentation();
        await pending;
        assert.equal(harness.nativeMessages.filter(value => value.message.subject === "showApproval").length, 1);
        assert.deepEqual(harness.badgeDetails, badges);
    });
}

test("toolbar clicks supersede only other tabs in their own window", async () => {
    const gate = deferred();
    const harness = makeHarness({configuredPopup: false, native: async message => {
        if (message.subject === "getLatestConfiguration") {
            await gate.promise;
            return {id: message.id, state: snapshot()};
        }
        if (message.subject === "showApproval") { return {id: message.id, opened: true}; }
        assert.equal(message.name, "switchAccount");
        return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
    }});
    const first = harness.read('handleToolbarClick({id: 3, windowId: 1, incognito: false, url: "https://first.example"})');
    const second = harness.read('handleToolbarClick({id: 4, windowId: 2, incognito: false, url: "https://second.example"})');
    await settle();
    harness.activateTab(4, 2);
    harness.activateTab(6, 3);
    const replacement = harness.read('handleToolbarClick({id: 5, windowId: 1, incognito: false, url: "https://third.example"})');
    await settle();
    gate.resolve();
    await Promise.all([first, second, replacement]);
    const shown = harness.nativeMessages.filter(({message}) => message.subject === "showApproval");
    assert.deepEqual(shown.map(({message}) => message.configurationKey).sort(), ["https://second.example", "https://third.example"]);
});

test("toolbar does not readmit after its coalesced completion refresh becomes stale", async () => {
    let finishRefresh;
    let configurationReads = 0;
    const harness = makeHarness({configuredPopup: false, native: message => {
        if (message.subject === "getLatestConfiguration") {
            if (++configurationReads === 1) { return {id: message.id, state: snapshot()}; }
            return new Promise(resolve => { finishRefresh = () => resolve({id: message.id, state: snapshot()}); });
        }
        if (message.subject === "confirmResponse") {
            return {id: message.id, ready: true};
        }
        assert.equal(message.name, "switchAccount");
        return {id: message.id, admissionKind: "coalesced", approvalRequired: false, requestToken, state: snapshot()};
    }});
    const pending = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    harness.removeTab(3);
    finishRefresh();
    await pending;
    assert.equal(harness.nativeMessages.filter(value => value.message.name === "switchAccount").length, 1);
    assert.equal(harness.nativeMessages.filter(value => value.message.subject === "showApproval").length, 0);
});

test("toolbar does not dispatch when the platform uses its configured popup", async () => {
    const harness = makeHarness({native: () => assert.fail("popup owns the toolbar")});
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    assert.deepEqual(harness.tabMessages, []);
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.titles, []);
});

test("both manifests retain durable recovery alarm permission", () => {
    assert.equal(JSON.parse(sharedManifestSource).permissions.includes("alarms"), true);
    assert.equal(JSON.parse(macManifestSource).permissions.includes("alarms"), true);
});

test("all runtime routes enforce their sender matrix before effects", async () => {
    const harness = makeHarness();
    await settle();
    const commands = [
        [request(), ["content"]], [configurationRequest(), ["content", "popup"]],
        [responseRequest(), ["content"]], [responseRequest("consumeResponse"), []],
        [completionRequest(), ["popup"]],
        [responseRequest("releaseResponse"), ["content"]],
        [responseRequest("expireResponse"), ["content"]],
        [{subject: "updatePendingRequestBadge", workflowVersion: 5}, ["popup"]],
        [manualSwitchIntent(), ["content"]],
        ...["approveRequest", "executeNativeApproval", "getExecutionStatus", "pollResponse",
            "requestActive", "constructor", "__proto__"].map(subject => [{subject, workflowVersion: 5}, []]),
    ];
    const senders = {content: contentSender(), popup: popupSender(),
        worker: {id: "extension-id", url: "safari-web-extension://extension-id/service_worker.js"}};
    for (const [command, allowed] of commands) {
        for (const [kind, sender] of Object.entries(senders)) {
            if (allowed.includes(kind)) { continue; }
            const count = harness.nativeMessages.length;
            assert.equal(await harness.dispatch(command, sender), undefined);
            assert.equal(harness.runtimeDeliveries.at(-1).handled, false);
            assert.equal(harness.nativeMessages.length, count);
        }
    }
});

test("native read timeout is bounded and does not initialize a cache", async () => {
    const harness = makeHarness({native: () => new Promise(() => {})});
    await settle();
    const pending = harness.dispatch(configurationRequest());
    await settle();
    assert.equal(await harness.runTimer(5000), true);
    assert.equal((await pending).kind, "configurationError");
    assert.deepEqual(harness.storageWrites, []);
});

test("durable recovery survives a lost admission reply and worker restart", async () => {
    const alarms = new Map;
    let admitted = false;
    const first = makeHarness({alarms, native: message => {
        admitted = true;
        return new Promise(() => {});
    }});
    await settle();
    const lost = first.dispatch(request());
    await settle();
    assert.equal(admitted, true);
    await first.runTimer(5000);
    assert.equal(await lost, undefined);
    const second = makeHarness({alarms,
        recoveryNative: message => recoveryReply(message.id, {completedOrigins: ["https://wallet.example"]}),
        tabs: [{id: 9, incognito: false, url: "https://wallet.example"}]});
    await settle();
    assert.equal(second.alarmCreates.length, 0);
    assert.deepEqual(second.tabMessages.map(value => value.message.subject), ["responsesReady"]);
    assert.deepEqual(second.storageReads, []);
});

test("failed and malformed discovery retains recovery without executing or acknowledging", async () => {
    for (const recoveryNative of [() => {throw new Error("offline");}, () => undefined,
        message => recoveryReply(message.id, {manual: [{...manualCompletion, revisions: {ethereum: 0, solana: 0}}]}),
        message => recoveryReply(message.id + 1, {active: true})]) {
        const alarms = new Map([[recoveryAlarmName, {
            name: recoveryAlarmName, scheduledTime: Date.now() + 30_000, periodInMinutes: 1,
        }]]);
        const harness = makeHarness({alarms, recoveryNative});
        await settle();
        assert.equal(harness.alarms.get(recoveryAlarmName).periodInMinutes, 1);
        assert.deepEqual(harness.alarmCreates, []);
        assert.deepEqual(harness.alarmClears, []);
        assert.equal(harness.pollMessages.length, 0);
        assert.equal(harness.nativeMessages.length, 0);
    }
});

test("toolbar opens account selection after confirming the current content build", async () => {
    const harness = makeHarness({configuredPopup: false, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        if (message.subject === "showApproval") { return {id: message.id, opened: true}; }
        assert.equal(message.name, "switchAccount");
        assert.equal(message.host, "wallet.example");
        assert.equal(message.configurationKey, "https://wallet.example");
        return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
    }});
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/path"})');
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(harness.tabMessages[0].message.subject, "workflowProbe");
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject || value.message.name), [
        "getLatestConfiguration", "switchAccount", "showApproval",
    ]);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
});

test("toolbar times out an unavailable content probe without admitting a switch", async () => {
    const harness = makeHarness({configuredPopup: false,
        sendTabMessage: () => new Promise(() => {}),
        native: () => assert.fail("unavailable content must not admit a switch"),
    });
    const pending = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/path"})');
    await settle();
    assert.equal(await harness.runTimer(5000), true);
    await pending;
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: "!"});
    assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: "Unable to switch accounts. Click to try again."});
});

test("toolbar private and unidentifiable tabs never ask content for an account", async () => {
    for (const tab of [{id: 3, url: "https://wallet.example", incognito: true}, {id: 3, url: "about:blank"},
        {url: "https://wallet.example"}, {id: -1, url: "https://wallet.example"}]) {
        const harness = makeHarness({configuredPopup: false});
        harness.clickToolbar({incognito: false, ...tab});
        await settle();
        assert.equal(harness.tabMessages.length, 0);
        assert.equal(harness.nativeMessages.at(-1).message.subject, "openApp");
        assert.equal(harness.nativeMessages.at(-1).message.__bwContext.privateBrowsing, tab.incognito === true);
    }
});

test("toolbar unknown privacy fails before configuration or app launch", async () => {
    for (const incognito of [undefined, null, "false"]) {
        const harness = makeHarness({configuredPopup: false});
        await harness.read(`handleToolbarClick(${JSON.stringify({id: 3, url: "https://wallet.example", incognito})})`);
        assert.deepEqual(harness.nativeMessages, []);
        assert.equal(harness.badgeDetails.at(-1).text, "!");
    }
});

test("toolbar derives the request identity from the tab URL", async () => {
    for (const [tab, configurationKey] of [
        [{id: 3, url: "", pendingUrl: "https://wallet.example/path"}, "https://wallet.example"],
        [{id: 3, url: "file:///tmp/dapp.html?query#fragment"}, "file:///tmp/dapp.html"],
        [{id: 3, url: "https://wallet.example"}, "https://wallet.example"],
    ]) {
        const harness = makeHarness({configuredPopup: false, native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            assert.equal(message.configurationKey, configurationKey);
            return {id: message.id, admissionKind: "new", approvalRequired: false, requestToken, state: snapshot()};
        }});
        await harness.read(`handleToolbarClick(${JSON.stringify({incognito: false, ...tab})})`);
        assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
    }
});

test("RPC rejects malformed input and ambiguous native replies", async () => {
    for (const response of [undefined, {id: 8, result: true}, {id: 7, result: true, error: "also error"}, {id: 7},
        {id: 7, result: true, jsonrpc: "1.0"}, {id: 7, result: true, state: snapshot()}]) {
        const harness = makeHarness({native: () => response});
        const command = {subject: "rpc", id: 7, body: "{}", chainId: "0x1", workflowVersion: 5};
        assert.equal((await harness.dispatch(command)).kind, "error");
        const before = harness.nativeMessages.length;
        assert.equal((await harness.dispatch({...command, chainId: "0x01"})).kind, "error");
        assert.equal(harness.nativeMessages.length, before);
    }
});

test("a malformed tab query cannot prevent an acknowledged native result", async () => {
    const harness = makeHarness({
        pollNative: () => delivery(), queryTabs: () => {throw new Error("closed browser");},
    });
    assert.equal((await harness.dispatch(responseRequest())).kind, "result");
});

test("manual-switch admission accepts the native coalesced handle bound to the bootstrapped origin context", async () => {
    const retainedID = 19;
    let attemptedID;
    const harness = makeHarness({native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        attemptedID = message.id;
        return {id: retainedID, admissionKind: "coalesced", approvalRequired: true, requestToken, state: snapshot()};
    }});
    const response = await harness.dispatch(manualSwitchIntent());
    assert.notEqual(attemptedID, retainedID);
    assert.deepEqual(clone(response), {
        kind: "accepted", configurationKey: "https://wallet.example",
    });
});

test("a new manual switch drains the previous completion before admitting its own request", async () => {
    let retained;
    let admissions = 0;
    const attempted = [];
    const harness = makeHarness({configuredPopup: false,
        recoveryNative: message => recoveryReply(message.id),
        acknowledgeResponse: message => {
            assert.equal(message.id, retained.id);
            retained = null;
            return {id: message.id, acknowledged: true};
        },
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "confirmResponse") {
                return {id: message.id, ready: true};
            }
            assert.equal(message.name, "switchAccount");
            attempted.push(message);
            const admissionKind = retained ? "coalesced" : "new";
            if (!retained) {
                admissions += 1;
                retained = {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
            }
            return {...retained, admissionKind};
        },
    });
    const first = await harness.dispatch(manualSwitchIntent());
    await settle();
    retained.approvalRequired = false;
    const second = await harness.dispatch(manualSwitchIntent());
    assert.deepEqual(clone(second), switchAccepted);
    assert.deepEqual(clone(first), switchAccepted);
    assert.notEqual(attempted[2].id, attempted[0].id);
    assert.equal(admissions, 2);
    assert.equal(attempted.length, 3);
    assert.notEqual(attempted[1].enqueueAttempt, attempted[2].enqueueAttempt);
    assert.equal(attempted[1].admissionDeadline, attempted[2].admissionDeadline);
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject || value.message.name), [
        "getLatestConfiguration", "switchAccount", "getLatestConfiguration", "switchAccount",
        "confirmResponse", "acknowledgeResponse", "getLatestConfiguration", "switchAccount",
    ]);
});

test("a coalesced manual switch can drain and admit a fresh selection while tab delivery is unavailable", async () => {
    let admissions = 0;
    const harness = makeHarness({
        queryTabs: () => { throw new Error("Tab discovery unavailable"); },
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "confirmResponse") { return {id: message.id, ready: true}; }
            if (++admissions === 1) {
                return {id: 19, admissionKind: "coalesced", approvalRequired: false, requestToken, state: snapshot()};
            }
            return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
        },
    });
    assert.deepEqual(clone(await harness.dispatch(manualSwitchIntent())), switchAccepted);
    assert.equal(harness.tabQueries(), 0);
    assert.deepEqual(harness.nativeMessages.map(({message}) => message.subject || message.name),
        ["getLatestConfiguration", "switchAccount", "confirmResponse", "acknowledgeResponse", "getLatestConfiguration", "switchAccount"]);
});

test("a manual switch that completes its own admission does not open another request", async () => {
    let admissions = 0;
    const harness = makeHarness({native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        admissions += 1;
        return {id: message.id, admissionKind: "new", approvalRequired: false, requestToken, state: snapshot()};
    }});
    assert.deepEqual(clone(await harness.dispatch(manualSwitchIntent())), switchAccepted);
    assert.equal(admissions, 1);
});

test("a coalesced manual completion is drained when separate intents generate the same numeric ID", async () => {
    let retained;
    let admissions = 0;
    const attempted = [];
    const harness = makeHarness({dateNow: () => 1_700_000_000_000,
        recoveryNative: message => recoveryReply(message.id),
        acknowledgeResponse: message => {
            assert.equal(message.requestToken, retained.requestToken);
            retained = null;
            return {id: message.id, acknowledged: true};
        },
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "confirmResponse") {
                return {id: message.id, ready: true};
            }
            assert.equal(message.name, "switchAccount");
            attempted.push(message);
            const admissionKind = retained ? "coalesced" : "new";
            if (!retained) {
                admissions += 1;
                retained = {id: message.id, approvalRequired: true,
                    requestToken: admissions === 1 ? requestToken : "123e4567-e89b-12d3-a456-426614174001", state: snapshot()};
            }
            return {...retained, admissionKind};
        },
    });
    harness.read("Math.random = () => 0");
    const first = await harness.dispatch(manualSwitchIntent());
    retained.approvalRequired = false;
    const second = await harness.dispatch(manualSwitchIntent());
    assert.equal(attempted[1].id, attempted[0].id);
    assert.notEqual(attempted[1].enqueueAttempt, attempted[0].enqueueAttempt);
    assert.deepEqual(clone(second), switchAccepted);
    assert.deepEqual(clone(first), switchAccepted);
    assert.equal(harness.nativeMessages.find(({message}) => message.subject === "acknowledgeResponse").message.requestToken, requestToken);
    assert.equal(admissions, 2);
    assert.equal(attempted.length, 3);
    assert.equal(harness.nativeMessages.filter(value => value.message.subject === "acknowledgeResponse").length, 1);
});

test("manual new and replay acknowledgements require the submitted numeric ID", async () => {
    for (const admissionKind of ["new", "replay"]) {
        const harness = makeHarness({native: message => message.subject === "getLatestConfiguration"
            ? {id: message.id, state: snapshot()}
            : {id: message.id + 1, admissionKind, approvalRequired: true, requestToken, state: snapshot()}});
        assert.equal(await harness.dispatch(manualSwitchIntent()), undefined);
        assert.equal(harness.popupCalls.length, 0);
    }
});

test("manual-switch completion draining is bounded and requires an acknowledged result", async () => {
    for (const failure of ["unavailable", "acknowledgement", "coalesced"]) {
        let admissions = 0;
        const harness = makeHarness({
            acknowledgeResponse: message => failure === "acknowledgement"
                ? undefined : {id: message.id, acknowledged: true},
            native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
                if (message.subject === "confirmResponse") {
                    return failure !== "unavailable" ? {id: message.id, ready: true} : {id: message.id, unavailable: true};
                }
                admissions += 1;
                return {id: 19, admissionKind: "coalesced", approvalRequired: false, requestToken, state: snapshot()};
            },
        });
        assert.equal(await harness.dispatch(manualSwitchIntent()), undefined);
        assert.equal(admissions, failure === "coalesced" ? 2 : 1);
        assert.equal(harness.popupCalls.length, 0);
    }
});

test("coalesced manual handles reject malformed replies and other native origin contexts", async () => {
    for (const change of [{id: "19"}, {id: 1.5}, {id: Number.MAX_SAFE_INTEGER + 1},
        {requestToken: "malformed"}, {admissionKind: "new", approvalRequired: 1}, {extra: true},
        {configurationKey: "https://other.example"}, {state: {...snapshot(), context: "b".repeat(64)}},
        {state: {...snapshot(), revisions: {ethereum: -1, solana: 0}}}]) {
        const harness = makeHarness({native: message => message.subject === "getLatestConfiguration"
            ? {id: message.id, state: snapshot()}
            : {id: 19, admissionKind: "coalesced", approvalRequired: true, requestToken, state: snapshot(), ...change}});
        assert.equal(await harness.dispatch(manualSwitchIntent()), undefined);
        assert.equal(harness.popupCalls.length, 0);
    }
});

test("ordinary dapp admission still requires the exact request ID", async () => {
    const harness = makeHarness({native: () => ({id: 19, admissionKind: "coalesced", approvalRequired: true, requestToken, state: snapshot()})});
    assert.equal(await harness.dispatch(request(7)), undefined);
    assert.equal(harness.popupCalls.length, 0);
});

test("toolbar reports changed authority without readmitting or opening the generic wallet", async () => {
    const initial = snapshot({revisions: {ethereum: 3, solana: 4}});
    const current = snapshot({revisions: {ethereum: 4, solana: 4}});
    const admissions = [];
    const harness = makeHarness({configuredPopup: false, dateNow: () => 1_700_000_000_000,
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: initial}; }
            if (message.subject === "openApp") { return {id: message.id, opened: true}; }
            assert.equal(message.name, "switchAccount");
            admissions.push(message);
            return manualSwitchDenial(message.id, current);
        },
    });
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    assert.equal(admissions.length, 1);
    assert.equal(admissions[0].admissionDeadline, admissionDeadline);
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject || value.message.name), [
        "getLatestConfiguration", "switchAccount",
    ]);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: "!"});
});

test("toolbar waits for native launch overhead beyond the five-second native launch budget", async () => {
    const timers = new Map;
    let nextTimer = 0;
    const schedule = (callback, delay) => {
        const id = ++nextTimer;
        timers.set(id, {callback, delay});
        return id;
    };
    const harness = makeHarness({
        configuredPopup: false,
        scheduleTimeout: schedule,
        cancelTimeout: id => timers.delete(id),
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "showApproval") { return {id: message.id, opened: true}; }
            return new Promise(resolve => schedule(() => resolve({
                id: message.id, requestToken, approvalRequired: true, state: snapshot(), admissionKind: "new",
            }), 6_000));
        },
    });
    const pending = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    const [id, timer] = [...timers].sort((left, right) => left[1].delay - right[1].delay)[0];
    timers.delete(id);
    timer.callback();
    await pending;
    assert.deepEqual(harness.nativeMessages.map(value => value.message.subject || value.message.name), [
        "getLatestConfiguration", "switchAccount", "showApproval",
    ]);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
    await settle();
    assert.equal(timers.size, 0);
});

test("toolbar retries failed presentation using the exact admitted handle", async () => {
    for (const firstResponse of [message => ({id: message.id, opened: false}),
        () => { throw new Error("lost presentation reply"); },
        message => ({id: message.id + 1, opened: true}),
        message => ({id: message.id + 1, pending: true}),
        message => ({id: message.id, ready: true, opened: false})]) {
        const presentations = [];
        const harness = makeHarness({configuredPopup: false, native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "showApproval") {
                presentations.push(clone(message));
                return presentations.length === 1 ? firstResponse(message) : {id: message.id, opened: true};
            }
            assert.equal(message.name, "switchAccount");
            return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
        }});
        await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
        assert.equal(presentations.length, 2);
        assert.deepEqual(presentations[0], presentations[1]);
        assert.equal(harness.nativeMessages.filter(value => value.message.name === "switchAccount").length, 1);
        assert.equal(harness.nativeMessages.some(value => value.message.subject === "openApp"), false);
        assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
    }
});

test("toolbar presentation accepts an exact request already executing or completed", async () => {
    for (const status of ["pending", "ready"]) {
        for (const completionAvailable of [true, false]) {
            let completed = null;
            const harness = makeHarness({configuredPopup: false,
                recoveryNative: message => recoveryReply(message.id, {manual: completed && completionAvailable ? [completed] : []}),
                acknowledgeResponse: message => { completed = null; return {id: message.id, acknowledged: true}; },
                native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
                if (message.subject === "showApproval") {
                    if (status === "ready") { completed = {...manualCompletion, id: message.id}; }
                    return {id: message.id, [status]: true};
                }
                if (message.subject === "confirmResponse") {
                    return completionAvailable ? {id: message.id, ready: true} : {id: message.id, unavailable: true};
                }
                assert.equal(message.name, "switchAccount");
                return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
            }});
            await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
            await settle();
            assert.equal(harness.nativeMessages.filter(value => value.message.subject === "showApproval").length, 1);
            assert.equal(harness.nativeMessages.some(value => value.message.subject === "acknowledgeResponse"), status === "ready" && completionAvailable);
            assert.equal(harness.nativeMessages.some(value => value.message.subject === "openApp"), false);
            assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
        }
    }
});

test("toolbar reports exhausted presentation failure per tab and a subsequent click clears it", async () => {
    let opened = false;
    const harness = makeHarness({configuredPopup: false,
        localizedMessages: {toolbar_switch_failed: "Could not switch. Retry."},
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "showApproval") { return {id: message.id, opened}; }
            assert.equal(message.name, "switchAccount");
            return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
        },
    });
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    assert.equal(harness.nativeMessages.filter(value => value.message.subject === "showApproval").length, 2);
    assert.equal(harness.nativeMessages.some(value => value.message.subject === "openApp"), false);
    assert.deepEqual(harness.badgeDetails.filter(value => value.tabId === 3).at(-1), {tabId: 3, text: "!"});
    assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: "Could not switch. Retry."});
    await harness.fireAlarm();
    await harness.startup();
    await settle();
    assert.deepEqual(harness.badgeDetails.filter(value => value.tabId === 3).at(-1), {tabId: 3, text: "!"});
    opened = true;
    const nextClick = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
    assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: null});
    await nextClick;
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
});

test("toolbar opens a fresh selection after cancellation while the old presentation reply is delayed", async () => {
    const admissions = [];
    const presentations = [];
    let finishOldPresentation;
    const harness = makeHarness({configuredPopup: false, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        if (message.subject === "showApproval") {
            presentations.push(clone(message));
            if (presentations.length === 1) {
                return new Promise(resolve => { finishOldPresentation = () => resolve({id: message.id, ready: true}); });
            }
            return {id: message.id, opened: true};
        }
        if (message.subject === "confirmResponse") {
            return {id: message.id, ready: true};
        }
        assert.equal(message.name, "switchAccount");
        admissions.push(clone(message));
        return admissions.length === 2
            ? {id: admissions[0].id, admissionKind: "coalesced", approvalRequired: false, requestToken, state: snapshot()}
            : {id: message.id, admissionKind: "new", approvalRequired: true,
                requestToken: admissions.length === 1 ? requestToken : "123e4567-e89b-12d3-a456-426614174001", state: snapshot()};
    }});
    const first = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    assert.equal(presentations.length, 1);
    const second = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    assert.equal(admissions.length, 3);
    assert.equal(presentations.length, 2);
    assert.notEqual(presentations[0].requestToken, presentations[1].requestToken);
    await second;
    const badges = clone(harness.badgeDetails);
    finishOldPresentation();
    await first;
    assert.deepEqual(harness.badgeDetails, badges);
});

test("a newer toolbar click ignores the old intent's late failure", async () => {
    let finishOldAdmission;
    const harness = makeHarness({configuredPopup: false, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        if (message.subject === "showApproval") { return {id: message.id, opened: true}; }
        if (message.configurationKey === "https://old.example") {
            return new Promise(resolve => { finishOldAdmission = () => resolve(undefined); });
        }
        return {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: snapshot()};
    }});
    const old = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://old.example"})');
    await settle();
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://new.example"})');
    assert.equal(harness.nativeMessages.filter(value => value.message.name === "switchAccount").length, 2);
    const badges = harness.badgeDetails.filter(value => value.tabId === 3);
    assert.deepEqual(badges.at(-1), {tabId: 3, text: null});
    finishOldAdmission();
    await old;
    assert.deepEqual(harness.badgeDetails.filter(value => value.tabId === 3), badges);
});

for (const [name, update, invalidates] of [
    ["URL navigation", harness => harness.updateTab(3, {url: "https://new.example"}), true],
    ["same-URL reload", harness => harness.updateTab(3, {status: "loading"}), true],
    ["same-URL reload with URL metadata", harness => harness.updateTab(3, {status: "loading", url: "https://old.example"}), true],
    ["same-URL permission update", harness => harness.updateTab(3, {url: "https://old.example", title: "Dapp"}), false],
    ["tab removal", harness => harness.removeTab(3), true],
    ["title update", harness => harness.updateTab(3, {title: "Updated title"}), false],
    ["another tab navigating", harness => harness.updateTab(4, {url: "https://new.example"}), false],
]) {
    test(`toolbar late failure after ${name}`, async () => {
        let finishAdmission;
        const harness = makeHarness({configuredPopup: false, native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            return new Promise(resolve => { finishAdmission = () => resolve(undefined); });
        }});
        const pending = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://old.example"})');
        await settle();
        update(harness);
        const badges = clone(harness.badgeDetails);
        const titles = clone(harness.titles);
        finishAdmission();
        await pending;
        if (invalidates) {
            assert.deepEqual(harness.badgeDetails, badges);
            assert.deepEqual(harness.titles, titles);
        } else {
            assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: "!"});
            assert.deepEqual(harness.titles.at(-1), {tabId: 3, title: "Unable to switch accounts. Click to try again."});
        }
    });
}

test("manual-switch changed authority requires an explicit new intent", async () => {
    const initial = snapshot();
    const current = snapshot({revisions: {ethereum: 1, solana: 0}});
    const admissions = [];
    let reads = 0;
    const harness = makeHarness({tabs: [{id: 3, incognito: false, url: "https://wallet.example/dapp"}],
        recoveryNative: message => recoveryReply(message.id),
        native: message => {
            if (message.subject === "getLatestConfiguration") {
                return {id: message.id, state: ++reads === 1 ? initial : current};
            }
            assert.equal(message.name, "switchAccount");
            admissions.push(message);
            return admissions.length === 1 ? manualSwitchDenial(message.id, current)
                : {id: message.id, admissionKind: "new", approvalRequired: true, requestToken, state: current};
        },
    });
    const response = await harness.dispatch(manualSwitchIntent());
    assert.deepEqual(clone(response), {kind: "error", message: "Authorization changed while the request was pending"});
    assert.equal(admissions.length, 1);
    assert.equal(harness.popupCalls.length, 0);
    assert.ok(harness.tabMessages.some(value => value.message.subject === "configurationInvalidated"));

    const retried = await harness.dispatch(manualSwitchIntent());
    assert.equal(admissions.length, 2);
    assert.equal(reads, 2);
    assert.notEqual(admissions[0].enqueueAttempt, admissions[1].enqueueAttempt);
    assert.deepEqual(clone(admissions[1].authority), {context: current.context, revisions: current.revisions});
    assert.deepEqual(clone(retried), switchAccepted);
});

test("manual-switch admission never retries ambiguous or unrelated terminal replies", async () => {
    const initial = snapshot({revisions: {ethereum: 3, solana: 4}});
    const current = snapshot({revisions: {ethereum: 4, solana: 4}});
    const variants = [
        response => undefined,
        response => ({...response, extra: true}),
        response => ({...response, id: response.id + 1}),
        response => ({...response, response: {...response.response, id: response.id + 1}}),
        response => ({...response, state: {...current, context: "b".repeat(64)}}),
        response => ({...response, state: initial}),
        response => ({...response, state: snapshot({revisions: {ethereum: 4, solana: 3}})}),
        response => ({...response, response: {...response.response, name: "requestAccounts", provider: "ethereum"}}),
        response => ({...response, response: {...response.response, error: {code: 4001, message: "Canceled"}}}),
        response => response.response,
        () => { throw new Error("Native transport failed"); },
    ];
    for (const variant of variants) {
        let admissions = 0;
        const harness = makeHarness({native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: initial}; }
            admissions += 1;
            return variant(manualSwitchDenial(message.id, current));
        }});
        await harness.dispatch(manualSwitchIntent());
        assert.equal(admissions, 1);
        assert.equal(harness.popupCalls.length, 0);
    }
});

test("manual-switch transport timeout does not retry admission", async () => {
    const admissions = [];
    const harness = makeHarness({native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        admissions.push(clone(message));
        return new Promise(() => {});
    }});
    const pending = harness.dispatch(manualSwitchIntent());
    await settle();
    assert.equal(await harness.runTimer(15000), true);
    assert.equal(await pending, undefined);
    assert.equal(admissions.length, 1);
});

test("a lost coalesced reply cannot reopen a canceled selector without another click", async () => {
    const admissions = [];
    let retained;
    let completed = false;
    let openedSelections = 0;
    let loseCoalescedReply;
    const harness = makeHarness({configuredPopup: false,
        recoveryNative: message => recoveryReply(message.id),
        acknowledgeResponse: message => {
            retained = null;
            return {id: message.id, acknowledged: true};
        },
        native: message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
            if (message.subject === "showApproval") { return {id: message.id, opened: true}; }
            if (message.subject === "confirmResponse") {
                return {id: message.id, ready: true};
            }
            assert.equal(message.name, "switchAccount");
            admissions.push(clone(message));
            if (!retained) {
                openedSelections += 1;
                completed = false;
                retained = {id: message.id, requestToken: openedSelections === 1
                    ? requestToken : "123e4567-e89b-12d3-a456-426614174001"};
                return {...retained, admissionKind: "new", approvalRequired: true, state: snapshot()};
            }
            if (admissions.length === 2) {
                return new Promise((_, reject) => { loseCoalescedReply = () => {
                    completed = true;
                    reject(new Error("Lost coalesced reply after cancellation"));
                }; });
            }
            return {...retained, admissionKind: "coalesced", approvalRequired: !completed, state: snapshot()};
        },
    });
    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    const second = harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    await settle();
    loseCoalescedReply();
    await second;
    assert.equal(admissions.length, 2);
    assert.equal(openedSelections, 1);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: "!"});

    await harness.read('handleToolbarClick({id: 3, incognito: false, url: "https://wallet.example/dapp"})');
    assert.equal(admissions.length, 4);
    assert.equal(openedSelections, 2);
    assert.deepEqual(harness.badgeDetails.at(-1), {tabId: 3, text: null});
});

test("manual-switch changed authority is terminal even at its deadline", async () => {
    let now = 1_700_000_000_000;
    let admissions = 0;
    const harness = makeHarness({dateNow: () => now, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: snapshot()}; }
        admissions += 1;
        now = message.admissionDeadline;
        return manualSwitchDenial(message.id, snapshot({revisions: {ethereum: 1, solana: 0}}));
    }});
    const response = await harness.dispatch(manualSwitchIntent());
    assert.deepEqual(clone(response), {kind: "error", message: "Authorization changed while the request was pending"});
    assert.equal(admissions, 1);
});

for (const sequence of [
    ["stale"],
    ["completed", "stale"],
    ["completed", "accepted"],
    ["completed", "completed"],
]) {
    test(`manual-switch permits only one completion readmission: ${sequence.join(", ")}`, async () => {
        let state = snapshot();
        const admissions = [];
        let drains = 0;
        const harness = makeHarness({dateNow: () => 1_700_000_000_000,
            recoveryNative: message => recoveryReply(message.id),
            native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
                if (message.subject === "confirmResponse") {
                    drains += 1;
                    return {id: message.id, ready: true};
                }
                assert.equal(message.name, "switchAccount");
                admissions.push(message);
                const step = sequence[admissions.length - 1];
                assert.ok(step, "No additional admission is allowed");
                if (step === "stale") {
                    state = snapshot({revisions: {ethereum: state.revisions.ethereum + 1, solana: 0}});
                    return manualSwitchDenial(message.id, state);
                }
                return {id: step === "completed" ? 19 : message.id,
                    admissionKind: step === "completed" ? "coalesced" : "new", approvalRequired: step === "accepted", requestToken, state};
            },
        });
        const response = await harness.dispatch(manualSwitchIntent());
        assert.equal(admissions.length, sequence.length);
        assert.equal(new Set(admissions.map(value => value.id)).size, sequence.length);
        assert.equal(new Set(admissions.map(value => value.enqueueAttempt)).size, sequence.length);
        assert.ok(admissions.every(value => value.admissionDeadline === admissionDeadline));
        assert.equal(drains, sequence[0] === "completed" ? 1 : 0);
        assert.equal(harness.nativeMessages.filter(value => value.message.subject === "acknowledgeResponse").length, drains);
        if (sequence.at(-1) === "accepted") {
            assert.deepEqual(clone(response), switchAccepted);
            assert.equal(harness.popupCalls.length, 1);
        } else if (sequence.at(-1) === "stale") {
            assert.deepEqual(clone(response), {kind: "error", message: "Authorization changed while the request was pending"});
        } else {
            assert.equal(response, undefined);
        }
    });
}

test("manual-switch completion refresh cannot extend an expired admission deadline", async () => {
    let now = 1_700_000_000_000;
    let reads = 0;
    let admissions = 0;
    const harness = makeHarness({dateNow: () => now, native: message => {
        if (message.subject === "getLatestConfiguration") {
            reads += 1;
            if (reads === 2) { now = admissionDeadline; }
            return {id: message.id, state: snapshot()};
        }
        if (message.subject === "confirmResponse") {
            return {id: message.id, ready: true};
        }
        admissions += 1;
        return {id: 19, admissionKind: "coalesced", approvalRequired: false, requestToken, state: snapshot()};
    }});
    assert.equal(await harness.dispatch(manualSwitchIntent()), undefined);
    assert.equal(admissions, 1);
    assert.equal(reads, 2);
});

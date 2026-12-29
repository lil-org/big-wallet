import assert from "node:assert/strict";
import test from "node:test";
import vm from "node:vm";
import {BrowserLifecycle, idleRecovery, nativeSiteContext} from "../../Scripts/approval_lifecycle/browser.mjs";
import {LifecycleFailure, Scheduler} from "../../Scripts/approval_lifecycle/scheduler.mjs";
import {deferred, nativeAdmissionRejection, notificationFixture, popupQueueSnapshot} from "./test_helpers.mjs";
import {createRequire} from "node:module";

const require = createRequire(new URL("../Inpage Provider/package.json", import.meta.url));
const base58Module = require("bs58");
const base58 = base58Module.default || base58Module;

const state = {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null};
function bootstrap(message) {
    if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
    if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
    throw new Error(`Unexpected bootstrap command ${message.subject}`);
}

for (const reverseContentScripts of [false, true]) {
    const order = reverseContentScripts ? "MAIN first" : "isolated first";
    test(`document start installs both providers once and serves an immediate request with ${order}`, async () => {
        const scheduler = new Scheduler;
        const native = [];
        const browser = new BrowserLifecycle({scheduler, reverseContentScripts,
            native: async message => { native.push(message); return bootstrap(message); }});
        try {
            const tab = browser.openTab();
            const {contentContext, contentWindow, pageContext, pageWindow} = tab.document;
            assert.notEqual(pageWindow, contentWindow);
            assert.equal(pageWindow.ethereum.isBigWallet, true);
            assert.equal(pageWindow.solana.isBigWallet, true);
            assert.equal(contentWindow.ethereum, undefined);
            assert.equal(pageContext.browser, undefined);
            assert.equal(pageContext.bigWalletDocumentSession, undefined);
            const announced = [];
            pageWindow.addEventListener("eip6963:announceProvider", event => announced.push(event.detail));
            pageWindow.dispatchEvent(new pageContext.Event("eip6963:requestProvider"));
            assert.equal(announced.length, 1);
            assert.equal(announced[0].provider, pageWindow.ethereum);
            assert.equal(announced[0].info.rdns, "org.lil.wallet");
            const operation = browser.request(tab.id, "ethereum", {method: "eth_chainId"});
            pageWindow.dispatchEvent(new pageContext.CustomEvent("big-wallet:provider-ready", {detail: 1}));
            assert.equal(contentContext.bigWalletProviderGeneration, operation.providerGeneration);
            await scheduler.until(() => operation.status !== "pending");
            browser.check();
            assert.equal(operation.result, "0x1");
            assert.equal(pageWindow.navigator.wallets.length, 1);
            assert.equal(native.filter(message => message.subject === "getLatestConfiguration").length, 1);
            const configuration = native.find(message => message.subject === "getLatestConfiguration");
            assert.deepEqual(configuration.__bwContext, nativeSiteContext(tab));
            assert.equal(configuration.configurationKey, new URL(tab.url).origin);
        } finally { browser.close(); }
    });

    for (const [restart, options] of [
        ["isolated only", {includeMain: false}],
        ["MAIN first", {mainFirst: true}],
        ["isolated first", {mainFirst: false}],
    ]) {
        test(`same-document bridge restart preserves both providers (initially ${order}, restart ${restart})`, async () => {
            const scheduler = new Scheduler;
            const reads = [];
            let current = state;
            const browser = new BrowserLifecycle({scheduler, reverseContentScripts, native: message => {
                if (message.subject !== "getLatestConfiguration") { return bootstrap(message); }
                reads.push(message.__bwContext);
                return {id: message.id, state: current};
            }});
            try {
                const tab = browser.openTab();
                await scheduler.until(() => browser.configurationReady(tab.id, current));
                const {contentContext: previous, pageWindow} = tab.document;
                const {ethereum, solana} = pageWindow;
                const pending = browser.request(tab.id, "ethereum", {method: "eth_blockNumber"});
                current = {...state, revisions: {ethereum: 1, solana: 1},
                    ethereum: {address: "0x" + "1".repeat(40), chainId: "0x539"},
                    solana: {publicKey: base58.encode(Buffer.alloc(32, 1))}};

                browser.startContent(tab.id, options);
                const {contentContext} = tab.document;
                assert.notEqual(contentContext.bigWalletDocumentSession, previous.bigWalletDocumentSession);
                assert.ok(contentContext.bigWalletProviderGenerationSerial > previous.bigWalletProviderGenerationSerial);
                assert.equal(typeof contentContext.bigWalletProviderGeneration, "string");
                assert.notEqual(contentContext.bigWalletProviderGeneration, previous.bigWalletProviderGeneration);
                assert.equal(pageWindow.bigWalletInpageProviderGenerationToken, contentContext.bigWalletProviderGeneration);
                assert.equal(pageWindow.ethereum, ethereum);
                assert.equal(pageWindow.solana, solana);
                assert.equal(pageWindow.navigator.wallets.length, 1);
                const chain = browser.request(tab.id, "ethereum", {method: "eth_chainId"});
                await scheduler.drain();
                browser.check();
                assert.equal(browser.configurationReady(tab.id, current), true);
                assert.equal(reads.length, 2);
                assert.deepEqual(reads[1], nativeSiteContext(tab));
                assert.equal(chain.result, current.ethereum.chainId);
                assert.equal(solana.publicKey.toBase58(), current.solana.publicKey);
                assert.equal(pending.status, "rejected");
                assert.equal(pending.error.code, 4900);
            } finally { browser.close(); }
        });
    }
}

test("worker recovery maintains the active profile and wakes only documents from completed origins", async () => {
    const scheduler = new Scheduler();
    const native = [];
    const trace = [];
    const origin = "https://wallet.example";
    let active = false;
    const browser = new BrowserLifecycle({scheduler, trace: event => trace.push(event), native: message => {
        native.push(message);
        if (message.subject === "getRecoveryRequests") { return {...idleRecovery(message), active}; }
        if (message.subject === "maintainProfile") { return {...idleRecovery(message), completedOrigins: [origin]}; }
        return bootstrap(message);
    }});
    try {
        const first = browser.openTab();
        const other = browser.openTab({url: "https://other.example/"});
        await scheduler.until(() => [first, other].every(tab => browser.configurationReady(tab.id, state)));
        await scheduler.drain();
        native.length = trace.length = 0;
        active = true;
        browser.wake();
        await scheduler.drain();
        browser.check();
        assert.deepEqual(native.map(message => message.subject), ["getRecoveryRequests", "maintainProfile"]);
        const wakeups = trace.filter(event => event.channel === "tab" && event.phase === "request");
        assert.deepEqual(wakeups.map(event => event.message), [{
            subject: "responsesReady", configurationKey: origin, workflowVersion: 5,
        }]);
    } finally { browser.close(); }
});

test("a tab that exhausted its local configuration reads recovers the revocation on the next alarm", async () => {
    const scheduler = new Scheduler();
    const outbox = notificationFixture([], bootstrap);
    const address = "0x" + "1".repeat(40);
    let current = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    let busy = false;
    let rejected = 0;
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") {
            if (busy) {
                rejected++;
                return nativeAdmissionRejection(message.id);
            }
            return {id: message.id, state: current};
        }
        if (message.subject === "getRecoveryRequests") { return outbox.recoveryNative(message); }
        return outbox.native(message);
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        await scheduler.drain();
        const provider = tab.document.pageWindow.ethereum;
        assert.equal(provider.selectedAddress, address);
        current = {...state, revisions: {ethereum: 2, solana: 0}};
        const token = outbox.enqueue({configurationKey: new URL(tab.url).origin});
        busy = true;
        browser.wake();
        await scheduler.drain();
        await scheduler.advance(1000);
        await scheduler.advance(5000);
        assert.equal(rejected, 3);
        assert.deepEqual(outbox.acknowledged, []);
        assert.deepEqual(outbox.attempts, [token]);
        busy = false;
        await scheduler.advance(54_000);
        browser.wake();
        await scheduler.drain();
        browser.check();
        assert.equal(provider.selectedAddress, null);
        assert.deepEqual(outbox.attempts, [token, token]);
        assert.deepEqual(outbox.acknowledged, [token]);
    } finally { browser.close(); }
});

test("revoking seventeen sites reaches the last tab in one wake without retrying the first failed delivery", async () => {
    const scheduler = new Scheduler();
    const outbox = notificationFixture([], bootstrap);
    const sites = Array.from({length: 17}, (_, index) => `https://site-${index}.example`);
    const address = "0x" + "1".repeat(40);
    let current = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject === "getRecoveryRequests") { return outbox.recoveryNative(message); }
        return outbox.native(message);
    }});
    try {
        const first = browser.openTab({url: sites[0] + "/dapp"});
        const last = browser.openTab({url: sites.at(-1) + "/dapp"});
        await scheduler.until(() => [first, last].every(tab => browser.configurationReady(tab.id, current)));
        await scheduler.drain();
        const send = browser.toContent.bind(browser);
        browser.toContent = (id, message, ...rest) => {
            if (id === first.id && message.subject === "configurationInvalidated") {
                return Promise.reject(new Error("Receiver unavailable"));
            }
            return send(id, message, ...rest);
        };
        current = {...state, revisions: {ethereum: 2, solana: 0}};
        const tokens = sites.map(configurationKey => outbox.enqueue({configurationKey}));
        browser.wake();
        await scheduler.drain();
        browser.check();
        assert.equal(browser.configurationReady(last.id, current), true);
        assert.equal(last.document.pageWindow.ethereum.selectedAddress, null);
        assert.equal(first.document.pageWindow.ethereum.selectedAddress, address);
        assert.deepEqual(outbox.attempts, tokens);
        assert.deepEqual([...outbox.pending.keys()], [sites[0]]);

        browser.toContent = send;
        await scheduler.advance(60_000);
        browser.wake();
        await scheduler.drain();
        browser.check();
        assert.equal(browser.configurationReady(first.id, current), true);
        assert.deepEqual(outbox.attempts, [...tokens, tokens[0]]);
        assert.equal(outbox.pending.size, 0);
    } finally { browser.close(); }
});

test("an acknowledged account switch still reaches the original document after a missed hint and worker restart", async () => {
    const scheduler = new Scheduler();
    const outbox = notificationFixture([], bootstrap);
    const switchItem = {id: 8, requestToken: "123e4567-e89b-42d3-a456-426614174000",
        configurationKey: "https://wallet.example"};
    const account = address => ({...state, ethereum: {address: "0x" + address.repeat(40), chainId: "0x1"},
        revisions: {ethereum: Number(address), solana: 0}});
    let current = account("1");
    let pending = false;
    const acknowledged = [];
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject === "getRecoveryRequests") {
            return {...outbox.recoveryNative(message), manual: pending ? [switchItem] : []};
        }
        if (message.subject === "acknowledgeResponse") {
            acknowledged.push(message.requestToken);
            pending = false;
            return {id: message.id, acknowledged: true};
        }
        return outbox.native(message);
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        await scheduler.drain();
        const provider = tab.document.pageWindow.ethereum;
        const original = provider.selectedAddress;
        current = account("2");
        pending = true;
        const notification = outbox.enqueue({configurationKey: switchItem.configurationKey});
        browser.addFault({channel: "tab", subject: "configurationInvalidated", action: "drop"});
        browser.wake();
        await scheduler.drain();
        await scheduler.advance(1000);
        assert.equal(browser.faults.length, 0);
        assert.equal(provider.selectedAddress, original);
        assert.deepEqual(acknowledged, [switchItem.requestToken]);
        assert.deepEqual(outbox.attempts, [notification]);
        assert.deepEqual(outbox.acknowledged, []);
        browser.restartWorker();
        await scheduler.drain();
        browser.check();
        assert.equal(provider.selectedAddress, current.ethereum.address);
        assert.deepEqual(acknowledged, [switchItem.requestToken]);
        assert.deepEqual(outbox.attempts, [notification, notification]);
        assert.deepEqual(outbox.acknowledged, [notification]);
        assert.equal(tab.profile.storage.size, 0);
    } finally { browser.close(); }
});

function popupCompletion({initial, name, result}) {
    const scheduler = new Scheduler();
    const outbox = notificationFixture([], bootstrap);
    const item = {requestToken: "123e4567-e89b-42d3-a456-426614174000", configurationKey: "https://wallet.example"};
    let current = initial, ready = false, acknowledged = false, released = false;
    const deliveries = [];
    const browser = new BrowserLifecycle({scheduler, mode: "popup", native: message => {
        const {id, subject} = message;
        if (!subject) {
            item.id = id;
            return {id, requestToken: item.requestToken, admissionKind: "new", approvalRequired: true, state: initial};
        }
        const active = !ready && item.id !== undefined;
        const completed = ready && !acknowledged && !released;
        if (subject === "getLatestConfiguration") { return {id, state: current}; }
        if (subject === "getRecoveryRequests" || subject === "maintainProfile") {
            return {...outbox.recoveryNative(message), active, completedOrigins: completed ? [item.configurationKey] : []};
        }
        if (subject === "getPendingRequests") {
            return popupQueueSnapshot(active ? [item] : [], completed ? [item] : []);
        }
        if (subject === "getApprovalState") { return {status: "ok", approval: {id, state: "working", actions: []}}; }
        if (subject === "applyCompletedResponses") {
            assert.deepEqual(message.items, [item]);
            deliveries.push(message.__bwContext.source);
            acknowledged = true;
            return {id, results: [{requestToken: item.requestToken, status: "applied"}]};
        }
        if (subject === "pollResponse") {
            if (!ready) { return {id, pending: true}; }
            deliveries.push("polled");
            return {id, state: current, response: {
                id, provider: "ethereum", name, kind: "result", approvalCommitted: true, result,
            }};
        }
        if (subject === "acknowledgeResponse") {
            deliveries.push(message.__bwContext.source);
            acknowledged = true;
            return {id, acknowledged: true};
        }
        if (subject === "releaseResponse") {
            deliveries.push("released");
            released = true;
            return {id, acknowledged: true};
        }
        return outbox.native(message);
    }});
    function complete(updatedConfiguration) {
        ready = true;
        if (updatedConfiguration) {
            current = updatedConfiguration;
            return outbox.enqueue({configurationKey: item.configurationKey});
        }
    }
    return {browser, scheduler, outbox, deliveries, complete};
}

test("popup confirmation wakes the document for a signature before its next poll without a configuration change", async () => {
    const address = "0x" + "1".repeat(40);
    const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const signature = "0x" + "11".repeat(65);
    const {browser, scheduler, deliveries, complete, outbox} = popupCompletion({
        initial: connected, name: "signPersonalMessage", result: signature,
    });
    try {
        const owner = browser.openTab();
        await scheduler.until(() => browser.configurationReady(owner.id, connected));
        const operation = browser.request(owner.id, "ethereum", {method: "personal_sign", params: ["0x01", address]});
        await scheduler.drain();
        browser.closePopup();
        await scheduler.advance(100);
        assert.equal(operation.status, "pending");
        complete();
        await browser.openPopup();
        await scheduler.drain();
        browser.check();
        assert.equal(operation.status, "fulfilled");
        assert.equal(operation.result, signature);
        assert.deepEqual(deliveries, ["popup", "polled", "site", "released"]);
        await scheduler.advance(1000);
        browser.check();
        assert.deepEqual(deliveries, ["popup", "polled", "site", "released"]);
        assert.deepEqual(outbox.attempts, []);
    } finally { browser.close(); }
});

test("a grant reaches a second document after the popup confirms and the owner releases its response", async () => {
    const address = "0x" + "1".repeat(40);
    const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const {browser, scheduler, deliveries, complete, outbox} = popupCompletion({
        initial: state, name: "requestAccounts", result: [address],
    });
    try {
        const owner = browser.openTab();
        const sibling = browser.openTab({url: "https://wallet.example/other"});
        await scheduler.until(() => [owner, sibling].every(tab => browser.configurationReady(tab.id, state)));
        const operation = browser.request(owner.id, "ethereum", {method: "eth_requestAccounts"});
        await scheduler.drain();
        browser.closePopup();
        await scheduler.advance(500);
        assert.equal(operation.status, "pending");
        const send = browser.toContent.bind(browser);
        let unreachable = true;
        let missed = 0;
        browser.toContent = (id, message, ...rest) => {
            if (unreachable && id === sibling.id && message.subject === "configurationInvalidated") {
                missed++;
                return new Promise(() => {});
            }
            return send(id, message, ...rest);
        };
        const token = complete(connected);
        await browser.openPopup();
        await scheduler.drain();
        browser.check();
        assert.equal(missed, 1);
        assert.equal(operation.status, "fulfilled");
        assert.deepEqual(deliveries, ["popup", "polled", "site", "released"]);
        assert.equal(browser.configurationReady(owner.id, connected), true);
        assert.equal(sibling.document.pageWindow.ethereum.selectedAddress, null);
        await scheduler.advance(1000);
        assert.deepEqual(outbox.attempts, [token]);
        assert.deepEqual(outbox.acknowledged, []);
        unreachable = false;
        browser.wake();
        await scheduler.drain();
        browser.check();
        assert.equal(browser.configurationReady(sibling.id, connected), true);
        assert.deepEqual(outbox.attempts, [token, token]);
        assert.deepEqual(outbox.acknowledged, [token]);
        assert.deepEqual(deliveries, ["popup", "polled", "site", "released"]);
        assert.equal(owner.profile.storage.size, 0);
    } finally { browser.close(); }
});

test("unreachable tabs cannot stall popup completion batches or reset the native retry budget", async () => {
    const scheduler = new Scheduler();
    const outbox = notificationFixture([], bootstrap);
    const sites = ["https://wallet.example", "https://other.example"];
    const outstanding = [];
    const acknowledged = [];
    const batchSizes = [];
    const appliedSizes = [];
    const browser = new BrowserLifecycle({scheduler, mode: "popup", native: message => {
        const {id, subject} = message;
        if (subject === "getRecoveryRequests") {
            return {...outbox.recoveryNative(message), completedOrigins: [...new Set(outstanding.map(item => item.configurationKey))]};
        }
        if (subject === "getPendingRequests") {
            const completedResponses = outstanding.slice(0, 16);
            batchSizes.push(completedResponses.length);
            return popupQueueSnapshot([], completedResponses);
        }
        if (subject === "applyCompletedResponses") {
            assert.deepEqual(message.items, outstanding.splice(0, 16));
            appliedSizes.push(message.items.length);
            acknowledged.push(...message.items.map(item => item.id));
            return {id, results: message.items.map(({requestToken}) => ({requestToken, status: "applied"}))};
        }
        return outbox.native(message);
    }});
    try {
        const tabs = sites.map(site => browser.openTab({url: site + "/dapp"}));
        await scheduler.until(() => tabs.every(tab => browser.configurationReady(tab.id, state)));
        await scheduler.drain();
        const ids = Array.from({length: 18}, (_, index) => index + 1);
        for (const id of ids) {
            outstanding.push({id, configurationKey: sites[id % 2],
                requestToken: "123e4567-e89b-42d3-a456-" + String(id).padStart(12, "0")});
        }
        const tokens = sites.map(configurationKey => outbox.enqueue({configurationKey}));
        const sends = [];
        browser.toContent = (id, message) => {
            if (message.subject === "configurationInvalidated") { sends.push(message.configurationKey); }
            return new Promise(() => {});
        };
        browser.wake();
        await scheduler.drain();
        const popup = await browser.openPopup();
        await scheduler.drain();
        browser.check();
        assert.deepEqual(batchSizes, [16, 2, 0]);
        assert.deepEqual(appliedSizes, [16, 2]);
        assert.deepEqual(acknowledged, ids);
        assert.deepEqual(sends, sites);
        assert.equal(browser.popupQueueIdleAndEmpty(), true);
        assert.equal(popup.harness.get("idle-switch-account").disabled, false);
        assert.equal(browser.popupQueueRefreshAvailable(), false);
        for (let index = 0; index < 4; index++) {
            browser.restartWorker();
            await scheduler.drain();
        }
        browser.check();
        assert.deepEqual(outbox.attempts, [...tokens, ...tokens, ...tokens]);
        assert.deepEqual(outbox.acknowledged, []);
        assert.deepEqual(sends, [...sites, ...sites, ...sites]);
        assert.deepEqual(acknowledged, ids);
        assert.equal(tabs[0].profile.storage.size, 0);
    } finally { browser.close(); }
});

test("only a document that receives an ordinary result asks native storage to release it", async () => {
    const scheduler = new Scheduler();
    const messages = [];
    const trace = [];
    const requestToken = "123e4567-e89b-42d3-a456-426614174000";
    const browser = new BrowserLifecycle({scheduler, trace: event => trace.push(event), native: message => {
        const {id, subject} = message;
        if (!subject) { return {id, requestToken, admissionKind: "new", approvalRequired: false, state}; }
        if (["pollResponse", "acknowledgeResponse", "releaseResponse"].includes(subject)) {
            messages.push(message);
            if (subject === "pollResponse") {
                return {id, state, response: {id, kind: "error", name: "requestAccounts", provider: "ethereum",
                    approvalCommitted: false, authorizationFailure: false, error: {code: 4001, message: "Rejected"}}};
            }
            return {id, acknowledged: true};
        }
        return bootstrap(message);
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, state));
        const request = browser.request(tab.id, "ethereum", {method: "eth_requestAccounts"});
        await scheduler.until(() => request.status !== "pending" && messages.some(message => message.subject === "releaseResponse"),
            {advance: true});
        browser.check();
        assert.equal(request.error.code, 4001);
        assert.deepEqual(messages.map(message => message.subject), ["pollResponse", "acknowledgeResponse", "releaseResponse"]);
        for (const message of messages) {
            assert.equal(message.requestToken, requestToken);
            assert.deepEqual(message.__bwContext, nativeSiteContext(tab));
        }
        const posted = trace.findIndex(event => event.channel === "page" && event.message.response?.kind === "error");
        const released = trace.findIndex(event => event.channel === "runtime" && event.message.subject === "releaseResponse");
        assert.ok(posted >= 0 && released > posted);
    } finally { browser.close(); }
});

test("a full profile settles connection requests without retrying or retaining page slots", async () => {
    const scheduler = new Scheduler;
    const admissions = [];
    const error = {code: -32005, message: "Website limit reached", data: {reason: "origin_capacity", dispatched: false}};
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject) { return bootstrap(message); }
        admissions.push(message.id);
        return {id: message.id, name: message.name, provider: message.provider, kind: "error", error,
            authorizationFailure: false, approvalCommitted: false};
    }});
    try {
        const tab = browser.openTab();
        const requests = [browser.request(tab.id, "ethereum", {method: "eth_requestAccounts"}),
            browser.request(tab.id, "solana", {method: "connect"})];
        await scheduler.until(() => requests.every(request => request.status !== "pending"));
        browser.check();
        assert.equal(admissions.length, requests.length);
        for (const request of requests) {
            assert.equal(request.status, "rejected");
            assert.deepEqual(request.error, error);
            assert.ok(admissions.includes(request.wireID));
        }
        assert.equal(tab.document.contentContext.bigWalletRequests.size, 0);
    } finally { browser.close(); }
});

for (const kind of ["result", "error"]) {
    test(`an acknowledged transfer delivers its recovered ${kind} across a profile reset`, async () => {
        const scheduler = new Scheduler;
        const address = "0x" + "1".repeat(40);
        const hash = "0x" + "ab".repeat(32);
        const connected = {...state, ethereumNonceEpoch: "b".repeat(64), revisions: {ethereum: 1, solana: 1},
            ethereum: {address, chainId: "0x1"}, solana: {publicKey: base58.encode(Buffer.alloc(32, 1))}};
        const replacement = {...state, context: "c".repeat(64), ethereumNonceEpoch: "d".repeat(64),
            ethereum: {address: "", chainId: "0x2"}};
        const transferToken = "123e4567-e89b-42d3-a456-426614174000";
        const otherToken = "123e4567-e89b-42d3-a456-426614174001";
        const terminal = deferred();
        const freshConfiguration = deferred();
        let holdConfiguration = false;
        let current = connected;
        let admissions = 0;
        let transferPoll;
        const browser = new BrowserLifecycle({scheduler, native: message => {
            if (message.subject === "getLatestConfiguration") {
                const reply = {id: message.id, state: current};
                return holdConfiguration ? freshConfiguration.promise.then(() => reply) : reply;
            }
            if (message.subject === "pollResponse") {
                if (message.requestToken !== transferToken) { return {id: message.id, pending: true}; }
                transferPoll = message;
                return terminal.promise;
            }
            if (message.subject === "acknowledgeResponse") { return {id: message.id, missing: true}; }
            if (message.subject) { return bootstrap(message); }
            admissions += 1;
            return {id: message.id, requestToken: message.name === "signTransaction" ? transferToken : otherToken,
                admissionKind: "new", approvalRequired: true, state: current};
        }});
        try {
            const tab = browser.openTab();
            await scheduler.until(() => browser.configurationReady(tab.id, connected));
            const transfer = browser.request(tab.id, "ethereum", {method: "eth_sendTransaction", params: [{from: address, to: address, value: "0x1"}]});
            const other = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x01", address]});
            await scheduler.until(() => admissions === 2 && transferPoll !== undefined, {advance: true});
            current = replacement;
            if (kind === "result") {
                const invalidation = tab.profile.worker.context.browser.tabs.sendMessage(tab.id, {
                    subject: "configurationInvalidated", configurationKey: new URL(tab.url).origin, workflowVersion: 5,
                });
                await scheduler.drain();
                await invalidation;
                const accounts = browser.request(tab.id, "ethereum", {method: "eth_accounts"});
                await scheduler.until(() => accounts.status !== "pending");
                assert.deepEqual(accounts.result, []);
                assert.equal(tab.document.pageWindow.ethereum.selectedAddress, null);
                assert.equal(tab.document.pageWindow.ethereum.chainId, replacement.ethereum.chainId);
                assert.equal(tab.document.pageWindow.solana.publicKey, null);
                assert.equal(tab.document.contentContext.bigWalletProviderGeneration, transfer.providerGeneration);
                holdConfiguration = true;
            } else {
                browser.addFault({channel: "tab", phase: "request", subject: "configurationInvalidated", action: "delay", delay: 500});
            }
            assert.equal(transfer.status, "pending");

            const error = {code: -32603, message: "Transaction submission status is unknown.", data: {transactionHash: hash}};
            terminal.resolve({id: transferPoll.id, state: replacement, response: {id: transferPoll.id,
                provider: "ethereum", name: "signTransaction", approvalCommitted: true, kind,
                ...(kind === "result" ? {result: hash} : {error, authorizationFailure: false})}});
            if (holdConfiguration) {
                await scheduler.until(() => tab.document.contentContext.bigWalletProviderGeneration !== transfer.providerGeneration);
                assert.equal(tab.document.pageWindow.ethereum.selectedAddress, null);
                assert.equal(tab.document.pageWindow.ethereum.chainId, replacement.ethereum.chainId);
                assert.equal(tab.document.pageWindow.solana.publicKey, null);
                freshConfiguration.resolve();
            }
            await scheduler.until(() => browser.configurationReady(tab.id, replacement) && other.status !== "pending", {advance: true});
            browser.check();
            assert.notEqual(tab.document.contentContext.bigWalletProviderGeneration, transfer.providerGeneration);
            assert.equal(transfer.status, kind === "result" ? "fulfilled" : "rejected");
            if (kind === "result") { assert.equal(transfer.result, hash); }
            else { assert.deepEqual(transfer.error, error); }
            assert.equal(other.status, "rejected");
            assert.equal(admissions, 2);
        } finally { browser.close(); }
    });
}

test("a profile reset can recover a broadcast while expiry is busy", async () => {
    const scheduler = new Scheduler;
    const address = "0x" + "1".repeat(40);
    const initial = {...state, ethereumNonceEpoch: "b".repeat(64), ethereum: {address, chainId: "0x1"}};
    const replacement = {...state, context: "c".repeat(64), ethereumNonceEpoch: "d".repeat(64)};
    const requestToken = "123e4567-e89b-42d3-a456-426614174000";
    const hash = "0x" + "ab".repeat(32);
    let current = initial, admissions = 0;
    const polls = [];
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject === "pollResponse") {
            polls.push(message);
            if (message.maintenance !== "none") { return nativeAdmissionRejection(message.id); }
            if (current === initial) { return {id: message.id, pending: true}; }
            return {id: message.id, journalReceipt: {id: message.id, name: "signTransaction", provider: "ethereum", kind: "result",
                result: hash, approvalCommitted: true}};
        }
        if (message.subject) { return bootstrap(message); }
        admissions++;
        return {id: message.id, requestToken, admissionKind: "new", approvalRequired: true, state: current};
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, initial));
        const transfer = browser.request(tab.id, "ethereum", {method: "eth_sendTransaction", params: [{from: address, to: address}]});
        await scheduler.drain();
        await scheduler.advance(tab.document.contentContext.bigWalletWire.WORKFLOW_POLICY.requestTTLMilliseconds);
        assert.equal(transfer.status, "pending");
        assert.deepEqual(polls.map(message => message.maintenance), ["expire", "none"]);
        current = replacement;
        const invalidation = tab.profile.worker.context.browser.tabs.sendMessage(tab.id, {
            subject: "configurationInvalidated", configurationKey: new URL(tab.url).origin, workflowVersion: 5,
        });
        await scheduler.drain();
        await invalidation;
        await scheduler.until(() => browser.configurationReady(tab.id, replacement) && transfer.status !== "pending", {advance: true});
        browser.check();
        assert.equal(transfer.result, hash);
        assert.equal(admissions, 1);
        assert.deepEqual(polls.map(message => message.maintenance), ["expire", "none", "expire", "none"]);
        assert.ok(polls.every(message => message.requestToken === requestToken));
    } finally { browser.close(); }
});

test("a changed-context acknowledgement keeps polling its pending transfer until the receipt arrives", async () => {
    const scheduler = new Scheduler;
    const address = "0x" + "1".repeat(40);
    const initial = {...state, ethereumNonceEpoch: "b".repeat(64), revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const replacement = {...state, context: "c".repeat(64), ethereumNonceEpoch: "d".repeat(64)};
    const requestToken = "123e4567-e89b-42d3-a456-426614174000";
    const hash = "0x" + "ab".repeat(32);
    const tokens = [];
    let current = initial, admissions = 0;
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject === "pollResponse") {
            tokens.push(message.requestToken);
            if (tokens.length === 1) { return {id: message.id, pending: true}; }
            return {id: message.id, state: replacement, response: {id: message.id, name: "signTransaction",
                provider: "ethereum", kind: "result", result: hash, approvalCommitted: true}};
        }
        if (message.subject === "acknowledgeResponse") { return {id: message.id, missing: true}; }
        if (message.subject) { return bootstrap(message); }
        admissions += 1;
        current = replacement;
        return {id: message.id, requestToken, admissionKind: "replay", approvalRequired: false, state: replacement};
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, initial));
        const transfer = browser.request(tab.id, "ethereum", {method: "eth_sendTransaction", params: [{from: address, to: address}]});
        await scheduler.until(() => tokens.length > 0 || transfer.status !== "pending", {advance: true});
        await scheduler.drain();
        assert.equal(transfer.status, "pending");
        assert.equal(tab.document.contentContext.bigWalletProviderGeneration, transfer.providerGeneration);
        const stale = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x01", address]});
        await scheduler.until(() => browser.configurationReady(tab.id, replacement) && transfer.status !== "pending", {advance: true});
        browser.check();
        assert.equal(transfer.status, "fulfilled");
        assert.equal(transfer.result, hash);
        assert.equal(stale.status, "rejected");
        assert.deepEqual(tokens, [requestToken, requestToken]);
        assert.equal(admissions, 1);
    } finally { browser.close(); }
});

for (const phase of ["request", "reply"]) {
    for (const action of ["delay", "duplicate"]) {
        test(`page ${phase} ${action} faults affect the selected provider transport direction`, async () => {
            const scheduler = new Scheduler;
            const trace = [], delivered = [], settlements = [];
            const address = "0x" + "1".repeat(40);
            const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
            const signature = "0x" + "11".repeat(65);
            let nativeRequests = 0;
            const browser = new BrowserLifecycle({scheduler, trace: event => trace.push(event),
                onSettlement: operation => settlements.push(operation), native: async message => {
                    if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
                    if (message.subject) { return bootstrap(message); }
                    nativeRequests += 1;
                    return {id: message.id, state: connected, response: {
                        id: message.id, name: message.name, provider: "ethereum", kind: "result", result: signature, approvalCommitted: true,
                    }};
                }});
            try {
                const tab = browser.openTab();
                await scheduler.until(() => browser.configurationReady(tab.id, connected));
                await scheduler.drain();
                tab.document.pageWindow.addEventListener("message", event => delivered.push(event.data));
                browser.addFault({channel: "page", phase, action, delay: 500});
                const operation = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x010203", address]});
                await scheduler.drain();
                assert.equal(browser.faults.length, 0);
                if (action === "delay") {
                    assert.equal(operation.status, "pending");
                    assert.equal(nativeRequests, phase === "request" ? 0 : 1);
                    await scheduler.advance(499);
                    assert.equal(operation.status, "pending");
                    await scheduler.advance(1);
                }
                browser.check();
                assert.equal(operation.status, "fulfilled");
                assert.equal(operation.result, signature);
                assert.equal(nativeRequests, 1);
                assert.equal(settlements.length, 1);
                for (const direction of ["request", "reply"]) {
                    const wireDirection = direction === "request" ? tab.document.contentContext.bigWalletPageDirection :
                        tab.document.contentContext.bigWalletContentDirection;
                    assert.equal(delivered.filter(message => message.direction === wireDirection &&
                        (direction === "request" ? message.message?.id : message.response?.id) === operation.wireID).length,
                        action === "duplicate" && direction === phase ? 2 : 1);
                }
                const fault = trace.find(event => event.type === "browser-wire" && event.fault);
                assert.equal(fault.channel, "page");
                assert.equal(fault.phase, phase);
            } finally { browser.close(); }
        });
    }
}

test("composed harness preserves distinct profiles, documents and restarted browser workers", async () => {
    const scheduler = new Scheduler;
    const profiles = [];
    const browser = new BrowserLifecycle({scheduler, native: async (message, profile) => { profiles.push(profile); return bootstrap(message); }});
    try {
        const first = browser.openTab({profileIdentifier: "00000000-0000-0000-0000-000000000001"});
        const second = browser.openTab({profileIdentifier: "00000000-0000-0000-0000-000000000002"});
        const reads = [first, second].map(tab => browser.request(tab.id, "ethereum", {method: "eth_accounts"}));
        await scheduler.until(() => reads.every(operation => operation.status !== "pending"));
        assert.deepEqual(new Set(profiles), new Set([first.profile.id, second.profile.id]));
        const previous = first.document.owner;
        browser.navigate(first.id, "https://other.example/dapp");
        browser.restartWorker(first.profile.id);
        browser.focus(first.id);
        const next = browser.request(first.id, "ethereum", {method: "eth_accounts"});
        await scheduler.until(() => next.status !== "pending", {advance: true});
        assert.notEqual(first.document.owner, previous);
        assert.equal(next.status, "fulfilled");
        browser.check();
    } finally { browser.close(); }
});

test("composed popup executes its real queue boot and closes its own timers", async () => {
    const scheduler = new Scheduler;
    const commands = [], messages = [];
    const browser = new BrowserLifecycle({scheduler, mode: "popup", native: async message => {
        commands.push(message.subject);
        messages.push(message);
        if (message.subject === "getPendingRequests") { return popupQueueSnapshot(); }
        return bootstrap(message);
    }});
    try {
        browser.openTab();
        const popup = await browser.openPopup();
        await scheduler.until(() => commands.includes("getPendingRequests") &&
            messages.some(message => message.subject === "getLatestConfiguration" && message.__bwContext?.source === "popup") &&
            popup.harness.get("screen-idle").classList.contains("hidden") === false);
        assert.equal(popup.harness.get("idle-host").textContent, "https://wallet.example");
        assert.deepEqual(messages.find(message => message.subject === "getPendingRequests").__bwContext,
            {source: "popup", privateBrowsing: false});
        const configuration = messages.find(message => message.subject === "getLatestConfiguration" &&
            message.__bwContext?.source === "popup");
        assert.deepEqual(configuration?.__bwContext, {source: "popup", privateBrowsing: false});
        assert.equal(configuration?.configurationKey, "https://wallet.example");
        browser.closePopup();
        assert.equal(scheduler.pending({owner: popup.owner}).length, 0);
        assert.equal(browser.profile().popup, null);
        browser.check();
    } finally { browser.close(); }
});

test("composed popup captures active-tab privacy without replacing its displayed target", async () => {
    const scheduler = new Scheduler;
    const messages = [];
    const browser = new BrowserLifecycle({scheduler, mode: "popup", native: async message => {
        messages.push(message);
        return message.subject === "getPendingRequests" ? popupQueueSnapshot() : bootstrap(message);
    }});
    try {
        const normal = browser.openTab();
        const popup = await browser.openPopup();
        await scheduler.until(() => messages.some(message => message.subject === "getLatestConfiguration" &&
            message.__bwContext?.source === "popup"));
        await scheduler.drain();
        const target = vm.runInContext("popupQueue.tab.activeTab", popup.harness.context);
        assert.equal(target.id, normal.id);
        assert.deepEqual(messages.find(message => message.subject === "getPendingRequests").__bwContext,
            {source: "popup", privateBrowsing: false});

        const privateTab = browser.openTab({url: "https://private.example/dapp", privateBrowsing: true});
        assert.equal(browser.profile().activeTab, privateTab.id);
        let result;
        const operation = vm.runInContext('nativeMessage("getPendingRequests", 77)', popup.harness.context).then(
            value => { result = {value}; }, error => { result = {error}; }
        );
        await scheduler.until(() => result !== undefined);
        await operation;
        assert.equal(result.error, undefined);
        assert.deepEqual(messages.find(message => message.subject === "getPendingRequests" && message.id === 77).__bwContext,
            {source: "popup", privateBrowsing: true});
        assert.equal(vm.runInContext("popupQueue.tab.activeTab", popup.harness.context), target);
        assert.equal(popup.harness.get("idle-host").textContent, "https://wallet.example");
        browser.check();
    } finally { browser.close(); }
});

for (const url of ["https://wallet.example/second", "https://other.example/page"]) {
    test(`popup tab messages retain their explicit destination after focusing ${url}`, async () => {
        const scheduler = new Scheduler;
        const browser = new BrowserLifecycle({scheduler, mode: "popup", native: async message =>
            message.subject === "getPendingRequests" ? popupQueueSnapshot() : bootstrap(message)});
        try {
            const first = browser.openTab();
            const popup = await browser.openPopup();
            const second = browser.openTab({url});
            browser.focus(second.id);
            const active = await popup.harness.browser.tabs.query({active: true, currentWindow: true});
            assert.equal(active[0].id, second.id);
            const received = [];
            for (const tab of [first, second]) {
                tab.document.runtimeListeners.push(message => {
                    if (message.subject === "workflowProbe") { received.push(tab.id); }
                    return false;
                });
            }
            const probe = {subject: "workflowProbe", nonce: "a".repeat(32), workflowVersion: 5};
            for (const tab of [second, first]) {
                let response;
                const pending = popup.harness.browser.tabs.sendMessage(tab.id, probe).then(value => { response = value; });
                await scheduler.until(() => response !== undefined);
                await pending;
                assert.equal(response.nonce, probe.nonce);
            }
            assert.deepEqual(received, [second.id, first.id]);
            browser.check();
        } finally { browser.close(); }
    });
}

test("native reply scheduling identities remain bound to calls when completions arrive in reverse order", async () => {
    const runs = [];
    for (const order of [[1, 2], [2, 1]]) {
        const scheduler = new Scheduler;
        const flights = new Map([[1, deferred()], [2, deferred()]]);
        const trace = [];
        const browser = new BrowserLifecycle({scheduler, trace: event => trace.push(event), native: message => flights.get(message.id).promise});
        const promises = [1, 2].map(id => browser.nativeMessage({id: null}, "worker", {subject: "pollResponse", id,
            configurationKey: `https://${id}.example`}, () => true));
        await scheduler.drain();
        for (const id of order) { flights.get(id).resolve({id}); await scheduler.flush(); }
        await scheduler.drain();
        assert.deepEqual(await Promise.all(promises), [{id: 1}, {id: 2}]);
        runs.push(Object.fromEntries(trace.filter(event => event.channel === "native" && event.phase === "reply")
            .map(event => [event.message.id, event.transportKey])));
    }
    assert.deepEqual(runs[0], runs[1]);
    assert.notEqual(runs[0][1], runs[0][2]);
});

for (const kind of ["result", "error"]) {
    test(`page ${kind} replay keeps fault and delivery targets when requests finish in reverse order`, async () => {
        let saved;
        for (const order of [[0, 1], [1, 0]]) {
            const scheduler = new Scheduler;
            const trace = [], requests = [];
            const flights = [deferred(), deferred()];
            const address = "0x" + "1".repeat(40);
            const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
            const browser = new BrowserLifecycle({scheduler, trace: event => trace.push(event), native: message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
                if (message.subject) { return bootstrap(message); }
                requests.push(message);
                return flights[requests.length - 1].promise;
            }});
            const queue = browser.queue.bind(browser);
            browser.queue = (owner, channel, phase, message, ...rest) => {
                const key = queue(owner, channel, phase, message, ...rest);
                if (channel === "page" && phase === "reply" && message.response?.kind === kind) {
                    for (const task of scheduler.pending()) {
                        if (task.details.transportKey === key) { scheduler.hold(task.id); }
                    }
                }
                return key;
            };
            try {
                const tab = browser.openTab();
                await scheduler.until(() => browser.configurationReady(tab.id, connected));
                const operations = ["0x0102", "0x0304"].map(data => browser.request(tab.id, "ethereum", {
                    method: "personal_sign", params: [data, address],
                }));
                await scheduler.until(() => requests.length === 2);
                browser.addFault({channel: "page", phase: "reply", action: "delay", delay: 500, target: saved?.fault});
                for (const index of order) {
                    const request = requests[index];
                    flights[index].resolve({id: request.id, state: connected, response: {
                        id: request.id, provider: request.provider, name: request.name, kind,
                        ...(kind === "result" ? {result: "0x" + "11".repeat(65), approvalCommitted: true} :
                            {error: {code: 4001, message: "Rejected"}, approvalCommitted: false, authorizationFailure: false}),
                    }});
                    await scheduler.until(() => trace.some(event => event.channel === "page" && event.phase === "reply" &&
                        event.message.response?.id === request.id));
                }
                const fault = trace.find(event => event.fault);
                assert.equal(fault.message.response.id, operations[0].wireID);
                const delivery = scheduler.pending().find(task => saved ? task.key === saved.delivery :
                    task.details.transportKey === fault.transportKey);
                assert.ok(delivery);
                saved = {fault: fault.transportKey, delivery: delivery.key};
                scheduler.setClock(scheduler.now + 500);
                scheduler.release(delivery.id);
                await scheduler.deliver(delivery.id);
                assert.equal(operations[0].status, kind === "result" ? "fulfilled" : "rejected");
                assert.equal(operations[1].status, "pending");
                for (const task of scheduler.pending()) { scheduler.release(task.id); }
                await scheduler.drain();
                browser.check();
            } finally { browser.close(); }
        }
    });
}

test("configuration update and polling identities remain independent of generated IDs", () => {
    const runs = [1, 2].map(id => {
        const browser = new BrowserLifecycle({scheduler: new Scheduler});
        return [
            browser.queue("document", "page", "reply", {kind: "response", id,
                providerGeneration: "generation", response: {kind: "configuration", state}}, () => {}),
            browser.queue("worker", "native", "request", {subject: "getLatestConfiguration", id}, () => {}),
        ];
    });
    assert.deepEqual(runs[0], runs[1]);
});

test("duplicate native delivery does not create another user approval, but a second logical decision does", async () => {
    const scheduler = new Scheduler;
    const observed = [], delivered = [];
    const browser = new BrowserLifecycle({scheduler, onNative: event => observed.push(event), native: async message => {
        delivered.push(message);
        return {status: "ignored"};
    }});
    const message = {subject: "approveRequest", id: 1, requestToken: "request", reviewToken: "review", payload: {}};
    browser.addFault({channel: "native", phase: "request", action: "duplicate"});
    const first = browser.nativeMessage({id: null}, "popup", message, () => true);
    await scheduler.drain();
    await first;
    assert.equal(delivered.length, 2);
    assert.equal(observed.length, 1);
    const second = browser.nativeMessage({id: null}, "popup", message, () => true);
    await scheduler.drain();
    await second;
    assert.equal(delivered.length, 3);
    assert.equal(observed.length, 2);
    browser.check();
});

test("an approval observer failure remains fatal even when transport rejection is handled by the popup", async () => {
    const scheduler = new Scheduler;
    const failure = new LifecycleFailure("consent", "Invalid explicit approval");
    let sent = false;
    const browser = new BrowserLifecycle({scheduler, onNative: () => { throw failure; }, native: async () => { sent = true; }});
    await assert.rejects(browser.nativeMessage({id: null}, "popup", {subject: "approveRequest"}, () => true), error => error === failure);
    assert.throws(() => browser.check(), error => error === failure);
    assert.equal(sent, false);
    assert.equal(scheduler.pending().length, 0);
});

test("configuration readiness waits for the current native snapshot to reach the actual page provider", async () => {
    const scheduler = new Scheduler;
    let current = state;
    const browser = new BrowserLifecycle({scheduler, native: async message => message.subject === "getLatestConfiguration" ? {id: message.id, state: current} : bootstrap(message)});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        current = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address: "0x1111111111111111111111111111111111111111", chainId: "0x1"}};
        browser.focus(tab.id);
        assert.equal(browser.configurationReady(tab.id, current), false);
        await scheduler.until(() => tab.document.contentContext.bigWalletConfigurationState?.state.revisions.ethereum === 1);
        assert.equal(browser.configurationReady(tab.id, current), false);
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        assert.equal(tab.document.pageWindow.ethereum.selectedAddress, current.ethereum.address);
    } finally { browser.close(); }
});

test("fresh configuration clears an omitted nonce epoch and accepts a newly issued stamp", async () => {
    const scheduler = new Scheduler;
    const first = {...state, ethereumNonceEpoch: "b".repeat(64)};
    let current = first;
    const browser = new BrowserLifecycle({scheduler, native: async message => message.subject === "getLatestConfiguration"
        ? {id: message.id, state: current} : bootstrap(message)});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, first));
        current = {...state, revisions: {ethereum: 1, solana: 0}};
        browser.focus(tab.id);
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        assert.equal(tab.document.contentContext.bigWalletConfigurationState.state.ethereumNonceEpoch, undefined);
        current = {...current, ethereumNonceEpoch: "e".repeat(64)};
        assert.equal(browser.configurationReady(tab.id, current), false);
        browser.focus(tab.id);
        await scheduler.until(() => browser.configurationReady(tab.id, current));
        assert.equal(browser.configurationReady(tab.id, first), false);
    } finally { browser.close(); }
});

test("provider replacement loads fresh configuration before, during and after the initial read", async () => {
    for (const timing of ["beforeRead", "duringRead", "afterConfiguration"]) {
        const scheduler = new Scheduler;
        const initial = deferred();
        const refreshed = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address: "", chainId: "0x539"}};
        let reads = 0;
        const browser = new BrowserLifecycle({scheduler, native: async message => {
            if (message.subject !== "getLatestConfiguration") { return bootstrap(message); }
            reads += 1;
            return {id: message.id, state: reads === 1 ? await initial.promise : refreshed};
        }});
        try {
            const tab = browser.openTab();
            if (timing === "duringRead") { await scheduler.until(() => reads === 1); }
            if (timing === "afterConfiguration") {
                initial.resolve(state);
                await scheduler.until(() => browser.configurationReady(tab.id, state));
            }
            const generation = tab.document.contentContext.bigWalletProviderGeneration;
            browser.replaceProvider(tab.id);
            const operation = browser.request(tab.id, "ethereum", {method: "eth_chainId"});
            initial.resolve(state);
            await scheduler.until(() => operation.status !== "pending" && browser.configurationReady(tab.id, refreshed));
            browser.check();
            assert.equal(operation.status, "fulfilled", timing);
            assert.equal(operation.result, "0x539", timing);
            assert.equal(reads, 2, timing);
            assert.notEqual(tab.document.contentContext.bigWalletProviderGeneration, generation, timing);
        } finally { browser.close(); }
    }
});

test("failed provider replacement clears page accounts, stops retrying, and recovers on focus", async () => {
    const scheduler = new Scheduler;
    const connected = {...state, revisions: {ethereum: 7, solana: 9},
        ethereum: {address: "0x" + "1".repeat(40), chainId: "0x1"}, solana: {publicKey: base58.encode(Buffer.alloc(32, 1))}};
    const replacement = {...state, context: "c".repeat(64),
        ethereum: {address: "0x" + "2".repeat(40), chainId: "0x2"}, solana: {publicKey: base58.encode(Buffer.alloc(32, 2))}};
    let current = connected;
    const admissions = [];
    const browser = new BrowserLifecycle({scheduler, native: message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject) { return bootstrap(message); }
        admissions.push(message);
        return {id: message.id, state: current, response: {id: message.id, provider: message.provider, name: message.name,
            kind: "error", error: {code: 4100, message: "Account unavailable"}, authorizationFailure: true, approvalCommitted: false}};
    }});
    try {
        const tab = browser.openTab();
        await scheduler.until(() => browser.configurationReady(tab.id, connected));
        const {owner, pageEvents, pageWindow} = tab.document;
        const original = tab.document.contentContext.bigWalletProviderGeneration;
        const dispatch = pageEvents.dispatch;
        let attempts = 0, failInstall = true;
        pageEvents.dispatch = (name, event, receiver) => {
            if (name === "big-wallet:install-provider") {
                attempts += 1;
                if (failInstall) { return; }
            }
            dispatch(name, event, receiver);
        };
        current = replacement;
        browser.focus(tab.id);
        await scheduler.until(() => attempts === 1);
        await scheduler.drain();

        const accounts = browser.request(tab.id, "ethereum", {method: "eth_accounts"});
        const signing = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x01", connected.ethereum.address]});
        const solanaSigning = browser.request(tab.id, "solana", {method: "signMessage", params: {message: "0x01", display: "hex"}});
        await scheduler.until(() => [accounts, signing, solanaSigning].every(operation => operation.status !== "pending"));
        assert.equal(accounts.status, "fulfilled");
        assert.deepEqual(accounts.result, []);
        assert.equal(pageWindow.ethereum.selectedAddress, null);
        assert.equal(pageWindow.ethereum.chainId, replacement.ethereum.chainId);
        assert.equal(pageWindow.solana.publicKey, null);
        assert.equal(signing.status, "rejected");
        assert.equal(solanaSigning.status, "rejected");
        assert.deepEqual(admissions, []);

        for (let step = 0; step < 12; step++) {
            const next = scheduler.pending({owner})[0];
            if (!next) { break; }
            await scheduler.advance(Math.max(0, next.due - scheduler.monotonic));
        }
        assert.ok(attempts > 1);
        assert.equal(scheduler.pending({owner}).length, 0);
        assert.equal(pageWindow.ethereum.selectedAddress, null);
        assert.equal(pageWindow.solana.publicKey, null);
        const failedAttempts = attempts;
        failInstall = false;
        await scheduler.advance(60_000);
        assert.equal(attempts, failedAttempts);

        browser.focus(tab.id);
        await scheduler.until(() => browser.configurationReady(tab.id, replacement), {advance: true});
        assert.notEqual(tab.document.contentContext.bigWalletProviderGeneration, original);
        assert.equal(attempts, failedAttempts + 1);
        assert.equal(pageWindow.ethereum.selectedAddress, replacement.ethereum.address);
        assert.equal(pageWindow.solana.publicKey.toBase58(), replacement.solana.publicKey);
        browser.check();
    } finally { browser.close(); }
});

test("queued signing and disconnect calls keep distinct transport identities while configuration loads", async () => {
    const scheduler = new Scheduler;
    const trace = [];
    const connected = {...state, revisions: {ethereum: 0, solana: 1}, solana: {publicKey: "HAgk14JpMQLgt6rVgv7cBQFJWFto5Dqxi472uT3DKpqk"}};
    const browser = new BrowserLifecycle({scheduler, trace: value => trace.push(value), native: async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        return new Promise(() => {});
    }});
    try {
        const tab = browser.openTab();
        const signing = browser.request(tab.id, "solana", {method: "signMessage", params: {message: "0x010203", display: "hex"}});
        const disconnect = browser.request(tab.id, "solana", {method: "disconnect"});
        await scheduler.until(() => signing.wireID !== undefined && disconnect.wireID !== undefined);
        const messages = trace.filter(value => value.type === "browser-wire" && value.channel === "page" &&
            value.message?.direction === "big-wallet-provider-v1").map(value => value.message);
        assert.equal(signing.wireID, messages.find(value => value.kind === "request").message.id);
        assert.equal(disconnect.wireID, messages.find(value => value.kind === "disconnect").message.id);
        assert.equal(signing.wireKind, "request");
        assert.equal(disconnect.wireKind, "disconnect");
        assert.equal(signing.providerGeneration, messages.find(value => value.kind === "request").providerGeneration);
    } finally { browser.close(); }
});

test("overlapping calls of the same method retain FIFO payload identities after readiness", async () => {
    const scheduler = new Scheduler;
    const trace = [];
    const address = "0x1111111111111111111111111111111111111111";
    const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const browser = new BrowserLifecycle({scheduler, trace: value => trace.push(value), native: async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        return new Promise(() => {});
    }});
    try {
        const tab = browser.openTab();
        const local = browser.request(tab.id, "ethereum", {method: "eth_accounts"});
        const first = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x0102", address]});
        const second = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x0304", address]});
        await scheduler.until(() => first.wireID !== undefined && second.wireID !== undefined);
        const messages = trace.filter(value => value.type === "browser-wire" && value.channel === "page" &&
            value.message?.message?.name === "signPersonalMessage").map(value => value.message.message);
        assert.equal(local.wireID, undefined);
        assert.equal(messages.find(value => value.id === first.wireID).body.object.data, "0x0102");
        assert.equal(messages.find(value => value.id === second.wireID).body.object.data, "0x0304");
    } finally { browser.close(); }
});

test("locally rejected signing calls cannot consume a later request's transport identity", async () => {
    for (const afterReadiness of [false, true]) {
        const scheduler = new Scheduler;
        const address = "0x1111111111111111111111111111111111111111";
        const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
        const signature = "0x" + "11".repeat(65);
        const nativeRequests = [];
        const settlements = [];
        const browser = new BrowserLifecycle({scheduler, onSettlement: operation => settlements.push(operation), native: async message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            assert.equal(message.name, "signPersonalMessage");
            nativeRequests.push(message);
            return {id: message.id, state: connected, response: {
                id: message.id, name: message.name, provider: "ethereum", kind: "result", result: signature, approvalCommitted: true,
            }};
        }});
        try {
            const tab = browser.openTab();
            if (afterReadiness) { await scheduler.until(() => browser.configurationReady(tab.id, connected)); }
            const invalid = browser.request(tab.id, "ethereum", {method: "personal_sign", params: []});
            const valid = browser.request(tab.id, "ethereum", {method: "personal_sign", params: ["0x0102", address]});
            await scheduler.until(() => invalid.status !== "pending" && valid.status !== "pending");
            browser.check();
            assert.equal(invalid.status, "rejected");
            assert.equal(invalid.error.code, -32602);
            assert.equal(invalid.wireID, undefined);
            assert.equal(valid.status, "fulfilled");
            assert.equal(valid.result, signature);
            assert.equal(nativeRequests.length, 1);
            assert.equal(valid.wireID, nativeRequests[0].id);
            assert.equal(valid.wireKind, "request");
            assert.deepEqual(settlements.map(operation => operation.label), [invalid.label, valid.label]);
        } finally { browser.close(); }
    }
});

test("personal_ecRecover returns to its document without waking approval recovery or polling", async () => {
    const address = "0x" + "1".repeat(40);
    for (const invalidReply of [false, true]) {
        const scheduler = new Scheduler;
        const calls = [];
        const browser = new BrowserLifecycle({scheduler, native: async message => {
            calls.push(message);
            if (message.subject) { return bootstrap(message); }
            if (invalidReply) {
                return {id: message.id, state, requestToken: "123e4567-e89b-42d3-a456-426614174000",
                    approvalRequired: true, admissionKind: "new"};
            }
            return {id: message.id, state, response: {id: message.id, provider: "ethereum", name: "ecRecover",
                kind: "result", result: address, approvalCommitted: false}};
        }});
        try {
            const tab = browser.openTab();
            await scheduler.until(() => browser.configurationReady(tab.id, state));
            await scheduler.drain();
            calls.length = 0;
            const operation = browser.request(tab.id, "ethereum", {method: "personal_ecRecover",
                params: ["0x0102", "0x" + "01".repeat(65)]});
            await scheduler.until(() => operation.status !== "pending");
            await scheduler.drain();
            browser.check();
            assert.deepEqual(calls.map(call => call.subject ?? call.name), ["ecRecover"]);
            assert.deepEqual(calls[0].__bwContext, nativeSiteContext(tab));
            assert.equal(tab.document.contentContext.bigWalletRequests.size, 0);
            if (invalidReply) { assert.equal(operation.error.code, -32603); }
            else { assert.equal(operation.result, address); }
        } finally { browser.close(); }
    }
});

test("signing expectations preserve the public Ethereum payload and account before provider emission", async () => {
    const address = "0x1111111111111111111111111111111111111111";
    const connected = {...state, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x539"},
        ethereumNonceEpoch: "b".repeat(64)};
    const typedData = {types: {EIP712Domain: []}, primaryType: "EIP712Domain", domain: {}, message: {value: 1}};
    const cases = [
        [{method: "personal_sign", params: ["0x010203", address]}, {data: "0x010203"}],
        ...["eth_signTypedData", "eth_signTypedData_v3", "eth_signTypedData_v4"].map(method => [
            {method, params: [address, JSON.stringify(typedData)]}, {raw: JSON.stringify(typedData)},
        ]),
        [{method: "eth_sendTransaction", params: [{from: address, to: address, value: "0x1"}]}, {from: address, to: address, value: "0x1"}],
    ];
    for (const afterReadiness of [false, true]) {
        const scheduler = new Scheduler;
        const browser = new BrowserLifecycle({scheduler, native: async message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            return new Promise(() => {});
        }});
        try {
            const tab = browser.openTab();
            if (afterReadiness) { await scheduler.until(() => browser.configurationReady(tab.id, connected)); }
            const queue = browser.queue.bind(browser);
            browser.queue = (owner, channel, phase, message, ...rest) => {
                if (channel === "page" && message.direction === "big-wallet-provider-v1" && message.kind === "request") {
                    message.message.body = {address: "0x" + "2".repeat(40), chainId: "0x1", object: {data: "0x090909", raw: "changed", value: "0x9"}};
                }
                return queue(owner, channel, phase, message, ...rest);
            };
            for (const [payload, expectedObject] of cases) {
                const operation = browser.request(tab.id, "ethereum", payload);
                await scheduler.until(() => operation.requestBody);
                browser.check();
                assert.deepEqual(operation.requestBody, {address, chainId: connected.ethereum.chainId, object: expectedObject});
            }
        } finally { browser.close(); }
    }
});

test("Solana signing expectations normalize original public bytes without trusting the emitted body", async () => {
    const publicKey = "HAgk14JpMQLgt6rVgv7cBQFJWFto5Dqxi472uT3DKpqk";
    const connected = {...state, revisions: {ethereum: 0, solana: 1}, solana: {publicKey}};
    const bytes = Uint8Array.from([1, 2, 3]);
    const message = base58.encode(bytes);
    const transaction = Uint8Array.from([1, ...new Uint8Array(64), ...bytes]);
    const backing = Uint8Array.of(255, 255, 1, 0, 2, 3, 255, 255);
    const view = new Uint16Array(backing.buffer, 2, 2);
    const encodedView = base58.encode(Uint8Array.of(1, 0, 2, 3));
    const cases = [
        [{method: "signMessage", params: {message: "010203", display: "hex", context: {unused: true}}}, {message: "0x010203", display: "hex", messageEncoding: "hex"}],
        [{method: "signMessage", params: {message: "hello", display: "UTF8"}}, {message: "hello", display: "UTF8", messageEncoding: "utf8"}],
        ...[bytes, bytes.buffer].map(message => [{method: "signMessage", params: {message}}, {message: "0x010203", messageEncoding: "hex"}]),
        ...[message, bytes, bytes.buffer].map(value => [{method: "signTransaction", params: {message: value}}, {message}]),
        [{method: "signTransaction", params: {message: view}}, {message: encodedView}],
        [{method: "signAllTransactions", params: {message: [message, bytes]}}, {messages: [message, message]}],
        [{method: "signAllTransactions", params: {messages: [bytes.buffer, message, view]}}, {messages: [message, message, encodedView]}],
        ...[message, bytes, bytes.buffer].map(transaction => [{method: "signAndSendTransaction", params: {transaction, options: {skipPreflight: false, unrelated: true}}},
            {transaction: message, options: {skipPreflight: false}}]),
        [{method: "signAndSendTransaction", params: {transaction, message}}, {transaction: base58.encode(transaction)}],
        [{method: "signAndSendTransaction", params: {transaction: view}}, {transaction: encodedView}],
        [{method: "signAndSendTransaction", params: {message: bytes}}, {message}],
    ];
    for (const afterReadiness of [false, true]) {
        const scheduler = new Scheduler;
        const browser = new BrowserLifecycle({scheduler, native: async message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: connected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            return new Promise(() => {});
        }});
        try {
            const tab = browser.openTab();
            if (afterReadiness) { await scheduler.until(() => browser.configurationReady(tab.id, connected)); }
            const queue = browser.queue.bind(browser);
            browser.queue = (owner, channel, phase, envelope, ...rest) => {
                if (channel === "page" && envelope.direction === "big-wallet-provider-v1" && envelope.kind === "request") {
                    envelope.message.body.publicKey = "11111111111111111111111111111111";
                    envelope.message.body.object.params = {message: "0x090909", transaction: "changed"};
                }
                return queue(owner, channel, phase, envelope, ...rest);
            };
            for (const [payload, expectedParams] of cases) {
                const operation = browser.request(tab.id, "solana", payload);
                await scheduler.until(() => operation.requestBody);
                browser.check();
                assert.deepEqual(operation.requestBody, {publicKey, object: {params: expectedParams}});
            }
        } finally { browser.close(); }
    }
});

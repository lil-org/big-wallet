// ∅ 2026 lil org

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";
import {deferred, normalized, nativeAdmissionRejection, popupQueueSnapshot} from "./test_helpers.mjs";
import {createPopupHarness, flushPopup, popupMarkup as markup} from "./popup_harness.mjs";

const wireSource = (await Promise.all(["protocol.generated.js", "bridge_wire.js"].map(name =>
    readFile(new URL(`../Resources/${name}`, import.meta.url), "utf8")))).join("\n");
const wireContext = vm.createContext({URL});
new vm.Script(wireSource).runInContext(wireContext);
const packagedBuildVersion = wireContext.BigWalletBridgeWire.BUILD_VERSION;
assert.match(packagedBuildVersion, /^.+\+[0-9]+$/);
const previousBuildVersion = packagedBuildVersion.replace(
    /[0-9]+$/,
    value => String(Math.max(0, Number(value) - 1))
);

test("popup markup never renders a wallet password", () => {
    assert.doesNotMatch(markup, /type="password"|password-input|password-row/);
});

test("popup bounds extension messages and allows the full native approval relay", async () => {
    const harness = popupHarness();
    const extension = harness.call("settleExtensionMessage", deferred().promise);
    const extensionTimer = harness.timerHistory.at(-1);
    assert.equal(extensionTimer.delay, 5000);
    await harness.fire(extensionTimer.id);
    assert.deepEqual(normalized(await extension), {status: "timeout"});

    const approval = harness.call("settleNativeMessage", deferred().promise, true);
    const rejected = assert.rejects(approval, {name: "TimeoutError"});
    const approvalTimer = harness.timerHistory.at(-1);
    assert.equal(approvalTimer.delay, 190_000);
    await harness.fire(approvalTimer.id);
    await rejected;
});

test("configuration reads carry trusted tab identity", async () => {
    const harness = popupHarness();
    await harness.boot();
    assert.deepEqual(harness.workerMessages.filter(message => message.subject === "updatePendingRequestBadge"),
        [{subject: "updatePendingRequestBadge", workflowVersion: 5}]);
    assert.deepEqual(harness.workerMessages.filter(message =>
        message.subject === "getLatestConfiguration"
    ), [{
        subject: "getLatestConfiguration",
        target: {tabId: 3, configurationKey: "https://wallet.example"},
        __bwContext: {source: "popup", privateBrowsing: false},
        workflowVersion: 5,
    }]);
});

test("the queue privacy lookup recovers a failed initial active-tab lookup", async () => {
    for (const failure of ["rejection", "timeout"]) {
        const harness = popupHarness();
        const firstLookup = deferred();
        let lookups = 0;
        harness.browser.tabs.query = () => {
            if (++lookups > 1) { return Promise.resolve([harness.tab]); }
            return failure === "timeout" ? firstLookup.promise : Promise.reject(new Error("Unavailable"));
        };
        await harness.boot();
        if (failure === "timeout") {
            assert.equal(lookups, 1);
            const timer = harness.timerHistory.at(-1);
            assert.equal(timer.delay, 5000);
            await harness.fire(timer.id);
        }
        await flushPopup();
        assert.equal(harness.queue.tab.activeTab.configurationKey, "https://wallet.example");
        assert.equal(harness.queue.privateBrowsing, false);
        assert.equal(harness.queue.snapshot.kind, "ready");
        assert.equal(harness.get("idle-connection").textContent, "Not connected");
        assert.equal(harness.get("idle-switch-account").classList.contains("hidden"), false);
        assert.equal(harness.get("idle-switch-account").disabled, false);
        assert.equal(harness.get("idle-check-status").classList.contains("hidden"), true);
        assert.equal(lookups, 3);
        assert.equal(harness.timers.size, 0);
        firstLookup.resolve([{...harness.tab, incognito: true, url: "https://stale.example"}]);
        await flushPopup();
        assert.equal(harness.queue.tab.activeTab.configurationKey, "https://wallet.example");
        assert.equal(harness.queue.privateBrowsing, false);
    }
});

test("repeated tab lookup failures keep an explicit bounded refresh available", async () => {
    const harness = popupHarness();
    let unavailable = true;
    let lookups = 0;
    harness.browser.tabs.query = async () => {
        lookups += 1;
        if (unavailable) { throw new Error("Unavailable"); }
        return [harness.tab];
    };
    await harness.boot();
    assert.equal(lookups, 2);
    assert.equal(harness.queue.tab.activeTab, null);
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    assert.equal(harness.get("idle-switch-account").disabled, true);
    assert.equal(harness.timers.size, 0);
    unavailable = false;
    await harness.get("idle-check-status").click();
    await flushPopup();
    assert.equal(lookups, 4);
    assert.equal(harness.queue.tab.activeTab.configurationKey, "https://wallet.example");
    assert.equal(harness.get("idle-switch-account").disabled, false);
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), true);
    assert.equal(harness.timers.size, 0);
});

test("a recovered tab still requires reload when its content script predates the update", async () => {
    const harness = popupHarness({updateRecovery: true, tab: message => ({
        buildVersion: previousBuildVersion,
        nonce: message.nonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    })});
    let lookups = 0;
    harness.browser.tabs.query = async () => {
        if (++lookups === 1) { throw new Error("Unavailable"); }
        return [harness.tab];
    };
    await harness.boot();
    assert.equal(harness.queue.tab.recoveryTab.configurationKey, "https://wallet.example");
    assert.equal(harness.get("idle-check-status").textContent, "Reload website");
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    assert.equal(harness.get("idle-switch-account").disabled, true);
    assert.equal(lookups, 2);
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(harness.timers.size, 0);
});

test("pending approvals defer recovery probes until the unchanged tab queue drains", async () => {
    for (const failedInitialLookup of [false, true]) {
        const request = pendingRequest();
        const probe = deferred();
        const harness = popupHarness({requests: [request], updateRecovery: true, tab: () => probe.promise});
        let lookups = 0;
        let permissionQueries = 0;
        harness.browser.tabs.query = async () => {
            if (++lookups === 1 && failedInitialLookup) { throw new Error("Unavailable"); }
            return [harness.tab];
        };
        harness.browser.permissions.contains = async () => { permissionQueries += 1; return true; };
        harness.setState(request, messageState(request));
        await harness.boot();
        assert.equal(harness.get("request-title").textContent, "Sign message");
        assert.equal(harness.queue.presentation.kind, "review");
        assert.equal(permissionQueries, 0);
        assert.equal(harness.tabMessages.length, 0);
        reviewQueueTimer(harness);
        assert.equal(harness.queue.tab.recoveryChecked, false);

        const tab = harness.queue.tab.activeTab;
        harness.model.requests = [];
        const completion = harness.controller.reconcile();
        await flushPopup();
        assert.equal(harness.queue.tab.activeTab, tab);
        assert.equal(harness.queue.presentation.kind, "idle");
        assert.equal(harness.queue.refresh.kind, "idle");
        assert.equal(harness.get("idle-switch-account").disabled, true);
        assert.equal(harness.get("idle-pending-spinner").classList.contains("hidden"), false);
        assert.equal(permissionQueries, 1);
        assert.equal(harness.tabMessages.length, 1);
        assert.equal(harness.model.closed, 0);
        const timer = harness.timerHistory.at(-1);
        assert.equal(timer.delay, 5000);
        await harness.fire(timer.id);
        await completion;
        assert.equal(harness.queue.tab.recoveryTab, tab);
        assert.equal(harness.queue.tab.recoveryChecked, true);
        assert.equal(harness.get("idle-check-status").textContent, "Reload website");
        assert.equal(harness.get("idle-pending-spinner").classList.contains("hidden"), true);
        assert.equal(harness.model.closed, 0);
        assert.equal(harness.timers.size, 0);
    }
});

test("queue invalidation displays pending approvals without waiting for idle recovery checks", async () => {
    for (const stage of ["permission", "probe"]) {
        const gate = deferred();
        const harness = popupHarness({updateRecovery: true, tab: () => gate.promise});
        harness.browser.permissions.contains = () => stage === "permission" ? gate.promise : Promise.resolve(true);
        await harness.boot();
        assert.equal(harness.queue.refresh.kind, "idle");
        assert.equal(harness.get("idle-switch-account").disabled, true);
        assert.equal(harness.queue.tab.recoveryChecked, false);
        const request = pendingRequest();
        harness.model.requests = [request];
        harness.setState(request, messageState(request));
        harness.notify();
        await harness.fire(harness.queue.refresh.timer);
        const controller = harness.controller;
        assert.equal(controller.request.requestToken, request.requestToken);
        assert.equal(harness.get("request-title").textContent, "Sign message");
        assert.equal(harness.tabMessages.length, stage === "permission" ? 0 : 1);
        const review = harness.visibleSnapshot();
        gate.resolve(stage === "permission" ? true : {
            buildVersion: previousBuildVersion,
            nonce: harness.tabMessages[0].message.nonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        });
        await flushPopup();
        assert.equal(harness.controller, controller);
        assert.deepEqual(harness.visibleSnapshot(), review);
        assert.equal(harness.queue.tab.recoveryTab, null);
        assert.equal(harness.queue.tab.recoveryChecked, false);
        assert.equal(harness.tabMessages.length, stage === "permission" ? 0 : 1);
        assert.equal(harness.model.closed, 0);
        reviewQueueTimer(harness);
    }
});

test("a stale idle recovery probe cannot overwrite a newer tab check", async () => {
    const stale = deferred();
    let probes = 0;
    const harness = popupHarness({updateRecovery: true, tab: message => ++probes === 1 ? stale.promise : {
        buildVersion: packagedBuildVersion,
        nonce: message.nonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    }});
    await harness.boot();
    const nonce = harness.tabMessages[0].message.nonce;
    harness.tab.url = "https://wallet.example/after-navigation";
    await harness.queue.refreshQueue();
    await flushPopup();
    assert.equal(probes, 2);
    assert.equal(harness.queue.tab.activeTab.url, harness.tab.url);
    assert.equal(harness.queue.tab.recoveryChecked, true);
    assert.equal(harness.queue.tab.recoveryTab, null);
    assert.equal(harness.get("idle-switch-account").disabled, false);
    const idle = harness.visibleSnapshot();
    stale.resolve({buildVersion: previousBuildVersion, nonce, subject: "workflowProbe", workflowVersion: 5});
    await flushPopup();
    assert.deepEqual(harness.visibleSnapshot(), idle);
    assert.equal(harness.queue.tab.recoveryTab, null);
    assert.equal(harness.queue.tab.activeTab.url, harness.tab.url);
    assert.equal(harness.timers.size, 0);
});

test("empty queue refreshes retain closure until the latest recovery check finishes", async () => {
    for (const order of [[0, 1], [1, 0]]) {
        const request = pendingRequest();
        const probes = [deferred(), deferred()];
        let probeIndex = 0;
        const harness = popupHarness({requests: [request], updateRecovery: true,
            tab: () => probes[probeIndex++].promise});
        harness.setState(request, messageState(request));
        await harness.boot();
        harness.model.requests = [];
        const completion = harness.controller.reconcile();
        await flushPopup();
        assert.equal(harness.tabMessages.length, 1);
        const originalProbeTimeout = harness.timerHistory.at(-1);
        assert.equal(originalProbeTimeout.delay, 5000);

        harness.notify();
        await harness.fire(harness.queue.refresh.timer);
        assert.equal(harness.queue.isEmpty, true);
        assert.equal(harness.tabMessages.length, 2);
        assert.equal(harness.model.closed, 0);
        for (const [step, index] of order.entries()) {
            probes[index].resolve({
                buildVersion: packagedBuildVersion,
                nonce: harness.tabMessages[index].message.nonce,
                subject: "workflowProbe",
                workflowVersion: 5,
            });
            await flushPopup();
            assert.equal(harness.model.closed, step === 1 || index === 1 ? 1 : 0);
        }
        if (order[0] === 1) { await harness.fire(originalProbeTimeout.id); }
        await completion;
        assert.equal(harness.queue.presentation.kind, "closed");
        assert.equal(harness.model.closed, 1);
        assert.equal(harness.timers.size, 0);
    }
});

test("same-origin navigation preserves closure while requiring a fresh recovery probe", async () => {
    for (const url of ["https://wallet.example/path#connected", "https://wallet.example/account"]) {
        for (const order of [[0, 1], [1, 0]]) {
            const request = pendingRequest();
            const probes = [deferred(), deferred()];
            let probeIndex = 0;
            const harness = popupHarness({requests: [request], updateRecovery: true,
                tab: () => probes[probeIndex++].promise});
            harness.setState(request, messageState(request));
            await harness.boot();
            harness.model.requests = [];
            const completion = harness.controller.reconcile();
            await flushPopup();
            assert.equal(harness.tabMessages.length, 1);
            const originalProbeTimeout = harness.timerHistory.at(-1);
            assert.equal(originalProbeTimeout.delay, 5000);

            harness.tab.url = url;
            harness.notify();
            await harness.fire(harness.queue.refresh.timer);
            assert.equal(harness.queue.tab.activeTab.url, url);
            assert.equal(harness.queue.tab.recoveryChecked, false);
            assert.equal(harness.tabMessages.length, 2);
            assert.equal(harness.model.closed, 0);
            for (const [step, index] of order.entries()) {
                probes[index].resolve({
                    buildVersion: index === 0 ? previousBuildVersion : packagedBuildVersion,
                    nonce: harness.tabMessages[index].message.nonce,
                    subject: "workflowProbe",
                    workflowVersion: 5,
                });
                await flushPopup();
                assert.equal(harness.model.closed, step === 1 || index === 1 ? 1 : 0);
                assert.equal(harness.queue.tab.recoveryTab, null);
            }
            if (order[0] === 1) { await harness.fire(originalProbeTimeout.id); }
            await completion;
            assert.equal(harness.queue.presentation.kind, "closed");
            assert.equal(harness.model.closed, 1);
            assert.equal(harness.timers.size, 0);
        }
    }
});

test("an explicit status refresh cancels closure while an older recovery check is pending", async () => {
    const request = pendingRequest();
    const probes = [deferred(), deferred()];
    let probeIndex = 0;
    const harness = popupHarness({requests: [request], updateRecovery: true,
        tab: () => probes[probeIndex++].promise});
    harness.setState(request, messageState(request));
    await harness.boot();
    harness.model.requests = [];
    const completion = harness.controller.reconcile();
    await flushPopup();
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getPendingRequests") { throw new Error("Unavailable"); }
        return fallback(message);
    };
    harness.notify();
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.queue.snapshot.kind, "failed");
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);

    harness.handlers.native = null;
    await harness.get("idle-check-status").click();
    await flushPopup();
    assert.equal(harness.tabMessages.length, 2);
    for (const index of [1, 0]) {
        probes[index].resolve({
            buildVersion: packagedBuildVersion,
            nonce: harness.tabMessages[index].message.nonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        });
        await flushPopup();
        assert.equal(harness.model.closed, 0);
    }
    await completion;
    assert.equal(harness.queue.presentation.kind, "idle");
    assert.equal(harness.get("idle-switch-account").disabled, false);
    assert.equal(harness.timers.size, 0);
});

test("a different active tab cancels closure while recovery checks finish", async () => {
    const request = pendingRequest();
    const probes = [deferred(), deferred()];
    let probeIndex = 0;
    const harness = popupHarness({requests: [request], updateRecovery: true,
        tab: () => probes[probeIndex++].promise});
    harness.setState(request, messageState(request));
    await harness.boot();
    harness.model.requests = [];
    const completion = harness.controller.reconcile();
    await flushPopup();
    Object.assign(harness.tab, {id: 4, url: "https://other.example/path"});
    harness.notify();
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.tabMessages.length, 2);
    for (const index of [1, 0]) {
        probes[index].resolve({
            buildVersion: packagedBuildVersion,
            nonce: harness.tabMessages[index].message.nonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        });
        await flushPopup();
        assert.equal(harness.model.closed, 0);
    }
    await completion;
    assert.equal(harness.queue.presentation.kind, "idle");
    assert.equal(harness.get("idle-host").textContent, "https://other.example");
    assert.equal(harness.get("idle-switch-account").disabled, false);
    assert.equal(harness.timers.size, 0);
});

test("a late recovery check after draining cannot close a newer pending review", async () => {
    const original = pendingRequest();
    const replacement = pendingRequest(8, 8);
    const probe = deferred();
    const harness = popupHarness({requests: [original], updateRecovery: true, tab: () => probe.promise});
    harness.setState(original, messageState(original));
    harness.setState(replacement, messageState(replacement));
    await harness.boot();
    harness.model.requests = [];
    const completion = harness.controller.reconcile();
    await flushPopup();
    assert.equal(harness.tabMessages.length, 1);
    harness.model.requests = [replacement];
    harness.notify();
    await harness.fire(harness.queue.refresh.timer);
    const controller = harness.controller;
    assert.equal(controller.request.requestToken, replacement.requestToken);
    const review = harness.visibleSnapshot();
    probe.resolve({
        buildVersion: packagedBuildVersion,
        nonce: harness.tabMessages[0].message.nonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    });
    await completion;
    await flushPopup();
    assert.equal(harness.controller, controller);
    assert.deepEqual(harness.visibleSnapshot(), review);
    assert.equal(harness.model.closed, 0);
    assert.equal(harness.queue.tab.recoveryChecked, false);
    reviewQueueTimer(harness);
});

test("an empty queue without a supported tab can refresh its tab identity", async () => {
    const harness = popupHarness();
    harness.tab.url = "about:blank";
    await harness.boot();
    assert.equal(harness.queue.snapshot.kind, "ready");
    assert.equal(harness.queue.tab.activeTab, null);
    assert.equal(harness.get("idle-connection").textContent, "No active page");
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    harness.tab.url = "http://wallet.example:8080/dapp";
    await harness.get("idle-check-status").click();
    await flushPopup();
    assert.equal(harness.get("idle-host").textContent, "http://wallet.example:8080");
    assert.equal(harness.get("idle-switch-account").disabled, false);
});

test("a recovered private tab cannot enable normal browsing actions", async () => {
    const harness = popupHarness();
    let lookups = 0;
    harness.browser.tabs.query = async () => {
        if (++lookups === 1) { throw new Error("Unavailable"); }
        return [{...harness.tab, incognito: true}];
    };
    await harness.boot();
    assert.equal(harness.queue.privateBrowsing, true);
    assert.equal(harness.get("idle-connection").textContent,
        "Big Wallet requests are unavailable in Private Browsing.");
    assert.equal(harness.get("idle-switch-account").classList.contains("hidden"), true);
    assert.equal(harness.get("idle-switch-account").disabled, true);
    assert.ok(harness.nativeMessages.every(message => message.__bwContext.privateBrowsing === true));
    assert.deepEqual(harness.workerMessages, []);
});

test("popup labels preserve the verified origin for HTTP HTTPS and nondefault ports", async () => {
    for (const origin of ["http://wallet.example", "https://wallet.example", "https://wallet.example:8443"]) {
        const idle = popupHarness();
        idle.tab.url = `${origin}/dapp`;
        await idle.boot();
        assert.equal(idle.get("idle-host").textContent, origin);

        const request = {...pendingRequest(), configurationKey: origin};
        const review = popupHarness({requests: [request]});
        review.tab.url = "https://different-active-tab.example";
        review.setState(request, messageState(request));
        await review.boot();
        assert.equal(review.get("request-host").textContent, origin);
        await review.failTransport();
        assert.equal(review.get("request-host").textContent, origin);
    }
});

test("popup approval and rejection use native directly", async () => {
    const harness = popupHarness();
    const request = pendingRequest();
    await harness.call(
        "nativeMessage", "approveRequest", 7, {cluster: "devnet"},
        request.requestToken, requestToken(101)
    );
    await harness.call("nativeMessage", "rejectRequest", 7, undefined, request.requestToken);
    await assert.rejects(harness.call(
        "nativeMessage", "approveRequest", 8,
        {password: "must-not-cross-native-boundary"},
        request.requestToken, requestToken(101)
    ), /Password payloads are not supported/);

    assert.deepEqual(harness.workerMessages, []);
    assert.deepEqual(harness.nativeMessages, [{
        subject: "approveRequest", id: 7, requestToken: request.requestToken,
        reviewToken: requestToken(101), payload: {cluster: "devnet"}, workflowVersion: 5,
        __bwContext: {source: "popup", privateBrowsing: false},
    }, {subject: "rejectRequest", id: 7, requestToken: request.requestToken,
        workflowVersion: 5, __bwContext: {source: "popup", privateBrowsing: false}}]);
});

test("malformed popup commands fail before privacy lookup or native transport", async () => {
    const harness = popupHarness();
    let lookups = 0;
    harness.browser.tabs.query = async () => {
        lookups += 1;
        return [harness.tab];
    };
    for (const arguments_ of [
        ["unsupported", 7],
        ["getPendingRequests", 7, {unexpected: true}],
        ["approveRequest", 7, {cluster: "devnet"}, requestToken(7)],
    ]) {
        await assert.rejects(harness.call("nativeMessage", ...arguments_), /Invalid native request/);
    }
    assert.equal(lookups, 0);
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.workerMessages, []);
});

test("popup retains the active site without its browsing URL outside update recovery", async () => {
    const harness = popupHarness();
    harness.tab.url = "https://wallet.example/checkout?private#fragment";
    await harness.boot();
    assert.deepEqual(normalized(harness.queue.tab.activeTab), {
        id: harness.tab.id, incognito: false, configurationKey: "https://wallet.example",
    });
});

test("pending and completed queue entries require exact trusted identities", () => {
    const harness = popupHarness();
    const request = pendingRequest();
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([request]), 91)), true);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([{...request, configurationKey: undefined}]), 91)), false);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([{...request, provider: "other"}]), 91)), false);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([{...request, sequence: undefined}]), 91)), false);

    const completed = completedResponse(8);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([], [completed]), 91)), true);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([], [{...completed, extra: true}]), 91)), false);
    assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeQueue", popupQueueSnapshot([], [{...completed, revisions: undefined}]), 91)), false);
});

test("approval envelope validates capabilities and requires canonical review content", () => {
    const harness = popupHarness();
    const request = pendingRequest();
    const error = {id: request.id, state: "error", actions: ["retry"], error: "Failed"};
    const rejectable = {...error, actions: ["reject"]};
    const recoverable = {...error, actions: ["retry", "reject"]};
    for (const state of [
        messageState(request), transactionState(request), selectionState(request),
        error, rejectable, recoverable,
        {id: request.id, state: "working", actions: []},
        {id: request.id, state: "authenticating", actions: []},
        {id: request.id, state: "missing", actions: []},
    ]) {
        assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeApprovalState", state, request.id)), true);
    }
    assert.equal(harness.call("shouldPollApprovalState", error), false);
    assert.equal(harness.call("BigWalletPopupReview.canRejectApprovalState", error), false);
    assert.equal(harness.call("BigWalletPopupReview.canRejectApprovalState", rejectable), true);
    assert.equal(harness.call("BigWalletPopupReview.canRejectApprovalState", recoverable), true);
    assert.equal(harness.call("BigWalletPopupReview.canSubmitDecision", "approveRequest", rejectable), false);
    for (const invalid of [
        {...error, actions: undefined}, {...error, actions: ["approve"]},
        {...error, actions: []}, {...error, actions: ["retry", "approve"]},
        {...error, actions: ["retry", "retry"]}, {...error, review: messageState(request).review},
        {...messageState(request), review: undefined},
        {...messageState(request), actions: ["reject", "reject"]},
        {...messageState(request), actions: ["editTransaction"]},
        {...messageState(request), actions: ["unknown"]},
        {...messageState(request), state: "working", actions: []},
        {id: request.id, state: "working", actions: ["reject"]},
    ]) {
        assert.equal(Boolean(harness.call("BigWalletPopupWire.decodeApprovalState", invalid, request.id)), false);
    }
});

const updateProbeTimeout = Symbol("timeout");
const updateProbeNonce = "00000001000000020000000300000004";

function updateRecoveryProbeHarness({
    incognito = false,
    permission = true,
    response,
} = {}) {
    const harness = popupHarness({tab: async message => {
        if (response instanceof Error) { throw response; }
        if (response === updateProbeTimeout) { return deferred().promise; }
        return typeof response === "function" ? response(message) : response;
    }});
    const permissionQueries = [];
    harness.browser.permissions.contains = async query => {
        permissionQueries.push(normalized(query));
        if (permission instanceof Error) { throw permission; }
        return permission;
    };
    const tab = {
        id: 7,
        configurationKey: "https://wallet.example",
        incognito,
        url: "https://wallet.example/dapp",
    };
    return {
        permissionQueries,
        tab,
        tabMessages: harness.tabMessages,
        async probe() {
            const result = harness.call("updateRecoveryTabFor", tab);
            await flushPopup();
            if (response === updateProbeTimeout) {
                const timer = harness.timerHistory.at(-1);
                assert.equal(timer.delay, 5000);
                await harness.fire(timer.id);
            }
            return result;
        },
    };
}

test("update recovery checks the exact content build response", async () => {
    const current = updateRecoveryProbeHarness({response: {
        buildVersion: packagedBuildVersion,
        nonce: updateProbeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    }});
    assert.equal(await current.probe(), null);
    assert.deepEqual(current.tabMessages, [{
        id: 7,
        message: {
            nonce: updateProbeNonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        },
    }]);
    assert.deepEqual(current.permissionQueries, [{origins: ["https://wallet.example/*"]}]);

    const oldBuild = updateRecoveryProbeHarness({response: {
        buildVersion: previousBuildVersion,
        nonce: updateProbeNonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    }});
    assert.equal(await oldBuild.probe(), oldBuild.tab);
    for (const response of [undefined, updateProbeTimeout]) {
        const old = updateRecoveryProbeHarness({response});
        assert.equal(await old.probe(), old.tab);
    }
    for (const response of [
        {
            buildVersion: previousBuildVersion,
            nonce: "00000005000000060000000700000008",
            subject: "workflowProbe",
            workflowVersion: 5,
        },
        {
            buildVersion: previousBuildVersion,
            nonce: updateProbeNonce,
            subject: "workflowProbe",
            workflowVersion: 5,
            extra: true,
        },
    ]) {
        const forged = updateRecoveryProbeHarness({response});
        assert.equal(await forged.probe(), null);
    }
});

test("update recovery ignores private, denied, and receiverless tabs", async () => {
    const privateTab = updateRecoveryProbeHarness({incognito: true});
    assert.equal(await privateTab.probe(), null);
    assert.deepEqual(privateTab.tabMessages, []);
    for (const permission of [false, new Error("permission check failed")]) {
        const denied = updateRecoveryProbeHarness({permission});
        assert.equal(await denied.probe(), null);
        assert.deepEqual(denied.tabMessages, []);
    }
    const receiverless = updateRecoveryProbeHarness({response: new Error("no receiver")});
    assert.equal(await receiverless.probe(), null);
});

async function idleRecoveryRefreshHarness(reload = async () => {}) {
    const harness = popupHarness({updateRecovery: true, tab: message => ({
        buildVersion: previousBuildVersion,
        nonce: message.nonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    })});
    await harness.boot();
    harness.clearMessages();
    let lookups = 0;
    const reloaded = [];
    harness.browser.tabs.query = async () => { lookups += 1; return [harness.tab]; };
    harness.browser.tabs.reload = id => { reloaded.push(id); return reload(); };
    return Object.assign(harness, {reloaded, lookups: () => lookups});
}

test("update recovery explains and labels the website reload before the explicit action", async () => {
    const success = await idleRecoveryRefreshHarness();
    assert.equal(success.get("idle-check-status").textContent, "Reload website");
    assert.equal(success.get("idle-connection").textContent,
        "Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost.");
    assert.deepEqual(success.reloaded, []);
    await success.get("idle-check-status").click();
    assert.deepEqual(success.reloaded, [success.tab.id]);
    assert.equal(success.tabMessages.length, 1);
    assert.equal(success.tabMessages[0].id, success.tab.id);
    assert.equal(success.lookups(), 2);
    assert.equal(success.model.closed, 1);

    const failure = await idleRecoveryRefreshHarness(async () => { throw new Error("reload failed"); });
    await failure.get("idle-check-status").click();
    assert.deepEqual(failure.reloaded, [failure.tab.id]);
    assert.equal(failure.lookups(), 2);
    assert.equal(failure.model.closed, 0);
    assert.equal(failure.get("idle-check-status").disabled, false);
    assert.equal(failure.get("idle-check-status").classList.contains("hidden"), false);
    assert.equal(failure.get("idle-connection").textContent, "Failed to load");

    const unknownQueue = await idleRecoveryRefreshHarness();
    unknownQueue.notify();
    await unknownQueue.get("idle-check-status").click();
    assert.deepEqual(unknownQueue.reloaded, []);
    assert.deepEqual(unknownQueue.tabMessages, []);
    assert.equal(unknownQueue.lookups(), 1);
    assert.equal(unknownQueue.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 1);
});

test("update recovery requires the exact stored tab identity at click", async () => {
    for (const overrides of [
        {id: 8}, {incognito: true},
        {url: "https://other.example/dapp"},
        {url: "https://wallet.example/after-navigation"},
    ]) {
        const changed = await idleRecoveryRefreshHarness();
        Object.assign(changed.tab, overrides);
        await changed.get("idle-check-status").click();
        await flushPopup();
        assert.deepEqual(changed.reloaded, []);
        assert.equal(changed.tabMessages.length, overrides.incognito === true ? 0 : 1);
        assert.equal(changed.lookups(), 2);
        assert.equal(changed.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 1);
        assert.equal(changed.queue.tab.activeTab.id, changed.tab.id);
        assert.equal(changed.queue.tab.activeTab.url, overrides.incognito === true ? undefined : changed.tab.url);
        assert.equal(changed.queue.tab.recoveryTab, overrides.incognito === true ? null : changed.queue.tab.activeTab);
    }
});

test("update recovery never reloads a different page after a pending content probe", async () => {
    for (const overrides of [
        {url: "https://wallet.example/unsaved"},
        {url: "https://other.example/draft"},
        {id: 88}, {incognito: true},
    ]) {
        const harness = await idleRecoveryRefreshHarness();
        const probe = deferred();
        const respond = harness.handlers.tab;
        harness.handlers.tab = () => probe.promise;
        const click = harness.get("idle-check-status").click();
        await flushPopup();
        assert.equal(harness.tabMessages.length, 1);
        Object.assign(harness.tab, overrides);
        harness.handlers.tab = respond;
        probe.resolve(respond(harness.tabMessages[0].message));
        await click;
        await flushPopup();
        assert.deepEqual(harness.reloaded, [], JSON.stringify(overrides));
        assert.equal(harness.model.closed, 0);
        assert.equal(harness.queue.tab.activeTab.id, harness.tab.id);
        assert.equal(harness.queue.tab.activeTab.url, overrides.incognito ? undefined : harness.tab.url);
        assert.equal(harness.get("idle-check-status").disabled, false);
    }
});

test("a failed final tab lookup leaves the page alone and requires a fresh reload action", async () => {
    const harness = await idleRecoveryRefreshHarness();
    let lookups = 0;
    harness.browser.tabs.query = async () => {
        if (++lookups === 2) { throw new Error("No active tab"); }
        return [harness.tab];
    };
    await harness.get("idle-check-status").click();
    await flushPopup();
    assert.deepEqual(harness.reloaded, []);
    assert.equal(harness.model.closed, 0);
    assert.equal(harness.get("idle-check-status").textContent, "Reload website");
    assert.equal(harness.get("idle-check-status").disabled, false);
    await harness.get("idle-check-status").click();
    assert.deepEqual(harness.reloaded, [harness.tab.id]);
});

test("update recovery clears a candidate that now answers with this build", async () => {
    const recovered = await idleRecoveryRefreshHarness();
    recovered.handlers.tab = undefined;
    await recovered.get("idle-check-status").click();
    assert.deepEqual(recovered.reloaded, []);
    assert.equal(recovered.tabMessages.length, 1);
    assert.equal(recovered.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 1);
    assert.equal(recovered.queue.tab.recoveryTab, null);
    assert.equal(recovered.get("idle-check-status").disabled, false);
});

test("queue notifications win the click probe without clearing recovery", async () => {
    const raced = await idleRecoveryRefreshHarness();
    const recoveryTab = raced.queue.tab.recoveryTab;
    const probe = deferred();
    raced.handlers.tab = () => probe.promise;
    const refresh = raced.queue.refreshIdleStatus();
    await flushPopup();
    raced.notify();
    probe.resolve({
        buildVersion: packagedBuildVersion,
        nonce: raced.tabMessages.at(-1).message.nonce,
        subject: "workflowProbe",
        workflowVersion: 5,
    });
    await refresh;
    assert.deepEqual(raced.reloaded, []);
    assert.equal(raced.lookups(), 2);
    assert.equal(raced.tabMessages.length, 1);
    assert.equal(raced.queue.tab.recoveryTab, recoveryTab);
    assert.equal(raced.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 1);
});

function completedResponse(id) {
    return {
        id,
        configurationKey: "https://wallet.example",
        requestToken: requestToken(id),
    };
}

function completionBatchReply({id, items}, statuses = []) {
    return {id, results: items.map(({requestToken}, index) => ({requestToken, status: statuses[index] ?? "applied"}))};
}

test("popup completions use an ordered batch with its own correlation ID", async () => {
    const items = [completedResponse(7), completedResponse(8)];
    const harness = popupHarness({worker: message => completionBatchReply(message, ["applied", "missing"])});
    const reply = await harness.call("applyCompletedResponses", items);
    assert.ok(Number.isSafeInteger(reply.id));
    assert.ok(items.every(item => item.id !== reply.id));
    assert.deepEqual(normalized(reply), completionBatchReply({id: reply.id, items}, ["applied", "missing"]));
    assert.deepEqual(harness.workerMessages[0], {
        subject: "applyCompletedResponses",
        id: reply.id, items,
        __bwContext: {source: "popup", privateBrowsing: false},
        workflowVersion: 5,
    });
    harness.handlers.worker = ({id}) => nativeAdmissionRejection(id);
    const rejection = await harness.call("applyCompletedResponses", items);
    assert.deepEqual(normalized(rejection), nativeAdmissionRejection(harness.workerMessages.at(-1).id));
});

test("popup rejects malformed or mismatched completion batch replies", async () => {
    const items = [completedResponse(7), completedResponse(8)];
    const harness = popupHarness();
    for (const invalid of [
        ({id}) => nativeAdmissionRejection(id + 1),
        reply => ({...reply, id: reply.id + 1}),
        reply => ({...reply, results: reply.results.slice(1)}),
        reply => ({...reply, results: [...reply.results, {requestToken: requestToken(9), status: "applied"}]}),
        reply => ({...reply, results: reply.results.reverse()}),
        reply => ({...reply, results: [reply.results[0], reply.results[0]]}),
        reply => ({...reply, results: [reply.results[0], {requestToken: requestToken(9), status: "missing"}]}),
        reply => ({...reply, results: [reply.results[0], {...reply.results[1], status: "invalid"}]}),
        reply => ({...reply, results: [reply.results[0], {...reply.results[1], extra: true}]}),
    ]) {
        harness.handlers.worker = message => invalid(completionBatchReply(message));
        assert.equal(await harness.call("applyCompletedResponses", items), null);
    }
});

test("popup rejects malformed, duplicate and oversized completion batches before transport", async () => {
    const harness = popupHarness();
    const first = completedResponse(7);
    for (const items of [[], [first, {...first, id: 8}], [{...first, requestToken: "invalid"}],
        [{...first, configurationKey: "https://wallet.example/path"}],
        Array.from({length: 17}, (_, i) => completedResponse(i + 1))]) {
        assert.equal(await harness.call("applyCompletedResponses", items), null);
    }
    assert.deepEqual(harness.workerMessages, []);
});

test("popup wallet operations recheck privacy after a normal boot", async () => {
    for (const change of [harness => { harness.tab.incognito = true; },
        harness => { harness.browser.extension.inIncognitoContext = true; }]) {
        const harness = popupHarness();
        await harness.boot();
        harness.clearMessages();
        change(harness);
        await harness.call("nativeMessage", "getPendingRequests", 7);
        assert.deepEqual(harness.nativeMessages[0].__bwContext, {source: "popup", privateBrowsing: true});
        assert.equal(harness.nativeMessages.length, 1);
    }
});

test("unknown popup privacy blocks wallet transport without a window fallback", async () => {
    const harness = popupHarness();
    await harness.boot();
    harness.clearMessages();
    delete harness.tab.incognito;
    harness.browser.windows = {getCurrent() { assert.fail("Unknown privacy must not trigger a fallback lookup"); }};
    await assert.rejects(harness.call("nativeMessage", "getPendingRequests", 7), /context is unavailable/);
    assert.equal(await harness.call("readLatestConfiguration", harness.tab), null);
    assert.equal(await harness.call("applyCompletedResponses", [completedResponse(7)]), null);
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.workerMessages, []);
});

test("a private popup without an active tab keeps its explicit private context", async () => {
    const harness = popupHarness();
    harness.browser.extension.inIncognitoContext = true;
    harness.browser.tabs.query = async () => [];
    await harness.call("nativeMessage", "getPendingRequests", 7);
    assert.deepEqual(harness.nativeMessages[0].__bwContext, {source: "popup", privateBrowsing: true});
});

test("popup commands and targets are captured before the privacy lookup", async () => {
    const harness = popupHarness();
    const lookup = deferred();
    harness.browser.tabs.query = () => lookup.promise;
    const payload = {cluster: "devnet"};
    const target = {id: 3, configurationKey: "https://wallet.example"};
    const completed = completedResponse(7);
    const expectedCompleted = {...completed};
    const approval = harness.call("nativeMessage", "approveRequest", 7, payload, requestToken(7), requestToken(101));
    const configuration = harness.call("readLatestConfiguration", target);
    const items = [completed];
    const completion = harness.call("applyCompletedResponses", items);
    items.push(completedResponse(8));
    payload.cluster = "testnet";
    target.configurationKey = "https://changed.example";
    completed.id = 99;
    completed.configurationKey = "https://changed.example";
    completed.requestToken = requestToken(99);
    lookup.resolve([harness.tab]);
    await Promise.all([approval, configuration, completion]);
    assert.deepEqual(harness.nativeMessages[0].payload, {cluster: "devnet"});
    assert.deepEqual(harness.workerMessages.find(message => message.subject === "getLatestConfiguration").target,
        {tabId: 3, configurationKey: "https://wallet.example"});
    const applied = harness.workerMessages.find(message => message.subject === "applyCompletedResponses");
    assert.deepEqual(applied.items, [expectedCompleted]);
});

test("popup privacy is captured once after the current browser lookup", async () => {
    const harness = popupHarness();
    const lookup = deferred();
    harness.browser.tabs.query = () => lookup.promise;
    let reads = 0;
    Object.defineProperty(harness.browser.extension, "inIncognitoContext", {
        get() { reads += 1; return true; },
    });
    const pending = harness.call("nativeMessage", "getPendingRequests", 7);
    assert.equal(reads, 0);
    lookup.resolve([harness.tab]);
    await pending;
    assert.equal(reads, 1);
    assert.deepEqual(harness.nativeMessages[0].__bwContext, {source: "popup", privateBrowsing: true});
});

test("known normal privacy permits the queue on an unsupported active URL", async () => {
    const request = pendingRequest();
    const harness = popupHarness({requests: [request]});
    harness.tab.url = "about:blank";
    await harness.boot();
    assert.equal(harness.queue.tab.activeTab, null);
    assert.equal(harness.controller.request.requestToken, request.requestToken);
    assert.ok(harness.nativeMessages.every(message => message.__bwContext.privateBrowsing === false));
});

test("completion batches wait for the full native delivery round trip", async () => {
    const harness = popupHarness({worker: message => new Promise(resolve => {
        harness.context.setTimeout(() => resolve(completionBatchReply(message)), 11_000);
    })});
    const pending = harness.call("applyCompletedResponses", [completedResponse(7)]);
    await flushPopup();
    const next = [...harness.timers.values()].sort((left, right) => left.delay - right.delay)[0];
    await harness.fire(next.id);
    assert.deepEqual(normalized(await pending), completionBatchReply(harness.workerMessages[0]));
    assert.equal(harness.workerMessages.length, 1);
    assert.equal(harness.timers.size, 0);
});

function recoveredQueueHarness({includeCompletions = true, secondStatus = "applied"} = {}) {
    const firstApply = deferred();
    const applied = [];
    const pending = pendingRequest(3, 3);
    const harness = popupHarness({requests: [pending], worker: async (message, fallback) => {
        if (message.subject !== "applyCompletedResponses") { return fallback(message); }
        applied.push(...message.items.map(item => item.id));
        await firstApply.promise;
        const reply = completionBatchReply(message, ["applied", secondStatus]);
        harness.model.completed = harness.model.completed.filter((_, index) =>
            ["pending", "unavailable"].includes(reply.results[index].status));
        return reply;
    }});
    vm.runInContext('popupQueue = new PopupQueueController(); popupQueue.presentation = {kind: "loading"};', harness.context);
    harness.model.completed = includeCompletions ? [completedResponse(1), completedResponse(2)] : [];
    return Object.assign(harness, {applied, pending, firstApply});
}

test("recovered completions apply in FIFO order before rendering queued work", async () => {
    const harness = recoveredQueueHarness();
    const refresh = harness.queue.refreshQueue();
    await flushPopup();
    assert.deepEqual(harness.applied, [1, 2]);
    assert.equal(harness.controller, null);
    assert.equal(harness.get("screen-request").classList.contains("hidden"), true);
    harness.firstApply.resolve();
    await refresh;
    await flushPopup();
    assert.deepEqual(harness.applied, [1, 2]);
    assert.deepEqual(harness.workerMessages.map(message => message.subject),
        ["applyCompletedResponses", "updatePendingRequestBadge"]);
    assert.equal(harness.controller.request.requestToken, harness.pending.requestToken);
});

test("a pending or unavailable recovered completion keeps the queue in failed-load state", async () => {
    for (const secondStatus of ["pending", "unavailable"]) {
        const harness = recoveredQueueHarness({secondStatus});
        const refresh = harness.queue.refreshQueue();
        harness.firstApply.resolve();
        await refresh;
        await flushPopup();
        assert.deepEqual(harness.applied, [1, 2]);
        assert.deepEqual(harness.workerMessages.map(message => message.subject), ["applyCompletedResponses"]);
        assert.equal(harness.controller, null);
        assert.equal(harness.queue.snapshot.kind, "failed");
        assert.equal(harness.get("idle-connection").textContent, "Failed to load");
        assert.deepEqual(harness.model.completed.map(item => item.id), [2]);
    }
});

test("an absent missing response disappears through authoritative queue refresh", async () => {
    const harness = recoveredQueueHarness({includeCompletions: false});
    await harness.queue.refreshQueue();
    await flushPopup();
    assert.deepEqual(harness.applied, []);
    assert.deepEqual(harness.workerMessages.map(message => message.subject), ["updatePendingRequestBadge"]);
    assert.equal(harness.controller.request.requestToken, harness.pending.requestToken);
});

test("an evicted recovered completion is skipped without hiding queued work", async () => {
    const harness = recoveredQueueHarness({secondStatus: "missing"});
    const refresh = harness.queue.refreshQueue();
    harness.firstApply.resolve();
    await refresh;
    await flushPopup();
    assert.deepEqual(harness.applied, [1, 2]);
    assert.deepEqual(harness.workerMessages.map(message => message.subject),
        ["applyCompletedResponses", "updatePendingRequestBadge"]);
    assert.equal(harness.controller.request.requestToken, harness.pending.requestToken);
});

test("a completion that stays listed after a missing reply cannot block the next review", async () => {
    const pending = pendingRequest(7, 9);
    let attempts = 0;
    const harness = popupHarness({requests: [pending], worker: (message, fallback) => {
        if (message.subject !== "applyCompletedResponses") { return fallback(message); }
        if (++attempts > 1) { throw new Error("Repeated completion"); }
        return completionBatchReply(message, ["missing"]);
    }});
    harness.model.completed = [completedResponse(7)];
    await harness.boot();
    assert.equal(harness.controller.request.requestToken, pending.requestToken);
    assert.equal(harness.model.completed.length, 1);
    assert.equal(attempts, 1);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject),
        ["getPendingRequests", "getPendingRequests", "getApprovalState"]);
});

test("the popup drains different completions sharing a numeric ID", async () => {
    const first = completedResponse(7);
    const second = {...first, requestToken: requestToken(8)};
    const harness = popupHarness({worker: (message, fallback) => {
        const reply = fallback(message);
        if (message.items?.[0].requestToken === first.requestToken) { harness.model.completed = [second]; }
        return reply;
    }});
    harness.model.completed = [first];
    await harness.boot();
    assert.deepEqual(harness.workerMessages.filter(message => message.subject === "applyCompletedResponses")
        .map(message => message.items), [[first], [second]]);
    assert.equal(harness.queue.isEmpty, true);
});

test("a busy acknowledgement waits while the latest pending review is displayed", async () => {
    const stale = pendingRequest(3, 3);
    const pending = pendingRequest(3, 4);
    const completed = [completedResponse(1), completedResponse(2)];
    const harness = popupHarness({requests: [stale], worker: (message, fallback) => {
        if (message.subject !== "applyCompletedResponses") { return fallback(message); }
        if (harness.model.requests[0] === pending) { throw new Error("Retried a busy completion during the same refresh"); }
        harness.model.requests = [pending];
        return nativeAdmissionRejection(message.id);
    }});
    harness.model.completed = completed;
    await harness.boot();
    assert.deepEqual(harness.model.completed, completed);
    assert.deepEqual(harness.workerMessages.filter(message => message.subject === "applyCompletedResponses")
        .map(message => message.items), [completed]);
    assert.equal(harness.controller.request.requestToken, pending.requestToken);
    assert.equal(harness.nativeMessages.at(-1).requestToken, pending.requestToken);
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.queue.refresh.kind, "idle");
    harness.handlers.worker = null;
    harness.model.requests = [];
    await harness.controller.reconcile();
    assert.deepEqual(harness.model.completed, []);
    assert.equal(harness.model.closed, 1);
    assert.equal(approvalMessages(harness).length, 0);
});

test("completion-only retries are bounded and keep account switching and automatic closure disabled", async () => {
    for (const status of ["busy", "missing"]) {
        const harness = await reviewedPopup();
        harness.model.requests = [];
        harness.model.completed = [completedResponse(1)];
        let attempts = 0;
        harness.handlers.worker = (message, fallback) => {
            if (message.subject !== "applyCompletedResponses") { return fallback(message); }
            if (++attempts > 3) { throw new Error("Exceeded notification retry limit"); }
            return status === "busy" ? nativeAdmissionRejection(message.id) : completionBatchReply(message, ["missing"]);
        };
        await harness.controller.reconcile();
        for (let attempt = 0; attempt < 2; attempt++) {
            assert.equal(harness.queue.isEmpty, false);
            assert.equal(harness.model.closed, 0);
            assert.equal(harness.queue.canSwitchAccount, false);
            assert.equal(harness.timers.get(harness.queue.refresh.timer).delay, 500);
            await harness.fire(harness.queue.refresh.timer);
        }
        assert.equal(harness.queue.refresh.kind, "idle");
        assert.equal(harness.queue.canSwitchAccount, false);
        assert.equal(harness.model.closed, 0);
        assert.equal(attempts, 3);
        assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
        harness.handlers.worker = null;
        await harness.get("idle-check-status").click();
        assert.deepEqual(harness.model.completed, []);
        assert.equal(harness.queue.canSwitchAccount, true);
    }
});

test("each completion gets a turn on every retry pass while the popup drains", async () => {
    const harness = await reviewedPopup();
    harness.model.requests = [];
    harness.model.completed = [completedResponse(1), {...completedResponse(2), configurationKey: "https://other.example"}];
    const attempts = [];
    harness.handlers.worker = (message, fallback) => {
        if (message.subject !== "applyCompletedResponses") { return fallback(message); }
        attempts.push(Array.from(message.items, item => item.id));
        if (attempts.length <= 2) { return nativeAdmissionRejection(message.id); }
        return fallback(message);
    };
    await harness.controller.reconcile();
    assert.deepEqual(attempts, [[1, 2]]);
    await harness.fire(harness.queue.refresh.timer);
    assert.deepEqual(attempts, [[1, 2], [1, 2]]);
    await harness.fire(harness.queue.refresh.timer);
    assert.deepEqual(attempts, [[1, 2], [1, 2], [1, 2]]);
    assert.deepEqual(harness.model.completed, []);
    assert.equal(harness.model.closed, 1);
    assert.equal(approvalMessages(harness).length, 0);
});

test("a repeated missing token cannot hide a newly listed completion in the same pass", async () => {
    const harness = await reviewedPopup();
    harness.model.requests = [];
    const first = completedResponse(1);
    const second = completedResponse(2);
    harness.model.completed = [first];
    const attempts = [];
    harness.handlers.worker = (message, fallback) => {
        if (message.subject !== "applyCompletedResponses") { return fallback(message); }
        attempts.push(...message.items.map(item => item.id));
        if (message.items[0].id === first.id) {
            harness.model.completed = [first, second];
            return completionBatchReply(message, ["missing"]);
        }
        return fallback(message);
    };
    await harness.controller.reconcile();
    assert.deepEqual(attempts, [1, 2]);
    assert.deepEqual(harness.model.completed, [first]);
    assert.equal(harness.model.closed, 0);
    harness.model.completed = [];
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.model.closed, 1);
});

test("the popup drains a full queue of sixteen completions in one worker message", async () => {
    const harness = popupHarness();
    const items = Array.from({length: 16}, (_, index) => completedResponse(index + 1));
    harness.model.completed = items;
    const queue = await harness.call("fetchPendingResponse");
    assert.deepEqual(normalized(queue), popupQueueSnapshot());
    assert.deepEqual(harness.model.completed, []);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getPendingRequests", "getPendingRequests"]);
    assert.equal(harness.workerMessages.length, 1);
    assert.equal(harness.workerMessages[0].subject, "applyCompletedResponses");
    assert.deepEqual(harness.workerMessages[0].items, items);
});

test("switching tabs during a batch leaves the popup open on the new site", async () => {
    const harness = await reviewedPopup();
    harness.model.requests = [];
    harness.model.completed = [completedResponse(1), completedResponse(2)];
    const gate = deferred();
    harness.handlers.worker = async (message, fallback) => {
        if (message.subject === "applyCompletedResponses") { await gate.promise; }
        return fallback(message);
    };
    const reconciliation = harness.controller.reconcile();
    await flushPopup();
    assert.equal(harness.workerMessages.at(-1).subject, "applyCompletedResponses");
    Object.assign(harness.tab, {id: 4, url: "https://other.example/path"});
    gate.resolve();
    await reconciliation;
    await flushPopup();
    assert.equal(harness.model.closed, 0);
    assert.deepEqual(harness.model.completed, []);
    assert.equal(harness.queue.canSwitchAccount, true);
    assert.equal(harness.get("idle-host").textContent, "https://other.example");
    assert.deepEqual(harness.workerMessages.at(-1).target, {tabId: 4, configurationKey: "https://other.example"});
});

test("a reopened popup drains every outstanding completion across batches", async () => {
    const completions = Array.from({length: 33}, (_, index) => completedResponse(index + 1));
    let outstanding = completions.slice();
    const pending = pendingRequest(99, 99);
    function openPopup(failedID) {
        const applied = [];
        const pageSizes = [];
        const harness = popupHarness({native: (message, fallback) => {
            if (message.subject !== "getPendingRequests") { return fallback(message); }
            const completedResponses = outstanding.slice(0, 16);
            pageSizes.push(completedResponses.length);
            return popupQueueSnapshot([pending], completedResponses);
        }, worker: (message, fallback) => {
            if (message.subject !== "applyCompletedResponses") { return fallback(message); }
            if (message.items.some(item => item.id === failedID)) { throw new Error("apply failed"); }
            applied.push(...message.items.map(item => item.id));
            outstanding = outstanding.slice(message.items.length);
            return completionBatchReply(message);
        }});
        return Object.assign(harness, {applied, pageSizes});
    }
    const first = openPopup(17);
    assert.equal(await first.call("fetchPendingResponse"), null);
    assert.deepEqual(first.applied, completions.slice(0, 16).map(item => item.id));
    assert.equal(outstanding[0].id, 17);

    const reopened = openPopup();
    const response = await reopened.call("fetchPendingResponse");
    assert.deepEqual(reopened.applied, completions.slice(16).map(item => item.id));
    assert.deepEqual(reopened.pageSizes, [16, 1, 0]);
    assert.deepEqual(normalized(response.currentRequest), pending);
    assert.deepEqual(outstanding, []);
});

test("popup runtime policy rejects unauthorized notifications without queue or UI effects", async () => {
    for (const activeReview of [false, true]) {
        const harness = activeReview ? await reviewedPopup() : popupHarness();
        if (!activeReview) { await harness.boot(); }
        harness.clearMessages();
        const worker = {
            id: harness.browser.runtime.id,
            url: harness.browser.runtime.getURL(""),
        };
        const message = {subject: "pendingRequestAvailable", workflowVersion: 5};
        const senders = [
            null,
            {},
            {url: worker.url},
            {...worker, id: ""},
            {...worker, id: "foreign-extension"},
            {id: worker.id},
            {...worker, url: harness.browser.runtime.getURL("popup.html")},
            {...worker, url: `${worker.url}?spoof=1`},
            {...worker, url: `${worker.url}#spoof`},
            {...worker, url: harness.browser.runtime.getURL("unknown.html")},
            {...worker, tab: {id: 3}},
            {...worker, url: "https://wallet.example", tab: {id: 3}, frameId: 0},
            {...worker, url: "https://wallet.example", tab: {id: 3}, frameId: 1},
            {...worker, url: "data:text/html,hello"},
        ];
        const denied = senders.map(sender => ({sender, message}));
        denied.push(...[
            "rpc", "message-to-wallet", "getResponse", "getLatestConfiguration", "disconnect",
            "approveRequest", "applyCompletedResponses", "updatePendingRequestBadge",
            "responsesReady", "workflowProbe", "manualSwitchIntent", "configurationInvalidated", "unknown",
        ].map(subject => ({sender: worker, message: {subject, workflowVersion: 5}})));
        denied.push(...[null, {...message, extra: true}, {...message, workflowVersion: 2}]
            .map(message => ({sender: worker, message})));
        const controller = harness.controller;
        const snapshot = () => ({
            revision: harness.queue.revision,
            snapshot: normalized(harness.queue.snapshot),
            fresh: harness.queue.isFresh,
            refresh: harness.queue.refresh,
            timers: [...harness.timers],
            timerCount: harness.timerHistory.length,
            visible: harness.visibleSnapshot(),
            closed: harness.model.closed,
        });
        const before = snapshot();
        harness.browser.storage.local.get = () => assert.fail("denied notification accessed storage");
        harness.browser.tabs.query = () => assert.fail("denied notification queried tabs");
        for (const {sender, message} of denied) {
            assert.deepEqual(harness.notify(message, sender), {returns: [false], responses: []});
        }
        await flushPopup();
        assert.equal(harness.controller, controller);
        assert.deepEqual(snapshot(), before);
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.workerMessages, []);
        assert.deepEqual(harness.tabMessages, []);
    }
});

test("a pending-request notification refreshes an already-open idle popup", async () => {
    const harness = popupHarness();
    await harness.boot();
    const request = pendingRequest(60, 60);
    harness.model.requests = [request];
    harness.notify();
    assert.equal(harness.timers.get(harness.queue.refresh.timer).delay, 0);
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.controller.request.requestToken, request.requestToken);
    assert.deepEqual(normalized(harness.queue.snapshot.currentRequest), request);
});

test("a pending-request notification fences a stale initial empty queue", async () => {
    const initial = deferred();
    const request = pendingRequest(61, 61);
    let reads = 0;
    const harness = popupHarness({native: (message, fallback) =>
        message.subject === "getPendingRequests" && ++reads === 1
            ? initial.promise : fallback(message),
    });
    await harness.boot();
    harness.model.requests = [request];
    harness.notify();
    initial.resolve(popupQueueSnapshot());
    await flushPopup();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 2);
    assert.equal(harness.controller.request.requestToken, request.requestToken);
    assert.equal(harness.workerMessages.some(message => message.subject === "getLatestConfiguration"), false);
});

test("notification bursts coalesce into one scheduled refresh and one necessary follow-up", async () => {
    const harness = popupHarness();
    await harness.boot();
    harness.clearMessages();
    harness.timerHistory.length = 0;
    const firstRead = deferred();
    const request = pendingRequest(62, 62);
    let reads = 0;
    harness.handlers.native = (message, fallback) =>
        message.subject === "getPendingRequests" && ++reads === 1
            ? firstRead.promise : fallback(message);

    for (let index = 0; index < 3; index += 1) { harness.notify(); }
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 0).length, 1);
    assert.equal(harness.nativeMessages.length, 0);
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(reads, 1);
    const flight = harness.queue.refresh.promise;
    assert.equal(harness.queue.refreshQueue(), flight);
    for (let index = 0; index < 3; index += 1) { harness.notify(); }
    harness.model.requests = [request];
    firstRead.resolve(popupQueueSnapshot());
    await flight;
    await flushPopup();

    assert.equal(reads, 2);
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 0).length, 1);
    assert.equal(harness.controller.request.requestToken, request.requestToken);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(harness.queue.isFresh, true);
    assert.equal(harness.workerMessages.some(message => message.subject === "getLatestConfiguration"), false);
});

function reviewQueueTimer(harness, delay = 15_000) {
    const timer = harness.controller.timerId;
    assert.equal(harness.timers.size, 1);
    assert.equal(harness.timers.get(timer)?.delay, delay);
    return timer;
}

test("a queue notification preserves active choices and the next check advances after expiry", async () => {
    const harness = await reviewedPopup(selectionState);
    const controller = harness.controller;
    await harness.get("accounts-list").children[0].click();
    const selected = normalized(controller.presentation.accounts);
    const accountRow = harness.get("accounts-list").children[0];
    const review = controller.state;
    const next = pendingRequest(63, 63);
    const indicator = harness.get("queue-indicator");
    assert.equal(indicator.classList.contains("hidden"), true);
    harness.model.requests = [controller.request, next];

    harness.notify();
    const check = reviewQueueTimer(harness, 0);
    harness.notify();
    assert.equal(reviewQueueTimer(harness, 0), check);
    await harness.fire(check);
    assert.equal(indicator.classList.contains("hidden"), false);
    assert.equal(indicator.textContent, "1 of 2");
    assert.equal(harness.queue.isFresh, false);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(harness.controller, controller);
    assert.equal(controller.state, review);
    assert.deepEqual(normalized(controller.presentation.accounts), selected);
    assert.equal(harness.get("accounts-list").children[0], accountRow);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getPendingRequests"]);
    const {id, requestToken} = controller.request;
    assert.deepEqual(harness.nativeMessages[0].payload, {id, requestToken});

    harness.model.requests = [controller.request];
    await harness.fire(reviewQueueTimer(harness));
    assert.equal(indicator.classList.contains("hidden"), true);
    assert.equal(indicator.textContent, "");
    assert.equal(harness.get("accounts-list").children[0], accountRow);
    assert.deepEqual(normalized(controller.presentation.accounts), selected);

    harness.model.requests = [next];
    harness.model.completed = [controller.request];
    harness.setState(next, selectionState(next));
    await harness.fire(reviewQueueTimer(harness));
    assert.equal(controller.isActive, false);
    assert.equal(harness.controller.request.requestToken, next.requestToken);
    assert.deepEqual(harness.model.completed, []);
    assert.deepEqual(harness.nativeMessages.filter(message => message.subject === "getApprovalState")
        .map(message => message.requestToken), [next.requestToken]);
    reviewQueueTimer(harness);
});

test("transaction refreshes keep the queue count current without resetting fee refresh backoff", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const indicator = harness.get("queue-indicator");
    let now = 600;
    harness.context.performance.now = () => now;
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 1200);
    harness.model.requests.push(pendingRequest(63, 63));
    now = 1500;
    harness.notify();
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(indicator.textContent, "1 of 2");
    assert.equal(harness.timers.get(controller.timerId).delay, 300);
    now = 1700;
    harness.notify();
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(harness.timers.get(controller.timerId).delay, 100);
    now = 1800;
    await harness.fire(controller.timerId);
    assert.equal(harness.nativeMessages.at(-1).subject, "getApprovalState");
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 2400);

    harness.model.requests = [controller.request];
    now = 16_700;
    await harness.fire(harness.followUpTimerId());
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(indicator.classList.contains("hidden"), true);
    assert.equal(harness.controller, controller);
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 4800);
});

test("a delayed queue timer yields to a transaction refresh that is now due", async () => {
    const harness = await reviewedPopup(transactionState);
    harness.context.performance.now = () => 599;
    harness.notify();
    const timer = reviewQueueTimer(harness, 0);
    harness.context.performance.now = () => 600;
    await harness.fire(timer);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getApprovalState"]);
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(harness.nativeMessages.at(-1).subject, "getPendingRequests");
});

test("an overdue transaction refresh runs before notifications received during a queue check", async () => {
    const harness = await reviewedPopup(transactionState);
    const gate = deferred();
    let now = 550;
    harness.context.performance.now = () => now;
    harness.handlers.native = async (message, fallback) => {
        if (message.subject === "getPendingRequests") { await gate.promise; }
        return fallback(message);
    };
    harness.notify();
    await harness.fire(reviewQueueTimer(harness, 0));
    now = 650;
    harness.notify();
    gate.resolve();
    await flushPopup();
    const refresh = harness.controller.timerId;
    assert.equal(harness.timers.get(refresh).delay, 0);
    harness.notify();
    assert.equal(harness.controller.timerId, refresh);
    await harness.fire(refresh);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getPendingRequests", "getApprovalState"]);
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(harness.nativeMessages.at(-1).subject, "getPendingRequests");
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 1200);
});

test("expired message and chain reviews advance without a decision or a notification", async () => {
    for (const stateFor of [messageState, addChainState]) {
        const harness = await reviewedPopup(stateFor);
        const original = harness.controller;
        const next = pendingRequest(original.request.id, 2);
        harness.model.requests = [next];
        harness.setState(next, messageState(next, {title: "Next request"}));
        await harness.fire(reviewQueueTimer(harness));
        assert.equal(original.isActive, false);
        assert.equal(harness.controller.request.requestToken, next.requestToken);
        assert.equal(harness.get("request-title").textContent, "Next request");
        assert.deepEqual(approvalMessages(harness), []);
        harness.model.requests = [];
        await harness.fire(reviewQueueTimer(harness));
        assert.equal(harness.model.closed, 1);
        assert.equal(harness.controller, null);
        assert.ok([...harness.timers.values()].every(timer => timer.delay !== 15_000));
    }
});

test("a failed queue check preserves the review and retries without reloading its contents", async () => {
    const harness = await reviewedPopup(messageState);
    const controller = harness.controller;
    const before = harness.visibleSnapshot();
    for (const reply of [() => { throw new Error("Transport failure"); }, () => ({status: "unavailable"}),
        message => nativeAdmissionRejection(message.id), () => ({currentReviewPending: false})]) {
        harness.handlers.native = reply;
        harness.notify();
        await harness.fire(reviewQueueTimer(harness, 0));
        assert.equal(harness.controller, controller);
        assert.deepEqual(harness.visibleSnapshot(), before);
        reviewQueueTimer(harness);
    }
    assert.ok(harness.nativeMessages.every(message => message.subject === "getPendingRequests"));
});

test("notifications during an approval read or page change expedite the next queue check", async () => {
    for (const paging of [false, true]) {
        const harness = await reviewedPopup(request => messageState(request, {messagePageCount: 2}));
        const original = harness.controller.request;
        const next = pendingRequest(original.id, 2);
        const delayed = deferred();
        harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" &&
            message.requestToken === original.requestToken ? delayed.promise : fallback(message);
        const reading = paging ? harness.get("message-next").click() : harness.controller.readState();
        await flushPopup();
        harness.model.requests = [next];
        harness.notify();
        harness.notify();
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getApprovalState"]);
        delayed.resolve(commandReply(messageState(original, {messagePage: paging ? 1 : 0, messagePageCount: 2})));
        await reading;
        await harness.fire(reviewQueueTimer(harness, 0));
        assert.deepEqual(harness.nativeMessages[1].payload, {id: original.id, requestToken: original.requestToken});
        assert.equal(harness.controller.request.requestToken, next.requestToken);
        assert.deepEqual(approvalMessages(harness), []);
        reviewQueueTimer(harness);
    }
});

test("an explicit read that supersedes an expedited check keeps the notification pending", async () => {
    const harness = await reviewedPopup(selectionState);
    const first = harness.controller.request;
    const delayed = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getPendingRequests"
        ? delayed.promise : fallback(message);
    harness.notify();
    await harness.fire(reviewQueueTimer(harness, 0));
    await harness.controller.readState();
    const retry = harness.controller.timerId;
    delayed.resolve(popupQueueSnapshot());
    await flushPopup();
    assert.equal(reviewQueueTimer(harness, 0), retry);
    harness.handlers.native = null;
    await harness.fire(retry);
    assert.equal(harness.controller.request, first);
    reviewQueueTimer(harness);
});

test("a notification during a pending review check triggers one fresh check", async () => {
    const harness = await reviewedPopup();
    const first = harness.controller.request;
    const suspended = deferred();
    harness.handlers.native = () => suspended.promise;
    await harness.fire(reviewQueueTimer(harness));
    const next = pendingRequest(9, 3);
    harness.model.requests = [next];
    harness.notify();
    harness.notify();
    harness.handlers.native = null;
    suspended.resolve(popupQueueSnapshot([first], [], first));
    await flushPopup();
    assert.equal(harness.nativeMessages.length, 1);
    await harness.fire(reviewQueueTimer(harness, 0));
    assert.equal(harness.controller.request.requestToken, next.requestToken);
    reviewQueueTimer(harness);
});

test("an older queue check cannot interrupt a decision or retire its replacement", async () => {
    const harness = await reviewedPopup();
    const original = harness.controller;
    const read = deferred();
    const decision = deferred();
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getPendingRequests") { return read.promise; }
        if (message.subject === "approveRequest") { return decision.promise; }
        return fallback(message);
    };
    await harness.fire(reviewQueueTimer(harness));
    const approving = original.approveCurrent();
    await flushPopup();
    read.resolve(popupQueueSnapshot());
    await flushPopup();
    assert.equal(harness.controller, original);
    assert.equal(original.isSubmitting, true);
    assert.equal(approvalMessages(harness).length, 1);
    const replacement = pendingRequest(8, 2);
    await harness.show([replacement]);
    decision.resolve(commandReply({id: original.request.id, state: "missing", actions: []}));
    await approving;
    assert.equal(harness.controller.request.requestToken, replacement.requestToken);
    reviewQueueTimer(harness);
});

test("a failed refresh retains the badge without scheduling automatic retries", async () => {
    const harness = await reviewedPopup();
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getPendingRequests") { throw new Error("Unavailable"); }
        return fallback(message);
    };
    await harness.controller.reconcile();
    await flushPopup();
    const failed = harness.queue.snapshot;
    assert.equal(failed.kind, "failed");
    assert.equal(harness.queue.isFresh, true);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(harness.model.closed, 0);
    assert.equal(harness.workerMessages.some(message => message.subject === "updatePendingRequestBadge"), false);
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    assert.equal(harness.timers.size, 0);

    harness.notify();
    assert.equal(harness.queue.snapshot, failed);
    assert.equal(harness.queue.isFresh, false);
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.queue.snapshot.kind, "failed");
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(harness.timers.size, 0);
    assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 2);
    await harness.queue.refreshIdleStatus();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 3);
    assert.equal(harness.workerMessages.some(message => message.subject === "updatePendingRequestBadge"), false);
});

test("DOM visibility changes cannot enable idle switching or replace an active review", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    harness.get("screen-request").classList.add("hidden");
    harness.get("screen-idle").classList.remove("hidden");
    harness.get("idle-switch-account").disabled = false;
    await harness.queue.switchAccountFromIdle();
    await harness.queue.refreshIdleStatus();
    harness.notify();
    await harness.queue.refreshQueue();
    assert.equal(controller.isActive, true);
    assert.equal(harness.controller, controller);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.tabMessages, []);
});

test("an invalidation before the empty-result close check prevents closure", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    harness.model.requests = [];
    let invalidated = false;
    harness.browser.tabs.query = () => {
        if (harness.queue.presentation.kind === "idle" && !invalidated) {
            assert.equal(harness.queue.isEmpty, true);
            invalidated = true;
            harness.notify();
        }
        return Promise.resolve([harness.tab]);
    };
    await controller.reconcile();
    await flushPopup();
    assert.equal(invalidated, true);
    assert.equal(harness.model.closed, 0);
    assert.equal(harness.queue.isFresh, false);
    assert.equal(harness.get("idle-switch-account").disabled, true);
    const next = pendingRequest(64, 64);
    harness.model.requests = [next];
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.controller.request.requestToken, next.requestToken);
    assert.equal(harness.model.closed, 0);
});

test("idle operation ownership prevents repeat actions even if controls are enabled", async () => {
    const admission = deferred();
    const harness = await manualSwitchHarness(() => admission.promise);
    const switching = harness.queue.switchAccountFromIdle();
    await flushPopup();
    harness.get("idle-switch-account").disabled = false;
    harness.get("idle-check-status").disabled = false;
    await harness.queue.switchAccountFromIdle();
    await harness.queue.refreshIdleStatus();
    assert.equal(harness.tabMessages.length, 1);
    assert.deepEqual(harness.nativeMessages, []);
    admission.resolve(manualSwitchAcknowledgement());
    await switching;

    const recovery = await idleRecoveryRefreshHarness();
    const lookup = deferred();
    let lookups = 0;
    recovery.browser.tabs.query = () => { lookups += 1; return lookup.promise; };
    const refreshing = recovery.queue.refreshIdleStatus();
    await flushPopup();
    recovery.get("idle-check-status").disabled = false;
    await recovery.queue.refreshIdleStatus();
    assert.equal(lookups, 1);
    lookup.resolve([recovery.tab]);
    await refreshing;
    assert.equal(recovery.model.closed, 1);
});

async function manualSwitchHarness(sendMessage) {
    const harness = popupHarness({tab: message => sendMessage(harness.tabMessages.length, message)});
    await harness.boot();
    harness.clearMessages();
    harness.timerHistory.length = 0;
    return harness;
}

function manualSwitchAcknowledgement(overrides = {}) {
    return {kind: "accepted", configurationKey: "https://wallet.example", ...overrides};
}

test("manual Switch Account sends one exact stateless intent with a full native admission window", async () => {
    const harness = await manualSwitchHarness(async () => manualSwitchAcknowledgement());
    const queue = deferred();
    harness.handlers.native = () => queue.promise;
    const switching = harness.queue.switchAccountFromIdle();
    await flushPopup();
    assert.deepEqual(harness.tabMessages, [{
        id: harness.tab.id,
        message: {
            configurationKey: "https://wallet.example",
            subject: "manualSwitchIntent",
            workflowVersion: 5,
        },
    }]);
    assert.equal(harness.nativeMessages.length, 1);
    assert.equal(harness.nativeMessages[0].subject, "getPendingRequests");
    assert.equal(harness.get("idle-switch-account").disabled, true);
    assert.equal(harness.timerHistory[0].delay, 60_000);
    queue.resolve(popupQueueSnapshot());
    await switching;
});

test("manual Switch Account waits for native admission and completion draining", async () => {
    const harness = await manualSwitchHarness(() => new Promise(resolve => {
        harness.context.setTimeout(() => resolve(manualSwitchAcknowledgement()), 57_000);
    }));
    const pending = harness.queue.switchAccountFromIdle();
    await flushPopup();
    const next = [...harness.timers.values()].sort((left, right) => left.delay - right.delay)[0];
    await harness.fire(next.id);
    await pending;
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(harness.nativeMessages[0]?.subject, "getPendingRequests");
    assert.notEqual(harness.get("idle-connection").textContent, "Failed to load");
    assert.equal(harness.timers.size, 0);
});

test("manual Switch Account refreshes the native queue on acceptance", async () => {
    const harness = await manualSwitchHarness(async () => manualSwitchAcknowledgement());
    await harness.get("idle-switch-account").click();
    assert.equal(harness.nativeMessages.length, 1);
    assert.equal(harness.nativeMessages[0].subject, "getPendingRequests");
    assert.equal(harness.queue.isEmpty, true);
    assert.notEqual(harness.get("idle-connection").textContent, "Failed to load");
});

test("manual Switch Account shows terminal errors and permits retry", async () => {
    for (const error of [
        {code: -32603, message: "Too many account switches are pending. Finish one, then try again."},
        {code: 4001, message: "Canceled"},
        {code: 4100, message: "Authorization changed while the request was pending"},
    ]) {
        const harness = await manualSwitchHarness(async attempt => attempt === 1
            ? ({kind: "error", message: error.message})
            : manualSwitchAcknowledgement());
        await harness.get("idle-switch-account").click();
        assert.equal(harness.get("idle-connection").textContent, error.message);
        assert.equal(harness.get("idle-switch-account").disabled, false);
        assert.equal(harness.get("idle-switch-account").classList.contains("hidden"), false);
        assert.deepEqual(harness.nativeMessages, []);
        assert.equal(harness.tabMessages.length, 1);

        await harness.get("idle-switch-account").click();
        assert.equal(harness.tabMessages.length, 2);
        assert.equal(harness.nativeMessages[0].subject, "getPendingRequests");
    }
});

test("an earlier idle configuration read cannot overwrite a manual Switch Account error", async () => {
    const configuration = deferred();
    const error = {code: -32603, message: "Too many account switches are pending. Finish one, then try again."};
    const harness = popupHarness({
        worker: (message, fallback) => message.subject === "getLatestConfiguration"
            ? configuration.promise : fallback(message),
        tab: () => ({kind: "error", message: error.message}),
    });
    await harness.boot();
    await harness.get("idle-switch-account").click();
    configuration.resolve({kind: "configuration", ethereumAddress: "", solanaPublicKey: null});
    await flushPopup();
    assert.equal(harness.get("idle-connection").textContent, error.message);
    assert.equal(harness.get("idle-switch-account").disabled, false);
});

test("manual Switch Account rejects undefined malformed and cross-key replies", async () => {
    for (const response of [
        undefined,
        {id: 41, name: "switchAccount"},
        {admissionDeadline: Date.now() + 60_000, configurationKey: "https://wallet.example",
            id: 41, subject: "manualSwitchInFlight", workflowVersion: 5},
        manualSwitchAcknowledgement({configurationKey: "https://other.example"}),
        manualSwitchAcknowledgement({id: "41"}),
        manualSwitchAcknowledgement({requestToken: requestToken(41)}),
        {kind: "error", message: ""},
    ]) {
        const harness = await manualSwitchHarness(async () => response);
        await harness.get("idle-switch-account").click();
        assert.equal(harness.get("idle-switch-account").disabled, false);
        assert.deepEqual(harness.nativeMessages, []);
        assert.equal(harness.get("idle-connection").textContent, "Failed to load");
    }
});

test("manual Switch Account repeats the same intent after transport failure", async () => {
    const harness = await manualSwitchHarness(async attempt => {
        if (attempt === 1) { throw new Error("unavailable"); }
        return manualSwitchAcknowledgement();
    });
    await harness.get("idle-switch-account").click();
    assert.equal(harness.get("idle-switch-account").disabled, false);
    await harness.get("idle-switch-account").click();
    assert.equal(harness.tabMessages.length, 2);
    assert.deepEqual(harness.tabMessages[0].message, harness.tabMessages[1].message);
    assert.equal(harness.nativeMessages.length, 1);
    assert.equal(harness.nativeMessages[0].subject, "getPendingRequests");
});

for (const recovery of ["queue failure", "extension update"]) {
    test(`queue refresh labels its action after ${recovery}`, async () => {
        let queueFails = recovery === "queue failure";
        const harness = popupHarness({
            updateRecovery: recovery === "extension update",
            native: (message, fallback) => {
                if (queueFails) { throw new Error("Native unavailable"); }
                return fallback(message);
            },
            tab: message => ({
                buildVersion: previousBuildVersion,
                nonce: message.nonce,
                subject: "workflowProbe",
                workflowVersion: 5,
            }),
        });
        await harness.boot();
        const refresh = harness.get("idle-check-status");
        assert.equal(harness.get("idle-connection").textContent, recovery === "extension update"
            ? "Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost."
            : "Failed to load");
        assert.equal(refresh.textContent, recovery === "extension update" ? "Reload website" : "Refresh");
        assert.equal(refresh.classList.contains("hidden"), false);
        assert.equal(refresh.disabled, false);
        assert.equal(harness.get("idle-switch-account").disabled, true);

        queueFails = false;
        harness.handlers.tab = undefined;
        await refresh.click();
        assert.equal(refresh.classList.contains("hidden"), true);
        assert.equal(refresh.textContent, "Refresh");
        assert.equal(harness.get("idle-switch-account").disabled, false);
    });
}

function requestToken(value) {
    return `00000000-0000-0000-0000-${String(value).padStart(12, "0")}`;
}

function commandReply(approval, status = "ok") {
    return {status, approval};
}

function pendingRequest(id = 7, token = 1) {
    return {
        configurationKey: "https://wallet.example",
        id,
        requestToken: requestToken(token),
    };
}

function reviewIdentity(request) {
    return {id: request.id};
}

function messageState(request = pendingRequest(), overrides = {}, envelope = {}) {
    return {
        ...reviewIdentity(request),
        state: "review",
        actions: ["approve", "reject"],
        review: {
            account: {name: "Primary", address: "0x" + "1".repeat(40)},
            kind: "signMessage",
            meta: "Hello from the dapp",
            messagePage: 0,
            messagePageCount: 1,
            reviewToken: requestToken(101),
            title: "Sign message",
            ...overrides,
        },
        ...envelope,
    };
}

function addChainState(request, currencyDecimals = 18) {
    return {
        ...reviewIdentity(request), state: "review", actions: ["approve", "reject"],
        review: {kind: "addChain", reviewToken: requestToken(101), title: "Add network",
            chainName: "Custom", rpcURL: "https://rpc.example", chainId: "0x1234",
            currencySymbol: "<ETH>", currencyDecimals},
    };
}

function selectedIdentity(account) {
    const {accountIndex, address, coin} = account;
    return {accountIndex, address, coin};
}

function selectionState(request = pendingRequest(), overrides = {}, envelope = {}) {
    const accounts = overrides.accounts ?? [{
        name: "Primary",
        accountIndex: 0,
        address: "11111111111111111111111111111111",
        coin: "solana",
    }];
    return {
        ...reviewIdentity(request),
        state: "review",
        actions: ["approve", "reject"],
        review: {
            accounts,
            accountPage: 0,
            accountPageCount: 1,
            networkPage: 0,
            networkPageCount: 1,
            networkCatalogRevision: requestToken(201),
            selectedAccounts: accounts.slice(0, 1).map(selectedIdentity),
            allowsEmptySelection: false,
            canSelectNetwork: false,
            kind: "accountSelection",
            reviewToken: requestToken(101),
            title: "Connect",
            ...overrides,
        },
        ...envelope,
    };
}

function transactionState(request = pendingRequest(), overrides = {}, envelope = {}) {
    return {
        ...reviewIdentity(request),
        state: "review",
        actions: ["approve", "reject", "editTransaction", "setTransactionSpeed"],
        review: {
            account: {name: "Primary", address: "0x" + "1".repeat(40)},
            editor: {
                gasPriceGwei: "2",
                nonce: "1",
                suggestedGasPriceGwei: "3",
                usesEIP1559: false,
            },
            feeLines: ["Network fee: 0.001 ETH"],
            kind: "sendTransaction",
            networkName: "Ethereum",
            destination: "0x1234567890abcdef1234567890abcdef12345678",
            canBackOffRefresh: true,
            reviewToken: requestToken(101),
            slider: {maximum: 200, position: 100, visible: true},
            title: "Send transaction",
            ...overrides,
        },
        ...envelope,
    };
}

function approvalMessages(harness) { return harness.nativeMessages.filter(message => message.subject === "approveRequest"); }

function popupHarness(options = {}) {
    const states = new Map;
    const handlers = {native: options.native, worker: options.worker, tab: options.tab};
    const model = {
        completed: [],
        requests: options.requests || [],
        updateRecovery: options.updateRecovery === true,
    };
    const tab = {id: 3, incognito: false, url: "https://wallet.example/path"};
    const defaultNative = message => {
        if (message.subject === "getPendingRequests") {
            return popupQueueSnapshot(model.requests, model.completed, message.payload);
        }
        return commandReply(states.get(message.requestToken) || messageState(pendingRequest(message.id)));
    };
    const defaultWorker = message => {
        if (message.subject === "getLatestConfiguration") {
            return {kind: "configuration", ethereumAddress: "", solanaPublicKey: null};
        }
        if (message.subject === "applyCompletedResponses") {
            const tokens = new Set(message.items.map(item => item.requestToken));
            model.completed = model.completed.filter(item => !tokens.has(item.requestToken));
            return completionBatchReply(message);
        }
        return {status: "ok"};
    };
    const harness = createPopupHarness({
        model,
        tab,
        native: message => handlers.native ? handlers.native(message, defaultNative) : defaultNative(message),
        worker: message => handlers.worker ? handlers.worker(message, defaultWorker) : defaultWorker(message),
        storageGet: async () => ({workflowUpdateRecoveryNeeded: model.updateRecovery}),
        tabMessage: message => handlers.tab ? handlers.tab(message) : {
            buildVersion: packagedBuildVersion,
            nonce: message.nonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        },
    });
    const {context, nativeMessages, timers} = harness;
    Object.defineProperties(harness, {
        controller: {get: () => vm.runInContext("popupQueue?.currentRequest ?? null", context)},
        queue: {get: () => vm.runInContext("popupQueue", context)},
    });
    return Object.assign(harness, {
        handlers, states, tab,
        call(name, ...arguments_) { return vm.runInContext(name, context)(...arguments_); },
        setState(request, state) { states.set(request.requestToken, state); },
        async failTransport(controller = this.controller) {
            const handler = handlers.native;
            handlers.native = (message, fallback) => {
                if (message.subject === "rejectRequest") {
                    return Promise.reject(new Error("Native transport failed"));
                }
                return handler ? handler(message, fallback) : fallback(message);
            };
            await controller.reject();
            handlers.native = handler;
            nativeMessages.splice(nativeMessages.findIndex(message => message.subject === "rejectRequest"), 1);
        },
        async show(requests) {
            model.requests = requests;
            this.queue.snapshot = {kind: "ready", revision: this.queue.revision, ...popupQueueSnapshot(requests)};
            this.queue.presentSnapshot();
            await flushPopup();
            return this.controller;
        },
        followUpTimerId() {
            const delays = [400, 600, 1200, 2400, 4800, 9600, 10000];
            const matches = [...timers.values()].filter(timer => delays.includes(timer.delay));
            assert.ok(matches.length <= 1, "Expected at most one follow-up timer");
            return matches[0]?.id ?? null;
        },
    });
}

async function reviewedPopup(stateFor = messageState) {
    const request = pendingRequest();
    const harness = popupHarness({requests: [request]});
    harness.setState(request, stateFor(request));
    await harness.boot();
    harness.clearMessages();
    return harness;
}

test("retiring a request clears its rendered data, choices and row listeners before the queue returns", async () => {
    for (const stateFor of [
        request => messageState(request, {clusters: [{value: "devnet", label: "Devnet", isSelected: true}],
            requiresClusterSelection: false}),
        selectionState,
        request => transactionState(request, {dataInterpretation: "Transfer", manualNonce: "7", balance: "0.1 ETH"}),
    ]) {
        const harness = await reviewedPopup(stateFor);
        const controller = harness.controller;
        const rows = ["accounts-list", "clusters"].flatMap(id => [...harness.get(id).children]);
        for (const row of rows) { assert.equal(row.listenerCount("click"), 1); }
        const gate = deferred();
        harness.handlers.native = () => gate.promise;
        const pending = controller.reconcile();
        assert.equal(controller.isActive, false);
        assert.equal(controller.state, null);
        assert.equal(controller.presentedDecision, null);
        assert.deepEqual(normalized(controller.presentation), {});
        for (const row of rows) {
            assert.equal(row.listenerCount("click"), 0);
            assert.equal(row.isConnected, false);
        }
        for (const id of ["accounts-list", "clusters", "signing-account", "tx-account", "tx-fee-lines", "network-select"]) {
            assert.equal(harness.get(id).children.length, 0, id);
        }
        for (const id of ["request-host", "request-title", "message-meta", "tx-destination", "tx-balance", "tx-data", "tx-manual-nonce"]) {
            assert.equal(harness.get(id).textContent, "", id);
        }
        assert.equal(harness.get("edit-nonce").value, "");
        assert.equal(harness.get("edit-gas-price").value, "");
        assert.equal(harness.get("tx-slider")["aria-valuetext"], "");
        gate.resolve(popupQueueSnapshot());
        await pending;
    }
});

test("message and transaction reviews show the complete signing address under the saved label", async () => {
    for (const [state, id] of [[messageState, "signing-account"], [transactionState, "tx-account"]]) {
        const account = {name: "Savings", address: "0x" + "1234567890".repeat(4)};
        const harness = await reviewedPopup(request => state(request, {account}));
        const [label, address] = harness.get(id).children[0].children;
        assert.equal(label.textContent, account.name);
        assert.equal(address.className, "account-address");
        assert.equal(address.textContent, account.address);
    }
});

test("the account picker shows the full address below an unnamed account's short address", async () => {
    const account = selectionState().review.accounts[0];
    const shortName = "1111…1111";
    const harness = await reviewedPopup(request => selectionState(request, {
        accounts: [{...account, name: shortName}],
    }));
    const row = harness.get("accounts-list").children[0];
    const [name, address] = row.children[0].children;
    assert.equal(name.textContent, shortName);
    assert.equal(address.textContent, account.address);
    assert.equal(row["aria-label"], `${shortName} ${account.address}`);
});

test("an account named with its full address wraps and announces that address once", async () => {
    const account = selectionState().review.accounts[0];
    const harness = await reviewedPopup(request => selectionState(request, {
        accounts: [{...account, name: account.address}],
    }));
    const row = harness.get("accounts-list").children[0];
    const lines = row.children[0].children;
    assert.equal(lines.length, 1);
    assert.equal(lines[0].className, "account-address");
    assert.equal(lines[0].textContent, account.address);
    assert.equal(row["aria-label"], account.address);
});

test("refreshed account names preserve the current picker selection", async () => {
    const harness = await reviewedPopup(selectionState);
    const reply = deferred();
    harness.handlers.native = () => reply.promise;
    const pendingRead = harness.controller.readState({refresh: true});
    await flushPopup();
    await harness.get("accounts-list").children[0].click();
    const request = harness.controller.request;
    const account = {...selectionState(request).review.accounts[0], name: "Savings"};
    reply.resolve(commandReply(selectionState(request, {accounts: [account]})));
    await pendingRead;
    await flushPopup();

    const row = harness.get("accounts-list").children[0];
    assert.equal(row["aria-label"], `Savings ${account.address}`);
    assert.equal(row["aria-pressed"], "false");
    assert.equal(harness.followUpTimerId(), null);
});

test("a replacement review clears the previous choice and never adopts the new suggestion", async () => {
    const first = selectionState().review.accounts[0];
    const second = {...first, accountIndex: 2, name: "Second"};
    const reviewToken = requestToken(102);
    for (const location of ["visible", "off-page", "removed"]) {
        const harness = await reviewedPopup(request => selectionState(request, {
            accounts: [first, second], allowsEmptySelection: true,
        }));
        const {request} = harness.controller;
        const reply = deferred();
        harness.handlers.native = () => reply.promise;
        const pendingRead = harness.controller.readState({refresh: true});
        await flushPopup();
        await harness.get("accounts-list").children[1].click();
        const state = selectionState(request, {
            reviewToken, accounts: location === "visible" ? [first, second] : [first],
            accountPageCount: location === "off-page" ? 2 : 1,
        });
        harness.setState(request, state);
        reply.resolve(commandReply(state));
        await pendingRead;
        await flushPopup();
        harness.handlers.native = null;

        assert.equal(harness.controller.presentation.accounts, null);
        assert.ok(harness.get("accounts-list").children.every(row => row["aria-pressed"] === "false"));
        assert.equal(harness.get("button-approve").disabled, true);
        await harness.get("button-approve").emit("click");
        assert.equal(approvalMessages(harness).length, 0);
        if (location === "off-page") {
            harness.setState(request, selectionState(request, {
                reviewToken, accounts: [second], selectedAccounts: [selectedIdentity(first)],
                accountPage: 1, accountPageCount: 2,
            }));
            await harness.get("accounts-next").click();
            assert.equal(harness.get("button-approve").disabled, true);
        }
        await harness.get("accounts-list").children[location === "visible" ? 1 : 0].click();
        assert.equal(harness.get("button-approve").disabled, false);
        await harness.get("button-approve").click();
        const [approval] = approvalMessages(harness);
        assert.equal(approval.reviewToken, reviewToken);
        assert.deepEqual(approval.payload.selectedAccounts, [(location === "removed" ? first : second).accountIndex]);
    }
});

test("a replacement review requires a choice even when the first review had no accounts", async () => {
    const first = selectionState().review.accounts[0];
    const second = {...first, accountIndex: 2, name: "Second"};
    const harness = await reviewedPopup(request => selectionState(request, {accounts: [], selectedAccounts: []}));
    const {request} = harness.controller;
    const show = (accounts, token) => harness.setState(request, selectionState(request, {
        accounts, selectedAccounts: [selectedIdentity(accounts.at(-1))], reviewToken: requestToken(token),
    }));
    const selection = () => normalized(harness.controller.presentation.accounts);
    const approve = harness.get("button-approve");
    show([first], 102);
    await approve.click();
    assert.equal(selection(), null);
    assert.equal(approve.disabled, true);
    await harness.get("accounts-list").children[0].click();
    assert.deepEqual(selection(), [selectedIdentity(first)]);

    show([first, second], 102);
    await harness.controller.readState({refresh: true});
    assert.deepEqual(selection(), [selectedIdentity(first)]);
    assert.equal(approve.disabled, false);

    show([second], 103);
    await harness.controller.readState({refresh: true});
    assert.equal(selection(), null);
    assert.equal(approve.disabled, true);
    await approve.emit("click");
    assert.equal(approvalMessages(harness).length, 0);
    await harness.get("accounts-list").children[0].click();
    await approve.click();
    const [approval] = approvalMessages(harness);
    assert.equal(approval.reviewToken, requestToken(103));
    assert.deepEqual(approval.payload.selectedAccounts, [second.accountIndex]);
});

test("Ethereum approval requires a network choice when the initial review has no suggestion", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const main = {chainId: "0x1", name: "Ethereum", isSelected: false};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const stateFor = (request, networkPage = 0) => selectionState(request, {
        accounts: [account], canSelectNetwork: true, networks: networkPage === 0 ? [main] : [custom],
        networkPage, networkPageCount: 2,
    });
    const harness = await reviewedPopup(stateFor);
    const select = harness.get("network-select");
    const approve = harness.get("button-approve");
    assert.equal(select.value, "");
    assert.equal(select.children[0].textContent, "Select Network");
    assert.equal(approve.disabled, true);
    await approve.emit("click");
    assert.equal(approvalMessages(harness).length, 0);

    harness.setState(harness.controller.request, stateFor(harness.controller.request, 1));
    await harness.get("networks-next").click();
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, "");
    assert.equal(approve.disabled, true);
    select.value = custom.chainId;
    await select.emit("change");
    assert.equal(approve.disabled, false);
    await approve.click();
    assert.deepEqual(approvalMessages(harness)[0].payload, {
        chainId: custom.chainId, selectedAccounts: [account.accountIndex],
    });
});

test("Solana-only approval and disconnect remain available without a suggested Ethereum network", async () => {
    const ethereum = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const solana = selectionState().review.accounts[0];
    for (const disconnect of [false, true]) {
        const harness = await reviewedPopup(request => selectionState(request, {
            accounts: [ethereum, solana], canSelectNetwork: true, allowsEmptySelection: true,
            networks: [{chainId: "0x1", name: "Ethereum", isSelected: false}],
        }));
        const approve = harness.get("button-approve");
        assert.equal(approve.disabled, true);
        await harness.get("accounts-list").children[0].click();
        if (disconnect) {
            assert.equal(approve.textContent, "Disconnect");
        } else {
            await harness.get("accounts-list").children[1].click();
        }
        assert.equal(approve.disabled, false);
        await approve.click();
        assert.deepEqual(approvalMessages(harness)[0].payload, {
            selectedAccounts: disconnect ? [] : [solana.accountIndex],
        });
    }
});

test("a review refresh needs a fresh network choice when the selected chain disappears", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const main = {chainId: "0x1", name: "Ethereum", isSelected: true};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const stateFor = (request, networks) => selectionState(request, {
        accounts: [account], networks, canSelectNetwork: true,
    });
    const harness = await reviewedPopup(request => stateFor(request, [main, custom]));
    const {request} = harness.controller;
    const select = harness.get("network-select");
    const approve = harness.get("button-approve");
    assert.equal(select.value, main.chainId);

    const reply = deferred();
    harness.handlers.native = () => reply.promise;
    const pendingRead = harness.controller.readState({refresh: true});
    await flushPopup();
    select.value = custom.chainId;
    await select.emit("change");
    reply.resolve(commandReply(stateFor(request, [main])));
    await pendingRead;
    await flushPopup();

    assert.equal(select.value, "");
    assert.equal(select.children[0].textContent, "Select Network");
    assert.equal(approve.disabled, true);
    await approve.emit("click");
    assert.equal(approvalMessages(harness).length, 0);

    harness.handlers.native = null;
    harness.setState(request, stateFor(request, [main]));
    select.value = main.chainId;
    await select.emit("change");
    assert.equal(approve.disabled, false);
    harness.setState(request, stateFor(request, [{...custom, isSelected: true}, {...main, isSelected: false}]));
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, main.chainId);
    await approve.click();
    assert.deepEqual(approvalMessages(harness).map(message => message.payload.chainId), [main.chainId]);
});

test("an untouched Ethereum network stays selected until it disappears and requires a new choice", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const main = {chainId: "0x1", name: "Ethereum", isSelected: false};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: true, isCustom: true};
    const stateFor = (request, networks) => selectionState(request, {
        accounts: [account], networks, canSelectNetwork: true,
    });
    const harness = await reviewedPopup(request => stateFor(request, []));
    const setNetworks = networks => harness.setState(harness.controller.request, stateFor(harness.controller.request, networks));
    const select = harness.get("network-select");
    const approve = harness.get("button-approve");
    assert.equal(approve.disabled, true);

    setNetworks([main, custom]);
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, custom.chainId);
    setNetworks([{...main, isSelected: true}, {...custom, isSelected: false}]);
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, custom.chainId);

    setNetworks([main]);
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, "");
    assert.equal(approve.disabled, true);
    await approve.emit("click");
    assert.equal(approvalMessages(harness).length, 0);

    setNetworks([main, custom]);
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, "");
    assert.equal(approve.disabled, true);
    select.value = custom.chainId;
    await select.emit("change");
    await approve.click();
    assert.deepEqual(approvalMessages(harness).map(message => message.payload.chainId), [custom.chainId]);
});

test("removing the edited Ethereum network leaves a Solana-only selection available", async () => {
    const ethereum = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const solana = selectionState().review.accounts[0];
    const main = {chainId: "0x1", name: "Ethereum", isSelected: true};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const stateFor = (request, networks) => selectionState(request, {
        accounts: [ethereum, solana], canSelectNetwork: true, networks,
    });
    const harness = await reviewedPopup(request => stateFor(request, [main, custom]));
    const select = harness.get("network-select");
    select.value = custom.chainId;
    await select.emit("change");
    await harness.get("accounts-list").children[0].click();
    await harness.get("accounts-list").children[1].click();
    harness.setState(harness.controller.request, stateFor(harness.controller.request, [main]));
    await harness.controller.readState({refresh: true});

    assert.equal(select.value, "");
    assert.equal(harness.get("button-approve").disabled, false);
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness)[0].payload, {selectedAccounts: [solana.accountIndex]});
});

test("a replacement review offers an explicit disconnect only when empty selection is allowed", async () => {
    for (const [originallyAllowed, stillAllowed] of [[false, true], [true, false], [true, true]]) {
        const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: originallyAllowed}));
        await harness.get("accounts-list").children[0].click();
        const {request} = harness.controller;
        harness.setState(request, selectionState(request, {reviewToken: requestToken(102), allowsEmptySelection: stillAllowed}));
        await harness.controller.readState({refresh: true});
        assert.equal(harness.controller.presentation.accounts, null);
        assert.equal(harness.get("button-approve").disabled, !stillAllowed);
        if (stillAllowed) { assert.equal(harness.get("button-approve").textContent, "Disconnect"); }
        await harness.get("button-approve").emit("click");
        assert.deepEqual(approvalMessages(harness).map(message => message.payload.selectedAccounts), stillAllowed ? [[]] : []);
    }
});

test("an empty replacement catalog can still disconnect without restoring an old selection", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
    const {request} = harness.controller;
    harness.setState(request, selectionState(request, {
        reviewToken: requestToken(102), accounts: [], selectedAccounts: [], allowsEmptySelection: true,
    }));
    await harness.controller.readState({refresh: true});
    assert.equal(harness.get("accounts-list").children.length, 0);
    assert.equal(harness.get("button-approve").textContent, "Disconnect");
    assert.equal(harness.get("button-approve").disabled, false);
    await harness.get("button-approve").click();
    const [approval] = approvalMessages(harness);
    assert.equal(approval.reviewToken, requestToken(102));
    assert.deepEqual(approval.payload.selectedAccounts, []);
});

test("account and message reviews do not schedule extra name reads", async () => {
    for (const stateFor of [selectionState, messageState]) {
        const harness = await reviewedPopup(stateFor);
        assert.equal(harness.controller.interaction.kind, "viewing");
        assert.equal(harness.get("button-approve").disabled, false);
        assert.equal(harness.followUpTimerId(), null);
        assert.deepEqual(harness.nativeMessages, []);
    }
});

test("a late review refresh preserves the current page and selection", async () => {
    const page = {accountPage: 1, accountPageCount: 2};
    const harness = await reviewedPopup(request => selectionState(request, page));
    const reply = deferred();
    harness.handlers.native = () => reply.promise;
    const pendingRead = harness.controller.readState({refresh: true});
    await flushPopup();
    const {request, state} = harness.controller;
    assert.deepEqual(harness.nativeMessages.map(message => message.payload), [
        {accountPage: 1, networkPage: 0},
    ]);
    assert.equal(harness.get("button-approve").disabled, false);
    await harness.get("accounts-list").children[0].click();

    const account = {...state.review.accounts[0], name: "Migrated"};
    reply.resolve(commandReply(selectionState(request, {...page, accounts: [account]})));
    await pendingRead;
    await flushPopup();
    const row = harness.get("accounts-list").children[0];
    assert.equal(row["aria-label"], `Migrated ${account.address}`);
    assert.equal(row["aria-pressed"], "false");
    assert.equal(harness.followUpTimerId(), null);
});

test("paging during a late review read ignores its old page and displays recovered names", async () => {
    const initial = selectionState().review.accounts[0];
    const second = {...initial, accountIndex: 2};
    const pageState = (request, page, ready) => selectionState(request, {
        accountPage: page,
        accountPageCount: 2,
        accounts: page === 0 ? [initial] : [{...second, name: ready ? "Savings" : "1111…1111"}],
        selectedAccounts: [selectedIdentity(initial)],
    });
    const harness = await reviewedPopup(request => pageState(request, 0, false));
    const {request} = harness.controller;
    const refresh = deferred();
    const pageRead = deferred();
    let labelsReady = false;
    harness.handlers.native = async message => {
        if ((message.payload?.accountPage ?? 0) === 0) { await refresh.promise; }
        else { await pageRead.promise; }
        return commandReply(pageState(request, message.payload?.accountPage ?? 0, labelsReady));
    };
    const pendingRead = harness.controller.readState({refresh: true});
    await flushPopup();
    const next = harness.get("accounts-next").click();
    await flushPopup();
    labelsReady = true;
    pageRead.resolve();
    await next;
    refresh.resolve();
    await pendingRead;
    await flushPopup();

    assert.equal(harness.controller.state.review.accountPage, 1);
    assert.equal(harness.get("accounts-list").children.at(-1)["aria-label"], `Savings ${second.address}`);
    assert.equal(harness.followUpTimerId(), null);
});

test("a message review refresh keeps the chosen Solana cluster", async () => {
    const clusters = [{value: "mainnetBeta", label: "Mainnet", isSelected: true},
        {value: "devnet", label: "Devnet", isSelected: false}];
    const harness = await reviewedPopup(request => messageState(request, {clusters, requiresClusterSelection: false}));
    await harness.get("clusters").children[1].click();
    const request = harness.controller.request;
    harness.setState(request, messageState(request, {account: {name: "Savings", address: "0x" + "1".repeat(40)},
        clusters, requiresClusterSelection: false}));
    await harness.controller.readState({refresh: true});
    assert.equal(harness.get("signing-account").children[0].children[0].textContent, "Savings");
    assert.equal(harness.get("clusters").children[1]["aria-pressed"], "true");
    assert.equal(harness.followUpTimerId(), null);
});

test("full popup boot renders FIFO requests through the production controller", async () => {
    const first = pendingRequest(9, 1);
    const second = pendingRequest(1, 2);
    const harness = popupHarness({requests: [first, second]});
    harness.setState(first, messageState(first));
    harness.setState(second, messageState(second, {title: "Second request"}));

    await harness.boot();

    assert.equal(harness.controller.constructor.name, "PopupRequestController");
    assert.equal(harness.controller.request.requestToken, first.requestToken);
    assert.equal(harness.get("queue-indicator").textContent, "1 of 2");
    assert.equal(harness.get("request-title").textContent, "Sign message");
    assert.equal(harness.get("section-message").classList.contains("hidden"), false);
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), [
        "getPendingRequests", "getApprovalState",
    ]);
    assert.equal(harness.nativeMessages[1].payload, undefined);
    assert.ok(harness.nativeMessages.every(message => message.__bwContext.source === "popup" && message.__bwContext.privateBrowsing === false));
});

test("malformed queue metadata fails closed without draining completed responses", async () => {
    let metadata = {strings: {refresh: "Do not apply", cancel: 7}, layoutDirection: "auto"};
    const request = pendingRequest(3, 3);
    const harness = popupHarness({requests: [request], native: (message, fallback) => {
        const response = fallback(message);
        return message.subject === "getPendingRequests" ? {...response, ...metadata} : response;
    }});
    harness.model.completed = [completedResponse(1), completedResponse(2)];
    harness.setState(request, messageState(request));
    await harness.boot();
    assert.equal(harness.queue.snapshot.kind, "failed");
    assert.equal(harness.controller, null);
    assert.equal(harness.workerMessages.some(message => message.subject === "applyCompletedResponses"), false);
    assert.equal(harness.model.completed.length, 2);
    assert.equal(harness.get("idle-check-status").textContent, "Refresh");
    assert.equal(harness.document.documentElement.dir, undefined);

    metadata = {strings: {refresh: "Refresh"}, layoutDirection: "ltr"};
    await harness.queue.refreshIdleStatus();
    await flushPopup();
    assert.deepEqual(harness.model.completed, []);
    assert.equal(harness.controller.request.requestToken, request.requestToken);
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness).length, 1);
});

test("a busy opening read retries and polls until the review is shown", async () => {
    const request = pendingRequest();
    let reads = 0;
    const harness = popupHarness({requests: [request], native: (message, fallback) => {
        if (message.subject !== "getApprovalState") { return fallback(message); }
        reads += 1;
        if (reads === 1) { return nativeAdmissionRejection(message.id); }
        if (reads === 2) { return commandReply({id: request.id, state: "working", actions: []}); }
        return fallback(message);
    }});

    await harness.boot();
    assert.equal(harness.controller.interaction.kind, "admissionRejected");
    await harness.get("button-approve").click();
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.controller.state.state, "review");
    assert.equal(harness.followUpTimerId(), null);

    const payloads = harness.nativeMessages.filter(message => message.subject === "getApprovalState").map(message => message.payload);
    assert.deepEqual(payloads, [undefined, undefined, undefined]);
});

test("popup admission overload requires observation and another click before approval", async () => {
    const request = pendingRequest();
    let overloaded = true;
    const harness = popupHarness({requests: [request], native: (message, fallback) => {
        if (message.subject === "getPendingRequests") {
            return {...fallback(message), strings: {busy: "Localized busy notice"}};
        }
        if (message.subject === "approveRequest" && overloaded) { return nativeAdmissionRejection(message.id); }
        return fallback(message);
    }});
    const state = transactionState(request);
    harness.setState(request, state);
    await harness.boot();
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness).length, 1);
    assert.equal(harness.controller.interaction.kind, "admissionRejected");
    assert.equal(harness.get("request-error").textContent, "Localized busy notice");
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.deepEqual(normalized(harness.controller.state), state);
    assert.equal(harness.nativeMessages.some(message => message.subject === "retryApproval"), false);
    overloaded = false;
    const afterRejection = harness.nativeMessages.length;
    await harness.get("button-approve").click();
    assert.deepEqual(harness.nativeMessages.slice(afterRejection).map(message => message.subject), ["getApprovalState"]);
    assert.equal(approvalMessages(harness).length, 1);
    assert.equal(harness.controller.interaction.kind, "viewing");
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness).length, 2);
});

test("overloaded popup observation cannot enable a stale approval", async () => {
    const request = pendingRequest();
    let rejectReads = false;
    const harness = popupHarness({requests: [request], native: (message, fallback) => {
        if (message.subject === "approveRequest" || message.subject === "getApprovalState" && rejectReads) {
            return nativeAdmissionRejection(message.id);
        }
        return fallback(message);
    }});
    harness.setState(request, messageState(request));
    await harness.boot();
    await harness.get("button-approve").click();
    rejectReads = true;
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness).length, 1);
    assert.equal(harness.controller.interaction.kind, "admissionRejected");
    assert.equal(harness.nativeMessages.some(message => message.subject === "retryApproval"), false);
    rejectReads = false;
    harness.setState(request, {id: request.id, state: "working", actions: []});
    await harness.get("button-approve").click();
    assert.equal(harness.controller.state.state, "working");
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(approvalMessages(harness).length, 1);
});

test("queue overload and permanent completion refusals preserve queued work without clearing the badge", async () => {
    for (const stage of ["queue", "completion"]) {
        const request = pendingRequest();
        const harness = popupHarness({requests: [request],
            native: (message, fallback) => message.subject === "getPendingRequests" && stage === "queue"
                ? nativeAdmissionRejection(message.id) : fallback(message),
            worker: (message, fallback) => message.subject === "applyCompletedResponses"
                ? nativeAdmissionRejection(message.id, "request_too_large") : fallback(message),
        });
        harness.model.completed = [completedResponse(2)];
        await harness.boot();
        assert.equal(harness.queue.snapshot.kind, "failed");
        assert.equal(harness.queue.isEmpty, false);
        assert.equal(harness.model.closed, 0);
        assert.equal(harness.model.completed.length, 1);
        assert.equal(harness.get("idle-connection").textContent,
            stage === "queue" ? "Big Wallet is busy. Try again shortly." : "Failed to load");
        assert.equal(harness.queue.snapshot.rejection.reason, stage === "queue" ? "busy" : "request_too_large");
        assert.equal(harness.workerMessages.some(message => message.subject === "updatePendingRequestBadge"), false);
        assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 1);
    }
});

test("a busy completion rereads the queue and presents the next request without resubmitting a decision", async () => {
    const next = pendingRequest(3, 3);
    const harness = popupHarness({requests: [next], worker: (message, fallback) =>
        message.subject === "applyCompletedResponses" ? nativeAdmissionRejection(message.id) : fallback(message)});
    harness.model.completed = [completedResponse(2)];
    harness.setState(next, messageState(next));
    await harness.boot();
    assert.equal(harness.queue.snapshot.kind, "ready");
    assert.equal(harness.controller.request.requestToken, next.requestToken);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.deepEqual(harness.model.completed, [completedResponse(2)]);
    assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 2);
    assert.equal(harness.workerMessages.filter(message => message.subject === "applyCompletedResponses").length, 1);
    assert.equal(approvalMessages(harness).length, 0);
});

test("persistent queue overload stops after bounded automatic reads and still offers manual refresh", async () => {
    const harness = popupHarness({native: message => nativeAdmissionRejection(message.id)});
    await harness.boot();
    for (let retry = 0; retry < 2; retry++) {
        assert.equal(harness.timers.get(harness.queue.refresh.timer).delay, 500);
        await harness.fire(harness.queue.refresh.timer);
    }
    assert.equal(harness.nativeMessages.filter(message => message.subject === "getPendingRequests").length, 3);
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(harness.queue.isEmpty, false);
    assert.equal(harness.get("idle-check-status").disabled, false);
    assert.equal(harness.model.closed, 0);
});

test("unknown approval display fields prevent approval until a valid refresh", async () => {
    for (const stateFor of [messageState, transactionState, selectionState]) {
        const request = pendingRequest();
        const state = stateFor(request);
        const harness = popupHarness({requests: [request]});
        harness.setState(request, {...state, displayMetadata: {label: "Unexpected"}, canApprove: true});
        await harness.boot();
        assert.equal(harness.controller.interaction.kind, "failed");
        await harness.get("button-approve").click();
        assert.equal(approvalMessages(harness).length, 0);
        harness.setState(request, state);
        await harness.get("button-approve").click();
        assert.equal(harness.controller.interaction.kind, "viewing");
        await harness.get("button-approve").click();
        assert.equal(approvalMessages(harness).length, 1);
    }
});

test("extra capabilities and malformed approval content are rejected together", async () => {
    const request = pendingRequest();
    const extras = {canApprove: true, canReject: true, reviewToken: requestToken(102)};
    const error = {id: request.id, state: "error", actions: ["reject"], error: "Failed"};
    const harness = popupHarness({requests: [request]});
    harness.setState(request, {...error, ...extras});
    await harness.boot();
    assert.equal(harness.controller.interaction.kind, "failed");
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness).length, 0);
    assert.equal(harness.get("button-reject").disabled, true);
    for (const state of [
        messageState(request, {}, {id: request.id + 1}),
        messageState(request, {reviewToken: "invalid"}),
        messageState(request, {meta: undefined}),
        messageState(request, {}, {actions: ["unknown"]}),
    ]) {
        assert.equal(harness.call("BigWalletPopupWire.decodeApprovalState", {...state, ...extras}, request.id), null);
    }
});

test("malformed account images reject the review without modifying its source", async () => {
    const request = pendingRequest();
    for (const original of [messageState(request), transactionState(request), selectionState(request)]) {
        for (const image of [null, false, 7, {}, []]) {
            const response = {...original, review: Object.freeze({...original.review,
                ...(original.review.account ? {account: Object.freeze({...original.review.account, icon: image})} : {}),
                ...(original.review.accounts ? {accounts: Object.freeze(original.review.accounts.map(account => Object.freeze({...account, icon: image})))} : {}),
            })};
            Object.freeze(response);
            const before = normalized(response);
            const harness = popupHarness({requests: [request]});
            harness.setState(request, response);
            await harness.boot();
            assert.equal(harness.controller.interaction.kind, "failed");
            await harness.get("button-approve").click();
            assert.equal(approvalMessages(harness).length, 0);
            assert.deepEqual(normalized(response), before);
        }
    }
});

test("approval reviews preserve account images", async () => {
    for (const images of [{}, {icon: "data:image/png;base64,aW1hZ2U="}]) {
        const request = pendingRequest();
        const response = messageState(request, {
            account: {name: "Primary", address: "0x" + "1".repeat(40), ...(images.icon ? {icon: images.icon} : {})},
        });
        const harness = popupHarness({requests: [request]});
        harness.setState(request, response);

        await harness.boot();

        assert.deepEqual(normalized(harness.controller.state), response);
        const accountImages = harness.get("signing-account").children.filter(child => child.className === "account-icon");
        assert.equal(accountImages.length, images.icon ? 1 : 0);
        if (images.icon) { assert.equal(accountImages[0].src, images.icon); }
    }
});

test("poll and edit replies reject malformed account images consistently", async () => {
    for (const kind of ["poll", "edit"]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const response = transactionState(controller.request, {
            account: {name: "Primary", address: "0x" + "1".repeat(40), icon: false},
            reviewToken: requestToken(102), valueLine: "Value: 1 ETH",
        });
        const before = normalized(response);
        if (kind === "poll") {
            harness.setState(controller.request, response);
            await harness.fire(harness.followUpTimerId());
        } else {
            harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
                ? commandReply(response) : fallback(message);
            controller.openEditor();
            await harness.get("editor-suggested").click();
        }
        assert.equal(controller.interaction.kind, "failed");
        assert.equal(approvalMessages(harness).length, 0);
        assert.deepEqual(normalized(response), before);
    }
});

test("malformed image metadata never makes invalid approval content actionable", async () => {
    const request = pendingRequest();
    for (const response of [
        messageState(request, {}, {id: request.id + 1}),
        messageState(request, {reviewToken: "invalid"}),
        messageState(request, {account: {name: 7, address: "0x" + "1".repeat(40), icon: null}}),
        selectionState(request, {accounts: [{...selectionState(request).review.accounts[0], address: 7, icon: null}]}),
        messageState(request, {meta: {message: "invalid"}}),
        messageState(request, {title: 7}),
        transactionState(request, {feeLines: [7]}),
        transactionState(request, {}, {actions: "approve"}),
        transactionState(request, {dataInterpretation: {call: "approve"}}),
        {id: request.id, state: "error", error: "Compact failure"},
        {id: request.id, state: "working"},
        {status: "ignored"},
        messageState(request, {kind: "unknown"}),
    ]) {
        const harness = popupHarness({requests: [request]});
        harness.setState(request, response);

        await harness.boot();

        assert.equal((harness.controller.interaction.kind === "failed"), true);
        assert.equal(harness.controller.state, null);
        assert.equal(harness.get("request-error").textContent, "Failed to load");
        assert.equal(harness.get("button-approve").textContent, "Refresh");
        assert.equal(harness.get("button-reject").disabled, true);
        harness.clearMessages();

        await harness.get("button-approve").click();

        assert.deepEqual(harness.workerMessages, []);
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["retryApproval"]);
    }
});

test("add-chain approval displays exact chain identity and currency settings", async () => {
    for (const currencyDecimals of [0, 24, 255]) {
        const harness = await reviewedPopup(request => addChainState(request, currencyDecimals));
        assert.equal(harness.get("chain-id").textContent, "0x1234");
        assert.equal(harness.get("chain-symbol").textContent, "<ETH>");
        assert.equal(harness.get("chain-decimals").textContent, String(currencyDecimals));
        assert.equal(harness.get("section-chain").classList.contains("hidden"), false);
    }
});

test("controller approval ignores caller-supplied fields", async () => {
    for (const kind of ["signMessage", "addChain"]) {
        const harness = await reviewedPopup(request => kind === "addChain" ? {
            ...reviewIdentity(request),
            state: "review",
            actions: ["approve", "reject"],
            review: {
                kind,
                reviewToken: requestToken(101),
                title: "Add network",
                chainName: "Custom",
                chainId: "0x1234",
                currencySymbol: "TETH",
                currencyDecimals: 18,
                rpcURL: "https://rpc.example",
            },
        } : messageState(request));
        const request = harness.controller.request;

        await harness.controller.approve({
            password: "must-stay-local",
            revisions: {ethereum: 99, solana: 99},
        });

        assert.deepEqual(harness.workerMessages, []);
        assert.deepEqual(harness.nativeMessages, [{
            subject: "approveRequest",
            id: request.id,
            requestToken: request.requestToken,
            reviewToken: requestToken(101),
            payload: {},
            __bwContext: {source: "popup", privateBrowsing: false},
            workflowVersion: 5,
        }]);
        assert.equal(harness.followUpTimerId(), null);
        assert.equal(harness.controller.state.state, "review");
    }
});

test("controller errors explicitly retry the visible request without entering the queue", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    controller.adoptState({id: controller.request.id, state: "error", actions: ["retry"], error: "Failed"});
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.equal(harness.get("button-reject").disabled, true);
    assert.equal(harness.followUpTimerId(), null);

    await harness.get("button-approve").click();

    assert.deepEqual(harness.nativeMessages, [{
        subject: "retryApproval",
        id: controller.request.id,
        workflowVersion: 5,
        requestToken: controller.request.requestToken,
        __bwContext: {source: "popup", privateBrowsing: false},
    }]);
    assert.equal(controller.state.state, "review");
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
});

test("decisions adopt their current reply immediately without rereading or resubmitting", async () => {
    for (const status of ["ok", "ignored"]) {
        const harness = await reviewedPopup();
        const controller = harness.controller;
        const fresh = messageState(controller.request, {
            title: "Current review", reviewToken: requestToken(102),
        });
        harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
            ? commandReply(fresh, status) : fallback(message);

        await controller.approve();
        await flushPopup();

        assert.equal(harness.get("request-title").textContent, "Current review");
        assert.equal(controller.state.review.reviewToken, requestToken(102));
        assert.equal(controller.isSubmitting, false);
        assert.equal((controller.interaction.kind === "failed"), false);
        assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
        assert.equal(harness.followUpTimerId(), null);
        assert.deepEqual(harness.workerMessages, []);
        assert.equal(approvalMessages(harness).length, 1);
    }
});

test("canceling authentication restores edited transaction controls without an explicit retry", async () => {
    const fields = {usesEIP1559: false, nonce: "7", gasPriceGwei: "25", suggestedGasPriceGwei: "3"};
    const harness = await reviewedPopup(request => transactionState(request, {editor: fields}));
    const controller = harness.controller;
    const fresh = transactionState(controller.request, {editor: fields, reviewToken: requestToken(102)});
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
        ? commandReply(fresh) : fallback(message);

    await harness.get("button-approve").click();
    await flushPopup();

    assert.equal(controller.state.state, "review");
    assert.equal(controller.state.review.reviewToken, requestToken(102));
    assert.deepEqual(normalized(controller.state.review.editor), fields);
    assert.equal(controller.isSubmitting, false);
    assert.equal(controller.interaction.kind, "viewing");
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("button-reject").disabled, false);
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    assert.equal(harness.get("request-error").classList.contains("hidden"), true);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest"]);

    await harness.get("button-approve").click();

    assert.deepEqual(approvalMessages(harness).map(message => message.reviewToken), [requestToken(101), requestToken(102)]);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest", "approveRequest"]);
});

test("canceling authentication preserves a valid Solana cluster selection for the next approval", async () => {
    const clusters = [
        {value: "mainnetBeta", label: "Mainnet", isSelected: true},
        {value: "devnet", label: "Devnet", isSelected: false},
    ];
    const harness = await reviewedPopup(request => messageState(request, {clusters, requiresClusterSelection: false}));
    const controller = harness.controller;
    assert.equal(controller.state.state, "review");
    await harness.get("clusters").children[1].click();
    assert.equal(controller.presentation.cluster, "devnet");
    const fresh = messageState(controller.request, {clusters, requiresClusterSelection: false, reviewToken: requestToken(102)});
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
        ? commandReply(fresh) : fallback(message);

    await harness.get("button-approve").click();

    assert.equal(controller.presentation.cluster, "devnet");
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(controller.state.review.reviewToken, requestToken(102));
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest"]);
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness).map(message => message.payload), [{cluster: "devnet"}, {cluster: "devnet"}]);
    assert.deepEqual(approvalMessages(harness).map(message => message.reviewToken), [requestToken(101), requestToken(102)]);
});

test("a restored review drops a Solana cluster that is no longer available", async () => {
    for (const isSelected of [true, false]) {
        const harness = await reviewedPopup(request => messageState(request, {
            clusters: [{value: "devnet", label: "Devnet", isSelected: true}],
            requiresClusterSelection: false,
        }));
        const controller = harness.controller;
        const fresh = messageState(controller.request, {
            clusters: [{value: "mainnetBeta", label: "Mainnet", isSelected}],
            requiresClusterSelection: !isSelected,
            reviewToken: requestToken(102),
        });
        harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
            ? commandReply(fresh) : fallback(message);

        await harness.get("button-approve").click();

        assert.equal(controller.presentation.cluster, isSelected ? "mainnetBeta" : null);
        assert.equal(harness.get("button-approve").disabled, !isSelected);
        if (!isSelected) {
            await harness.get("button-approve").click();
            assert.equal(approvalMessages(harness).length, 1);
            await harness.get("clusters").children[0].click();
        }
        assert.equal(harness.get("button-approve").disabled, false);
        await harness.get("button-approve").click();
        assert.deepEqual(approvalMessages(harness).map(message => message.payload), [{cluster: "devnet"}, {cluster: "mainnetBeta"}]);
    }
});

test("a completed decision immediately reconciles and acknowledges its durable response", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    harness.handlers.native = (message, fallback) => {
        if (message.subject !== "approveRequest") { return fallback(message); }
        harness.model.requests = [];
        harness.model.completed = [{
            ...completedResponse(controller.request.id),
            requestToken: controller.request.requestToken,
        }];
        return commandReply({id: controller.request.id, state: "missing", actions: []});
    };

    await controller.approve();
    await flushPopup();

    assert.equal(controller.isActive, false);
    assert.deepEqual(harness.model.completed, []);
    assert.equal(harness.followUpTimerId(), null);
    assert.ok(harness.nativeMessages.every(message => ["approveRequest", "getPendingRequests"].includes(message.subject)));
    assert.deepEqual(harness.workerMessages.map(message => message.subject),
        ["applyCompletedResponses", "updatePendingRequestBadge", "getLatestConfiguration"]);
});

test("same-origin navigation after approval preserves automatic closure", async () => {
    for (const url of ["https://wallet.example/path#connected", "https://wallet.example/account"]) {
        const harness = await reviewedPopup();
        const controller = harness.controller;
        harness.handlers.native = (message, fallback) => {
            if (message.subject !== "approveRequest") { return fallback(message); }
            harness.model.requests = [];
            harness.model.completed = [{
                ...completedResponse(controller.request.id),
                requestToken: controller.request.requestToken,
            }];
            return commandReply({id: controller.request.id, state: "missing", actions: []});
        };
        harness.handlers.worker = (message, fallback) => {
            const response = fallback(message);
            if (message.subject === "applyCompletedResponses") { harness.tab.url = url; }
            return response;
        };

        await controller.approve();
        await flushPopup();

        assert.deepEqual(harness.model.completed, []);
        assert.equal(harness.queue.tab.activeTab.url, undefined);
        assert.equal(harness.queue.presentation.kind, "closed");
        assert.equal(harness.model.closed, 1);
        assert.equal(harness.tabMessages.length, 0);
    }
});

test("unavailable approval storage retains the request instead of reconciling a false completion", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(null, "unavailable") : {...fallback(message), strings: {ok: "OK", refresh: "Refresh"}};

    await controller.readState();
    await flushPopup();

    assert.equal(controller.isActive, true);
    assert.equal((controller.interaction.kind === "failed"), true);
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getApprovalState"]);
    assert.deepEqual(harness.workerMessages, []);
    const other = {...pendingRequest(63, 63), configurationKey: "https://another.example"};
    harness.model.requests = [other, controller.request];
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.controller, controller);
    const {id, requestToken} = controller.request;
    assert.deepEqual(harness.nativeMessages.at(-1).payload, {id, requestToken});
    assert.equal(harness.queue.snapshot.currentReviewPending, true);
    assert.equal(harness.queue.snapshot.pendingCount, 2);
    assert.equal(harness.queue.snapshot.currentRequest, undefined);
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.equal(harness.timers.size, 0);
    assert.equal(harness.model.closed, 0);
});

test("a late queue read cannot relabel a recovered Disconnect decision", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true, selectedAccounts: []}));
    const gate = deferred();
    harness.handlers.native = async (message, fallback) => {
        if (message.subject === "getApprovalState") { return commandReply(null, "unavailable"); }
        if (message.subject === "getPendingRequests") {
            await gate.promise;
            return {...fallback(message), strings: {ok: "OK", disconnect: "Disconnect"}};
        }
        return fallback(message);
    };
    await harness.controller.readState();
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.queue.refresh.kind, "running");
    const button = harness.get("button-approve");
    assert.equal(button.textContent, "Refresh");
    await button.click();
    assert.equal(button.textContent, "Disconnect");
    gate.resolve();
    await flushPopup();
    assert.equal(harness.queue.refresh.kind, "idle");
    assert.equal(button.textContent, "Disconnect");
    assert.equal(button.disabled, false);
});

test("an open popup advances past a deferred transaction and restores its applied edits", async () => {
    const harness = await reviewedPopup(transactionState);
    const original = harness.controller.request;
    const other = pendingRequest(original.id, 2);
    const edited = transactionState(original, {manualNonce: "7", editor: {
        usesEIP1559: false, nonce: "7", gasPriceGwei: "5", canResetNonce: true,
    }});
    harness.controller.openEditor();
    harness.controller.editField("nonce", "7");
    harness.controller.editField("gasPriceGwei", "5");
    harness.setState(original, edited);
    await harness.controller.applyEdits();
    let deferredOnly = true;
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getApprovalState" && message.requestToken === original.requestToken) {
            return commandReply(null, "unavailable");
        }
        if (deferredOnly && message.subject === "getPendingRequests") { return {status: "unavailable"}; }
        return fallback(message);
    };
    await harness.controller.readState({refresh: true});
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.controller.request.requestToken, original.requestToken);
    assert.equal(harness.model.closed, 0);

    deferredOnly = false;
    harness.model.requests = [other];
    harness.setState(other, messageState(other));
    harness.notify();
    await harness.fire(harness.queue.refresh.timer);
    assert.equal(harness.controller.request.requestToken, other.requestToken);
    assert.equal(harness.get("request-title").textContent, "Sign message");
    harness.model.requests = [original];
    harness.handlers.native = (message, fallback) => message.subject === "rejectRequest" ?
        commandReply({id: other.id, state: "missing", actions: []}) : fallback(message);
    await harness.controller.reject();
    await flushPopup();
    assert.equal(harness.controller.request.requestToken, original.requestToken);
    assert.equal(harness.get("tx-manual-nonce").textContent, "7");
    assert.equal(harness.get("edit-gas-price").value, "5");
    assert.equal(harness.nativeMessages.filter(message => message.subject === "applyTransactionEdits").length, 1);
    assert.equal(harness.nativeMessages.some(message => message.subject === "retryApproval"), false);
});

test("rejectable errors submit tokenless Reject without a refresh", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    controller.adoptState({
        id: controller.request.id,
        state: "error",
        actions: ["reject"],
        error: "Too much data to display",
    });
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.get("button-reject").disabled, false);
    assert.equal(harness.followUpTimerId(), null);

    await harness.get("button-reject").click();

    assert.deepEqual(harness.workerMessages, []);
    assert.deepEqual(harness.nativeMessages, [{
        subject: "rejectRequest",
        id: controller.request.id,
        workflowVersion: 5,
        requestToken: controller.request.requestToken,
        __bwContext: {source: "popup", privateBrowsing: false},
    }]);
    assert.equal(harness.followUpTimerId(), null);
    assert.equal(controller.state.state, "review");
});

test("secure setup errors allow Refresh and Cancel advances to the next request", async () => {
    const first = pendingRequest();
    const second = pendingRequest(8, 2);
    const harness = popupHarness({requests: [first, second]});
    const error = "Open Big Wallet to finish setting up secure approvals.";
    harness.setState(first, {
        id: first.id,
        state: "error",
        actions: ["retry", "reject"],
        error,
    });
    harness.setState(second, messageState(second, {title: "Next request"}));
    await harness.boot();
    harness.clearMessages();

    assert.equal(harness.get("request-error").textContent, error);
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("button-reject").disabled, false);
    await harness.get("button-approve").click();
    await flushPopup();
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["retryApproval"]);
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("button-reject").disabled, false);

    harness.clearMessages();
    harness.handlers.native = (message, fallback) => {
        if (message.subject !== "rejectRequest") { return fallback(message); }
        harness.model.requests = [second];
        return commandReply({id: first.id, state: "missing", actions: []});
    };
    await harness.get("button-reject").click();
    await flushPopup();

    assert.deepEqual(harness.nativeMessages.map(message => message.subject), [
        "rejectRequest", "getPendingRequests", "getApprovalState",
    ]);
    assert.equal(harness.nativeMessages[0].requestToken, first.requestToken);
    assert.equal(harness.controller.request.requestToken, second.requestToken);
    assert.equal(harness.get("request-title").textContent, "Next request");
    assert.equal(harness.model.closed, 0);
});

test("approval polling adopts an error and stops its only follow-up timer", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    harness.setState(controller.request, {id: controller.request.id, state: "error", actions: ["retry"], error: "Failed"});
    controller.adoptState({id: controller.request.id, state: "working", actions: []});

    await harness.fire(harness.followUpTimerId());

    assert.equal(controller.state.state, "error");
    assert.equal((controller.interaction.kind === "failed"), false);
    assert.equal(harness.get("request-error").textContent, "Failed");
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    assert.equal(harness.followUpTimerId(), null);
    assert.equal(harness.timers.size, 0);
});

test("terminal decisions fence an older read and poll only after their native reply", async () => {
    for (const subject of ["approveRequest", "rejectRequest"]) {
        const harness = await reviewedPopup();
        const readGate = deferred();
        const actionGate = deferred();
        const controller = harness.controller;
        harness.handlers.native = (message, fallback) => {
            if (message.subject === "getApprovalState" || message.subject === "retryApproval") { return readGate.promise; }
            if (["rejectRequest", "approveRequest"].includes(message.subject)) { return actionGate.promise; }
            return fallback(message);
        };
        const refresh = controller.readState({refresh: true});
        await flushPopup();
        const decision = subject === "approveRequest" ? controller.approve() : controller.reject();
        await flushPopup();
        assert.equal(controller.isSubmitting, true);
        assert.equal(harness.followUpTimerId(), null);
        assert.equal(harness.get("button-reject").disabled, subject === "approveRequest");

        readGate.resolve(commandReply(messageState(controller.request, {reviewToken: requestToken(999), title: "Stale"})));
        await refresh;

        assert.equal(controller.state.review.reviewToken, requestToken(101));
        assert.equal(harness.get("request-title").textContent, "Sign message");
        assert.equal(harness.get("button-reject").disabled, subject === "approveRequest");
        assert.equal(harness.followUpTimerId(), null);
        actionGate.resolve(commandReply({id: controller.request.id, state: "working", actions: []}));
        await decision;
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 400);
        assert.equal(harness.timerHistory.filter(timer => timer.delay === 400).length, 1);
    }
});

test("replacement with the same numeric id retires old reads actions mutations and retries", async () => {
    for (const operation of ["read", "approval", "mutation", "speed", "retry", "transaction retry"]) {
        const harness = await reviewedPopup(transactionState);
        const first = harness.controller;
        const originalTimer = harness.followUpTimerId();
        const replacement = pendingRequest(first.request.id, 2);
        if (operation === "retry") { await harness.failTransport(first); }
        if (operation === "transaction retry") {
            first.adoptState(transactionState(first.request, {
                notice: {title: "Fees unavailable", message: "Try fetching the estimate again"},
            }, {actions: ["reject", "retryTransaction"]}));
        }
        const gate = deferred();
        harness.handlers.native = (message, fallback) => {
            if (operation === "approval" && message.subject === "approveRequest") { return gate.promise; }
            if (message.requestToken === first.request.requestToken) {
                const subject = operation === "read" ? "getApprovalState"
                    : operation === "speed" ? "setTransactionSpeed"
                    : operation === "retry" ? "retryApproval"
                    : operation === "transaction retry" ? "retryTransaction" : "applyTransactionEdits";
                if (message.subject === subject) { return gate.promise; }
            }
            return fallback(message);
        };
        if (operation === "mutation") {
            harness.get("tx-editor").open = true;
            harness.get("tx-editor").emit("toggle");
        }
        const pending = operation === "read" ? first.readState({refresh: true})
            : operation === "approval" ? first.approve()
            : operation === "retry" ? first.retry()
            : operation === "transaction retry" ? first.retryTransaction()
            : operation === "speed"
                ? first.setSpeed({interaction: "ended", value: 145}, requestToken(101))
            : first.applyEdits();
        await flushPopup();
        harness.setState(replacement, transactionState(replacement, {
            title: "Replacement B", reviewToken: requestToken(202),
        }));
        await harness.show([replacement]);
        const second = harness.controller;
        const before = harness.visibleSnapshot();
        const focusCount = harness.focusCalls.length;
        const writeCount = harness.textWrites.length;

        gate.resolve(commandReply(transactionState(first.request, {
            title: "Late A",
            reviewToken: requestToken(999),
            notice: {title: "Old notice", message: "Late fee estimate"},
        })));
        await pending;
        await flushPopup();

        assert.equal(first.isActive, false);
        assert.equal(harness.timers.has(originalTimer), false);

        assert.equal(harness.controller, second);
        assert.equal(second.request.requestToken, replacement.requestToken);
        assert.equal(second.state.review.reviewToken, requestToken(202));
        assert.equal(harness.get("request-title").textContent, "Replacement B");
        assert.equal(harness.focusCalls.length, focusCount);
        assert.ok(!harness.textWrites.slice(writeCount).some(write => write.text === "Late A"));
        if (operation !== "read") { assert.deepEqual(harness.visibleSnapshot(), before); }
        assert.equal(harness.timers.size, 1);
        assert.ok(harness.timers.has(harness.followUpTimerId()));
    }
});

test("state transitions own one follow-up timer and ignore stale callbacks", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const initial = harness.followUpTimerId();
    const old = harness.timers.get(initial);
    assert.equal(old.delay, 600);
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 600).length, 1);
    harness.setState(controller.request, {id: controller.request.id, state: "working", actions: []});
    await controller.readState();
    const current = harness.followUpTimerId();
    assert.equal(harness.timers.size, 1);
    assert.equal(harness.timers.get(current).delay, 400);
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 400).length, 1);

    old.callback();
    await flushPopup();

    assert.equal(harness.followUpTimerId(), current);
    assert.equal(harness.nativeMessages.length, 1);
    await harness.fire(current);
    assert.equal(harness.timers.size, 1);
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 400);
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 400).length, 2);
    harness.setState(controller.request, transactionState(controller.request));
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.size, 1);
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    assert.equal(harness.timerHistory.filter(timer => timer.delay === 600).length, 2);
    const last = harness.timers.get(harness.followUpTimerId());
    harness.queue.close();
    last.callback();
    assert.equal(harness.followUpTimerId(), null);
    assert.equal(harness.timers.size, 0);
});

test("missing-state reconciliation shares one authoritative queue refresh", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    const gate = deferred();
    const replacement = pendingRequest(controller.request.id, 2);
    harness.setState(replacement, messageState(replacement, {title: "Replacement B"}));
    harness.handlers.native = (message, fallback) =>
        message.subject === "getPendingRequests" ? gate.promise : fallback(message);

    const completion = controller.reconcile();
    const repeated = controller.reconcile();
    await flushPopup();

    assert.equal(completion, repeated);
    assert.equal(harness.queue.presentation.kind, "reconciling");
    assert.equal(harness.queue.presentation.promise, completion);
    assert.equal(harness.get("screen-loading").classList.contains("hidden"), false);
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    assert.equal(harness.get("screen-request").classList.contains("hidden"), true);
    assert.equal(harness.get("message-meta").textContent, "");
    assert.equal(controller.isActive, false);
    assert.equal(harness.queue.canRefresh, true);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getPendingRequests"]);
    gate.resolve(popupQueueSnapshot([replacement]));
    await completion;
    await flushPopup();
    assert.equal(controller.isActive, false);
    assert.equal(harness.controller.request.requestToken, replacement.requestToken);
    assert.equal(harness.get("request-title").textContent, "Replacement B");
    assert.equal(harness.get("screen-loading").classList.contains("hidden"), true);
    assert.equal(harness.get("screen-request").classList.contains("hidden"), false);
    assert.equal(harness.model.closed, 0);
});

test("update recovery renders pending approvals first and keeps a drained popup open", async () => {
    const request = pendingRequest();
    const harness = popupHarness({
        requests: [request],
        updateRecovery: true,
        tab: message => ({
            buildVersion: previousBuildVersion,
            nonce: message.nonce,
            subject: "workflowProbe",
            workflowVersion: 5,
        }),
    });
    harness.setState(request, messageState(request));
    await harness.boot();
    assert.equal(harness.get("request-title").textContent, "Sign message");
    assert.equal(harness.get("screen-request").classList.contains("hidden"), false);
    assert.equal(harness.queue.tab.recoveryTab, null);
    assert.equal(harness.tabMessages.length, 0);

    harness.model.requests = [];
    await harness.controller.reconcile();

    assert.equal(harness.model.closed, 0);
    assert.ok(harness.queue.tab.recoveryTab);
    assert.equal(harness.tabMessages.length, 1);
    assert.equal(harness.get("idle-connection").textContent,
        "Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost.");
    assert.equal(harness.get("idle-check-status").textContent, "Reload website");
    assert.equal(harness.get("idle-check-status").classList.contains("hidden"), false);
    assert.equal(harness.get("idle-switch-account").disabled, true);
    assert.equal(harness.workerMessages.filter(message => message.subject === "getLatestConfiguration").length, 0);
});

test("an unchanged rounded fee slider preserves the manual cap and resumes transaction refresh", async () => {
    const request = pendingRequest();
    const harness = popupHarness({requests: [request]});
    const slider = harness.get("tx-slider");
    let displayedValue;
    Object.defineProperty(slider, "value", {
        get() { return displayedValue; },
        set(value) { displayedValue = String(Math.round(Number(value))); },
    });
    harness.setState(request, transactionState(request, {
        slider: {maximum: 200, position: 99.75, visible: true},
        editor: {usesEIP1559: true, nonce: "1", maxPriorityFeePerGasGwei: "2", maxFeePerGasGwei: "25"},
    }));
    await harness.boot();
    harness.clearMessages();
    const original = slider.value;
    assert.equal(original, "100");
    assert.equal(harness.controller.state.review.slider.position, 99.75);
    for (const moveBack of [false, true]) {
        slider.emit("pointerdown");
        assert.equal(harness.get("button-approve").disabled, true);
        assert.equal(harness.followUpTimerId(), null);
        if (moveBack) {
            slider.value = "145";
            slider.emit("input");
            slider.value = original;
            slider.emit("input");
        }
        slider.emit("pointerup");
        slider.emit("change");
        await flushPopup();
        assert.deepEqual(harness.nativeMessages, []);
        assert.equal(harness.controller.state.review.editor.maxFeePerGasGwei, "25");
        assert.equal(harness.get("button-approve").disabled, false);
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    }
    slider.value = "101";
    slider.emit("input");
    slider.emit("change");
    await flushPopup();
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["setTransactionSpeed"]);
    assert.equal(harness.nativeMessages[0].payload.value, 101);
});

test("keyboard slider input stays local and one terminal command adopts its rotated token", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) =>
        message.subject === "setTransactionSpeed" ? gate.promise : fallback(message);
    const slider = harness.get("tx-slider");
    slider.value = "120";
    slider.emit("input");
    slider.value = "145";
    slider.emit("input");
    await flushPopup();
    assert.equal((controller.interaction.kind === "dragging"), true);
    assert.equal(harness.get("button-approve").disabled, true);
    await controller.approveCurrent();
    await controller.approve();
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.workerMessages, []);
    slider.emit("change");
    await flushPopup();
    assert.equal(slider.disabled, true);
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(controller.beginSliderInteraction(), false);
    assert.deepEqual(harness.nativeMessages, [{
        subject: "setTransactionSpeed",
        id: controller.request.id,
        workflowVersion: 5,
        requestToken: controller.request.requestToken,
        reviewToken: requestToken(101),
        payload: {interaction: "ended", value: 145},
        __bwContext: {source: "popup", privateBrowsing: false},
    }]);

    gate.resolve(commandReply(transactionState(controller.request, {
        reviewToken: requestToken(102),
        slider: {maximum: 200, position: 145, visible: true},
    })));
    await flushPopup();
    assert.equal(controller.isSubmitting, false);
    assert.equal(harness.get("button-approve").disabled, false);
    assert.deepEqual(harness.workerMessages, []);
    assert.equal(controller.state.review.reviewToken, requestToken(102));
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    assert.equal(Number(slider.value), 145);
});

test("consecutive keyboard slider adjustments each submit and wait for native confirmation", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const slider = harness.get("tx-slider");
    for (const [index, value] of [120, 121].entries()) {
        const gate = deferred();
        harness.handlers.native = (message, fallback) =>
            message.subject === "setTransactionSpeed" ? gate.promise : fallback(message);
        slider.value = String(value);
        slider.emit("input");
        assert.equal(harness.get("button-approve").disabled, true);
        slider.emit("change");
        await flushPopup();
        const commands = harness.nativeMessages.filter(message => message.subject === "setTransactionSpeed");
        assert.equal(commands.length, index + 1);
        assert.equal(commands.at(-1).payload.value, value);
        assert.equal(commands.at(-1).reviewToken, requestToken(101 + index));
        assert.equal(harness.get("button-approve").disabled, true);

        gate.resolve(commandReply(transactionState(controller.request, {
            reviewToken: requestToken(102 + index),
            slider: {maximum: 200, position: value, visible: true},
        })));
        await flushPopup();
        assert.equal(Number(slider.value), value);
        assert.equal(controller.state.review.slider.position, value);
        assert.equal(harness.get("button-approve").disabled, false);
    }
});

test("approval requires a fresh click after the drag result is displayed", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) =>
        message.subject === "setTransactionSpeed" ? gate.promise : fallback(message);
    const slider = harness.get("tx-slider");
    slider.emit("pointerdown");
    assert.equal(harness.get("button-approve").disabled, true);
    slider.value = "160";
    slider.emit("input");
    await harness.get("button-approve").click();
    await controller.approve();
    assert.deepEqual(harness.nativeMessages, []);
    slider.emit("pointerup");
    slider.emit("change");
    await flushPopup();
    assert.equal(harness.get("button-approve").disabled, true);
    await controller.approveCurrent();
    await controller.approve();
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["setTransactionSpeed"]);
    assert.deepEqual(harness.workerMessages, []);

    gate.resolve(commandReply(transactionState(controller.request, {title: "Updated fee review", reviewToken: requestToken(102)})));
    await flushPopup();
    assert.equal(harness.get("request-title").textContent, "Updated fee review");
    assert.equal(harness.get("button-approve").disabled, false);
    assert.deepEqual(harness.workerMessages, []);
    await harness.get("button-approve").click();

    assert.equal(approvalMessages(harness)[0].subject, "approveRequest");
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    slider.emit("pointerup");
    slider.emit("change");
    await flushPopup();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "setTransactionSpeed").length, 1);
    assert.equal(approvalMessages(harness).length, 1);
});

test("stale or ignored terminal slider commands block approval until a fresh review is displayed", async () => {
    for (const stale of [true, false]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const fresh = transactionState(controller.request, {reviewToken: requestToken(102)});
        const gate = deferred();
        harness.setState(controller.request, fresh);
        harness.handlers.native = (message, fallback) =>
            message.subject === "setTransactionSpeed" || message.subject === "getApprovalState"
                ? gate.promise : fallback(message);
        const slider = harness.get("tx-slider");
        slider.emit("pointerdown");
        slider.value = "140";
        if (stale) { controller.adoptState(fresh); }

        const completion = controller.finishSliderInteraction("ended");
        await flushPopup();
        assert.equal(harness.get("button-approve").disabled, true);
        await controller.approveCurrent();
        await controller.approve();

        assert.deepEqual(harness.nativeMessages.map(message => message.subject), stale
            ? ["getApprovalState"] : ["setTransactionSpeed"]);
        assert.deepEqual(harness.workerMessages, []);
        gate.resolve(commandReply(fresh, stale ? "ok" : "ignored"));
        assert.equal(await completion, false);
        assert.equal(controller.state.review.reviewToken, requestToken(102));
        assert.equal(controller.isSubmitting, false);
        assert.equal(harness.get("button-approve").disabled, false);
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
        assert.deepEqual(harness.workerMessages, []);
        await harness.get("button-approve").click();
        assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
    }
});

test("unavailable fee-review state follows transport recovery without approving", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "setTransactionSpeed") { return commandReply(null, "unavailable"); }
        if (message.subject === "getApprovalState") { throw new Error("Native unavailable"); }
        return fallback(message);
    };

    assert.equal(await controller.setSpeed({interaction: "ended", value: 145}, requestToken(101)), false);

    assert.equal((controller.interaction.kind === "failed"), true);
    assert.equal(controller.isSubmitting, false);
    assert.equal(harness.get("request-error").textContent, "Failed to load");
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    await controller.approve();
    assert.deepEqual(harness.workerMessages, []);
});

test("replacement consumes the old drag's trailing events before accepting a new gesture", async () => {
    const harness = await reviewedPopup(transactionState);
    const first = harness.controller;
    const slider = harness.get("tx-slider");
    slider.emit("pointerdown");
    slider.value = "140";
    slider.emit("input");
    const replacement = pendingRequest(first.request.id, 2);
    const fresh = transactionState(replacement, {reviewToken: requestToken(202)});
    harness.setState(replacement, fresh);
    harness.handlers.native = (message, fallback) =>
        message.subject === "setTransactionSpeed" ? commandReply(fresh) : fallback(message);
    await harness.show([replacement]);
    harness.clearMessages();

    slider.emit("input");
    slider.emit("pointerup");
    slider.emit("change");
    await flushPopup();

    assert.equal(first.isActive, false);
    assert.equal((harness.controller.interaction.kind === "dragging"), false);
    assert.deepEqual(harness.nativeMessages, []);
    slider.emit("pointerdown");
    slider.value = "180";
    slider.emit("pointercancel");
    await flushPopup();
    assert.equal(harness.controller.isSubmitting, false);
    assert.equal(harness.nativeMessages[0].requestToken, replacement.requestToken);
    assert.equal(harness.nativeMessages[0].reviewToken, requestToken(202));
    assert.deepEqual(harness.nativeMessages[0].payload, {interaction: "cancelled", value: 180});
});

test("transaction refresh leaves rendered fees and slider value alone during a terminal command", async () => {
    for (const changed of [false, true]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const gate = deferred();
        const refreshed = transactionState(controller.request, changed ? {
            title: "Refreshed fees",
            slider: {maximum: 200, position: 175, visible: true},
        } : {});
        harness.setState(controller.request, refreshed);
        harness.handlers.native = (message, fallback) =>
            message.subject === "setTransactionSpeed" ? gate.promise : fallback(message);
        const completion = controller.setSpeed({interaction: "ended", value: 145}, controller.state.review.reviewToken);
        await flushPopup();
        harness.get("tx-slider").value = "145";
        const before = harness.visibleSnapshot();

        await controller.readState({refresh: true});

        assert.deepEqual(harness.visibleSnapshot(), before);
        assert.equal(controller.state.review.title, "Send transaction");
        gate.resolve(commandReply(refreshed));
        assert.equal(await completion, true);
        assert.equal(harness.get("request-title").textContent, refreshed.review.title);
    }
});

test("Reset nonce works without suggested fees and uses the current review token after a stale reply", async () => {
    const editor = {usesEIP1559: false, nonce: "7", gasPriceGwei: "2", canResetNonce: true};
    const harness = await reviewedPopup(request => transactionState(request, {manualNonce: "7", editor}));
    const {controller} = harness;
    const reset = harness.get("tx-reset-nonce");
    const fee = harness.get("edit-gas-price");
    assert.equal(reset.tagName, "BUTTON");
    assert.equal(reset.dataset.string, "resetNonce");
    assert.equal(reset.classList.contains("hidden"), false);
    assert.equal(harness.get("editor-suggested").classList.contains("hidden"), true);
    controller.openEditor();
    fee.value = "4";
    fee.emit("input");
    assert.equal(reset.disabled, true);
    await reset.click();
    assert.equal(fee.value, "4");
    assert.deepEqual(harness.nativeMessages, []);
    await harness.get("tx-editor-summary").click();

    const ignored = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits" ? ignored.promise : fallback(message);
    reset.focus();
    const pending = reset.click();
    assert.equal(reset.disabled, true);
    assert.equal(harness.document.activeElement, harness.get("tx-destination"));
    await reset.click();
    ignored.resolve(commandReply(transactionState(controller.request, {manualNonce: "7", editor, reviewToken: requestToken(102)}), "ignored"));
    await pending;
    assert.equal(reset.disabled, false);
    assert.equal(harness.nativeMessages.length, 1);
    assert.equal(harness.nativeMessages[0].reviewToken, requestToken(101));

    const automatic = transactionState(controller.request, {
        editor: {usesEIP1559: false, nonce: "9", gasPriceGwei: "2"}, reviewToken: requestToken(103),
    });
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits" ? commandReply(automatic) : fallback(message);
    await reset.click();
    assert.equal(harness.nativeMessages[1].reviewToken, requestToken(102));
    for (const message of harness.nativeMessages) {
        assert.equal(message.subject, "applyTransactionEdits");
        assert.deepEqual(message.payload, {mode: "resetNonce"});
    }
    assert.equal(reset.classList.contains("hidden"), true);
    assert.equal(reset.disabled, true);
    assert.equal(fee.value, "2");
    assert.equal(harness.get("edit-nonce").value, "9");
});

test("completed edits clear the draft so subsequent native values populate every field", async () => {
    for (const button of ["editor-apply", "editor-suggested"]) {
        const editor = {
            usesEIP1559: true, nonce: "1",
            maxPriorityFeePerGasGwei: "2", maxFeePerGasGwei: "22",
            suggestedMaxPriorityFeePerGasGwei: "3", suggestedMaxFeePerGasGwei: "23",
        };
        const harness = await reviewedPopup(request => transactionState(request, {editor}));
        const controller = harness.controller;
        harness.get("tx-editor").open = true;
        harness.get("tx-editor").emit("toggle");
        if (button === "editor-apply") {
            harness.get("edit-nonce").value = "9";
            harness.get("edit-nonce").emit("input");
        }
        harness.get("edit-max-priority").value = "5";
        harness.get("edit-max-priority").emit("input");
        harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
            ? commandReply(transactionState(controller.request, {editor, reviewToken: requestToken(102)}))
            : fallback(message);

        await harness.get(button).click();

        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(["editing", "dragging"].includes(controller.interaction.kind), false);
        assert.equal(harness.get("edits-error").classList.contains("hidden"), true);
        if (button === "editor-suggested") {
            assert.deepEqual(harness.nativeMessages.at(-1).payload, {mode: "suggested"});
        }
        harness.setState(controller.request, transactionState(controller.request, {
            editor: {...editor, nonce: "2", maxPriorityFeePerGasGwei: "4", maxFeePerGasGwei: "24"},
            reviewToken: requestToken(103),
        }));

        await controller.readState({refresh: true});

        assert.equal(harness.get("edit-nonce").value, "2");
        assert.equal(harness.get("edit-max-priority").value, "4");
        assert.equal(harness.get("edit-max-fee").value, "24");
    }
});

test("Reset fees keeps the reviewed manual nonce available for a separate reset", async () => {
    const editor = {usesEIP1559: false, nonce: "7", gasPriceGwei: "2", suggestedGasPriceGwei: "3", canResetNonce: true};
    const harness = await reviewedPopup(request => transactionState(request, {manualNonce: "7", editor}));
    const {controller} = harness;
    controller.openEditor();
    const resetFees = harness.get("editor-suggested");
    assert.equal(resetFees.dataset.string, "resetFees");
    assert.equal(resetFees.classList.contains("hidden"), false);
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits" ? commandReply(
        transactionState(controller.request, {manualNonce: "7", editor: {...editor, gasPriceGwei: "3"}})
    ) : fallback(message);
    await resetFees.click();
    assert.deepEqual(harness.nativeMessages[0].payload, {mode: "suggested"});
    assert.equal(harness.get("edit-gas-price").value, "3");
    assert.equal(harness.get("tx-manual-nonce").textContent, "7");
    assert.equal(harness.get("tx-reset-nonce").disabled, false);
});

test("Reset fees preserves the typed nonce until Apply, including while gas is being estimated", async () => {
    for (const preparingActions of [null, ["reject"], ["reject", "setTransactionSpeed"]]) {
        const harness = await reviewedPopup(transactionState);
        const {controller} = harness;
        const editor = {...controller.state.review.editor, gasPriceGwei: "3"};
        const ready = transactionState(controller.request, {editor, reviewToken: requestToken(103)});
        const afterReset = preparingActions
            ? transactionState(controller.request, {editor, reviewToken: requestToken(102)}, {actions: preparingActions})
            : ready;
        harness.handlers.native = (message, fallback) => message.payload?.mode === "suggested"
            ? commandReply(afterReset) : fallback(message);
        controller.openEditor();
        harness.get("edit-nonce").value = "9";
        harness.get("edit-nonce").emit("input");
        await harness.get("editor-suggested").click();
        assert.deepEqual(harness.nativeMessages[0].payload, {mode: "suggested"});
        if (preparingActions) {
            const slider = harness.get("tx-slider");
            assert.equal(slider.disabled, true);
            const refresh = harness.followUpTimerId();
            slider.emit("pointerdown");
            slider.emit("pointerup");
            slider.value = "145";
            slider.emit("input");
            slider.emit("change");
            await flushPopup();
            assert.equal(harness.nativeMessages.length, 1);
            assert.equal(harness.followUpTimerId(), refresh);
            harness.setState(controller.request, ready);
            await harness.fire(refresh);
        }
        assert.equal(harness.get("tx-editor").open, true);
        assert.equal(harness.get("edit-gas-price").value, "3");
        assert.equal(harness.get("edit-nonce").value, "9");
        await harness.get("editor-apply").click();
        assert.deepEqual(harness.nativeMessages.at(-1).payload, {mode: "custom", gasPriceGwei: "3", nonce: "9"});
        assert.equal(harness.nativeMessages.at(-1).reviewToken, requestToken(103));
        assert.equal(harness.get("tx-slider").disabled, false);
    }
});

test("an edit error preserves the open editor and typed values", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    harness.get("edit-nonce").value = "invalid";
    harness.get("edit-nonce").emit("input");
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
        ? {...commandReply(transactionState(controller.request)), editsError: true} : fallback(message);

    await harness.get("editor-apply").click();

    assert.equal(harness.get("tx-editor").open, true);
    assert.equal(harness.get("edit-nonce").value, "invalid");
    assert.equal(harness.get("edits-error").classList.contains("hidden"), false);
    assert.equal(controller.interaction.kind, "editing");
    assert.equal(Object.hasOwn(controller.state, "editsError"), false);
    assert.equal(harness.followUpTimerId(), null);

    harness.setState(controller.request, transactionState(controller.request, {
        editor: {...controller.state.review.editor, gasPriceGwei: "4", nonce: "2"},
        reviewToken: requestToken(102),
    }));
    await controller.readState({refresh: true});

    assert.equal(harness.get("tx-editor").open, true);
    assert.equal(harness.get("edit-nonce").value, "invalid");
    assert.equal(harness.get("edit-gas-price").value, "2");
    assert.equal(harness.get("edits-error").classList.contains("hidden"), false);
});

test("transaction primary actions follow native capabilities without approving a correction", async () => {
    for (const [actions, title, subject] of [
        [["approve", "retryTransaction", "editTransaction"], "OK", "approveRequest"],
        [["retryTransaction", "editTransaction"], "Try again", "retryTransaction"],
        [["editTransaction"], "Edit fees", null],
        [[], "OK", null],
    ]) {
        const harness = await reviewedPopup(request => transactionState(request, {
            notice: {title: "Review fees", message: "Check the current estimate"},
        }, {actions: ["reject", ...actions]}));
        const controller = harness.controller;
        const primary = harness.get("button-approve");
        assert.equal(primary.textContent, title);
        assert.equal(primary.disabled, actions.length === 0);
        assert.equal(harness.get("tx-notice").classList.contains("hidden"), false);
        assert.equal(harness.get("screen-request").inert, false);
        assert.equal(harness.get("tx-editor").open, false);

        await primary.click();

        assert.deepEqual(harness.nativeMessages.map(message => message.subject), subject ? [subject] : []);
        if (actions.length === 1) {
            assert.equal(controller.interaction.kind, "editing");
            assert.equal(harness.get("tx-editor").open, true);
            assert.equal(harness.document.activeElement, harness.get("edit-gas-price"));
            assert.equal(primary.disabled, true);
        }
    }
});

async function releaseSpace(button) {
    let cancelled = false;
    await button.emit("keyup", {key: " ", preventDefault() { cancelled = true; }});
    if (!cancelled) { await button.click({detail: 0, pointerType: "", pointerId: -1}); }
}

test("a held approval requires another press after a late interpretation changes the review", async () => {
    for (const keyboard of [false, true]) {
        const harness = await reviewedPopup(transactionState);
        const primary = harness.get("button-approve");
        const press = () => keyboard ? primary.emit("keydown", {key: " "}) : primary.emit("pointerdown", {pointerId: 1});
        const release = async () => {
            if (keyboard) { return releaseSpace(primary); }
            await harness.document.emit("pointerup", {target: primary, pointerId: 1});
            await primary.click({detail: 1});
        };
        primary.focus();
        await press();
        const {request} = harness.controller;
        harness.setState(request, transactionState(request, {
            reviewToken: requestToken(102), dataInterpretation: "Late interpretation",
        }));
        await harness.fire(harness.followUpTimerId());
        assert.equal(harness.get("tx-data").textContent, "Late interpretation");
        assert.equal(primary.disabled, false);
        if (keyboard) { await primary.emit("keydown", {key: " ", repeat: true}); }
        await release();
        assert.equal(approvalMessages(harness).length, 0);

        await press();
        await release();
        assert.deepEqual(approvalMessages(harness).map(message => message.reviewToken), [requestToken(102)]);
    }
});

test("returning focus cannot revive a Space press even when the review is unchanged", async () => {
    for (const [id, subject] of [["button-approve", "approveRequest"], ["button-reject", "rejectRequest"]]) {
        const harness = await reviewedPopup(transactionState);
        const button = harness.get(id);
        button.focus();
        for (const changeReview of [false, true]) {
            await button.emit("keydown", {key: " "});
            await button.emit("blur");
            harness.get(id === "button-approve" ? "button-reject" : "button-approve").focus();
            if (changeReview) {
                const {request} = harness.controller;
                harness.setState(request, transactionState(request, {reviewToken: requestToken(102)}));
                await harness.fire(harness.followUpTimerId());
                harness.clearMessages();
            }
            button.focus();
            if (changeReview) { await button.emit("keydown", {key: " ", repeat: true}); }
            await releaseSpace(button);
            assert.deepEqual(harness.nativeMessages, []);
        }

        await button.emit("keydown", {key: " "});
        await releaseSpace(button);
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), [subject]);
    }
});

test("a Space release stays cancelled when approval is disabled and enabled again", async () => {
    const harness = await reviewedPopup(request => selectionState(request));
    const primary = harness.get("button-approve");
    primary.focus();
    await primary.emit("keydown", {key: " "});
    const rows = harness.get("accounts-list");
    await rows.children[0].click();
    assert.equal(primary.disabled, true);
    await rows.children[0].click();
    assert.equal(primary.disabled, false);
    primary.focus();
    await releaseSpace(primary);
    assert.deepEqual(approvalMessages(harness), []);
});

test("a held Space cannot consume Enter or direct activation of the current review", async () => {
    for (const enter of [false, true]) {
        const harness = await reviewedPopup(transactionState);
        const primary = harness.get("button-approve");
        primary.focus();
        await primary.emit("keydown", {key: " "});
        const {request} = harness.controller;
        harness.setState(request, transactionState(request, {reviewToken: requestToken(102)}));
        await harness.fire(harness.followUpTimerId());
        if (enter) { await primary.emit("keydown", {key: "Enter"}); }
        await primary.click({detail: 0});
        if (enter) { await primary.emit("keyup", {key: "Enter"}); }
        assert.deepEqual(approvalMessages(harness).map(message => message.reviewToken), [requestToken(102)]);
        await releaseSpace(primary);
        assert.equal(approvalMessages(harness).length, 1);
    }
});

test("a decision press cannot move to a different request with the same review token", async () => {
    for (const [id, subject] of [["button-approve", "approveRequest"], ["button-reject", "rejectRequest"]]) {
        const harness = await reviewedPopup();
        const button = harness.get(id);
        await button.emit("pointerdown");
        const replacement = pendingRequest(7, 2);
        harness.setState(replacement, messageState(replacement));
        await harness.show([replacement]);
        harness.clearMessages();
        await harness.document.emit("pointerup", {target: button});
        await button.click({detail: 1});
        assert.equal(harness.nativeMessages.length, 0);
        await button.click();
        assert.equal(harness.nativeMessages[0].subject, subject);
        assert.equal(harness.nativeMessages[0].requestToken, replacement.requestToken);
    }
});

async function assertChoiceRequiresNewPress(harness, change, expectedPayload) {
    const primary = harness.get("button-approve");
    const {reviewToken} = harness.controller.state.review;
    assert.equal(primary.disabled, false);
    await primary.emit("pointerdown");
    await change();
    assert.equal(harness.controller.state.review.reviewToken, reviewToken);
    assert.equal(primary.disabled, false);
    await harness.document.emit("pointerup", {target: primary});
    await primary.click({detail: 1});
    assert.deepEqual(approvalMessages(harness), []);

    await primary.emit("pointerdown");
    await harness.document.emit("pointerup", {target: primary});
    await primary.click({detail: 1});
    assert.deepEqual(approvalMessages(harness).map(message => message.payload), [expectedPayload]);
}

test("a held account decision cannot switch between OK and Disconnect", async () => {
    for (const initiallySelected of [true, false]) {
        const account = selectionState().review.accounts[0];
        const harness = await reviewedPopup(request => selectionState(request, {
            accounts: [account], selectedAccounts: initiallySelected ? [selectedIdentity(account)] : [], allowsEmptySelection: true,
        }));
        await assertChoiceRequiresNewPress(harness, async () => {
            await harness.get("accounts-list").children[0].click();
            assert.equal(harness.get("button-approve").textContent, initiallySelected ? "Disconnect" : "OK");
        }, {selectedAccounts: initiallySelected ? [] : [account.accountIndex]});
    }
});

test("switching accounts during a press requires a new press even after switching back", async () => {
    const first = selectionState().review.accounts[0];
    const second = {...first, accountIndex: 2, name: "Second"};
    for (const restore of [false, true]) {
        const harness = await reviewedPopup(request => selectionState(request, {accounts: [first, second]}));
        await assertChoiceRequiresNewPress(harness, async () => {
            const rows = harness.get("accounts-list");
            await rows.children[1].click();
            if (restore) { await rows.children[0].click(); }
        }, {selectedAccounts: [(restore ? first : second).accountIndex]});
    }
});

test("a held approval cannot move to a different Ethereum network", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const networks = [{chainId: "0x1", name: "Ethereum", isSelected: true},
        {chainId: "0xa", name: "Optimism", isSelected: false}];
    const harness = await reviewedPopup(request => selectionState(request, {accounts: [account], canSelectNetwork: true, networks}));
    await assertChoiceRequiresNewPress(harness, async () => {
        const select = harness.get("network-select");
        select.value = "0xa";
        await select.emit("change");
    }, {chainId: "0xa", selectedAccounts: [account.accountIndex]});
});

test("switching accounts while a network is missing cancels a held rejection", async () => {
    const first = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const second = {...first, accountIndex: 2, name: "Second"};
    const harness = await reviewedPopup(request => selectionState(request, {
        accounts: [first, second], canSelectNetwork: true, networks: [],
    }));
    const reject = harness.get("button-reject");
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(reject.disabled, false);
    await reject.emit("pointerdown", {pointerId: 1});
    await harness.get("accounts-list").children[1].click();
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.document.emit("pointerup", {target: reject, pointerId: 1});
    await reject.click({detail: 1, pointerId: 1});
    assert.deepEqual(harness.nativeMessages, []);
    await reject.click({detail: 0});
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["rejectRequest"]);
});

test("a held approval cannot move to a different Solana cluster", async () => {
    const clusters = [{value: "mainnetBeta", label: "Mainnet", isSelected: true},
        {value: "devnet", label: "Devnet", isSelected: false}];
    const harness = await reviewedPopup(request => messageState(request, {clusters, requiresClusterSelection: false}));
    await assertChoiceRequiresNewPress(harness, () => harness.get("clusters").children[1].click(), {cluster: "devnet"});
});

test("a press on Retry cannot become approval, and balance updates preserve an unchanged approval", async () => {
    const harness = await reviewedPopup(request => transactionState(request, {}, {actions: ["reject", "retryTransaction"]}));
    const primary = harness.get("button-approve");
    const {request} = harness.controller;
    await primary.emit("pointerdown");
    harness.setState(request, transactionState(request));
    await harness.fire(harness.followUpTimerId());
    await harness.document.emit("pointerup", {target: primary});
    await primary.click({detail: 1});
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getApprovalState"]);

    await primary.emit("pointerdown");
    harness.setState(request, transactionState(request, {balance: "2 ETH"}));
    await harness.fire(harness.followUpTimerId());
    await harness.document.emit("pointerup", {target: primary});
    await primary.click({detail: 1});
    assert.equal(approvalMessages(harness).length, 1);
});

test("cancelled decision presses leave click-only activation available", async () => {
    for (const [id, subject] of [["button-approve", "approveRequest"], ["button-reject", "rejectRequest"]]) {
        for (const end of ["pointercancel", "pointerup", "blur", "outsideDocument"]) {
            const harness = await reviewedPopup(transactionState);
            const button = harness.get(id);
            if (end === "blur") {
                await button.emit("keydown", {key: " "});
                await button.emit("blur");
            } else {
                await button.emit("pointerdown", {pointerId: 1});
                if (end !== "outsideDocument") {
                    await harness.document.emit(end, {target: harness.get("tx-data"), pointerId: 1});
                }
            }
            const {request} = harness.controller;
            harness.setState(request, transactionState(request, {reviewToken: requestToken(102)}));
            await harness.fire(harness.followUpTimerId());
            harness.clearMessages();
            await button.click({detail: 0});
            assert.deepEqual(harness.nativeMessages.map(message => message.subject), [subject], end);
            if (subject === "approveRequest") {
                assert.equal(harness.nativeMessages[0].reviewToken, requestToken(102));
            }
        }
    }
});

test("a release elsewhere clears only that pointer's decision", async () => {
    for (const pointerId of [1, 2]) {
        const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
        const primary = harness.get("button-approve");
        await primary.emit("pointerdown", {pointerId: 1});
        await harness.document.emit("pointerup", {target: harness.get("tx-data"), pointerId});
        await harness.get("accounts-list").children[0].click();
        if (pointerId === 2) { await harness.document.emit("pointerup", {target: primary, pointerId: 1}); }
        await primary.click({detail: pointerId === 1 ? 0 : 1});
        assert.equal(approvalMessages(harness).length, pointerId === 1 ? 1 : 0);
    }
});

test("captured decision presses must end over the button or a child", async () => {
    for (const [id, subject] of [["button-approve", "approveRequest"], ["button-reject", "rejectRequest"]]) {
        const harness = await reviewedPopup(transactionState);
        const button = harness.get(id);
        const label = button.appendChild(harness.document.createElement("span"));
        harness.document.elementFromPoint = (x, y) => {
            if (y < 0) { return null; }
            return x === 5 && y === 10 ? label : harness.get("tx-data");
        };
        const press = {target: button, pointerId: 2, pointerType: "touch", clientX: 5, clientY: 10};
        for (const release of [{...press, clientX: 4}, {...press, clientY: -1}]) {
            await button.emit("pointerdown", press);
            await harness.document.emit("pointerup", release);
            await button.click({...release, detail: 1});
            assert.deepEqual(harness.nativeMessages, []);
        }

        await button.emit("pointerdown", press);
        await harness.document.emit("pointerup", press);
        await button.click({...press, detail: 1});
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), [subject]);
    }
});

test("ending a captured pen press outside preserves the mouse decision for an ID-less click", async () => {
    const harness = await reviewedPopup(transactionState);
    const button = harness.get("button-approve");
    harness.document.elementFromPoint = (x, y) => x === 5 && y === 10 ? button : harness.get("tx-data");
    const inside = {target: button, clientX: 5, clientY: 10};
    const outside = {...inside, clientX: 4};
    const mouse = {pointerType: "mouse", pointerId: 1};
    const pen = {pointerType: "pen", pointerId: 2};
    await button.emit("pointerdown", {...mouse, ...inside});
    await button.emit("pointerdown", {...pen, ...inside});
    await harness.document.emit("pointerup", {...mouse, ...inside});
    await harness.document.emit("pointerup", {...pen, ...outside});
    await button.click({...outside, detail: 1});
    await button.click({...inside, pointerType: "pen", pointerId: -1, detail: 1});
    assert.deepEqual(approvalMessages(harness), []);
    await button.click({...inside, detail: 1});
    assert.equal(approvalMessages(harness).length, 1);
});

test("a keyboard activation does not consume an overlapping pointer press", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
    const primary = harness.get("button-approve");
    await primary.emit("pointerdown", {pointerId: 1});
    await harness.get("accounts-list").children[0].click();
    await primary.emit("keydown", {key: "Enter"});
    await primary.click({detail: 0});
    assert.equal(approvalMessages(harness).length, 1);
    await harness.document.emit("pointerup", {target: primary, pointerId: 1});
    await primary.click({detail: 1});
    assert.equal(approvalMessages(harness).length, 1);
});

async function pressAndCancelOtherTouch(harness, pointer) {
    const touch = {target: pointer.target, pointerType: "touch", pointerId: 2, isPrimary: pointer.pointerType !== "touch"};
    await pointer.target.emit("pointerdown", pointer);
    await pointer.target.emit("pointerdown", touch);
    await harness.document.emit("pointercancel", touch);
}

test("cancelling a secondary touch preserves the primary touch on an unchanged decision", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
    const primary = harness.get("button-approve");
    const touch = {target: primary, pointerType: "touch", pointerId: 1, isPrimary: true};
    await pressAndCancelOtherTouch(harness, touch);
    await harness.get("accounts-list").children[0].click();
    await harness.document.emit("pointerup", touch);
    await primary.click({...touch, detail: 1});
    assert.deepEqual(approvalMessages(harness), []);

    await pressAndCancelOtherTouch(harness, touch);
    await harness.document.emit("pointerup", touch);
    await primary.click({...touch, detail: 1});
    assert.deepEqual(approvalMessages(harness).map(message => message.payload), [{selectedAccounts: []}]);
});

test("cancelling a primary touch cannot discard a held primary mouse decision", async () => {
    for (const click of [{pointerId: 1, pointerType: "mouse", detail: 1}, {detail: 1}]) {
        const harness = await reviewedPopup(transactionState);
        const primary = harness.get("button-approve");
        const mouse = {isPrimary: true, pointerType: "mouse", pointerId: 1, target: primary};
        await pressAndCancelOtherTouch(harness, mouse);
        const {request} = harness.controller;
        harness.setState(request, transactionState(request, {reviewToken: requestToken(102)}));
        await harness.fire(harness.followUpTimerId());
        await harness.document.emit("pointerup", mouse);
        await primary.click(click);
        assert.deepEqual(approvalMessages(harness), []);

        await pressAndCancelOtherTouch(harness, mouse);
        await harness.document.emit("pointerup", mouse);
        await primary.click(click);
        assert.deepEqual(approvalMessages(harness).map(message => message.reviewToken), [requestToken(102)]);
    }
});

test("a signed pointer ID matches only its own release even when the click changes type", async () => {
    for (const [id, subject] of [["button-approve", "approveRequest"], ["button-reject", "rejectRequest"]]) {
        const harness = await reviewedPopup(transactionState);
        const button = harness.get(id);
        const touch = {target: button, pointerType: "touch", pointerId: -42};
        await button.emit("pointerdown", touch);
        await harness.document.emit("pointerup", touch);
        await button.click({...touch, pointerId: -43, detail: 1});
        assert.deepEqual(harness.nativeMessages, []);
        await button.click({...touch, pointerType: "mouse", detail: 1});
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), [subject]);
    }
});

test("an ID-less click needs a unique release when primary pointers overlap", async () => {
    for (const ambiguous of [false, true]) {
        const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
        const primary = harness.get("button-approve");
        const mouse = {pointerType: "mouse", pointerId: 1, target: primary};
        const touch = {pointerType: "touch", pointerId: 2, target: primary};
        await primary.emit("pointerdown", mouse);
        await primary.click({detail: 1});
        assert.deepEqual(approvalMessages(harness), []);
        await harness.get("accounts-list").children[0].click();
        await primary.emit("pointerdown", touch);
        if (ambiguous) { await harness.document.emit("pointerup", mouse); }
        await harness.document.emit("pointerup", touch);
        await primary.click({detail: 1});
        assert.equal(approvalMessages(harness).length, ambiguous ? 0 : 1);
        if (!ambiguous) { await harness.document.emit("pointerup", mouse); }
        await primary.click({detail: 1});
        assert.equal(approvalMessages(harness).length, ambiguous ? 0 : 1);
    }
});

test("a new primary pointer of the same type retires a release that never clicked", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {allowsEmptySelection: true}));
    const primary = harness.get("button-approve");
    for (const pointerId of [1, 2]) {
        await primary.emit("pointerdown", {pointerId, pointerType: "touch"});
        await harness.document.emit("pointerup", {pointerId, target: primary});
        if (pointerId === 1) { await harness.get("accounts-list").children[0].click(); }
    }
    await primary.click({detail: 1});
    assert.deepEqual(approvalMessages(harness).map(message => message.payload), [{selectedAccounts: []}]);
});

test("transaction Retry sends one payload-free command bound to the visible review", async () => {
    const harness = await reviewedPopup(request => transactionState(request, {
        notice: {title: "Fees unavailable", message: "Try fetching the estimate again"},
    }, {actions: ["reject", "retryTransaction", "editTransaction"]}));
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "retryTransaction" ? gate.promise : fallback(message);

    const retrying = harness.get("button-approve").click();
    await flushPopup();
    await harness.get("button-approve").click();
    await controller.retryTransaction();
    await harness.get("tx-editor-summary").emit("click");
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.get("tx-editor").open, false);
    assert.equal(harness.followUpTimerId(), null);
    assert.deepEqual(harness.nativeMessages, [{
        subject: "retryTransaction",
        id: controller.request.id,
        workflowVersion: 5,
        requestToken: controller.request.requestToken,
        reviewToken: requestToken(101),
        __bwContext: {source: "popup", privateBrowsing: false},
    }]);

    gate.resolve(commandReply(transactionState(controller.request, {
        canBackOffRefresh: false, feeLines: ["Calculating..."], reviewToken: requestToken(102),
    }, {actions: ["reject"]})));
    await retrying;
    assert.equal(controller.isSubmitting, false);
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.get("tx-notice").classList.contains("hidden"), true);
    assert.equal(harness.get("tx-editor").open, false);
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    assert.equal(approvalMessages(harness).length, 0);
});

test("fee updates require a separate approval with the renewed review token", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const updated = transactionState(controller.request, {
        feeLines: ["Network fee: 0.002 ETH"], reviewToken: requestToken(102),
        notice: {title: "Fees updated", message: "Review the new estimate before sending"},
    });
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
        ? commandReply(updated) : fallback(message);

    await harness.get("button-approve").click();
    await flushPopup();

    assert.equal(approvalMessages(harness).length, 1);
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(101));
    assert.equal(harness.get("tx-fee-lines").children[0].textContent, "Network fee: 0.002 ETH");
    assert.equal(harness.get("tx-notice-title").textContent, "Fees updated");
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("tx-editor").open, false);

    await harness.get("button-approve").click();

    assert.equal(approvalMessages(harness).length, 2);
    assert.equal(approvalMessages(harness)[1].reviewToken, requestToken(102));
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest", "approveRequest"]);
});

test("transaction review shows the full destination or contract creation before approval", async () => {
    const address = "0x1234567890abcdef1234567890abcdef12345678";
    for (const [destination, expected] of [[address, address], ["", "Contract creation"]]) {
        const harness = await reviewedPopup(request => transactionState(request, {
            destination, dataInterpretation: "Transfer 3 tokens",
        }));
        assert.equal(harness.get("tx-destination").textContent, expected);
        assert.equal(harness.get("tx-destination").dir, destination ? "ltr" : "auto");
        assert.equal(harness.get("tx-data").textContent, "Transfer 3 tokens");
        assert.equal(harness.get("tx-data-row").classList.contains("hidden"), false);
        assert.equal(harness.get("button-approve").disabled, false);
    }
});

test("long transaction balances are readable in a labeled, focusable region", async () => {
    const balance = "0." + "0".repeat(59) + "1 COIN";
    const harness = await reviewedPopup(request => transactionState(request, {balance}));
    assert.equal(harness.get("tx-balance-row").classList.contains("hidden"), false);
    assert.equal(harness.get("tx-balance").textContent, balance);
    assert.equal(harness.get("tx-balance").classList.contains("inspectable-value"), true);
    assert.equal(harness.get("tx-balance-label").dataset.string, "balance");
    assert.match(markup, /id="tx-balance"[^>]*role="region"[^>]*tabindex="0"[^>]*aria-labelledby="tx-balance-label"/);
});

test("the approval summary shows the full manual nonce until a nonce reset", async () => {
    for (const manualNonce of ["0", ((1n << 64n) - 2n).toString()]) {
        const harness = await reviewedPopup(request => transactionState(request, {manualNonce,
            editor: {usesEIP1559: false, nonce: manualNonce, gasPriceGwei: "2", canResetNonce: true},
        }));
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.get("tx-manual-nonce-row").classList.contains("hidden"), false);
        assert.equal(harness.get("tx-manual-nonce").textContent, manualNonce);
        harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
            ? commandReply(transactionState(harness.controller.request)) : fallback(message);
        await harness.get("tx-reset-nonce").click();
        assert.deepEqual(harness.nativeMessages[0].payload, {mode: "resetNonce"});
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.get("tx-manual-nonce-row").classList.contains("hidden"), true);
    }
});

test("a fee refresh preserves the displayed destination and calldata text nodes", async t => {
    const dataInterpretation = "Transfer 3 tokens";
    const harness = await reviewedPopup(request => transactionState(request, {dataInterpretation}));
    const {controller} = harness;
    const writeCount = harness.textWrites.length;
    const addClass = t.mock.method(harness.get("section-transaction").classList, "add");
    harness.setState(controller.request, transactionState(controller.request, {
        dataInterpretation, feeLines: ["Updated fee"],
    }));

    await controller.readState({refresh: true});

    assert.equal(harness.get("tx-fee-lines").children[0].textContent, "Updated fee");
    assert.ok(!addClass.mock.calls.some(call => call.arguments.includes("hidden")));
    assert.deepEqual(harness.textWrites.slice(writeCount).filter(({id}) => id === "tx-destination" || id === "tx-data"), []);
});

test("each fee correction is revealed before reapproval without scrolling routine refreshes", async () => {
    for (const viaPolling of [false, true]) {
        const harness = await reviewedPopup(request => transactionState(request, {
            dataInterpretation: "0x" + "0123456789abcdef".repeat(80),
        }));
        const controller = harness.controller;
        const primary = harness.get("button-approve");
        const notice = harness.get("tx-notice");
        const scrollIntoView = notice.scrollIntoView;
        notice.scrollIntoView = options => {
            assert.equal(primary.disabled, true);
            assert.equal(notice.classList.contains("hidden"), false);
            scrollIntoView(options);
        };
        let updated;
        harness.handlers.native = (message, fallback) => {
            if (message.subject !== "approveRequest") { return fallback(message); }
            return commandReply(viaPolling
                ? {id: controller.request.id, state: "working", actions: []}
                : updated);
        };

        for (let attempt = 0; attempt < 2; attempt += 1) {
            updated = transactionState(controller.request, {
                ...controller.state.review,
                reviewToken: requestToken(102 + attempt),
                feeLines: [`Network fee: 0.00${2 + attempt} ETH`],
                notice: {title: "Fees updated", message: "Review the new estimate before sending"},
            });
            harness.setState(controller.request, updated);
            await primary.click();
            if (viaPolling) {
                assert.equal(primary.disabled, true);
                assert.equal(harness.scrollCalls.length, attempt);
                await harness.fire(harness.followUpTimerId());
            }
            assert.equal(harness.scrollCalls.length, attempt + 1);
            assert.deepEqual(harness.scrollCalls.at(-1), {id: "tx-notice", options: {block: "nearest"}});
            assert.equal(primary.disabled, false);
            assert.equal(harness.get("tx-data-row").classList.contains("hidden"), false);
            assert.equal(harness.get("tx-fee-lines").children[0].textContent, updated.review.feeLines[0]);

            harness.setState(controller.request, {...updated, review: {...updated.review, balance: "2 ETH"}});
            await harness.fire(harness.followUpTimerId());
            await harness.fire(harness.followUpTimerId());
            assert.equal(harness.scrollCalls.length, attempt + 1);
        }
        assert.equal(approvalMessages(harness).length, 2);
    }
});

test("preflight expiry feedback is announced once for each approval in the open popup", async () => {
    const harness = await reviewedPopup(transactionState);
    const {request} = harness.controller;
    const primary = harness.get("button-approve");
    const visible = harness.get("request-error");
    const announcement = harness.get("approval-announcement");
    const error = "Transaction checks expired. Review and approve again.";
    const announcements = () => harness.textWrites.filter(write => write.id === announcement.id && write.text);
    const working = {id: request.id, state: "working", actions: []};
    assert.match(markup, /id="approval-announcement"[^>]*role="status"[^>]*aria-live="polite"/);
    primary.focus();
    const focusCount = harness.focusCalls.length;

    for (const [attempt, viaPolling] of [false, true].entries()) {
        const expired = transactionState(request, {reviewToken: requestToken(102 + attempt)}, {error});
        harness.setState(request, viaPolling ? working : expired);
        harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
            ? commandReply(viaPolling ? working : expired) : fallback(message);
        await primary.click();
        if (viaPolling) {
            await harness.fire(harness.followUpTimerId());
            assert.equal(announcement.textContent, "");
            harness.setState(request, expired);
            await harness.fire(harness.followUpTimerId());
        }
        assert.equal(announcement.textContent, error);
        assert.equal(visible.textContent, error);
        assert.equal(visible.classList.contains("hidden"), false);
        assert.equal(visible["aria-hidden"], "true");
        harness.setState(request, {...expired, review: {...expired.review, balance: "2 ETH"}});
        await harness.fire(harness.followUpTimerId());
        await harness.fire(harness.followUpTimerId());
        assert.equal(announcements().length, attempt + 1);
        assert.equal(harness.document.activeElement, primary);
        assert.equal(harness.focusCalls.length, focusCount);
    }

    const ignored = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest"
        ? ignored.promise : fallback(message);
    const staleApproval = primary.click();
    assert.equal(announcement.textContent, "");
    const current = transactionState(request, {reviewToken: requestToken(104)}, {error});
    harness.setState(request, current);
    ignored.resolve(commandReply(current, "ignored"));
    await staleApproval;
    await harness.fire(harness.followUpTimerId());
    assert.equal(announcement.textContent, "");
    assert.equal(visible.textContent, error);
    assert.equal(visible["aria-hidden"], "false");
    assert.equal(announcements().length, 2);

    await harness.show([request]);
    assert.equal(announcement.textContent, "");
    assert.equal(visible.textContent, error);
    assert.equal(visible["aria-hidden"], "false");
    const replacement = pendingRequest(request.id, 2);
    harness.setState(replacement, transactionState(replacement));
    await harness.show([replacement]);
    assert.equal(announcement.textContent, "");
    assert.equal(visible.classList.contains("hidden"), true);
    assert.equal(announcements().length, 2);
});

test("transaction notices update without stealing focus or opening the editor", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const primary = harness.get("button-approve");
    primary.focus();
    const focusCount = harness.focusCalls.length;
    for (const [index, notice] of [
        {title: "Fees updated", message: "Review the new estimate"},
        {title: "Fees unavailable"},
        undefined,
    ].entries()) {
        harness.setState(controller.request, transactionState(controller.request, {
            ...(notice ? {notice} : {}), reviewToken: requestToken(102 + index),
        }));
        await harness.fire(harness.followUpTimerId());
        assert.equal(harness.get("tx-notice").classList.contains("hidden"), notice === undefined);
        if (notice) { assert.equal(harness.get("tx-notice-title").textContent, notice.title); }
        assert.equal(harness.get("tx-notice-message").classList.contains("hidden"), !notice?.message);
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.document.activeElement, primary);
        assert.equal(harness.focusCalls.length, focusCount);
        assert.equal(harness.get("screen-request").inert, false);
    }
    assert.equal(approvalMessages(harness).length, 0);
});

test("account selection belongs to one controller and old rows cannot change its replacement", async () => {
    const accounts = [
        {name: "Ethereum", address: "0x" + "1".repeat(40),
            accountIndex: 1, coin: "ethereum"},
        {name: "Solana", address: "SolanaAddress",
            accountIndex: 0, coin: "solana"},
    ];
    const selectionState = (request, selected = null) => ({
        ...reviewIdentity(request),
        state: "review",
        actions: ["approve", "reject"],
        review: {
            kind: "accountSelection",
            title: "Switch account",
            reviewToken: requestToken(101),
            accounts,
            accountPage: 0,
            accountPageCount: 1,
            networkPage: 0,
            networkPageCount: 1,
            networkCatalogRevision: requestToken(201),
            selectedAccounts: accounts.filter(account => account.coin === selected).map(selectedIdentity),
            allowsEmptySelection: false,
            canSelectNetwork: true,
            networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
        },
    });
    const harness = await reviewedPopup(selectionState);
    const first = harness.controller;
    const oldRow = harness.get("accounts-list").children[0];
    await oldRow.emit("click");
    assert.equal(first.presentation.accounts[0].coin, "ethereum");
    const replacement = pendingRequest(first.request.id, 2);
    harness.setState(replacement, selectionState(replacement, "solana"));
    await harness.show([replacement]);
    const focusCount = harness.focusCalls.length;

    await oldRow.emit("click");

    assert.deepEqual(normalized(harness.controller.presentation.accounts).map(account => account.coin), ["solana"]);
    assert.equal(harness.focusCalls.length, focusCount);
    harness.clearMessages();
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].requestToken, replacement.requestToken);
    assert.deepEqual(approvalMessages(harness)[0].payload, {
        selectedAccounts: [accounts[1].accountIndex],
    });
});

test("message paging preserves the complete review and approval identity", async () => {
    const pages = ["Transaction 1\n\nFrom: account A\n", "To: account B\n\n", "Transaction 2\n\nAll remaining details"];
    const stateFor = (request, messagePage = 0) => messageState(request, {
        meta: pages[messagePage], messagePage, messagePageCount: pages.length,
    });
    const harness = await reviewedPopup(stateFor);
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(stateFor(harness.controller.request, message.payload?.messagePage ?? 0)) : fallback(message);
    assert.equal(harness.get("message-pages").classList.contains("hidden"), false);
    assert.equal(harness.get("message-page").textContent, "1 of 3");
    assert.equal(harness.get("message-previous").disabled, true);
    const displayed = [harness.get("message-meta").textContent];
    for (let index = 1; index < pages.length; index += 1) {
        harness.get("message-meta").scrollTop = 50;
        await harness.get("message-next").click();
        assert.equal(harness.get("message-meta").scrollTop, 0);
        assert.equal(harness.get("message-page").textContent, `${index + 1} of 3`);
        displayed.push(harness.get("message-meta").textContent);
    }
    assert.equal(displayed.join(""), pages.join(""));
    assert.equal(harness.get("message-next").disabled, true);
    await harness.get("message-previous").click();
    harness.get("message-meta").scrollTop = 25;
    await harness.controller.readState({refresh: true});
    assert.equal(harness.get("message-page").textContent, "2 of 3");
    assert.equal(harness.get("message-meta").scrollTop, 25);
    assert.deepEqual(harness.nativeMessages.map(message => message.payload), [
        {accountPage: 0, messagePage: 1}, {accountPage: 0, messagePage: 2},
        {accountPage: 0, messagePage: 1}, {accountPage: 0, messagePage: 1},
    ]);
    assert.ok(harness.nativeMessages.every(message => message.reviewToken === requestToken(101)));
    assert.equal(approvalMessages(harness).length, 0);
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(101));
    assert.deepEqual(approvalMessages(harness)[0].payload, {});
});

test("a changed message review resets paging and binds approval to the new review", async () => {
    const harness = await reviewedPopup(request => messageState(request, {
        meta: "Original page", messagePage: 2, messagePageCount: 4,
    }));
    const request = harness.controller.request;
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(messageState(request, {meta: "Replacement page zero", messagePage: 0,
            messagePageCount: 3, reviewToken: requestToken(102)})) : fallback(message);
    await harness.get("message-next").click();
    assert.equal(harness.nativeMessages[0].reviewToken, requestToken(101));
    assert.equal(harness.nativeMessages[0].payload.messagePage, 3);
    assert.equal(harness.get("message-meta").textContent, "Replacement page zero");
    assert.equal(harness.get("message-page").textContent, "1 of 3");
    assert.equal(harness.get("message-previous").disabled, true);
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
    assert.deepEqual(approvalMessages(harness)[0].payload, {});
});

test("message paging preserves the selected Solana cluster", async () => {
    const clusters = [
        {value: "mainnetBeta", label: "Mainnet", isSelected: true},
        {value: "devnet", label: "Devnet", isSelected: false},
    ];
    const stateFor = (request, messagePage = 0) => messageState(request, {
        meta: `Page ${messagePage}`, messagePage, messagePageCount: 2,
        clusters, requiresClusterSelection: false,
    });
    const harness = await reviewedPopup(stateFor);
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(stateFor(harness.controller.request, message.payload?.messagePage ?? 0)) : fallback(message);
    await harness.get("clusters").children[1].click();
    await harness.get("message-next").click();
    assert.equal(harness.controller.presentation.cluster, "devnet");
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness)[0].payload, {cluster: "devnet"});
});

test("message paging blocks duplicate decisions and ignores replies for a replaced request", async () => {
    const harness = await reviewedPopup(request => messageState(request, {messagePageCount: 2}));
    const original = harness.controller.request;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" && message.requestToken === original.requestToken
        ? gate.promise : fallback(message);
    const navigation = harness.get("message-next").click();
    await flushPopup();
    assert.equal(harness.get("message-next").disabled, true);
    assert.equal(harness.get("message-previous").disabled, true);
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("message-next").emit("click");
    await harness.get("button-approve").emit("click");
    assert.equal(harness.nativeMessages.length, 1);
    const replacement = pendingRequest(original.id, 2);
    harness.setState(replacement, messageState(replacement, {meta: "Replacement request", reviewToken: requestToken(202)}));
    await harness.show([replacement]);
    const current = harness.controller;
    gate.resolve(commandReply(messageState(original, {meta: "Late original page", messagePage: 1, messagePageCount: 2})));
    await navigation;
    assert.equal(harness.controller, current);
    assert.equal(harness.get("message-meta").textContent, "Replacement request");
    assert.equal(harness.get("message-pages").classList.contains("hidden"), true);
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].requestToken, replacement.requestToken);
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(202));
});

test("a failed message page hides stale approval until the review is recovered", async () => {
    const harness = await reviewedPopup(request => messageState(request, {messagePageCount: 2}));
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getApprovalState") { throw new Error("Unavailable"); }
        return fallback(message);
    };
    await harness.get("message-next").click();
    assert.equal(harness.controller.interaction.kind, "failed");
    assert.equal(harness.get("section-message").classList.contains("hidden"), true);
    assert.equal(harness.get("message-next").disabled, true);
    await harness.get("button-approve").click();
    assert.equal(harness.nativeMessages.at(-1).subject, "retryApproval");
    assert.equal(approvalMessages(harness).length, 0);
});

test("account paging preserves off-page selections and replaces only the selected coin", async () => {
    const solana = selectionState().review.accounts[0];
    const ethereum = {name: "Ethereum", accountIndex: 1,
        coin: "ethereum", address: "0x" + "1".repeat(40)};
    const replacement = {...ethereum, name: "Second Ethereum", address: "0x" + "2".repeat(40),
        accountIndex: 2};
    const stateFor = (request, accountPage = 0) => selectionState(request, {
        accounts: accountPage === 0 ? [solana] : [ethereum, replacement],
        accountPage, accountPageCount: 2, selectedAccounts: [selectedIdentity(ethereum)],
        canSelectNetwork: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
    });
    const harness = await reviewedPopup(stateFor);
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(stateFor(harness.controller.request, message.payload?.accountPage ?? 0)) : fallback(message);
    assert.equal(harness.get("accounts-page").textContent, "1 of 2");
    assert.equal(harness.get("accounts-previous").disabled, true);
    assert.equal(harness.get("accounts-list").children[0]["aria-pressed"], "true");
    assert.equal(harness.get("accounts-list").children[0].children[0].children[1].textContent, ethereum.address);
    await harness.get("accounts-list").children[1].click();
    await harness.get("accounts-next").click();
    assert.equal(harness.get("accounts-list").children[0].children[0].children[1].textContent, solana.address);
    assert.equal(harness.get("accounts-list").children[1]["aria-pressed"], "true");
    assert.equal(harness.get("accounts-page").textContent, "2 of 2");
    assert.equal(harness.get("accounts-next").disabled, true);
    await harness.get("accounts-list").children[2].click();
    await harness.get("accounts-previous").click();
    assert.equal(harness.get("accounts-list").children[1]["aria-pressed"], "true");
    assert.deepEqual(harness.nativeMessages.map(message => message.payload), [
        {accountPage: 1, networkPage: 0}, {accountPage: 0, networkPage: 0},
    ]);
    assert.equal(approvalMessages(harness).length, 0);
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness)[0].payload, {
        chainId: "0x1", selectedAccounts: [solana.accountIndex, replacement.accountIndex],
    });
});

test("network paging preserves the chosen chain independently of account pages and refreshes", async () => {
    const ethereum = {name: "Ethereum", accountIndex: 1,
        coin: "ethereum", address: "0x" + "1".repeat(40)};
    const solana = selectionState().review.accounts[0];
    const main = {chainId: "0x1", name: "Ethereum", isSelected: true};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const stateFor = (request, accountPage = 0, networkPage = 0) => selectionState(request, {
        accounts: accountPage === 0 ? [ethereum] : [solana],
        accountPage, accountPageCount: 2, selectedAccounts: [selectedIdentity(ethereum)],
        canSelectNetwork: true, networks: networkPage === 0 ? [main] : [custom],
        networkPage, networkPageCount: 2,
    });
    const harness = await reviewedPopup(stateFor);
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(stateFor(harness.controller.request,
            message.payload?.accountPage ?? 0, message.payload?.networkPage ?? 0)) : fallback(message);
    const select = harness.get("network-select");
    assert.equal(harness.get("networks-page").textContent, "1 of 2");
    assert.equal(harness.get("networks-previous").disabled, true);
    await harness.get("networks-next").click();
    assert.equal(harness.get("networks-page").textContent, "2 of 2");
    assert.equal(harness.get("networks-next").disabled, true);
    assert.deepEqual(select.children.map(option => option.value), ["", main.chainId, custom.chainId]);
    assert.equal(select.value, main.chainId);
    select.value = custom.chainId;
    await select.emit("change");
    await harness.get("networks-previous").click();
    assert.equal(select.value, custom.chainId);
    assert.equal(select.children[1].textContent, "Custom (0xfaf0)");
    await harness.get("accounts-next").click();
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, custom.chainId);
    assert.deepEqual(normalized(harness.controller.presentation.accounts), [selectedIdentity(ethereum)]);
    await harness.get("networks-next").click();
    await harness.get("accounts-previous").click();
    assert.equal(harness.controller.state.review.networkPage, 1);
    assert.equal(select.value, custom.chainId);
    assert.deepEqual(harness.nativeMessages.map(message => message.payload), [
        {accountPage: 0, networkPage: 1},
        {accountPage: 0, networkPage: 0},
        {accountPage: 1, networkPage: 0},
        {accountPage: 1, networkPage: 0},
        {accountPage: 1, networkPage: 1},
        {accountPage: 0, networkPage: 1},
    ]);
    assert.equal(approvalMessages(harness).length, 0);
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness)[0].payload, {
        chainId: custom.chainId, selectedAccounts: [ethereum.accountIndex],
    });
});

test("a network catalog change clears an off-page chain without changing the page count or review token", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const main = {chainId: "0x1", name: "Ethereum", isSelected: true};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const other = {chainId: "0x2", name: "Other", isSelected: false};
    let catalogRevision = 201;
    const stateFor = (request, networkPage = 0) => selectionState(request, {
        accounts: [account], canSelectNetwork: true,
        networks: networkPage === 1 ? [other] : catalogRevision === 201 ? [main, custom] : [main],
        networkPage, networkPageCount: 2, networkCatalogRevision: requestToken(catalogRevision),
    });
    const harness = await reviewedPopup(stateFor);
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState"
        ? commandReply(stateFor(harness.controller.request, message.payload?.networkPage ?? 0)) : fallback(message);
    const select = harness.get("network-select");
    select.value = custom.chainId;
    await select.emit("change");
    await harness.get("networks-next").click();
    await harness.controller.readState({refresh: true});
    assert.equal(select.value, custom.chainId);
    assert.equal(harness.get("button-approve").disabled, false);

    catalogRevision = 202;
    await harness.controller.readState({refresh: true});
    assert.equal(harness.controller.state.review.reviewToken, requestToken(101));
    assert.equal(harness.controller.state.review.networkPageCount, 2);
    assert.equal(select.value, "");
    assert.deepEqual(select.children.map(option => option.value), ["", other.chainId]);
    assert.deepEqual(normalized(harness.controller.presentation.accounts), [selectedIdentity(account)]);
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("button-approve").emit("click");
    assert.equal(approvalMessages(harness).length, 0);

    await harness.get("networks-previous").click();
    assert.equal(select.value, "");
    select.value = main.chainId;
    await select.emit("change");
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].payload.chainId, main.chainId);
});

test("a changed network review clears an off-page chain choice", async () => {
    const account = {name: "Ethereum", accountIndex: 1, coin: "ethereum",
        address: "0x" + "1".repeat(40)};
    const main = {chainId: "0x1", name: "Ethereum", isSelected: true};
    const custom = {chainId: "0xfaf0", name: "Custom", isSelected: false, isCustom: true};
    const stateFor = (request, networkPage, token = 101) => selectionState(request, {
        accounts: [account], canSelectNetwork: true, networks: networkPage === 0 ? [main] : [custom],
        networkPage, networkPageCount: 2, reviewToken: requestToken(token),
    });
    const harness = await reviewedPopup(request => stateFor(request, 0));
    const {request} = harness.controller;
    harness.setState(request, stateFor(request, 1));
    await harness.get("networks-next").click();
    assert.equal(harness.get("network-select").value, main.chainId);
    harness.setState(request, stateFor(request, 1, 102));
    await harness.controller.readState({refresh: true});
    const select = harness.get("network-select");
    assert.equal(select.value, "");
    assert.deepEqual(select.children.map(option => option.value), ["", custom.chainId]);
    await harness.get("accounts-list").children[0].click();
    assert.equal(harness.get("button-approve").disabled, true);
    select.value = custom.chainId;
    await select.emit("change");
    assert.equal(harness.get("button-approve").disabled, false);
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].payload.chainId, custom.chainId);
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
});

test("network paging blocks duplicate actions and ignores replies for a replaced request", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {
        canSelectNetwork: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
        networkPageCount: 2,
    }));
    const original = harness.controller.request;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" && message.requestToken === original.requestToken
        ? gate.promise : fallback(message);
    const navigation = harness.get("networks-next").click();
    await flushPopup();
    assert.equal(harness.get("networks-next").disabled, true);
    assert.equal(harness.get("accounts-next").disabled, true);
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("networks-next").emit("click");
    await harness.get("button-approve").emit("click");
    assert.equal(harness.nativeMessages.length, 1);
    const replacement = pendingRequest(original.id, 2);
    harness.setState(replacement, messageState(replacement));
    await harness.show([replacement]);
    const current = harness.controller;
    gate.resolve(commandReply(selectionState(original, {
        canSelectNetwork: true, networks: [{chainId: "0x2", name: "Other", isSelected: false}],
        networkPage: 1, networkPageCount: 2,
    })));
    await navigation;
    assert.equal(harness.controller, current);
    assert.equal(harness.get("request-title").textContent, "Sign message");
    assert.equal(harness.get("section-accounts").classList.contains("hidden"), true);
});

test("an off-page default is visible and removable before connecting", async () => {
    const solana = selectionState().review.accounts[0];
    const ethereum = {accountIndex: 1, coin: "ethereum", address: "0x" + "1".repeat(40)};
    const harness = await reviewedPopup(request => selectionState(request, {
        accounts: [solana], accountPageCount: 2, selectedAccounts: [ethereum],
        canSelectNetwork: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
    }));
    const selectedRow = harness.get("accounts-list").children[0];
    assert.equal(selectedRow["aria-pressed"], "true");
    assert.equal(selectedRow["aria-label"], `Ethereum ${ethereum.address}`);
    assert.equal(selectedRow.children[0].children[1].textContent, ethereum.address);
    await selectedRow.click();
    assert.equal(harness.get("accounts-list").children.length, 1);
    assert.equal(harness.document.activeElement, harness.get("accounts-list").children[0]);
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("accounts-list").children[0].click();
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness)[0].payload.selectedAccounts, [solana.accountIndex]);
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest"]);
});

test("account focus follows the chosen identity when a pinned row disappears", async () => {
    const accounts = [1, 2, 3].map(index => ({
        name: `Account ${index}`, accountIndex: index, coin: "ethereum",
        address: "0x" + String(index).repeat(40),
    }));
    for (const index of [0, 1]) {
        const harness = await reviewedPopup(request => selectionState(request, {
            accounts: accounts.slice(1), accountPageCount: 2, selectedAccounts: [selectedIdentity(accounts[0])],
            canSelectNetwork: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
        }));
        const chosen = harness.get("accounts-list").children[index + 1];
        chosen.focus();
        await chosen.click();
        assert.equal(harness.get("accounts-list").children.length, 2);
        assert.equal(harness.document.activeElement, harness.get("accounts-list").children[index]);
        assert.equal(harness.document.activeElement["aria-pressed"], "true");
        assert.deepEqual(normalized(harness.controller.presentation.accounts), [selectedIdentity(accounts[index + 1])]);
        await harness.document.activeElement.click();
        assert.equal(harness.document.activeElement, harness.get("accounts-list").children[index]);
        assert.equal(harness.document.activeElement["aria-pressed"], "false");
        assert.deepEqual(normalized(harness.controller.presentation.accounts), []);
        assert.equal(harness.get("button-approve").disabled, true);
        assert.equal(approvalMessages(harness).length, 0);
    }
});

test("account paging blocks duplicate actions and clears selection on an empty replacement review", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {accountPageCount: 2}));
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" ? gate.promise : fallback(message);
    const navigation = harness.get("accounts-next").click();
    await flushPopup();
    assert.equal(harness.get("accounts-next").disabled, true);
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("accounts-next").emit("click");
    await harness.get("button-approve").emit("click");
    assert.equal(harness.nativeMessages.length, 1);
    gate.resolve(commandReply(selectionState(controller.request, {
        accounts: [], selectedAccounts: [], reviewToken: requestToken(102),
    })));
    await navigation;
    assert.equal(controller.presentation.accounts, null);
    assert.equal(harness.get("accounts-list").children.length, 0);
    assert.equal(harness.get("accounts-pages").classList.contains("hidden"), true);
    assert.equal(harness.get("button-approve").textContent, "Refresh");
});

test("a late account page cannot replace the next request", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {accountPageCount: 2}));
    const original = harness.controller.request;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" && message.requestToken === original.requestToken
        ? gate.promise : fallback(message);
    const navigation = harness.get("accounts-next").click();
    await flushPopup();
    const replacement = pendingRequest(original.id, 2);
    harness.setState(replacement, messageState(replacement));
    await harness.show([replacement]);
    const current = harness.controller;
    gate.resolve(commandReply(selectionState(original, {accountPage: 1, accountPageCount: 2})));
    await navigation;
    assert.equal(harness.controller, current);
    assert.equal(harness.get("request-title").textContent, "Sign message");
    assert.equal(harness.get("section-accounts").classList.contains("hidden"), true);
});

test("approval reads have one token-only shape for refresh and polling", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    await controller.readState({refresh: true});
    controller.adoptState({id: controller.request.id, state: "working", actions: []});
    await controller.readState();
    assert.deepEqual(harness.nativeMessages, Array.from({length: 2}, () => ({
        subject: "getApprovalState",
        id: controller.request.id,
        workflowVersion: 5,
        requestToken: controller.request.requestToken,
        __bwContext: {source: "popup", privateBrowsing: false},
    })));
});

test("an empty required account selection refreshes without retrying", async () => {
    const harness = await reviewedPopup(request => selectionState(request, {accounts: []}));
    const request = harness.controller.request;
    assert.equal(harness.get("button-approve").textContent, "Refresh");
    assert.equal(harness.get("button-approve").disabled, false);
    await harness.get("button-approve").click();
    assert.deepEqual(harness.nativeMessages, [{
        subject: "getApprovalState", id: request.id, workflowVersion: 5,
        requestToken: request.requestToken, __bwContext: {source: "popup", privateBrowsing: false},
    }]);
    assert.deepEqual(harness.workerMessages, []);
});

test("busy polling removes capabilities while preserving the rendered review", async () => {
    for (const state of ["working", "authenticating"]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const feeRows = harness.get("tx-fee-lines").children.slice();

        harness.get("edit-nonce").value = "9";
        harness.get("edit-nonce").emit("input");
        harness.setState(controller.request, {id: controller.request.id, state, actions: []});
        await controller.readState();
        assert.equal(controller.state.review, undefined);
        assert.equal(harness.get("request-title").textContent, "Send transaction");
        assert.deepEqual(harness.get("tx-fee-lines").children, feeRows);
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.get("edit-nonce").value, controller.state.review ? "2" : "9");
        assert.equal(["editing", "dragging"].includes(controller.interaction.kind), false);
        assert.equal(harness.get("button-approve").disabled, true);
        assert.equal(harness.get("button-reject").disabled, true);
        assert.equal(harness.get("tx-slider").disabled, true);
        assert.equal(harness.get("editor-apply").disabled, true);
        assert.equal(harness.get("working-overlay").classList.contains("hidden"), false);
        assert.equal(harness.get("screen-request").inert, true);
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 400);
        harness.clearMessages();
        await controller.approveCurrent();
        await controller.rejectCurrent();
        await controller.applySuggested();
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.workerMessages, []);
        harness.setState(controller.request, transactionState(controller.request, {
            editor: {...transactionState(controller.request).review.editor, nonce: "2"},
            reviewToken: requestToken(202),
        }));
        await controller.readState();
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.get("edit-nonce").value, controller.state.review ? "2" : "9");
        assert.equal(["editing", "dragging"].includes(controller.interaction.kind), false);
        assert.equal(controller.state.review.reviewToken, requestToken(202));
        assert.equal(harness.get("button-approve").disabled, false);
        assert.equal(harness.get("screen-request").inert, false);
    }
});

test("busy refresh blocks keyboard interaction and restores errors and inline notices", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const busy = {id: controller.request.id, state: "working", actions: []};
    harness.get("edit-nonce").focus();
    harness.setState(controller.request, busy);
    await controller.readState({refresh: true});
    assert.equal(harness.get("screen-request").inert, true);

    harness.setState(controller.request, {
        id: controller.request.id, state: "error", actions: ["retry"], error: "Failed",
    });
    await controller.readState();
    assert.equal(harness.get("screen-request").inert, false);
    assert.equal(harness.get("button-approve").disabled, false);

    controller.adoptState(busy);
    assert.equal(harness.get("screen-request").inert, true);
    const notice = {title: "Review fees", message: "Check the estimate"};
    controller.adoptState(transactionState(controller.request, {notice}));
    assert.equal(harness.get("screen-request").inert, false);
    assert.equal(harness.get("tx-notice").classList.contains("hidden"), false);
    controller.adoptState(transactionState(controller.request));
    assert.equal(harness.get("screen-request").inert, false);
});

test("a busy replacement never displays another request's review", async () => {
    const harness = await reviewedPopup(transactionState);
    const replacement = pendingRequest(harness.controller.request.id, 2);
    harness.setState(replacement, {id: replacement.id, state: "working", actions: []});
    await harness.show([replacement]);
    assert.equal(harness.get("request-title").textContent, "");
    assert.equal(harness.get("section-transaction").classList.contains("hidden"), true);
    assert.equal(harness.get("button-approve").disabled, true);
});

test("retry fences an older read and adopts its returned review without another read", async () => {
    const harness = await reviewedPopup();
    const controller = harness.controller;
    const readGate = deferred();
    const retryGate = deferred();
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getApprovalState") { return readGate.promise; }
        if (message.subject === "retryApproval") { return retryGate.promise; }
        return fallback(message);
    };
    const oldRead = controller.readState();
    await flushPopup();
    await harness.failTransport(controller);
    const retry = controller.retry();
    await flushPopup();
    readGate.resolve(commandReply(messageState(controller.request, {title: "Old review"})));
    await oldRead;
    assert.equal((controller.interaction.kind === "failed"), true);
    assert.equal(controller.isSubmitting, true);
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    retryGate.resolve(commandReply(messageState(controller.request, {title: "Fresh review", reviewToken: requestToken(202)})));
    await retry;
    assert.equal(harness.get("request-title").textContent, "Fresh review");
    assert.equal(controller.state.review.reviewToken, requestToken(202));
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["getApprovalState", "retryApproval"]);
    assert.equal(Object.hasOwn(harness.nativeMessages[1], "reviewToken"), false);
    assert.equal(Object.hasOwn(harness.nativeMessages[1], "payload"), false);
    assert.equal(harness.followUpTimerId(), null);
});

test("retry follows busy states and reconciles missing requests", async () => {
    for (const state of ["working", "missing"]) {
        const harness = await reviewedPopup();
        const controller = harness.controller;
        await harness.failTransport(controller);
        harness.handlers.native = (message, fallback) => {
            if (message.subject === "retryApproval") {
                if (state === "missing") { harness.model.requests = []; }
                return commandReply({id: message.id, state, actions: []});
            }
            return fallback(message);
        };
        await controller.retry();
        await flushPopup();
        if (state === "working") {
            assert.equal(controller.state.state, "working");
            assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 400);
            assert.equal(harness.get("working-overlay").classList.contains("hidden"), false);
        } else {
            assert.equal(controller.isActive, false);
            assert.equal(harness.followUpTimerId(), null);
            assert.equal(harness.model.closed, 1);
        }
    }
});

test("late idle switch replies preserve preparing and working requests", async () => {
    for (const busy of [false, true]) {
        for (const outcome of ["acknowledged", "transport failure", "terminal error"]) {
            const succeeds = outcome === "acknowledged";
            const intent = deferred();
            const harness = popupHarness({tab: () => intent.promise});
            let now = 0;
            harness.context.performance.now = () => now;
            await harness.boot();
            const switching = harness.queue.switchAccountFromIdle();
            await flushPopup();
            const switchTimeout = [...harness.timers.values()].find(timer => timer.delay === 60_000);
            assert.ok(switchTimeout);
            const request = pendingRequest();
            harness.model.requests = [request];
            harness.setState(request, busy
                ? {id: request.id, state: "working", actions: []}
                : transactionState(request, {
                    canBackOffRefresh: false,
                    feeLines: ["Network fee: 0.001 ETH", "Calculating…"],
                }, {actions: ["reject"]}));
            harness.notify();
            await harness.fire(harness.queue.refresh.timer);
            const controller = harness.controller;
            const originalTimer = controller.timerId;
            assert.equal(harness.timers.get(originalTimer).delay, busy ? 400 : 600);
            const title = harness.get("request-title").textContent;
            const connection = harness.get("idle-connection").textContent;
            harness.clearMessages();
            now = 250;
            if (succeeds) {
                intent.resolve(manualSwitchAcknowledgement());
            } else if (outcome === "terminal error") {
                intent.resolve({kind: "error", message: "Too many account switches are pending. Finish one, then try again."});
            } else {
                intent.reject(new Error("Late transport failure"));
            }
            await switching;
            await flushPopup();
            assert.equal(harness.timers.has(switchTimeout.id), false);
            if (busy) {
                assert.equal(controller.timerId, originalTimer);
            } else {
                assert.equal(harness.timers.has(originalTimer), false);
                await harness.fire(reviewQueueTimer(harness, 0));
                assert.equal(harness.timers.get(controller.timerId).delay, 350);
            }
            assert.equal(harness.controller, controller);
            assert.equal(harness.get("request-title").textContent, title);
            assert.equal(harness.get("idle-connection").textContent, connection);
            assert.equal(harness.get("screen-loading").classList.contains("hidden"), true);
            assert.equal(harness.get("button-approve").disabled, true);

            harness.setState(request, transactionState(request));
            now = busy ? 400 : 600;
            await harness.fire(controller.timerId);
            if (busy) { await harness.fire(reviewQueueTimer(harness, 0)); }
            assert.deepEqual(harness.nativeMessages.map(message => message.subject), busy
                ? ["getApprovalState", "getPendingRequests"]
                : ["getPendingRequests", "getApprovalState"]);
            assert.equal(harness.controller, controller);
            assert.equal(harness.get("button-approve").disabled, false);
            assert.equal(harness.timers.get(controller.timerId).delay, 600);
            const next = pendingRequest(8, 2);
            harness.model.requests = succeeds ? [next] : [];
            harness.setState(next, selectionState(next));
            harness.setState(request, {id: request.id, state: "missing", actions: []});
            now += 600;
            await harness.fire(controller.timerId);
            assert.equal(controller.isActive, false);
            if (succeeds) {
                assert.equal(harness.controller.request.requestToken, next.requestToken);
            } else {
                assert.equal(harness.model.closed, 1);
            }
        }
    }
});

test("reordered approval object keys preserve DOM nodes and transaction backoff", async () => {
    function reverseObjectKeys(value) {
        if (Array.isArray(value)) { return value.map(reverseObjectKeys); }
        if (value !== null && typeof value === "object") {
            return Object.fromEntries(Object.entries(value).reverse().map(([key, item]) =>
                [key, reverseObjectKeys(item)]
            ));
        }
        return value;
    }
    const harness = await reviewedPopup(request => transactionState(request, {
        canBackOffRefresh: true,
        notice: {title: "Review fees", message: "Updated estimate"},
    }));
    const controller = harness.controller;
    const original = normalized(controller.state);
    const reordered = reverseObjectKeys(original);
    const originalJSON = JSON.stringify(original);
    const reorderedJSON = JSON.stringify(reordered);
    assert.notEqual(originalJSON, reorderedJSON);
    assert.notDeepEqual(Object.keys(original.review.notice), Object.keys(reordered.review.notice));
    const feeRow = harness.get("tx-fee-lines").children[0];
    const accountName = harness.get("tx-account").children[0];
    const noticeTitle = harness.get("tx-notice-title");
    const writes = harness.textWrites.length;

    for (const [index, delay] of [1200, 2400, 4800, 9600, 10000, 10000].entries()) {
        harness.setState(controller.request, index % 2 === 0 ? reordered : original);
        await harness.fire(harness.followUpTimerId());

        assert.equal(harness.get("tx-fee-lines").children[0], feeRow);
        assert.equal(harness.get("tx-account").children[0], accountName);
        assert.equal(harness.get("tx-notice-title"), noticeTitle);
        assert.equal(harness.textWrites.length, writes);
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, delay);
    }
    assert.equal(JSON.stringify(original), originalJSON);
    assert.equal(JSON.stringify(reordered), reorderedJSON);
});

test("meaningful approval changes still redraw and reset transaction backoff", async () => {
    const changes = [
        state => { state.review.valueLine = "Changed value"; },
        state => { state.review.destination = "0xabcdef1234567890abcdef1234567890abcdef12"; },
        state => { state.review.reviewToken = requestToken(102); },
        state => { state.actions = state.actions.filter(action => action !== "setTransactionSpeed"); },
        state => {
            state.review.canBackOffRefresh = false;
            state.review.feeLines.push("Calculating…");
            state.actions = ["reject"];
        },
        state => { state.review.feeLines.reverse(); },
    ];
    for (const change of changes) {
        const harness = await reviewedPopup(request => transactionState(request, {
            feeLines: ["Network fee: 0.001 ETH", "Maximum fee: 0.002 ETH"],
        }));
        const controller = harness.controller;
        await harness.fire(harness.followUpTimerId());
        await harness.fire(harness.followUpTimerId());
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 2400);
        const previousFeeRow = harness.get("tx-fee-lines").children[0];
        const changed = normalized(controller.state);
        change(changed);
        harness.setState(controller.request, changed);

        await harness.fire(harness.followUpTimerId());

        assert.notEqual(harness.get("tx-fee-lines").children[0], previousFeeRow);
        assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
        assert.deepEqual(normalized(controller.state), changed);
    }
});

test("state reads coalesce and transaction polling preserves its backoff", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) =>
        message.subject === "getApprovalState" ? gate.promise : fallback(message);
    await harness.fire(harness.followUpTimerId());
    const duplicate = controller.readState({refresh: true});
    await flushPopup();
    assert.equal(harness.nativeMessages.length, 1);
    assert.equal(harness.followUpTimerId(), null);
    gate.resolve(commandReply(transactionState(controller.request)));
    await duplicate;
    harness.handlers.native = undefined;
    for (const delay of [1200, 2400, 4800, 9600, 10000, 10000]) {
        const timer = harness.followUpTimerId();
        assert.equal(harness.timers.get(timer).delay, delay);
        const historyLength = harness.timerHistory.length;
        await harness.fire(timer);
        assert.equal(harness.timerHistory.slice(historyLength).filter(timer =>
            timer.delay !== 5000
        ).length, 1);
    }
    harness.setState(controller.request, transactionState(controller.request, {valueLine: "Changed value"}));
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    harness.setState(controller.request, transactionState(controller.request, {
        canBackOffRefresh: false,
        feeLines: ["Network fee: 0.001 ETH", "Calculating…"],
    }, {actions: ["reject"]}));
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    harness.setState(controller.request, {id: controller.request.id, state: "authenticating", actions: []});
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 400);
    harness.setState(controller.request, transactionState(controller.request));
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
});

test("malformed transaction backoff rejects the review instead of silently coercing it", async () => {
    const harness = await reviewedPopup(request => transactionState(request, {canBackOffRefresh: "true"}));
    assert.equal(harness.controller.interaction.kind, "failed");
    assert.equal(harness.followUpTimerId(), null);
    await harness.get("button-approve").click();
    assert.deepEqual(approvalMessages(harness), []);
});

test("late idle status lookups probes and reloads cannot replace an active request", async () => {
    for (const stage of ["query", "probe", "reload"]) {
        for (const changed of [false, true]) {
            const harness = popupHarness({
                updateRecovery: true,
                tab: message => ({
                    buildVersion: previousBuildVersion,
                    nonce: message.nonce,
                    subject: "workflowProbe",
                    workflowVersion: 5,
                }),
            });
            await harness.boot();
            assert.ok(harness.queue.tab.recoveryTab);
            const originalTab = harness.queue.tab.activeTab;
            const recoveryTab = harness.queue.tab.recoveryTab;
            const gate = deferred();
            let reloads = 0;
            harness.browser.tabs.reload = () => {
                reloads += 1;
                return stage === "reload" ? gate.promise : Promise.resolve();
            };
            if (stage === "query") {
                let firstQuery = true;
                harness.browser.tabs.query = () => {
                    if (!firstQuery) { return Promise.resolve([harness.tab]); }
                    firstQuery = false;
                    return gate.promise;
                };
            }
            if (stage === "probe") { harness.handlers.tab = () => gate.promise; }
            const refreshing = harness.queue.refreshIdleStatus();
            await flushPopup();
            const request = pendingRequest();
            harness.model.requests = [request];
            harness.setState(request, {id: request.id, state: "working", actions: []});
            harness.notify();
            await harness.fire(harness.queue.refresh.timer);
            const controller = harness.controller;
            const timer = harness.followUpTimerId();
            if (stage === "query") {
                gate.resolve([{...harness.tab, id: 99, incognito: changed}]);
            } else if (stage === "probe") {
                gate.resolve({
                    buildVersion: changed ? packagedBuildVersion : previousBuildVersion,
                    nonce: harness.tabMessages.at(-1).message.nonce,
                    subject: "workflowProbe",
                    workflowVersion: 5,
                });
            } else if (changed) {
                gate.reject(new Error("Late reload failure"));
            } else {
                gate.resolve();
            }
            await refreshing;
            assert.equal(harness.model.closed, 0);
            assert.equal(reloads, stage === "reload" ? 1 : 0);
            assert.equal(harness.queue.tab.activeTab, originalTab);
            assert.equal(harness.queue.tab.recoveryTab, recoveryTab);
            assert.equal(harness.controller, controller);
            assert.notEqual(harness.followUpTimerId(), null);
            assert.equal(harness.get("screen-loading").classList.contains("hidden"), true);
            harness.setState(request, transactionState(request));
            await harness.fire(timer);
            assert.equal(harness.get("button-approve").disabled, false);
        }
    }
});

test("a new empty idle presentation releases Refresh without disturbing its next action", async () => {
    for (const stage of ["query", "probe", "reload"]) {
        for (const fails of [false, true]) {
            const probe = message => ({
                buildVersion: previousBuildVersion,
                nonce: message.nonce,
                subject: "workflowProbe",
                workflowVersion: 5,
            });
            const harness = popupHarness({updateRecovery: true, tab: probe});
            await harness.boot();
            const oldGate = deferred();
            let reloads = 0;
            harness.browser.tabs.reload = () => {
                reloads += 1;
                return oldGate.promise;
            };
            if (stage === "query") {
                let firstQuery = true;
                harness.browser.tabs.query = () => {
                    if (!firstQuery) { return Promise.resolve([harness.tab]); }
                    firstQuery = false;
                    return oldGate.promise;
                };
            }
            if (stage === "probe") { harness.handlers.tab = () => oldGate.promise; }
            const oldRefresh = harness.queue.refreshIdleStatus();
            await flushPopup();
            const oldProbe = harness.tabMessages.at(-1).message;
            assert.equal(harness.get("idle-check-status").disabled, true);
            harness.notify();
            await harness.fire(harness.queue.refresh.timer);
            assert.equal(harness.queue.isEmpty, true);
            assert.equal(harness.get("screen-idle").classList.contains("hidden"), false);
            assert.equal(harness.get("idle-check-status").disabled, false);

            const nextGate = deferred();
            harness.browser.tabs.query = () => nextGate.promise;
            harness.handlers.tab = probe;
            harness.browser.tabs.reload = async () => { reloads += 1; };
            const nextRefresh = harness.queue.refreshIdleStatus();
            await flushPopup();
            assert.equal(harness.get("idle-check-status").disabled, true);
            if (fails) { oldGate.reject(new Error("Superseded refresh failed")); }
            else if (stage === "query") { oldGate.resolve([harness.tab]); }
            else if (stage === "probe") { oldGate.resolve(probe(oldProbe)); }
            else { oldGate.resolve(); }
            await oldRefresh;
            assert.equal(harness.get("idle-check-status").disabled, true);
            assert.equal(harness.model.closed, 0);
            nextGate.resolve([harness.tab]);
            await nextRefresh;
            assert.equal(reloads, stage === "reload" ? 2 : 1);
            assert.equal(harness.model.closed, 1);
        }
    }
});

test("queued selection callbacks cannot replace a transport error with the retained review", async () => {
    for (const kind of ["account", "cluster"]) {
        const harness = await reviewedPopup(kind === "account" ? selectionState : request => messageState(request, {
            clusters: [{value: "devnet", label: "Devnet", isSelected: false}],
            requiresClusterSelection: true,
        }));
        const controller = harness.controller;
        const row = harness.get(kind === "account" ? "accounts-list" : "clusters").children[0];
        const snapshot = controller.state;
        const selection = JSON.stringify(controller.presentation.accounts);
        const cluster = controller.presentation.cluster;
        await harness.failTransport(controller);
        const failedUI = harness.visibleSnapshot();

        await row.emit("click");

        assert.deepEqual(harness.visibleSnapshot(), failedUI);
        assert.equal(controller.state, snapshot);
        assert.equal(JSON.stringify(controller.presentation.accounts), selection);
        assert.equal(controller.presentation.cluster, cluster);
        assert.equal((controller.interaction.kind === "failed"), true);
        assert.equal(harness.get("button-approve").textContent, "Refresh");
        assert.deepEqual(harness.nativeMessages, []);
        assert.deepEqual(harness.workerMessages, []);
    }
});

test("advanced editing pauses refresh and exclusively owns a complete draft", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const oldTimer = harness.timers.get(harness.followUpTimerId());
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    harness.get("edit-nonce").value = "9";
    harness.get("edit-nonce").emit("input");
    assert.equal(harness.followUpTimerId(), null);
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.get("tx-slider").disabled, true);
    assert.equal(harness.get("button-reject").disabled, false);
    oldTimer.callback();
    await controller.readState({refresh: true});
    await controller.approveCurrent();
    assert.equal(controller.beginSliderInteraction(), false);
    assert.deepEqual(harness.nativeMessages, []);
    assert.deepEqual(harness.workerMessages, []);
    harness.get("tx-editor").open = false;
    harness.get("tx-editor").emit("toggle");
    assert.equal(["editing", "dragging"].includes(controller.interaction.kind), false);
    assert.equal(harness.timers.get(harness.followUpTimerId()).delay, 600);
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    assert.equal(harness.get("edit-nonce").value, "1");
    const result = transactionState(controller.request, {reviewToken: requestToken(102)});
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits" ? commandReply(result) : fallback(message);
    harness.get("edit-nonce").value = "8";
    harness.get("edit-nonce").emit("input");
    await harness.get("editor-apply").click();
    assert.deepEqual(harness.nativeMessages[0].payload, {mode: "custom", nonce: "8", gasPriceGwei: "2"});
    assert.equal(harness.nativeMessages[0].reviewToken, requestToken(101));
    assert.equal(harness.get("tx-editor").open, false);
    assert.equal(harness.get("button-approve").disabled, false);
    assert.equal(harness.get("tx-slider").disabled, false);
    assert.notEqual(harness.followUpTimerId(), null);
});

test("fee-only edits follow the refreshed nonce while retyping it submits an explicit nonce", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    controller.openEditor();
    harness.get("edit-gas-price").value = "3";
    harness.get("edit-gas-price").emit("input");
    const fresh = transactionState(controller.request, {
        reviewToken: requestToken(102),
        editor: {usesEIP1559: false, nonce: "2", gasPriceGwei: "4"},
    });
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
        ? commandReply(fresh, "ignored") : fallback(message);
    await harness.get("editor-apply").click();
    assert.deepEqual(harness.nativeMessages[0].payload, {mode: "custom", gasPriceGwei: "3"});
    assert.equal(harness.get("edit-nonce").value, "2");
    harness.get("edit-nonce").value = "";
    harness.get("edit-nonce").emit("input");
    harness.get("edit-nonce").value = "2";
    harness.get("edit-nonce").emit("input");
    await harness.get("editor-apply").click();
    assert.deepEqual(harness.nativeMessages[1].payload, {mode: "custom", gasPriceGwei: "3", nonce: "2"});
});

test("Advanced activation fences a pending read before the delayed toggle event", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const editor = harness.get("tx-editor");
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" ? gate.promise : fallback(message);
    const reading = controller.readState({refresh: true});
    const clickSummary = () => {
        let prevented = false;
        harness.get("tx-editor-summary").emit("click", {preventDefault() { prevented = true; }});
        if (!prevented) { editor.open = !editor.open; }
    };

    clickSummary();
    gate.resolve(commandReply(transactionState(controller.request, {reviewToken: requestToken(999)})));
    await reading;
    editor.emit("toggle");

    assert.equal(editor.open, true);
    assert.equal(controller.interaction.kind, "editing");
    assert.equal(controller.state.review.reviewToken, requestToken(101));
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.followUpTimerId(), null);

    clickSummary();
    editor.emit("toggle");
    assert.equal(editor.open, false);
    assert.equal(controller.interaction.kind, "viewing");
    assert.notEqual(harness.followUpTimerId(), null);
});

test("interaction start fences an already-dispatched read without adopting an unseen token", async () => {
    for (const interaction of ["editor", "slider"]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const gate = deferred();
        harness.handlers.native = (message, fallback) => message.subject === "getApprovalState" ? gate.promise : fallback(message);
        const reading = controller.readState({refresh: true});
        if (interaction === "editor") {
            harness.get("tx-editor").open = true;
            harness.get("tx-editor").emit("toggle");
            harness.get("edit-nonce").value = "7";
            harness.get("edit-nonce").emit("input");
        } else {
            harness.get("tx-slider").emit("pointerdown");
            harness.get("tx-slider").value = "155";
        }
        gate.resolve(commandReply(transactionState(controller.request, {reviewToken: requestToken(999), title: "Unseen review"})));
        await reading;
        assert.equal(controller.state.review.reviewToken, requestToken(101));
        assert.equal(harness.get("request-title").textContent, "Send transaction");
        assert.equal((controller.interaction.draft ?? controller.interaction.gesture).reviewToken, requestToken(101));
        assert.equal(harness.followUpTimerId(), null);
        assert.equal(interaction === "editor" ? harness.get("edit-nonce").value : harness.get("tx-slider").value,
            interaction === "editor" ? "7" : "155");
    }
});

test("stale Apply adopts its reply without a read and preserves the draft for another explicit Apply", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    harness.get("edit-nonce").value = "7";
    harness.get("edit-nonce").emit("input");
    harness.get("edit-gas-price").value = "8";
    harness.get("edit-gas-price").emit("input");
    const fresh = transactionState(controller.request, {
        reviewToken: requestToken(102),
        editor: {usesEIP1559: false, nonce: "2", gasPriceGwei: "4"},
    });
    let attempts = 0;
    harness.handlers.native = (message, fallback) => {
        if (message.subject === "getApprovalState") { return commandReply(fresh); }
        if (message.subject === "applyTransactionEdits") {
            return commandReply(fresh, ++attempts === 1 ? "ignored" : "ok");
        }
        return fallback(message);
    };
    await harness.get("editor-apply").click();
    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["applyTransactionEdits"]);
    assert.equal(harness.get("tx-editor").open, true);
    assert.equal(harness.get("edit-nonce").value, "7");
    assert.equal(harness.get("edit-gas-price").value, "8");
    assert.equal(harness.get("edits-error").textContent, "Review changed. Check the values and apply again.");
    assert.equal(harness.get("editor-apply").disabled, false);
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.followUpTimerId(), null);
    await harness.get("editor-apply").click();
    assert.equal(attempts, 2);
    assert.equal(harness.nativeMessages[1].reviewToken, requestToken(102));
    assert.deepEqual(harness.nativeMessages[1].payload, {mode: "custom", nonce: "7", gasPriceGwei: "8"});
    assert.equal(harness.get("tx-editor").open, false);
});

test("retrying a stale nonce-only edit uses the new gas price", async () => {
    const harness = await reviewedPopup(transactionState);
    const {controller} = harness;
    controller.openEditor();
    harness.get("edit-nonce").value = "7";
    harness.get("edit-nonce").emit("input");
    const fresh = transactionState(controller.request, {
        reviewToken: requestToken(102),
        editor: {usesEIP1559: false, nonce: "2", gasPriceGwei: "4"},
    });
    harness.handlers.native = () => commandReply(fresh, "ignored");
    await harness.get("editor-apply").click();
    assert.equal(harness.get("edit-nonce").value, "7");
    assert.equal(harness.get("edit-gas-price").value, "4");
    assert.equal(harness.nativeMessages.length, 1);

    await harness.get("editor-apply").click();
    assert.equal(harness.nativeMessages[1].reviewToken, requestToken(102));
    assert.deepEqual(harness.nativeMessages[1].payload, {mode: "custom", nonce: "7", gasPriceGwei: "4"});
});

test("stale and invalid EIP-1559 edits retain only the fields the user edited", async () => {
    for (const editPriority of [true, false]) {
        const editor = {usesEIP1559: true, nonce: "1", maxPriorityFeePerGasGwei: "2", maxFeePerGasGwei: "22"};
        const harness = await reviewedPopup(request => transactionState(request, {editor}));
        const {controller} = harness;
        controller.openEditor();
        const field = harness.get(editPriority ? "edit-max-priority" : "edit-max-fee");
        field.value = editPriority ? "5" : "25";
        field.emit("input");
        const fresh = transactionState(controller.request, {
            reviewToken: requestToken(102),
            editor: {...editor, nonce: "3", maxPriorityFeePerGasGwei: "4", maxFeePerGasGwei: "24"},
        });
        harness.handlers.native = () => editPriority
            ? commandReply(fresh, "ignored") : {...commandReply(fresh), editsError: true};
        await harness.get("editor-apply").click();
        assert.equal(harness.get("edit-nonce").value, "3");
        assert.equal(harness.get("edit-max-priority").value, editPriority ? "5" : "4");
        assert.equal(harness.get("edit-max-fee").value, editPriority ? "24" : "25");

        await harness.get("editor-apply").click();
        assert.deepEqual(harness.nativeMessages[1].payload, {
            mode: "custom", maxPriorityFeePerGasGwei: editPriority ? "5" : "4", maxFeePerGasGwei: editPriority ? "24" : "25",
        });
    }
});

test("stale Apply discards a draft when recovery changes the fee model or edit capability", async () => {
    for (const changedModel of [true, false]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        harness.get("tx-editor").open = true;
        harness.get("tx-editor").emit("toggle");
        harness.get("edit-nonce").value = "7";
        harness.get("edit-nonce").emit("input");
        const fresh = changedModel ? transactionState(controller.request, {
            reviewToken: requestToken(102),
            editor: {usesEIP1559: true, nonce: "2", maxFeePerGasGwei: "9", maxPriorityFeePerGasGwei: "3"},
        }) : transactionState(controller.request, {reviewToken: requestToken(102)}, {actions: ["reject"]});
        harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
            ? commandReply(fresh, "ignored") : fallback(message);
        await harness.get("editor-apply").click();
        assert.equal(["editing", "dragging"].includes(controller.interaction.kind), false);
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(controller.state.review.reviewToken, requestToken(102));
        assert.equal(harness.nativeMessages.filter(message => message.subject === "applyTransactionEdits").length, 1);
    }
});

for (const failure of ["unavailable", "transport"]) {
    test(`${failure} edits discard the draft and retain the request until explicit Refresh`, async () => {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        harness.get("tx-editor").open = true;
        harness.get("tx-editor").emit("toggle");
        harness.get("edit-nonce").value = "7";
        harness.get("edit-nonce").emit("input");
        harness.get("edit-gas-price").value = "8";
        harness.get("edit-gas-price").emit("input");
        const fresh = transactionState(controller.request, {
            reviewToken: requestToken(102),
            editor: {usesEIP1559: false, nonce: "2", gasPriceGwei: "4"},
        });
        harness.handlers.native = (message, fallback) => {
            if (message.subject === "applyTransactionEdits") {
                if (failure === "transport") { throw new Error("Native transport failed"); }
                return commandReply(null, "unavailable");
            }
            if (message.subject === "retryApproval") { return commandReply(fresh); }
            return fallback(message);
        };

        await harness.get("editor-apply").click();
        await flushPopup();

        assert.equal(harness.controller, controller);
        assert.equal(controller.isActive, true);
        assert.equal(controller.interaction.kind, "failed");
        assert.equal(controller.editorDraft, null);
        assert.equal(harness.get("tx-editor").open, false);
        assert.equal(harness.get("request-error").textContent, "Failed to load");
        assert.equal(harness.get("button-approve").textContent, "Refresh");
        assert.equal(harness.get("button-reject").disabled, true);
        assert.equal(harness.followUpTimerId(), null);
        await controller.applyEdits();
        await controller.approve();
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["applyTransactionEdits"]);
        assert.deepEqual(harness.workerMessages, []);

        await harness.get("button-approve").click();

        assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["applyTransactionEdits", "retryApproval"]);
        assert.deepEqual(harness.workerMessages, []);
        assert.equal(controller.interaction.kind, "viewing");
        assert.equal(controller.state.review.reviewToken, requestToken(102));
        assert.equal(controller.editorDraft, null);
        assert.equal(harness.get("tx-editor").open, false);
        harness.get("tx-editor").open = true;
        harness.get("tx-editor").emit("toggle");
        assert.equal(harness.get("edit-nonce").value, "2");
        assert.equal(harness.get("edit-gas-price").value, "4");
    });
}

test("queued editor input cannot change a submitted draft or its retry payload", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    harness.get("edit-nonce").value = "7";
    harness.get("edit-nonce").emit("input");
    harness.get("edit-gas-price").value = "8";
    harness.get("edit-gas-price").emit("input");
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
        ? gate.promise : fallback(message);
    const applying = harness.get("editor-apply").click();
    await flushPopup();
    harness.get("edit-nonce").value = "99";
    harness.get("edit-nonce").emit("input");
    harness.get("tx-editor").open = false;
    harness.get("tx-editor").emit("toggle");
    assert.equal(harness.get("tx-editor").open, true);
    gate.resolve(commandReply(transactionState(controller.request, {
        reviewToken: requestToken(102),
    }), "ignored"));
    await applying;
    assert.equal(harness.get("edit-nonce").value, "7");
    assert.equal(harness.get("edit-gas-price").value, "8");
    assert.equal(harness.get("button-approve").disabled, true);
    await harness.get("editor-apply").click();
    const commands = harness.nativeMessages.filter(message => message.subject === "applyTransactionEdits");
    assert.equal(commands.length, 2);
    assert.deepEqual(commands[0].payload, {mode: "custom", nonce: "7", gasPriceGwei: "8"});
    assert.deepEqual(commands[1].payload, commands[0].payload);
    assert.equal(commands[1].reviewToken, requestToken(102));
});

test("Cancel supersedes hung reads edits and speed commands without waiting", async () => {
    for (const kind of ["read", "edits", "speed"]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const gate = deferred();
        harness.handlers.native = (message, fallback) => {
            if (kind === "read" && message.subject === "getApprovalState" ||
                kind === "edits" && message.subject === "applyTransactionEdits" ||
                kind === "speed" && message.subject === "setTransactionSpeed") { return gate.promise; }
            return fallback(message);
        };
        let pending;
        if (kind === "read") { pending = controller.readState(); }
        else if (kind === "speed") { pending = controller.setSpeed({interaction: "ended", value: 130}, requestToken(101)); }
        else {
            harness.get("tx-editor").open = true;
            harness.get("tx-editor").emit("toggle");
            harness.get("edit-nonce").value = "8";
            harness.get("edit-nonce").emit("input");
            pending = harness.get("editor-apply").click();
        }
        await flushPopup();
        if (kind === "edits") {
            assert.equal(harness.get("edit-nonce").disabled, true);
            harness.get("tx-editor").open = false;
            harness.get("tx-editor").emit("toggle");
            assert.equal(harness.get("tx-editor").open, true);
        }
        assert.equal(harness.get("button-reject").disabled, false);
        assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
        assert.equal(harness.get("screen-request").inert, false);
        await harness.get("button-reject").click();
        assert.equal(harness.nativeMessages.at(-1).subject, "rejectRequest");
        const timer = harness.followUpTimerId();
        const snapshot = harness.visibleSnapshot();
        gate.resolve(commandReply(transactionState(controller.request, {title: "Late mutation", reviewToken: requestToken(999)})));
        const result = await pending;
        if (kind === "speed") { assert.equal(result, false); }
        assert.equal(controller.isSubmitting, false);
        assert.equal(harness.followUpTimerId(), timer);
        assert.deepEqual(harness.visibleSnapshot(), snapshot);
    }
});

test("a timed-out approval observes the same request until completion without resubmitting", async () => {
    const harness = await reviewedPopup(transactionState);
    const {request} = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest" ? gate.promise : fallback(message);
    const approving = harness.controller.approveCurrent();
    await flushPopup();
    harness.setState(request, {id: request.id, state: "working", actions: []});
    await harness.fire(harness.timerHistory.at(-1).id);
    await approving;

    assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["approveRequest", "getApprovalState"]);
    assert.equal(harness.nativeMessages[1].requestToken, request.requestToken);
    assert.equal(harness.controller.state.state, "working");
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), false);
    assert.equal(harness.get("button-approve").disabled, true);
    assert.equal(harness.get("button-reject").disabled, true);

    gate.resolve(commandReply(transactionState(request)));
    await flushPopup();
    assert.equal(harness.controller.state.state, "working");
    harness.model.requests = [];
    harness.model.completed = [request];
    harness.setState(request, {id: request.id, state: "missing", actions: []});
    await harness.fire(harness.followUpTimerId());
    assert.equal(harness.model.closed, 1);
    assert.deepEqual(harness.model.completed, []);
    assert.equal(approvalMessages(harness).length, 1);
});

test("a hung approval disables Cancel without blocking replacement requests", async () => {
    const harness = await reviewedPopup(transactionState);
    const original = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest" ? gate.promise : fallback(message);
    const approving = original.approveCurrent();
    await flushPopup();
    assert.equal(harness.timerHistory.at(-1).delay, 190_000);
    assert.equal(harness.get("working-overlay").classList.contains("hidden"), true);
    assert.equal(harness.get("button-reject").disabled, true);
    await harness.get("button-reject").click();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "rejectRequest").length, 0);
    assert.equal(original.model.operation.name, "approveRequest");
    const replacement = pendingRequest(original.request.id, 2);
    harness.setState(replacement, messageState(replacement, {title: "Next request"}));
    await harness.show([replacement]);
    await harness.controller.reject();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "rejectRequest").length, 1);
    const current = harness.controller;
    const snapshot = harness.visibleSnapshot();
    gate.resolve(commandReply(transactionState(original.request)));
    await approving;
    assert.equal(harness.controller, current);
    assert.deepEqual(harness.visibleSnapshot(), snapshot);
});

test("clicks during a pending fee update are discarded and failure never approves", async () => {
    for (const success of [true, false]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        const gate = deferred();
        harness.handlers.native = (message, fallback) => message.subject === "setTransactionSpeed" ? gate.promise : fallback(message);
        harness.get("tx-slider").emit("pointerdown");
        harness.get("tx-slider").value = "155";
        harness.get("tx-slider").emit("pointerup");
        assert.equal(harness.get("button-approve").disabled, true);
        await harness.get("button-approve").click();
        await harness.get("button-approve").click();
        await controller.approve();
        if (success) { gate.resolve(commandReply(transactionState(controller.request, {reviewToken: requestToken(102)}))); }
        else { gate.reject(new Error("Native unavailable")); }
        await flushPopup();
        assert.deepEqual(harness.workerMessages, []);
        if (success) {
            assert.equal(harness.get("button-approve").disabled, false);
            await harness.get("button-approve").click();
            assert.equal(approvalMessages(harness).length, 1);
            assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
        } else {
            assert.equal((controller.interaction.kind === "failed"), true);
            await controller.approve();
            assert.deepEqual(harness.workerMessages, []);
        }
    }
});

test("idle connection text uses only the two display addresses", async () => {
    const harness = popupHarness({worker: (message, fallback) => message.subject === "getLatestConfiguration" ? {
        kind: "configuration",
        ethereumAddress: "0x0000000000000000000000000000000000000001",
        solanaPublicKey: "11111111111111111111111111111111",
    } : fallback(message)});
    await harness.boot();
    assert.equal(harness.get("idle-connection").textContent,
        "0x0000000000000000000000000000000000000001\n11111111111111111111111111111111");
});

test("idle display rejects a response with private authority fields", async () => {
    const harness = popupHarness({worker: (message, fallback) => message.subject === "getLatestConfiguration"
        ? {kind: "configuration", ethereumAddress: "0x1234", solanaPublicKey: null, context: "a".repeat(64)}
        : fallback(message)});
    await harness.boot();
    assert.equal(harness.get("idle-connection").textContent, "Failed to load");
});

test("idle configuration failures can be refreshed without switching accounts", async () => {
    for (const failure of ["busy", "transport"]) {
        let reads = 0;
        const harness = popupHarness({worker: (message, fallback) => {
            if (message.subject === "getLatestConfiguration" && ++reads === 1) {
                if (failure === "transport") { throw new Error("Unavailable"); }
                return {kind: "configurationError", error: {code: -32005, message: "Busy", data: {reason: "busy"}}};
            }
            return fallback(message);
        }});
        await harness.boot();
        const refresh = harness.get("idle-check-status");
        assert.equal(harness.queue.isEmpty, true);
        assert.equal(harness.get("idle-connection").textContent, failure === "busy"
            ? "Big Wallet is busy. Try again shortly." : "Failed to load");
        assert.equal(refresh.classList.contains("hidden"), false);
        assert.equal(refresh.disabled, false);
        await refresh.click();
        await flushPopup();
        assert.equal(reads, 2);
        assert.equal(harness.get("idle-connection").textContent, "Not connected");
        assert.equal(refresh.classList.contains("hidden"), true);
        assert.equal(harness.tabMessages.length, 0);
    }
});

test("idle tab changes clear old addresses while configuration reads are pending", async () => {
    const originalAddress = "0x0000000000000000000000000000000000000001";
    const currentAddress = "0x0000000000000000000000000000000000000002";
    const configuration = address => ({
        kind: "configuration",
        ethereumAddress: address,
        solanaPublicKey: null,
    });
    for (const outcome of ["response", "rejection", "timeout"]) {
        const stale = deferred();
        const current = deferred();
        let originalReads = 0;
        const harness = popupHarness({worker: (message, fallback) => {
            if (message.subject !== "getLatestConfiguration") { return fallback(message); }
            if (message.target.configurationKey === "https://wallet.example") {
                return ++originalReads === 1 ? configuration(originalAddress) : stale.promise;
            }
            return current.promise;
        }});
        await harness.boot();
        assert.equal(harness.get("idle-connection").textContent, originalAddress);
        await harness.queue.refreshQueue();
        await flushPopup();
        assert.equal(originalReads, 2);

        Object.assign(harness.tab, {id: 4, url: "https://other.example/path"});
        harness.notify();
        await harness.fire(harness.queue.refresh.timer);
        assert.equal(harness.get("screen-idle").classList.contains("hidden"), false);
        assert.equal(harness.get("idle-host").textContent, "https://other.example");
        assert.equal(harness.get("idle-connection").textContent, "");
        const read = harness.workerMessages.filter(message => message.subject === "getLatestConfiguration").at(-1);
        assert.deepEqual(read.target, {tabId: 4, configurationKey: "https://other.example"});

        stale.resolve(configuration(originalAddress));
        await flushPopup();
        assert.equal(harness.get("idle-connection").textContent, "");
        if (outcome === "response") {
            current.resolve(configuration(currentAddress));
        } else if (outcome === "rejection") {
            current.reject(new Error("Unavailable"));
        } else {
            const timer = harness.timerHistory.at(-1);
            assert.equal(timer.delay, 5000);
            await harness.fire(timer.id);
        }
        await flushPopup();
        const expected = outcome === "response" ? currentAddress : "Failed to load";
        assert.equal(harness.get("idle-host").textContent, "https://other.example");
        assert.equal(harness.get("idle-connection").textContent, expected);
        if (outcome === "timeout") {
            current.resolve(configuration(originalAddress));
            await flushPopup();
            assert.equal(harness.get("idle-connection").textContent, expected);
        }
        assert.equal(harness.timers.size, 0);
    }
});

test("idle connection text handles missing addresses", async () => {
    const publicKey = "11111111111111111111111111111111";
    for (const solana of [null, {publicKey}]) {
        const harness = popupHarness({worker: (message, fallback) => message.subject === "getLatestConfiguration" ? {
            kind: "configuration",
            ethereumAddress: "",
            solanaPublicKey: solana?.publicKey ?? null,
        } : fallback(message)});
        await harness.boot();
        assert.equal(harness.get("idle-connection").textContent,
            solana ? publicKey : "Not connected");
    }
});

test("a timed-out action releases its controller while late raw settlement cannot replace a retry", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits" ? gate.promise : fallback(message);
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    const applying = harness.get("editor-apply").click();
    const timeout = harness.timerHistory.at(-1);
    assert.equal(timeout.delay, 5000);
    await harness.fire(timeout.id);
    await applying;
    assert.equal((controller.interaction.kind === "failed"), true);
    assert.equal(controller.isSubmitting, false);
    harness.setState(controller.request, transactionState(controller.request, {title: "Current retry", reviewToken: requestToken(103)}));
    await harness.get("button-approve").click();
    assert.equal((controller.interaction.kind === "failed"), false);
    assert.equal(harness.get("request-title").textContent, "Current retry");
    const snapshot = harness.visibleSnapshot();
    gate.resolve(commandReply(transactionState(controller.request, {title: "Late timed-out edit", reviewToken: requestToken(999)})));
    await flushPopup();
    assert.deepEqual(harness.visibleSnapshot(), snapshot);
});

test("closing a recovered stale draft cannot approve a token whose summary is still hidden", async () => {
    const harness = await reviewedPopup(transactionState);
    const controller = harness.controller;
    harness.get("tx-editor").open = true;
    harness.get("tx-editor").emit("toggle");
    harness.get("edit-gas-price").value = "8";
    harness.get("edit-gas-price").emit("input");
    const fresh = transactionState(controller.request, {
        title: "Updated review", reviewToken: requestToken(102), feeLines: ["Network fee: 0.002 ETH"],
    });
    harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
        ? commandReply(fresh, "ignored") : fallback(message);
    await harness.get("editor-apply").click();
    assert.equal(harness.get("request-title").textContent, "Updated review");
    assert.equal(harness.get("tx-fee-lines").children[0].textContent, "Network fee: 0.002 ETH");
    assert.equal(harness.get("edit-gas-price").value, "8");
    harness.get("tx-editor").open = false;
    harness.get("tx-editor").emit("toggle");
    await harness.get("button-approve").click();
    assert.equal(approvalMessages(harness)[0].reviewToken, requestToken(102));
});

test("Cancel supersedes a hung transaction Retry only with the native reject capability", async () => {
    for (const rejectable of [true, false]) {
        const harness = await reviewedPopup(request => transactionState(request, {
            notice: {title: "Fees unavailable", message: "Try fetching the estimate again"},
        }, {actions: ["retryTransaction", ...(rejectable ? ["reject"] : [])]}));
        const controller = harness.controller;
        const gate = deferred();
        harness.handlers.native = (message, fallback) => {
            if (message.subject === "retryTransaction") { return gate.promise; }
            if (message.subject === "rejectRequest") {
                return commandReply({id: controller.request.id, state: "working", actions: []});
            }
            return fallback(message);
        };
        const retrying = harness.get("button-approve").click();
        await flushPopup();
        assert.equal(harness.nativeMessages[0].subject, "retryTransaction");
        assert.equal(harness.nativeMessages[0].reviewToken, requestToken(101));
        assert.equal(harness.get("button-reject").disabled, !rejectable);
        await harness.get("button-reject").click();
        await controller.reject();
        assert.equal(harness.nativeMessages.filter(message => message.subject === "rejectRequest").length, rejectable ? 1 : 0);
        if (rejectable) {
            assert.equal(Object.hasOwn(harness.nativeMessages[1], "reviewToken"), false);
            assert.equal(harness.get("screen-request").inert, true);
            assert.equal(harness.get("working-overlay").classList.contains("hidden"), false);
        }
        const before = harness.visibleSnapshot();
        const timer = harness.followUpTimerId();
        gate.resolve(commandReply(transactionState(controller.request, {title: "Retried preparation", reviewToken: requestToken(102)})));
        await retrying;
        if (rejectable) {
            assert.equal(controller.state.state, "working");
            assert.equal(harness.followUpTimerId(), timer);
            assert.deepEqual(harness.visibleSnapshot(), before);
        } else {
            assert.equal(controller.state.review.title, "Retried preparation");
        }
        assert.equal(approvalMessages(harness).length, 0);
    }
});

test("a pending approval locks selection and Cancel until review resumes", async () => {
    const harness = await reviewedPopup(selectionState);
    const controller = harness.controller;
    const gate = deferred();
    harness.handlers.native = (message, fallback) => message.subject === "approveRequest" ? gate.promise : fallback(message);
    const row = harness.get("accounts-list").children[0];
    const selected = normalized(controller.presentation.accounts);
    const approving = controller.approveCurrent();
    await flushPopup();
    assert.equal(row.disabled, true);
    assert.equal(harness.get("network-select").disabled, true);
    await row.emit("click");
    assert.deepEqual(normalized(controller.presentation.accounts), selected);
    assert.equal(harness.get("button-reject").disabled, true);
    await harness.get("button-reject").click();
    assert.equal(harness.nativeMessages.filter(message => message.subject === "rejectRequest").length, 0);
    gate.resolve(commandReply(harness.states.get(controller.request.requestToken) ?? messageState(controller.request)));
    await approving;
    assert.equal(controller.isSubmitting, false);
    assert.equal(harness.followUpTimerId(), null);
    assert.equal(harness.get("button-reject").disabled, false);
});

test("notices preserve compatible drafts after ignored or invalid edits", async () => {
    for (const ignored of [true, false]) {
        const harness = await reviewedPopup(transactionState);
        const controller = harness.controller;
        harness.get("tx-editor").open = true;
        harness.get("tx-editor").emit("toggle");
        harness.get("edit-gas-price").value = "8";
        harness.get("edit-gas-price").emit("input");
        harness.get("edit-nonce").value = ignored ? "7" : "invalid";
        harness.get("edit-nonce").emit("input");
        harness.get("edit-gas-price").focus();
        const focusCount = harness.focusCalls.length;
        const fresh = transactionState(controller.request, {
            reviewToken: requestToken(102),
            editor: {usesEIP1559: false, nonce: "2", gasPriceGwei: "4"},
            notice: {title: "Unsafe fees", message: "Review the fee"},
        }, {actions: ["reject", "editTransaction"]});
        harness.handlers.native = (message, fallback) => message.subject === "applyTransactionEdits"
            ? {...commandReply(fresh, ignored ? "ignored" : "ok"), ...(!ignored ? {editsError: true} : {})}
            : fallback(message);

        await harness.get("editor-apply").click();

        assert.equal(controller.interaction.kind, "editing");
        assert.equal(controller.interaction.draft.reviewToken, requestToken(102));
        assert.equal(harness.get("tx-editor").open, true);
        assert.equal(harness.get("edit-gas-price").value, "8");
        assert.equal(harness.get("edit-nonce").value, ignored ? "7" : "invalid");
        assert.equal(harness.get("edits-error").classList.contains("hidden"), false);
        assert.equal(harness.get("tx-notice-title").textContent, "Unsafe fees");
        assert.equal(harness.get("editor-apply").disabled, false);
        assert.equal(harness.get("button-approve").disabled, true);
        assert.equal(harness.document.activeElement, harness.get("edit-gas-price"));
        assert.equal(harness.focusCalls.length, focusCount);
        assert.equal(harness.followUpTimerId(), null);
        assert.deepEqual(harness.nativeMessages.map(message => message.subject), ["applyTransactionEdits"]);
    }
});

test("direct Edit focuses the applicable fee field and never sends an approval", async () => {
    for (const usesEIP1559 of [false, true]) {
        const editor = usesEIP1559
            ? {usesEIP1559, nonce: "1", maxPriorityFeePerGasGwei: "2", maxFeePerGasGwei: "22"}
            : {usesEIP1559, nonce: "1", gasPriceGwei: "2"};
        const harness = await reviewedPopup(request => transactionState(request, {
            editor, notice: {title: "Unsafe fees", message: "Edit the fee"},
        }, {actions: ["reject", "editTransaction"]}));
        const controller = harness.controller;

        await harness.get("button-approve").click();

        assert.equal(harness.get("tx-editor").open, true);
        assert.equal(controller.interaction.kind, "editing");
        assert.equal(controller.interaction.draft.reviewToken, requestToken(101));
        assert.equal(harness.document.activeElement,
            harness.get(usesEIP1559 ? "edit-max-priority" : "edit-gas-price"));
        assert.equal(harness.get("editor-apply").disabled, false);
        assert.equal(harness.get("button-approve").disabled, true);
        assert.deepEqual(harness.nativeMessages, []);
    }
});

test("notice disappearance and busy states never reopen advanced editing", async () => {
    const notice = {title: "Fees updated", message: "Check the estimate"};
    const harness = await reviewedPopup(request => transactionState(request, {notice}));
    const controller = harness.controller;
    assert.equal(harness.get("tx-editor").open, false);
    await harness.get("tx-editor-summary").click();
    assert.equal(harness.get("tx-editor").open, true);
    await harness.get("tx-editor-summary").click();
    assert.equal(harness.get("tx-editor").open, false);

    let revision = 101;
    for (const busyState of [null, "working", "authenticating"]) {
        if (busyState) {
            harness.setState(controller.request, {id: controller.request.id, state: busyState, actions: []});
            await controller.readState();
        }
        for (const present of [true, false]) {
            harness.setState(controller.request, transactionState(controller.request, {
                ...(present ? {notice} : {}), reviewToken: requestToken(++revision),
            }));
            await controller.readState();
            assert.equal(harness.get("tx-notice").classList.contains("hidden"), !present);
            assert.equal(harness.get("tx-editor").open, false);
            assert.equal(controller.interaction.kind, "viewing");
        }
    }
});

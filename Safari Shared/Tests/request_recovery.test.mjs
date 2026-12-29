import assert from "node:assert/strict";
import {createRequire} from "node:module";
import test from "node:test";
import {nativeAdmissionRejection} from "./test_helpers.mjs";

const require = createRequire(import.meta.url);
const {initial, transition, prepareDelivery} = require("../Resources/request_recovery.js");
const wire = require("../Resources/bridge_wire.js");
const {requestTTLMilliseconds: lifetime, responseExpiryMilliseconds: retention} = wire.WORKFLOW_POLICY;
const authority = {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}};
const ethereum = {address: "0x" + "1".repeat(40), chainId: "0x1"};
const configuration = {...authority, ethereum, solana: null};
const requestToken = "123e4567-e89b-12d3-a456-426614174000";
const acknowledgement = {id: 7, requestToken, admissionKind: "new", approvalRequired: true, state: configuration};
const message = {id: 7, provider: "ethereum", name: "requestAccounts", body: {...ethereum, object: {}}};
const transfer = {...message, name: "signTransaction", body: {...ethereum,
    object: {from: ethereum.address, to: "0x" + "2".repeat(40), value: "0x1", data: "0x"}}};
const epoch = "b".repeat(64);

function at(now, elapsed = now) {
    return {now, elapsed, visible: true, configuration: {...configuration, ethereumNonceEpoch: epoch}};
}

function start(request = message, context = at(0)) {
    assert.ok(wire.isMessage("ProviderRequest", request), request.name);
    const {body, error} = wire.approvalBody(request);
    assert.equal(error, undefined, request.name);
    const model = initial({message: {...request, body}, authority, enqueueAttempt: "c".repeat(32)}, context);
    return transition(model, {type: "start"}, context);
}

function timer(model, context) {
    assert.equal(model.operation.kind, "scheduled");
    return transition(model, {type: "timer", operation: model.operation}, context);
}

function sent(model, context = at(0)) {
    assert.equal(model.operation.kind, "enqueue");
    assert.ok(wire.isMessage("RuntimeDappRequest", {...model.operation.request, documentSession: "d".repeat(32)}));
    return transition(model, {type: "sent", operation: model.operation}, context);
}

function reply(model, response, context = at(0)) {
    const next = transition(model, {type: "reply", operation: model.operation, response}, context);
    if (next.operation.kind !== "publish") { return next; }
    return transition(next, {type: "published", operation: next.operation}, context);
}

test("waiting for a nonce epoch binds only the original context and keeps the admission deadline", () => {
    const waiting = start(transfer, {...at(0), configuration});
    assert.equal(waiting.phase, "awaitingNonceEpoch");
    assert.equal(waiting.operation.refreshConfiguration, true);
    const changed = timer(waiting, {...at(500), configuration: {...at(500).configuration, context: "d".repeat(64)}});
    assert.equal(changed.phase, "delivered");
    assert.equal(timer(waiting, at(lifetime)).phase, "delivered");
    const ready = timer(waiting, at(500));
    assert.equal(ready.operation.request.authority.ethereumNonceEpoch, epoch);
    assert.equal(ready.operation.request.admissionDeadline, lifetime);
    assert.equal(waiting.authority.ethereumNonceEpoch, undefined);
});

test("only attempts sent to the wallet make a later rejection ambiguous", () => {
    const first = start();
    const rejected = nativeAdmissionRejection(7);
    const unsent = reply(first, undefined);
    const refused = reply(sent(timer(unsent, at(500)), at(500)), rejected, at(500));
    assert.equal(refused.operation.kind, "deliver");
    assert.equal(refused.operation.response.error.code, -32005);

    let retry = reply(sent(first), undefined);
    let now = 0;
    for (const delay of [500, 1000, 2000, 4000, 5000, 5000]) {
        assert.equal(retry.operation.delay, delay);
        now += delay;
        const attempt = timer(retry, at(now));
        assert.equal(attempt.operation.request.enqueueAttempt, first.operation.request.enqueueAttempt);
        retry = reply(sent(attempt, at(now)), rejected, at(now));
    }
    assert.equal(retry.phase, "enqueuing");
});

test("either clock can force replay, and rolling the wall clock back cannot reopen admission", () => {
    const retry = reply(sent(start()), undefined);
    for (const context of [at(lifetime, 500), at(500, lifetime - 0.5)]) {
        const replay = timer(retry, context);
        assert.equal(replay.operation.request.replayOnly, true);
        assert.equal(replay.operation.request.approvalWindow.remaining, 0);
    }
    const expired = at(lifetime, 500);
    const backoff = reply(sent(timer(retry, expired), expired), undefined, expired);
    const rewound = timer(backoff, at(1500));
    assert.equal(rewound.operation.request.replayOnly, true);
    assert.deepEqual(rewound.operation.request.approvalWindow, {deadline: 1500, remaining: 0});
    assert.equal(timer(backoff, at(lifetime + retention)).phase, "delivered");
});

test("ecRecover retries stop at admission expiry without a retained-response window", () => {
    const recover = {...message, name: "ecRecover", body: {...ethereum,
        object: {message: "0x01", signature: "0x" + "01".repeat(65)}}};
    const retry = reply(sent(start(recover)), undefined, at(lifetime - 250));
    assert.equal(retry.operation.delay, 250);
    const last = timer(retry, at(lifetime));
    assert.equal(last.operation.kind, "deliver");
    assert.equal(last.operation.unknownSubmission, false);
});

test("acknowledgement retires the payload, and a lost expiry poll never reopens approval", () => {
    const waiting = reply(sent(start()), acknowledgement);
    assert.equal(waiting.operation.delay, 1000);
    assert.deepEqual(waiting.message, {id: 7, provider: "ethereum", name: "requestAccounts"});
    assert.equal(waiting.authority, undefined);
    assert.equal(waiting.enqueueAttempt, undefined);
    const poll = timer(waiting, at(lifetime, 1000));
    assert.equal(poll.operation.request.subject, "expireResponse");
    assert.equal(poll.operation.request.requestToken, requestToken);
    assert.equal(Object.hasOwn(poll.operation.request, "message"), false);
    const retry = reply(poll, undefined, at(1100));
    assert.deepEqual(timer(retry, at(2100)).operation.request, poll.operation.request);
});

test("a late acknowledgement cannot replace a retry or its response handle", () => {
    const original = sent(start());
    const retry = sent(timer(reply(original, undefined), at(500)), at(500));
    const stale = {type: "reply", operation: original.operation, response: acknowledgement};
    assert.equal(transition(retry, stale, at(550)), retry);
    const current = "223e4567-e89b-12d3-a456-426614174000";
    const accepted = reply(retry, {...acknowledgement, requestToken: current, approvalRequired: false}, at(600));
    assert.equal(accepted.operation.kind, "poll");
    assert.equal(accepted.operation.request.requestToken, current);
    assert.equal(transition(accepted, stale, at(650)), accepted);
});

test("wakeups during a read coalesce, and stale timers and replies cannot replace a newer read", () => {
    const waiting = reply(sent(start()), acknowledgement);
    const first = timer(waiting, at(1000));
    const once = transition(first, {type: "wake"}, at(1100));
    const twice = transition(once, {type: "wake"}, at(1200));
    assert.equal(twice.operation, first.operation);
    const next = reply(twice, {id: 7, pending: true}, at(1300));
    assert.equal(next.operation.kind, "poll");
    assert.notEqual(next.operation, first.operation);
    assert.equal(transition(next, {type: "timer", operation: waiting.operation}, at(1400)), next);
    assert.equal(transition(next, {type: "reply", operation: first.operation, response: {id: 7, missing: true}}, at(1400)), next);
    const settled = reply(next, {id: 7, pending: true}, at(1500));
    assert.equal(settled.operation.delay, 1000);
});

test("a suspended tab spends at most one failed poll and retry interval before a pending reply resets the budget", () => {
    const poll = timer(reply(sent(start()), acknowledgement), at(1000));
    const resumed = {...at(lifetime + retention), visible: false};
    const retry = reply(poll, {id: 7, unavailable: true}, resumed);
    assert.equal(retry.operation.delay, 5250);
    assert.equal(retry.responseFailureMilliseconds, poll.operation.timeout + 5250);
    const next = at(resumed.now + 5250);
    const pending = reply(timer(retry, next), {id: 7, pending: true}, next);
    assert.equal(pending.phase, "waiting");
    assert.equal(pending.responseFailureMilliseconds, 0);
});

test("replacement during configuration publication starts one poll and keeps a committed receipt", () => {
    const attempt = sent(start(transfer));
    const accepted = transition(attempt, {type: "reply", operation: attempt.operation, response: acknowledgement}, at(1));
    assert.equal(accepted.operation.kind, "publish");
    const draining = transition(accepted, {type: "replace"}, at(1));
    const poll = transition(draining, {type: "published", operation: accepted.operation}, at(1));
    assert.equal(poll.operation.kind, "poll");
    const pending = reply(poll, {id: 7, pending: true}, at(2));
    assert.equal(pending.operation.delay, 1000);
    const read = timer(pending, at(1002));
    const receipt = {kind: "result", id: 7, name: transfer.name, provider: transfer.provider,
        result: "0x" + "ab".repeat(32), approvalCommitted: true, state: configuration};
    const delivered = prepareDelivery(reply(read, receipt, at(1003)), {replacing: true});
    assert.deepEqual(delivered.response, {...receipt, state: null});
    assert.equal(delivered.release, false);
    const uncommitted = prepareDelivery(reply(read, {...receipt, approvalCommitted: false}, at(1003)), {replacing: true});
    assert.equal(uncommitted.unknownSubmission, true);
    assert.equal(uncommitted.response.kind, "error");
});

test("replacement drains sent transfers but never retries an uncertain submission", () => {
    const attempt = sent(start(transfer));
    const draining = transition(attempt, {type: "replace"}, at(1));
    const lost = reply(draining, undefined, at(2));
    assert.equal(lost.phase, "delivered");
    assert.equal(lost.operation.unknownSubmission, true);
    const delayed = transition(reply(attempt, undefined, at(1)), {type: "replace"}, at(2));
    assert.equal(delayed.operation.unknownSubmission, true);

    const poll = reply(draining, acknowledgement, at(2));
    assert.equal(poll.operation.kind, "poll");
    assert.equal(poll.operation.request.requestToken, requestToken);
    const timedOut = transition(poll, {type: "fail"}, at(20_001));
    assert.equal(timedOut.operation.unknownSubmission, true);
    assert.equal(transition(timedOut, {type: "reply", operation: poll.operation, response: {id: 7, pending: true}}, at(20_002)), timedOut);
});

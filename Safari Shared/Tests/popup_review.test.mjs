import assert from "node:assert/strict";
import {createRequire} from "node:module";
import test from "node:test";

const require = createRequire(import.meta.url);
const {initial, transition, decision} = require("../Resources/popup_review.js");
const {type2Transaction, selectAccount, solanaSignMessage, switchAccount, working} = require("./fixtures/popup_contract.json");
const start = {now: 0, revision: 0};

function reviewed(reply = type2Transaction) {
    const reading = transition(initial(start), {type: "read"}, start);
    return transition(reading, {
        type: "reply", operation: reading.operation, reply: structuredClone(reply),
    }, start);
}

test("an overdue fee refresh precedes notifications that arrive during a queue check", () => {
    const original = reviewed();
    const notified = {now: 550, revision: 1};
    const scheduled = transition(original, {type: "queueChanged"}, notified);
    assert.equal(scheduled.operation.delay, 0);
    assert.equal(scheduled.operation.refreshDeadline, 600);
    assert.equal(transition(scheduled, {type: "timer", operation: original.operation}, notified), scheduled);
    const checking = transition(scheduled, {type: "timer", operation: scheduled.operation}, notified);
    assert.equal(checking.operation.kind, "checkingQueue");

    const overdue = {now: 650, revision: 2};
    const pending = transition(checking, {type: "queueChanged"}, overdue);
    const queue = {currentReviewPending: true, pendingCount: 2, completedResponses: []};
    const due = transition(pending, {type: "queueReply", operation: checking.operation, queue}, overdue);
    assert.equal(due.operation.delay, 0);
    assert.equal(due.pendingCount, undefined);
    const reading = transition(due, {type: "timer", operation: due.operation}, overdue);
    assert.equal(reading.operation.kind, "reading");
    const refreshed = transition(reading, {type: "reply", operation: reading.operation, reply: type2Transaction}, overdue);
    assert.equal(refreshed.refreshDelay, 1200);
    assert.equal(refreshed.operation.delay, 0);
    const rechecking = transition(refreshed, {type: "timer", operation: refreshed.operation}, overdue);
    assert.equal(rechecking.operation.kind, "checkingQueue");
    const current = transition(rechecking, {type: "queueReply", operation: rechecking.operation, queue}, overdue);
    assert.equal(current.operation.delay, 1200);
    assert.equal(current.pendingCount, 2);
});

test("approval timeout observes once and keeps both decisions locked until the reply", () => {
    const approving = transition(reviewed(), {type: "approve"}, start);
    const observing = transition(approving, {type: "approvalTimeout", operation: approving.operation}, start);
    assert.deepEqual(observing.operation.message, {subject: "getApprovalState"});
    assert.equal(decision(observing).primaryEnabled, false);
    assert.equal(decision(observing).rejectEnabled, false);
    assert.equal(transition(observing, {type: "approve"}, start), observing);
    assert.equal(transition(observing, {type: "reject"}, start), observing);
    assert.equal(transition(observing, {type: "approvalTimeout", operation: observing.operation}, start), observing);
    const polling = transition(observing, {type: "reply", operation: observing.operation, reply: working}, start);
    assert.equal(polling.operation.delay, 400);
});

test("account choices survive a read but require reselection when the review token changes", () => {
    const review = reviewed(selectAccount);
    const account = review.approval.review.accounts[0];
    const cleared = transition(review, {type: "account", account}, start);
    assert.equal(decision(cleared).primaryEnabled, false);
    assert.equal(transition(cleared, {type: "approve"}, start), cleared);
    const reading = transition(cleared, {type: "read"}, start);
    const same = transition(reading, {type: "reply", operation: reading.operation, reply: selectAccount}, start);
    assert.deepEqual(same.presentation.accounts, []);
    const selected = transition(same, {type: "account", account}, start);
    assert.deepEqual(decision(selected).payload, {selectedAccounts: [0], chainId: "0x1"});
    const refresh = transition(selected, {type: "read"}, start);
    const reply = structuredClone(selectAccount);
    reply.approval.review.reviewToken = "00000000-0000-4000-8000-000000000094";
    const changed = transition(refresh, {type: "reply", operation: refresh.operation, reply}, start);
    assert.equal(changed.presentation.accounts, null);
    assert.equal(decision(changed).primaryEnabled, false);
    assert.equal(transition(changed, {type: "approve", payload: decision(selected).payload}, start), changed);
});

test("approval waits for a required network or cluster and uses the current selection", () => {
    const ethereum = structuredClone(selectAccount);
    ethereum.approval.review.networks[0].isSelected = false;
    for (const [fixture, selection, payload] of [
        [ethereum, {type: "network", chainId: "0x1"}, {selectedAccounts: [0], chainId: "0x1"}],
        [solanaSignMessage, {type: "cluster", value: "devnet"}, {cluster: "devnet"}],
    ]) {
        const model = reviewed(fixture);
        const approve = {type: "approve", payload: {selectedAccounts: [9], chainId: "0x2", cluster: "testnet"}};
        assert.equal(decision(model).primaryEnabled, false);
        assert.equal(transition(model, approve, start), model);
        const selected = transition(model, selection, start);
        const submitted = transition(selected, approve, start);
        assert.deepEqual(submitted.operation.message, {
            subject: "approveRequest", payload, reviewToken: fixture.approval.review.reviewToken,
        });
    }
});

test("an enabled refresh cannot submit an approval, while explicit disconnect sends an empty selection", () => {
    const empty = structuredClone(switchAccount);
    empty.approval.review.allowsEmptySelection = false;
    const refresh = reviewed(empty);
    assert.equal(decision(refresh).kind, "refresh");
    assert.equal(decision(refresh).primaryEnabled, true);
    assert.equal(transition(refresh, {type: "approve"}, start), refresh);

    const disconnect = transition(reviewed(switchAccount), {type: "approve"}, start);
    assert.deepEqual(disconnect.operation.message.payload, {selectedAccounts: []});
});

test("a stale edit refreshes untouched fields without mutating the submitted draft", () => {
    const opened = transition(reviewed(), {type: "openEditor"}, start);
    const edited = transition(opened, {type: "editField", name: "maxPriorityFeePerGasGwei", value: "5"}, start);
    const submitted = transition(edited, {type: "applyEdits"}, start);
    assert.equal(opened.interaction.draft.values.maxPriorityFeePerGasGwei, "1");
    assert.equal(opened.interaction.draft.editedFields.size, 0);
    const reply = structuredClone(type2Transaction);
    reply.status = "ignored";
    const review = reply.approval.review;
    review.reviewToken = "00000000-0000-4000-8000-000000000093";
    Object.assign(review.editor, {nonce: "3", maxPriorityFeePerGasGwei: "4", maxFeePerGasGwei: "24"});
    const recovered = transition(submitted, {type: "reply", operation: submitted.operation, reply}, start);
    assert.deepEqual(submitted.interaction.draft.values, {
        nonce: "2", maxPriorityFeePerGasGwei: "5", maxFeePerGasGwei: "20",
    });
    assert.equal(submitted.interaction.draft.reviewToken, type2Transaction.approval.review.reviewToken);
    assert.equal(recovered.operation.kind, "idle");
    assert.deepEqual(recovered.interaction.draft.values, {
        nonce: "3", maxPriorityFeePerGasGwei: "5", maxFeePerGasGwei: "24",
    });
    const retry = transition(recovered, {type: "applyEdits"}, start);
    assert.equal(retry.operation.message.reviewToken, review.reviewToken);
    assert.deepEqual(retry.operation.message.payload, {
        mode: "custom", maxPriorityFeePerGasGwei: "5", maxFeePerGasGwei: "24",
    });
});

test("reject supersedes a submitted edit and fences its reply", () => {
    const opened = transition(reviewed(), {type: "openEditor"}, start);
    const edited = transition(opened, {type: "editField", name: "nonce", value: "8"}, start);
    const submitting = transition(edited, {type: "applyEdits"}, start);
    assert.equal(submitting.operation.message.subject, "applyTransactionEdits");
    const rejecting = transition(submitting, {type: "reject"}, start);
    assert.equal(rejecting.operation.message.subject, "rejectRequest");
    assert.equal(rejecting.interaction.kind, "viewing");
    const late = {type: "reply", operation: submitting.operation, reply: type2Transaction};
    assert.equal(transition(rejecting, late, start), rejecting);
});

test("approval blocks rejection and its reply cannot revive a released review", () => {
    const approving = transition(reviewed(), {type: "approve"}, start);
    assert.equal(approving.operation.message.subject, "approveRequest");
    assert.equal(transition(approving, {type: "reject"}, start), approving);
    const released = transition(approving, {type: "release"}, start);
    assert.equal(released.approval, null);
    assert.equal(released.operation.kind, "idle");
    const late = {type: "reply", operation: approving.operation, reply: type2Transaction};
    assert.equal(transition(released, late, start), released);
});

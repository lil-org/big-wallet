import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {createRequire} from "node:module";
import test from "node:test";

const require = createRequire(import.meta.url);
const rawWire = require("../Resources/popup_wire.js");
const normalized = value => JSON.parse(JSON.stringify(value));
const wire = {
    decodeQueue: value => normalized(rawWire.decodeQueue(value, 91)),
    decodeApprovalState: (...args) => normalized(rawWire.decodeApprovalState(...args)),
    decodeCommandResult: (value, id = 91) => normalized(rawWire.decodeCommandResult("getApprovalState", value, id)),
};
const wireFixtures = JSON.parse(await readFile(new URL("fixtures/popup_contract.json", import.meta.url), "utf8"));

const fixtures = Object.fromEntries(Object.entries(wireFixtures).map(([name, value]) => [name, value.approval ?? value]));

for (const [name, value] of Object.entries(wireFixtures)) {
    test(`popup contract decodes the shared ${name} fixture`, () => {
        const decoded = value.completedResponses ? wire.decodeQueue(value)
            : wire.decodeCommandResult(value, value.approval?.id);
        assert.deepEqual(decoded, value);
    });
}

test("popup decoder rejects unknown fields at every owned object boundary", () => {
    for (const edit of [
        source => { source.extra = "unexpected"; },
        source => { source.review.extra = "unexpected"; },
        source => { source.review.accounts[0].extra = "unexpected"; },
        source => { source.actions.push("arbitraryAction"); },
    ]) {
        const source = structuredClone(fixtures.selectAccount);
        edit(source);
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
});

test("popup decoding rejects malformed decorative images without changing the source", () => {
    const source = structuredClone(fixtures.signMessage);
    source.review.account.icon = 7;
    const before = structuredClone(source);
    assert.equal(wire.decodeApprovalState(source, source.id), null);
    assert.deepEqual(source, before);
    source.review.account.icon = null;
    assert.equal(wire.decodeApprovalState(source, source.id), null);
});

test("popup decoding requires matching identity and complete transaction fields", () => {
    assert.equal(wire.decodeApprovalState(fixtures.legacyTransaction, 92), null);
    const source = structuredClone(fixtures.type2Transaction);
    delete source.review.editor.maxFeePerGasGwei;
    assert.equal(wire.decodeApprovalState(source, source.id), null);
    assert.equal(wire.decodeApprovalState({...fixtures.working, review: fixtures.signMessage.review}, 91), null);
});

test("message review pages require complete and consistent bounds", () => {
    for (const field of ["messagePage", "messagePageCount"]) {
        const source = structuredClone(fixtures.signMessage);
        delete source.review[field];
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
    for (const [messagePage, messagePageCount] of [[-1, 2], [0, 0], [2, 2], [3, 2], [0.5, 2], [0, 1.5], ["0", 2], [0, null]]) {
        const source = structuredClone(fixtures.signMessage);
        Object.assign(source.review, {messagePage, messagePageCount});
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
    const source = structuredClone(fixtures.solanaSignMessage);
    Object.assign(source.review, {messagePage: 1, messagePageCount: 3});
    assert.deepEqual(wire.decodeApprovalState(source, source.id), source);
});

test("add-chain reviews require chain identity and a bounded currency scale", () => {
    for (const field of ["chainId", "currencySymbol", "currencyDecimals"]) {
        const source = structuredClone(fixtures.addChain);
        delete source.review[field];
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
    for (const currencyDecimals of [-1, 256, 18.5, "24", null]) {
        const source = structuredClone(fixtures.addChain);
        source.review.currencyDecimals = currencyDecimals;
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
});

test("popup transaction backoff accepts only a boolean when present", () => {
    for (const canBackOffRefresh of [undefined, null, "true", 1, [], {}, false, true]) {
        const source = structuredClone(fixtures.legacyTransaction);
        source.review.canBackOffRefresh = canBackOffRefresh;
        const before = structuredClone(source);
        assert.deepEqual(wire.decodeApprovalState(source, source.id),
            typeof canBackOffRefresh === "boolean" ? source : null);
        assert.deepEqual(source, before);
    }
    const source = structuredClone(fixtures.legacyTransaction);
    delete source.review.canBackOffRefresh;
    assert.deepEqual(wire.decodeApprovalState(source, source.id), source);
});

test("popup queue allows absent metadata but rejects malformed present metadata", () => {
    const queue = structuredClone(fixtures.queue);
    delete queue.layoutDirection;
    delete queue.strings;
    assert.deepEqual(wire.decodeQueue(queue), queue);
    for (const [field, values] of [
        ["strings", [undefined, null, "translations", [], {refresh: "Refresh", cancel: 1}]],
        ["layoutDirection", [undefined, null, "auto", true, [], {}]],
    ]) {
        for (const value of values) {
            const source = {...structuredClone(queue), [field]: value};
            const before = structuredClone(source);
            assert.equal(wire.decodeQueue(source), null);
            assert.deepEqual(source, before);
        }
    }
    for (const layoutDirection of ["ltr", "rtl"]) {
        const source = {...queue, layoutDirection, strings: {refresh: "Refresh"}};
        assert.deepEqual(wire.decodeQueue(source), source);
    }
});

test("popup edit feedback is command scoped and only accompanies successful command responses", () => {
    const approval = fixtures.legacyTransaction;
    const response = {status: "ok", approval, editsError: true};
    assert.deepEqual(wire.decodeCommandResult(response, approval.id), response);
    for (const editsError of [false, null, "true", undefined]) {
        assert.equal(wire.decodeCommandResult({...response, editsError}, approval.id), null);
    }
    for (const status of ["ignored", "unavailable"]) {
        assert.equal(wire.decodeCommandResult({...response, status}, approval.id), null);
    }
    assert.deepEqual(wire.decodeCommandResult({status: "ok", approval}, approval.id), {status: "ok", approval});
});

test("a queue only reveals a request when the popup needs a new review", () => {
    const empty = {pendingCount: 0, currentReviewPending: false, completedResponses: []};
    const retained = {...empty, pendingCount: 2, currentReviewPending: true};
    assert.deepEqual(wire.decodeQueue(empty), empty);
    assert.deepEqual(wire.decodeQueue(retained), retained);
    for (const invalid of [
        {...empty, currentRequest: fixtures.queue.currentRequest},
        {...empty, currentReviewPending: true},
        {...empty, pendingCount: 1},
        {...retained, currentRequest: fixtures.queue.currentRequest},
    ]) {
        assert.equal(wire.decodeQueue(invalid), null);
    }
});

test("popup queue and command replies retain their exact identity contracts", () => {
    const queue = structuredClone(fixtures.queue);
    queue.completedResponses[0].extra = true;
    assert.equal(wire.decodeQueue(queue), null);
    assert.equal(wire.decodeCommandResult({status: "ok", actions: ["approve"]}), null);
    assert.equal(wire.decodeCommandResult({status: "arbitrary"}), null);
    assert.equal(wire.decodeCommandResult(undefined), null);
    assert.equal(wire.decodeCommandResult({status: "ok"}, 91), null);
    assert.equal(wire.decodeCommandResult({status: "ok", approval: null}, 91), null);
    assert.equal(wire.decodeCommandResult(fixtures.working, 91), null);
    assert.equal(wire.decodeCommandResult(wireFixtures.working, 92), null);
    assert.equal(wire.decodeCommandResult({...wireFixtures.working, extra: true}, 91), null);
    for (const status of ["ignored", "unavailable"]) {
        const empty = {status, approval: null};
        assert.deepEqual(wire.decodeCommandResult(empty, 91), empty);
    }
    const current = {status: "ignored", approval: fixtures.working};
    assert.deepEqual(wire.decodeCommandResult(current, 91), current);
    assert.equal(wire.decodeCommandResult({status: "unavailable", approval: fixtures.working}, 91), null);
    assert.equal(wire.decodeCommandResult({status: "unavailable", approval: fixtures.legacyTransaction}, 91), null);
});

test("popup selection references distinguish equal addresses and reject conflicting display values", () => {
    const source = structuredClone(fixtures.selectAccount);
    source.review.accounts[0].address = `0x${"ab".repeat(20)}`;
    source.review.selectedAccounts[0].address = source.review.accounts[0].address;
    source.review.accounts.push({
        ...source.review.accounts[0],
        address: `0x${"AB".repeat(20)}`,
    });
    assert.equal(wire.decodeApprovalState(source, source.id), null);

    source.review.accounts[1].accountIndex = 1;
    source.review.accounts[1].address = source.review.accounts[0].address;
    assert.deepEqual(wire.decodeApprovalState(source, source.id), source);

    source.review.selectedAccounts[0].address = "different";
    assert.equal(wire.decodeApprovalState(source, source.id), null);
});

test("popup selection pages validate bounds and include off-page selections", () => {
    const source = structuredClone(fixtures.selectAccount);
    source.review.accountPageCount = 2;
    source.review.accounts = [];
    assert.deepEqual(wire.decodeApprovalState(source, source.id), source);
    for (const edit of [
        review => { review.accountPage = -1; },
        review => { review.accountPage = review.accountPageCount; },
        review => { review.accountPageCount = 0; },
        review => { review.networkPage = -1; },
        review => { review.networkPage = review.networkPageCount; },
        review => { review.networkPageCount = 0; },
        review => { delete review.networkCatalogRevision; },
        review => { review.networkCatalogRevision = "invalid"; },
        review => { review.networks = Array.from({length: 65}, (_, index) => ({
            chainId: `0x${(index + 1).toString(16)}`, name: `Network ${index}`, isSelected: false,
        })); },
        review => { review.selectedAccounts.push({...review.selectedAccounts[0], accountIndex: 1}); },
        review => { review.accounts = Array.from({length: 33}, (_, index) => ({
            ...fixtures.selectAccount.review.accounts[0], accountIndex: index + 1,
        })); },
    ]) {
        const invalid = structuredClone(source);
        edit(invalid.review);
        assert.equal(wire.decodeApprovalState(invalid, invalid.id), null);
    }
});

test("popup editors validate and preserve fee fields outside the active fee model", () => {
    for (const [fixture, field] of [
        [fixtures.type2Transaction, "gasPriceGwei"],
        [fixtures.legacyTransaction, "maxFeePerGasGwei"],
    ]) {
        const source = structuredClone(fixture);
        source.review.editor[field] = "12";
        assert.deepEqual(wire.decodeApprovalState(source, source.id), source);

        source.review.editor[field] = 12;
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
});

test("popup optional fields distinguish absent properties from invalid values", () => {
    const queue = structuredClone(fixtures.queue);
    delete queue.layoutDirection;
    delete queue.strings;
    assert.deepEqual(wire.decodeQueue(queue), queue);
    for (const value of [undefined, null]) {
        const source = structuredClone(queue);
        source.layoutDirection = value;
        assert.equal(wire.decodeQueue(source), null);
    }
    const working = {id: fixtures.working.id, state: "working", actions: []};
    assert.deepEqual(wire.decodeApprovalState(working, working.id), working);
    for (const field of ["host", "error", "review"]) {
        for (const value of [undefined, null]) {
            assert.equal(wire.decodeApprovalState({...working, [field]: value}, working.id), null);
        }
    }
    const message = structuredClone(fixtures.signMessage);
    delete message.review.account.icon;
    assert.deepEqual(wire.decodeApprovalState(message, message.id), message);
    for (const value of [undefined, null]) {
        const source = structuredClone(message);
        source.review.account.icon = value;
        assert.equal(wire.decodeApprovalState(source, source.id), null);
    }
});

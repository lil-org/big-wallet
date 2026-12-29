import assert from "node:assert/strict";
import {createRequire} from "node:module";
import test from "node:test";
import {BrowserLifecycle, idleRecovery} from "../../Scripts/approval_lifecycle/browser.mjs";
import {awaitReview} from "../../Scripts/approval_lifecycle/mandatory.mjs";
import {LifecycleSession} from "../../Scripts/approval_lifecycle/session.mjs";
import {LifecycleFailure} from "../../Scripts/approval_lifecycle/scheduler.mjs";
import {FakeRPC, handleKey} from "../../Scripts/approval_lifecycle/oracle.mjs";
import {deferred, ethereumBroadcastRow, ethereumReservationRow, heldOperationLocks, nativeAdmissionRejection, popupQueueSnapshot} from "./test_helpers.mjs";

const require = createRequire(new URL("../Inpage Provider/package.json", import.meta.url));
const {keccak_256} = require("@noble/hashes/sha3");
const {ed25519} = require("@noble/curves/ed25519");
const {secp256k1} = require("@noble/curves/secp256k1");
const {Keypair, SystemProgram, Transaction} = require("@solana/web3.js");
const base58Module = require("bs58");
const base58 = base58Module.default || base58Module;
const consentProcess = {epoch: "approval-1", role: "approval"};

test("inspection retries only explicit durable unavailability from either native process", async () => {
    for (const unavailableRole of ["bridge", "approval"]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        let available = false;
        for (const role of ["bridge", "approval"]) {
            session.children.set(role, {command: async () => ({requests: [],
                durableObservationAvailable: role !== unavailableRole || available})});
        }
        assert.deepEqual(await session.inspect(), []);
        assert.equal(session.lastInspectionAvailable, false);
        available = true;
        assert.deepEqual(await session.inspect(), []);
        assert.equal(session.lastInspectionAvailable, true);
    }
});

test("inspection rejects malformed replies instead of treating them as transient contention", async () => {
    for (const malformedRole of ["bridge", "approval"]) {
        for (const reply of [null, {}, {requests: []}, {requests: [], durableObservationAvailable: "false"},
            {requests: null, durableObservationAvailable: false}]) {
            const session = new LifecycleSession({seed: 1, mode: "native"});
            for (const role of ["bridge", "approval"]) {
                session.children.set(role, {command: async () => role === malformedRole ? reply :
                    {requests: [], durableObservationAvailable: true}});
            }
            await assert.rejects(session.inspect(), error => error.invariant === "protocol");
        }
    }
});

test("authority observations retain module events without substituting signing checkpoints", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const observed = [];
    session.ledger = {append: event => observed.push(event)};
    const child = {role: "bridge", epoch: "bridge-1"};
    await session.nativeEvent({event: "authority.event", details: {kind: "protectedKeyRead", generation: "fixture-generation"}}, child);
    assert.equal(observed[0].type, "authority.event");
    assert.equal(observed[0].kind, "protectedKeyRead");
    assert.ok(session.coverage.has("authority:protectedKeyRead"));
    assert.equal(session.coverage.has("signer.before"), false);
    await assert.rejects(session.nativeEvent({event: "authority.event", details: {kind: "unexpected"}}, child), error => error.invariant === "protocol");
});

test("consent, signing, and release observations bind to their native process identities", async () => {
    for (const role of ["approval", "bridge"]) {
        const session = new LifecycleSession({seed: 1, mode: role === "approval" ? "native" : "popup"});
        session.ledger = {append() {}};
        const handle = {id: 1, token: "request", profileIdentifier: null};
        session.oracle.register({handle, configurationKey: "https://one.example", provider: "ethereum", name: "signPersonalMessage"});
        session.oracle.approvalIntent({handle, label: "approved"});
        const child = {role, epoch: `${role}-1`};
        await session.nativeEvent({event: "consent", details: {handle, label: "approved"}}, child);
        const signing = {event: "checkpoint", details: {name: "signer.before", handle, executionID: "execution"}};
        await assert.rejects(session.nativeEvent(signing, {role, epoch: `${role}-2`}), error => error.invariant === "consent");
        await assert.rejects(session.nativeEvent(signing, {role: role === "approval" ? "bridge" : "approval", epoch: child.epoch}),
            error => error.invariant === "consent");
        assert.equal(session.oracle.executions.size, 0);
        await session.nativeEvent(signing, child);
        assert.equal(session.oracle.executions.size, 1);
        const released = {event: "authority.event", details: {kind: "executionReleased", handle, executionID: "execution"}};
        await assert.rejects(session.nativeEvent(released, {role, epoch: `${role}-2`}), error => error.invariant === "isolation");
        assert.equal(session.oracle.executions.get("execution").ownerReleasedAt, null);
        await session.nativeEvent(released, child);
        assert.equal(session.oracle.executions.get("execution").ownerReleasedAt, session.scheduler.monotonic);
    }
});

test("launch acknowledgement does not require a fresh receipt when an existing route is reused", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const commands = [], releases = [];
    const identity = {instanceIdentifier: "fixture-runtime"};
    session.children.set("approval", {ready: {identity}, command: async (...arguments_) => { commands.push(arguments_); },
        waitEvent: async () => { throw new Error("A reused route need not publish another receipt"); }});
    const bridge = {epoch: "bridge-1", role: "bridge", gates: new Set(["launch-one"]), release: (...arguments_) => releases.push(arguments_)};
    await session.nativeEvent({event: "launch", gate: "launch-one", details: {url: "bigwallet://agent/approval?workflowVersion=5&id=1"}}, bridge);
    assert.deepEqual(commands, [["route", {url: "bigwallet://agent/approval?workflowVersion=5&id=1"}]]);
    assert.deepEqual(releases, [["launch-one", {success: true, identity}]]);
});

test("an intentional peer restart returns launch failure without killing the healthy bridge", async () => {
    for (const duringCommand of [false, true]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        const releases = [];
        session.children.set("approval", {expectedExit: !duringCommand,
            command: async () => { throw new LifecycleFailure("process-restarted", "Intentional peer restart"); }});
        const bridge = {epoch: "bridge-1", role: "bridge", gates: new Set(["launch-one"]), release: (...arguments_) => releases.push(arguments_)};
        await session.nativeEvent({event: "launch", gate: "launch-one", details: {url: "bigwallet://agent/approval"}}, bridge);
        assert.deepEqual(releases, [["launch-one", {success: false}]]);
    }
    const session = new LifecycleSession({seed: 1, mode: "native"});
    session.children.set("approval", {command: async () => { throw new LifecycleFailure("protocol", "Malformed worker reply"); }});
    await assert.rejects(session.nativeEvent({event: "launch", details: {url: "bigwallet://agent/approval"}}, {role: "bridge", epoch: "bridge-1"}),
        error => error.invariant === "protocol");
});

test("fault coverage records actual message loss rather than an unused fault rule", () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const browser = new BrowserLifecycle({scheduler: session.scheduler, trace: event => session.record(event), native: async () => ({})});
    browser.addFault({channel: "native", phase: "request", action: "drop", sourceAction: 3});
    assert.equal(session.coverage.has("action:drop"), false);
    void browser.nativeMessage({id: null}, "worker", {subject: "getLatestConfiguration", id: 1}, () => true);
    assert.equal(session.coverage.has("action:drop"), true);
    assert.equal(session.coverage.has("fault:native:request:drop"), true);
    assert.equal(typeof session.faultTargets[3], "string");
    browser.close();
});

async function faultActionSession(kind, faultTargets) {
    const session = new LifecycleSession({seed: 1, mode: "popup", faultTargets});
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, trace: event => session.record(event), native: async () => ({})});
    session.tabs = [{profile: {id: null}}];
    session.pump = () => session.scheduler.drain();
    session.inspect = async () => [];
    await session.action({kind, tab: 0, selector: 0, channel: "native", phase: "reply", delay: 500});
    return session;
}

for (const kind of ["drop", "delay", "duplicate"]) {
    test(`an unapplied recorded ${kind} cannot become a wildcard fault during recovery`, async () => {
        const session = await faultActionSession(kind, {1: "other-action-target"});
        assert.equal(session.browser.faults.length, 0);
        assert.equal(session.trace.find(event => event.type === "action-result").exercised, false);
        assert.equal(session.actionIndex, 0);
        session.scheduler.phase = "recovery";
        let delivered = 0;
        session.browser.queue("worker", "native", "reply", {subject: "pollResponse", id: 1}, () => { delivered += 1; });
        await session.scheduler.drain();
        assert.equal(delivered, 1);
        await session.scheduler.advance(1000);
        assert.equal(delivered, 1);
        assert.deepEqual(session.faultTargets, {});
        assert.equal(session.coverage.has(`action:${kind}`), false);
        session.browser.close();
    });

    test(`a recorded ${kind} applies only to its saved transport while fresh generation selects a target`, async () => {
        const fresh = await faultActionSession(kind);
        const target = fresh.browser.queue("worker", "native", "reply", {subject: "pollResponse", id: 1}, () => {});
        assert.deepEqual(fresh.faultTargets, {0: target});
        assert.equal(fresh.coverage.has(`action:${kind}`), true);
        fresh.browser.close();

        const replay = await faultActionSession(kind, {0: target});
        const delivered = [];
        replay.browser.queue("worker", "native", "reply", {subject: "pollResponse", id: 99}, () => delivered.push("unrelated"));
        await replay.scheduler.drain();
        assert.deepEqual(delivered, ["unrelated"]);
        assert.deepEqual(replay.faultTargets, {});
        assert.equal(replay.browser.faults.length, 1);
        assert.equal(replay.browser.queue("worker", "native", "reply", {subject: "pollResponse", id: 1}, () => delivered.push("target")), target);
        await replay.scheduler.drain();
        assert.equal(delivered.filter(value => value === "target").length, kind === "duplicate" ? 2 : 0);
        await replay.scheduler.advance(500);
        assert.equal(delivered.filter(value => value === "target").length, kind === "drop" ? 0 : kind === "delay" ? 1 : 2);
        assert.deepEqual(replay.faultTargets, {0: target});
        assert.equal(replay.browser.faults.length, 0);
        replay.browser.close();
    });
}

test("an empty recorded fault target is rejected before it can arm a wildcard", async () => {
    await assert.rejects(faultActionSession("drop", {0: ""}), error => error.invariant === "replay-schedule");
});

test("revocation includes automatic signer checkpoints only while their release is pending", async () => {
    const key = Buffer.alloc(32, 2), message = Buffer.from([1, 2, 3]);
    const address = Keypair.fromSeed(key).publicKey.toBase58();
    const result = base58.encode(ed25519.sign(message, key));
    const handle = {id: 1, token: "signing", profileIdentifier: "00000000-0000-0000-0000-000000000001"};
    const configurationKey = "https://one.example";
    for (const checkpoint of ["signer.before", "signer.after"]) {
        for (const released of [false, true]) {
            for (const removal of [false, true]) {
                const session = new LifecycleSession({seed: 1, mode: "native"});
                session.ledger = {append() {}};
                const child = {role: "approval", epoch: "approval-1", gates: new Set(["before", "after"]), release(gate) { this.gates.delete(gate); }};
                session.oracle.register({handle, configurationKey, provider: "solana", name: "signMessage", account: address});
                session.oracle.approvalIntent({handle, label: "approved"});
                session.oracle.acceptConsent({...consentProcess, handle, label: "approved"});
                session.nativeRequests.set(handleKey(handle), {provider: "solana", name: "signMessage",
                    expectedBody: {publicKey: address, object: {params: {message: "0x010203"}}}});
                const details = {handle, executionID: "execution", approvedAccount: address};
                const signed = {event: "checkpoint", gate: "after", details: {...details, name: "signer.after",
                    succeeded: true, response: {kind: "result", result}}};
                await session.nativeEvent({event: "checkpoint", gate: "before", details: {...details, name: "signer.before"}}, child);
                if (checkpoint === "signer.after") {
                    await session.scheduler.deliver();
                    await session.nativeEvent(signed, child);
                }
                assert.equal(session.gates.size, 0);
                if (released) { await session.scheduler.deliver(); }
                await session.nativeEvent({event: "checkpoint", details: {name: "revocation.after", ...(removal ?
                    {removals: [{kind: "accounts", accounts: [{coin: "solana", address}]}]} :
                    {profileIdentifier: handle.profileIdentifier, configurationKey, provider: "solana"})}}, child);
                const request = session.oracle.requests.get(handleKey(handle));
                assert.equal(request.definitelyRevoked, !released);
                if (checkpoint === "signer.before") {
                    if (!released) { await session.scheduler.deliver(); }
                    if (released) { await session.nativeEvent(signed, child); }
                    else { await assert.rejects(session.nativeEvent(signed, child), error => error.invariant === "revocation"); }
                } else {
                    const commit = () => session.oracle.checkpoint({...details, epoch: child.epoch});
                    if (released) { commit(); }
                    else { assert.throws(commit, error => error.invariant === "revocation"); }
                }
            }
        }
    }
});

test("readiness recovery advances to transport timers more than one second away", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    const initialTime = session.scheduler.now;
    let delivered = false;
    session.scheduler.schedule(() => { delivered = true; }, 5000, "document");
    await session.pumpUntil(() => delivered, {advance: true});
    assert.equal(session.scheduler.monotonic, 5000);
    assert.deepEqual(session.trace.filter(event => event.type === "clock").map(event => event.time - initialTime), [5000]);
});

test("a replacement worker receives elapsed uptime after a wall clock correction", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const start = session.scheduler.now;
    const readings = [];
    const child = {command: async (operation, payload) => {
        assert.equal(operation, "clock");
        readings.push(payload);
    }};
    session.children.set("bridge", child);
    await session.advance(31_000);
    await session.advance(-10_000);
    const restored = [];
    await session.syncClock({command: async (_, payload) => restored.push(payload)});
    assert.deepEqual(readings, [
        {nowMilliseconds: start + 31_000, uptimeMilliseconds: 31_000},
        {nowMilliseconds: start + 21_000, uptimeMilliseconds: 31_000},
    ]);
    assert.deepEqual(restored, [readings[1]]);
});

for (const observation of ["lease release", "durable recovery", "nonce conflict"]) {
    test(`an interrupted Ethereum callback keeps its nonce hold after ${observation}`, async () => {
        const session = new LifecycleSession({seed: 1, mode: "popup"});
        session.ledger = {append() {}};
        const oracle = session.oracle;
        const horizon = (15 * 60 + 60 + 150) * 1_000;
        const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
        function submit(id) {
            const details = signNonceClaim(oracle, id, signed, ethereumHash);
            oracle.checkpoint(details);
            return details;
        }
        const owner = submit(1);
        await session.advance(horizon);
        const conflicts = error => error.invariant === "broadcast";
        const contender = authorizeNonceClaim(oracle, 2, signed, ethereumHash);
        assert.throws(() => enterNonceClaim(oracle, contender, signed, [ethereumReservationRow(contender, signed)], owner), conflicts);
        if (observation === "lease release") {
            oracle.releaseExecution(owner);
        } else {
            oracle.processExited(owner.epoch);
            await session.advance(horizon);
            if (observation === "nonce conflict") {
                const sample = session.scheduler.monotonic;
                await session.advance(100);
                await session.nativeEvent({event: "observation",
                    details: {boundary: "ethereum.nonceIndexPublished", uptimeMilliseconds: sample}}, {role: "bridge", epoch: "bridge-2"});
            } else {
                oracle.observeDurable({handle: owner.handle, terminal: true, broadcastCheckpointed: true});
            }
        }
        await session.advance(horizon - 1 - (observation === "nonce conflict" ? 100 : 0));
        assert.throws(() => submit(3), conflicts);
        assert.equal(oracle.remainingNonceHold(signed), 1);
        assert.equal(oracle.remainingNonceHold({...signed, nonce: 10n}), 0);
        oracle.observeDurable({handle: owner.handle, terminal: true, broadcastCheckpointed: true});
        await session.advance(-60_000);
        assert.equal(oracle.remainingNonceHold(signed), 1);
        assert.throws(() => submit(4), conflicts);
        await session.advance(1);
        assert.equal(oracle.remainingNonceHold(signed), 0);
        assert.doesNotThrow(() => submit(5));
    });
}

function authorizeNonceClaim(oracle, id, transaction, transactionID, manualNonce) {
    const handle = {id, token: String(id), profileIdentifier: "profile-" + id};
    const details = {handle, executionID: "execution-" + id, claimID: "claim-" + id,
        role: "bridge", epoch: "bridge-" + id, transactionID};
    oracle.register({handle, provider: "ethereum", name: "signTransaction", account: transaction.address});
    oracle.approvalIntent({handle, label: String(id), manualNonce});
    oracle.recordPopupNonceClaim({...details, approvalLabel: String(id), manualNonce});
    if (manualNonce == null) { oracle.observePreflightNonce({...details, nonceClaim: details.claimID}, transaction); }
    oracle.acceptConsent({...details, label: String(id)});
    oracle.authorized(details);
    return details;
}

function enterNonceClaim(oracle, details, transaction, nonceReservations = [ethereumReservationRow(details, transaction)], ...otherHeld) {
    oracle.execution({...details, nonceReservations, heldOperationLocks: heldOperationLocks(details, ...otherHeld)}, transaction);
}

function signNonceClaim(oracle, id, transaction, transactionID, manualNonce) {
    const details = authorizeNonceClaim(oracle, id, transaction, transactionID, manualNonce);
    enterNonceClaim(oracle, details, transaction);
    oracle.signed(details, transaction);
    return details;
}

test("Ethereum signer entry requires the claim's exclusive live reservation for its exact nonce", async () => {
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const other = {handle: {id: 2, token: "other", profileIdentifier: "profile-2"}, claimID: "other-claim"};
    const otherRow = ethereumReservationRow(other, slot);
    async function enter(reservations) {
        const session = new LifecycleSession({seed: 1, mode: "popup"});
        session.ledger = {append() {}};
        const claim = authorizeNonceClaim(session.oracle, 1, slot, ethereumHash);
        const row = ethereumReservationRow(claim, slot);
        const nonceReservations = reservations(row);
        const details = {...claim, name: "signer.before", ethereumTransaction: {chainId: row.chainId, address: row.address, nonce: row.nonce},
            nonceReservations, heldOperationLocks: heldOperationLocks(...(nonceReservations ?? []).filter(entry => entry.ownerHeld))};
        await session.nativeEvent({event: "checkpoint", details}, claim);
    }
    for (const reservations of [
        () => null, () => [], row => [row, row], row => [{...row, ownerHeld: false}], row => [{...row, phase: "broadcasting"}],
        row => [{...row, claimID: other.claimID}],
        row => [{...row, handle: other.handle}], row => [{...row, chainId: "10"}],
        row => [{...row, address: "0x" + "00".repeat(20)}], row => [{...row, nonce: "0x" + "a".padStart(64, "0")}],
        row => [row, otherRow], row => [row, {...otherRow, phase: "retained", ownerHeld: false}],
    ]) {
        await assert.rejects(enter(reservations), error => error.invariant === "broadcast");
    }
    await enter(row => [row]);
});

test("automatic Ethereum signing requires the pending RPC reply from this approval, process, sender and chain", async () => {
    const address = ethereumTransaction.from;
    const slot = {address, chainId: 1n, nonce: 0n};
    const {oracle} = new LifecycleSession({seed: 1, mode: "native"});
    const rpc = new FakeRPC({oracle, ledger: {append() {}}});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const claim = {...consentProcess, handle, claimID: "claim", executionID: "permit"};
    oracle.register({handle, provider: "ethereum", name: "signTransaction", account: address});
    oracle.approvalIntent({handle, label: "cancelled"});
    oracle.approvalIntent({handle, label: "approve"});
    oracle.acceptConsent({...claim, label: "approve"});
    oracle.authorized(claim);
    const read = (change = {}) => rpc.respond({...claim, nonceApproval: "approve", endpoint: "https://rpc.fixture.invalid/1",
        request: {method: "eth_getTransactionCount", params: [address, "pending"]}, ...change});
    const fails = () => assert.throws(() => enterNonceClaim(oracle, claim, slot), error => error.invariant === "broadcast");
    fails();
    for (const change of [{nonceApproval: undefined}, {nonceApproval: "cancelled"}, {epoch: "approval-2"},
        {endpoint: "https://rpc.fixture.invalid/10"}, {request: {method: "eth_getTransactionCount", params: ["0x" + "0".repeat(40), "pending"]}}]) {
        await read(change);
        fails();
    }
    await assert.rejects(read({handle: {...handle, id: 2}}), error => error.invariant === "consent");
    await assert.rejects(read({request: {method: "eth_getTransactionCount", params: [address, "latest"]}}), error => error.invariant === "rpc");
    assert.equal((await read()).result, "0x0");
    assert.throws(() => enterNonceClaim(oracle, claim, {...slot, nonce: 9n}), error => error.invariant === "broadcast");
    rpc.nonces.accept(1, {address, nonce: 0n});
    assert.equal((await read()).result, "0x1");
    fails();
    enterNonceClaim(oracle, claim, {...slot, nonce: 1n});
});

test("popup Ethereum preflight belongs to the exact claim and request handle", async () => {
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 0n};
    const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
    const rpc = new FakeRPC({oracle, ledger: {append() {}}});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const claim = {handle, claimID: "current", executionID: "permit", role: "bridge", epoch: "bridge-1"};
    oracle.register({handle, provider: "ethereum", name: "signTransaction", account: slot.address});
    oracle.approvalIntent({handle, label: "click"});
    oracle.recordPopupNonceClaim({...claim, approvalLabel: "click"});
    const read = change => rpc.respond({...claim, nonceClaim: claim.claimID, endpoint: "https://rpc.fixture.invalid/1",
        request: {method: "eth_getTransactionCount", params: [slot.address, "pending"]}, ...change});
    await read({nonceClaim: "previous"});
    await read({handle: {...handle, token: "other"}});
    oracle.acceptConsent({...claim, label: "click"});
    oracle.authorized(claim);
    assert.throws(() => enterNonceClaim(oracle, claim, slot), error => error.invariant === "broadcast");
    await read({});
    enterNonceClaim(oracle, claim, slot);
});

test("popup Ethereum consent, authorization, and signing follow the claim published for the clicked review", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    session.ledger = {append() {}};
    const {oracle} = session;
    const handle = {id: 1, token: "transfer", profileIdentifier: null};
    const child = {role: "bridge", epoch: "bridge-1"};
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    oracle.register({handle, provider: "ethereum", name: "signTransaction", account: slot.address});
    session.nativeRequests.set(handleKey(handle), {});
    const clicks = ["first", "second"].map(label => ({
        label, handle, claimID: "claim-" + label, executionID: "permit-" + label,
    }));
    for (const {label} of clicks) {
        const reviewToken = "review-" + label;
        await session.nativeEvent({event: "observation", details: {handle, reviewToken, transactionID: label, boundary: "ethereum.popupReview"}}, child);
        oracle.approvalIntent({handle, label, manualNonce: "9", popupReviewToken: reviewToken});
    }
    const publish = click => session.nativeEvent({event: "observation", details: {handle, approvalLabel: click.label,
        claimID: click.claimID, boundary: "ethereum.popupNonceClaim", manualNonce: "0x9", draftClaimID: click.claimID}}, child);
    const consent = (click, process = child) => session.nativeEvent({event: "consent", details: click}, process);
    const authorize = click => session.nativeEvent({event: "checkpoint", details: {...click, name: "authorize.after"}}, child);
    const [first, second] = clicks;
    const blocked = error => error.invariant === "consent";
    await assert.rejects(consent(first), blocked);
    await publish(first);
    await assert.rejects(publish({...second, claimID: first.claimID}), blocked);
    await assert.rejects(consent({...first, label: second.label}), blocked);
    await assert.rejects(consent({...first, label: "unknown"}), blocked);
    await assert.rejects(consent({...first, handle: {...handle, token: "other"}}), blocked);
    await assert.rejects(consent(first, {...child, role: "approval"}), blocked);
    await assert.rejects(consent(first, {...child, epoch: "bridge-2"}), blocked);
    await consent(first);
    await authorize(first);
    await publish(second);
    await assert.rejects(authorize(first), blocked);
    assert.throws(() => enterNonceClaim(oracle, {...first, ...child}, slot), blocked);
    await consent(second);
    await assert.rejects(authorize({...first, claimID: second.claimID}), blocked);
    await assert.rejects(authorize({...second, executionID: first.executionID}), blocked);
    await authorize(second);
    enterNonceClaim(oracle, {...second, ...child}, slot);
    assert.equal(oracle.executions.get(second.executionID).approval, second.label);
    assert.equal(oracle.approvals.get(first.label).consumed, false);
});

test("two live Ethereum signers cannot share a nonce before either reaches its broadcast checkpoint", () => {
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    for (const manualNonce of [undefined, "9"]) {
        for (const release of ["lease", "exit", "late lease observation"]) {
            const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
            const owner = authorizeNonceClaim(oracle, 1, slot, ethereumHash);
            enterNonceClaim(oracle, owner, slot);
            const contender = authorizeNonceClaim(oracle, 2, slot, ethereumHash, manualNonce);
            assert.throws(() => enterNonceClaim(oracle, contender, slot, [ethereumReservationRow(contender, slot)], owner),
                error => error.invariant === "broadcast");
            if (release === "exit") { oracle.processExited(owner.epoch); }
            if (release === "lease") { oracle.releaseExecution(owner); }
            const next = authorizeNonceClaim(oracle, 3, slot, ethereumHash, manualNonce);
            enterNonceClaim(oracle, next, slot);
            if (release === "late lease observation") { oracle.releaseExecution(owner); }
            oracle.signed(next, slot);
        }
    }
});

test("a new claim on the same handle can sign before the prior release event arrives", () => {
    const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const owner = signNonceClaim(oracle, 1, slot, ethereumHash);
    const retry = {...owner, claimID: "new-claim", executionID: "new-permit", epoch: "bridge-2"};
    oracle.approvalIntent({handle: retry.handle, label: "fresh review"});
    oracle.recordPopupNonceClaim({...retry, approvalLabel: "fresh review"});
    oracle.observePreflightNonce({...retry, nonceClaim: retry.claimID}, slot);
    oracle.acceptConsent({...retry, label: "fresh review"});
    oracle.authorized(retry);
    enterNonceClaim(oracle, retry, slot);
    oracle.releaseExecution(owner);
    oracle.signed(retry, slot);
    oracle.observeNonceCheckpoint(ethereumBroadcastRow(retry, slot));
    oracle.dispatch(retry, slot);
});

test("verified Ethereum signing bytes must match the reserved chain, sender, and nonce", () => {
    const slot = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    for (const change of [{chainId: 10n}, {address: "0x" + "00".repeat(20)}, {nonce: 10n}]) {
        const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
        const claim = authorizeNonceClaim(oracle, 1, slot, ethereumHash);
        enterNonceClaim(oracle, claim, slot);
        assert.throws(() => oracle.signed(claim, {...slot, ...change}), error => error.invariant === "broadcast");
    }
});

test("Ethereum dispatch requires a verified broadcasting row for the signed bytes", () => {
    const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const claim = signNonceClaim(oracle, 1, signed, ethereumHash);
    const row = ethereumBroadcastRow(claim, signed);
    const broadcastFailure = error => error.invariant === "broadcast";
    oracle.checkpoint(claim);
    assert.throws(() => oracle.dispatch(claim, signed), broadcastFailure);
    oracle.observeNonceCheckpoint(row);
    assert.throws(() => oracle.dispatch({...claim, transactionID: "0x" + "cd".repeat(32)}, signed), broadcastFailure);
    oracle.dispatch(claim, signed);
});

test("a verified journal recovers the signed nonce when the process exits before reporting its checkpoint", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    session.ledger = {append() {}};
    const oracle = session.oracle;
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const horizon = (15 * 60 + 60 + 150) * 1_000;
    const sign = (id, transaction = signed, transactionID = ethereumHash) => signNonceClaim(oracle, id, transaction, transactionID);
    const owner = sign(1);
    await session.advance(2007);
    oracle.processExited(owner.epoch);
    oracle.observeDurable({handle: owner.handle, terminal: false, broadcastCheckpointed: true});
    assert.equal(oracle.ethereumNonceCheckpoints.size, 0, "A prepared profile alone does not prove the nonce checkpoint");
    const row = {boundary: "ethereum.nonceCheckpoint", handle: owner.handle, claimID: owner.claimID,
        transactionID: ethereumHash, chainId: "1", address: signed.address.toLowerCase(), nonce: "0x" + "9".padStart(64, "0"),
        phase: "broadcasting", protectedAtMilliseconds: 2.007 * 1_000};
    const observe = changes => session.nativeEvent({event: "observation", details: {...row, ...changes}}, {role: "bridge", epoch: "restarted"});
    for (const mismatch of [{claimID: "wrong"}, {transactionID: "0x" + "cd".repeat(32)}, {chainId: "10"},
        {address: "0x" + "00".repeat(20)}, {nonce: "0x" + "a".padStart(64, "0")}]) {
        await assert.rejects(observe(mismatch), error => error.invariant === "broadcast");
    }
    await observe({});
    await observe({});
    assert.equal(oracle.ethereumNonceCheckpoints.size, 1);
    assert.equal(oracle.coverage.has("broadcast.prepared"), false, "A recovered checkpoint is not a witnessed callback");
    oracle.revoke({profileIdentifier: owner.handle.profileIdentifier, provider: "ethereum"});
    assert.doesNotThrow(() => oracle.checkpoint(owner), "A later revocation cannot invalidate an already durable checkpoint");
    const contender = authorizeNonceClaim(oracle, 2, signed, ethereumHash);
    const conflicts = error => error.invariant === "broadcast";
    await session.advance(horizon);
    assert.throws(() => enterNonceClaim(oracle, contender, signed), conflicts);
    const sample = session.scheduler.monotonic;
    await session.advance(10);
    await assert.rejects(observe({phase: "retained", protectedAtMilliseconds: 2007, maintenanceUptimeMilliseconds: sample}), conflicts);
    const retained = {phase: "retained", protectedAtMilliseconds: sample};
    await observe({...retained, maintenanceUptimeMilliseconds: sample});
    await observe(retained);
    assert.throws(() => oracle.dispatch(owner, signed), conflicts);
    await session.advance(horizon - 11);
    await observe(retained);
    await observe({});
    assert.throws(() => enterNonceClaim(oracle, contender, signed), conflicts);
    await session.advance(1);
    const next = sign(5);
    oracle.checkpoint(next);
    await observe(retained);
    assert.equal(oracle.ethereumNonceCheckpoints.get("1|" + row.address + "|9").at(-1).identity, next.executionID);
    const revokedSlot = {...signed, nonce: 11n};
    const revoked = sign(3, revokedSlot);
    oracle.revoke({profileIdentifier: revoked.handle.profileIdentifier, provider: "ethereum"});
    await assert.rejects(observe(ethereumBroadcastRow(revoked, revokedSlot)), error => error.invariant === "revocation");
    assert.throws(() => oracle.checkpoint(revoked), error => error.invariant === "revocation");
});

test("rejecting a signed transfer before the nonce checkpoint finalizes only that request", () => {
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const broadcastFailure = error => error.invariant === "broadcast";
    for (const observedProfile of [false, true]) {
        const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
        const owner = signNonceClaim(oracle, 1, signed, ethereumHash);
        const {handle} = owner;
        const request = oracle.requests.get(handleKey(handle));
        const row = ethereumBroadcastRow(owner, signed);
        if (observedProfile) {
            oracle.observeDurable({handle, terminal: false, broadcastCheckpointed: true});
            oracle.revoke({profileIdentifier: handle.profileIdentifier, provider: "ethereum"});
        }
        for (const phase of ["rejected", "rejected", "broadcasting", "retained"]) {
            oracle.observeNonceCheckpoint({...row, phase});
        }
        assert.equal(oracle.executions.get(owner.executionID).journalPhase, "rejected");
        assert.equal(oracle.executions.get(owner.executionID).checkpoint, false);
        assert.equal(request.broadcastExecution, undefined);
        assert.ok(!request.broadcastCommitted);
        assert.equal(oracle.ethereumNonceCheckpoints.size, 0);
        assert.throws(() => oracle.dispatch(owner, signed), broadcastFailure);
        const retry = {...owner, executionID: "new-execution", claimID: "new-claim"};
        oracle.approvalIntent({handle, label: "second review"});
        oracle.recordPopupNonceClaim({...retry, approvalLabel: "second review"});
        oracle.acceptConsent({...retry, label: "second review"});
        oracle.authorized(retry);
        assert.throws(() => enterNonceClaim(oracle, retry, signed), broadcastFailure);
        const settlement = {handle, operation: "page", document: "tab", currentDocument: "tab"};
        assert.throws(() => oracle.settle({...settlement, result: ethereumHash}),
            error => error.invariant === (observedProfile ? "revocation" : "broadcast"));
        assert.throws(() => oracle.observeDurable({handle, terminal: true, terminalResponse: {kind: "result", result: ethereumHash}}),
            broadcastFailure);
        oracle.settle({...settlement, error: {code: -32603, message: "Failed to send"}});
        const next = signNonceClaim(oracle, 2, signed, ethereumHash);
        oracle.observeNonceCheckpoint(ethereumBroadcastRow(next, signed));
        oracle.dispatch(next, signed);
    }
});

test("a historical rejection cannot contradict a previously observed successful transfer", () => {
    const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const owner = signNonceClaim(oracle, 1, signed, ethereumHash);
    oracle.observeDurable({handle: owner.handle, terminal: true, terminalResponse: {kind: "result", result: ethereumHash}});
    assert.throws(() => oracle.observeNonceCheckpoint({...ethereumBroadcastRow(owner, signed), phase: "rejected"}),
        error => error.invariant === "broadcast");
});

test("rejecting a manual Ethereum replacement preserves the prior transfer's hold", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const {oracle, scheduler} = session;
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const row = {address: signed.address.toLowerCase(), chainId: "1", nonce: "0x" + "9".padStart(64, "0")};
    const original = signNonceClaim(oracle, 1, signed, ethereumHash);
    oracle.observeNonceCheckpoint(ethereumBroadcastRow(original, signed));
    oracle.checkpoint(original);
    oracle.dispatch(original, signed);
    oracle.accepted(original);
    oracle.processExited(original.epoch);
    await session.advance(2007);
    oracle.observeNonceCheckpoint({...original, ...row, phase: "retained", protectedAtMilliseconds: 2007, maintenanceUptimeMilliseconds: 2007});

    const replacement = signNonceClaim(oracle, 2, signed, "0x" + "cd".repeat(32), "9");
    oracle.observeNonceCheckpoint(ethereumBroadcastRow(replacement, signed, scheduler.monotonic));
    oracle.checkpoint(replacement);
    oracle.dispatch(replacement, signed);
    oracle.observeNonceCheckpoint({...replacement, ...row, phase: "rejected", protectedAtMilliseconds: scheduler.monotonic});
    oracle.releaseExecution(replacement);
    oracle.observeNonceCheckpoint({...original, ...row, phase: "accepted", protectedAtMilliseconds: 0});
    const contender = authorizeNonceClaim(oracle, 3, signed, "0x" + "ef".repeat(32));
    await session.advance((15 * 60 + 60 + 150) * 1_000 - 1);
    assert.throws(() => enterNonceClaim(oracle, contender, signed), error => error.invariant === "broadcast");
    await session.advance(1);
    const automatic = signNonceClaim(oracle, 4, signed, "0x" + "ef".repeat(32));
    oracle.checkpoint(automatic);
    oracle.observeNonceCheckpoint(ethereumBroadcastRow(automatic, signed, scheduler.monotonic));
    assert.doesNotThrow(() => oracle.dispatch(automatic, signed));
});

test("definitive Ethereum journal outcomes agree with the RPC receipt for the same execution", () => {
    const {oracle} = new LifecycleSession({seed: 1, mode: "popup"});
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    function submit(id, manualNonce, previousRows = []) {
        const claim = authorizeNonceClaim(oracle, id, signed, ethereumHash, manualNonce);
        enterNonceClaim(oracle, claim, signed, [ethereumReservationRow(claim, signed), ...previousRows]);
        oracle.signed(claim, signed);
        oracle.observeNonceCheckpoint(ethereumBroadcastRow(claim, signed));
        oracle.checkpoint(claim);
        oracle.dispatch(claim, signed);
        return claim;
    }
    const observe = (claim, phase) => oracle.observeNonceCheckpoint({...claim, address: signed.address.toLowerCase(),
        chainId: "1", nonce: "0x" + "9".padStart(64, "0"), phase, protectedAtMilliseconds: 0});
    const broadcastFailure = error => error.invariant === "broadcast";

    const first = submit(1);
    assert.throws(() => observe(first, "accepted"), broadcastFailure);
    assert.throws(() => oracle.accepted({...first, transactionID: "0x" + "ef".repeat(32)}), broadcastFailure);
    oracle.accepted(first);
    observe(first, "retained");
    assert.throws(() => observe(first, "rejected"), broadcastFailure);
    observe(first, "accepted");
    const second = submit(2, "9", [{...ethereumReservationRow(first, signed, false), phase: "accepted"}]);
    oracle.releaseExecution(first);
    assert.throws(() => observe(second, "accepted"), broadcastFailure);
    observe(second, "rejected");
    observe(second, "rejected");
    observe(second, "broadcasting");
    observe(second, "retained");
    assert.equal(oracle.executions.get(second.executionID).journalPhase, "rejected");
    assert.equal(oracle.requests.get(handleKey(second.handle)).broadcastExecution, second.executionID);
    assert.equal(oracle.requests.get(handleKey(second.handle)).broadcastCommitted, true);
    assert.throws(() => oracle.accepted(second), broadcastFailure);
});

test("a historical acceptance discovered after restart keeps its original retention deadline", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const {oracle} = session;
    const signed = {address: ethereumTransaction.from, chainId: 1n, nonce: 9n};
    const owner = signNonceClaim(oracle, 1, signed, ethereumHash);
    oracle.observeNonceCheckpoint(ethereumBroadcastRow(owner, signed));
    oracle.checkpoint(owner);
    oracle.dispatch(owner, signed);
    oracle.accepted(owner);
    await session.advance(10_000);
    oracle.processExited(owner.epoch);
    await session.advance((15 * 60 + 60 + 150) * 1_000);
    const history = {...owner, address: signed.address.toLowerCase(), chainId: "1", nonce: "0x" + "9".padStart(64, "0"),
        phase: "accepted", protectedAtMilliseconds: 0};
    oracle.observeNonceCheckpoint(history);
    oracle.observeNonceCheckpoint(history);
    const next = signNonceClaim(oracle, 2, signed, "0x" + "cd".repeat(32));
    assert.doesNotThrow(() => oracle.checkpoint(next));
});

test("browser-only readiness advances through unheld timers without consuming a held timer", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
    const initialTime = session.scheduler.now;
    const delivered = [];
    const held = session.scheduler.schedule(() => delivered.push("held"), 1000, "document");
    session.scheduler.hold(held);
    session.scheduler.schedule(() => delivered.push("first"), 3000, "document");
    session.scheduler.schedule(() => delivered.push("second"), 5000, "document");
    await session.pumpUntil(() => delivered.includes("second"), {advance: true});
    assert.deepEqual(delivered, ["first", "second"]);
    assert.deepEqual(session.trace.filter(event => event.type === "clock").map(event => event.time - initialTime), [3000, 5000]);
    assert.equal(session.scheduler.pending().find(task => task.id === held)?.held, true);
    session.scheduler.release(held);
    await session.pumpUntil(() => delivered.includes("held"), {advance: true});
    assert.deepEqual(delivered, ["first", "second", "held"]);
    assert.equal(session.scheduler.monotonic, 5000);
});

test("browser-only readiness preserves the exact replayed clock and delivery schedule", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
    const initialTime = session.scheduler.now;
    let delivered = false;
    const id = session.scheduler.schedule(() => { delivered = true; }, 5000, "document");
    session.scheduler.replay = [
        {phase: "setup", type: "clock", time: initialTime + 1000},
        {phase: "setup", type: "clock", time: initialTime + 5000},
        {phase: "setup", type: "schedule", key: session.scheduler.tasks.get(id).key},
    ];
    await session.pumpUntil(() => delivered, {advance: true});
    assert.equal(session.scheduler.replayIndex, 3);
    assert.deepEqual(session.trace.filter(event => event.type === "clock").map(event => event.time - initialTime), [1000, 5000]);
    assert.equal(session.scheduler.monotonic, 5000);
});

test("saved scheduling decisions form an exact ordered schedule", () => {
    const decisions = [
        {phase: 0, type: "delivery", ordinal: 0, choice: "saved-delivery"},
        {phase: 1, type: "release-gate", ordinal: 0, choice: null},
    ];
    const session = new LifecycleSession({seed: 1, mode: "native", decisions});
    session.scheduler.phase = 0;
    assert.equal(session.decision("delivery", "proposed-delivery"), "saved-delivery");
    session.scheduler.phase = 1;
    assert.equal(session.decision("release-gate", "proposed-gate"), null);
    assert.throws(() => session.decision("release-gate", "new-gate"), error => error.invariant === "replay-schedule");
    session.scheduler.phase = 2;
    assert.throws(() => session.decision("delivery", "new-delivery"), error => error.invariant === "replay-schedule");
    assert.deepEqual(session.decisions, decisions);
});

test("recorded scheduling decisions cannot be skipped or reordered", () => {
    for (const change of [{phase: 1}, {type: "release-gate"}, {ordinal: 1}]) {
        const session = new LifecycleSession({seed: 1, mode: "native", decisions: [
            {phase: 0, type: "delivery", ordinal: 0, choice: "first", ...change},
            {phase: 0, type: "delivery", ordinal: 0, choice: "later"},
        ]});
        session.scheduler.phase = 0;
        assert.throws(() => session.decision("delivery", "proposed"), error => error.invariant === "replay-schedule");
        assert.equal(session.decisions.length, 0);
    }
});

function recoverySession(requests, available = true) {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    session.browser = {faults: [], operations: new Map(), snapshot: () => [], wake() {},
        popupQueueRefreshAvailable: () => false, popupQueueIdleAndEmpty: () => false, popupPrimaryAction: () => null};
    session.pump = async () => {};
    session.inspect = async () => { session.lastInspectionAvailable = available; return requests; };
    session.decide = async () => false;
    session.advance = async () => {};
    return session;
}

test("an abandoned browser operation cannot hide a native execution that remains active", async () => {
    for (const request of [{phase: "approving"}, {phase: "queued", presentation: "waiting"}]) {
        const session = recoverySession([request]);
        session.browser.operations.set("abandoned", {status: "abandoned"});
        await assert.rejects(session.quiesce(), error => error.invariant === "progress");
    }
    await recoverySession([{phase: "queued", presentation: "review"}]).quiesce();
    await assert.rejects(recoverySession([{phase: "responded"}], false).quiesce(), error => error.invariant === "progress");
});

test("recovery drains surviving content retries after replacing the page provider", async () => {
    const session = recoverySession([]);
    const requests = new Map([["old:ethereum:1", {phase: "enqueuing"}]]);
    session.tabs = [{alive: true, document: {contentContext: {bigWalletRequests: requests}}}];
    session.browser.operations.set("replaced", {status: "rejected"});
    session.refreshTab = async () => assert.equal(requests.size, 0);
    let turns = 0;
    session.advance = async () => { turns++; requests.clear(); };
    await session.quiesce({rejectReviews: true});
    assert.equal(turns, 1);
});

test("gate setup only repeats a definite busy refusal before any admission", async () => {
    const action = {provider: "ethereum", checkpoint: "broadcast.prepared", tab: 1};
    const busy = {status: "rejected", error: {code: -32005, data: {reason: "busy", dispatched: false}}};
    const admitted = {status: "pending", handle: {id: 1, token: "accepted"}};
    for (const first of [busy, {...busy, handle: admitted.handle},
        {...busy, error: {code: -32005, data: {reason: "busy"}}}, {status: "rejected", error: {code: 4100}}]) {
        const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
        const attempts = [];
        session.request = request => {
            attempts.push(request.method);
            return attempts.length === 1 ? first : admitted;
        };
        if (first === busy) {
            assert.equal(await session.requestForCheckpoint(action), admitted);
            assert.deepEqual(attempts, ["broadcast", "broadcast"]);
            assert.equal(session.scheduler.monotonic, 500);
        } else {
            await assert.rejects(session.requestForCheckpoint(action), error => error.invariant === "coverage");
            assert.deepEqual(attempts, ["broadcast"]);
        }
    }
});

test("gate preparation can drain reviews while ordinary recovery leaves them available", async () => {
    for (const mode of ["native", "popup"]) {
        for (const rejectReviews of [false, true]) {
            const request = {phase: "queued", presentation: "review", handle: {id: 1, token: "pending", profileIdentifier: null}};
            const session = recoverySession([request]);
            session.mode = mode;
            Object.assign(session.browser, {
                closePopup() {}, async openPopup() {},
                popupRequest: () => ({id: 1, requestToken: "pending"}),
                popupReviewing: () => true,
                popupState: () => ({review: {reviewToken: "review"}}),
            });
            const decisions = [];
            session.decide = async (_, decision, current) => {
                decisions.push(decision);
                current.phase = "responded";
            };
            await session.quiesce({rejectReviews});
            assert.deepEqual(decisions, rejectReviews ? ["reject"] : []);
            assert.equal(request.phase, rejectReviews ? "responded" : "queued");
        }
    }
});

function queueItem({handle, configurationKey}) {
    return {id: handle.id, requestToken: handle.token, configurationKey};
}

async function terminalPopupRecoverySession({queuedSuccessor = false, released = false} = {}) {
    const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
    const profileIdentifier = "00000000-0000-0000-0000-000000000001";
    const terminal = {phase: "queued", provider: "solana", name: "signMessage", configurationKey: "https://one.example",
        handle: {id: 4, token: "00000000-0000-0000-0000-000000000004", profileIdentifier}};
    const next = {phase: "queued", provider: "ethereum", name: "requestAccounts", configurationKey: terminal.configurationKey,
        handle: {id: terminal.handle.id, token: "00000000-0000-0000-0000-000000000001", profileIdentifier}};
    const other = {...next, handle: {...next.handle, profileIdentifier: "00000000-0000-0000-0000-000000000002"}};
    let pending = terminal, reviewedPopup;
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, mode: "popup", native: async (message, profile) => {
        const current = profile === profileIdentifier ? pending : queuedSuccessor ? other : null;
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        if (message.subject === "getPendingRequests") {
            return popupQueueSnapshot(current ? [queueItem(current)] : []);
        }
        if (message.subject === "getApprovalState") {
            return {status: "ok", approval: {id: current.handle.id, state: "review", actions: ["approve", "reject"], review: {
                kind: current === terminal ? "signMessage" : "accountSelection", title: "Review",
                reviewToken: "00000000-0000-0000-0000-000000000101",
                ...(current === terminal ? {meta: "0x010203", messagePage: 0, messagePageCount: 1,
                    account: {name: "Account", croppedAddress: "1234"}} :
                    {allowsEmptySelection: false, canSelectNetwork: false, accounts: [],
                        accountPage: 0, accountPageCount: 1, networkPage: 0, networkPageCount: 1,
                        networkCatalogRevision: "00000000-0000-0000-0000-000000000201", selectedAccounts: []}),
            }}};
        }
        throw new Error(`Unexpected popup command ${message.subject}`);
    }});
    if (released) {
        session.children.set("bridge", {command: async (command, payload) => {
            if (command === "native") {
                assert.equal(payload.message.subject, "releaseResponse");
                return {id: payload.message.id, acknowledged: true};
            }
        }});
    }
    session.inspect = async () => {
        if (!reviewedPopup) {
            await session.pumpUntil(() => session.browser.popupRequest(profileIdentifier)?.requestToken === terminal.handle.token &&
                session.browser.popupState(profileIdentifier)?.state === "review");
            reviewedPopup = session.browser.profile(profileIdentifier).popup;
            terminal.phase = "responded";
            if (queuedSuccessor) { pending = next; }
            if (released) {
                await session.sendNative({subject: "releaseResponse", id: terminal.handle.id, requestToken: terminal.handle.token,
                    __bwContext: {source: "site"}}, profileIdentifier);
            }
        }
        session.lastInspectionAvailable = true;
        if (released) { return [next, other]; }
        return queuedSuccessor ? [terminal, next, other] : [terminal];
    };
    const tab = session.browser.openTab({profileIdentifier, url: "https://one.example/page"});
    if (queuedSuccessor) { session.browser.openTab({profileIdentifier: other.handle.profileIdentifier, url: "https://one.example/other"}); }
    await session.pumpUntil(() => session.browser.configurationReady(tab.id, disconnected));
    return {session, terminal, next, other, profileIdentifier, reviewedPopup: () => reviewedPopup, queueNext: () => { pending = next; }};
}

test("drained popup recovery closes a terminal review before the next approval", async () => {
    const {session, next, profileIdentifier, reviewedPopup, queueNext} = await terminalPopupRecoverySession();
    try {
        await session.quiesce({rejectReviews: true});
        assert.equal(reviewedPopup().alive, false);
        assert.equal(session.browser.profile(profileIdentifier).popup, null);
        assert.equal(session.scheduler.pending({owner: reviewedPopup().owner}).length, 0);
        queueNext();
        const reopened = await session.browser.openPopup(profileIdentifier);
        await session.pumpUntil(() => session.browser.popupRequest(profileIdentifier)?.requestToken === next.handle.token &&
            session.browser.popupState(profileIdentifier)?.state === "review");
        assert.notEqual(reopened, reviewedPopup());
        assert.equal(session.browser.popupRequest(profileIdentifier).id, next.handle.id);
    } finally { session.browser.close(); }
});

for (const released of [false, true]) {
    test(`popup recovery preserves the queued successor of a ${released ? "released" : "completed"} head with the same id`, async () => {
        const {session, terminal, next, other, profileIdentifier, reviewedPopup} = await terminalPopupRecoverySession({queuedSuccessor: true, released});
        try {
            assert.equal(terminal.handle.id, next.handle.id);
            assert.notEqual(terminal.handle.token, next.handle.token);
            await session.quiesce();
            assert.equal(terminal.phase, "responded");
            assert.equal(reviewedPopup().alive, false);
            assert.equal(session.browser.popupRequest(profileIdentifier).requestToken, next.handle.token);
            assert.equal(session.browser.profile(profileIdentifier).popup.alive, true);
            assert.equal(session.browser.profile(profileIdentifier).popupSerial, 2);
            assert.equal(session.browser.profile(other.handle.profileIdentifier).popupSerial, 1);
            assert.equal(session.browser.profile(other.handle.profileIdentifier).popup.alive, true);
            assert.equal(other.phase, "queued");
            assert.equal(next.phase, "queued");
            assert.equal(session.background.size, 0);
            assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
        } finally { session.browser.close(); }
    });
}

test("popup recovery refreshes a failed queue through Check Status before rejecting its surviving request", async () => {
    for (const failure of ["queue", "completion"]) {
        const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
        const profileIdentifier = "00000000-0000-0000-0000-000000000001";
        const request = {phase: "queued", provider: "ethereum", name: "signPersonalMessage", configurationKey: "https://one.example",
            handle: {id: 1, token: "00000000-0000-0000-0000-000000000001", profileIdentifier}};
        const completed = {id: 11, requestToken: "00000000-0000-0000-0000-000000000011", configurationKey: request.configurationKey};
        let failed = false, hasCompleted = failure === "completion", refreshes = 0;
        const messages = [];
        session.browser = new BrowserLifecycle({scheduler: session.scheduler, mode: "popup", native: async (message, profile) => {
            messages.push(message);
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            if (message.subject === "getPendingRequests") {
                if (profile !== profileIdentifier) { return popupQueueSnapshot(); }
                if (failure === "queue" && !failed) { failed = true; return {unavailable: true}; }
                return popupQueueSnapshot(request.phase === "queued" ? [queueItem(request)] : [], hasCompleted ? [completed] : []);
            }
            if (message.subject === "confirmResponse") {
                assert.equal(message.requestToken, completed.requestToken);
                if (!failed) { failed = true; return {id: message.id, unavailable: true}; }
                return {id: message.id, ready: true};
            }
            if (message.subject === "acknowledgeResponse") {
                assert.equal(message.requestToken, completed.requestToken);
                hasCompleted = false;
                return {id: message.id, acknowledged: true};
            }
            if (message.subject === "getApprovalState") {
                return {status: "ok", approval: {id: request.handle.id, state: "review", actions: ["approve", "reject"],
                    review: {kind: "signMessage", title: "Sign Message", meta: "0x010203", messagePage: 0, messagePageCount: 1, account: {name: "Account", croppedAddress: "1234"},
                        reviewToken: "00000000-0000-0000-0000-000000000101"}}};
            }
            assert.equal(message.subject, "rejectRequest");
            assert.equal(message.id, request.handle.id);
            assert.equal(message.requestToken, request.handle.token);
            request.phase = "responded";
            return {status: "ok", approval: {id: request.handle.id, state: "missing", actions: []}};
        }});
        const click = session.browser.clickPopup.bind(session.browser);
        session.browser.clickPopup = (profile, button) => {
            if (button === "idle-check-status") {
                assert.equal(profile, profileIdentifier);
                assert.equal(session.browser.popupRequest(profile), null);
                assert.equal(session.browser.popupQueueRefreshAvailable(profile), true);
                refreshes += 1;
            }
            return click(profile, button);
        };
        session.inspect = async () => { session.lastInspectionAvailable = true; return [request]; };
        try {
            const tab = session.browser.openTab({profileIdentifier, url: "https://one.example/page"});
            const otherTab = session.browser.openTab({profileIdentifier: "00000000-0000-0000-0000-000000000002", url: "https://other.example/page"});
            await session.pumpUntil(() => session.browser.configurationReady(tab.id, disconnected) &&
                session.browser.configurationReady(otherTab.id, disconnected));
            await session.quiesce({rejectReviews: true});
            assert.equal(failed, true, failure);
            assert.equal(refreshes, 1, failure);
            assert.equal(request.phase, "responded", failure);
            assert.equal(session.browser.profile(profileIdentifier).popupSerial, 1, "Recovery must use the visible control without replacing the popup");
            assert.deepEqual(messages.filter(message => message.requestToken === completed.requestToken).map(message => message.subject),
                failure === "completion" ? ["confirmResponse", "confirmResponse", "acknowledgeResponse"] : []);
            assert.equal(messages.filter(message => message.subject === "rejectRequest").length, 1);
            assert.equal(messages.some(message => ["approveRequest", "retryTransaction"].includes(message.subject)), false);
            assert.equal(session.oracle.approvals.size, 0);
            assert.equal(session.background.size, 0);
            assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
            session.check();
        } finally { session.browser.close(); }
    }
});

for (const failure of ["busy", "timeout"]) {
    test(`popup recovery refreshes after an initial review read ends in ${failure}`, async () => {
        for (const rejectReviews of [false, true]) {
            const session = new LifecycleSession({seed: 28, mode: "popup", timeout: 1000});
            const profileIdentifier = "00000000-0000-0000-0000-000000000001";
            const request = {phase: "queued", provider: "ethereum", name: "signPersonalMessage", configurationKey: "https://one.example",
                handle: {id: 3, token: "00000000-0000-0000-0000-000000000003", profileIdentifier}};
            let reads = 0, refreshes = 0;
            const commands = [];
            session.browser = new BrowserLifecycle({scheduler: session.scheduler, mode: "popup", native: async (message, profile) => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
                if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
                if (message.subject === "getPendingRequests") {
                    return popupQueueSnapshot(profile === profileIdentifier && request.phase === "queued" ? [queueItem(request)] : []);
                }
                commands.push(message.subject);
                assert.equal(message.id, request.handle.id);
                assert.equal(message.requestToken, request.handle.token);
                assert.equal(profile, profileIdentifier);
                if (message.subject === "getApprovalState" || message.subject === "retryApproval") {
                    if (++reads === 1) {
                        if (failure === "timeout") { return new Promise(() => {}); }
                        return {id: message.id, workflowVersion: 5, nativeAdmissionRejected: true,
                            reason: "busy", code: -32005, dispatched: false, retryAfterMilliseconds: 500};
                    }
                    return {status: "ok", approval: {id: request.handle.id, state: "review", actions: ["approve", "reject"],
                        review: {kind: "signMessage", title: "Sign Message", meta: "0x010203", messagePage: 0, messagePageCount: 1, account: {name: "Account", croppedAddress: "1234"},
                            reviewToken: "00000000-0000-0000-0000-000000000101"}}};
                }
                assert.equal(message.subject, "rejectRequest");
                request.phase = "responded";
                return {status: "ok", approval: {id: request.handle.id, state: "missing", actions: []}};
            }});
            const click = session.browser.clickPopup.bind(session.browser);
            session.browser.clickPopup = (profile, button) => {
                if (button === "button-approve") {
                    assert.equal(profile, profileIdentifier);
                    assert.equal(session.browser.popupState(profile), null, "The first rejected read has no native review state");
                    assert.equal(session.browser.popupPrimaryAction(profile), failure === "busy" ? "observe" : "retryApproval");
                    assert.equal(session.browser.profile(profile).popup.harness.get(button).disabled, false);
                    refreshes += 1;
                }
                return click(profile, button);
            };
            session.inspect = async () => { session.lastInspectionAvailable = true; return [request]; };
            try {
                const tab = session.browser.openTab({profileIdentifier, url: "https://one.example/page"});
                const other = session.browser.openTab({profileIdentifier: "00000000-0000-0000-0000-000000000002", url: "https://other.example/page"});
                await session.pumpUntil(() => session.browser.configurationReady(tab.id, disconnected) &&
                    session.browser.configurationReady(other.id, disconnected));
                await session.quiesce({rejectReviews});
                assert.equal(refreshes, 1);
                assert.deepEqual(commands, ["getApprovalState", failure === "busy" ? "getApprovalState" : "retryApproval",
                    ...(rejectReviews ? ["rejectRequest"] : [])]);
                assert.equal(request.phase, rejectReviews ? "responded" : "queued");
                assert.equal(session.browser.profile(profileIdentifier).popupSerial, 1, "Recovery must use Refresh without replacing the popup");
                assert.equal(session.oracle.approvals.size, 0);
                assert.equal(session.popupApprovals.size, 0);
                assert.equal(session.background.size, 0);
                assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
                session.check();
            } finally { session.browser.close(); }
        }
    });
}

test("popup recovery requires exact terminal evidence and drained work before replacing a head", async () => {
    for (const guard of ["queued", "approving", "missing", "otherToken", "otherProfile", "unavailable", "background", "messages"]) {
        const profileIdentifier = "00000000-0000-0000-0000-000000000001";
        const handle = {id: 4, token: "displayed", profileIdentifier};
        const evidence = {phase: ["queued", "approving"].includes(guard) ? guard : "responded", handle: {...handle}};
        if (guard === "otherToken") { evidence.handle.token = "different"; }
        if (guard === "otherProfile") { evidence.handle.profileIdentifier = "00000000-0000-0000-0000-000000000002"; }
        const successor = {phase: "queued", handle: {...handle, token: "next"}};
        const session = recoverySession(guard === "missing" ? [successor] : [evidence, successor], guard !== "unavailable");
        session.mode = "popup";
        const open = new Set(), closes = [];
        Object.assign(session.browser, {
            closePopup(profile) { closes.push(profile); open.delete(profile); },
            async openPopup(profile) { open.add(profile); },
            popupRequest: profile => profile === profileIdentifier ? {id: handle.id, requestToken: handle.token} : null,
            popupReviewing: () => true,
            popupState: () => ({review: {reviewToken: "review"}}),
        });
        if (guard === "background") { session.track(new Promise(() => {})); }
        if (guard === "messages") { session.scheduler.schedule(() => {}, 0, "fixture", "message"); }
        await assert.rejects(session.quiesce(), error => error.invariant === "progress");
        assert.equal(open.has(profileIdentifier), true, guard);
        assert.equal(closes.filter(profile => profile === profileIdentifier).length, 1, guard);
        assert.equal(successor.phase, "queued", guard);
    }
});

test("popup recovery retains live reviews and cannot discard unresolved work", async () => {
    for (const [phase, rejectReviews, available, succeeds] of [
        ["queued", false, true, true], ["queued", true, true, false],
        ["approving", true, true, false], ["responded", true, false, false],
    ]) {
        const profileIdentifier = "00000000-0000-0000-0000-000000000001";
        const request = {phase, handle: {id: 4, token: "pending", profileIdentifier}};
        const session = recoverySession([request], available);
        session.mode = "popup";
        const open = new Set(), closes = [];
        Object.assign(session.browser, {
            closePopup(profile) { closes.push(profile); open.delete(profile); },
            async openPopup(profile) { open.add(profile); },
            popupRequest: () => ({id: request.handle.id, requestToken: request.handle.token}),
            popupReviewing: () => true,
            popupState: () => ({review: {reviewToken: "review"}}),
        });
        if (succeeds) { await session.quiesce({rejectReviews}); }
        else { await assert.rejects(session.quiesce({rejectReviews}), error => error.invariant === "progress"); }
        assert.equal(open.has(profileIdentifier), true);
        assert.equal(closes.filter(profile => profile === profileIdentifier).length, 1);
        assert.equal(request.phase, phase);
    }
});

test("quiescence waits for tracked native work even when browser and stored requests are terminal", async () => {
    const session = recoverySession([{phase: "responded"}]);
    let finish;
    session.track(new Promise(resolve => { finish = resolve; }));
    let turns = 0;
    session.advance = async () => { turns += 1; finish(); await Promise.resolve(); };
    await session.quiesce();
    assert.ok(turns > 0);
    assert.equal(session.background.size, 0);
});

test("recovery focuses queued native requests whose approval coordinator was lost before deciding", async () => {
    for (const [provider, name] of [["unknown", "switchAccount"], ["ethereum", "signPersonalMessage"], ["solana", "signMessage"]]) {
        for (const rejectReviews of [false, true]) {
            const request = {phase: "queued", provider, name, configurationKey: "https://one.example",
                handle: {id: 7, token: "12345678-1234-1234-1234-123456789abc", profileIdentifier: "00000000-0000-0000-0000-000000000001"}};
            const session = recoverySession([request]);
            session.browser.operations.set("retired-provider", {status: "rejected", error: {code: 4900}});
            const commands = [], decisions = [];
            session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) => {
                if (operation === "checkpoints") { return {}; }
                commands.push({operation, payload});
                request.presentation = "review";
                return {id: request.handle.id, opened: true};
            }});
            session.decide = async (_, decision, current) => {
                assert.equal(current.presentation, "review", "A missing coordinator must be focused before a decision");
                decisions.push(decision);
                current.phase = "responded";
            };
            await session.quiesce({rejectReviews});
            assert.deepEqual(commands, [{operation: "native", payload: {
                message: {subject: "showApproval", id: 7, requestToken: request.handle.token, configurationKey: request.configurationKey,
                    workflowVersion: 5, __bwContext: {source: "worker", privateBrowsing: false}},
                profileIdentifier: request.handle.profileIdentifier,
            }}]);
            assert.deepEqual(decisions, rejectReviews ? ["reject"] : []);
            assert.equal(request.phase, rejectReviews ? "responded" : "queued");
            assert.equal(session.background.size, 0);
        }
    }
});

test("recovery refocuses paused native requests without a presentation before deciding", async () => {
    for (const [provider, name] of [["unknown", "switchAccount"], ["ethereum", "signPersonalMessage"], ["solana", "signMessage"]]) {
        for (const rejectReviews of [false, true]) {
            const request = {phase: "queued", provider, name, presentation: "none", coordinatorPhase: "paused", revision: 0,
                configurationKey: "https://one.example",
                handle: {id: 7, token: "12345678-1234-1234-1234-123456789abc", profileIdentifier: "00000000-0000-0000-0000-000000000002"}};
            const session = recoverySession([request]);
            const commands = [], decisions = [];
            session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) => {
                if (operation === "checkpoints") { return {}; }
                commands.push({operation, payload});
                Object.assign(request, {presentation: "review", coordinatorPhase: "reviewing", revision: 1});
                return {id: request.handle.id, opened: true};
            }});
            session.decide = async (_, decision, current) => {
                assert.equal(current.presentation, "review", "A paused coordinator must recover before a decision");
                assert.equal(current.revision, 1, "The decision must use the resumed presentation revision");
                decisions.push(decision);
                current.phase = "responded";
            };
            await session.quiesce({rejectReviews});
            assert.deepEqual(commands, [{operation: "native", payload: {
                message: {subject: "showApproval", id: request.handle.id, requestToken: request.handle.token,
                    configurationKey: request.configurationKey, workflowVersion: 5, __bwContext: {source: "worker", privateBrowsing: false}},
                profileIdentifier: request.handle.profileIdentifier,
            }}]);
            assert.deepEqual(decisions, rejectReviews ? ["reject"] : []);
            assert.equal(request.phase, rejectReviews ? "responded" : "queued");
            assert.equal(session.background.size, 0);
        }
    }
});

test("recovery does not refocus an existing native presentation", async () => {
    for (const [provider, name] of [["unknown", "switchAccount"], ["ethereum", "signPersonalMessage"], ["solana", "signMessage"]]) {
        for (const presentation of ["none", "waiting", "retryRequired", "review"]) {
            const request = {phase: "queued", provider, name, presentation, coordinatorPhase: presentation === "retryRequired" ? "paused" : undefined};
            const session = recoverySession([request]);
            session.sendNative = () => { throw new Error("Existing coordinator must retain its presentation"); };
            session.decide = async () => { request.phase = "responded"; };
            await session.quiesce();
            assert.equal(request.presentation, presentation);
        }
    }
});

test("recovery cannot refocus a native coordinator without proof that it is paused", async () => {
    for (const coordinatorPhase of [undefined, "registered", "validating", "acquiringReceipt", "awaitingAuthentication", "waiting", "rejecting"]) {
        for (const rejectReviews of [false, true]) {
            const request = {phase: "queued", presentation: "none", coordinatorPhase, revision: 0};
            const session = recoverySession([request]);
            session.sendNative = () => { throw new Error("An active or unobserved coordinator must not be refocused"); };
            await assert.rejects(session.quiesce({rejectReviews}), error => error.invariant === "progress");
            assert.equal(request.presentation, "none");
            assert.equal(request.coordinatorPhase, coordinatorPhase);
        }
    }
});

test("recovery cannot relaunch or hide an active native execution without a presentation", async () => {
    for (const [provider, name] of [["ethereum", "signPersonalMessage"], ["solana", "signMessage"]]) {
        for (const rejectReviews of [false, true]) {
            for (const presentation of [undefined, "none"]) {
                const request = {phase: "approving", provider, name, presentation, coordinatorPhase: "paused"};
                const session = recoverySession([request]);
                session.browser.operations.set("retired-provider", {status: "rejected", error: {code: 4900}});
                session.sendNative = () => { throw new Error("Active execution must not be relaunched"); };
                await assert.rejects(session.quiesce({rejectReviews}), error => error.invariant === "progress");
                assert.equal(request.phase, "approving");
            }
        }
    }
});

test("recovery waits for native admissions after navigation even when their browser replies are dropped", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    const state = {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null};
    let finish, completed = false, recoveryTurns = 0;
    session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) => {
        if (operation !== "native") { return {}; }
        const message = payload.message;
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        return new Promise(resolve => { finish = () => { completed = true; resolve({id: message.id}); }; });
    }});
    session.browser = new BrowserLifecycle({scheduler: session.scheduler,
        native: (message, profileIdentifier) => session.sendNative(message, profileIdentifier)});
    session.inspect = async () => { session.lastInspectionAvailable = true; return []; };
    const advance = session.advance.bind(session);
    session.advance = async milliseconds => { recoveryTurns += 1; finish(); await advance(milliseconds); };
    try {
        const tab = session.browser.openTab({url: "https://one.example/page"});
        session.tabs = [tab];
        await session.pumpUntil(() => session.browser.configurationReady(tab.id, state));
        session.browser.addFault({channel: "native", phase: "reply", subject: "requestAccounts", action: "drop"});
        const operation = session.browser.request(tab.id, "ethereum", {method: "eth_requestAccounts"});
        await session.pumpUntil(() => !!finish);
        session.browser.navigate(tab.id, "https://other.example/page");
        await session.quiesce();
        assert.equal(operation.status, "abandoned");
        assert.equal(completed, true);
        assert.ok(recoveryTurns > 0);
        assert.equal(session.background.size, 0);
        assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
    } finally { session.browser.close(); }
});

test("popup recovery reopens an idle empty queue after a delayed admission outlives its document", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
    const profileIdentifier = "00000000-0000-0000-0000-000000000001";
    const otherProfile = "00000000-0000-0000-0000-000000000002";
    const request = {phase: "queued", provider: "ethereum", name: "requestAccounts", configurationKey: "https://one.example",
        handle: {id: 1, token: "00000000-0000-0000-0000-000000000001", profileIdentifier}};
    let admitted = false, emptyPopup, rejections = 0;
    const trace = [];
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, mode: "popup", trace: event => trace.push(event),
        native: async (message, profile) => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            if (message.name === "requestAccounts") {
                assert.equal(session.browser.popupQueueIdleAndEmpty(profileIdentifier), true);
                emptyPopup = session.browser.profile(profileIdentifier).popup;
                request.handle.id = message.id;
                admitted = true;
                return {id: message.id, approvalRequired: true, requestToken: request.handle.token, admissionKind: "new", state: disconnected};
            }
            if (message.subject === "getPendingRequests") {
                return popupQueueSnapshot(profile === profileIdentifier && admitted && request.phase === "queued" ? [queueItem(request)] : []);
            }
            if (message.subject === "getApprovalState") {
                return {status: "ok", approval: {id: request.handle.id, state: "review", actions: ["approve", "reject"],
                    review: {kind: "accountSelection", title: "Connect", allowsEmptySelection: false, canSelectNetwork: false, accounts: [],
                        accountPage: 0, accountPageCount: 1, networkPage: 0, networkPageCount: 1, selectedAccounts: [],
                        networkCatalogRevision: "00000000-0000-0000-0000-000000000201",
                        reviewToken: "00000000-0000-0000-0000-000000000101"}}};
            }
            assert.equal(message.subject, "rejectRequest");
            assert.equal(message.requestToken, request.handle.token);
            rejections += 1;
            request.phase = "responded";
            return {status: "ok", approval: {id: request.handle.id, state: "missing", actions: []}};
        }});
    session.inspect = async () => { session.lastInspectionAvailable = true; return admitted ? [request] : []; };
    try {
        const tab = session.browser.openTab({profileIdentifier, url: "https://one.example/page"});
        const other = session.browser.openTab({profileIdentifier: otherProfile, url: "https://other.example/page"});
        await session.pumpUntil(() => session.browser.configurationReady(tab.id, disconnected) && session.browser.configurationReady(other.id, disconnected));
        session.browser.addFault({channel: "native", phase: "request", subject: "requestAccounts", action: "delay", delay: 20001});
        const operation = session.browser.request(tab.id, "ethereum", {method: "eth_requestAccounts"});
        await session.pumpUntil(() => trace.some(event => event.fault?.action === "delay"));
        session.browser.navigate(tab.id, "https://one.example/replacement");
        await session.quiesce({rejectReviews: true});
        assert.equal(operation.status, "abandoned");
        assert.equal(admitted, true);
        assert.equal(request.phase, "responded");
        assert.equal(rejections, 1);
        assert.equal(emptyPopup.alive, false);
        assert.equal(session.browser.profile(profileIdentifier).popupSerial, 2);
        assert.equal(session.browser.profile(otherProfile).popupSerial, 1);
        assert.equal(trace.some(event => event.message?.subject === "pendingRequestAvailable"), false);
        assert.equal(session.oracle.approvals.size, 0);
        assert.equal(session.background.size, 0);
        assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
        session.check();
    } finally { session.browser.close(); }
});

test("configuration refresh cannot hide newly started native work during recovery", async () => {
    const session = recoverySession([]);
    session.tabs = [{alive: true}];
    session.refreshTab = async () => { session.track(new Promise(() => {})); };
    await assert.rejects(session.quiesce(), error => error.invariant === "progress");
});

test("recovery drains slow native reads without continually requesting another worker pass", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    const state = {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null};
    const replies = [];
    let deferRecovery = false, reads = 0;
    session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) => {
        if (operation !== "native") { return {}; }
        const message = payload.message;
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
        assert.equal(message.subject, "getRecoveryRequests");
        if (!deferRecovery) { return idleRecovery(message); }
        reads += 1;
        return new Promise(resolve => { replies.push(() => resolve(idleRecovery(message))); });
    }});
    session.browser = new BrowserLifecycle({scheduler: session.scheduler,
        native: (message, profileIdentifier) => session.sendNative(message, profileIdentifier)});
    session.inspect = async () => {
        for (const reply of replies.splice(0)) { reply(); }
        session.lastInspectionAvailable = true;
        return [];
    };
    try {
        const tab = session.browser.openTab({url: "https://one.example/page"});
        session.tabs = [tab];
        await session.pumpUntil(() => session.browser.configurationReady(tab.id, state));
        await session.pump();
        deferRecovery = true;
        session.browser.wake();
        await session.pumpUntil(() => replies.length > 0);
        session.browser.wake();
        await session.quiesce();
        assert.equal(reads, 2);
        assert.equal(session.background.size, 0);
    } finally { session.browser.close(); }
});

test("tracked native failures retain fatal diagnostics while restarted commands retire", async () => {
    for (const invariant of ["protocol", "process-restarted"]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        const error = new LifecycleFailure(invariant, "Native command failed");
        session.children.set("bridge", {command: async () => { throw error; }});
        await assert.rejects(session.sendNative({subject: "getRecoveryRequests"}, null), value => value === error);
        await Promise.resolve();
        assert.equal(session.background.size, 0);
        if (invariant === "protocol") { assert.throws(() => session.check(), value => value === error); }
        else { session.check(); }
    }
});

test("authority-bearing replies cannot manufacture exact grant provenance", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const state = {context: "context", revisions: {ethereum: 3, solana: 0}, ethereum: {address: "0xab", chainId: "0x1"}, solana: null};
    session.oracle.recordCommittedGrant = () => assert.fail("A current configuration is not a commit proof");
    session.oracle.recordGrantProof = () => assert.fail("A response flag is not a publication observation");
    const message = {subject: "pollResponse", id: 1, requestToken: "request", configurationKey: "https://one.example"};
    for (const subject of ["pollResponse", "getLatestConfiguration"]) {
        for (const approvalCommitted of [false, true]) {
            const reply = {id: 1, state, response: {id: 1, kind: "result", approvalCommitted}};
            session.children.set("bridge", {command: async () => reply});
            assert.equal(await session.sendNative({...message, subject}, null), reply);
        }
    }
});

test("publication proof is acknowledged before a delayed page is checked without ordinary inspection", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const profileIdentifier = "00000000-0000-0000-0000-000000000001";
    const configurationKey = "https://one.example";
    const handle = {id: 1, token: "00000000-0000-0000-0000-000000000101", profileIdentifier};
    const owner = {epoch: "approval-1", role: "approval"};
    const executionID = "00000000-0000-0000-0000-000000000201";
    const state = {context: "context", revisions: {ethereum: 5, solana: 0}, ethereum: {address: "0xab", chainId: "0x1"}, solana: null};
    const scope = {profileIdentifier, configurationKey};
    session.oracle.configuration({...scope, generation: "initial", state: {...state, revisions: {ethereum: 2, solana: 0},
        ethereum: {...state.ethereum, address: ""}}});
    session.oracle.register({handle, configurationKey, provider: "ethereum", name: "requestAccounts",
        authority: {context: "context", revisions: {ethereum: 2, solana: 0}}});
    session.oracle.approvalIntent({handle, label: "connect", selectedAccounts: [{coin: "ethereum", address: "0xab"}]});
    session.oracle.acceptConsent({...owner, handle, label: "connect"});
    session.oracle.authorized({...owner, handle, executionID});
    const proof = {handle, configurationKey, executionID, creatorEpoch: owner.epoch, creatorRole: owner.role,
        profileSHA256: "a".repeat(64), state,
        response: {id: 1, provider: "ethereum", name: "requestAccounts", kind: "result", result: ["0xab"], approvalCommitted: true}};
    const order = [];
    session.ledger = {append: () => order.push("proof-recorded")};
    session.inspect = () => assert.fail("A page check must not depend on a later ordinary inspection");
    let unlock;
    const published = new Promise(resolve => { unlock = resolve; });
    const reply = {id: 2, state, response: {id: 2, kind: "result", approvalCommitted: false}};
    session.children.set("bridge", {command: async () => { await published; return reply; }});
    const delivery = session.sendNative({subject: "pollResponse", id: 2, requestToken: "unrelated", configurationKey}, profileIdentifier);
    let delivered = false;
    void delivery.then(() => { delivered = true; });
    await Promise.resolve();
    assert.equal(delivered, false);
    const observer = {role: "bridge", epoch: "bridge-recovery", release: gate => {
        assert.equal(gate, "grant-publication");
        assert.deepEqual(order, ["proof-recorded"]);
        order.push("unlock");
        unlock();
    }};
    await session.nativeEvent({event: "grantProof", gate: "grant-publication", details: proof}, observer);
    session.oracle.revoke({...scope, provider: "ethereum", account: "0xab"});
    const historical = await delivery;
    session.browser = {check() {}, snapshot: () => [{profileIdentifier, configuration: {
        configurationKey, providerGeneration: "delayed-page", state: historical.state,
    }}]};
    session.check();
    assert.deepEqual(order, ["proof-recorded", "unlock"]);
    assert.equal(session.oracle.permission(profileIdentifier, configurationKey, "ethereum").revoked, true);
    assert.throws(() => session.oracle.configuration({...scope, generation: "new-page",
        state: {...state, revisions: {ethereum: 7, solana: 0}}}), error => error.invariant === "replay");
});

test("invalid or unacknowledged publication evidence cannot release the native writer", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    session.ledger = {append: () => assert.fail("Invalid proof must not be recorded")};
    const child = {epoch: "approval-1", role: "approval", release: () => assert.fail("Invalid proof must not unlock publication")};
    await assert.rejects(session.nativeEvent({event: "grantProof", details: {}}, child), error => error.invariant === "protocol");
    const failure = new LifecycleFailure("replay", "Invalid exact grant proof");
    session.oracle.recordGrantProof = () => { throw failure; };
    await assert.rejects(session.nativeEvent({event: "grantProof", gate: "proof", details: {}}, child), error => error === failure);
});

test("retired popup promises do not keep recovery alive but cannot hide native work", async () => {
    for (const phase of ["responded", "approving"]) {
        const session = recoverySession([{phase}]);
        const popup = {alive: true};
        const profile = {popup};
        session.browser.profile = () => profile;
        session.trackPopup(new Promise(() => {}), null);
        popup.alive = false;
        profile.popup = {alive: true};
        if (phase === "responded") { await session.quiesce(); }
        else { await assert.rejects(session.quiesce(), error => error.invariant === "progress"); }
        assert.equal(session.background.size, 0);
    }
});

test("persistence fault coverage requires an observed injected failure", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    session.ledger = {append() {}};
    const child = {role: "bridge", epoch: "bridge-1"};
    await session.nativeEvent({event: "checkpoint", details: {name: "persistence.rename.after"}}, child);
    assert.equal(session.coverage.has("action:failPersistence"), false);
    await session.nativeEvent({event: "checkpoint", details: {name: "persistence.rename.after", fault: true}}, child);
    assert.equal(session.coverage.has("action:failPersistence"), true);
    assert.equal(session.coverage.has("fault:persistence:persistence.rename.after"), true);
});

function walletActionSession(command) {
    const session = recoverySession([]);
    session.accounts = ["ethereum", "solana"].map(coin => ({walletID: "fixture-multicoin", coin, address: coin}));
    session.tabs = [{profile: {id: null}, alive: false}];
    session.snapshots.set(null, {accounts: session.accounts});
    session.pump = () => session.scheduler.flush();
    session.browser.check = () => {};
    const child = {role: "bridge", epoch: "bridge-1", command};
    session.children.set("bridge", child);
    const revocations = [];
    session.oracle.revoke = value => revocations.push(value);
    return {session, child, revocations};
}

test("a pending wallet mutation lets a later action release the competing native gate", {timeout: 1000}, async () => {
    const mutation = deferred();
    const {session, child, revocations} = walletActionSession(async operation => {
        assert.equal(operation, "wallet");
        return mutation.promise;
    });
    child.release = gate => { assert.equal(gate, "held"); mutation.resolve({changed: true}); };
    session.gates.set("held", {child, event: {gate: "held"}, details: {gateKey: "broadcast-prepared"}});
    await session.action({kind: "removeAccount", tab: 0, selector: 0});
    assert.equal(session.background.size, 1);
    assert.equal(session.walletMutations.size, 1);
    assert.equal(session.coverage.has("action:removeAccount"), false);
    assert.equal(revocations.length, 0);
    assert.equal(session.trace.find(event => event.type === "action-result").pending, true);
    await session.action({kind: "releaseNative", tab: 0, selector: 0});
    await Promise.all([...session.background]);
    session.check();
    assert.equal(session.background.size, 0);
    assert.equal(session.walletMutations.size, 0);
    assert.equal(session.coverage.has("action:removeAccount"), true);
    assert.equal(revocations.length, 2);
    const result = session.trace.find(event => event.type === "wallet-mutation-result");
    assert.equal(result.sourceAction, 0);
    assert.equal(result.status, "completed");
    assert.deepEqual(result.account, session.accounts[0]);
});

test("wallet mutations serialize publication within their native process", {timeout: 1000}, async () => {
    const first = deferred(), second = deferred();
    const calls = [];
    const {session} = walletActionSession(async (_, payload) => {
        calls.push(payload.action);
        return calls.length === 1 ? first.promise : second.promise;
    });
    await session.action({kind: "removeAccount", tab: 0, selector: 0});
    await session.action({kind: "restoreAccount", tab: 0, selector: 0});
    assert.deepEqual(calls, ["removeAccount"]);
    assert.equal(session.background.size, 2);
    first.resolve({changed: true});
    await session.scheduler.flush();
    assert.deepEqual(calls, ["removeAccount", "restore"]);
    assert.equal(session.coverage.has("action:removeAccount"), true);
    assert.equal(session.coverage.has("action:restoreAccount"), false);
    second.resolve({changed: true});
    await Promise.all([...session.background]);
    assert.equal(session.walletMutations.size, 0);
    assert.deepEqual(session.trace.filter(event => event.type === "wallet-mutation-result").map(event => [event.sourceAction, event.kind, event.status]),
        [[0, "removeAccount", "completed"], [1, "restoreAccount", "completed"]]);
});

test("fault-free recovery releases the native gate and advances timers before settling a wallet mutation", {timeout: 1000}, async () => {
    const mutation = deferred();
    let released = false, clocks = 0;
    const {session, child} = walletActionSession(async operation => {
        if (operation === "wallet") { return mutation.promise; }
        if (operation === "clock") {
            clocks += 1;
            assert.equal(released, true);
            mutation.resolve({changed: true});
        } else { assert.equal(operation, "checkpoints"); }
        return {};
    });
    child.release = () => { released = true; };
    session.gates.set("held", {child, event: {gate: "held"}, details: {gateKey: "broadcast-prepared"}});
    session.advance = LifecycleSession.prototype.advance.bind(session);
    await session.action({kind: "removeAccount", tab: 0, selector: 0});
    await session.quiesce();
    assert.ok(clocks > 0);
    assert.equal(session.background.size, 0);
    assert.equal(session.walletMutations.size, 0);
    assert.equal(session.coverage.has("action:removeAccount"), true);
});

test("wallet mutation settlement tolerates only a deliberately retired process incarnation", {timeout: 1000}, async () => {
    for (const expectedExit of [true, false]) {
        const mutation = deferred();
        let calls = 0;
        const {session, child, revocations} = walletActionSession(async () => { calls += 1; return mutation.promise; });
        await session.action({kind: "removeAccount", tab: 0, selector: 0});
        await session.action({kind: "restoreAccount", tab: 0, selector: 0});
        child.expectedExit = expectedExit;
        child.exited = true;
        const failure = new LifecycleFailure("process-restarted", "Fixture process retired");
        mutation.reject(failure);
        await Promise.all([...session.background]);
        assert.equal(calls, 1);
        assert.equal(revocations.length, 0);
        assert.equal(session.walletMutations.size, 0);
        assert.equal(session.coverage.has("action:removeAccount"), false);
        assert.equal(session.coverage.has("action:restoreAccount"), false);
        if (expectedExit) {
            assert.doesNotThrow(() => session.check());
            assert.deepEqual(session.trace.filter(event => event.type === "wallet-mutation-result").map(event => event.status), ["interrupted", "interrupted"]);
            session.children.set("bridge", {role: "bridge", epoch: "bridge-2", command: async () => ({changed: true})});
            await session.action({kind: "restoreAccount", tab: 0, selector: 0});
            await Promise.all([...session.background]);
            assert.equal(session.coverage.has("action:restoreAccount"), true);
            assert.equal(session.trace.filter(event => event.type === "wallet-mutation-result").at(-1).epoch, "bridge-2");
        } else { assert.throws(() => session.check(), error => error === failure); }
    }
});

test("wallet mutation coverage requires an explicit native changed result", async () => {
    const {session} = walletActionSession(async () => ({}));
    await assert.rejects(session.action({kind: "removeAccount", tab: 0, selector: 0}), error => error.invariant === "protocol");
    assert.equal(session.coverage.has("action:removeAccount"), false);
});

test("wallet actions recover only from expected native storage or authorization failures", async () => {
    for (const kind of ["removeAccount", "restoreAccount"]) {
        for (const [native, details, status] of [
            [true, "unavailable", "unavailable"],
            [true, "authorizationUnavailable", "authorizationUnavailable"],
            [true, "other failure", null],
            [false, "unavailable", null],
            [false, "authorizationUnavailable", null],
        ]) {
            const session = new LifecycleSession({seed: 1, mode: "native"});
            const error = Object.assign(new Error(details), {native, details});
            session.accounts = ["ethereum", "solana"].map(coin => ({walletID: "fixture-multicoin", coin, address: coin}));
            session.tabs = [{profile: {id: null}}];
            session.snapshots.set(null, {accounts: session.accounts});
            let attempts = 0;
            session.children.set("bridge", {command: async () => { attempts += 1; throw error; }});
            let inspected = false;
            session.inspect = async () => { inspected = true; return []; };
            session.pump = async () => {};
            session.oracle.revoke = () => { assert.fail("Failed wallet mutations must not revoke oracle permission"); };
            const action = session.action({kind, tab: 0, selector: 0});
            if (status) {
                await action;
                assert.equal(inspected, true);
                assert.equal(session.trace.find(event => event.type === "action-result").exercised, false);
                const settlement = session.trace.find(event => event.type === "wallet-mutation-result");
                assert.equal(settlement.status, status);
                assert.equal(settlement.exercised, false);
                assert.equal(session.coverage.has(`action:${kind}`), false);
                assert.equal(session.asyncFailure, null);
            } else { await assert.rejects(action, value => value === error); }
            assert.equal(attempts, 1);
        }
    }
});

test("expired wallet authorization does not retry removal or block a separately queued action", {timeout: 1000}, async () => {
    const removal = deferred();
    const calls = [];
    const {session, revocations} = walletActionSession(async (_, payload) => {
        calls.push(payload.action);
        return calls.length === 1 ? removal.promise : {changed: true};
    });
    await session.action({kind: "removeAccount", tab: 0, selector: 0});
    await session.action({kind: "restoreAccount", tab: 0, selector: 0});
    assert.deepEqual(calls, ["removeAccount"]);
    removal.reject(Object.assign(new Error("authorizationUnavailable"), {native: true, details: "authorizationUnavailable"}));
    await Promise.all([...session.background]);
    session.check();
    assert.deepEqual(calls, ["removeAccount", "restore"]);
    assert.equal(revocations.length, 0);
    assert.equal(session.coverage.has("action:removeAccount"), false);
    assert.equal(session.coverage.has("action:restoreAccount"), true);
    assert.equal(session.walletMutations.size, 0);
    assert.deepEqual(session.trace.filter(event => event.type === "wallet-mutation-result").map(event => [event.sourceAction, event.status, event.exercised]),
        [[0, "authorizationUnavailable", false], [1, "completed", true]]);
});

test("admission correlation separates transport kinds and provider generations when wire IDs repeat", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const handle = {id: 2, token: "00000000-0000-0000-0000-000000000002", profileIdentifier: null};
    const message = {id: 2, provider: "solana", name: "signTransaction", configurationKey: "https://one.example", body: {publicKey: "account"}};
    const operation = {document: "document", provider: "solana", payload: {method: "signTransaction"}, wireID: 2, wireKind: "request", providerGeneration: "current"};
    const disconnect = {...operation, wireKind: "disconnect"};
    const retired = {...operation, providerGeneration: "retired"};
    session.admissions.set("attempt", {message});
    session.tabs = [{document: {owner: "document", contentContext: {bigWalletRequests: new Map([["current", {generation: "current", model: {enqueueAttempt: "attempt", message}}]])}}}];
    session.browser = {operations: new Map([["retired", retired], ["signing", operation], ["disconnect", disconnect]])};
    await session.nativeEvent({event: "admission", details: {handle, enqueueAttempt: "attempt", configurationKey: message.configurationKey,
        provider: "solana", name: "signTransaction", payloadDigest: "payload"}}, {role: "bridge", epoch: "bridge-1"});
    assert.deepEqual(operation.handle, handle);
    assert.equal(disconnect.handle, undefined);
    assert.equal(retired.handle, undefined);
});

test("admission identity must match the captured browser attempt", async () => {
    const profileIdentifier = "00000000-0000-0000-0000-000000000001";
    const handle = {id: 2, token: "request", profileIdentifier};
    const message = {id: 2, provider: "solana", name: "signMessage", configurationKey: "https://one.example"};
    const details = {handle, enqueueAttempt: "attempt", configurationKey: message.configurationKey,
        provider: message.provider, name: message.name, payloadDigest: "payload"};
    for (const change of [
        {handle: {...handle, profileIdentifier: "00000000-0000-0000-0000-000000000002"}},
        {handle: {...handle, id: 3}},
        {configurationKey: "https://two.example"},
        {provider: "ethereum"},
        {name: "signTransaction"},
    ]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        session.admissions.set("attempt", {message, profileIdentifier});
        await assert.rejects(session.nativeEvent({event: "admission", details: {...details, ...change}}, {role: "bridge", epoch: "bridge-1"}),
            error => error.invariant === "isolation");
        assert.equal(session.oracle.requests.size, 0);
    }
});

test("manual switch admission may coalesce a new browser ID into its existing handle", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const handle = {id: 1, token: "coalesced", profileIdentifier: null};
    const message = {provider: "unknown", name: "switchAccount", configurationKey: "https://one.example"};
    for (const id of [1, 2]) {
        session.admissions.set(`attempt-${id}`, {message: {...message, id}, profileIdentifier: null});
        await session.nativeEvent({event: "admission", details: {...message, handle, enqueueAttempt: `attempt-${id}`, payloadDigest: `payload-${id}`}},
            {role: "bridge", epoch: "bridge-1"});
    }
    assert.equal(session.oracle.requests.size, 1);
    assert.equal(session.oracle.admissions.size, 2);
});

test("browser settlement cannot borrow admission from another profile, origin, or provider", () => {
    const profileIdentifier = "00000000-0000-0000-0000-000000000001";
    const handle = {id: 1, token: "request", profileIdentifier};
    for (const change of [{profileIdentifier: null}, {url: "https://two.example/page"}, {provider: "solana"}]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        session.oracle.register({handle, configurationKey: "https://one.example", provider: "ethereum", name: "requestAccounts"});
        assert.throws(() => session.observeSettlement({label: "misrouted", profileIdentifier, url: "https://one.example/page", provider: "ethereum",
            payload: {method: "eth_accounts"}, status: "fulfilled", handle, document: "page", currentDocument: "page", result: [], ...change}),
        error => error.invariant === "isolation");
    }
});

test("a successful signing call cannot bypass consent checks when admission correlation is missing", () => {
    for (const [provider, method] of [["ethereum", "personal_sign"], ["ethereum", "eth_sendTransaction"], ["solana", "signMessage"], ["solana", "signTransaction"], ["solana", "signAndSendTransaction"]]) {
        for (const handle of [undefined, {id: 1, token: "unobserved", profileIdentifier: null}]) {
            const session = new LifecycleSession({seed: 1, mode: "native"});
            assert.throws(() => session.observeSettlement({label: "unsigned", provider, payload: {method}, status: "fulfilled", handle}),
                error => error.invariant === "isolation");
        }
    }
    const session = new LifecycleSession({seed: 1, mode: "native"});
    for (const method of ["personal_ecRecover", "eth_accounts", "eth_chainId"]) {
        session.observeSettlement({label: method, provider: "ethereum", payload: {method}, status: "fulfilled", document: "page", currentDocument: "page", result: "value"});
    }
});

const disconnected = {context: "a".repeat(64), revisions: {ethereum: 0, solana: 0}, ethereum: {address: "", chainId: "0x1"}, solana: null};

test("generated connection calls cannot return an account while native and browser state remain disconnected", async () => {
    for (const provider of ["ethereum", "solana"]) {
        const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
        const account = provider === "ethereum" ? "0x" + "1".repeat(40) : Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58();
        session.accounts = [{coin: provider, address: account}];
        session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (command, payload) => {
            if (command === "inspect") { return {requests: [], accounts: session.accounts, durableObservationAvailable: true}; }
            if (command !== "native") { return {}; }
            const message = payload.message;
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            return {id: message.id, state: disconnected, response: {id: message.id, name: message.name, provider,
                kind: "result", result: provider === "ethereum" ? [account] : {publicKey: account}, approvalCommitted: true}};
        }});
        session.children.set("approval", {command: async () => ({requests: [], durableObservationAvailable: true})});
        session.browser = new BrowserLifecycle({scheduler: session.scheduler,
            native: (message, profileIdentifier) => session.sendNative(message, profileIdentifier),
            onNative: event => session.observeNativeMessage(event), onSettlement: operation => session.observeSettlement(operation)});
        const tab = session.browser.openTab();
        session.tabs = [tab];
        try {
            const operation = session.request({tab: 0, provider, method: "connect"});
            await assert.rejects(session.complete(operation, {approve: false, expectedSuccess: true}), error => error.invariant === "consent");
            assert.equal(session.oracle.requests.size, 0);
            assert.equal(session.oracle.approvals.size, 0);
            assert.equal(session.browser.configurationReady(tab.id, disconnected), true);
        } finally { session.browser.close(); }
    }
});

test("existing authorized connections succeed without a new admission before and after provider readiness", async () => {
    for (const provider of ["ethereum", "solana"]) {
        for (const afterReadiness of [false, true]) {
            const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
            const address = provider === "ethereum" ? "0x" + "ab".repeat(20) : Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58();
            const state = structuredClone(disconnected);
            state.revisions[provider] = 1;
            if (provider === "ethereum") { state.ethereum.address = address; }
            else { state.solana = {publicKey: address}; }
            const handle = {id: 99, token: "prior-connection", profileIdentifier: null};
            session.oracle.register({handle, configurationKey: "https://one.example", provider, name: provider === "ethereum" ? "requestAccounts" : "connect"});
            session.oracle.approvalIntent({handle, label: "prior-approval", selectedAccounts: [{coin: provider, address}]});
            session.oracle.acceptConsent({...consentProcess, handle, label: "prior-approval"});
            session.browser = new BrowserLifecycle({scheduler: session.scheduler, onSettlement: operation => session.observeSettlement(operation), native: async message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
                if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
                return {id: message.id, state, response: {id: message.id, name: message.name, provider, kind: "result",
                    result: provider === "ethereum" ? ["0x" + "AB".repeat(20)] : {publicKey: address}, approvalCommitted: false}};
            }});
            const tab = session.browser.openTab({url: "https://one.example/page"});
            try {
                if (afterReadiness) { await session.scheduler.until(() => session.browser.configurationReady(tab.id, state)); }
                const operation = session.browser.request(tab.id, provider, {method: provider === "ethereum" ? "eth_requestAccounts" : "connect"});
                await session.scheduler.until(() => operation.status !== "pending");
                session.check();
                assert.equal(operation.status, "fulfilled");
                assert.equal(operation.handle, undefined);
                assert.equal(session.oracle.approvals.size, 1);
            } finally { session.browser.close(); }
        }
    }
});

test("connection results match the accepted account selection instead of an unrelated account", () => {
    for (const provider of ["ethereum", "solana"]) {
        const selected = provider === "ethereum" ? "0x" + "1".repeat(40) : Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58();
        const other = provider === "ethereum" ? "0x" + "2".repeat(40) : Keypair.fromSeed(Buffer.alloc(32, 3)).publicKey.toBase58();
        for (const consent of ["pending", "accepted", "revoked"]) {
            for (const returned of [selected, other]) {
                const session = new LifecycleSession({seed: 1, mode: "native"});
                const handle = {id: 1, token: "connection", profileIdentifier: null};
                session.oracle.register({handle, configurationKey: "https://one.example", provider, name: provider === "ethereum" ? "requestAccounts" : "connect"});
                if (consent === "revoked") { session.oracle.revoke({profileIdentifier: null, configurationKey: "https://one.example", provider, definite: false}); }
                session.oracle.approvalIntent({handle, label: "selected", selectedAccounts: [{coin: provider, address: selected}]});
                if (consent !== "pending") { session.oracle.acceptConsent({...consentProcess, handle, label: "selected"}); }
                const settle = () => session.observeSettlement({label: "connect", provider, handle, url: "https://one.example/page",
                    document: "page", currentDocument: "page", status: "fulfilled",
                    publicState: provider === "ethereum" ? {address: consent === "pending" ? "" : other} : {publicKey: consent === "pending" ? "" : other},
                    payload: {method: provider === "ethereum" ? "eth_requestAccounts" : "connect"},
                    result: provider === "ethereum" ? [returned] : {publicKey: returned}});
                if (consent === "accepted" && returned === selected) { settle(); }
                else { assert.throws(settle, error => error.invariant === "consent"); }
            }
        }
    }
});

test("an older tab snapshot cannot make a never-approved account appear authorized", async () => {
    for (const provider of ["ethereum", "solana"]) {
        const accounts = provider === "ethereum" ? ["0x" + "1".repeat(40), "0x" + "2".repeat(40)] :
            [2, 3].map(value => Keypair.fromSeed(Buffer.alloc(32, value)).publicKey.toBase58());
        for (const address of accounts) {
            const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
            const state = (revision, account) => ({...disconnected,
                revisions: {ethereum: provider === "ethereum" ? revision : 0, solana: provider === "solana" ? revision : 0},
                ethereum: {address: provider === "ethereum" ? account : "", chainId: "0x1"},
                solana: provider === "solana" ? {publicKey: account} : null});
            const handle = {id: 1, token: "approved-account", profileIdentifier: null};
            session.oracle.register({handle, configurationKey: "https://one.example", provider,
                name: provider === "ethereum" ? "requestAccounts" : "connect"});
            session.oracle.approvalIntent({handle, label: "approved", selectedAccounts: [{coin: provider, address: accounts[0]}]});
            session.oracle.acceptConsent({...consentProcess, handle, label: "approved"});
            session.oracle.recordCommittedGrant({handle, state: state(1, accounts[0])});
            let current = state(4, accounts[0]);
            session.browser = new BrowserLifecycle({scheduler: session.scheduler,
                onSettlement: operation => session.observeSettlement(operation), native: async message => {
                    if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
                    if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
                    return {id: message.id, state: current, response: {id: message.id, name: message.name, provider,
                        kind: "result", result: provider === "ethereum" ? [address] : {publicKey: address}, approvalCommitted: true}};
                }});
            try {
                const first = session.browser.openTab({url: "https://one.example/first"});
                await session.pumpUntil(() => session.browser.configurationReady(first.id, current));
                current = state(3, address);
                const second = session.browser.openTab({url: "https://one.example/second"});
                await session.scheduler.until(() => session.browser.configurationReady(second.id, current));
                const operation = session.browser.request(second.id, provider, {method: provider === "ethereum" ? "eth_requestAccounts" : "connect"});
                if (address !== accounts[0]) {
                    await assert.rejects(session.pumpUntil(() => operation.status !== "pending"), error => error.invariant === "replay");
                } else {
                    await session.pumpUntil(() => operation.status !== "pending");
                    assert.equal(operation.status, "fulfilled");
                    session.check();
                }
            } finally { session.browser.close(); }
        }
    }
});

async function popupSession({approve = () => new Promise(() => {}), transformState = state => state} = {}) {
    const session = new LifecycleSession({seed: 1, mode: "popup", timeout: 1000});
    const handle = {id: 1, token: "00000000-0000-0000-0000-000000000001", profileIdentifier: null};
    const request = {handle, configurationKey: "https://one.example", provider: "ethereum", name: "requestAccounts"};
    const queued = queueItem(request);
    const selected = {accountIndex: 7, coin: "ethereum", address: "0x" + "1".repeat(40)};
    const state = transformState({id: handle.id, state: "review", actions: ["approve", "reject"], review: {
        kind: "accountSelection", title: "Connect", reviewToken: "00000000-0000-0000-0000-000000000101",
        allowsEmptySelection: false, canSelectNetwork: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: true}],
        accounts: [{...selected, name: "Selected", croppedAddress: "1111"}],
        accountPage: 0, accountPageCount: 1, networkPage: 0, networkPageCount: 1,
        networkCatalogRevision: "00000000-0000-0000-0000-000000000201",
        selectedAccounts: [selected],
    }});
    session.oracle.register(request);
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, mode: "popup", onNative: event => session.observeNativeMessage(event), native: async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: disconnected}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        if (message.subject === "getPendingRequests") { return popupQueueSnapshot([queued]); }
        if (message.subject === "getApprovalState" || message.subject === "retryApproval") { return {status: "ok", approval: state}; }
        if (message.subject === "approveRequest") { return approve(message, state); }
        throw new Error(`Unexpected popup command ${message.subject}`);
    }});
    session.tabs = [session.browser.openTab({url: "https://one.example/page"})];
    const popup = await session.browser.openPopup();
    await session.pumpUntil(() => session.browser.popupState() !== null);
    return {session, request, popup};
}

test("popup consent comes from the driver's click and the displayed account selection", async () => {
    const {session, request, popup} = await popupSession();
    try {
        popup.harness.get("network-select").addEventListener("change", () => assert.fail("Already selected"));
        assert.equal(session.oracle.approvals.size, 0);
        assert.equal(await session.decide({}, "approve", request), true);
        session.browser.check();
        const approval = [...session.oracle.approvals.values()][0];
        assert.deepEqual(approval.grantAccounts, {ethereum: "0x" + "1".repeat(40)});
        assert.deepEqual(popup.harness.nativeMessages.filter(message => message.subject === "approveRequest")
            .map(message => message.payload), [{selectedAccounts: [7], chainId: "0x1"}]);
        assert.equal(session.popupApprovals.size, 0);
    } finally { session.browser.close(); }
});

test("popup disconnect leaves the network unselected", async () => {
    const {session, request, popup} = await popupSession({transformState: state => ({...state, review: {
        ...state.review, allowsEmptySelection: true, networks: [{chainId: "0x1", name: "Ethereum", isSelected: false}],
    }})});
    try {
        await popup.harness.get("accounts-list").children[0].click();
        assert.equal(await session.decide({}, "approve", request), true);
        assert.equal(popup.harness.get("network-select").value, "");
        assert.deepEqual(session.savedReviews.map(review => review.payload), [{selectedAccounts: []}]);
        session.check();
    } finally { session.browser.close(); }
});

test("popup reconnect chooses an offered Ethereum network when the previous chain is missing", async () => {
    const operation = {status: "pending", provider: "ethereum", profileIdentifier: null, url: "https://one.example/page"};
    const {session, request, popup} = await popupSession({
        transformState: state => ({...state, review: {...state.review, networks: [
            {chainId: "0xa", name: "Optimism", isSelected: false},
            {chainId: "0x1", name: "Ethereum", isSelected: false},
        ]}}),
        approve: (_, state) => {
            operation.status = "fulfilled";
            return {status: "ok", approval: state};
        },
    });
    try {
        const changes = [];
        const select = popup.harness.get("network-select");
        select.addEventListener("change", () => changes.push(select.value));
        session.inspect = async () => [request];
        assert.equal(await awaitReview(session, "ethereum"), request);
        assert.equal(select.value, "");
        assert.equal(popup.harness.get("button-approve").disabled, true);
        await session.complete(operation, {expectedSuccess: true, maximum: 3});
        assert.deepEqual(changes, ["0x1"]);
        assert.deepEqual(session.savedReviews.map(review => review.payload), [{selectedAccounts: [7], chainId: "0x1"}]);
        assert.equal(session.oracle.approvals.size, 1);
        session.check();
    } finally { session.browser.close(); }
});

test("a popup review replaced during network selection needs a new approval", async () => {
    let state;
    const {session, request, popup} = await popupSession({transformState: initial => {
        state = {...initial, review: {...initial.review, accountPageCount: 2, allowsEmptySelection: true,
            networks: [{chainId: "0x1", name: "Ethereum", isSelected: false}]}};
        return state;
    }});
    try {
        popup.harness.get("network-select").addEventListener("change", async () => {
            state.review.reviewToken = "00000000-0000-0000-0000-000000000102";
            const page = popup.harness.get("accounts-next").click();
            await session.pumpUntil(() => session.browser.popupPresentation().accounts === null);
            await page;
        });
        assert.equal(await session.decide({}, "approve", request), false);
        assert.equal(session.oracle.approvals.size, 0);
        assert.equal(session.savedReviews.length, 0);
        assert.equal(popup.harness.get("button-approve").disabled, false);
        assert.equal(await session.decide({}, "approve", request), true);
        assert.equal(session.savedReviews[0].reviewToken, state.review.reviewToken);
        assert.deepEqual(session.savedReviews[0].payload, {selectedAccounts: [7], chainId: "0x1"});
        session.check();
    } finally { session.browser.close(); }
});

test("popup approval explicitly selects an account and a remaining network after the review is replaced", async () => {
    let state;
    const {session, request, popup} = await popupSession({transformState: initial => {
        state = {...initial, review: {...initial.review, accountPageCount: 2}};
        return state;
    }});
    try {
        state.review.reviewToken = "00000000-0000-0000-0000-000000000102";
        state.review.networks = [{chainId: "0xa", name: "Optimism", isSelected: false}];
        state.review.networkCatalogRevision = "00000000-0000-0000-0000-000000000202";
        const account = {...state.review.accounts[0], accountIndex: 8, address: "0x" + "2".repeat(40)};
        state.review.accounts = [account];
        state.review.selectedAccounts = [{accountIndex: account.accountIndex, coin: account.coin, address: account.address}];
        const page = popup.harness.get("accounts-next").click();
        await session.pumpUntil(() => session.browser.popupPresentation().accounts === null);
        await page;
        assert.equal(popup.harness.get("button-approve").disabled, true);
        assert.equal(session.oracle.approvals.size, 0);

        session.inspect = async () => [request];
        assert.equal(await awaitReview(session, "ethereum"), request);
        assert.equal(await session.decide({}, "approve", request), true);
        const approval = [...session.oracle.approvals.values()][0];
        assert.deepEqual(approval.grantAccounts, {ethereum: account.address});
        const submitted = popup.harness.nativeMessages.find(message => message.subject === "approveRequest");
        assert.equal(submitted.reviewToken, state.review.reviewToken);
        assert.deepEqual(submitted.payload, {selectedAccounts: [account.accountIndex], chainId: "0xa"});
        session.browser.check();
    } finally { session.browser.close(); }
});

test("a failed popup approval retries its visible action without granting consent or waiting for a dropped reply", async () => {
    const {session, request, popup} = await popupSession({approve: async () => { throw new Error("Native process restarted"); }});
    try {
        assert.equal(await session.decide({}, "approve", request), true);
        await session.pumpUntil(() => session.browser.popupPrimaryAction() === "retryApproval");
        assert.ok(session.browser.popupState().actions.includes("approve"));
        const consentCount = session.oracle.approvals.size;
        popup.harness.clearMessages();
        session.browser.addFault({channel: "native", phase: "request", subject: "retryApproval", action: "drop"});
        const now = session.scheduler.now;
        assert.equal(await session.decide({}, "approve", request), false);
        assert.equal(popup.harness.nativeMessages.length, 0);
        assert.equal(await session.decide({}, "retry", request), true);
        assert.deepEqual(popup.harness.nativeMessages.map(message => message.subject), ["retryApproval"]);
        assert.equal(session.browser.faults.length, 0);
        assert.equal(session.scheduler.now, now);
        assert.ok(session.background.size > 0, "The dropped retry must remain pending after its click is recorded");
        assert.equal(session.oracle.approvals.size, consentCount);
        assert.equal(session.popupApprovals.size, 0);
        session.check();
    } finally { session.browser.close(); }
});

test("refreshing an empty account selection reads state without becoming approval consent", async () => {
    const {session, request, popup} = await popupSession({transformState: state => ({...state, review: {...state.review, accounts: []}})});
    try {
        assert.equal(session.browser.popupPrimaryAction(), "refresh");
        popup.harness.clearMessages();
        session.browser.addFault({channel: "native", phase: "request", subject: "getApprovalState", action: "drop"});
        assert.equal(await session.decide({}, "approve", request), false);
        assert.equal(await session.decide({}, "retry", request), true);
        assert.deepEqual(popup.harness.nativeMessages.map(message => message.subject), ["getApprovalState"]);
        assert.equal(session.browser.faults.length, 0);
        assert.equal(session.oracle.approvals.size, 0);
        assert.equal(session.popupApprovals.size, 0);
        session.check();
    } finally { session.browser.close(); }
});

test("a queue retry refreshes the open popup after automatic attempts run out without granting consent", async () => {
    const {session, request} = await popupSession();
    try {
        session.browser.closePopup();
        const native = session.browser.native;
        let reads = 0;
        session.browser.native = (message, profile) => {
            if (message.subject === "getPendingRequests" && ++reads <= 3) { return nativeAdmissionRejection(message.id); }
            return native(message, profile);
        };
        const popup = await session.browser.openPopup();
        await session.pumpUntil(() => session.browser.popupQueueRefreshAvailable(), {advance: true});
        assert.equal(reads, 3);
        assert.equal(await session.decide({}, "approve", request), false);
        assert.equal(await session.decide({}, "retry", request), true);
        await session.pumpUntil(() => session.browser.popupPrimaryAction() === "approve");
        assert.equal(reads, 4);
        assert.equal(session.browser.profile().popup, popup);
        assert.equal(session.browser.popupRequest().requestToken, request.handle.token);
        assert.equal(session.oracle.approvals.size, 0);
        session.check();
    } finally { session.browser.close(); }
});

test("completion retries a failed popup before asking for a fresh approval", async () => {
    const operation = {status: "pending", provider: "ethereum", profileIdentifier: null, url: "https://one.example/page"};
    let attempts = 0;
    const {session, request, popup} = await popupSession({approve: async (_, state) => {
        if (++attempts === 1) { throw new Error("Native process restarted"); }
        operation.status = "fulfilled";
        return {status: "ok", approval: state};
    }});
    try {
        assert.equal(await session.decide({}, "approve", request), true);
        await session.pumpUntil(() => session.browser.popupPrimaryAction() === "retryApproval");
        const consentCount = session.oracle.approvals.size;
        popup.harness.clearMessages();
        session.inspect = async () => [request];
        await session.complete(operation, {expectedSuccess: true});
        assert.deepEqual(popup.harness.nativeMessages.map(message => message.subject), ["retryApproval", "approveRequest"]);
        assert.equal(session.oracle.approvals.size, consentCount + 1);
        assert.equal(session.popupApprovals.size, 0);
        session.check();
    } finally { session.browser.close(); }
});

test("an unsolicited popup approval cannot create user consent", async () => {
    const {session, request, popup} = await popupSession();
    try {
        await assert.rejects(popup.harness.browser.runtime.sendNativeMessage("org.lil.wallet", {subject: "approveRequest",
            id: request.handle.id, requestToken: request.handle.token, reviewToken: session.browser.popupState().review.reviewToken,
            payload: {selectedAccounts: session.browser.popupPresentation().accounts.map(account => account.accountIndex), chainId: "0x1"}}), error => error.invariant === "consent");
        assert.equal(session.oracle.approvals.size, 0);
        assert.throws(() => session.browser.check(), error => error.invariant === "consent");
    } finally { session.browser.close(); }
});

test("a popup click refused during privacy lookup cannot leave reusable consent", async () => {
    const {session, request, popup} = await popupSession();
    try {
        const reviewToken = session.browser.popupState().review.reviewToken;
        const selectedAccounts = session.browser.popupPresentation().accounts.map(account => account.accountIndex);
        popup.harness.browser.tabs.query = async () => [];
        assert.equal(await session.decide({}, "approve", request), false);
        assert.equal(session.popupApprovals.size, 0);
        assert.equal(popup.harness.nativeMessages.filter(message => message.subject === "approveRequest").length, 0);
        await assert.rejects(popup.harness.browser.runtime.sendNativeMessage("org.lil.wallet", {
            subject: "approveRequest", id: request.handle.id, requestToken: request.handle.token, reviewToken,
            payload: {selectedAccounts, chainId: "0x1"},
        }), error => error.invariant === "consent");
        assert.throws(() => session.browser.check(), error => error.invariant === "consent");
    } finally { session.browser.close(); }
});

test("a popup approval transmission cannot change or reuse the user's clicked intent", async () => {
    for (const change of ["account", "chain", "handle", "review", "duplicate"]) {
        const {session, request, popup} = await popupSession();
        try {
            const send = popup.harness.browser.runtime.sendNativeMessage;
            popup.harness.browser.runtime.sendNativeMessage = (application, message) => {
                if (message.subject !== "approveRequest") { return send(application, message); }
                if (change === "duplicate") {
                    void send(application, message);
                    return send(application, message);
                }
                const altered = structuredClone(message);
                if (change === "account") { altered.payload.selectedAccounts[0] += 1; }
                if (change === "chain") { altered.payload.chainId = "0xa"; }
                if (change === "handle") { altered.requestToken = "00000000-0000-0000-0000-000000000002"; }
                if (change === "review") { altered.reviewToken = "00000000-0000-0000-0000-000000000102"; }
                return send(application, altered);
            };
            await session.decide({}, "approve", request);
            assert.throws(() => session.browser.check(), error => error.invariant === "consent");
        } finally { session.browser.close(); }
    }
});

test("recovery delivers delayed configuration updates and checks the actual page provider", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    const address = "0x" + "1".repeat(40);
    let state = {...disconnected, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    const handle = {id: 1, token: "connect", profileIdentifier: null};
    session.oracle.register({handle, configurationKey: "https://one.example", provider: "ethereum", name: "requestAccounts"});
    session.oracle.approvalIntent({handle, label: "connect", selectedAccounts: [{coin: "ethereum", address}]});
    session.oracle.acceptConsent({...consentProcess, handle, label: "connect"});
    const native = async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        throw new Error(`Unexpected recovery command ${message.subject}`);
    };
    session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) => operation === "native" ? native(payload.message) : {}});
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, native});
    session.inspect = async () => { session.lastInspectionAvailable = true; return []; };
    try {
        const tab = session.browser.openTab({url: "https://one.example/page"});
        session.tabs = [tab];
        await session.pumpUntil(() => session.browser.configurationReady(tab.id, state));
        session.browser.addFault({channel: "page", phase: "reply", subject: "response", action: "delay", delay: 20001});
        state = {...disconnected, revisions: {ethereum: 2, solana: 0}};
        session.browser.focus(tab.id);
        await session.pumpUntil(() => tab.document.contentContext.bigWalletConfigurationState.state.revisions.ethereum === 2);
        assert.equal(tab.document.pageWindow.ethereum.selectedAddress, address);
        await session.quiesce();
        assert.equal(tab.document.pageWindow.ethereum.selectedAddress, null);
        assert.equal(session.scheduler.pending({kind: "message"}).length, 0);
        assert.ok(session.scheduler.monotonic >= 20001);
        session.check();
    } finally { session.browser.close(); }
});

async function configurationSession(current, authoritative) {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    for (const provider of ["ethereum", "solana"]) {
        const address = provider === "ethereum" ? current.ethereum.address : current.solana?.publicKey;
        if (!address) { continue; }
        const handle = {id: provider === "ethereum" ? 1 : 2, token: provider, profileIdentifier: null};
        session.oracle.register({handle, configurationKey: "https://one.example", provider,
            name: provider === "ethereum" ? "requestAccounts" : "connect"});
        session.oracle.approvalIntent({handle, label: provider, selectedAccounts: [{coin: provider, address}]});
        session.oracle.acceptConsent({...consentProcess, handle, label: provider});
    }
    const native = async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state: current}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        throw new Error(`Unexpected configuration command ${message.subject}`);
    };
    session.children.set("bridge", {ready: {workflowVersion: 5}, command: async (operation, payload) =>
        operation === "native" ? {id: payload.message.id, state: authoritative} : {}});
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, native});
    const tab = session.browser.openTab({url: "https://one.example/page"});
    session.tabs = [tab];
    await session.pumpUntil(() => session.browser.configurationReady(tab.id, current));
    return session;
}

test("configuration refresh cannot transfer approval to another authority context", async () => {
    for (const provider of ["ethereum", "solana"]) {
        for (const context of [disconnected.context, "b".repeat(64)]) {
            const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
            const address = provider === "ethereum" ? "0x" + "1".repeat(40) : Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58();
            let state = structuredClone(disconnected);
            session.browser = new BrowserLifecycle({scheduler: session.scheduler, native: async message => {
                if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
                if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
                throw new Error(`Unexpected configuration command ${message.subject}`);
            }});
            try {
                const tab = session.browser.openTab({url: "https://one.example/page"});
                await session.pumpUntil(() => session.browser.configurationReady(tab.id, state));
                const handle = {id: 1, token: "reviewed-context", profileIdentifier: null};
                session.oracle.register({handle, configurationKey: "https://one.example", provider,
                    name: provider === "ethereum" ? "requestAccounts" : "connect", authority: state});
                session.oracle.approvalIntent({handle, label: "approved", selectedAccounts: [{coin: provider, address}]});
                session.oracle.acceptConsent({...consentProcess, handle, label: "approved"});
                state = structuredClone(state);
                state.context = context;
                state.revisions[provider] = 1;
                if (provider === "ethereum") { state.ethereum.address = address; }
                else { state.solana = {publicKey: address}; }
                session.browser.focus(tab.id);
                await session.scheduler.until(() => session.browser.configurationReady(tab.id, state));
                if (context === disconnected.context) { session.check(); }
                else { assert.throws(() => session.check(), error => error.invariant === "replay"); }
            } finally { session.browser.close(); }
        }
    }
});

test("a new document cannot use an account from inside a known revocation gap", async () => {
    for (const provider of ["ethereum", "solana"]) {
        const addresses = provider === "ethereum" ? ["0x" + "1".repeat(40), "0x" + "2".repeat(40)] :
            [2, 3].map(value => Keypair.fromSeed(Buffer.alloc(32, value)).publicKey.toBase58());
        const state = (revision, address) => ({...disconnected,
            revisions: {ethereum: provider === "ethereum" ? revision : 0, solana: provider === "solana" ? revision : 0},
            ethereum: {address: provider === "ethereum" ? address || "" : "", chainId: "0x1"},
            solana: provider === "solana" && address ? {publicKey: address} : null});
        for (const historicalRevision of [1, 3]) {
            const current = state(1, addresses[0]);
            const session = await configurationSession(current, current);
            session.browser.onSettlement = operation => session.observeSettlement(operation);
            const native = session.browser.native;
            session.browser.native = async message => message.subject ? native(message) : {
                id: message.id, state: current, response: {id: message.id, name: message.name, provider, kind: "result",
                    result: provider === "ethereum" ? [current.ethereum.address] : {publicKey: current.solana.publicKey}, approvalCommitted: true},
            };
            const first = session.tabs[0];
            try {
                session.oracle.revoke({profileIdentifier: null, configurationKey: "https://one.example", provider, account: addresses[0]});
                Object.assign(current, state(2, null));
                session.browser.focus(first.id);
                await session.pumpUntil(() => session.browser.configurationReady(first.id, current));
                const handle = {id: 3, token: "replacement-account", profileIdentifier: null};
                session.oracle.register({handle, configurationKey: "https://one.example", provider,
                    name: provider === "ethereum" ? "requestAccounts" : "connect"});
                session.oracle.approvalIntent({handle, label: "replacement", selectedAccounts: [{coin: provider, address: addresses[1]}]});
                session.oracle.acceptConsent({...consentProcess, handle, label: "replacement"});
                Object.assign(current, state(4, addresses[1]));
                session.browser.focus(first.id);
                await session.pumpUntil(() => session.browser.configurationReady(first.id, current));
                Object.assign(current, state(historicalRevision, addresses[0]));
                const second = session.browser.openTab({url: "https://one.example/second"});
                await session.scheduler.until(() => session.browser.configurationReady(second.id, current));
                const operation = session.browser.request(second.id, provider, {method: provider === "ethereum" ? "eth_requestAccounts" : "connect"});
                if (historicalRevision === 3) {
                    await assert.rejects(session.pumpUntil(() => operation.status !== "pending"), error => error.invariant === "replay");
                } else {
                    await session.pumpUntil(() => operation.status !== "pending");
                    assert.equal(operation.status, "fulfilled");
                    session.check();
                }
            } finally { session.browser.close(); }
        }
    }
});

test("equal network revisions cannot give two documents different chains", async () => {
    const current = {...disconnected, revisions: {ethereum: 1, solana: 0},
        ethereum: {address: "0x" + "1".repeat(40), chainId: "0x1"}};
    const session = await configurationSession(current, current);
    session.browser.onSettlement = operation => session.observeSettlement(operation);
    try {
        current.revisions.ethereum = 2;
        current.ethereum.chainId = "0xa";
        session.browser.focus(session.tabs[0].id);
        await session.pumpUntil(() => session.browser.configurationReady(session.tabs[0].id, current));
        current.ethereum.chainId = "0x539";
        const second = session.browser.openTab({url: "https://one.example/second"});
        await session.scheduler.until(() => session.browser.configurationReady(second.id, current));
        const operation = session.browser.request(second.id, "ethereum", {method: "eth_chainId"});
        await assert.rejects(session.pumpUntil(() => operation.status !== "pending"), error => error.invariant === "replay");
    } finally { session.browser.close(); }
});

test("known-success connection setup waits for a sibling document to observe the current grant", async () => {
    const initial = structuredClone(disconnected);
    const granted = {...initial, revisions: {ethereum: 1, solana: 0},
        ethereum: {address: "0x" + "1".repeat(40), chainId: "0x1"}};
    const session = await configurationSession(initial, granted);
    try {
        const sibling = session.browser.openTab({url: "https://one.example/second"});
        session.tabs.push(sibling);
        await session.pumpUntil(() => session.browser.configurationReady(sibling.id, initial));
        const handle = {id: 1, token: "grant", profileIdentifier: null};
        session.oracle.register({handle, configurationKey: "https://one.example", provider: "ethereum", name: "requestAccounts"});
        session.oracle.approvalIntent({handle, label: "first-grant", selectedAccounts: [{coin: "ethereum", address: granted.ethereum.address}]});
        session.oracle.acceptConsent({...consentProcess, handle, label: "first-grant"});
        const authority = [];
        session.browser.native = message => {
            if (message.subject === "getLatestConfiguration") { return {id: message.id, state: granted}; }
            if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
            assert.equal(message.name, "requestAccounts");
            authority.push(message.authority.revisions);
            return {id: message.id, state: granted, response: {id: message.id, name: message.name,
                provider: "ethereum", kind: "result", result: [granted.ethereum.address], approvalCommitted: false}};
        };
        session.browser.focus(session.tabs[0].id);
        await session.pumpUntil(() => session.browser.configurationReady(session.tabs[0].id, granted));
        assert.equal(session.browser.configurationReady(sibling.id, granted), false);
        session.inspect = async () => [];
        const operation = await session.connect(1, "ethereum");
        assert.deepEqual(operation.result, [granted.ethereum.address]);
        assert.deepEqual(authority, [granted.revisions]);
    } finally { session.browser.close(); }
});

test("refresh retries typed temporary unavailability while pumping cleanup and advancing the clock", async () => {
    for (const unavailableReads of [1, 2]) {
        const session = await configurationSession(disconnected, disconnected);
        const bridge = session.child("bridge");
        const command = bridge.command;
        const reads = [], timeouts = [];
        const startedAt = session.scheduler.monotonic;
        let cleanupCompleted = false;
        bridge.command = async (operation, payload, options) => {
            if (operation !== "native") { return command(operation, payload); }
            reads.push(session.scheduler.monotonic - startedAt);
            timeouts.push(options.timeout);
            if (reads.length === 1) { session.scheduler.schedule(() => { cleanupCompleted = true; }, 0, "cleanup", "native-gate"); }
            else { assert.equal(cleanupCompleted, true); }
            return reads.length <= unavailableReads ? {id: payload.message.id, unavailable: true} : {id: payload.message.id, state: disconnected};
        };
        try {
            await session.refreshTab(0);
            assert.deepEqual(reads, unavailableReads === 1 ? [0, 1000] : [0, 1000, 6000]);
            assert.ok(timeouts.every(value => value > 0 && value <= session.options.timeout));
            assert.ok(timeouts.every((value, index) => index === 0 || value <= timeouts[index - 1]));
            session.check();
        } finally { session.browser.close(); }
    }
});

test("refresh cannot replace persistent native unavailability with cached provider state", async () => {
    const session = await configurationSession(disconnected, disconnected);
    const bridge = session.child("bridge");
    const command = bridge.command;
    let reads = 0;
    bridge.command = async (operation, payload) => {
        if (operation !== "native") { return command(operation, payload); }
        reads += 1;
        return {id: payload.message.id, unavailable: true};
    };
    try {
        await assert.rejects(session.refreshTab(0), error => error.invariant === "progress" && error.details.reply.unavailable === true);
        assert.equal(reads, 3);
        assert.equal(session.scheduler.monotonic, 6000);
    } finally { session.browser.close(); }
});

test("configuration retries share one wall-clock watchdog", async t => {
    const session = await configurationSession(disconnected, disconnected);
    let now = 0, reads = 0;
    const clock = t.mock.method(performance, "now", () => now);
    session.child("bridge").command = async (_operation, payload, options) => {
        reads += 1;
        assert.equal(options.timeout, session.options.timeout);
        return {id: payload.message.id, unavailable: true};
    };
    session.advance = async () => { now = session.options.timeout; };
    try {
        await assert.rejects(session.refreshTab(0), error => error.invariant === "watchdog");
        assert.equal(reads, 1);
    } finally { clock.mock.restore(); session.browser.close(); }
});

test("configuration refresh does not retry malformed replies or unrelated native failures", async () => {
    for (const reply of [null, {}, {id: 1}, {id: 1, unavailable: false}, {id: 2, unavailable: true},
        {id: 1, unavailable: true, state: null}, {id: 1, unavailable: true, state: disconnected},
        {id: 2, state: disconnected}, {id: 1, unavailable: true, unexpected: true}]) {
        const session = await configurationSession(disconnected, disconnected);
        let reads = 0;
        session.child("bridge").command = async () => { reads += 1; return reply; };
        try {
            await assert.rejects(session.refreshTab(0), error => error.invariant === "progress");
            assert.equal(reads, 1);
            assert.equal(session.scheduler.monotonic, 0);
        } finally { session.browser.close(); }
    }
    const session = await configurationSession(disconnected, disconnected);
    const failure = Object.assign(new Error("Unexpected native failure"), {native: true});
    session.child("bridge").command = async () => { throw failure; };
    try { await assert.rejects(session.refreshTab(0), error => error === failure); }
    finally { session.browser.close(); }
});

test("refresh rejects stale provider values at the authoritative native revision", async () => {
    const firstKey = Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58();
    const secondKey = Keypair.fromSeed(Buffer.alloc(32, 3)).publicKey.toBase58();
    for (const change of ["chain", "ethereumAccount", "ethereumDisconnect", "solanaAccount", "solanaDisconnect", "solanaConnect"]) {
        const current = {...disconnected, revisions: {ethereum: 1, solana: 1},
            ethereum: {address: "0x" + "1".repeat(40), chainId: "0x1"}, solana: {publicKey: firstKey}};
        if (change === "solanaConnect") { current.solana = null; }
        const authoritative = structuredClone(current);
        if (change === "chain") { authoritative.ethereum.chainId = "0x539"; }
        if (change === "ethereumAccount") { authoritative.ethereum.address = "0x" + "2".repeat(40); }
        if (change === "ethereumDisconnect") { authoritative.ethereum.address = ""; }
        if (change === "solanaAccount") { authoritative.solana.publicKey = secondKey; }
        if (change === "solanaDisconnect") { authoritative.solana = null; }
        if (change === "solanaConnect") { authoritative.solana = {publicKey: firstKey}; }
        const session = await configurationSession(current, authoritative);
        try {
            session.options.timeout = 40;
            await assert.rejects(session.refreshTab(0), error => error.invariant === "watchdog", change);
        } finally { session.browser.close(); }
    }
});

test("refresh permits provider values from a newer native revision", async () => {
    const current = {...disconnected, revisions: {ethereum: 2, solana: 2},
        ethereum: {address: "0x" + "1".repeat(40), chainId: "0x539"},
        solana: {publicKey: Keypair.fromSeed(Buffer.alloc(32, 2)).publicKey.toBase58()}};
    const authoritative = {...disconnected, revisions: {ethereum: 1, solana: 1}};
    const session = await configurationSession(current, authoritative);
    try {
        await session.refreshTab(0);
        session.check();
    } finally { session.browser.close(); }
});

test("native account choices are explicit descriptors and match the recorded user intent", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const request = {handle, configurationKey: "https://one.example", provider: "unknown", name: "switchAccount", presentation: "review", revision: 2};
    session.oracle.register(request);
    session.snapshots.set(null, {accounts: [{walletID: "ethereum-wallet", coin: "ethereum", address: "0xAB", path: "eth-path"},
        {walletID: "solana-wallet", coin: "solana", address: "selected-solana", path: "sol-path"}]});
    let issued;
    session.children.set("approval", {command: async (name, payload) => { issued = {name, payload}; }});
    await session.decide({}, "approve", request);
    assert.deepEqual(issued.payload.selectedAccounts, [{walletId: "ethereum-wallet", coin: "ethereum", address: "0xAB", derivationPath: "eth-path"},
        {walletId: "solana-wallet", coin: "solana", address: "selected-solana", derivationPath: "sol-path"}]);
    assert.equal(issued.payload.accounts, undefined);
    assert.deepEqual([...session.oracle.approvals.values()][0].grantAccounts, {ethereum: "0xab", solana: "selected-solana"});
});

test("Solana broadcast endpoint expectations preserve the explicitly approved cluster", async () => {
    const handle = {id: 1, token: "request", profileIdentifier: null};
    for (const mode of ["popup", "native"]) {
        const session = new LifecycleSession({seed: 1, mode});
        const request = {handle, configurationKey: "https://one.example", provider: "solana", name: "signAndSendTransaction",
            presentation: "review", revision: 1};
        const admitted = {provider: "solana", name: request.name};
        session.nativeRequests.set(handleKey(handle), admitted);
        session.oracle.register(request);
        if (mode === "popup") {
            const review = {kind: "signMessage", reviewToken: "review"};
            const payload = {cluster: "testnet"};
            session.popupApprovals.set("popup", {handle, review, payload});
            session.observeNativeMessage({profileIdentifier: null, owner: "popup", message: {subject: "approveRequest", id: handle.id,
                requestToken: handle.token, reviewToken: review.reviewToken, payload}});
        } else {
            session.children.set("approval", {command: async () => {}});
            await session.decide({}, "approve", request);
        }
        assert.equal(admitted.reviewedCluster, mode === "popup" ? "testnet" : "devnet");
    }
});

const ethereumTransaction = {
    from: "0x9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f", to: "0x3535353535353535353535353535353535353535",
    chainId: "0x1", nonce: "0x9", gas: "0x5208", gasPrice: "0x4a817c800", value: "0xde0b6b3a7640000", input: "0x",
};
const ethereumSigned = Buffer.from("f86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83", "hex");
const ethereumHash = "0x" + Buffer.from(keccak_256(ethereumSigned)).toString("hex");

async function admittedBrowserRequest(provider, payload, state, mutate, {navigateBeforeAdmission = false} = {}) {
    const session = new LifecycleSession({seed: 1, mode: "native", timeout: 1000});
    let admissionFailure;
    session.browser = new BrowserLifecycle({scheduler: session.scheduler, onNative: event => session.observeNativeMessage(event), native: async message => {
        if (message.subject === "getLatestConfiguration") { return {id: message.id, state}; }
        if (message.subject === "getRecoveryRequests") { return idleRecovery(message); }
        assert.equal(message.subject, undefined);
        const handle = {id: message.id, token: "123e4567-e89b-42d3-a456-426614174001", profileIdentifier: null};
        if (navigateBeforeAdmission) { session.browser.navigate(tab.id, "https://other.example/page"); }
        try {
            await session.nativeEvent({event: "admission", details: {handle, enqueueAttempt: message.enqueueAttempt,
                configurationKey: message.configurationKey, provider: message.provider, name: message.name, payloadDigest: "native-digest"}},
            {epoch: "bridge-1", role: "bridge"});
        } catch (error) { admissionFailure = error; throw error; }
        return new Promise(() => {});
    }});
    const tab = session.browser.openTab({url: "https://one.example/page"});
    session.tabs = [tab];
    await session.scheduler.until(() => session.browser.configurationReady(tab.id, state));
    const runtime = tab.profile.worker.context.browser.runtime;
    const send = runtime.sendNativeMessage;
    runtime.sendNativeMessage = (application, value) => {
        const message = structuredClone(value);
        if (!message.subject) { mutate?.(message); }
        return send(application, message);
    };
    const operation = session.browser.request(tab.id, provider, payload);
    await session.scheduler.until(() => operation.handle || admissionFailure);
    if (admissionFailure) { session.browser.close(); throw admissionFailure; }
    session.browser.check();
    return {session, operation};
}

test("a historical native replay with a dropped acknowledgement preserves the replacement transfer receipt", async () => {
    const address = ethereumTransaction.from;
    const state = {...disconnected, ethereumNonceEpoch: "b".repeat(64), ethereum: {address, chainId: "0x1"}};
    const {session, operation} = await admittedBrowserRequest("ethereum", {method: "eth_sendTransaction", params: [ethereumTransaction]}, state);
    try {
        const {browser, oracle, scheduler} = session;
        const original = operation.handle;
        const replacement = {...original, token: "123e4567-e89b-42d3-a456-426614174000"};
        const {message} = [...session.admissions.values()][0];
        const details = {handle: original, enqueueAttempt: message.enqueueAttempt, configurationKey: message.configurationKey,
            name: message.name, provider: message.provider, payloadDigest: "native-digest"};
        const authorize = (handle, epoch) => {
            const claim = {handle, epoch, role: "approval", claimID: "claim-" + epoch, executionID: "execution-" + epoch};
            oracle.approvalIntent({handle, label: epoch});
            oracle.acceptConsent({...claim, label: epoch});
            oracle.authorized(claim);
            return claim;
        };
        const first = authorize(original, "approval-1");
        oracle.processExited(first.epoch);
        oracle.observeAdmissionRollback({...details, admissionDeadline: message.admissionDeadline, claimID: first.claimID,
            admissionAbsent: true, ownerHeld: false, phase: "reserved"});

        const terminal = deferred();
        let polled, replayObserved = false;
        browser.native = async request => {
            if (request.subject === "pollResponse") { polled = request; return terminal.promise; }
            if (request.subject === "acknowledgeResponse") { return {id: request.id, acknowledged: true}; }
            if (request.subject === "getLatestConfiguration") { return {id: request.id, state}; }
            if (request.subject === "getRecoveryRequests") { return idleRecovery(request); }
            assert.equal(request.subject, undefined);
            const historicalReplay = polled !== undefined;
            const handle = historicalReplay ? original : replacement;
            await session.nativeEvent({event: "admission", details: {...details, handle, terminalReplay: historicalReplay}},
                {role: "bridge", epoch: "bridge-1"});
            if (historicalReplay) { replayObserved = true; }
            return {id: handle.id, requestToken: handle.token, approvalRequired: false, admissionKind: historicalReplay ? "replay" : "new", state};
        };
        await scheduler.until(() => polled, {advance: true});
        assert.equal(polled.requestToken, replacement.token);
        const claim = authorize(replacement, "approval-2");
        const slot = session.verifySigning({handle: replacement, signedTransaction: ethereumSigned.toString("hex"),
            encoding: "hex", transactionID: ethereumHash});
        oracle.observePreflightNonce({...claim, nonceApproval: claim.epoch}, slot);
        enterNonceClaim(oracle, claim, slot);
        oracle.signed(claim, slot);
        session.ledger = {events: [{type: "rpc.accepted", handle: replacement, transactionID: ethereumHash}]};

        browser.addFault({channel: "native", subject: message.name, phase: "reply", action: "drop"});
        void session.tabs[0].profile.worker.context.browser.runtime.sendNativeMessage("wallet", message);
        await scheduler.drain();
        assert.equal(replayObserved, true);
        assert.equal(browser.faults.length, 0);
        assert.deepEqual(operation.handle, replacement);

        browser.onSettlement = settled => session.observeSettlement(settled);
        terminal.resolve({id: polled.id, state, response: {id: polled.id, provider: "ethereum", name: message.name,
            kind: "result", approvalCommitted: true, result: ethereumHash}});
        await scheduler.until(() => operation.status !== "pending");
        browser.check();
        assert.equal(operation.result, ethereumHash);
        assert.ok(session.coverage.has("crypto:ethereum:broadcast"));
    } finally { session.browser.close(); }
});

test("native admission cannot change a public signing method or provider after document retirement", async () => {
    const address = "0x" + "1".repeat(40);
    const state = {...disconnected, revisions: {ethereum: 1, solana: 0}, ethereum: {address, chainId: "0x1"}};
    for (const navigateBeforeAdmission of [false, true]) {
        for (const change of ["typedData", "provider", "manualSwitch"]) {
            await assert.rejects(admittedBrowserRequest("ethereum", {method: "personal_sign", params: ["0x010203", address]}, state,
                message => {
                    if (change === "typedData") { message.name = "signTypedMessage"; message.body.object = {raw: "{}"}; }
                    if (change === "provider") { message.provider = "solana"; message.name = "signMessage"; }
                    if (change === "manualSwitch") { message.provider = "unknown"; message.name = "switchAccount"; }
                }, {navigateBeforeAdmission}), error => error.invariant === "isolation");
        }
    }
});

test("native signing admission requires a matching request transport", async () => {
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const message = {id: 1, provider: "ethereum", name: "signPersonalMessage", configurationKey: "https://one.example"};
    for (const wireKind of [undefined, "rpc", "disconnect"]) {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        const operation = wireKind ? {provider: "ethereum", payload: {method: "personal_sign"}, wireKind} : undefined;
        session.admissions.set("attempt", {message, profileIdentifier: null, operation});
        await assert.rejects(session.nativeEvent({event: "admission", details: {...message, handle, enqueueAttempt: "attempt"}},
            {epoch: "bridge-1", role: "bridge"}), error => error.invariant === "isolation");
    }
});

test("Ethereum broadcast assertions retain the public transaction across worker payload substitution", async () => {
    for (const changed of [false, true]) {
        const transaction = {...ethereumTransaction, value: changed ? "0x1" : ethereumTransaction.value};
        const state = {...disconnected, revisions: {ethereum: 1, solana: 0}, ethereum: {address: transaction.from, chainId: "0x1"},
            ethereumNonceEpoch: "b".repeat(64)};
        const {session, operation} = await admittedBrowserRequest("ethereum", {method: "eth_sendTransaction", params: [transaction]}, state,
            message => { message.body.object.value = ethereumTransaction.value; });
        try {
            const request = session.nativeRequests.get(handleKey(operation.handle));
            assert.deepEqual(request.expectedBody.object, transaction);
            assert.equal(request.body.object.value, ethereumTransaction.value);
            assert.equal(request.body.object.data, transaction.input);
            assert.equal(Object.hasOwn(request.body.object, "input"), false);
            assert.equal(Object.hasOwn(request.body.object, "nonce"), false);
            const verify = () => session.verifySigning({handle: operation.handle, signedTransaction: ethereumSigned.toString("hex"), encoding: "hex", transactionID: ethereumHash});
            if (changed) { assert.throws(verify, error => error.invariant === "payload"); }
            else { verify(); }
        } finally { session.browser.close(); }
    }
});

test("native approval keeps the displayed nonce and only accepts automatic selection without a nonce edit", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const request = {handle, configurationKey: "https://one.example", provider: "ethereum", name: "signTransaction",
        presentation: "review", revision: 2, reviewedNonce: "9", manualNonce: "9"};
    const expectedBody = {object: {...ethereumTransaction, nonce: "0x0"}};
    session.nativeRequests.set(handleKey(handle), {expectedBody});
    session.oracle.register(request);
    let issued;
    session.children.set("approval", {command: async (_name, payload) => { issued = payload; }});
    await assert.rejects(session.decide({}, "approve", request), error => error.invariant === "consent");
    delete request.manualNonce;
    await session.decide({}, "approve", request);
    assert.equal(issued.reviewedNonce, "9");
    assert.equal(issued.manualNonce, undefined);
    assert.equal(session.oracle.approvals.get(issued.saveAs).manualNonce, undefined);
    assert.deepEqual(session.nativeRequests.get(handleKey(handle)).reviewedBody.object, ethereumTransaction);
    assert.equal(expectedBody.object.nonce, "0x0");
});

test("only a matching popup nonce edit acknowledged by the authority authorizes a manual replacement", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const request = {};
    session.nativeRequests.set(handleKey(handle), request);
    const review = (reviewToken, manualNonce) => ({kind: "sendTransaction", reviewToken, manualNonce, editor: {nonce: manualNonce ?? "0"}});
    for (const [reviewToken, transactionID] of [["review", "original"], ["refreshed", "original"], ["rebuilt", "fresh"]]) {
        session.observePopupNonceReview({handle, transactionID, reviewToken});
    }
    const message = {subject: "applyTransactionEdits", id: 1, requestToken: handle.token, reviewToken: "review",
        payload: {mode: "custom", nonce: "7"}};
    const observe = () => session.observeNativeMessage({owner: "popup", profileIdentifier: null, message});
    assert.throws(observe, error => error.invariant === "consent");
    session.popupNonceEdits.set("popup", {handle, token: "review", value: "7"});
    delete message.payload.nonce;
    assert.throws(observe, error => error.invariant === "consent");
    message.payload.nonce = "7";
    for (const [value, reply, expected] of [["8", {status: "ok"}, undefined], ["7", {status: "ignored"}, undefined],
        ["7", {status: "ok", editsError: true}, undefined], ["7", {status: "ok"}, "7"]]) {
        session.popupNonceEdits.set("popup", {handle, token: "review", value});
        if (value !== message.payload.nonce) { assert.throws(observe, error => error.invariant === "consent"); continue; }
        session.children.set("bridge", {command: async () => reply});
        await session.sendNative(message, null, observe());
        assert.equal(request.nonceEdits?.get("original"), expected);
    }
    assert.equal(session.popupApprovalNonce(handle, review("refreshed", "7")), "7");
    assert.throws(() => session.popupApprovalNonce(handle, review("refreshed")), error => error.invariant === "consent");
    assert.equal(session.popupApprovalNonce(handle, review("rebuilt")), undefined);
    assert.throws(() => session.popupApprovalNonce(handle, review("rebuilt", "7")), error => error.invariant === "consent");
    message.payload = {mode: "resetNonce"};
    assert.throws(observe, error => error.invariant === "consent");
    session.popupNonceEdits.set("popup", {handle, token: "review", value: undefined});
    await session.sendNative(message, null, observe());
    assert.equal(session.popupApprovalNonce(handle, review("refreshed")), undefined);
    assert.throws(() => session.popupApprovalNonce(handle, review("refreshed", "7")), error => error.invariant === "consent");
});

test("a rebuilt popup restores only the latest published nonce claim for its review context", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    session.ledger = {append() {}};
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const request = {expectedBody: {object: {}}, nonceEdits: new Map()};
    session.nativeRequests.set(handleKey(handle), request);
    session.oracle.register({handle, provider: "ethereum", name: "signTransaction"});
    const child = {role: "bridge", epoch: "bridge-1"};
    const event = (boundary, fields) => session.nativeEvent({event: "observation", details: {handle, boundary, ...fields}}, child);
    let serial = 0;
    const render = (restoredNonce, scope = {}) => event("ethereum.popupReview", {transactionID: String(++serial),
        reviewToken: "token-" + serial, restoredNonce, catalog: "catalog", network: ["chain"], ...scope});
    const blocked = error => error.invariant === "consent";
    await render();
    const press = manualNonce => {
        const label = "approve-" + serial;
        const reviewToken = "token-" + serial;
        const review = {kind: "sendTransaction", reviewToken, manualNonce, editor: {nonce: manualNonce ?? "0", gasPriceGwei: "1"}};
        request.nonceEdits.set(String(serial), manualNonce);
        session.oracle.approvalIntent({handle, label, manualNonce: session.popupApprovalNonce(handle, review), popupReviewToken: reviewToken});
        session.popupApprovals.set("popup", {handle, label, review, payload: {}});
        const message = {subject: "approveRequest", id: handle.id, requestToken: handle.token, reviewToken, payload: {}};
        const observation = session.observeNativeMessage({owner: "popup", profileIdentifier: null, message});
        return {approvalLabel: observation.popupApprovalLabel, claimID: "claim-" + serial, message, observation};
    };
    const publish = (approval, nonce, draft = true) => event("ethereum.popupNonceClaim", {approvalLabel: approval.approvalLabel,
        claimID: approval.claimID, manualNonce: nonce, draftClaimID: draft && nonce != null ? approval.claimID : null});
    const confirm = (approval, nonce) => event("ethereum.popupNonceConfirmed", {claimID: approval.claimID, manualNonce: nonce, draftClaimID: null});
    const release = (approval, nonceDisposition, manualNonce, draftClaimID = null, writer = child) =>
        session.nativeEvent({event: "observation", details: {boundary: "ethereum.popupClaimReleased", handle,
            claimID: approval.claimID, nonceDisposition, manualNonce, draftClaimID}}, writer);
    const permit = approval => ({handle, label: approval.approvalLabel, claimID: approval.claimID, executionID: "permit-" + approval.claimID});
    const consent = approval => session.nativeEvent({event: "consent", details: permit(approval)}, child);
    const authorize = approval => session.nativeEvent({event: "checkpoint", details: {...permit(approval), name: "authorize.after"}}, child);

    const dropped = press("7");
    await assert.rejects(render("7"), blocked);
    session.children.set("bridge", {command: async (_, args) => {
        assert.equal(args.popupApprovalLabel, dropped.approvalLabel);
        return {status: "ignored"};
    }});
    await session.sendNative(dropped.message, null, dropped.observation);
    await assert.rejects(render("7"), blocked);

    await render();
    const first = press("7");
    await publish(first, "0x7");
    await render("7");
    await render(undefined, {catalog: "changed"});
    await render(undefined, {network: ["other"]});
    await confirm(first, "0x7");
    await release(first, "confirmed", "0x7");
    await assert.rejects(consent(first), blocked);
    await assert.rejects(authorize(first), blocked);
    await render("7", {catalog: "changed"});

    const cancelled = press("9");
    await publish(cancelled, "0x9");
    await release(cancelled, "restored", "0x7");
    await assert.rejects(consent(cancelled), blocked);
    await assert.rejects(authorize(cancelled), blocked);
    await assert.rejects(render("9"), blocked);
    await render("7");
    const abandoned = press("9");
    await publish(abandoned, "0x9");
    await release(abandoned, "preserved", "0x9", abandoned.claimID, {role: "approval", epoch: "approval-1"});
    await assert.rejects(consent(abandoned), blocked);
    await render(undefined, {catalog: "changed"});
    await render("9");
    const second = press("9");
    await publish(second, "0x9");
    await confirm(second, "0x9");
    await consent(second);
    await authorize(second);
    await assert.rejects(release(second, "restored", "0x7"), blocked);
    await release(second, "preserved", "0x9");
    await assert.rejects(authorize(second), blocked);
    await assert.rejects(render("7"), blocked);
    await render("9");
    const reset = press(undefined);
    await publish(reset, null);
    await confirm(reset, null);
    child.epoch = "bridge-2";
    await assert.rejects(render("9"), blocked);
    await assert.rejects(render("7"), blocked);
    await render();
});

test("popup review preserves approved fees and nonce across repeated native admissions", async () => {
    const session = new LifecycleSession({seed: 1, mode: "popup"});
    const handle = {id: 1, token: "request", profileIdentifier: null};
    const expectedBody = {address: ethereumTransaction.from, chainId: "0x1", object: {...ethereumTransaction, nonce: "0x0", gasPrice: "0x1"}};
    const message = {id: handle.id, provider: "ethereum", name: "signTransaction", configurationKey: "https://one.example",
        body: {...expectedBody, object: {...expectedBody.object, value: "0x2"}}};
    session.admissions.set("attempt", {message, profileIdentifier: null, operation: {requestBody: expectedBody,
        provider: "ethereum", payload: {method: "eth_sendTransaction"}, wireKind: "request"}});
    const event = {event: "admission", details: {handle, enqueueAttempt: "attempt", configurationKey: message.configurationKey,
        provider: message.provider, name: message.name, payloadDigest: "payload"}};
    const child = {epoch: "bridge-1", role: "bridge"};
    await session.nativeEvent(event, child);
    const review = {kind: "sendTransaction", reviewToken: "review", editor: {nonce: "9", usesEIP1559: false, gasPriceGwei: "20"}};
    session.popupApprovals.set("popup", {handle, review, payload: {}});
    session.observeNativeMessage({profileIdentifier: null, owner: "popup", message: {subject: "approveRequest", id: handle.id,
        requestToken: handle.token, reviewToken: review.reviewToken, payload: {}}});
    const signed = {handle, signedTransaction: ethereumSigned.toString("hex"), encoding: "hex", transactionID: ethereumHash};
    assert.deepEqual(session.verifySigning(signed), {chainId: 1n, address: ethereumTransaction.from, nonce: 9n});
    const reviewedBody = structuredClone(session.nativeRequests.get(handleKey(handle)).reviewedBody);
    await session.nativeEvent(event, child);
    session.verifySigning(signed);
    assert.deepEqual(session.nativeRequests.get(handleKey(handle)).reviewedBody, reviewedBody);
    assert.strictEqual(session.nativeRequests.get(handleKey(handle)).expectedBody, expectedBody);
    assert.equal(expectedBody.object.nonce, "0x0");
    assert.equal(expectedBody.object.gasPrice, "0x1");
});

test("Ethereum signer checkpoints check the original message and account after document retirement", async () => {
    const keys = [Buffer.alloc(32, 2), Buffer.alloc(32, 3)];
    const addresses = keys.map(key => "0x" + Buffer.from(keccak_256(secp256k1.getPublicKey(key, false).subarray(1))).subarray(12).toString("hex"));
    for (const change of ["none", "message", "account", "missing"]) {
        const state = {...disconnected, revisions: {ethereum: 1, solana: 0}, ethereum: {address: addresses[0], chainId: "0x1"}};
        const {session, operation} = await admittedBrowserRequest("ethereum", {method: "personal_sign", params: ["0x010203", addresses[0]]}, state,
            message => {
                if (change === "message") { message.body.object.data = "0x090909"; }
                if (change === "account") { message.body.address = addresses[1]; }
            });
        try {
            const request = session.nativeRequests.get(handleKey(operation.handle));
            const bytes = Buffer.from(request.body.object.data.slice(2), "hex");
            const signed = secp256k1.sign(keccak_256(Buffer.concat([Buffer.from(`\x19Ethereum Signed Message:\n${bytes.length}`), bytes])), keys[change === "account" ? 1 : 0]);
            const signature = "0x" + Buffer.concat([signed.toCompactRawBytes(), Buffer.from([signed.recovery + 27])]).toString("hex");
            session.browser.navigate(operation.tab, "https://other.example/page");
            assert.equal(operation.status, "abandoned");
            if (change === "missing") { delete request.expectedBody; }
            const verify = () => session.verifySigning({handle: operation.handle, response: {kind: "result", result: signature}});
            if (change === "none") { verify(); }
            else { assert.throws(verify, error => error.invariant === "payload"); }
        } finally { session.browser.close(); }
    }
});

test("Solana signer checkpoints check the original bytes and account after document retirement", async () => {
    const signers = [Keypair.fromSeed(Buffer.alloc(32, 2)), Keypair.fromSeed(Buffer.alloc(32, 3))];
    const address = signers[0].publicKey.toBase58();
    const transactionMessage = lamports => new Transaction({feePayer: signers[0].publicKey, recentBlockhash: "11111111111111111111111111111111"})
        .add(SystemProgram.transfer({fromPubkey: signers[0].publicKey, toPubkey: signers[0].publicKey, lamports})).serializeMessage();
    for (const method of ["signMessage", "signTransaction"]) {
        for (const change of ["none", "message", "account", "missing"]) {
            const original = method === "signMessage" ? "0x010203" : base58.encode(transactionMessage(1));
            const altered = method === "signMessage" ? "0x090909" : base58.encode(transactionMessage(2));
            const state = {...disconnected, revisions: {ethereum: 0, solana: 1}, solana: {publicKey: address}};
            const {session, operation} = await admittedBrowserRequest("solana", {method, params: {message: original}}, state,
                message => {
                    if (change === "message") { message.body.object.params.message = altered; }
                    if (change === "account") { message.body.publicKey = signers[1].publicKey.toBase58(); }
                });
            try {
                const request = session.nativeRequests.get(handleKey(operation.handle));
                const encoded = request.body.object.params.message;
                const bytes = method === "signMessage" ? Buffer.from(encoded.slice(2), "hex") : base58.decode(encoded);
                const signature = base58.encode(ed25519.sign(bytes, signers[change === "account" ? 1 : 0].secretKey.subarray(0, 32)));
                session.browser.navigate(operation.tab, "https://other.example/page");
                assert.equal(operation.status, "abandoned");
                if (change === "missing") { delete request.expectedBody; }
                const verify = () => session.verifySigning({handle: operation.handle, response: {kind: "result", result: signature}});
                if (change === "none") { verify(); }
                else { assert.throws(verify, error => error.invariant === "payload"); }
            } finally { session.browser.close(); }
        }
    }
});

test("Solana broadcasts retain normalized public transaction bytes across worker substitution", async () => {
    const signer = Keypair.fromSeed(Buffer.alloc(32, 2));
    const address = signer.publicKey.toBase58();
    const transaction = lamports => new Transaction({feePayer: signer.publicKey, recentBlockhash: "11111111111111111111111111111111"})
        .add(SystemProgram.transfer({fromPubkey: signer.publicKey, toPubkey: signer.publicKey, lamports}));
    const signed = transaction(2);
    signed.sign(signer);
    const bytes = signed.serialize();
    for (const changed of [false, true]) {
        const original = transaction(changed ? 1 : 2).serialize({requireAllSignatures: false, verifySignatures: false});
        const state = {...disconnected, revisions: {ethereum: 0, solana: 1}, solana: {publicKey: address}};
        const {session, operation} = await admittedBrowserRequest("solana", {method: "signAndSendTransaction", params: {transaction: original}}, state,
            message => { message.body.object.params.transaction = base58.encode(bytes); });
        try {
            assert.equal(session.nativeRequests.get(handleKey(operation.handle)).expectedBody.object.params.transaction, base58.encode(original));
            const verify = () => session.verifySigning({handle: operation.handle, signedTransaction: bytes.toString("base64"), transactionID: base58.encode(signed.signature)});
            if (changed) { assert.throws(verify, error => error.invariant === "payload"); }
            else { verify(); }
        } finally { session.browser.close(); }
    }
});

test("Solana public signing results must retain the approved account", () => {
    const first = Keypair.fromSeed(Buffer.alloc(32, 2)), second = Keypair.fromSeed(Buffer.alloc(32, 3));
    const message = Buffer.from([1, 2, 3]);
    for (const method of ["signMessage", "signTransaction"]) {
        for (const returned of [first, second]) {
            const session = new LifecycleSession({seed: 1, mode: "native"});
            const handle = {id: 1, token: "request", profileIdentifier: null};
            const publicKey = first.publicKey.toBase58();
            const params = {message: method === "signMessage" ? "0x010203" : base58.encode(message)};
            const body = {publicKey, object: {params}};
            session.nativeRequests.set(handleKey(handle), {provider: "solana", name: method, body, expectedBody: body});
            session.oracle.register({handle, configurationKey: "https://one.example", provider: "solana", name: method, account: publicKey});
            session.oracle.approvalIntent({handle, label: "approved"});
            session.oracle.acceptConsent({...consentProcess, handle, label: "approved"});
            const execution = {...consentProcess, handle, executionID: "execution"};
            session.oracle.execution(execution);
            session.oracle.signed(execution);
            session.verifySigning({...execution, response: {kind: "result", result: base58.encode(ed25519.sign(message, first.secretKey.subarray(0, 32)))}});
            const settle = () => session.observeSettlement({label: "result", handle, provider: "solana", profileIdentifier: null,
                url: "https://one.example/page", document: "page", currentDocument: "page", payload: {method, params}, status: "fulfilled",
                result: {publicKey: returned.publicKey.toBase58(), signature: base58.encode(ed25519.sign(message, returned.secretKey.subarray(0, 32)))}});
            if (returned === first) { settle(); }
            else { assert.throws(settle, error => error.invariant === "payload"); }
        }
    }
});

for (const kind of ["rpc", "launch"]) {
    test(`retiring a gate while ${kind} is pending discards its late release`, async () => {
        const session = new LifecycleSession({seed: 1, mode: "native"});
        let complete;
        const pending = new Promise(resolve => { complete = resolve; });
        const releases = [];
        const child = {epoch: "bridge-1", role: "bridge", gates: new Set(["pending"]),
            release: (...arguments_) => releases.push(arguments_)};
        if (kind === "rpc") { session.rpc = {respond: () => pending}; }
        else { session.children.set("approval", {ready: {identity: {}}, command: () => pending}); }
        const event = session.nativeEvent({event: kind, gate: "pending", details: {url: "bigwallet://agent/approval"}}, child);
        child.gates.delete("pending");
        session.gates.set("bridge-1:pending", {});
        await session.nativeEvent({event: "gateRetired", details: {gate: "pending"}}, child);
        complete({result: "late"});
        await event;
        assert.deepEqual(releases, []);
        assert.equal(session.gates.has("bridge-1:pending"), false);
    });
}

test("retired automatic native checkpoints cannot be released by an already queued callback", async () => {
    const session = new LifecycleSession({seed: 1, mode: "native"});
    session.ledger = {append() {}};
    const releases = [];
    const child = {epoch: "bridge-1", role: "bridge", gates: new Set(["pending"]),
        release: (...arguments_) => releases.push(arguments_)};
    await session.nativeEvent({event: "checkpoint", gate: "pending", details: {name: "authentication.before"}}, child);
    child.gates.delete("pending");
    await session.nativeEvent({event: "gateRetired", details: {gate: "pending"}}, child);
    await session.scheduler.drain();
    assert.deepEqual(releases, []);
});

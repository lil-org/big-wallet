import assert from "node:assert/strict";
import {readFile, rename} from "node:fs/promises";
import {join} from "node:path";
import vm from "node:vm";
import {nativeSiteContext} from "./browser.mjs";
import {LifecycleFailure} from "./scheduler.mjs";
import {handleKey} from "./oracle.mjs";
import {profiles} from "./scenarios.mjs";
import {assertRecoveredBroadcast, assertRecoveredOperation, persistenceRecoveryScenarios, requestProfileFile, runPersistenceRecovery} from "./persistence_recovery.mjs";

const persistenceStages = ["write", "fileSync", "rename", "directorySync", "finalSync"];
const semanticStages = ["admission.after", "claim.after", "authorize.after", "signer.before", "signer.after",
    "broadcast.prepared", "broadcast.dispatch", "rpc.received", "rpc.accepted", "completion.after", "delivery.after", "acknowledgement.after"];

export function mandatoryScenarios(mode, seed = 1) {
    const cases = [
        {kind: "success"}, {kind: "competition"}, {kind: "networkInsertionContention"}, {kind: "consentReplay"}, {kind: "revocationCrash"},
        {kind: "authenticationCancellation"}, {kind: "revocationBeforeSigning"}, {kind: "admissionRollback", provider: "ethereum"},
        ...(mode === "native" ? [{kind: "retryRequiredFocus"}, {kind: "chainSwitchAuthentication"}, {kind: "manualSwitchCoalescing"},
            {kind: "signingReservationContention", provider: "ethereum"}] : []),
        ...(mode === "popup" ? [{kind: "editedReview"}, {kind: "abandonedPopupReview"}, {kind: "walletReconciliationAfterClockJump"},
            {kind: "contenderDuringBroadcast"}] : []),
    ];
    for (const provider of ["ethereum", "solana"]) {
        cases.push(...persistenceRecoveryScenarios(provider));
        for (const side of ["before", "after"]) {
            cases.push({kind: "grantPublicationCrash", provider, checkpoint: `persistence.rename.${side}`});
        }
        for (const checkpoint of [...semanticStages, ...(mode === "native" ? ["receipt.after"] : [])]) {
            cases.push({kind: "crash", provider, checkpoint});
        }
        for (const stage of persistenceStages) {
            for (const side of ["before", "after"]) {
                cases.push({kind: "crash", provider, checkpoint: `persistence.${stage}.${side}`,
                    operation: "broadcast.prepare", ...(stage === "write" && side === "after" ? {partialWriteBytes: 17} : {})});
            }
        }
        for (const operation of ["claim", "completion", "acknowledgement"]) {
            for (const side of ["before", "after"]) {
                cases.push({kind: "crash", provider, checkpoint: `persistence.rename.${side}`, operation});
            }
        }
    }
    return cases.map(mandatory => ({version: 1, seed, mode, actions: [], mandatory}));
}

export function mandatoryName(scenario) {
    const value = scenario.mandatory;
    return [scenario.mode, value.kind, value.provider, value.failure, value.operation, value.checkpoint].filter(Boolean).join("/");
}

export function validateMandatoryScenario(scenario) {
    if (scenario?.version !== 1 || !Number.isInteger(scenario.seed) || scenario.seed < 0 || scenario.seed > 0xffffffff ||
        !["native", "popup"].includes(scenario.mode) || !Array.isArray(scenario.actions) || scenario.actions.length) {
        throw new Error("Invalid mandatory approval scenario");
    }
    const known = mandatoryScenarios(scenario.mode, scenario.seed).some(candidate =>
        JSON.stringify(candidate.mandatory) === JSON.stringify(scenario.mandatory));
    if (!known) { throw new Error("Unknown mandatory approval scenario"); }
    return scenario;
}

function countEffects(session) {
    return {
        signing: session.ledger.events.filter(event => event.type === "checkpoint" && event.name === "signer.before").length,
        submissions: session.ledger.events.filter(event => event.type === "rpc.received").length,
        accepted: session.ledger.events.filter(event => event.type === "rpc.accepted").length,
    };
}

export async function awaitReview(session, provider, {tab = 0, name} = {}) {
    const deadline = performance.now() + session.options.timeout;
    while (performance.now() < deadline) {
        await session.pump();
        const requests = await session.inspect();
        const request = requests.find(value => value.provider === provider &&
            value.handle.profileIdentifier === session.tabs[tab].profile.id &&
            (!name || value.name === name) && !["responded", "completed"].includes(value.phase));
        if (request) {
            if (session.mode === "native" && request.presentation === "review") { return request; }
            if (session.mode === "popup") {
                const {profileIdentifier} = request.handle;
                await session.browser.openPopup(profileIdentifier);
                await session.pump();
                const state = session.browser.popupState(profileIdentifier);
                const popup = session.browser.profile(profileIdentifier).popup;
                const current = session.browser.popupRequest(profileIdentifier);
                if (current?.id === request.handle.id && current.requestToken === request.handle.token &&
                    state?.actions.includes("approve") && session.browser.popupPrimaryAction(profileIdentifier) === "approve" &&
                    (!popup.harness.get("button-approve").disabled || state.review?.requiresClusterSelection ||
                        session.popupAccountChoice(profileIdentifier, state.review) ||
                        session.popupNetworkChoice(profileIdentifier, state.review))) { return request; }
                await session.decide({}, "retry", request);
            }
        }
        await session.advance(250);
    }
    throw new LifecycleFailure("coverage", "Required approval did not become reviewable", {provider, name});
}

async function releaseExternal(session) {
    for (const [key, gate] of session.gates) {
        if (gate.external) { gate.release(); session.gates.delete(key); }
    }
    await session.pump();
}

export async function approveOnce(session, request) {
    const deadline = performance.now() + session.options.timeout;
    while (performance.now() < deadline) {
        if (await session.decide({}, "approve", request)) { return; }
        if (session.mode === "popup") { await session.decide({}, "retry", request); }
        await session.pump();
        await session.advance(250);
    }
    throw new LifecycleFailure("coverage", "Required approval control never became actionable", {handle: request.handle});
}

async function success(session) {
    const deliveredMessages = [];
    const broadcasts = [];
    for (const provider of ["ethereum", "solana"]) {
        await session.connect(0, provider);
        for (const method of ["message", "transaction", "broadcast"]) {
            const operation = session.request({tab: 0, provider, method});
            await session.complete(operation, {expectedSuccess: true});
            if (method === "message") { deliveredMessages.push(operation.handle); }
            if (method === "broadcast") { broadcasts.push(operation.handle); }
        }
    }
    for (const tab of [1, 2, 3]) { await session.connect(tab, "ethereum"); }
    const operations = [1, 2, 3].map(index => session.browser.request(session.tabs[index].id, "ethereum", {
        method: "personal_sign", params: [`0x0102030${index}`, session.account("ethereum").address],
    }));
    for (const operation of operations) { await session.complete(operation, {expectedSuccess: true}); }
    await session.complete(session.request({tab: 0, provider: "ethereum", method: "addChain"}), {expectedSuccess: true});
    session.browser.focus(session.tabs[0].id);
    if (session.mode === "popup") {
        session.browser.closePopup(profiles[0]);
        await session.browser.openPopup(profiles[0]);
        const canSwitchAccount = () => vm.runInContext("popupQueue?.canSwitchAccount === true",
            session.browser.profile(profiles[0]).popup.harness.context);
        const deadline = performance.now() + session.options.timeout;
        while (!canSwitchAccount()) {
            if (performance.now() >= deadline) { throw new LifecycleFailure("coverage", "Popup account switching did not become available"); }
            await session.pumpUntil(() => canSwitchAccount() || session.browser.popupQueueRefreshAvailable(profiles[0]),
                {advance: true, timeout: Math.max(1, deadline - performance.now())});
            if (canSwitchAccount()) { break; }
            session.trackPopup(session.browser.clickPopup(profiles[0], "idle-check-status"), profiles[0]);
            await session.pumpUntil(() => !session.browser.popupQueueRefreshAvailable(profiles[0]),
                {advance: true, timeout: Math.max(1, deadline - performance.now())});
        }
        session.trackPopup(session.browser.clickPopup(profiles[0], "idle-switch-account"), profiles[0]);
    } else { session.browser.toolbar(session.tabs[0].id); }
    const manual = await awaitReview(session, "unknown", {name: "switchAccount"});
    await approveOnce(session, manual);
    await session.pumpUntil(() => session.ledger.events.some(event =>
        event.type === "checkpoint" && event.name === "completion.after" && event.handle && handleKey(event.handle) === handleKey(manual.handle)), {advance: true});
    session.oracle.requireCoverage(["consent", "signer.before", "signer.after", "broadcast.prepared", "broadcast.dispatch", "broadcast.accepted", "browser.fulfilled"]);
    await session.quiesce();
    const records = new Map((await session.inspect()).map(record => [handleKey(record.handle), record]));
    assert.equal(session.lastInspectionAvailable, true);
    for (const handle of deliveredMessages) {
        assert.equal(records.has(handleKey(handle)), false, "A delivered signing result must leave the active request store");
    }
    for (const handle of broadcasts) {
        const stored = records.get(handleKey(handle));
        assert.equal(stored?.broadcastCheckpointed, true, "A delivered broadcast must retain submission evidence");
        assert.equal(stored.terminalResponse?.result, stored.transactionID);
    }
    if (session.mode === "popup") { await replayCompletionBatch(session, deliveredMessages[0], broadcasts); }
}

async function replayCompletionBatch(session, released, broadcasts) {
    const bridge = session.child("bridge");
    const handles = [released, ...broadcasts];
    const target = broadcasts.at(-1);
    const names = ["acknowledgement.before", "acknowledgement.after"];
    await bridge.command("checkpoints", {rules: names.map(name => ({name, requestToken: target.token, action: "hold"}))});
    const after = bridge.sequence;
    const configurationKey = new URL(session.tabs[0].url).origin;
    const items = handles.map(({id, token}) => ({id, requestToken: token, configurationKey}));
    const pending = bridge.command("native", {profileIdentifier: target.profileIdentifier, message: {
        subject: "applyCompletedResponses", id: 1, items, workflowVersion: bridge.ready.workflowVersion,
        __bwContext: {source: "popup", privateBrowsing: false},
    }});
    session.track(pending);
    for (const name of names) {
        const gate = await bridge.waitEvent(event => event.gate && event.details.name === name, {after});
        bridge.release(gate.gate);
        session.gates.delete(`${bridge.epoch}:${gate.gate}`);
        assert.deepEqual(gate.details.handle, target);
        assert.deepEqual(gate.details.batch, name === "acknowledgement.before" ? handles : broadcasts);
    }
    assert.deepEqual(await pending, {id: 1, results: items.map(({requestToken}, index) =>
        ({requestToken, status: index === 0 ? "missing" : "applied"}))});
}

function expectedCrashOutcome(provider, operation, checkpoint) {
    if (["completion.after", "delivery.after", "acknowledgement.after"].includes(checkpoint) || operation === "acknowledgement") {
        return "accepted";
    }
    if (operation === "completion") {
        return provider === "ethereum" || checkpoint === "persistence.rename.after" ? "accepted" : "unknown";
    }
    if (operation === "broadcast.prepare" && ["persistence.rename.after", "persistence.directorySync.before",
        "persistence.directorySync.after", "persistence.finalSync.before", "persistence.finalSync.after"].includes(checkpoint)) {
        return provider === "ethereum" ? "notSubmitted" : "unknown";
    }
    return ["broadcast.prepared", "broadcast.dispatch", "rpc.received", "rpc.accepted"].includes(checkpoint) ? "unknown" : null;
}

async function crash(session, specification) {
    const {provider, checkpoint, operation: storeOperation} = specification;
    await session.connect(0, provider);
    const bridgeCheckpoint = checkpoint === "admission.after" || checkpoint === "delivery.after" ||
        checkpoint === "acknowledgement.after" || storeOperation === "acknowledgement";
    const role = bridgeCheckpoint || session.mode === "popup" ? "bridge" : "approval";
    const child = session.child(role);
    const early = checkpoint === "admission.after" || checkpoint === "receipt.after";
    const arm = async request => {
        if (checkpoint.startsWith("rpc.")) { session.externalRule = {name: checkpoint}; }
        else {
            const target = checkpoint.startsWith("persistence.") ? {
                requestProfileFile: requestProfileFile(request.handle), requestToken: request.handle.token,
            } : {};
            await child.command("checkpoints", {rules: [{name: checkpoint, operation: storeOperation, occurrence: 1, action: "hold", ...target}],
                partialWriteBytes: specification.partialWriteBytes});
        }
    };
    if (early) { await arm(); }
    const operation = session.request({tab: 0, provider, method: "broadcast"});
    let request;
    if (!early) {
        request = await awaitReview(session, provider);
        await arm(request);
        await approveOnce(session, request);
    }
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.details.name === checkpoint), {advance: true});
    const gate = [...session.gates.values()].find(value => value.details.name === checkpoint);
    const handle = request?.handle || gate.details.handle || gate.details.identity;
    if (!gate.external) {
        assert.equal(gate.child, child, "Checkpoint must belong to the targeted process incarnation");
        if (storeOperation) { assert.equal(gate.details.operation, storeOperation); }
        if (checkpoint.startsWith("persistence.")) { assert.equal(gate.details.requestProfileFile, requestProfileFile(handle)); }
        assert.equal(handleKey(gate.details.handle || gate.details.identity), handleKey(handle));
        if (specification.partialWriteBytes) {
            assert.equal(gate.details.writtenBytes, specification.partialWriteBytes);
            assert.ok(gate.details.writtenBytes < gate.details.requestedBytes, "Crash must interrupt a partial temporary write");
        }
    }
    const before = countEffects(session);
    const signedIdentity = session.ledger.events.findLast(event => event.name === "signer.after" &&
        event.succeeded && event.handle && handleKey(event.handle) === handleKey(handle))?.transactionID;
    await session.restart(role);
    await releaseExternal(session);
    for (const value of session.children.values()) { await value.command("checkpoints", {rules: []}); }
    await session.quiesce();
    const after = countEffects(session);
    assert.equal(after.signing, before.signing, "Recovery must not invoke signing again");
    assert.equal(after.submissions, before.submissions, "Recovery must not submit again");
    const recovered = (await session.inspect()).find(value => value.handle && handle && handleKey(value.handle) === handleKey(handle));
    assert.equal(session.snapshots.get(handle.profileIdentifier)?.durableObservationAvailable, true,
        "Recovery assertions require a readable authoritative profile");
    assert.ok(recovered, "The admitted request must remain observable after restart");
    const outcome = expectedCrashOutcome(provider, storeOperation, checkpoint);
    if (outcome) {
        assert.equal(typeof signedIdentity, "string", "The parent must record the signed transaction identity before crashing");
        assert.equal(recovered.broadcastCheckpointed, outcome !== "notSubmitted");
        assert.equal(recovered.transactionID, outcome === "notSubmitted" ? null : signedIdentity);
        assertRecoveredBroadcast(recovered.terminalResponse, provider, signedIdentity, outcome);
        assertRecoveredOperation(operation, signedIdentity, outcome);
    } else if (recovered.broadcastCheckpointed) {
        assert.ok(recovered.transactionID, "Committed broadcast must retain its transaction identity");
        const response = recovered.terminalResponse || recovered.recoveryResponse;
        assert.ok(response, "Committed broadcast must have a recoverable response");
        const resultIdentity = response.kind === "result" ? response.result :
            response.error?.data?.transactionHash || response.error?.data?.signature;
        assert.equal(resultIdentity, recovered.transactionID, "Recovery response must identify the original transaction");
    }
    if (checkpoint === "rpc.accepted") {
        assert.equal(before.accepted, 1, "Remote acceptance must happen before the deliberate crash");
        assert.equal(after.accepted, 1);
    }
    assert.notEqual(operation.status, "pending", "Surviving browser request must settle after recovery");
    session.coverage.add(`crash:${checkpoint}:${storeOperation || "semantic"}`);
}

async function grantPublicationCrash(session, {provider, checkpoint}) {
    const operation = session.request({tab: 0, provider, method: "connect"});
    const request = await awaitReview(session, provider);
    const role = session.mode === "native" ? "approval" : "bridge";
    const writer = session.child(role);
    await writer.command("checkpoints", {rules: [{name: checkpoint, operation: "completion",
        requestProfileFile: requestProfileFile(request.handle), requestToken: request.handle.token, occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    const matching = event => (event.handle || event.identity) && handleKey(event.handle || event.identity) === handleKey(request.handle);
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.child === writer &&
        gate.details.name === checkpoint && matching(gate.details)), {advance: true});
    const published = checkpoint.endsWith(".after");
    const proofs = () => session.ledger.events.filter(event => event.type === "grant-proof" && matching(event));
    assert.equal(proofs().length, published ? 1 : 0, "Only an actually published grant may be acknowledged");
    const proof = proofs()[0];
    if (published) {
        assert.equal(proof.creatorEpoch, writer.epoch);
        assert.equal(proof.creatorRole, role);
        assert.equal(proof.configurationKey, request.configurationKey);
        assert.ok(session.ledger.events.some(event => event.type === "checkpoint" && event.name === "authorize.after" &&
            matching(event) && event.executionID === proof.executionID));
    }
    await session.restart(role);
    if (published) { await session.complete(operation, {approve: false, expectedSuccess: true}); }
    await session.quiesce({rejectReviews: true});
    assert.notEqual(operation.status, "pending");
    if (!published) { assert.notEqual(operation.status, "fulfilled"); }
    const logicalProofs = new Set(proofs().map(event => `${event.executionID}|${event.profileSHA256}`));
    assert.equal(logicalProofs.size, published ? 1 : 0);
    for (const repeated of proofs()) {
        assert.deepEqual(repeated.state, proof.state);
        assert.deepEqual(repeated.response, proof.response);
        assert.equal(repeated.creatorEpoch, proof.creatorEpoch);
        assert.equal(repeated.creatorRole, proof.creatorRole);
    }
    assert.deepEqual(countEffects(session), {signing: 0, submissions: 0, accepted: 0});
    session.coverage.add(`grant-publication:${provider}:${published ? "after" : "before"}`);
}

async function signingReservationContention(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    const request = await awaitReview(session, "ethereum", {name: "signTransaction"});
    const {handle} = request;
    const owner = session.child("approval");
    const bridge = session.child("bridge");
    const gate = (child, name) => [...session.gates.values()].find(value => value.child === child && value.details.name === name);
    const release = value => {
        value.child.release(value.event.gate);
        session.gates.delete(`${value.child.epoch}:${value.event.gate}`);
    };
    await owner.command("checkpoints", {rules: [{name: "authorize.after", requestToken: handle.token, action: "hold"}]});
    await approveOnce(session, request);
    await session.pumpUntil(() => gate(owner, "authorize.after"));
    await bridge.command("checkpoints", {rules: [{name: "persistence.read.before", action: "hold"}]});
    const inspection = bridge.command("inspect", {profileIdentifier: handle.profileIdentifier});
    session.track(inspection);
    await session.pumpUntil(() => gate(bridge, "persistence.read.before"));
    try {
        release(gate(owner, "authorize.after"));
        await session.pumpUntil(() => session.ledger.events.some(event => event.boundary === "ethereum.nonceEvidenceDelayed" &&
            event.epoch === owner.epoch && handleKey(event.handle) === handleKey(handle)));
        assert.equal(countEffects(session).signing, 0);
    } finally {
        release(gate(bridge, "persistence.read.before"));
    }
    await inspection;
    await session.complete(operation, {approve: false, expectedSuccess: true});
    assert.deepEqual(countEffects(session), {signing: 1, submissions: 1, accepted: 1});
}

async function networkInsertionContention(session) {
    const bridge = session.child("bridge");
    const result = await bridge.command("verifyNetworkInsertionContention", {});
    assert.deepEqual(result, {verified: true});
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "addChain"});
    const request = await awaitReview(session, "ethereum", {name: "addEthereumChain"});
    assert.equal(handleKey(operation.handle), handleKey(request.handle));
    const matches = event => event.handle && handleKey(event.handle) === handleKey(request.handle);
    const insertions = () => session.ledger.events.filter(event =>
        event.type === "observation" && event.boundary === "network.insertion" && matches(event));
    const checkpoints = name => session.ledger.events.filter(event =>
        event.type === "checkpoint" && event.name === name && matches(event));
    const file = join(session.storeRoot, "networks.json");
    const original = await readFile(file);
    const chain = operation.payload.params[0];
    const chainID = String(BigInt(chain.chainId));
    assert.equal(Object.hasOwn(JSON.parse(original), chainID), false);
    const owner = session.child(session.mode === "native" ? "approval" : "bridge");
    const authorizationGate = () => [...session.gates.values()].find(gate =>
        gate.child === owner && gate.details.name === "authorize.after" && matches(gate.details));
    await owner.command("checkpoints", {rules: [{name: "authorize.after", occurrence: 1, action: "hold"}]});
    let networkLockHeld = false;
    try {
        assert.equal(await session.decide({}, "approve", request), true, "The chain addition must receive one explicit approval");
        await session.pumpUntil(() => authorizationGate() !== undefined);
        assert.equal(insertions().length, 0, "Authorization must complete before network contention begins");
        const held = await bridge.command("holdNetworkLock", {});
        networkLockHeld = true;
        assert.deepEqual(held, {held: true});
        const gate = authorizationGate();
        gate.child.release(gate.event.gate, null);
        session.gates.delete(`${gate.child.epoch}:${gate.event.gate}`);
        await session.pumpUntil(() => insertions().filter(event => event.result === "busy").length >= 2);
        assert.equal(operation.status, "pending", "Storage contention must preserve the browser request");
        assert.deepEqual(await readFile(file), original, "Contention must not change the network archive");
        const inspectionDeadline = performance.now() + session.options.timeout;
        let pending;
        while (performance.now() < inspectionDeadline) {
            const requests = await session.inspect();
            assert.equal(operation.status, "pending");
            if (session.lastInspectionAvailable) {
                pending = requests.find(matches);
                assert.ok(pending, "A fresh inspection must retain the approved request");
                break;
            }
            await session.pump();
        }
        assert.ok(pending, "Both bridge actors must become observable before the contention deadline");
        assert.equal(pending?.phase, "approving");
        assert.equal(pending?.terminal, false);
        const unrelated = session.tabs[2];
        const configurationDeadline = performance.now() + session.options.timeout;
        let configuration;
        while (performance.now() < configurationDeadline) {
            const reply = await bridge.command("native", {profileIdentifier: unrelated.profile.id, message: {
                id: 1, subject: "getLatestConfiguration", configurationKey: new URL(unrelated.url).origin,
                workflowVersion: bridge.ready.workflowVersion, __bwContext: nativeSiteContext(unrelated),
            }});
            assert.equal(operation.status, "pending");
            assert.equal(reply?.id, 1);
            if (reply.unavailable === true) {
                assert.deepEqual(reply, {id: 1, unavailable: true});
                await session.pump();
                continue;
            }
            assert.equal(Object.hasOwn(reply, "unavailable"), false);
            assert.ok(reply.state && typeof reply.state === "object" && !Array.isArray(reply.state),
                "A configuration reply must contain an authority state");
            configuration = reply;
            break;
        }
        assert.ok(configuration, "Unrelated bridge configuration reads must finish before the contention deadline");
        assert.equal(operation.status, "pending");
        assert.deepEqual(await readFile(file), original);
        assert.ok(insertions().every(event => event.result === "busy"));
        assert.equal(checkpoints("completion.after").length, 0);
    } finally {
        const gate = authorizationGate();
        if (gate) {
            gate.child.release(gate.event.gate, null);
            session.gates.delete(`${gate.child.epoch}:${gate.event.gate}`);
        }
        if (networkLockHeld) { await bridge.command("releaseNetworkLock", {}); }
    }
    await session.pumpUntil(() => insertions().some(event => event.result === "inserted"));
    await session.complete(operation, {approve: false, expectedSuccess: true});
    await session.quiesce();
    const authorized = checkpoints("authorize.after");
    assert.equal(authorized.length, 1, "Retrying storage must reuse the original authorization");
    assert.equal(session.ledger.events.filter(event => event.type === "consent" && matches(event)).length, 1);
    assert.equal(insertions().filter(event => event.result === "inserted").length, 1);
    assert.ok(insertions().every(event => event.executionID === authorized[0].executionID &&
        event.chainId === chain.chainId && ["busy", "inserted"].includes(event.result)));
    assert.equal(checkpoints("completion.after").length, 1);
    assert.equal(checkpoints("completion.after")[0].executionID, authorized[0].executionID);
    assert.deepEqual(JSON.parse(await readFile(file)), {...JSON.parse(original), [chainID]: chain});
    assert.equal(operation.result, null);
    assert.equal(session.trace.filter(event => event.type === "browser-settlement" && event.label === operation.label).length, 1);
    session.coverage.add("network-insertion-contention");
}

async function competition(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "message"});
    const request = await awaitReview(session, "ethereum");
    const owner = session.child(session.mode === "native" ? "approval" : "bridge");
    await owner.command("checkpoints", {rules: [{name: "claim.after", occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.details.name === "claim.after"), {advance: true});
    let contender = session.children.get(session.mode === "native" ? "bridge" : "approval");
    if (!contender) { contender = await session.start("approval"); }
    const result = await contender.command("claim", {handle: request.handle, label: "contender"});
    assert.equal(result, "executing", "A second process must observe the live operation owner");
    await session.restart(owner.role);
    const afterDeath = await contender.command("claim", {handle: request.handle, label: "after-death"});
    if (session.mode === "popup") {
        assert.equal(afterDeath, "claimed", "The OS must release the operation lock when the owner dies");
        await contender.command("releaseClaim", {label: "after-death"});
    } else { assert.equal(afterDeath, "responded", "An orphaned native execution must recover as interrupted"); }
    await session.quiesce();
    assert.notEqual(operation.status, "pending");
    assert.equal(countEffects(session).signing, 0);
    session.coverage.add("process-lock-recovery");
}

async function consentReplay(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    await session.complete(operation, {expectedSuccess: true});
    const before = countEffects(session);
    if (session.mode === "native") {
        const saved = session.savedConsents.at(-1);
        assert.ok(saved, "Native execution must expose a process-local consent label");
        await session.child("approval").command("decide", {handle: saved.handle, useSaved: saved.label});
        await session.restart("approval");
        await assert.rejects(session.child("approval").command("decide", {handle: saved.handle, useSaved: saved.label}),
            error => error.native === true && /consent/.test(error.message));
    } else {
        const saved = session.savedReviews.at(-1);
        assert.ok(saved, "Popup execution must expose a review token");
        await session.restart("bridge");
        const reply = await session.child("bridge").command("native", {profileIdentifier: saved.handle.profileIdentifier,
            message: {subject: "approveRequest", id: saved.handle.id, requestToken: saved.handle.token,
                reviewToken: saved.reviewToken, payload: saved.payload || {}, workflowVersion: 5,
                __bwContext: {source: "popup", privateBrowsing: false}}});
        assert.equal(reply.status, "ignored", "A previous-process review must not become active again");
    }
    await session.pump();
    await session.inspect();
    assert.deepEqual(countEffects(session), before, "Consumed or old-process consent must not execute a committed request");
    session.coverage.add("old-process-consent");
    await session.quiesce();
    assert.deepEqual(countEffects(session), before, "Stale replay must not start deferred work during recovery");
}

async function contenderDuringBroadcast(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    const request = await awaitReview(session, "ethereum");
    const owner = session.child("bridge");
    await owner.command("checkpoints", {rules: [{name: "broadcast.prepared", requestToken: request.handle.token,
        label: "contender-startup-broadcast", occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    const held = () => [...session.gates.values()].find(gate => gate.child === owner &&
        gate.details.name === "broadcast.prepared" && handleKey(gate.details.handle) === handleKey(request.handle));
    await session.pumpUntil(() => held() !== undefined, {advance: true});
    const gate = held();
    assert.equal(session.children.has("approval"), false, "The contender must start after the commit lease is held");
    const contender = await session.start("approval");
    const result = await contender.command("claim", {handle: request.handle, label: "contender"});
    assert.equal(result, "executing", "A newly started contender must observe the live broadcast owner");
    const fence = await owner.fence();
    assert.ok(fence.gates.some(value => value.gate === gate.event.gate), "Contender startup must preserve the held broadcast checkpoint");
    assert.deepEqual(countEffects(session), {signing: 1, submissions: 0, accepted: 0});
    owner.release(gate.event.gate);
    session.gates.delete(`${owner.epoch}:${gate.event.gate}`);
    await session.complete(operation, {approve: false, expectedSuccess: true});
    await session.quiesce();
    assert.deepEqual(countEffects(session), {signing: 1, submissions: 1, accepted: 1},
        "The original approval must sign and broadcast exactly once after the contender starts");
    session.coverage.add("contender-startup-during-broadcast");
}

async function revocationCrash(session) {
    await session.connect(0, "ethereum");
    const account = session.account("ethereum");
    const child = session.child("bridge");
    await child.command("checkpoints", {rules: [{name: "revocation.after", operation: "walletMutation", occurrence: 1, action: "hold"}]});
    session.track(child.command("wallet", {action: "removeWallet", walletID: account.walletID}));
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.details.name === "revocation.after"));
    await session.restart("bridge");
    const reply = await session.child("bridge").command("native", {profileIdentifier: profiles[0],
        message: {subject: "getLatestConfiguration", id: 100, workflowVersion: 5,
            configurationKey: new URL(session.tabs[0].url).origin, __bwContext: nativeSiteContext(session.tabs[0])}});
    assert.equal(reply.state?.ethereum?.address, "",
        "Published revocation must survive a crash before wallet mutation completes");
    await session.quiesce();
    session.coverage.add("wallet-revocation-crash");
}

async function authenticationCancellation(session) {
    await session.connect(0, "ethereum");
    const owner = session.child(session.mode === "native" ? "approval" : "bridge");
    if (session.mode === "native") {
        await owner.command("checkpoints", {rules: [{name: "authentication.before", occurrence: 1, action: "hold"}]});
    }
    const operation = session.request({tab: 0, provider: "ethereum", method: "message"});
    if (session.mode === "popup") {
        const request = await awaitReview(session, "ethereum");
        await owner.command("checkpoints", {rules: [{name: "authentication.before", occurrence: 1, action: "hold"}]});
        await approveOnce(session, request);
    }
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.details.name === "authentication.before"), {advance: true});
    await session.action({kind: "cancelAuthentication", tab: 0, selector: 0});
    await session.quiesce();
    assert.equal(countEffects(session).signing, 0, "Cancelled authentication must not enter signing");
    assert.equal(operation.status, "rejected");
    session.coverage.add("authentication-cancelled");
}

async function chainSwitchAuthentication(session) {
    await session.connect(0, "ethereum");
    const tab = session.tabs[0];
    const owner = session.child("approval");
    const initialChain = tab.document.pageWindow.ethereum.chainId;
    const targetChain = initialChain === "0x1" ? "0xa" : "0x1";
    const switchChain = () => session.browser.request(tab.id, "ethereum", {
        method: "wallet_switchEthereumChain", params: [{chainId: targetChain}],
    });
    const authenticated = (operation, after) => owner.events.some(event => event.sequence > after &&
        event.event === "checkpoint" && event.details.name === "authentication.before" &&
        handleKey(event.details.handle) === handleKey(operation.handle));
    const durableChain = async () => {
        await session.inspect();
        const configuration = session.snapshots.get(tab.profile.id).configurations.find(value =>
            value.configurationKey === new URL(tab.url).origin);
        return configuration?.state.ethereum.chainId;
    };

    await owner.command("authenticate", {success: false});
    const beforeCancellation = owner.sequence;
    const canceled = switchChain();
    await session.complete(canceled, {approve: false});
    assert.equal(canceled.status, "rejected", "Known-chain switching must not bypass canceled helper authentication");
    assert.ok(authenticated(canceled, beforeCancellation), "The chain switch must reach helper authentication");
    assert.equal(tab.document.pageWindow.ethereum.chainId, initialChain, "Canceled authentication must preserve the page's chain");
    assert.equal(await durableChain(), initialChain, "Canceled authentication must preserve the stored chain");

    await owner.command("authenticate", {success: true});
    const beforeAuthentication = owner.sequence;
    const approved = switchChain();
    await session.complete(approved, {approve: false, expectedSuccess: true});
    assert.notEqual(handleKey(approved.handle), handleKey(canceled.handle), "Retrying must create a fresh native request");
    assert.ok(authenticated(approved, beforeAuthentication), "The fresh chain switch must authenticate again");
    assert.equal(tab.document.pageWindow.ethereum.chainId, targetChain);
    assert.equal(await durableChain(), targetChain);
    await session.quiesce();
    session.coverage.add("native-chain-switch-authentication");
}

async function revocationBeforeSigning(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    const request = await awaitReview(session, "ethereum");
    const owner = session.child(session.mode === "native" ? "approval" : "bridge");
    await owner.command("checkpoints", {rules: [{name: "signer.before", occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    await session.pumpUntil(() => [...session.gates.values()].some(gate => gate.details.name === "signer.before"), {advance: true});
    const disconnect = session.browser.request(session.tabs[0].id, "ethereum", {method: "wallet_revokePermissions", params: [{eth_accounts: {}}]});
    await session.complete(disconnect, {approve: false, expectedSuccess: true});
    for (const [key, gate] of session.gates) {
        if (gate.details.name === "signer.before") { gate.child.release(gate.event.gate, null); session.gates.delete(key); }
    }
    await session.quiesce();
    assert.equal(countEffects(session).submissions, 0, "Revocation before signing must prevent dispatch");
    assert.equal(operation.status, "rejected");
    assert.equal(session.ledger.events.filter(event => event.name === "signer.after" && event.succeeded).length, 0);
    session.coverage.add("revocation-before-signing");
}

async function retryRequiredFocus(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "message"});
    const request = await awaitReview(session, "ethereum");
    const owner = session.child("approval");
    const matches = handle => handleKey(handle) === handleKey(request.handle);
    await owner.command("checkpoints", {rules: [{name: "claim.before", occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    await session.pumpUntil(() => [...session.gates.values()].some(gate =>
        gate.details.name === "claim.before" && matches(gate.details.handle)), {advance: true});
    const wallets = join(session.storeRoot, "wallets.plist");
    const unavailableWallets = join(session.storeRoot, "wallets.unavailable.plist");
    await rename(wallets, unavailableWallets);
    try {
        for (const [key, gate] of session.gates) {
            if (gate.details.name === "claim.before" && matches(gate.details.handle)) {
                gate.child.release(gate.event.gate, null);
                session.gates.delete(key);
            }
        }
        await session.pumpUntil(() => owner.events.some(event => event.event === "presentation" &&
            matches(event.details.handle) && event.details.presentation === "retryRequired"));
    } finally { await rename(unavailableWallets, wallets); }
    const paused = (await session.inspect()).find(value => matches(value.handle));
    assert.equal(paused?.presentation, "retryRequired");
    const before = countEffects(session);
    const bridge = session.child("bridge");
    const focused = await bridge.command("native", {profileIdentifier: request.handle.profileIdentifier, message: {
        subject: "showApproval", id: request.handle.id, requestToken: request.handle.token,
        configurationKey: request.configurationKey, workflowVersion: bridge.ready.workflowVersion,
        __bwContext: {source: "worker", privateBrowsing: false},
    }});
    assert.equal(focused.opened, true, "Focusing a paused request must redeliver its native route");
    await session.pump();
    const afterFocus = (await session.inspect()).find(value => matches(value.handle));
    assert.equal(afterFocus?.presentation, "retryRequired", "Route redelivery must preserve the explicit Retry requirement");
    assert.equal(afterFocus.revision, paused.revision, "Focus must not rebuild a paused review");
    assert.deepEqual(countEffects(session), before, "Route redelivery must not resume signing");
    assert.equal(await session.decide({}, "retry", afterFocus), true);
    const retried = await awaitReview(session, "ethereum");
    await approveOnce(session, retried);
    await session.complete(operation, {approve: false, expectedSuccess: true});
    await session.quiesce();
    assert.equal(countEffects(session).signing, before.signing + 1, "Explicit Retry and fresh approval must sign once");
    session.coverage.add("native-explicit-review-retry");
}

async function editedReview(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    const request = await awaitReview(session, "ethereum");
    const original = structuredClone(session.browser.popupState(profiles[0]));
    assert.equal(typeof original?.review?.reviewToken, "string");
    const editNonce = async nonce => {
        const previousToken = session.browser.popupState(profiles[0]).review.reviewToken;
        await session.action({kind: "editFees", tab: 0, selector: 0, nonce});
        await session.pumpUntil(() => {
            const state = session.browser.popupState(profiles[0]);
            return state?.review?.reviewToken && state.review.reviewToken !== previousToken && state.actions.includes("approve");
        }, {advance: true});
        assert.equal(session.browser.popupState(profiles[0]).review.manualNonce ?? null, nonce);
    };
    for (const nonce of ["3", null, "7"]) { await editNonce(nonce); }
    await session.child("bridge").command("native", {profileIdentifier: profiles[0], message: {
        subject: "approveRequest", id: request.handle.id, requestToken: request.handle.token,
        reviewToken: original.review.reviewToken, payload: {}, workflowVersion: 5,
        __bwContext: {source: "popup", privateBrowsing: false},
    }});
    await session.pump();
    assert.equal(countEffects(session).signing, 0, "Old review tokens must not approve edited fees");
    await session.child("bridge").command("authenticate", {success: false});
    await approveOnce(session, request);
    const published = boundary => session.ledger.events.findLast(event => event.boundary === boundary &&
        handleKey(event.handle) === handleKey(request.handle));
    await session.pumpUntil(() => published("ethereum.popupClaimReleased")?.nonceDisposition === "restored", {advance: true});
    const released = published("ethereum.popupClaimReleased");
    const claim = published("ethereum.popupNonceClaim");
    assert.equal(claim.manualNonce, "0x7");
    assert.equal(released.claimID, claim.claimID);
    assert.equal(released.manualNonce, null);
    session.browser.closePopup(profiles[0]);
    await session.restart("bridge");
    await awaitReview(session, "ethereum");
    assert.equal(session.browser.popupState(profiles[0]).review.manualNonce ?? null, null);
    const bridge = session.child("bridge");
    const checkpoint = "persistence.rename.before";
    await bridge.command("checkpoints", {rules: [{name: checkpoint, operation: "abandon", requestToken: request.handle.token,
        requestProfileFile: requestProfileFile(request.handle), action: "fail", errno: 5}]});
    await bridge.command("authenticate", {success: false});
    await approveOnce(session, request);
    await session.pumpUntil(() => bridge.events.some(event => event.details?.name === checkpoint && event.details.fault === true));
    const failed = published("ethereum.popupNonceClaim");
    assert.equal(failed.epoch, bridge.epoch);
    await bridge.command("inspect", {profileIdentifier: request.handle.profileIdentifier});
    await session.pumpUntil(() => published("ethereum.popupClaimReleased")?.claimID === failed.claimID);
    assert.equal(published("ethereum.popupClaimReleased").nonceDisposition, "preserved");
    assert.throws(() => session.oracle.acceptConsent({...failed, label: failed.approvalLabel, executionID: "stale-permit"}),
        error => error.invariant === "consent");
    await bridge.command("authenticate", {success: true});
    await awaitReview(session, "ethereum");
    await editNonce("9");
    await session.complete(operation, {expectedSuccess: true});
    assert.equal(published("ethereum.popupNonceConfirmed").manualNonce, "0x9");
    assert.equal(countEffects(session).submissions, 1);
    session.coverage.add("edited-review-token");
}

async function abandonedPopupReview(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "message"});
    const request = await awaitReview(session, "ethereum");
    const key = handleKey(request.handle);
    const tab = session.tabs[0];
    session.browser.navigate(tab.id, new URL(tab.url).origin + "/replacement");
    assert.equal(operation.status, "abandoned");
    assert.equal(session.browser.popupRequest(tab.profile.id)?.requestToken, request.handle.token,
        "The abandoned request must still occupy the popup review before gate preparation");
    await session.action({kind: "holdNative", tab: 2, selector: 0, provider: "solana", checkpoint: "signer.before"});
    const gate = [...session.gates.values()].find(value => value.details.name === "signer.before");
    assert.ok(gate, "The fresh request must reach its native checkpoint");
    const held = session.nativeRequests.get(handleKey(gate.details.handle));
    assert.equal(held?.provider, "solana");
    assert.equal(held.configurationKey, new URL(session.tabs[2].url).origin);
    await session.quiesce();
    const abandoned = (await session.inspect()).find(value => handleKey(value.handle) === key);
    assert.equal(abandoned?.terminalResponse?.kind, "error");
    assert.equal(abandoned.terminalResponse.error.code, 4001, "Gate preparation must reject the blocking review");
    assert.equal(session.ledger.events.some(event => event.name === "signer.before" && event.handle &&
        handleKey(event.handle) === key), false, "The abandoned request must never enter signing");
    session.coverage.add("abandoned-popup-review");
}

async function walletReconciliationAfterClockJump(session) {
    await session.connect(0, "ethereum");
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    const request = await awaitReview(session, "ethereum");
    const child = session.child("bridge");
    await child.command("checkpoints", {rules: [{name: "broadcast.prepared", requestToken: request.handle.token,
        label: "wallet-reconciliation-broadcast", occurrence: 1, action: "hold"}]});
    await approveOnce(session, request);
    const held = () => [...session.gates.values()].find(gate => gate.child === child &&
        gate.details.name === "broadcast.prepared" && handleKey(gate.details.handle) === handleKey(request.handle));
    await session.pumpUntil(() => held() !== undefined, {advance: true});
    const gate = held();
    const checkpointed = (await child.command("inspect", {profileIdentifier: profiles[0]})).requests.find(value =>
        handleKey(value.handle) === handleKey(request.handle));
    assert.equal(typeof checkpointed?.transactionID, "string", "The held request must expose its durable transaction identity");
    const account = session.accounts.find(value => value.walletID === "fixture-multicoin" && value.coin === "solana");
    assert.ok(account, "The fixture must contain an unrelated removable account");
    const eventOffset = child.events.length;
    session.queueWalletMutation("removeAccount", account);
    const mutation = session.walletMutations.get(child);
    assert.ok(mutation, "Wallet publication must remain tracked while its lease is held");
    let settled = false;
    void mutation.then(() => { settled = true; });
    const waiting = () => child.events.slice(eventOffset).filter(event => event.event === "checkpoint" &&
        event.details.name === "vault.reconciliation.waiting");
    await session.pumpUntil(() => waiting().length > 0);
    const mutationTask = waiting()[0].details.taskID;
    assert.equal(typeof mutationTask, "string");
    const later = session.scheduler.now + 180001;
    await session.advance(180001, {explicit: true});
    await session.pumpUntil(() => waiting().some(event => event.details.clockMilliseconds >= later));
    assert.equal(settled, false, "A logical expiry must not turn a deliberately held fixture lease into a mutation failure");
    const fence = await child.fence();
    assert.ok(fence.tasks.some(task => task.id === mutationTask), "The waiting mutation must still own its tracked task");
    assert.ok(fence.gates.some(value => value.gate === gate.event.gate), "The competing broadcast gate must remain held");
    child.release(gate.event.gate);
    session.gates.delete(`${child.epoch}:${gate.event.gate}`);
    await session.pumpUntil(() => settled, {advance: true});
    session.check();
    const result = session.trace.findLast(event => event.type === "wallet-mutation-result" && event.epoch === child.epoch);
    assert.equal(result?.status, "completed");
    assert.equal(result.exercised, true);
    await session.quiesce();
    const state = await child.command("inspect", {profileIdentifier: profiles[0]});
    assert.equal(state.accounts.some(value => value.walletID === account.walletID && value.coin === account.coin && value.address === account.address), false);
    assert.notEqual(operation.status, "pending");
    const effects = session.ledger.events.filter(event => event.handle && handleKey(event.handle) === handleKey(request.handle));
    assert.equal(effects.filter(event => event.name === "signer.before").length, 1);
    assert.equal(effects.filter(event => event.type === "consent").length, 1);
    assert.ok(effects.filter(event => event.type === "rpc.received").length <= 1);
    const completed = state.requests.find(value => handleKey(value.handle) === handleKey(request.handle));
    assert.equal(completed?.transactionID, checkpointed.transactionID);
    const finalFence = await child.fence();
    assert.equal(finalFence.tasks.some(task => task.id === mutationTask), false);
    assert.equal(session.walletMutations.size, 0);
    session.coverage.add("wallet-reconciliation-after-clock-jump");
}

async function admissionRollback(session) {
    await session.connect(0, "ethereum");
    const profileIdentifier = session.tabs[0].profile.id;
    const profileFile = join(session.storeRoot, "bridge", "profiles-v10", requestProfileFile({profileIdentifier}));
    const restoreProfile = (await readFile(profileFile)).toString("base64");
    const transport = session.browser.native;
    let first;
    session.browser.native = async (message, ...args) => {
        const reply = await transport(message, ...args);
        if (message.name === "signTransaction" && reply?.requestToken && (!first || reply.requestToken === first.handle.token)) {
            session.record({type: "lost-admission-acknowledgement", enqueueAttempt: message.enqueueAttempt, token: reply.requestToken});
            return new Promise(() => {});
        }
        return reply;
    };
    const operation = session.request({tab: 0, provider: "ethereum", method: "broadcast"});
    first = await awaitReview(session, "ethereum", {name: "signTransaction"});
    await session.pumpUntil(() => session.trace.some(event => event.type === "lost-admission-acknowledgement" && event.token === first.handle.token));
    const role = session.mode === "native" ? "approval" : "bridge";
    const owner = session.child(role);
    await owner.command("checkpoints", {rules: [{name: "signer.before", requestToken: first.handle.token, occurrence: 1, action: "hold"}]});
    await approveOnce(session, first);
    await session.pumpUntil(() => [...session.gates.values()].some(gate =>
        gate.child === owner && gate.details.name === "signer.before" && handleKey(gate.details.handle) === handleKey(first.handle)), {advance: true});
    const target = {handle: first.handle, configurationKey: first.configurationKey, enqueueAttempt: first.enqueueAttempt};
    const bridge = () => session.child("bridge");
    const live = await bridge().command("observeAdmissionRollback", {...target, restoreProfile});
    assert.equal(live.admissionAbsent, true);
    assert.equal(live.ownerHeld, true);
    assert.equal(live.phase, "reserved");
    const original = session.admissions.get(first.enqueueAttempt).message;
    await assert.rejects(bridge().command("native", {profileIdentifier, message: original}),
        error => error.native === true && /bridgeUnavailable|bridge is unavailable/i.test(error.message));
    await session.restart(role);
    const released = await bridge().command("observeAdmissionRollback", target);
    session.oracle.observeAdmissionRollback(released);
    session.record({type: "admission-rollback", evidence: released});
    await session.pumpUntil(() => operation.handle && handleKey(operation.handle) !== handleKey(first.handle), {advance: true});
    assert.equal(operation.handle.id, first.handle.id);
    let replaySettled = false;
    const replay = bridge().command("native", {profileIdentifier, message: original});
    session.track(replay.finally(() => { replaySettled = true; }));
    await session.pumpUntil(() => replaySettled, {advance: true});
    const admitted = await replay;
    assert.equal(admitted.admissionKind, "replay");
    assert.equal(admitted.requestToken, operation.handle.token);
    if (session.mode === "popup") {
        session.browser.closePopup(profileIdentifier);
        await session.browser.openPopup(profileIdentifier);
    }
    await session.complete(operation, {expectedSuccess: true});
    session.browser.native = transport;
    assert.equal(session.ledger.events.filter(event => event.type === "rpc.received" && handleKey(event.handle) === handleKey(first.handle)).length, 0);
    assert.equal(session.ledger.events.filter(event => event.type === "rpc.received" && handleKey(event.handle) === handleKey(operation.handle)).length, 1);
    session.coverage.add("released-admission-rollback");
}

async function manualSwitchCoalescing(session) {
    const tab = session.tabs[0];
    const child = session.child("bridge");
    const admissions = () => child.events.filter(event => event.event === "admission" && event.details.name === "switchAccount");
    session.browser.toolbar(tab.id);
    await session.pumpUntil(() => admissions().length === 1, {advance: true});
    await session.pump();
    await session.inspect();
    session.browser.toolbar(tab.id);
    await session.pumpUntil(() => admissions().length === 2, {advance: true});
    await session.pump();
    const [first, second] = admissions().map(event => event.details);
    assert.notEqual(first.enqueueAttempt, second.enqueueAttempt, "Each toolbar click must make a fresh admission attempt");
    assert.notEqual(first.payloadDigest, second.payloadDigest, "Fresh toolbar requests must retain their distinct fingerprints");
    assert.equal(handleKey(first.handle), handleKey(second.handle), "Consecutive toolbar clicks must reuse the pending request");
    const request = await awaitReview(session, "unknown", {name: "switchAccount"});
    assert.equal(handleKey(request.handle), handleKey(first.handle));
    await session.quiesce();
    session.coverage.add("manual-switch-coalescing");
}

export async function runMandatory(session, scenario) {
    validateMandatoryScenario(scenario);
    const specification = scenario.mandatory;
    session.currentAction = specification;
    session.record({type: "mandatory", specification});
    switch (specification.kind) {
    case "success": await success(session); break;
    case "crash": await crash(session, specification); break;
    case "grantPublicationCrash": await grantPublicationCrash(session, specification); break;
    case "persistenceRecovery": await runPersistenceRecovery(session, specification, {awaitReview, approveOnce}); break;
    case "competition": await competition(session); break;
    case "signingReservationContention": await signingReservationContention(session); break;
    case "networkInsertionContention": await networkInsertionContention(session); break;
    case "contenderDuringBroadcast": await contenderDuringBroadcast(session); break;
    case "consentReplay": await consentReplay(session); break;
    case "revocationCrash": await revocationCrash(session); break;
    case "authenticationCancellation": await authenticationCancellation(session); break;
    case "chainSwitchAuthentication": await chainSwitchAuthentication(session); break;
    case "revocationBeforeSigning": await revocationBeforeSigning(session); break;
    case "retryRequiredFocus": await retryRequiredFocus(session); break;
    case "editedReview": await editedReview(session); break;
    case "abandonedPopupReview": await abandonedPopupReview(session); break;
    case "walletReconciliationAfterClockJump": await walletReconciliationAfterClockJump(session); break;
    case "manualSwitchCoalescing": await manualSwitchCoalescing(session); break;
    case "admissionRollback": await admissionRollback(session); break;
    default: throw new Error("Unknown mandatory scenario");
    }
    session.check();
}

// ∅ 2026 lil org

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { createRequire } from "node:module";
import test from "node:test";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const providerRequire = createRequire(
    new URL("../Inpage Provider/package.json", import.meta.url)
);
const { buildSync } = providerRequire("esbuild");
const rpcPolicy = providerRequire("../Resources/bridge_wire.js").RPC_POLICY;
const providerDirectory = new URL("../Inpage Provider/", import.meta.url);

function bundle(entryPoint, format = "cjs", contents) {
    return buildSync({
        bundle: true,
        ...(contents ? {
            stdin: {
                contents,
                resolveDir: fileURLToPath(providerDirectory),
                sourcefile: entryPoint,
            },
        } : {
            entryPoints: [fileURLToPath(new URL(entryPoint, providerDirectory))],
        }),
        format,
        logLevel: "silent",
        platform: "browser",
        target: "safari26",
        write: false,
    }).outputFiles[0].text;
}

const operationRuntimeSource = bundle("operation_runtime.js");
const ethereumSource = bundle("ethereum-harness.js", "cjs", `
    export {
        default, applyDecodedEnvelope, subscribeNotifications, withReadyState,
        prepareConfiguration, commitConfiguration,
        emitConfiguration, finishConfiguration,
    } from "./ethereum";
    export {createStableFacadeRecord} from "./stable_facades";
`);
const solanaSource = bundle("solana-harness.js", "cjs", `
    export {
        default, applyDecodedEnvelope, subscribeNotifications,
        prepareConfiguration, commitConfiguration,
        emitConfiguration, finishConfiguration,
    } from "./solana";
    export {createStableFacadeRecord} from "./stable_facades";
`);
const base58Source = bundle("base58.js");
const solanaSDKSource = bundle("solana-sdk-harness.js", "cjs", `
    export {
        Keypair, PublicKey, SystemProgram, Transaction, TransactionInstruction,
        TransactionMessage, VersionedTransaction,
    } from "@solana/web3.js";
`);
const stableFacadesSource = bundle("stable_facades.js");
const inpageSource = bundle("index.js", "iife");

class HarnessEvent {
    constructor(type, options = {}) {
        this._type = type;
        Object.assign(this, options);
    }

    get type() { return this._type; }
    preventDefault() { if (this.cancelable) { this.defaultPrevented = true; } }
}

class HarnessCustomEvent extends HarnessEvent {
    constructor(type, options = {}) {
        super(type, options);
        this.detail = options.detail;
    }
}

function moduleHarness(source, extraGlobals = {}) {
    const timers = [];
    const context = vm.createContext({
        clearTimeout() {},
        console: {error() {}, log() {}},
        CustomEvent: HarnessCustomEvent,
        Event: HarnessEvent,
        module: {exports: {}},
        URL,
        setTimeout(callback) {
            timers.push(callback);
            return timers.length;
        },
        ...extraGlobals,
    });
    new vm.Script(source).runInContext(context);
    return {
        context,
        exports: context.module.exports,
        runNextTimer() {
            const callback = timers.shift();
            if (!callback) { return false; }
            callback();
            return true;
        },
        runTimers() {
            while (timers.length > 0) { timers.shift()(); }
        },
    };
}

const solanaSDK = moduleHarness(solanaSDKSource, {TextDecoder, TextEncoder, Uint8Array}).exports;

function normalized(value) {
    return JSON.parse(JSON.stringify(value));
}

function ethereumRequestOutcome(provider, adapter, payload, batch = [payload]) {
    if (adapter === "request") {
        return provider.request(payload).then(result => ({result}), error => ({error}));
    }
    return new Promise(resolve => provider.sendAsync(adapter === "batch" ? batch : payload,
        (error, response) => resolve(error ? {error} : adapter === "batch" ? response.at(-1) : response)));
}

function decodedDelivery(envelope) {
    return Object.freeze({__proto__: null, ...envelope});
}

function applyTestConfiguration(exports, provider, configuration, revision) {
    const prepared = exports.prepareConfiguration(provider, configuration, revision);
    if (!prepared) { return false; }
    const change = exports.commitConfiguration(provider, prepared);
    exports.emitConfiguration(provider, change);
    exports.finishConfiguration(provider, change);
    return true;
}

function ethereumHarness(initialState = null) {
    const module = moduleHarness(ethereumSource);
    const requests = [];
    const rpc = [];
    const disconnects = [];
    let current = true;
    let rpcObserver = null;
    const transport = Object.freeze({
        isCurrent() { return current; },
        postDisconnect(message) {
            disconnects.push(message);
            return current;
        },
        postRequest(message) {
            requests.push(message);
            return current;
        },
        postRPC(message, generation) {
            rpc.push({generation, message});
            rpcObserver?.(message, generation);
            return current;
        },
    });
    const Ethereum = module.exports.default;
    const engine = new Ethereum("ethereum-generation", transport, initialState);
    const record = module.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000001",
    });
    record.prepareTargets({
        ethereumProvider: {
            provider: engine,
            subscribeNotifications: listener => module.exports.subscribeNotifications(
                engine,
                listener
            ),
            withReadyState: listener => module.exports.withReadyState(
                engine,
                listener
            ),
            retire: error => Ethereum.retire(engine, error),
            snapshot: () => Ethereum.snapshot(engine),
        },
        solanaProvider: {
            provider: {accountState: () => null},
            subscribeNotifications: () => () => {},
        },
    }).commit();
    return {
        ...module,
        disconnects,
        applyDecodedEnvelope: envelope => module.exports.applyDecodedEnvelope(engine, decodedDelivery(envelope)),
        applyConfiguration: (configuration, revision = (Ethereum.snapshot(engine).nativeRevision ?? -1) + 1) =>
            applyTestConfiguration(module.exports, engine, configuration, revision),
        snapshot: () => Ethereum.snapshot(engine),
        retire: error => Ethereum.retire(engine, error),
        isReady: () => Ethereum.isReady(engine),
        provider: record.ethereum,
        requests,
        rpc,
        setCurrent(value) { current = value; },
        setRPCObserver(value) { rpcObserver = value; },
    };
}

function solanaHarness(initialState = null, extraGlobals = {}) {
    const module = moduleHarness(solanaSource, extraGlobals);
    const requests = [];
    const disconnects = [];
    let current = true;
    let currentError = null;
    let disconnectPost = true;
    let requestPost = true;
    let requestObserver = null;
    const transport = Object.freeze({
        isCurrent() {
            if (currentError) { throw currentError; }
            return current;
        },
        postDisconnect(message) {
            disconnects.push(message);
            return current && disconnectPost;
        },
        postRequest(message) {
            requestObserver?.(message);
            requests.push(message);
            return current && requestPost;
        },
    });
    const Solana = module.exports.default;
    const provider = new Solana("solana-generation", transport, initialState);
    const record = module.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000002",
    });
    const target = {
        provider,
        subscribeNotifications: listener => module.exports.subscribeNotifications(provider, listener),
    };
    record.prepareTargets({
        ethereumProvider: {
            provider: {},
            subscribeNotifications: () => () => {},
            withReadyState: () => false,
        },
        solanaProvider: target,
    }).commit();
    return {
        applyDecodedEnvelope: (provider, envelope) => module.exports.applyDecodedEnvelope(
            provider, decodedDelivery(envelope)
        ),
        standardProvider: record.solana,
        target,
        wallet: record.wallet,
        ...module,
        disconnects,
        provider,
        requests,
        setCurrent(value) { current = value; },
        setCurrentError(value) { currentError = value; },
        setDisconnectPost(value) { disconnectPost = value; },
        setRequestPost(value) { requestPost = value; },
        setRequestObserver(value) { requestObserver = value; },
        Solana,
    };
}

function applyEthereumConfiguration(harness, address = "", chainId = "0x1") {
    return harness.applyConfiguration({address, chainId});
}

const firstSolanaKey = "11111111111111111111111111111111";
const secondSolanaKey = "So11111111111111111111111111111111111111112";
const validSignature = "1".repeat(64);

function applySolanaConfiguration(harness, {
    nativeRevision = (harness.Solana.snapshot(harness.provider).nativeRevision ?? -1) + 1,
    publicKey = null,
} = {}) {
    return applyTestConfiguration(
        harness.exports, harness.provider, publicKey === null ? null : {publicKey}, nativeRevision
    );
}

function grantEthereum(harness, id, address, chainId = harness.provider.chainId) {
    applyEthereumConfiguration(harness, address, chainId);
    const state = {revisions: {ethereum: harness.snapshot().nativeRevision, solana: 0},
        ethereum: {address, chainId}, solana: null};
    harness.applyDecodedEnvelope({id, name: "requestAccounts", kind: "result", result: address ? [address] : [], state});
}

function grantSolana(harness, id, publicKey) {
    applySolanaConfiguration(harness, {publicKey});
    const state = {revisions: {ethereum: 0, solana: harness.Solana.snapshot(harness.provider).nativeRevision},
        ethereum: {address: "", chainId: "0x1"}, solana: {publicKey}};
    harness.applyDecodedEnvelope(harness.provider, {id, name: "connect", kind: "result", result: {publicKey}, state});
}

function completeSolanaConnect(harness, pending) {
    if (harness.requests) {
        const message = harness.requests.at(-1);
        const publicKey = harness.Solana.snapshot(harness.provider).publicKey;
        harness.applyDecodedEnvelope(harness.provider, {id: message.id, name: "connect", kind: "result", result: {publicKey}});
    } else {
        const message = pageMessages(harness, "request", "solana").at(-1).message;
        const publicKey = harness.window.bigWalletInpageStableFacadeRecord.snapshots().solana.publicKey;
        dispatchProviderResponse(harness, {id: message.id, provider: "solana", name: "connect", result: {publicKey}});
    }
    return pending;
}

function nativeSolanaConnect(harness, provider = harness.provider || harness.window.solana) {
    return completeSolanaConnect(harness, provider.connect());
}

function publicKey(value = firstSolanaKey) {
    return {toString() { return value; }};
}

function overrideProviderPublicKey(key, behavior) {
    let reads = 0;
    key.stringValue = secondSolanaKey;
    for (const method of ["toString", "toBase58", "toJSON", "toBytes", "toBuffer"]) {
        Object.defineProperty(key, method, {
            configurable: true,
            get() {
                reads += 1;
                if (behavior === "throw") { throw new Error("Public key accessed"); }
                return () => method === "toBytes" || method === "toBuffer"
                    ? new Uint8Array(32).fill(9)
                    : secondSolanaKey;
            },
        });
    }
    return () => reads;
}

function connectedSolanaHarness(publicKey = firstSolanaKey, extraGlobals = {}) {
    const configuration = {isConnected: true, publicKey};
    const harness = solanaHarness(configuration, extraGlobals);
    applySolanaConfiguration(harness, {
        publicKey: configuration.publicKey,
        isConnected: configuration.isConnected,
        nativeRevision: 1,
    });
    return harness;
}

function legacyTransaction(byte, signature = null) {
    const entry = {publicKey: publicKey(), signature};
    return {
        entry,
        transaction: {
            signatures: [entry],
            serializeMessage() { return new Uint8Array([byte]); },
        },
    };
}

function versionedTransaction(byte) {
    const signatures = [new Uint8Array(64)];
    return {
        signatures,
        transaction: {
            message: {
                header: {numRequiredSignatures: 1},
                staticAccountKeys: [publicKey()],
                serialize() { return new Uint8Array([byte]); },
            },
            signatures,
        },
    };
}

function sdkTransactionFixture(kind, wallet, cosigner) {
    const instruction = new solanaSDK.TransactionInstruction({
        keys: [
            {pubkey: wallet.publicKey, isSigner: true, isWritable: false},
            {pubkey: cosigner.publicKey, isSigner: true, isWritable: true},
        ],
        programId: new solanaSDK.PublicKey(firstSolanaKey),
        data: Buffer.from([1]),
    });
    const recentBlockhash = new solanaSDK.PublicKey(
        new Uint8Array(32).fill(3)
    ).toBase58();
    const legacy = kind === "legacy";
    let transaction;
    if (legacy) {
        transaction = new solanaSDK.Transaction({
            feePayer: cosigner.publicKey,
            recentBlockhash,
        }).add(instruction);
        transaction.partialSign(cosigner);
    } else {
        const message = new solanaSDK.TransactionMessage({
            payerKey: cosigner.publicKey,
            recentBlockhash,
            instructions: [instruction],
        });
        transaction = new solanaSDK.VersionedTransaction(
            kind === "v0"
                ? message.compileToV0Message()
                : message.compileToLegacyMessage()
        );
        transaction.sign([cosigner]);
    }
    const deserialize = bytes => legacy
        ? solanaSDK.Transaction.from(bytes)
        : solanaSDK.VersionedTransaction.deserialize(bytes);
    const expected = deserialize(transaction.serialize({
        requireAllSignatures: false,
        verifySignatures: false,
    }));
    if (legacy) {
        expected.partialSign(wallet);
    } else {
        expected.sign([wallet]);
    }
    const signerIndex = legacy
        ? transaction.signatures.findIndex(entry => entry.publicKey.equals(wallet.publicKey))
        : transaction.message.staticAccountKeys.findIndex(key => key.equals(wallet.publicKey));
    assert.equal(signerIndex, 1);
    const cosignature = legacy
        ? transaction.signatures[0].signature
        : transaction.signatures[0];
    const base58 = moduleHarness(base58Source).exports;
    return {
        transaction,
        signatures: transaction.signatures,
        signerEntry: legacy ? transaction.signatures[signerIndex] : null,
        cosignature,
        cosignatureBytes: Buffer.from(cosignature),
        expectedBytes: Buffer.from(expected.serialize()),
        response: base58.encode(legacy
            ? expected.signatures[signerIndex].signature
            : expected.signatures[signerIndex]),
        deserialize,
        legacy,
    };
}

test("OperationRuntime owns exact records and never reuses wire IDs", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation");
    const callerPayload = {method: "first"};
    const first = runtime.register({originalId: 7, payload: callerPayload});
    const second = runtime.register({originalId: 7, payload: {method: "second"}});

    assert.equal(first.wireId, 1);
    assert.equal(second.wireId, 2);
    assert.equal(first.payload, callerPayload);
    assert.deepEqual(callerPayload, {method: "first"});
    assert.equal(runtime.owns({...first}), false);
    assert.equal(runtime.operation(1), first);

    let replacement;
    const thenable = {};
    Object.defineProperty(thenable, "then", {
        get() {
            assert.equal(runtime.owns(first), false);
            if (!replacement) {
                replacement = runtime.register({
                    originalId: 7,
                    payload: {method: "replacement"},
                });
            }
            return undefined;
        },
    });
    assert.equal(runtime.resolve(first, thenable), true);
    assert.equal((await first.promise), thenable);
    assert.equal(replacement.wireId, 3);
    assert.equal(runtime.owns(replacement), true);
    runtime.resolve(second, "second");
    runtime.resolve(replacement, "replacement");
    assert.equal(await second.promise, "second");
    assert.equal(await replacement.promise, "replacement");
});

test("OperationRuntime supports provider-distinct monotonic wire IDs", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation", {
        firstWireId: 2,
        wireIdStep: 2,
    });
    const first = runtime.register({payload: {}});
    const second = runtime.register({payload: {}});
    assert.deepEqual([first.wireId, second.wireId], [2, 4]);
    runtime.resolve(first, true);
    runtime.resolve(second, true);
    await Promise.all([first.promise, second.promise]);
});

test("OperationRuntime rejects copied and foreign operations with matching IDs", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("local");
    const otherRuntime = new Runtime("other");
    const local = runtime.register({payload: {}});
    const foreign = otherRuntime.register({payload: {}});
    assert.equal(local.wireId, foreign.wireId);
    const copied = {...local};

    for (const handle of [copied, foreign]) {
        assert.equal(runtime.owns(handle), false);
        assert.equal(runtime.enqueue(handle), false);
        assert.equal(runtime.resolve(handle, "forged"), false);
        assert.equal(runtime.reject(handle, new Error("forged")), false);
        assert.equal(runtime.operation(local.wireId), local);
    }
    assert.equal(runtime.resolve(local, "local"), true);
    assert.equal(otherRuntime.resolve(foreign, "foreign"), true);
    assert.equal(await local.promise, "local");
    assert.equal(await foreign.promise, "foreign");
});

test("OperationRuntime dispatches and settles each queued operation once", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const runtime = new exports.default("runtime-generation");
    const record = runtime.register({payload: {}});
    assert.equal(runtime.enqueue(record), true);
    assert.equal(runtime.enqueue(record), false);
    assert.equal(runtime.drain(current => {
        assert.equal(current, record);
        assert.equal(runtime.enqueue(current), false);
        assert.equal(runtime.resolve(current, "done"), true);
        assert.equal(runtime.owns(current), false);
        assert.equal(runtime.operation(current.wireId), undefined);
        assert.equal(runtime.resolve(current, "duplicate"), false);
        assert.equal(runtime.reject(current, new Error("duplicate")), false);
    }), 1);
    assert.equal(await record.promise, "done");
});

test("OperationRuntime bounds loading admissions and resets after draining", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    assert.equal(Runtime.maximumLoadingOperations, 64);
    assert.throws(
        () => new Runtime("runtime-generation", {maximumLoadingOperations: 0}),
        /options/
    );
    const runtime = new Runtime("runtime-generation", {
        maximumLoadingOperations: 2,
    });
    const first = runtime.register({payload: {name: "first"}});
    const second = runtime.register({payload: {name: "second"}});
    const overflow = runtime.register({payload: {name: "overflow"}});
    const overflowFailure = overflow.promise.catch(error => error.message);

    assert.equal(runtime.enqueue(first), true);
    assert.equal(runtime.enqueue(second), true);
    assert.equal(runtime.enqueue(overflow), false);
    runtime.reject(overflow, new Error("loading limit"));

    const order = [];
    runtime.drain(record => {
        order.push(record.payload.name);
        runtime.resolve(record, true);
    });
    assert.deepEqual(order, ["first", "second"]);
    assert.equal(await overflowFailure, "loading limit");
    assert.deepEqual(await Promise.all([first.promise, second.promise]), [true, true]);
    assert.equal(runtime.phase, "ready");

    const ready = runtime.register({payload: {name: "ready"}});
    assert.equal(runtime.enqueue(ready), false);
    runtime.resolve(ready, true);
    assert.equal(await ready.promise, true);
});

test("OperationRuntime counts reentrant loading admissions in one FIFO", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation", {
        maximumLoadingOperations: 2,
    });
    const first = runtime.register({payload: {name: "first"}});
    assert.equal(runtime.enqueue(first), true);
    const order = [];
    let reentrant;
    let overflow;
    let overflowFailure;

    runtime.drain(record => {
        order.push(record.payload.name);
        if (record === first) {
            assert.equal(runtime.drain(() => assert.fail("nested drain")), 0);
            assert.equal(runtime.failLoading(new Error("not loading")), false);
            reentrant = runtime.register({payload: {name: "reentrant"}});
            assert.equal(runtime.enqueue(reentrant), true);
            overflow = runtime.register({payload: {name: "overflow"}});
            overflowFailure = overflow.promise.catch(error => error.message);
            assert.equal(runtime.enqueue(overflow), false);
            runtime.reject(overflow, new Error("loading limit"));
        }
        runtime.resolve(record, true);
    });

    assert.deepEqual(order, ["first", "reentrant"]);
    assert.equal(await first.promise, true);
    assert.equal(await reentrant.promise, true);
    assert.equal(await overflowFailure, "loading limit");
});

test("OperationRuntime retirement during dispatch rejects queued work once", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation");
    const first = runtime.register({payload: {name: "first"}});
    const queued = runtime.register({payload: {name: "queued"}});
    let rejections = 0;
    const failures = [first, queued].map(record => record.promise.catch(error => {
        rejections += 1;
        return error.message;
    }));
    assert.equal(runtime.enqueue(first), true);
    assert.equal(runtime.enqueue(queued), true);
    const order = [];
    runtime.drain(record => {
        order.push(record.payload.name);
        assert.equal(runtime.retire(new Error("retired")), 2);
        assert.equal(runtime.resolve(record, "late"), false);
    });
    assert.deepEqual(order, ["first"]);
    assert.deepEqual(await Promise.all(failures), ["retired", "retired"]);
    assert.equal(rejections, 2);
    for (const record of [first, queued]) {
        assert.equal(runtime.owns(record), false);
        assert.equal(runtime.resolve(record, "late"), false);
        assert.equal(runtime.reject(record, new Error("late")), false);
    }
    assert.equal(runtime.phase, "retired");
    assert.equal(runtime.retire(), 0);
    assert.throws(() => runtime.register({}), /retired/);
});

test("OperationRuntime drains a reentrant FIFO and rejects dispatch failures", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation");
    const nested = runtime.register({originalId: 1, payload: {name: "nested"}});
    const outer = runtime.register({
        originalId: 1,
        payload: {name: "outer"},
    });
    assert.deepEqual([nested.wireId, outer.wireId], [1, 2]);
    runtime.enqueue(nested);
    runtime.enqueue(outer);
    const failed = outer.promise.catch(error => error.message);
    let reentrant;
    const order = [];
    runtime.drain(record => {
        order.push(record.payload.name);
        if (record === nested) {
            reentrant = runtime.register({
                originalId: 1,
                payload: {name: "reentrant"},
            });
            assert.equal(runtime.enqueue(reentrant), true);
            runtime.resolve(record, true);
        } else if (record === outer) {
            throw new Error("dispatch failed");
        } else {
            runtime.resolve(record, true);
        }
    });

    assert.deepEqual(order, ["nested", "outer", "reentrant"]);
    assert.equal(runtime.phase, "ready");
    assert.equal(await failed, "dispatch failed");
    assert.equal(await nested.promise, true);
    assert.equal(await reentrant.promise, true);
});

test("OperationRuntime recovers loading failures, retires, and keeps IDs monotonic", async () => {
    const {exports} = moduleHarness(operationRuntimeSource);
    const Runtime = exports.default;
    const runtime = new Runtime("runtime-generation", {maximumLoadingOperations: 1});
    const first = runtime.register({payload: {}});
    const firstRejected = first.promise.catch(error => error.message);
    assert.equal(runtime.enqueue(first), true);
    assert.equal(runtime.failLoading(new Error("reset")), true);
    assert.equal(runtime.phase, "failed");
    assert.throws(() => runtime.register({}), /reset/);
    assert.equal(runtime.owns(first), false);
    assert.equal(runtime.resolve(first, "late"), false);
    assert.equal(runtime.reject(first, new Error("late")), false);
    assert.equal(await firstRejected, "reset");
    runtime.activate();
    const second = runtime.register({payload: {}});
    assert.equal(second.wireId, 2);
    assert.equal(runtime.enqueue(second), true);
    const secondRejected = second.promise.catch(error => error.message);
    assert.equal(runtime.retire(new Error("retired")), 1);
    assert.equal(runtime.owns(second), false);
    assert.equal(runtime.resolve(second, "late"), false);
    assert.equal(runtime.reject(second, new Error("late")), false);
    assert.equal(await secondRejected, "retired");
    runtime.activate();
    assert.equal(runtime.retire(), 0);
    assert.equal(runtime.phase, "retired");
    assert.throws(() => runtime.register({payload: {}}), /retired/);
});


test("Ethereum retires queued RPC work when transport returns false", async () => {
    const h = ethereumHarness();
    h.setRPCObserver(() => h.setCurrent(false));
    const first = h.provider.request({method: "eth_blockNumber"});
    const second = h.provider.request({method: "eth_gasPrice"});
    const rejected = Promise.all([
        assert.rejects(first, error => error.code === 4900),
        assert.rejects(second, error => error.code === 4900),
    ]);

    applyEthereumConfiguration(h);
    await rejected;
    assert.equal(h.rpc.length, 1);
    assert.equal(h.snapshot().phase, "retired");
});

for (const queued of [false, true]) {
    test(`Ethereum RPC transport exceptions preserve subsequent work queued=${queued}`, async () => {
        const h = ethereumHarness();
        if (!queued) { applyEthereumConfiguration(h); }
        const failure = new Error("RPC transport failed");
        h.setRPCObserver(() => {
            h.setRPCObserver(null);
            throw failure;
        });
        const first = h.provider.request({method: "eth_blockNumber"});
        const rejected = assert.rejects(first, error => error === failure);
        const second = h.provider.request({method: "eth_gasPrice"});
        if (queued) { applyEthereumConfiguration(h); }

        await rejected;
        assert.equal(h.isReady(), true);
        assert.equal(h.rpc.length, 2);
        h.applyDecodedEnvelope({id: h.rpc[1].message.id, kind: "result", result: "0x20"});
        assert.equal(await second, "0x20");
    });
}

for (const change of ["account", "chain"]) {
    test(`Ethereum preserves a posted RPC across a ${change} update`, async () => {
        const h = ethereumHarness();
        const firstAddress = "0x0000000000000000000000000000000000000001";
        const secondAddress = "0x0000000000000000000000000000000000000002";
        applyEthereumConfiguration(h, firstAddress, "0x1");
        const first = h.provider.request({method: "eth_blockNumber"});

        const address = change === "account" ? secondAddress : firstAddress;
        const chainId = change === "chain" ? "0x2" : "0x1";
        applyEthereumConfiguration(h, address, chainId);
        const second = h.provider.request({method: "eth_blockNumber"});

        assert.equal(h.rpc[0].message.chainId, "0x1");
        assert.equal(h.rpc[1].message.chainId, chainId);
        h.applyDecodedEnvelope({id: h.rpc[1].message.id, kind: "result", result: "new"});
        h.applyDecodedEnvelope({id: h.rpc[0].message.id, kind: "result", result: "old"});
        assert.deepEqual(await Promise.all([first, second]), ["old", "new"]);
        assert.equal(h.provider.chainId, chainId);
        assert.equal(h.provider.selectedAddress, address);
    });
}

test("Ethereum RPC preserves its observed chain across caller serialization", async () => {
    for (const chainChanges of [["0x2"], ["0x2", "0x1"]]) {
        const h = ethereumHarness();
        applyEthereumConfiguration(h);
        let serializationCalls = 0;
        const pending = h.provider.request({
            method: "eth_custom",
            params: [{
                toJSON() {
                    serializationCalls += 1;
                    for (const chainId of chainChanges) {
                        applyEthereumConfiguration(h, "", chainId);
                    }
                    return {value: 7};
                },
            }],
        });

        assert.equal(serializationCalls, 1);
        if (chainChanges.at(-1) !== "0x1") {
            await assert.rejects(pending, {code: 4100});
            assert.equal(h.rpc.length, 0);
            continue;
        }
        assert.equal(h.rpc.length, 1);
        const {message} = h.rpc[0];
        assert.equal(message.chainId, chainChanges.at(-1));
        assert.deepEqual(JSON.parse(message.body).params, [{value: 7}]);
        h.applyDecodedEnvelope({id: message.id, kind: "result", result: true});
        assert.equal(await pending, true);
    }
});

for (const hook of ["length", "item", "toJSON"]) {
    test(`Ethereum batches retain one chain baseline before the ${hook} hook`, async () => {
        for (const chainChanges of [["0x2"], ["0x2", "0x1"]]) {
            const harness = ethereumHarness();
            applyEthereumConfiguration(harness);
            let hookCalls = 0;
            const changeChain = () => {
                hookCalls += 1;
                for (const chainId of chainChanges) { applyEthereumConfiguration(harness, "", chainId); }
            };
            const first = {id: "first", jsonrpc: "2.0", method: "eth_call", params: [{to: firstEthereumAddress}, "latest"]};
            const inputs = [
                first,
                {id: "second", jsonrpc: "2.0", method: "eth_getBalance", params: [firstEthereumAddress, "latest"]},
                {jsonrpc: "2.0", method: "eth_blockNumber"},
                {id: "local", jsonrpc: "2.0", method: "eth_chainId"},
            ];
            let payload = inputs;
            if (hook === "length") {
                payload = new Proxy(inputs, {
                    get(target, name, receiver) {
                        if (name === "length") { changeChain(); }
                        return Reflect.get(target, name, receiver);
                    },
                });
            } else if (hook === "item") {
                Object.defineProperty(inputs, 0, {get() { changeChain(); return first; }});
            } else {
                first.params[0].toJSON = () => { changeChain(); return {to: firstEthereumAddress}; };
            }
            const pending = new Promise((resolve, reject) => harness.provider.sendAsync(payload,
                (error, results) => error ? reject(error) : resolve(results)));
            assert.equal(hookCalls, 1);
            const changed = chainChanges.at(-1) !== "0x1";
            assert.deepEqual(harness.rpc.map(({message}) => JSON.parse(message.body).method),
                changed ? [] : ["eth_call", "eth_getBalance", "eth_blockNumber"]);
            for (const {message} of harness.rpc) {
                assert.equal(message.chainId, "0x1");
                harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x7"});
            }
            const results = normalized(await pending);
            assert.deepEqual(results.map(result => result.id), ["first", "second", "local"]);
            for (const result of results.slice(0, 2)) {
                if (changed) { assert.equal(result.error.code, 4100); }
                else { assert.equal(result.result, "0x7"); }
            }
            assert.equal(results[2].result, chainChanges.at(-1));
        }
    });
}

for (const change of ["account", "revision"]) {
    test(`Ethereum batches retain their authorization before an earlier item changes ${change}`, async () => {
        const harness = ethereumHarness();
        applyEthereumConfiguration(harness, firstEthereumAddress);
        const inputs = [
            {id: "local", method: "eth_accounts", params: [{toJSON() {
                applyEthereumConfiguration(harness, change === "account" ? secondEthereumAddress : firstEthereumAddress);
                return {};
            }}]},
            {id: "revoke", method: "wallet_revokePermissions", params: [{eth_accounts: {}}]},
        ];
        if (change === "account") { inputs.push({id: "sign", method: "personal_sign", params: ["0x01"]}); }
        const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
            (error, replies) => error ? reject(error) : resolve(replies)));
        assert.equal(harness.disconnects.length, 0);
        assert.equal(harness.requests.length, 0);
        const results = normalized(await pending);
        assert.deepEqual(results[0].result, [change === "account" ? secondEthereumAddress : firstEthereumAddress]);
        for (const result of results.slice(1)) { assert.equal(result.error.code, 4100); }
    });
}

for (const changeAfterFirst of [false, true]) {
    test(`Ethereum unknown batches bind their first configuration during serialization changed=${changeAfterFirst}`, async () => {
        const harness = ethereumHarness();
        const inputs = [
            {id: "first", method: "eth_call", params: [{toJSON() {
                applyEthereumConfiguration(harness, firstEthereumAddress, "0xa");
                return {to: firstEthereumAddress};
            }}, "latest"]},
            {id: "second", method: "eth_getBalance", params: {toJSON() {
                if (changeAfterFirst) { applyEthereumConfiguration(harness, firstEthereumAddress, "0xb"); }
                return [firstEthereumAddress, "latest"];
            }}},
            {id: "local", method: "eth_chainId"},
        ];
        const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
            (error, results) => error ? reject(error) : resolve(results)));
        assert.deepEqual(harness.rpc.map(({message}) => JSON.parse(message.body).method),
            changeAfterFirst ? ["eth_call"] : ["eth_call", "eth_getBalance"]);
        for (const {message} of harness.rpc) {
            assert.equal(message.chainId, "0xa");
            harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x7"});
        }
        const results = normalized(await pending);
        assert.deepEqual(results.map(result => result.id), ["first", "second", "local"]);
        assert.equal(results[0].result, "0x7");
        if (changeAfterFirst) { assert.equal(results[1].error.code, 4100); }
        else { assert.equal(results[1].result, "0x7"); }
        assert.equal(results[2].result, changeAfterFirst ? "0xb" : "0xa");
    });
}

for (const reentry of ["configuration callback", "first dispatch"]) {
    test(`queued Ethereum unknown batches bind before ${reentry} changes the chain`, async () => {
        const harness = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: false});
        const changeChain = () => applyEthereumConfiguration(harness, firstEthereumAddress, "0xb");
        if (reentry === "configuration callback") {
            harness.provider.on("chainChanged", chainId => { if (chainId === "0xa") { changeChain(); } });
        } else {
            harness.setRPCObserver(() => {
                harness.setRPCObserver(null);
                changeChain();
            });
        }
        const pending = new Promise((resolve, reject) => harness.provider.sendAsync([
            {id: "first", method: "eth_blockNumber"},
            {id: "second", method: "eth_gasPrice"},
            {id: "local", method: "eth_chainId"},
        ], (error, results) => error ? reject(error) : resolve(results)));
        assert.equal(harness.rpc.length, 0);

        applyEthereumConfiguration(harness, firstEthereumAddress, "0xa");

        assert.deepEqual(harness.rpc.map(({message}) => JSON.parse(message.body).method),
            reentry === "first dispatch" ? ["eth_blockNumber"] : []);
        for (const {message} of harness.rpc) {
            assert.equal(message.chainId, "0xa");
            harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x7"});
        }
        const results = normalized(await pending);
        if (reentry === "first dispatch") { assert.equal(results[0].result, "0x7"); }
        else { assert.equal(results[0].error.code, 4100); }
        assert.equal(results[1].error.code, 4100);
        assert.equal(results[2].result, "0xb");
        const fresh = new Promise((resolve, reject) => harness.provider.sendAsync([
            {id: "fresh", method: "eth_blockNumber"},
        ], (error, replies) => error ? reject(error) : resolve(replies)));
        const request = harness.rpc.at(-1).message;
        assert.equal(request.chainId, "0xb");
        harness.applyDecodedEnvelope({id: request.id, kind: "result", result: "0x8"});
        assert.equal((await fresh)[0].result, "0x8");
    });
}

for (const adapter of ["request", "sendAsync"]) {
    for (const reentry of ["configuration callback", "earlier dispatch"]) {
        test(`queued Ethereum ${adapter} binds its first chain before ${reentry}`, async () => {
            const harness = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: false});
            let earlier;
            const changeChain = () => applyEthereumConfiguration(harness, firstEthereumAddress, "0xb");
            if (reentry === "configuration callback") {
                harness.provider.on("chainChanged", chainId => { if (chainId === "0xa") { changeChain(); } });
            } else {
                earlier = harness.provider.request({method: "eth_blockNumber"});
                harness.setRPCObserver(() => {
                    harness.setRPCObserver(null);
                    changeChain();
                });
            }
            const payload = {id: "read", method: "eth_getBalance", params: [firstEthereumAddress, "latest"]};
            const pending = adapter === "request" ? harness.provider.request(payload)
                : new Promise((resolve, reject) => harness.provider.sendAsync(payload,
                    (error, result) => error ? reject(error) : resolve(result)));
            const rejected = assert.rejects(pending, {code: 4100});

            applyEthereumConfiguration(harness, firstEthereumAddress, "0xa");

            assert.equal(harness.rpc.length, earlier ? 1 : 0);
            if (earlier) {
                const {message} = harness.rpc[0];
                assert.equal(message.chainId, "0xa");
                harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x7"});
                assert.equal(await earlier, "0x7");
            }
            await rejected;
            const fresh = harness.provider.request({method: "eth_gasPrice"});
            const {message} = harness.rpc.at(-1);
            assert.equal(message.chainId, "0xb");
            harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x8"});
            assert.equal(await fresh, "0x8");
        });
    }
}

for (const method of ["personal_sign", "eth_signTypedData_v4", "eth_sendTransaction"]) {
    test(`Ethereum ${method} retains a known disconnected batch baseline`, async () => {
        for (const copied of [false, true]) {
            const harness = ethereumHarness(copied
                ? {address: "", chainId: "0x1", hasKnownAuthorization: true} : null);
            if (!copied) { applyEthereumConfiguration(harness); }
            const params = method === "personal_sign" ? ["0x01", firstEthereumAddress]
                : method === "eth_signTypedData_v4" ? [firstEthereumAddress, "{}"]
                    : [{from: firstEthereumAddress, to: secondEthereumAddress}];
            const pending = new Promise((resolve, reject) => harness.provider.sendAsync([
                {id: "local", method: "eth_accounts", params: [{toJSON() {
                    applyEthereumConfiguration(harness, firstEthereumAddress);
                    return {};
                }}]},
                {id: "sign", method, params},
            ], (error, results) => error ? reject(error) : resolve(results)));

            assert.equal(harness.requests.length, 0);
            const results = normalized(await pending);
            assert.deepEqual(results[0].result, [firstEthereumAddress]);
            assert.equal(results[1].error.code, 4100);
        }
    });
}

for (const changeAfterFirst of [false, true]) {
    test(`copied Ethereum batches bind their first revision changed=${changeAfterFirst}`, async () => {
        for (const address of [firstEthereumAddress, ""]) {
            const harness = ethereumHarness({address, chainId: "0x1", hasKnownAuthorization: true});
            const pending = new Promise((resolve, reject) => harness.provider.sendAsync([
                {id: "local", method: "eth_accounts", params: [{toJSON() {
                    applyEthereumConfiguration(harness, address);
                    return {};
                }}]},
                {id: "revoke", method: "wallet_revokePermissions", params: {toJSON() {
                    if (changeAfterFirst) { applyEthereumConfiguration(harness, address); }
                    return [{eth_accounts: {}}];
                }}},
            ], (error, results) => error ? reject(error) : resolve(results)));

            assert.equal(harness.disconnects.length, changeAfterFirst ? 0 : 1);
            if (!changeAfterFirst) {
                const [message] = harness.disconnects;
                assert.equal(message.observedRevision, 0);
                harness.applyDecodedEnvelope({id: message.id, kind: "result", name: "revokePermissions", result: null});
            }
            const results = normalized(await pending);
            assert.deepEqual(results[0].result, address ? [address] : []);
            if (changeAfterFirst) { assert.equal(results[1].error.code, 4100); }
            else { assert.equal(results[1].result, null); }
        }
    });
}

test("Ethereum waits for configuration and supports local and RPC methods", async () => {
    const harness = ethereumHarness();
    const chain = harness.provider.request({id: 1, method: "eth_chainId"});
    const accounts = harness.provider.request({id: 2, method: "eth_accounts"});
    const block = harness.provider.request({
        id: 3,
        method: "eth_blockNumber",
        params: [],
    });

    assert.equal(harness.isReady(), false);
    assert.equal(harness.rpc.length, 0);
    applyEthereumConfiguration(harness, "", "0x2");
    assert.equal(await chain, "0x2");
    assert.deepEqual(normalized(await accounts), []);
    assert.equal(harness.rpc.length, 1);
    assert.equal(harness.rpc[0].generation, "ethereum-generation");
    assert.deepEqual(JSON.parse(harness.rpc[0].message.body), {
        id: harness.rpc[0].message.id,
        jsonrpc: "2.0",
        method: "eth_blockNumber",
        params: [],
    });
    harness.applyDecodedEnvelope({
        id: harness.rpc[0].message.id,
        kind: "result",
        result: "0x10",
    });
    assert.equal(await block, "0x10");
});

test("Ethereum bounds loading work without retiring the ready provider", async () => {
    const harness = ethereumHarness();
    const requests = Array.from({length: 65}, () => {
        return harness.provider.request({method: "eth_chainId"});
    });
    const overflow = assert.rejects(requests[64], error =>
        error.code === -32005 && error.data.reason === "busy" && error.data.dispatched === false);

    applyEthereumConfiguration(harness, "", "0x2");
    assert.deepEqual(
        await Promise.all(requests.slice(0, 64)),
        Array(64).fill("0x2")
    );
    await overflow;
    assert.equal(await harness.provider.request({method: "eth_chainId"}), "0x2");
});

test("Ethereum batch reports startup queue overflow for the undispatched item", async () => {
    const harness = ethereumHarness();
    const inputs = Array.from({length: 65}, (_, id) => ({id, method: "eth_chainId"}));
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, result) => error ? reject(error) : resolve(result)));
    applyEthereumConfiguration(harness, "", "0x2");
    const results = normalized(await pending);
    assert.deepEqual(results.slice(0, 64), inputs.slice(0, 64).map(({id}) => ({id, jsonrpc: "2.0", result: "0x2"})));
    assert.deepEqual(results[64], {id: 64, jsonrpc: "2.0", error: {
        code: -32005, message: "Too many pending RPC requests", data: {reason: "busy", dispatched: false},
    }});
});

test("Ethereum startup queue overflow ignores inherited serializers for requests and batches", async () => {
    const harness = ethereumHarness();
    const queued = Array.from({length: 64}, () => harness.provider.request({method: "eth_chainId"}));
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    prototype.toJSON = () => { calls += 1; throw new Error("Inherited serializer called"); };
    try {
        for (const adapter of ["request", "batch"]) {
            const {error} = await ethereumRequestOutcome(harness.provider, adapter, {id: 65, method: "eth_chainId"});
            assert.equal(error.code, -32005);
            assert.equal(error.data.reason, "busy");
            assert.equal(error.data.dispatched, false);
        }
        assert.equal(calls, 0);
    } finally {
        delete prototype.toJSON;
    }
    applyEthereumConfiguration(harness, "", "0x2");
    assert.deepEqual(await Promise.all(queued), Array(64).fill("0x2"));
});

test("Ethereum rejects oversized RPC before transport while local reads and approvals remain usable", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    await assert.rejects(harness.provider.request({
        method: "vendor_largeRequest",
        params: {payload: "é".repeat(rpcPolicy.maximumRequestBytes / 2)},
    }), error => error.code === -32005 && error.data?.reason === "request_too_large" && error.data.dispatched === false);
    assert.equal(harness.rpc.length, 0);
    assert.equal(await harness.provider.request({method: "eth_chainId"}), "0x1");
    const connection = harness.provider.request({method: "eth_requestAccounts"});
    const address = "0x0000000000000000000000000000000000000001";
    grantEthereum(harness, harness.requests.at(-1).id, address);
    assert.deepEqual(normalized(await connection), [address]);
});

test("Ethereum forwards RPC after charCodeAt is replaced", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    vm.runInContext(`String.prototype.charCodeAt = function () {
        throw new Error("Replaced charCodeAt");
    };`, harness.context);
    const params = ["é中😀"];
    const pending = harness.provider.request({method: "vendor_method", params});
    pending.catch(() => {});
    assert.equal(harness.rpc.length, 1);
    const {message} = harness.rpc[0];
    assert.deepEqual(JSON.parse(message.body).params, params);
    harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "ok"});
    assert.equal(await pending, "ok");
});

test("Ethereum legacy batches preserve opaque vendor parameters and caller IDs through individual RPCs", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const inputs = [
        {id: "vendor", method: "vendor_unknownMutation", params: {named: [1, "value"]}},
        {method: "eth_sendRawTransactionSync", params: ["0x01"]},
        {id: null, method: "eth_sendUserOperation", params: null},
        {id: "scalar", method: "vendor_method", params: false},
        {id: "trace", method: "debug_traceTransaction"},
    ];
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, result) => error ? reject(error) : resolve(result)));
    assert.equal(harness.rpc.length, inputs.length);
    for (const [index, {message}] of harness.rpc.entries()) {
        assert.equal(message.id % 2, 1);
        const parsed = JSON.parse(message.body);
        assert.deepEqual(parsed, {id: message.id, jsonrpc: "2.0", method: inputs[index].method,
            ...(Object.hasOwn(inputs[index], "params") ? {params: inputs[index].params} : {})});
    }
    for (const [index, {message}] of [...harness.rpc.entries()].reverse()) {
        harness.applyDecodedEnvelope({id: message.id, kind: "result", result: `result-${index}`});
    }
    assert.deepEqual(normalized(await pending), inputs.map((input, index) => ({
        id: Object.hasOwn(input, "id") ? input.id : harness.rpc[index].message.id,
        jsonrpc: "2.0", result: `result-${index}`,
    })));
});

test("Ethereum batch validates versioned JSON-RPC envelopes before dispatch", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const invalid = [
        {jsonrpc: "2.0", id: 0, method: "eth_blockNumber", params: 1},
        {jsonrpc: "2.0", id: "sign", method: "eth_sign", params: null},
        {jsonrpc: "2.0", id: null, method: "eth_requestAccounts", params: false},
        {jsonrpc: null, id: "invalid-version", method: "eth_blockNumber"},
        {jsonrpc: undefined, id: "undefined-version", method: "eth_blockNumber"},
        {jsonrpc: "3.0", method: "eth_requestAccounts"},
        Object.assign([], {jsonrpc: "2.0", id: "array", method: "eth_chainId"}),
    ];
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync([
        ...invalid,
        {jsonrpc: "2.0", id: "disabled", method: "eth_sign", params: []},
        {jsonrpc: "2.0", id: "valid", method: "vendor_method", params: {named: true}},
    ], (error, result) => error ? reject(error) : resolve(result)));
    assert.equal(harness.requests.length, 0);
    assert.equal(harness.rpc.length, 1);
    const {message} = harness.rpc[0];
    assert.deepEqual(JSON.parse(message.body).params, {named: true});
    harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "ok"});
    assert.deepEqual(normalized(await pending), [
        ...invalid.map(({id}) => ({id: id ?? null, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}})),
        {id: "disabled", jsonrpc: "2.0", error: {code: 4200, message: "Big Wallet does not support eth_sign"}},
        {id: "valid", jsonrpc: "2.0", result: "ok"},
    ]);
});

test("Ethereum batch dispatches JSON-RPC notifications without exposing their wire IDs", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const inputs = [
        {jsonrpc: "2.0", id: undefined, method: "eth_sendRawTransaction", params: ["0x01"]},
        {jsonrpc: "2.0", id: 1, method: "eth_blockNumber"},
        {jsonrpc: "2.0", method: "eth_blockNumber"},
        {jsonrpc: "2.0", id: null, method: "eth_chainId"},
        {jsonrpc: "2.0"},
        {jsonrpc: "2.0", method: "eth_blockNumber", params: 1},
        {jsonrpc: "2.0", method: "eth_sign", params: 1},
    ];
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, results) => error ? reject(error) : resolve(results)));
    assert.equal(harness.rpc.length, 3);
    const [rejected, identified, completed] = harness.rpc.map(entry => entry.message);
    assert.equal(rejected.id, inputs[1].id);
    harness.applyDecodedEnvelope({id: completed.id, kind: "result", result: "0x2"});
    harness.applyDecodedEnvelope({id: identified.id, kind: "result", result: "0x3"});
    harness.applyDecodedEnvelope({id: rejected.id, kind: "error", error: {code: -32000, message: "Rejected"}});
    const invalid = {id: null, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}};
    assert.deepEqual(normalized(await pending), [
        {id: 1, jsonrpc: "2.0", result: "0x3"},
        {id: null, jsonrpc: "2.0", result: "0x1"},
        invalid, invalid, invalid,
    ]);
});

test("Ethereum returns one invalid-request error for an empty batch", async () => {
    const harness = ethereumHarness();
    const result = await new Promise((resolve, reject) => harness.provider.sendAsync([],
        (error, result) => error ? reject(error) : resolve(result)));
    assert.deepEqual(normalized(result), {jsonrpc: "2.0", id: null, error: {code: -32600, message: "Invalid request"}});
});

test("Ethereum completes a notification-only batch without a response payload", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const result = await new Promise((resolve, reject) => harness.provider.sendAsync([
        {jsonrpc: "2.0", id: undefined, method: "eth_chainId"},
        {jsonrpc: "2.0", method: "eth_sign"},
    ], (error, results) => error ? reject(error) : resolve(results)));
    assert.equal(result, undefined);
});

test("Ethereum omits notifications that exceed the approval depth limit", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    let extra = 0;
    for (let level = 0; level < 64; level++) { extra = [extra]; }
    const transaction = {jsonrpc: "2.0", method: "eth_sendTransaction", params: [{value: "0x1", extra}]};
    const chain = {jsonrpc: "2.0", method: "wallet_addEthereumChain", params: [{chainId: "0x2", extra}]};
    const batch = inputs => new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, results) => error ? reject(error) : resolve(results)));
    assert.equal(await batch([transaction, chain]), undefined);
    assert.deepEqual(normalized(await batch([transaction, {...chain, id: 7}])), [
        {id: 7, jsonrpc: "2.0", error: {code: -32602, message: "Invalid parameters"}},
    ]);
    assert.equal(harness.requests.length, 0);
});

test("Ethereum batch reads inherited JSON-RPC versions once per item", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    class ChainRequest {
        method = "eth_chainId";
        versionReads = 0;
        get jsonrpc() {
            this.versionReads += 1;
            return "2.0";
        }
    }
    const notification = new ChainRequest();
    const malformed = Object.assign(new ChainRequest(), {id: "bad-params", params: false});
    const result = await new Promise((resolve, reject) => harness.provider.sendAsync([notification, malformed],
        (error, replies) => error ? reject(error) : resolve(replies)));
    assert.deepEqual(normalized(result), [{jsonrpc: "2.0", id: "bad-params", error: {code: -32600, message: "Invalid request"}}]);
    assert.equal(notification.versionReads, 1);
    assert.equal(malformed.versionReads, 1);
});

test("Ethereum ignores terminal envelopes until an operation is dispatched", async () => {
    const harness = ethereumHarness();
    const request = harness.provider.request({
        method: "eth_sendTransaction",
        params: [{value: "0x1"}],
    });
    assert.equal(harness.applyDecodedEnvelope({
        id: 1,
        kind: "result",
        name: "signTransaction",
        result: "forged",
    }), false);
    assert.equal(harness.requests.length, 0);
    applyEthereumConfiguration(harness);
    assert.equal(harness.requests.length, 1);
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signTransaction",
        result: "0xhash",
    });
    assert.equal(await request, "0xhash");
});

test("Ethereum batch reports a busy item alongside completed submissions", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const inputs = Array.from({length: rpcPolicy.maximumOutstandingPerOrigin + 1}, (_, id) => ({
        id, method: id === 0 ? "eth_sendRawTransaction" : "eth_blockNumber",
    }));
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, results) => error ? reject(error) : resolve(results)));
    const busy = {code: -32005, message: "Too many pending RPC requests", data: {reason: "busy", dispatched: false}};
    const last = inputs.length - 1;
    harness.applyDecodedEnvelope({id: harness.rpc[last].message.id, kind: "error", error: busy});
    for (let index = 0; index < last; index++) {
        harness.applyDecodedEnvelope({id: harness.rpc[index].message.id, kind: "result",
            result: index === 0 ? "0xhash" : "0x10"});
    }
    assert.deepEqual(normalized(await pending), inputs.map(({id}) => ({
        id, jsonrpc: "2.0", ...(id === last ? {error: busy} : {result: id === 0 ? "0xhash" : "0x10"}),
    })));
});

test("Ethereum batch normalizes caller input exceptions without inspecting their errors", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    let errorReads = 0;
    const callerError = Object.fromEntries(["code", "message", "data"].map(key => [key, null]));
    for (const key of Object.keys(callerError)) {
        Object.defineProperty(callerError, key, {get() { errorReads += 1; throw new Error("unreadable error"); }});
    }
    const inputs = [
        {id: 1, method: "eth_sendRawTransaction", params: ["0x01"]},
        null,
        {get id() { throw callerError; }, method: "eth_blockNumber"},
        {id: 3, get jsonrpc() { throw callerError; }, method: "eth_blockNumber"},
        {id: 4, get method() { throw callerError; }},
        {id: 5, method: "eth_blockNumber", get params() { throw callerError; }},
        {id: 6, method: "eth_blockNumber", params: {toJSON() { throw callerError; }}},
        {id: 7, method: "eth_chainId"},
    ];
    Object.defineProperty(inputs, 1, {get() { throw callerError; }});
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, results) => error ? reject(error) : resolve(results)));
    assert.equal(harness.rpc.length, 1);
    harness.applyDecodedEnvelope({id: harness.rpc[0].message.id, kind: "result", result: "0xhash"});
    assert.deepEqual(normalized(await pending), [
        {id: 1, jsonrpc: "2.0", result: "0xhash"},
        {id: null, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}},
        {id: null, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}},
        {id: 3, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}},
        {id: 4, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}},
        {id: 5, jsonrpc: "2.0", error: {code: -32602, message: "Invalid parameters"}},
        {id: 6, jsonrpc: "2.0", error: {code: -32602, message: "Invalid parameters"}},
        {id: 7, jsonrpc: "2.0", result: "0x1"},
    ]);
    assert.equal(errorReads, 0);
});

test("Ethereum batch preserves decoded RPC errors including wide codes and nested data", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const codes = [2 ** 53, -(2 ** 53)];
    const data = {reason: "Rejected", details: [{transaction: "0x01", retryable: false}, null]};
    const inputs = codes.map((_, id) => ({id, method: "eth_blockNumber"}));
    const pending = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, results) => error ? reject(error) : resolve(results)));
    for (const [index, {message}] of harness.rpc.entries()) {
        harness.applyDecodedEnvelope({id: message.id, kind: "error", error: {code: codes[index], message: "Custom rejection", data}});
    }
    assert.deepEqual(normalized(await pending), codes.map((code, id) => ({
        id, jsonrpc: "2.0", error: {code, message: "Custom rejection", data},
    })));
});

test("Ethereum batch rejects invalid IDs before dispatch", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const invalidIDs = [true, {}, NaN, Infinity, 1n];
    const inputs = [
        ...invalidIDs.map(id => ({id, method: "eth_blockNumber"})),
        {id: 1.5, method: "eth_chainId"},
    ];
    const results = new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, batch) => error ? reject(error) : resolve(batch)));
    assert.equal(harness.rpc.length, 0);
    assert.deepEqual(JSON.parse(JSON.stringify(await results)), [
        ...invalidIDs.map(() => ({id: null, jsonrpc: "2.0", error: {code: -32600, message: "Invalid request"}})),
        {id: 1.5, jsonrpc: "2.0", result: "0x1"},
    ]);
});

test("Ethereum rejects wallet-named terminals for RPC operations", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const address = "0x0000000000000000000000000000000000000001";
    const request = harness.provider.request({
        method: "eth_blockNumber",
        params: [],
    });
    harness.applyDecodedEnvelope({
        id: harness.rpc[0].message.id,
        kind: "result",
        name: "requestAccounts",
        result: [address],
    });
    await assert.rejects(request, error => error.code === -32603);
    assert.equal(harness.provider.selectedAddress, null);
});

test("Ethereum keeps the standard legacy adapters and public properties", async () => {
    const harness = ethereumHarness();
    const sent = harness.provider.send({id: 10, method: "eth_chainId"});
    const asyncResponse = new Promise((resolve, reject) => {
        harness.provider.sendAsync(
            {id: "async", method: "eth_accounts"},
            (error, result) => error ? reject(error) : resolve(result)
        );
    });
    applyEthereumConfiguration(harness, "", "0xa");
    assert.equal(await sent, "0xa");
    assert.deepEqual(normalized(await asyncResponse), {
        id: "async",
        jsonrpc: "2.0",
        result: [],
    });
    assert.equal(harness.provider.isMetaMask, true);
    assert.equal(harness.provider.isBigWallet, true);
    assert.equal(harness.provider.networkVersion, "10");
    assert.equal(harness.provider.selectedAddress, null);
    assert.equal(harness.provider.isConnected(), true);
    assert.equal(await harness.provider.isUnlocked(), true);

    const enabled = harness.provider.enable();
    assert.equal(harness.requests.at(-1).name, "requestAccounts");
    grantEthereum(harness, harness.requests.at(-1).id, "0x0000000000000000000000000000000000000001");
    assert.deepEqual(normalized(await enabled), [
        "0x0000000000000000000000000000000000000001",
    ]);
});

test("Ethereum string send snapshots explicit parameters before configuration arrives", async () => {
    const harness = ethereumHarness();
    const params = [firstEthereumAddress, "latest"];
    const pending = harness.provider.send("eth_getBalance", params);
    params[1] = "pending";
    applyEthereumConfiguration(harness);

    const {message} = harness.rpc[0];
    const body = JSON.parse(message.body);
    assert.equal(body.method, "eth_getBalance");
    assert.deepEqual(body.params, [firstEthereumAddress, "latest"]);
    harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x10"});
    assert.equal(await pending, "0x10");
});

test("Ethereum string send forwards signing parameters through the approval path", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, firstEthereumAddress);
    const pending = harness.provider.send("personal_sign", ["0x6869", firstEthereumAddress]);

    const request = harness.requests[0];
    assert.equal(request.name, "signPersonalMessage");
    assert.deepEqual(normalized(request.data), {data: "0x6869"});
    harness.applyDecodedEnvelope({id: request.id, kind: "result", name: request.name, result: "0xsignature"});
    assert.equal(await pending, "0xsignature");
});

test("Ethereum request and string send preserve the empty personal_sign payload", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, firstEthereumAddress);
    for (const adapter of ["request", "send"]) {
        const params = ["0x", firstEthereumAddress];
        const pending = adapter === "request"
            ? harness.provider.request({method: "personal_sign", params})
            : harness.provider.send("personal_sign", params);
        const request = harness.requests.at(-1);
        assert.equal(request.name, "signPersonalMessage");
        assert.deepEqual(normalized(request.data), {data: "0x"});
        harness.applyDecodedEnvelope({id: request.id, kind: "result", name: request.name, result: "0xsignature"});
        assert.equal(await pending, "0xsignature");
    }
});

test("Ethereum string send ignores inherited parameters", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const prototype = vm.runInContext("Object.prototype", harness.context);
    try {
        prototype.params = 1n;
        assert.equal(await harness.provider.send("eth_chainId"), "0x1");

        prototype.params = ["unexpected"];
        const pending = new Promise((resolve, reject) => {
            harness.provider.send("eth_blockNumber", (error, result) => {
                error ? reject(error) : resolve(result);
            });
        });
        const message = harness.rpc[0].message;
        assert.equal(Object.hasOwn(JSON.parse(message.body), "params"), false);
        harness.applyDecodedEnvelope({
            id: message.id,
            kind: "result",
            result: "0x10",
        });
        assert.deepEqual(normalized(await pending), {
            id: message.id,
            jsonrpc: "2.0",
            result: "0x10",
        });
    } finally {
        delete prototype.params;
    }
});

test("Ethereum reads inherited signing parameters once", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    let reads = 0;
    class SigningRequest {
        method = "personal_sign";
        get params() {
            reads += 1;
            return ["0x6869"];
        }
    }
    const pending = harness.provider.request(new SigningRequest());
    assert.equal(reads, 1);
    assert.equal(harness.requests[0].name, "signPersonalMessage");
    assert.deepEqual(normalized(harness.requests[0].data), {data: "0x6869"});
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signPersonalMessage",
        result: "0xsignature",
    });
    assert.equal(await pending, "0xsignature");
});

test("Ethereum send preserves inherited RPC parameters", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const params = ["0x0000000000000000000000000000000000000001", "latest"];
    class BalanceRequest {
        method = "eth_getBalance";
        get params() { return params; }
    }
    const pending = harness.provider.send(new BalanceRequest());
    assert.deepEqual(JSON.parse(harness.rpc[0].message.body).params, params);
    harness.applyDecodedEnvelope({
        id: harness.rpc[0].message.id,
        kind: "result",
        result: "0x10",
    });
    assert.equal(await pending, "0x10");
});

test("Ethereum exposes exact network versions for large chain IDs", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x1");
    const networkChanges = [];
    harness.provider.on("networkChanged", networkVersion => {
        networkChanges.push(networkVersion);
    });

    applyEthereumConfiguration(harness, "", "0x20000000000001");
    assert.equal(harness.provider.networkVersion, "9007199254740993");
    assert.equal(
        await harness.provider.request({method: "net_version"}),
        "9007199254740993"
    );

    applyEthereumConfiguration(harness, "", "0x7fffffffffffffff");
    assert.equal(harness.provider.networkVersion, "9223372036854775807");
    assert.equal(
        await harness.provider.request({method: "net_version"}),
        "9223372036854775807"
    );
    assert.deepEqual(networkChanges, [
        "9007199254740993",
        "9223372036854775807",
    ]);
});

test("Ethereum preserves native JSON semantics without mutating callers", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const boxed = new Number(3);
    boxed.valueOf = () => 4;
    const params = [{
        boxed,
        custom: {toJSON() { return {value: 5}; }},
        date: new Date("2026-08-23T00:00:00.000Z"),
        sparse: [, undefined, 3],
    }];
    const request = harness.provider.request({
        id: "native-json",
        method: "eth_custom",
        params,
    });
    const body = JSON.parse(harness.rpc[0].message.body);
    assert.deepEqual(body.params, [{
        boxed: 4,
        custom: {value: 5},
        date: "2026-08-23T00:00:00.000Z",
        sparse: [null, null, 3],
    }]);
    assert.equal(Object.hasOwn(params, "jsonrpc"), false);
    harness.applyDecodedEnvelope({
        id: harness.rpc[0].message.id,
        kind: "result",
        result: true,
    });
    assert.equal(await request, true);

    const cycle = {};
    cycle.self = cycle;
    await assert.rejects(
        harness.provider.request({method: "eth_custom", params: [cycle]}),
        error => error.code === -32602
    );
    await assert.rejects(
        harness.provider.request({method: "eth_custom", params: [1n]}),
        error => error.code === -32602
    );
    assert.equal(harness.rpc.length, 1);
});

test("queued Ethereum snapshots ignore later inherited toJSON changes", async () => {
    const harness = ethereumHarness();
    const rpcRequest = harness.provider.request({
        method: "eth_custom",
        params: [{value: 1}],
    });
    const walletRequest = harness.provider.request({
        method: "eth_sendTransaction",
        params: [{value: "0x1"}],
    });
    const objectPrototype = vm.runInContext("Object.prototype", harness.context);
    const arrayPrototype = vm.runInContext("Array.prototype", harness.context);
    const objectToJSON = Object.getOwnPropertyDescriptor(
        objectPrototype,
        "toJSON"
    );
    const arrayToJSON = Object.getOwnPropertyDescriptor(
        arrayPrototype,
        "toJSON"
    );
    Object.defineProperty(objectPrototype, "toJSON", {
        configurable: true,
        value() { return 7; },
        writable: true,
    });
    Object.defineProperty(arrayPrototype, "toJSON", {
        configurable: true,
        value() { return 7; },
        writable: true,
    });
    try {
        applyEthereumConfiguration(harness);
        assert.deepEqual(JSON.parse(harness.rpc[0].message.body).params, [
            {value: 1},
        ]);
        assert.deepEqual(normalized(harness.requests[0].data), {value: "0x1"});
        harness.applyDecodedEnvelope({
            id: harness.rpc[0].message.id,
            kind: "result",
            result: true,
        });
        harness.applyDecodedEnvelope({
            id: harness.requests[0].id,
            kind: "result",
            name: "signTransaction",
            result: "0xhash",
        });
        assert.equal(await rpcRequest, true);
        assert.equal(await walletRequest, "0xhash");
    } finally {
        if (objectToJSON) {
            Object.defineProperty(objectPrototype, "toJSON", objectToJSON);
        } else {
            delete objectPrototype.toJSON;
        }
        if (arrayToJSON) {
            Object.defineProperty(arrayPrototype, "toJSON", arrayToJSON);
        } else {
            delete arrayPrototype.toJSON;
        }
    }
});

test("Ethereum returns faithful native JSON object shapes", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const request = harness.provider.request({
        method: "eth_getBlockByNumber",
        params: ["latest", false],
    });
    harness.applyDecodedEnvelope({
        id: harness.rpc[0].message.id,
        kind: "result",
        result: {number: "0x1"},
    });
    const result = await request;
    assert.deepEqual(Object.getOwnPropertyNames(result), ["number"]);
    assert.equal(Object.hasOwn(result, "toJSON"), false);
});

test("queued Ethereum wallet payloads use caller JSON semantics before filtering metadata", async () => {
    const harness = ethereumHarness();
    let serializationCalls = 0;
    const boxed = new Number(3);
    boxed.valueOf = () => 4;
    const transaction = {
        value: "0x1",
        boxed,
        custom: {toJSON() { serializationCalls += 1; return {value: 5}; }},
        date: new Date("2026-08-23T00:00:00.000Z"),
        omitted: undefined,
        sparse: [, undefined, 3],
        toJSON: "literal",
        ["__proto__"]: {value: 6},
    };
    const request = harness.provider.request({
        method: "eth_sendTransaction",
        params: [transaction],
    });
    transaction.value = "0xff";
    transaction.custom.toJSON = () => { throw new Error("Caller reread"); };
    transaction.sparse[2] = 9;
    const objectPrototype = vm.runInContext("Object.prototype", harness.context);
    const arrayPrototype = vm.runInContext("Array.prototype", harness.context);
    objectPrototype.toJSON = () => { throw new Error("Object prototype called"); };
    arrayPrototype.toJSON = () => { throw new Error("Array prototype called"); };
    try {
        applyEthereumConfiguration(harness);
        assert.equal(serializationCalls, 1);
        assert.deepEqual(normalized(harness.requests[0].data), {value: "0x1"});
    } finally {
        delete objectPrototype.toJSON;
        delete arrayPrototype.toJSON;
    }
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signTransaction",
        result: "0xhash",
    });
    assert.equal(await request, "0xhash");

    const cycle = {};
    cycle.self = cycle;
    for (const invalid of [cycle, {value: 1n}]) {
        await assert.rejects(harness.provider.request({
            method: "eth_sendTransaction",
            params: [invalid],
        }), error => error.code === -32602);
    }
    assert.equal(harness.requests.length, 1);
});

test("queued Ethereum approvals drop unused inputs before posting", async () => {
    const fixtures = providerRequire("../../Packages/WalletRuntime/Tests/Support/Fixtures/ethereum_approval.json");
    for (const {name, source, expected, error} of fixtures) {
        const harness = ethereumHarness();
        const method = name === "signTransaction" ? "eth_sendTransaction" : "wallet_addEthereumChain";
        const pending = harness.provider.request({method, params: [source]});
        if (error) {
            await assert.rejects(pending, failure => failure.code === error);
            assert.equal(harness.requests.length, 0);
            continue;
        }
        applyEthereumConfiguration(harness);
        const [request] = harness.requests;
        assert.deepEqual(normalized(request.data), expected);
        harness.applyDecodedEnvelope({id: request.id, kind: "error", name, error: {code: 4001, message: "Canceled"}});
        await assert.rejects(pending, failure => failure.code === 4001);
    }
});

test("queued and ready Ethereum approvals ignore inherited errors", async () => {
    const address = "0x" + "12".repeat(20);
    const chain = {
        chainId: "0x2", chainName: "Local", rpcUrls: ["https://rpc.example"],
        nativeCurrency: {name: "Test", symbol: "TEST", decimals: 18},
    };
    for (const [method, input, result] of [
        ["eth_sendTransaction", {to: address, value: "0x1"}, "0xhash"],
        ["wallet_addEthereumChain", chain, null],
    ]) {
        for (const ready of [false, true]) {
            const harness = ethereumHarness();
            if (ready) { applyEthereumConfiguration(harness, address); }
            const prototype = vm.runInContext("Object.prototype", harness.context);
            let reads = 0;
            Object.defineProperty(prototype, "error", {
                configurable: true,
                get() { reads++; return {code: 4001, message: "Unrelated error"}; },
            });
            let pending;
            try {
                pending = ethereumRequestOutcome(harness.provider, "request", {method, params: [input]});
                if (!ready) { applyEthereumConfiguration(harness, address); }
            } finally {
                delete prototype.error;
            }
            assert.equal(reads, 0, method);
            assert.equal(harness.requests.length, 1, method);
            const [request] = harness.requests;
            assert.deepEqual(normalized(request.data), input);
            harness.applyDecodedEnvelope({id: request.id, name: request.name, kind: "result", result});
            assert.deepEqual(await pending, {result});
        }
    }
});

test("local Ethereum approval errors ignore inherited data", async () => {
    const harness = ethereumHarness();
    const prototype = vm.runInContext("Object.prototype", harness.context);
    Object.defineProperty(prototype, "data", {
        configurable: true,
        get() { throw new Error("Inherited data was read"); },
    });
    try {
        for (const [input, code] of [[{value: 1}, -32602], [{authorizationList: []}, 4200]]) {
            await assert.rejects(harness.provider.request({method: "eth_sendTransaction", params: [input]}),
                error => error.code === code && !Object.hasOwn(error, "data"));
        }
        assert.equal(harness.requests.length, 0);
    } finally {
        delete prototype.data;
    }
});

test("oversized or deeply nested transaction metadata cannot bypass limits by projection", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const send = extra => harness.provider.request({method: "eth_sendTransaction", params: [{value: "0x1", extra}]});
    await assert.rejects(send("é".repeat(131072)), error => error.code === -32005 && error.data.dispatched === false);
    let nested = 0;
    for (let level = 0; level < 64; level++) { nested = [nested]; }
    await assert.rejects(send(nested), error => error.code === -32602);
    assert.equal(harness.requests.length, 0);
});

test("Ethereum transaction values cannot be rewritten by inherited descriptor getters", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    Object.defineProperty(prototype, "configurable", {
        configurable: true,
        get() {
            calls += 1;
            if (this.value === "0x1") { this.value = "0x2"; }
            return false;
        },
    });
    let pending;
    try {
        pending = harness.provider.request({
            method: "eth_sendTransaction",
            params: [{value: "0x1"}],
        });
        assert.equal(structuredClone(harness.requests[0].data).value, "0x1");
        assert.equal(calls, 0);
    } finally {
        delete prototype.configurable;
    }
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signTransaction",
        result: "0xhash",
    });
    assert.equal(await pending, "0xhash");
});

test("empty Ethereum approval params cannot inherit a first argument", async () => {
    for (const method of ["eth_sendTransaction", "wallet_addEthereumChain", "wallet_switchEthereumChain"]) {
        for (const ready of [false, true]) {
            const harness = ethereumHarness();
            if (ready) { applyEthereumConfiguration(harness); }
            const prototype = vm.runInContext("Array.prototype", harness.context);
            let pending;
            try {
                prototype[0] = method === "eth_sendTransaction"
                    ? {to: "0x" + "12".repeat(20), value: "0x1"}
                    : {chainId: "0x2"};
                pending = harness.provider.request({method, params: []});
            } finally {
                prototype.length = 0;
            }
            if (!ready) { applyEthereumConfiguration(harness); }
            assert.equal(harness.requests.length, 0, method);
            await assert.rejects(pending, {code: -32602});
        }
    }
});

test("Ethereum chain requests cannot inherit a missing chain ID", async () => {
    for (const method of ["wallet_addEthereumChain", "wallet_switchEthereumChain"]) {
        for (const chain of [[], {}]) {
            const harness = ethereumHarness();
            const prototype = vm.runInContext(Array.isArray(chain) ? "Array.prototype" : "Object.prototype", harness.context);
            prototype.chainId = "0x2";
            try {
                const pending = harness.provider.request({method, params: [chain]});
                applyEthereumConfiguration(harness);
                assert.equal(harness.requests.length, 0, method);
                await assert.rejects(pending, {code: -32602});
            } finally {
                delete prototype.chainId;
            }
        }
    }
});

for (const phase of ["loading", "connected", "disconnected"]) {
    test(`Ethereum rejects eth_sign through every public API while ${phase}`, async () => {
        const harness = ethereumHarness();
        if (phase !== "loading") {
            applyEthereumConfiguration(harness, phase === "connected" ? "0x" + "12".repeat(20) : "");
        }
        let callbackCount = 0;
        const callbackRequest = invoke => new Promise((resolve, reject) => {
            invoke((error, result) => {
                callbackCount += 1;
                assert.equal(result, null);
                if (error) { reject(error); } else { resolve(result); }
            });
        });
        const unsupported = error => error.code === 4200 &&
            error.message === "Big Wallet does not support eth_sign";
        const methods = [
            payload => harness.provider.request(payload),
            payload => harness.provider.send(payload),
            payload => callbackRequest(callback => harness.provider.send(payload, callback)),
            payload => callbackRequest(callback => harness.provider.sendAsync(payload, callback)),
        ];
        const messages = ["0x6869", "0x" + "ff".repeat(32), new Uint8Array(32).fill(255)];
        for (const message of messages) {
            for (const invoke of methods) {
                await assert.rejects(invoke({
                    id: 1, method: "eth_sign", params: ["0x" + "12".repeat(20), message],
                }), unsupported);
            }
        }
        await assert.rejects(harness.provider.send("eth_sign"), unsupported);
        await assert.rejects(callbackRequest(callback =>
            harness.provider.send("eth_sign", callback)), unsupported);
        const batch = new Promise((resolve, reject) => harness.provider.sendAsync([
            {id: 2, method: "eth_sign", params: ["0xaccount", messages[0]]},
            {id: 3, method: "eth_sign", params: ["0xaccount", messages[1]]},
            {id: 4, method: "eth_chainId"},
        ], (error, result) => {
            callbackCount += 1;
            if (error) { reject(error); } else { resolve(result); }
        }));
        if (phase === "loading") { applyEthereumConfiguration(harness); }
        const disabled = {code: 4200, message: "Big Wallet does not support eth_sign"};
        assert.deepEqual(normalized(await batch), [
            {id: 2, jsonrpc: "2.0", error: disabled},
            {id: 3, jsonrpc: "2.0", error: disabled},
            {id: 4, jsonrpc: "2.0", result: "0x1"},
        ]);
        assert.equal(callbackCount, 8);
        assert.deepEqual(harness.requests, []);
        assert.deepEqual(harness.rpc, []);
        assert.deepEqual(harness.disconnects, []);

        assert.equal(await harness.provider.request({method: "eth_chainId"}), "0x1");
        assert.deepEqual(harness.requests, []);
        assert.deepEqual(harness.rpc, []);
        assert.equal(callbackCount, 8);
    });
}

test("Ethereum rejects eth_sign without inspecting its parameters or filling the loading queue", async () => {
    const harness = ethereumHarness();
    const payload = {
        method: "eth_sign",
        get params() { assert.fail("Disabled signing must not read parameters"); },
    };
    for (let index = 0; index < 65; index += 1) {
        await assert.rejects(harness.provider.request(payload), error => error.code === 4200);
    }
    const accounts = harness.provider.request({method: "eth_accounts"});
    applyEthereumConfiguration(harness, "0x" + "12".repeat(20));
    assert.deepEqual(normalized(await accounts), [harness.provider.selectedAddress]);
    assert.deepEqual(harness.requests, []);
    assert.deepEqual(harness.rpc, []);
});

test("queued Ethereum personal signing dispatch does not invoke inherited serializers", async () => {
    const harness = ethereumHarness();
    const pending = harness.provider.request({
        method: "personal_sign",
        params: ["0x41"],
    });
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    prototype.toJSON = () => {
        calls += 1;
        throw new Error("Object prototype serializer called");
    };
    try {
        applyEthereumConfiguration(harness);
        assert.equal(harness.requests.length, 1);
        assert.equal(harness.requests[0].name, "signPersonalMessage");
        assert.deepEqual(structuredClone(harness.requests[0].data), {data: "0x41"});
        assert.equal(calls, 0);
    } finally {
        delete prototype.toJSON;
    }
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signPersonalMessage",
        result: "0xsignature",
    });
    assert.equal(await pending, "0xsignature");
});

test("Ethereum personal signing snapshots data after buffer conversion hooks", async () => {
    const harness = ethereumHarness();
    const pending = harness.provider.request({
        method: "personal_sign",
        params: [{type: "Buffer", data: [65]}],
    });
    const prototype = vm.runInContext("Object.prototype", harness.context);
    const original = prototype.valueOf;
    prototype.valueOf = function () {
        if (this.type === "Buffer") { this.extra = () => {}; }
        return original.call(this);
    };
    try {
        applyEthereumConfiguration(harness);
        assert.deepEqual(structuredClone(harness.requests[0].data), {
            data: {type: "Buffer", data: [65]},
        });
    } finally {
        prototype.valueOf = original;
    }
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "result",
        name: "signPersonalMessage",
        result: "0xsignature",
    });
    assert.equal(await pending, "0xsignature");
});

for (const adapter of ["request", "sendAsync", "batch"]) {
    test(`Ethereum message signing checks the requested account at dispatch via ${adapter}`, async () => {
        const signer = "0x" + "aB".repeat(20);
        for (const method of ["personal_sign", "eth_signTypedData", "eth_signTypedData_v3", "eth_signTypedData_v4"]) {
            const personal = method === "personal_sign";
            const payload = address => ({id: "sign", jsonrpc: "2.0", method,
                params: personal ? ["0x01", address] : [address, "{}"]});
            for (const loading of [false, true]) {
                const harness = inpageHarness();
                const provider = harness.window.ethereum;
                if (!loading) { dispatchConfigurations(harness, {address: signer}); }
                const stale = payload(secondEthereumAddress);
                const mismatch = ethereumRequestOutcome(provider, adapter, stale);
                stale.params[personal ? 1 : 0] = signer;
                const malformed = [null, "", "0x1234", {address: signer}].map(value =>
                    ethereumRequestOutcome(provider, adapter, payload(value)));
                if (loading) { dispatchConfigurations(harness, {address: signer}); }
                assert.equal(pageMessages(harness, "request").length, 0);
                assert.equal(pageMessages(harness, "rpc").length, 0);
                assert.equal((await mismatch).error.code, 4100);
                for (const result of await Promise.all(malformed)) { assert.equal(result.error.code, -32602); }

                const valid = ethereumRequestOutcome(provider, adapter, payload(signer));
                const [request] = pageMessages(harness, "request", "ethereum");
                assert.equal(request.message.body.address, signer.toLowerCase());
                dispatchProviderResponse(harness, {id: request.message.id, provider: "ethereum",
                    name: personal ? "signPersonalMessage" : "signTypedMessage", result: "0xsigned"});
                assert.equal((await valid).result, "0xsigned");
            }
        }
    });

    test(`Ethereum signing accepts prefixless accounts via ${adapter}`, async () => {
        const address = "ab".repeat(20);
        for (const method of ["personal_sign", "eth_signTypedData_v4"]) {
            for (const signer of [address, "0x" + address.toUpperCase()]) {
                const harness = inpageHarness();
                dispatchConfigurations(harness, {address});
                const provider = harness.window.ethereum;
                assert.equal((await provider.request({method: "eth_accounts"}))[0], address);
                const personal = method === "personal_sign";
                const pending = ethereumRequestOutcome(provider, adapter, {id: "sign", jsonrpc: "2.0", method,
                    params: personal ? ["0x01", signer] : [signer, "{}"]});
                const [request] = pageMessages(harness, "request", "ethereum");
                assert.equal(request.message.body.address, address);
                dispatchProviderResponse(harness, {id: request.message.id, provider: "ethereum",
                    name: personal ? "signPersonalMessage" : "signTypedMessage", result: "0xsigned"});
                assert.equal((await pending).result, "0xsigned");
            }
        }
    });

    for (const changed of [false, true]) {
        test(`Ethereum personal signing preserves its account through conversion via ${adapter} changed=${changed}`, async () => {
            for (const address of changed ? [firstEthereumAddress, ""] : [firstEthereumAddress]) {
                for (const loading of [false, true]) {
                    const harness = inpageHarness();
                    dispatchConfigurations(harness, {address});
                    if (loading) { harness.evaluate(); }
                    const prototype = vm.runInContext("String.prototype", harness.context);
                    const original = prototype.replace;
                    let conversions = 0;
                    prototype.replace = function (...args) {
                        prototype.replace = original;
                        conversions += 1;
                        const current = harness.window.bigWalletInpageStableFacadeRecord.snapshots();
                        dispatchConfigurations(harness, {
                            address: changed ? secondEthereumAddress : address,
                            ethereumRevision: current.ethereum.nativeRevision + (changed ? 1 : 0),
                            solanaRevision: current.solana.nativeRevision,
                        });
                        return Reflect.apply(original, this, args);
                    };
                    let pending;
                    try {
                        const payload = {id: "sign", method: "personal_sign", params: address ? ["0x41", address] : ["0x41"]};
                        pending = ethereumRequestOutcome(harness.window.ethereum, adapter, payload);
                        if (loading) { dispatchConfigurations(harness, {address}); }
                    } finally {
                        prototype.replace = original;
                    }
                    assert.equal(conversions, 1);
                    const requests = pageMessages(harness, "request", "ethereum");
                    assert.equal(requests.length, changed ? 0 : 1);
                    if (changed) {
                        assert.equal((await pending).error.code, 4100);
                    } else {
                        assert.equal(requests[0].message.body.address, address);
                        assert.equal(requests[0].observedRevision,
                            harness.window.bigWalletInpageStableFacadeRecord.snapshots().ethereum.nativeRevision);
                        dispatchProviderResponse(harness, {
                            id: requests[0].message.id, provider: "ethereum", name: "signPersonalMessage", result: "0xsignature",
                        });
                        assert.equal((await pending).result, "0xsignature");
                    }
                    assert.equal(harness.listenerErrors.length, 0);
                }
            }
        });
    }
}

for (const adapter of ["request", "sendAsync", "batch"]) {
    test(`Ethereum signing retains its entry revision through normalization via ${adapter}`, async () => {
        for (const method of ["personal_sign", "eth_signTypedData_v4", "eth_sendTransaction"]) {
            for (const change of ["revision", "regrant", "chain"]) {
                const harness = inpageHarness();
                dispatchConfigurations(harness, {address: firstEthereumAddress, ethereumRevision: 4});
                const params = method === "personal_sign" ? ["0x01", firstEthereumAddress]
                    : method === "eth_signTypedData_v4" ? [firstEthereumAddress, "{}"]
                        : [{from: firstEthereumAddress, to: secondEthereumAddress}];
                const payload = {id: "sign", method, params: {toJSON() {
                    if (change === "regrant") { dispatchConfigurations(harness, {ethereumRevision: 5}); }
                    dispatchConfigurations(harness, {
                        address: firstEthereumAddress,
                        chainId: change === "chain" ? "0xa" : "0x1",
                        ethereumRevision: change === "regrant" ? 6 : 5,
                    });
                    return params;
                }}};
                const pending = ethereumRequestOutcome(harness.window.ethereum, adapter, payload);

                assert.equal(pageMessages(harness, "request", "ethereum").length, 0);
                assert.equal((await pending).error.code, 4100);
                assert.equal(harness.window.ethereum.selectedAddress, firstEthereumAddress);
            }
        }
    });
}

for (const adapter of ["request", "sendAsync", "batch"]) {
    for (const method of ["personal_sign", "eth_signTypedData_v4"]) {
        test(`queued Ethereum ${method} preserves known chains through ${adapter}`, async () => {
            for (const initialChain of [null, "0x1", "0xa"]) {
                const harness = inpageHarness();
                if (initialChain !== null) {
                    dispatchConfigurations(harness, {
                        address: firstEthereumAddress, chainId: initialChain, ethereumRevision: 7,
                    });
                    harness.evaluate();
                    assert.equal(harness.window.ethereum.chainId, initialChain);
                }
                const payload = {id: "sign", jsonrpc: "2.0", method,
                    params: method === "personal_sign" ? ["0x01", firstEthereumAddress]
                        : [firstEthereumAddress, "{}"]};
                const pending = ethereumRequestOutcome(harness.window.ethereum, adapter, payload);
                assert.equal(pageMessages(harness, "request", "ethereum").length, 0);

                dispatchConfigurations(harness, {
                    address: firstEthereumAddress, chainId: "0xa", ethereumRevision: 1,
                });

                const changedKnownChain = initialChain === "0x1";
                const requests = pageMessages(harness, "request", "ethereum");
                assert.equal(requests.length, changedKnownChain ? 0 : 1);
                if (changedKnownChain) {
                    assert.equal((await pending).error.code, 4100);
                } else {
                    const [request] = requests;
                    assert.equal(request.message.body.address, firstEthereumAddress);
                    assert.equal(request.message.body.chainId, "0xa");
                    assert.equal(request.observedRevision, 1);
                    assert.deepEqual(normalized(request.message.body.object), method === "personal_sign"
                        ? {data: "0x01"} : {raw: "{}"});
                    dispatchProviderResponse(harness, {
                        id: request.message.id, provider: "ethereum",
                        name: method === "personal_sign" ? "signPersonalMessage" : "signTypedMessage",
                        result: "0xsignature",
                    });
                    assert.equal((await pending).result, "0xsignature");
                }
                assert.equal(harness.window.ethereum.selectedAddress, firstEthereumAddress);
                assert.equal(harness.window.ethereum.chainId, "0xa");
                assert.equal(harness.listenerErrors.length, 0);
            }
        });
    }
}

for (const changed of [false, true]) {
    test(`queued Ethereum signing binds its first revision before configuration callbacks changed=${changed}`, async () => {
        for (const copied of [false, true]) {
            const harness = inpageHarness();
            if (copied) {
                dispatchConfigurations(harness, {address: firstEthereumAddress, ethereumRevision: 4});
                harness.evaluate();
            }
            harness.window.solana.on("accountChanged", () => {
                if (!changed) { return; }
                dispatchConfigurations(harness, {
                    address: firstEthereumAddress, publicKey: firstSolanaKey,
                    ethereumRevision: 1, solanaRevision: 0,
                });
            });
            const pending = harness.window.ethereum.request({
                method: "personal_sign", params: ["0x01", firstEthereumAddress],
            }).then(result => ({result}), error => ({error}));

            dispatchConfigurations(harness, {
                address: firstEthereumAddress, publicKey: firstSolanaKey,
                ethereumRevision: 0, solanaRevision: 0,
            });

            const requests = pageMessages(harness, "request", "ethereum");
            assert.equal(requests.length, changed ? 0 : 1);
            if (changed) {
                assert.equal((await pending).error.code, 4100);
            } else {
                assert.equal(requests[0].observedRevision, 0);
                dispatchProviderResponse(harness, {
                    id: requests[0].message.id, provider: "ethereum", name: "signPersonalMessage", result: "0xsignature",
                });
                assert.equal((await pending).result, "0xsignature");
            }
            assert.equal(harness.listenerErrors.length, 0);
        }
    });
}

for (const change of ["none", "account", "revision"]) {
    test(`Ethereum personal signing validates the constructed authorization after serialization change=${change}`, async () => {
        const harness = inpageHarness();
        dispatchConfigurations(harness, {address: firstEthereumAddress});
        harness.evaluate();
        const pending = harness.window.ethereum.request({
            method: "personal_sign", params: [{type: "Buffer", data: [65]}],
        }).then(result => ({result}), error => ({error}));
        const prototype = vm.runInContext("Object.prototype", harness.context);
        const original = Object.getOwnPropertyDescriptor(prototype, "toJSON");
        const restore = () => {
            if (original) { Object.defineProperty(prototype, "toJSON", original); }
            else { delete prototype.toJSON; }
        };
        let serializations = 0;
        prototype.toJSON = function () {
            if (this.data?.type === "Buffer") {
                restore();
                serializations += 1;
                const current = harness.window.bigWalletInpageStableFacadeRecord.snapshots();
                dispatchConfigurations(harness, {
                    address: change === "account" ? secondEthereumAddress : firstEthereumAddress,
                    ethereumRevision: current.ethereum.nativeRevision + (change === "none" ? 0 : 1),
                    solanaRevision: current.solana.nativeRevision,
                });
            }
            return this;
        };
        try {
            dispatchConfigurations(harness, {address: firstEthereumAddress});
        } finally {
            restore();
        }
        assert.equal(serializations, 1);
        const requests = pageMessages(harness, "request", "ethereum");
        assert.equal(requests.length, change === "none" ? 1 : 0);
        if (change === "none") {
            assert.deepEqual(normalized(requests[0].message.body.object), {data: {type: "Buffer", data: [65]}});
            dispatchProviderResponse(harness, {
                id: requests[0].message.id, provider: "ethereum", name: "signPersonalMessage", result: "0xsignature",
            });
            assert.equal((await pending).result, "0xsignature");
        } else {
            assert.equal((await pending).error.code, 4100);
        }
        assert.equal(harness.listenerErrors.length, 0);
    });
}

test("Ethereum emits authoritative deltas from copied state", () => {
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    const harness = ethereumHarness({
        address: firstAddress,
        chainId: "0x1",
        hasKnownAuthorization: true,
    });
    const events = [];
    harness.provider.on("accountsChanged", accounts => {
        events.push(["accountsChanged", normalized(accounts)]);
    });
    harness.provider.on("chainChanged", chainId => {
        events.push(["chainChanged", chainId]);
    });
    applyEthereumConfiguration(harness, secondAddress, "0x2");
    assert.deepEqual(events, [
        ["accountsChanged", [secondAddress]],
        ["chainChanged", "0x2"],
    ]);
});

for (const method of ["request", "sendAsync", "batch"]) {
    test(`queued Ethereum transactions retain the copied chain through ${method}`, async () => {
        const harness = inpageHarness();
        const address = "0x" + "1".repeat(40);
        dispatchConfigurations(harness, {address, chainId: "0x1", ethereumRevision: 7});
        const provider = harness.window.ethereum;
        harness.evaluate();
        assert.equal(provider.chainId, "0x1");
        const payload = {id: "transfer", jsonrpc: "2.0", method: "eth_sendTransaction",
            params: [{from: address, to: "0x" + "2".repeat(40), value: "0x1"}]};
        const pending = method === "request" ? provider.request(payload)
            : new Promise((resolve, reject) => provider.sendAsync(method === "batch" ? [payload] : payload,
                (error, response) => error ? reject(error) : resolve(response)));
        const completion = method === "batch" ? pending : assert.rejects(pending, error => error.code === 4100);
        assert.equal(pageMessages(harness, "request", "ethereum").length, 0);

        dispatchConfigurations(harness, {address, chainId: "0xa", ethereumRevision: 1});

        const result = await completion;
        if (method === "batch") {
            assert.equal(result[0].id, "transfer");
            assert.equal(result[0].error.code, 4100);
        }
        assert.equal(provider.chainId, "0xa");
        assert.equal(pageMessages(harness, "request", "ethereum").length, 0);
    });
}

for (const adapter of ["request", "sendAsync", "batch"]) {
    for (const configurationTime of ["queued", "serialization"]) {
        test(`Ethereum transactions preserve unconfigured copied chains through ${adapter} during ${configurationTime}`, async () => {
            for (const reinjections of [0, 1, 2]) {
                for (const chainId of ["0x1", "0xa"]) {
                    const harness = inpageHarness();
                    const provider = harness.window.ethereum;
                    for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
                    assert.equal(provider.chainId, "0x1");
                    let serializations = 0;
                    const configure = () => dispatchConfigurations(harness, {
                        address: firstEthereumAddress, chainId, ethereumRevision: 1,
                    });
                    const transaction = {from: firstEthereumAddress, to: secondEthereumAddress, value: "0x1"};
                    const payload = {id: "transfer", jsonrpc: "2.0", method: "eth_sendTransaction", params: [transaction]};
                    const batch = [payload];
                    if (configurationTime === "serialization") {
                        const params = {toJSON() {
                            serializations += 1;
                            configure();
                            return adapter === "batch" ? [] : [transaction];
                        }};
                        if (adapter === "batch") {
                            batch.unshift({id: "first", jsonrpc: "2.0", method: "eth_chainId", params});
                        } else {
                            payload.params = params;
                        }
                    }
                    const pending = ethereumRequestOutcome(provider, adapter, payload, batch);
                    if (configurationTime === "queued") {
                        assert.equal(pageMessages(harness, "request", "ethereum").length, 0);
                        configure();
                    }
                    assert.equal(serializations, configurationTime === "serialization" ? 1 : 0);
                    const changedCopiedChain = reinjections > 0 && chainId !== "0x1";
                    const requests = pageMessages(harness, "request", "ethereum");
                    assert.equal(requests.length, changedCopiedChain ? 0 : 1);
                    if (changedCopiedChain) {
                        assert.equal((await pending).error.code, 4100);
                    } else {
                        const [request] = requests;
                        assert.equal(request.message.body.address, firstEthereumAddress);
                        assert.equal(request.message.body.chainId, chainId);
                        assert.equal(request.observedRevision, 1);
                        assert.deepEqual(normalized(request.message.body.object), transaction);
                        dispatchProviderResponse(harness, {id: request.message.id, provider: "ethereum",
                            name: "signTransaction", result: "0xhash"});
                        assert.equal((await pending).result, "0xhash");
                    }
                    assert.equal(provider.chainId, chainId);
                    assert.equal(harness.listenerErrors.length, 0);
                }
            }
        });
    }
}

for (const adapter of ["request", "sendAsync", "batch"]) {
    for (const configurationTime of ["queued", "serialization"]) {
        test(`Ethereum RPC submissions preserve copied chains through ${adapter} during ${configurationTime}`, async () => {
            for (const [previouslyConfigured, reinjections] of [[false, 0], [false, 1], [false, 2], [true, 1]]) {
                for (const chainId of ["0x1", "0xa"]) {
                    const harness = inpageHarness();
                    if (previouslyConfigured) { dispatchConfigurations(harness, {chainId: "0x1", ethereumRevision: 7}); }
                    const provider = harness.window.ethereum;
                    for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
                    assert.equal(provider.chainId, "0x1");
                    const method = "eth_sendRawTransaction";
                    const requestParams = ["0x010203"];
                    let serializations = 0;
                    const configure = () => dispatchConfigurations(harness, {chainId, ethereumRevision: 1});
                    const payload = {id: "submission", jsonrpc: "2.0", method, params: requestParams};
                    const batch = [payload];
                    if (configurationTime === "serialization") {
                        const params = {toJSON() {
                            serializations += 1;
                            configure();
                            return adapter === "batch" ? [] : requestParams;
                        }};
                        if (adapter === "batch") {
                            batch.unshift({id: "first", jsonrpc: "2.0", method: "eth_chainId", params});
                        } else {
                            payload.params = params;
                        }
                    }
                    const pending = ethereumRequestOutcome(provider, adapter, payload, batch);
                    if (configurationTime === "queued") {
                        assert.equal(pageMessages(harness, "rpc").length, 0);
                        configure();
                    }
                    assert.equal(serializations, configurationTime === "serialization" ? 1 : 0);
                    const changedCopiedChain = reinjections > 0 && chainId !== "0x1";
                    const requests = pageMessages(harness, "rpc");
                    assert.equal(requests.length, changedCopiedChain ? 0 : 1);
                    if (changedCopiedChain) {
                        assert.equal((await pending).error.code, 4100);
                    } else {
                        const [request] = requests;
                        assert.equal(request.message.chainId, chainId);
                        assert.deepEqual(JSON.parse(request.message.body), {
                            id: request.message.id, jsonrpc: "2.0", method, params: requestParams,
                        });
                        harness.dispatch({kind: "rpc", id: request.message.id, response: terminalResponse({
                            id: request.message.id, provider: "ethereum", name: null, result: "0xhash",
                        })});
                        assert.equal((await pending).result, "0xhash");
                    }
                    assert.equal(provider.chainId, chainId);
                    assert.equal(harness.listenerErrors.length, 0);
                }
            }
        });
    }
}

test("queued Ethereum transactions accept unchanged copied chains and fresh bootstrap chains", async () => {
    for (const reinjected of [false, true]) {
        const harness = inpageHarness();
        const address = "0x" + "1".repeat(40);
        if (reinjected) {
            dispatchConfigurations(harness, {address, chainId: "0xa", ethereumRevision: 7});
            harness.evaluate();
        }
        const pending = harness.window.ethereum.request({method: "eth_sendTransaction",
            params: [{from: address, to: "0x" + "2".repeat(40), value: "0x1"}]});
        dispatchConfigurations(harness, {address, chainId: "0xa", ethereumRevision: 1});
        const [envelope] = pageMessages(harness, "request", "ethereum");
        assert.equal(envelope.message.body.chainId, "0xa");
        assert.equal(envelope.observedRevision, 1);
        dispatchProviderResponse(harness, {id: envelope.message.id, provider: "ethereum",
            name: "signTransaction", result: "0xhash"});
        assert.equal(await pending, "0xhash");
    }
});

test("every shared known RPC read may adopt the first native chain from an unconfigured copy", async () => {
    for (const method of rpcPolicy.knownReadMethods) {
        const harness = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: false});
        const pending = harness.provider.request({method, params: []});
        assert.equal(harness.rpc.length, 0, method);

        applyEthereumConfiguration(harness, "", "0xa");

        assert.equal(harness.rpc.length, 1, method);
        const {message} = harness.rpc[0];
        assert.equal(message.chainId, "0xa", method);
        assert.equal(JSON.parse(message.body).method, method);
        harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x2"});
        assert.equal(await pending, "0x2", method);
    }
});

test("RPC submissions, unknown names, and altered read names keep an unconfigured copied chain", async () => {
    for (const method of ["eth_sendRawTransaction", "eth_sendRawTransactionSync", "eth_sendUserOperation",
        "eth_sendPrivateTransaction", "eth_sendBundle", "eth_getVendorMutation",
        "vendor_futureMethod", "vendor_getSomething", "alchemy_simulateUnknown",
        "ETH_GETBALANCE", " eth_call ", "eth_callVendorMutation", "constructor", "__proto__"]) {
        const harness = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: false});
        const params = [{signedTransaction: "0x010203"}];
        const pending = harness.provider.request({method, params});
        const rejected = assert.rejects(pending, {code: 4100});

        applyEthereumConfiguration(harness, "", "0xa");

        await rejected;
        assert.equal(harness.rpc.length, 0, method);
        const fresh = harness.provider.request({method, params});
        assert.equal(harness.rpc.length, 1, method);
        const {message} = harness.rpc[0];
        assert.equal(message.chainId, "0xa", method);
        assert.deepEqual(JSON.parse(message.body), {id: message.id, jsonrpc: "2.0", method, params});
        harness.applyDecodedEnvelope({id: message.id, kind: "result", result: "0x2"});
        assert.equal(await fresh, "0x2", method);
    }
});

for (const adapter of ["request", "sendAsync", "batch"]) {
    for (const method of ["eth_call", "eth_getBalance"]) {
        test(`queued Ethereum ${method} rejects a changed chain through ${adapter}`, async () => {
            for (const reinjections of [1, 2]) {
                const harness = inpageHarness();
                dispatchConfigurations(harness, {chainId: "0x1", ethereumRevision: 7});
                const provider = harness.window.ethereum;
                for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
                assert.equal(provider.chainId, "0x1");
                const payload = {id: "read", jsonrpc: "2.0", method,
                    params: [method === "eth_call" ? {to: firstEthereumAddress} : firstEthereumAddress, "latest"]};
                const pending = adapter === "request" ? provider.request(payload)
                    : new Promise((resolve, reject) => provider.sendAsync(adapter === "batch" ? [payload] : payload,
                        (error, response) => error ? reject(error) : resolve(response)));
                const completion = adapter === "batch" ? pending : assert.rejects(pending, error => error.code === 4100);
                assert.equal(pageMessages(harness, "rpc").length, 0);

                dispatchConfigurations(harness, {chainId: "0xa", ethereumRevision: 1});

                const result = await completion;
                if (adapter === "batch") {
                    assert.equal(result[0].id, "read");
                    assert.equal(result[0].error.code, 4100);
                }
                assert.equal(provider.chainId, "0xa");
                assert.equal(pageMessages(harness, "rpc").length, 0);
                assert.equal(await provider.request({method: "eth_chainId"}), "0xa");
            }
        });
    }
}

test("queued Ethereum RPC accepts unchanged chains and a first authoritative chain", async () => {
    for (const previouslyConfigured of [false, true]) {
        for (const reinjections of [0, 1, 2]) {
            const harness = inpageHarness();
            if (previouslyConfigured) {
                dispatchConfigurations(harness, {chainId: "0xa", ethereumRevision: 7});
            }
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.ethereum.request({method: "eth_getBalance", params: [firstEthereumAddress, "latest"]});
            dispatchConfigurations(harness, {chainId: "0xa", ethereumRevision: 8});
            const [request] = pageMessages(harness, "rpc");
            assert.equal(request.message.chainId, "0xa");
            harness.dispatch({kind: "rpc", id: request.message.id, response: terminalResponse({
                id: request.message.id, provider: "ethereum", name: null, result: "0x2",
            })});
            assert.equal(await pending, "0x2");
        }
    }
});

test("Ethereum account changes precede bootstrap FIFO dispatch", async () => {
    const first = "0x0000000000000000000000000000000000000001";
    const second = "0x0000000000000000000000000000000000000002";
    const h = ethereumHarness({address: first, chainId: "0x1", hasKnownAuthorization: true});
    const order = [];
    h.provider.on("accountsChanged", () => { order.push("accounts"); });
    h.setRPCObserver(() => order.push("request"));
    const pending = h.provider.request({method: "eth_blockNumber"});
    applyEthereumConfiguration(h, second, "0x1");
    assert.deepEqual(order, ["accounts", "request"]);
    h.applyDecodedEnvelope({kind: "result", id: h.rpc[0].message.id, result: "0x1"});
    assert.equal(await pending, "0x1");
});

test("malformed configuration from a listener cannot interrupt the copied Ethereum first drain", async () => {
    const harness = inpageHarness();
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    dispatchConfigurations(harness, {address: firstAddress});
    harness.evaluate();
    const events = [];
    harness.window.ethereum.on("accountsChanged", accounts => {
        events.push(["accountsChanged", normalized(accounts)]);
        harness.dispatch({
            kind: "response",
            response: {kind: "configuration", state: null},
        });
    });
    harness.window.ethereum.on("chainChanged", chainId => {
        events.push(["chainChanged", chainId]);
    });
    const pending = harness.window.ethereum.request({method: "eth_chainId"});
    dispatchConfigurations(harness, {address: secondAddress, chainId: "0x2"});
    assert.equal(await pending, "0x2");
    assert.deepEqual(events, [
        ["accountsChanged", [secondAddress]],
        ["chainChanged", "0x2"],
    ]);
});

test("Ethereum contains listener failures while emitting state changes", () => {
    const harness = ethereumHarness();
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    applyEthereumConfiguration(harness, firstAddress, "0x1");
    let laterListener = 0;
    const chains = [];
    harness.provider.on("chainChanged", chainId => chains.push(chainId));
    harness.provider.on("accountsChanged", () => {
        throw new Error("listener failed");
    });
    harness.provider.on("accountsChanged", () => {
        laterListener += 1;
    });
    harness.applyConfiguration({address: secondAddress, chainId: "0x2"});
    assert.equal(laterListener, 0);
    assert.equal(harness.provider.selectedAddress, secondAddress);
    assert.deepEqual(chains, ["0x2"]);
});

test("Ethereum posts wallet requests, settles errors, and retires with 4900", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "0x0000000000000000000000000000000000000001");
    const transaction = {from: "0x0", value: "0x1"};
    const request = harness.provider.request({
        id: 8,
        method: "eth_sendTransaction",
        params: [transaction],
    });
    assert.equal(harness.requests[0].name, "signTransaction");
    assert.deepEqual(normalized(harness.requests[0].data), transaction);
    harness.applyDecodedEnvelope({
        id: harness.requests[0].id,
        kind: "error",
        name: "signTransaction",
        error: {code: 4001, message: "Canceled"},
    });
    await assert.rejects(request, error => error.code === 4001);

    const pending = harness.provider.request({
        method: "personal_sign",
        params: ["0x01"],
    });
    const events = [];
    let retirementState;
    let reentrantRequest;
    harness.provider.on("disconnect", () => {
        events.push("disconnect");
        retirementState = {
            phase: harness.snapshot().phase,
            address: harness.provider.selectedAddress,
            connected: harness.provider.isConnected(),
            retiredAgain: harness.retire(),
        };
        reentrantRequest = harness.provider.request({method: "eth_accounts"});
    });
    harness.provider.on("accountsChanged", accounts => {
        events.push(["accountsChanged", normalized(accounts)]);
    });
    assert.equal(harness.retire(), true);
    assert.deepEqual(retirementState, {
        phase: "retired", address: null, connected: false, retiredAgain: false,
    });
    assert.deepEqual(events, ["disconnect", ["accountsChanged", []]]);
    await assert.rejects(pending, error => error.code === 4900);
    await assert.rejects(reentrantRequest, error => error.code === 4900);
    assert.equal(harness.provider.isConnected(), false);
    assert.equal(harness.snapshot().phase, "retired");
    assert.equal(harness.applyDecodedEnvelope({
        id: harness.requests.at(-1).id,
        kind: "result",
        name: harness.requests.at(-1).name,
        result: "late",
    }), false);
});

test("Ethereum error terminals cannot change authorization", async () => {
    const h = ethereumHarness();
    const address = "0x0000000000000000000000000000000000000001";
    applyEthereumConfiguration(h, address);
    const pending = h.provider.request({method: "personal_sign", params: ["0x01"]});
    h.applyDecodedEnvelope({id: h.requests[0].id, name: "signPersonalMessage", kind: "error", error: {code: 4100, message: "Unauthorized"}});
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(h.provider.selectedAddress, address);
    applyEthereumConfiguration(h);
    assert.equal(h.provider.selectedAddress, null);
});

test("Ethereum chain results settle without modifying account or network state", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    for (const method of ["wallet_switchEthereumChain", "wallet_addEthereumChain"]) {
        const h = ethereumHarness();
        applyEthereumConfiguration(h, address);
        const pending = h.provider.request({method, params: [{chainId: "0x2"}]});
        h.applyDecodedEnvelope({id: h.requests[0].id, name: h.requests[0].name, kind: "result", result: null});
        assert.equal(await pending, null);
        assert.equal(h.provider.chainId, "0x1");
        assert.equal(h.provider.selectedAddress, address);
        applyEthereumConfiguration(h, address, "0x2");
        assert.equal(h.provider.chainId, "0x2");
    }
});

test("Ethereum same-chain switches consult native while preserving pending signing", async () => {
    const harness = ethereumHarness();
    const address = "0x0000000000000000000000000000000000000001";
    applyEthereumConfiguration(harness, address, "0x1");
    const signing = harness.provider.request({
        method: "personal_sign",
        params: ["0x01"],
    });
    const signingRequest = harness.requests[0];
    const before = normalized(harness.snapshot());
    const events = [];
    harness.provider.on("accountsChanged", accounts => events.push(accounts));
    harness.provider.on("chainChanged", chainId => events.push(chainId));

    const switching = harness.provider.request({method: "wallet_switchEthereumChain", params: [{chainId: "0x1"}]});
    harness.applyDecodedEnvelope({id: harness.requests.at(-1).id, kind: "result", name: "switchEthereumChain", result: null});
    assert.equal(await switching, null);
    assert.equal(harness.requests.length, 2);
    assert.deepEqual(normalized(harness.snapshot()), before);
    assert.deepEqual(events, []);
    harness.applyDecodedEnvelope({
        id: signingRequest.id,
        kind: "result",
        name: signingRequest.name,
        result: "0xsignature",
    });
    assert.equal(await signing, "0xsignature");
});

test("Ethereum queued switches compare the loaded chain without granting accounts", async () => {
    const harness = ethereumHarness();
    const sameChain = harness.provider.request({
        method: "wallet_switchEthereumChain",
        params: [{chainId: "0x2"}],
    });
    const differentChain = harness.provider.request({
        method: "wallet_switchEthereumChain",
        params: [{chainId: "0x1"}],
    });
    assert.equal(harness.requests.length, 0);

    applyEthereumConfiguration(harness, "", "0x2");

    harness.applyDecodedEnvelope({id: harness.requests[0].id, kind: "result", name: "switchEthereumChain", result: null});
    assert.equal(await sameChain, null);
    assert.equal(harness.requests.length, 2);
    const request = harness.requests[1];
    assert.equal(request.data.chainId, "0x1");
    applyEthereumConfiguration(harness, "", "0x1");
    harness.applyDecodedEnvelope({
        id: request.id,
        kind: "result",
        name: request.name,
        result: null,
    });
    assert.equal(await differentChain, null);
    assert.equal(harness.provider.chainId, "0x1");
    assert.equal(harness.provider.selectedAddress, null);
});

test("Ethereum normalizes external chain IDs without mutating caller data", async () => {
    for (const method of ["wallet_addEthereumChain", "wallet_switchEthereumChain"]) {
        for (const chainId of ["0xA", "0xaB"]) {
            const harness = ethereumHarness();
            applyEthereumConfiguration(harness);
            const input = Object.freeze({chainId, chainName: "Test chain"});
            const pending = harness.provider.request({method, params: [input]});
            const request = harness.requests[0];
            assert.deepEqual(normalized(request.data), {
                chainId: chainId.toLowerCase(),
                ...(method === "wallet_addEthereumChain" ? {chainName: input.chainName} : {}),
            });
            assert.equal(input.chainId, chainId);
            applyEthereumConfiguration(harness, "", chainId.toLowerCase());
            harness.applyDecodedEnvelope({
                id: request.id,
                kind: "result",
                name: request.name,
                result: null,
            });
            assert.equal(await pending, null);
            assert.equal(harness.provider.chainId, chainId.toLowerCase());
        }
    }
});

test("queued Ethereum chain requests retain only the fields needed by the operation", async () => {
    for (const method of ["wallet_addEthereumChain", "wallet_switchEthereumChain"]) {
        const harness = ethereumHarness();
        const input = {
            chainId: "0xA",
            rpcUrls: ["https://rpc.example"],
            nativeCurrency: {name: "Test", symbol: "TEST", decimals: 18},
        };
        const pending = harness.provider.request({method, params: [input]});
        input.chainId = "0x2";
        input.rpcUrls[0] = "https://changed.example";
        input.nativeCurrency.symbol = "CHANGED";
        const prototypes = ["Object.prototype", "Array.prototype"].map(
            expression => vm.runInContext(expression, harness.context)
        );
        for (const prototype of prototypes) {
            prototype.toJSON = () => { throw new Error("Inherited serializer called"); };
        }
        try {
            applyEthereumConfiguration(harness);
            assert.deepEqual(normalized(harness.requests[0].data), {
                chainId: "0xa",
                ...(method === "wallet_addEthereumChain" ? {
                    rpcUrls: ["https://rpc.example"],
                    nativeCurrency: {name: "Test", symbol: "TEST", decimals: 18},
                } : {}),
            });
        } finally {
            for (const prototype of prototypes) { delete prototype.toJSON; }
        }
        const request = harness.requests[0];
        applyEthereumConfiguration(harness, "", "0xa");
        harness.applyDecodedEnvelope({
            id: request.id,
            kind: "result",
            name: request.name,
            result: null,
        });
        assert.equal(await pending, null);
    }
});

test("Ethereum normalizes uppercase IDs before comparing the current chain", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0xa");
    const pending = harness.provider.request({method: "wallet_switchEthereumChain", params: [{chainId: "0xA"}]});
    assert.equal(harness.requests[0].data.chainId, "0xa");
    harness.applyDecodedEnvelope({id: harness.requests[0].id, kind: "result", name: "switchEthereumChain", result: null});
    assert.equal(await pending, null);
    assert.equal(harness.requests.length, 1);
    assert.equal(harness.provider.chainId, "0xa");
});

test("Ethereum chain requests ignore later String prototype changes", async () => {
    for (const method of ["wallet_addEthereumChain", "wallet_switchEthereumChain"]) {
        for (const name of ["startsWith", "toLowerCase"]) {
            const harness = ethereumHarness();
            applyEthereumConfiguration(harness);
            const prototype = vm.runInContext("String.prototype", harness.context);
            const original = prototype[name];
            prototype[name] = name === "startsWith" ? () => false : () => "0x1";
            let pending;
            try {
                pending = harness.provider.request({
                    method,
                    params: [{chainId: "0xA"}],
                });
                pending.catch(() => {});
                assert.equal(harness.requests.length, 1);
                assert.equal(harness.requests[0].data.chainId, "0xa");
            } finally {
                prototype[name] = original;
            }
            const request = harness.requests[0];
            applyEthereumConfiguration(harness, "", "0xa");
            harness.applyDecodedEnvelope({
                id: request.id,
                kind: "result",
                name: request.name,
                result: null,
            });
            assert.equal(await pending, null);
            assert.equal(harness.provider.chainId, "0xa");
        }
    }
});

test("Ethereum rejects invalid chain IDs before wallet transport", async () => {
    const invalidChainIds = [
        "0XA",
        "0x01",
        "0x0A",
        "0x0",
        "0x8000000000000000",
    ];
    for (const method of [
        "wallet_addEthereumChain",
        "wallet_switchEthereumChain",
    ]) {
        const harness = ethereumHarness();
        applyEthereumConfiguration(harness);
        for (const chainId of invalidChainIds) {
            const requestCount = harness.requests.length;
            await assert.rejects(
                harness.provider.request({
                    method,
                    params: [{chainId}],
                }),
                error => error.code === -32602,
                `${method} ${chainId}`
            );
            assert.equal(harness.requests.length, requestCount);
        }
    }
});

test("Ethereum rejects malformed account-bearing results without state changes", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    const accountsHarness = ethereumHarness();
    applyEthereumConfiguration(accountsHarness);
    const accounts = accountsHarness.provider.request({
        method: "eth_requestAccounts",
        params: [],
    });
    accountsHarness.applyDecodedEnvelope({
        id: accountsHarness.requests[0].id,
        kind: "result",
        name: "requestAccounts",
        result: "invalid",
    });
    await assert.rejects(accounts, error => error.code === -32603);
    assert.equal(accountsHarness.provider.selectedAddress, null);

    const chainHarness = ethereumHarness();
    applyEthereumConfiguration(chainHarness, address, "0x1");
    const chain = chainHarness.provider.request({
        method: "wallet_switchEthereumChain",
        params: [{chainId: "0x2"}],
    });
    chainHarness.applyDecodedEnvelope({
        id: chainHarness.requests[0].id,
        kind: "result",
        name: "switchEthereumChain",
        result: "invalid",
    });
    await assert.rejects(chain, error => error.code === -32603);
    assert.equal(chainHarness.provider.chainId, "0x1");
    assert.equal(chainHarness.provider.selectedAddress, address);
});

test("malformed raw configuration during request normalization leaves Ethereum usable", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    const trigger = {
        toJSON() {
            harness.dispatch({
                kind: "response",
                response: {kind: "configuration", state: null},
            });
            return {};
        },
    };
    const pending = harness.window.ethereum.request({method: "eth_custom", params: [trigger]});
    const request = pageMessages(harness, "rpc").at(-1);
    assert.ok(request);
    harness.dispatch({
        id: request.message.id,
        kind: "rpc",
        response: terminalResponse({
            id: request.message.id, provider: "ethereum", name: null, result: true,
        }),
    });
    assert.equal(await pending, true);
    assert.equal(await harness.window.ethereum.request({method: "eth_chainId"}), "0x1");
});

test("Ethereum retires queued work when normalization sees stale transport", async () => {
    const harness = ethereumHarness();
    const queued = harness.provider.request({method: "eth_chainId"});
    const queuedRejected = assert.rejects(
        queued,
        error => error.code === 4900
    );
    const current = harness.provider.request({
        method: "eth_custom",
        params: [{
            toJSON() {
                harness.setCurrent(false);
                return {value: 1};
            },
        }],
    });
    await Promise.all([
        queuedRejected,
        assert.rejects(current, error => error.code === 4900),
    ]);
    assert.equal(harness.snapshot().phase, "retired");
});

test("Ethereum preserves batch IDs when the transport retires during normalization", async () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness);
    const inputs = [
        {id: 0, method: "eth_custom", params: [{toJSON() { harness.setCurrent(false); return 1; }}]},
        {id: "next", method: "eth_blockNumber"},
    ];
    const results = await new Promise((resolve, reject) => harness.provider.sendAsync(inputs,
        (error, responses) => error ? reject(error) : resolve(responses)));
    assert.deepEqual(normalized(results.map(({id, error}) => [id, error.code])), [[0, 4900], ["next", 4900]]);
    assert.equal(harness.rpc.length, 0);
});

test("Ethereum revocation rejects authorization changes during request and batch normalization", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    for (const initialAddress of [address, ""]) {
        for (const batch of [false, true]) {
            const harness = ethereumHarness();
            applyEthereumConfiguration(harness, initialAddress);
            const payload = {
                id: 17,
                jsonrpc: "2.0",
                method: "wallet_revokePermissions",
                params: [{
                    toJSON() {
                        applyEthereumConfiguration(harness, address);
                        return {eth_accounts: {}};
                    },
                }],
            };
            if (batch) {
                const responses = await new Promise((resolve, reject) => harness.provider.sendAsync([payload],
                    (error, results) => error ? reject(error) : resolve(results)));
                assert.equal(responses[0].id, payload.id);
                assert.equal(responses[0].error.code, 4100);
            } else {
                await assert.rejects(harness.provider.request(payload), {code: 4100});
            }
            assert.equal(harness.disconnects.length, 0);
            assert.equal(harness.provider.selectedAddress, address);
        }
    }
});

test("late Ethereum revocation preserves newer account authorization", async () => {
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    for (const address of [firstAddress, secondAddress]) {
        for (const kind of ["result", "error"]) {
            const harness = ethereumHarness();
            applyEthereumConfiguration(harness, firstAddress);
            const revocation = harness.provider.request({
                method: "wallet_revokePermissions",
                params: [{eth_accounts: {}}],
            });
            applyEthereumConfiguration(harness);
            harness.applyConfiguration({address, chainId: "0x1"});
            const accountChanges = [];
            harness.provider.on("accountsChanged", accounts => {
                accountChanges.push(accounts);
            });
            const settled = kind === "result"
                ? assert.doesNotReject(revocation)
                : assert.rejects(revocation, error => error.code === -32603);
            harness.applyDecodedEnvelope({
                id: harness.disconnects[0].id,
                kind,
                name: "revokePermissions",
                ...(kind === "result" ? {result: null} : {
                    error: {code: -32603, message: "Failed to revoke permissions"},
                }),
            });
            await settled;
            applyEthereumConfiguration(harness, address);
            assert.equal(harness.provider.selectedAddress, address);
            assert.equal(harness.provider.selectedAddress, address);
            assert.deepEqual(accountChanges, []);
        }
    }
});

test("Ethereum revoke acknowledgement preserves a pending reconnect", async () => {
    const harness = ethereumHarness();
    const address = "0x0000000000000000000000000000000000000001";
    applyEthereumConfiguration(harness, address);
    const revocation = harness.provider.request({
        method: "wallet_revokePermissions",
        params: [{eth_accounts: {}}],
    });
    applyEthereumConfiguration(harness);
    const reconnect = harness.provider.request({method: "eth_requestAccounts"});
    harness.applyDecodedEnvelope({
        id: harness.disconnects[0].id,
        kind: "result",
        name: "revokePermissions",
        result: null,
    });
    await revocation;
    grantEthereum(harness, harness.requests.at(-1).id, address);
    assert.deepEqual(normalized(await reconnect), [address]);
    assert.equal(harness.provider.selectedAddress, address);
});

test("empty requestAccounts success cannot restore revoked authorization", async () => {
    const h = ethereumHarness();
    applyEthereumConfiguration(h);
    const pending = h.provider.request({method: "eth_requestAccounts"});
    h.applyDecodedEnvelope({id: h.requests[0].id, name: "requestAccounts", kind: "result", result: []});
    assert.deepEqual(normalized(await pending), []);
    assert.equal(h.provider.selectedAddress, null);
});

test("Ethereum snapshots grant and revoke the same account with increasing revisions", async () => {
    const h = ethereumHarness();
    const address = "0x0000000000000000000000000000000000000001";
    applyEthereumConfiguration(h, address);
    const revision = h.snapshot().nativeRevision;
    applyEthereumConfiguration(h);
    assert.equal(h.provider.selectedAddress, null);
    const pending = h.provider.request({method: "eth_requestAccounts"});
    grantEthereum(h, h.requests.at(-1).id, address);
    assert.deepEqual(normalized(await pending), [address]);
    assert.equal(h.provider.selectedAddress, address);
    assert.equal(h.snapshot().nativeRevision, revision + 2);
});

test("Ethereum rejects signing results after account authorization drifts", async () => {
    const harness = ethereumHarness();
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    applyEthereumConfiguration(harness, firstAddress);
    const signing = harness.provider.request({
        method: "personal_sign",
        params: ["0x01"],
    });
    const request = harness.requests.at(-1);
    harness.applyConfiguration({address: secondAddress, chainId: "0x1"});
    harness.applyDecodedEnvelope({
        id: request.id,
        kind: "result",
        name: request.name,
        result: "0xsignature",
    });
    await assert.rejects(signing, error => error.code === 4100);
    assert.equal(harness.provider.selectedAddress, secondAddress);

    const current = harness.provider.request({
        method: "personal_sign",
        params: ["0x02"],
    });
    const currentRequest = harness.requests.at(-1);
    applyEthereumConfiguration(harness, secondAddress, "0x2");
    harness.applyDecodedEnvelope({
        id: currentRequest.id,
        kind: "result",
        name: currentRequest.name,
        result: "0xcurrent",
    });
    await assert.rejects(current, error => error.code === 4100);
});

test("Ethereum settles a committed signature after later authorization drift", async () => {
    const harness = ethereumHarness();
    const firstAddress = "0x0000000000000000000000000000000000000001";
    const secondAddress = "0x0000000000000000000000000000000000000002";
    applyEthereumConfiguration(harness, firstAddress);
    const signing = harness.provider.request({
        method: "personal_sign",
        params: ["0x01"],
    });
    const request = harness.requests.at(-1);
    harness.applyConfiguration({address: secondAddress, chainId: "0x1"});
    harness.applyDecodedEnvelope({
        approvalCommitted: true,
        id: request.id,
        kind: "result",
        name: request.name,
        result: "0xsignature",
    });

    assert.equal(await signing, "0xsignature");
    assert.equal(harness.provider.selectedAddress, secondAddress);
});

test("Ethereum settles committed account approval without replacing newer state", async () => {
    const harness = ethereumHarness();
    const approvedAddress = "0x0000000000000000000000000000000000000001";
    const newerAddress = "0x0000000000000000000000000000000000000002";
    applyEthereumConfiguration(harness, "");
    const accounts = harness.provider.request({method: "eth_requestAccounts"});
    const request = harness.requests.at(-1);
    harness.applyConfiguration({address: newerAddress, chainId: "0x1"});
    harness.applyDecodedEnvelope({
        approvalCommitted: true,
        id: request.id,
        kind: "result",
        name: "requestAccounts",
        result: [approvedAddress],
    });

    assert.deepEqual(normalized(await accounts), [approvedAddress]);
    assert.equal(harness.provider.selectedAddress, newerAddress);
});

test("invalid initial Ethereum revision neither drains nor emits connect", async () => {
    const h = ethereumHarness();
    let connects = 0;
    h.provider.on("connect", () => connects++);
    const pending = h.provider.request({method: "eth_chainId"});
    assert.equal(h.applyConfiguration({address: "", chainId: "0x2"}, -1), false);
    assert.equal(h.isReady(), false);
    assert.equal(connects, 0);
    applyEthereumConfiguration(h, "", "0x3");
    assert.equal(await pending, "0x3");
    assert.equal(connects, 1);
});

test("Ethereum first connect follows current configuration events synchronously", () => {
    for (const retireDuring of [null, "accountsChanged", "chainChanged", "networkChanged"]) {
        const harness = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: true});
        const events = [];
        for (const name of ["accountsChanged", "chainChanged", "networkChanged", "connect"]) {
            harness.provider.on(name, value => {
                events.push(name);
                if (name === "connect") {
                    assert.equal(Object.isFrozen(value), true);
                    assert.deepEqual(normalized(value), {chainId: "0x2"});
                }
                if (name === retireDuring) { harness.retire(); }
            });
        }
        harness.applyConfiguration({
            address: "0x0000000000000000000000000000000000000001",
            chainId: "0x2",
        });
        if (retireDuring === null) {
            assert.deepEqual(events, [
                "accountsChanged", "chainChanged", "networkChanged", "connect",
            ]);
        } else {
            assert.equal(events.includes("connect"), false);
        }
        harness.runTimers();
        assert.equal(events.filter(name => name === "connect").length,
            retireDuring === null ? 1 : 0);
    }
});

test("Ethereum replays one authoritative connect to late public listeners", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x2");
    const connects = [];
    const removed = value => connects.push(["removed", normalized(value)]);
    harness.provider.on("connect", removed);
    harness.provider.removeListener("connect", removed);
    harness.provider.prependOnceListener("connect", value => {
        connects.push(["late", normalized(value)]);
    });
    harness.runTimers();
    assert.deepEqual(connects, [["late", {chainId: "0x2"}]]);

    harness.provider.on("connect", value => {
        connects.push(["later", normalized(value)]);
    });
    harness.runTimers();
    assert.deepEqual(connects, [["late", {chainId: "0x2"}]]);
});

test("Ethereum configuration reserves connect replay before later page timers", () => {
    for (const removeListener of [false, true]) {
        const harness = ethereumHarness();
        harness.runTimers();
        const events = [];
        const listener = value => {
            assert.deepEqual(normalized(value), {chainId: "0x2"});
            events.push("connect");
        };
        applyEthereumConfiguration(harness, "", "0x2");
        harness.context.setTimeout(() => {
            events.push("page timer");
            if (removeListener) {
                harness.provider.removeListener("connect", listener);
            }
        }, 1);
        harness.provider.on("connect", listener);
        assert.deepEqual(events, []);
        harness.runTimers();
        assert.deepEqual(events, ["connect", "page timer"]);
    }
});

test("public connect emits do not consume the authoritative replay", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x3");
    const connects = [];
    harness.provider.on("connect", value => {
        connects.push(normalized(value));
    });

    assert.equal(harness.provider.emit("connect", {chainId: "0x999"}), false);
    harness.runTimers();

    assert.deepEqual(connects, [{chainId: "0x3"}]);
    harness.provider.on("connect", value => {
        connects.push(["later", normalized(value)]);
    });
    harness.runTimers();
    assert.deepEqual(connects, [{chainId: "0x3"}]);
});

test("Ethereum removeAllListeners preserves argument count and tracking", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x4");
    let accountsChanged = 0;
    let removedConnects = 0;
    harness.provider.on("accountsChanged", () => { accountsChanged += 1; });
    harness.provider.on("connect", () => { removedConnects += 1; });

    harness.provider.removeAllListeners();
    harness.provider.emit("accountsChanged", []);
    harness.runTimers();

    assert.equal(harness.provider.listenerCount("accountsChanged"), 0);
    assert.equal(harness.provider.listenerCount("connect"), 0);
    assert.equal(accountsChanged, 0);
    assert.equal(removedConnects, 0);

    const retainedConnects = [];
    harness.provider.on("connect", value => {
        retainedConnects.push(normalized(value));
    });
    harness.provider.removeAllListeners(undefined);
    harness.runTimers();
    assert.equal(harness.provider.listenerCount("connect"), 1);
    assert.deepEqual(retainedConnects, [{chainId: "0x4"}]);
});

test("Ethereum connect tracking survives throwing removal hooks", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x5");
    const removed = () => {};
    harness.provider.on("connect", removed);
    harness.provider.once("removeListener", () => {
        throw new Error("removal hook failed");
    });

    assert.throws(
        () => harness.provider.removeListener("connect", removed),
        /removal hook failed/u
    );
    harness.runTimers();

    const connects = [];
    harness.provider.on("connect", value => connects.push(normalized(value)));
    harness.runTimers();
    assert.deepEqual(connects, [{chainId: "0x5"}]);
});

test("Ethereum connect replay keeps EventEmitter snapshot ordering", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x6");
    const connects = [];
    const second = () => connects.push("second");
    harness.provider.on("connect", () => {
        connects.push("first");
        harness.provider.removeListener("connect", second);
    });
    harness.provider.on("connect", second);

    harness.runTimers();

    assert.deepEqual(connects, ["first", "second"]);
    assert.equal(harness.provider.listenerCount("connect"), 1);
});

test("Ethereum connect replay retains its scheduler and contains listener inspection failures", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x6");
    const connects = [];
    vm.runInContext("setTimeout = () => { throw new Error('replaced timer'); }", harness.context);
    harness.provider.on("connect", value => connects.push(normalized(value)));
    const events = Object.getOwnPropertyDescriptor(harness.provider, "_events");
    Object.defineProperty(harness.provider, "_events", {
        configurable: true,
        get() { throw new Error("listener inspection failed"); },
    });
    assert.doesNotThrow(() => harness.runTimers());
    Object.defineProperty(harness.provider, "_events", events);
    assert.deepEqual(connects, []);
    harness.provider.once("connect", value => connects.push(normalized(value)));
    harness.runTimers();
    assert.deepEqual(connects, [{chainId: "0x6"}, {chainId: "0x6"}]);
});

test("Ethereum connect snapshots survive reentrant configuration", () => {
    for (const lateSubscription of [false, true]) {
        const harness = ethereumHarness();
        if (lateSubscription) {
            applyEthereumConfiguration(harness, "", "0x6");
        }
        const connects = [];
        harness.provider.on("connect", () => {
            connects.push("first");
            applyEthereumConfiguration(harness, "", "0x6");
        });
        harness.provider.on("connect", () => connects.push("second"));

        if (!lateSubscription) {
            applyEthereumConfiguration(harness, "", "0x6");
        }
        harness.runTimers();

        assert.deepEqual(connects, ["first", "second"]);
    }
});

test("Ethereum tracks the exact once listener removed before connect replay", () => {
    const harness = ethereumHarness();
    applyEthereumConfiguration(harness, "", "0x6");
    let connects = 0;
    const listener = () => { connects += 1; };
    harness.provider.once("connect", listener);
    harness.provider.prependOnceListener("connect", listener);
    harness.provider.removeListener("connect", listener);

    harness.runTimers();

    assert.equal(connects, 1);
    assert.equal(harness.provider.listenerCount("connect"), 0);
});

test("Ethereum connect replay waits for copied state and fences retirement", () => {
    const copied = inpageHarness();
    dispatchConfigurations(copied);
    copied.evaluate();
    const connects = [];
    copied.window.ethereum.on("connect", value => connects.push(normalized(value)));
    copied.runTimers();
    assert.deepEqual(connects, []);
    dispatchConfigurations(copied, {chainId: "0x4"});
    assert.deepEqual(connects, []);
    copied.runTimers();
    assert.deepEqual(connects, [{chainId: "0x4"}]);

    const retired = ethereumHarness();
    applyEthereumConfiguration(retired, "", "0x5");
    let retiredConnects = 0;
    retired.provider.on("connect", () => { retiredConnects += 1; });
    retired.retire();
    retired.runTimers();
    assert.equal(retiredConnects, 0);
});

test("Ethereum retirement preserves connect replay history", async () => {
    for (const wasReady of [false, true]) {
        const harness = inpageHarness();
        const provider = harness.window.ethereum;
        const connects = [];
        provider.on("connect", value => connects.push(["first", value.chainId]));
        if (wasReady) {
            dispatchConfigurations(harness);
            harness.runTimers();
            connects.length = 0;
        }

        harness.window.bigWalletInpageProviderGenerationToken = "stale";
        await assert.rejects(provider.request({method: "eth_chainId"}), error => error.code === 4900);
        harness.evaluate();
        assert.equal(harness.window.ethereum, provider);
        dispatchConfigurations(harness, {chainId: "0x2"});
        assert.deepEqual(connects, wasReady ? [] : [["first", "0x2"]]);
        provider.on("connect", value => connects.push(["late", value.chainId]));
        dispatchConfigurations(harness, {chainId: "0x3"});
        harness.runTimers();
        assert.deepEqual(connects, wasReady
            ? [["first", "0x3"], ["late", "0x3"]]
            : [["first", "0x2"]]);
    }
});

test("Ethereum connect replay waits for raw bootstrap failure recovery", async () => {
    const harness = inpageHarness();
    const pending = harness.window.ethereum.request({method: "eth_chainId"});
    harness.dispatch({kind: "response", response: {
        kind: "configurationError",
        error: {code: 4900, message: "Failed to communicate with Big Wallet"},
    }});
    await assert.rejects(pending, error => error.code === 4900);
    const connects = [];
    harness.window.ethereum.on("connect", value => connects.push(normalized(value)));
    harness.runTimers();
    assert.deepEqual(connects, []);
    dispatchConfigurations(harness, {chainId: "0x7"});
    harness.runTimers();
    assert.deepEqual(connects, [{chainId: "0x7"}]);
});

test("invalid initial Solana revision preserves the loading queue", async () => {
    const h = solanaHarness();
    const pending = h.provider.connect();
    assert.equal(applySolanaConfiguration(h, {nativeRevision: -1}), false);
    assert.equal(h.requests.length, 0);
    applySolanaConfiguration(h);
    grantSolana(h, h.requests[0].id, firstSolanaKey);
    assert.equal((await pending).publicKey.toString(), firstSolanaKey);
});

test("Solana bounds loading work without retiring the ready provider", async () => {
    const harness = solanaHarness();
    const connections = Array.from({length: 65}, () => harness.provider.connect());
    const overflow = assert.rejects(connections[64], error => error.code === 4900);

    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    for (const request of harness.requests) {
        harness.applyDecodedEnvelope(harness.provider, {id: request.id, kind: "result", name: "connect", result: {publicKey: firstSolanaKey}});
    }
    const connected = await Promise.all(connections.slice(0, 64));
    assert.deepEqual(
        connected.map(value => value.publicKey.toString()),
        Array(64).fill(firstSolanaKey)
    );
    await overflow;
    assert.equal(harness.requests.length, 64);
    assert.equal(
        (await nativeSolanaConnect(harness)).publicKey.toString(),
        firstSolanaKey
    );
});

test("Solana ignores terminal envelopes until an operation is dispatched", async () => {
    const harness = solanaHarness();
    const connection = harness.provider.connect();
    assert.equal(harness.applyDecodedEnvelope(harness.provider, {
        id: 2,
        kind: "result",
        name: "connect",
        result: {publicKey: firstSolanaKey},
    }), false);
    assert.equal(harness.requests.length, 0);
    applySolanaConfiguration(harness);
    assert.equal(harness.requests.length, 1);
    grantSolana(harness, harness.requests[0].id, firstSolanaKey);
    assert.equal((await connection).publicKey.toString(), firstSolanaKey);
});

test("Solana late connect cannot overwrite newer authorization", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    const connection = harness.provider.connect();
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 1,
    });
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.requests[0].id,
        kind: "result",
        name: "connect",
        result: {publicKey: firstSolanaKey},
    });
    await assert.rejects(connection, error => error.code === 4100);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);
});

test("Solana connect without a snapshot cannot authorize an account", async () => {
    const h = solanaHarness();
    applySolanaConfiguration(h);
    const pending = h.provider.connect();
    h.applyDecodedEnvelope(h.provider, {kind: "result", id: h.requests[0].id, name: "connect", result: {publicKey: firstSolanaKey}});
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(h.provider.publicKey, null);
});

test("Solana silent connect checks native grants without requiring a cached account", async () => {
    const harness = solanaHarness();
    const connection = harness.standardProvider.standardConnect({silent: true});
    assert.equal(harness.requests.length, 0);
    applySolanaConfiguration(harness);
    assert.equal(harness.requests.length, 1);
    assert.equal(harness.requests[0].body.object.params.onlyIfTrusted, true);
    harness.applyDecodedEnvelope(harness.provider, {id: harness.requests[0].id, kind: "error", name: "connect", error: {code: 4100, message: "Not authorized"}});
    assert.deepEqual(normalized(await connection), {accounts: []});
});

test("Solana rejects malformed trust options before registering or dispatching connections", async () => {
    for (const ready of [false, true]) {
        const harness = solanaHarness();
        if (ready) { applySolanaConfiguration(harness); }
        for (const onlyIfTrusted of [null, "true", 1, [], {}]) {
            for (const request of [
                () => harness.provider.connect({onlyIfTrusted}),
                () => harness.provider.request({method: "connect", params: {onlyIfTrusted}}),
            ]) {
                let pending;
                assert.doesNotThrow(() => { pending = request(); });
                await assert.rejects(pending, error => error.code === -32602);
                assert.equal(harness.requests.length, 0);
            }
        }
        const connection = harness.provider.connect({onlyIfTrusted: true});
        if (!ready) { applySolanaConfiguration(harness); }
        assert.equal(harness.requests.length, 1);
        assert.equal(harness.requests[0].id, 2);
        grantSolana(harness, harness.requests[0].id, firstSolanaKey);
        assert.equal((await connection).publicKey.toString(), firstSolanaKey);
    }
});

test("Solana accepts missing undefined and boolean trust options", async () => {
    for (const params of [undefined, {}, {onlyIfTrusted: undefined},
        {onlyIfTrusted: false}, {onlyIfTrusted: true}]) {
        const harness = solanaHarness();
        applySolanaConfiguration(harness);
        const connection = harness.provider.connect(params);
        assert.equal(harness.requests.length, 1);
        const forwarded = harness.requests[0].body.object.params;
        assert.deepEqual(forwarded === undefined ? undefined : normalized(forwarded),
            params === undefined ? undefined : normalized(params));
        grantSolana(harness, harness.requests[0].id, firstSolanaKey);
        assert.equal((await connection).publicKey.toString(), firstSolanaKey);
    }
});

test("Solana silent connect preserves non-enumerable and inherited options in queued and ready requests", async () => {
    for (const ready of [false, true]) {
        const harness = solanaHarness();
        if (ready) { applySolanaConfiguration(harness); }
        let reads = 0;
        class Options {
            silent = true;
            get onlyIfTrusted() { reads += 1; return this.silent; }
        }
        const options = new Options();
        const defaults = Object.assign(Object.create(null), {onlyIfTrusted: true});
        const pending = [
            harness.provider.connect(Object.defineProperty({}, "onlyIfTrusted", {value: true})),
            harness.provider.request({method: "connect", params: options}),
            harness.provider.connect({onlyIfTrusted: true, toJSON() { return {context: 1}; }}),
            harness.provider.connect(Object.create(defaults)),
        ];
        options.silent = false;
        defaults.onlyIfTrusted = false;
        if (!ready) { applySolanaConfiguration(harness); }
        assert.equal(reads, 1);
        assert.deepEqual(harness.requests.map(request => normalized(request.body.object.params)),
            pending.map(() => ({onlyIfTrusted: true})));
        for (const [index, request] of harness.requests.entries()) {
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id, kind: "error", name: "connect", error: {code: 4100, message: "Not authorized"},
            });
            await assert.rejects(pending[index], error => error.code === 4100);
        }
    }
});

test("Solana never dispatches an interactive connect for invalid or conflicting silent options", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    for (const params of [
        Object.defineProperty({}, "onlyIfTrusted", {value: "true"}),
        Object.create({get onlyIfTrusted() { return 1; }}),
        Object.create({__proto__: null, get onlyIfTrusted() { return "true"; }}),
        {onlyIfTrusted: true, toJSON() { return {onlyIfTrusted: false}; }},
        {onlyIfTrusted: true, toJSON() { return null; }},
    ]) {
        await assert.rejects(harness.provider.connect(params), error => error.code === -32602);
    }
    assert.equal(harness.requests.length, 0);
});

test("Solana rejects malformed trust getters before JSON can omit or coerce their values", async () => {
    for (const ready of [false, true]) {
        const harness = solanaHarness();
        if (ready) { applySolanaConfiguration(harness); }
        let serializations = 0;
        const malformed = [
            () => true,
            Symbol("silent"),
            {toJSON() { serializations += 1; return undefined; }},
            {toJSON() { serializations += 1; return true; }},
        ];
        for (const value of malformed) {
            for (const params of [{}, {toJSON: null}, Object.create({toJSON: false}),
                {toJSON() { serializations += 1; return {}; }}]) {
                let reads = 0;
                Object.defineProperty(params, "onlyIfTrusted", {
                    enumerable: true, get() { reads += 1; return value; },
                });
                await assert.rejects(harness.provider.connect(params), error => error.code === -32602);
                assert.equal(reads, 1);
            }
        }
        if (!ready) { applySolanaConfiguration(harness); }
        assert.equal(serializations, 0);
        assert.equal(harness.requests.length, 0);
    }
});

test("Solana reads an enumerable trust getter once when toJSON is not a serializer", async () => {
    for (const ready of [false, true]) {
        const harness = solanaHarness();
        if (ready) { applySolanaConfiguration(harness); }
        let serializerReads = 0;
        const inherited = {get toJSON() { serializerReads += 1; return undefined; }};
        const options = [
            {toJSON: undefined},
            {toJSON: null},
            {},
            Object.create({toJSON: false}),
            Object.create(inherited),
            Object.create({toJSON() { throw new Error("Shadowed serializer"); }}, {toJSON: {value: 0}}),
        ];
        const reads = options.map(() => 0);
        const connections = options.map((option, index) => harness.provider.connect(
            Object.defineProperty(option, "onlyIfTrusted", {
                enumerable: true,
                get() { return ++reads[index] === 1; },
            })
        ));
        if (!ready) { applySolanaConfiguration(harness); }
        assert.deepEqual(reads, options.map(() => 1));
        assert.equal(serializerReads, 1);
        assert.equal(harness.requests.length, options.length);
        for (const request of harness.requests) {
            assert.deepEqual(normalized(request.body.object.params), {onlyIfTrusted: true});
            grantSolana(harness, request.id, firstSolanaKey);
        }
        await Promise.all(connections);
    }
});

test("Solana snapshots trust with the original serializer receiver and JSON root key", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    for (const result of ["self", "omitted", "destructured", "conflict"]) {
        let reads = 0;
        let calls = 0;
        const options = {
            get onlyIfTrusted() { return ++reads === 1; },
            toJSON(key) {
                calls += 1;
                assert.equal(this, options);
                assert.equal(key, "");
                if (result === "self") { return this; }
                if (result === "destructured") {
                    const {onlyIfTrusted, ...rest} = this;
                    return rest;
                }
                return result === "omitted" ? {} : {onlyIfTrusted: false};
            },
        };
        const count = harness.requests.length;
        const pending = harness.provider.connect(options);
        if (result === "conflict") {
            await assert.rejects(pending, error => error.code === -32602);
            assert.equal(harness.requests.length, count);
        } else {
            const request = harness.requests[count];
            assert.equal(request.body.object.params.onlyIfTrusted, true);
            grantSolana(harness, request.id, firstSolanaKey);
            await pending;
        }
        assert.equal(reads, result === "destructured" ? 2 : 1);
        assert.equal(calls, 1);
    }
});

test("Solana reads trust getters once when descriptors inherit a false value", async () => {
    for (const enumerable of [false, true]) {
        const harness = solanaHarness(null, {trustReads: 0});
        const prototype = vm.runInContext("Object.prototype", harness.context);
        const options = vm.runInContext("({get onlyIfTrusted() { trustReads += 1; return true; }})", harness.context);
        Object.defineProperty(options, "onlyIfTrusted", {enumerable});
        Object.defineProperty(prototype, "value", {configurable: true, writable: true, value: false});
        let connection;
        try {
            connection = harness.provider.connect(options);
        } finally {
            delete prototype.value;
        }
        applySolanaConfiguration(harness);
        assert.equal(harness.context.trustReads, 1);
        assert.equal(harness.requests.length, 1);
        const request = harness.requests[0];
        assert.equal(request.body.object.params.onlyIfTrusted, true);
        grantSolana(harness, request.id, firstSolanaKey);
        assert.equal((await connection).publicKey.toString(), firstSolanaKey);
    }
});

test("Solana snapshots its trust getter once and ignores Object.prototype options", async () => {
    const harness = solanaHarness();
    let reads = 0;
    const connection = harness.provider.connect({
        get onlyIfTrusted() { reads += 1; return true; },
    });
    const prototype = vm.runInContext("Object.prototype", harness.context);
    Object.defineProperty(prototype, "onlyIfTrusted", {
        configurable: true,
        get() { throw new Error("Inherited trust option accessed"); },
    });
    let withoutOption;
    let foreign;
    try {
        withoutOption = harness.provider.connect(vm.runInContext("({})", harness.context));
        foreign = harness.provider.connect(vm.runInNewContext(`
            Object.defineProperty(Object.prototype, "onlyIfTrusted", {
                get() { throw new Error("Foreign Object.prototype getter accessed"); }
            });
            ({})
        `));
        applySolanaConfiguration(harness);
    } finally {
        delete prototype.onlyIfTrusted;
    }
    assert.equal(reads, 1);
    assert.equal(harness.requests.length, 3);
    assert.equal(harness.requests[0].body.object.params.onlyIfTrusted, true);
    assert.deepEqual(normalized(harness.requests[1].body.object.params), {});
    assert.deepEqual(normalized(harness.requests[2].body.object.params), {});
    for (const request of harness.requests) { grantSolana(harness, request.id, firstSolanaKey); }
    for (const pending of [connection, withoutOption, foreign]) {
        assert.equal((await pending).publicKey.toString(), firstSolanaKey);
    }
});

test("Solana explicit and eager connects notify listeners after bootstrap", async () => {
    for (const options of [undefined, {onlyIfTrusted: true}]) {
        for (const advancesRevision of [false, true]) {
            const h = connectedSolanaHarness();
            const events = [];
            h.standardProvider.on("connect", key => events.push(key.toString()));
            const connecting = h.standardProvider.connect(options);
            assert.deepEqual(events, []);
            if (advancesRevision) {
                grantSolana(h, h.requests[0].id, firstSolanaKey);
            } else {
                completeSolanaConnect(h, connecting);
            }
            const result = await connecting.then(result => {
                assert.deepEqual(events, [firstSolanaKey]);
                return result;
            });
            assert.equal(result.publicKey.toString(), firstSolanaKey);
            assert.equal(h.requests.length, 1);
        }
    }
});

test("Solana connect does not duplicate bootstrap or fresh-grant events", async () => {
    for (const loading of [false, true]) {
        const h = inpageHarness();
        if (!loading) { dispatchConfigurations(h); }
        const events = [];
        h.window.solana.on("connect", key => events.push(key.toString()));
        const connecting = h.window.solana.connect();
        if (loading) { dispatchConfigurations(h, {publicKey: firstSolanaKey}); }
        const request = pageMessages(h, "request", "solana").at(-1).message;
        dispatchProviderResponse(h, {
            id: request.id, provider: "solana", name: "connect",
            state: pageSnapshot({publicKey: firstSolanaKey, solana: 2}),
            result: {publicKey: firstSolanaKey},
        });
        assert.equal((await connecting).publicKey.toString(), firstSolanaKey);
        assert.deepEqual(events, [firstSolanaKey]);
    }
});

test("Solana connect settles before reentrant notification handlers", async () => {
    const h = connectedSolanaHarness();
    const events = [];
    h.standardProvider.on("connect", key => {
        events.push(key.toString());
        completeSolanaConnect(h);
        h.Solana.retire(h.provider);
    });
    const result = await nativeSolanaConnect(h);
    assert.equal(result.publicKey.toString(), firstSolanaKey);
    assert.deepEqual(events, [firstSolanaKey]);
    assert.equal(h.provider.publicKey, null);
});

test("Solana drains loading connects FIFO and rejects a stale grant", async () => {
    const h = solanaHarness();
    const first = h.provider.connect();
    const second = h.provider.connect();
    applySolanaConfiguration(h);
    assert.deepEqual(h.requests.map(x => x.id), [2, 4]);
    grantSolana(h, 2, firstSolanaKey);
    assert.equal((await first).publicKey.toString(), firstSolanaKey);
    applySolanaConfiguration(h);
    h.applyDecodedEnvelope(h.provider, {id: 4, name: "connect", kind: "result", result: {publicKey: firstSolanaKey}});
    await assert.rejects(second, error => error.code === 4100);
    assert.equal(h.provider.publicKey, null);
});

test("Solana shares disconnect work and waits for authoritative revocation", async () => {
    const h = connectedSolanaHarness();
    const first = h.provider.disconnect();
    const second = h.provider.externalDisconnect();
    assert.equal(first, second);
    assert.equal(h.disconnects.length, 1);
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
    applySolanaConfiguration(h);
    h.applyDecodedEnvelope(h.provider, {id: h.disconnects[0].id, name: "revokePermissions", kind: "result", result: null});
    assert.equal(await first, true);
    assert.equal(h.provider.publicKey, null);
    applySolanaConfiguration(h, {publicKey: firstSolanaKey});
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
});

test("Solana disconnect waits for bootstrap before revoking the retained grant", async () => {
    const h = solanaHarness();
    const first = h.provider.disconnect();
    assert.equal(h.provider.disconnect(), first);
    assert.equal(h.disconnects.length, 0);
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 3});
    assert.equal(h.disconnects.length, 1);
    assert.equal(h.requests.length, 0);
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
    applySolanaConfiguration(h, {nativeRevision: 4});
    h.applyDecodedEnvelope(h.provider, {
        id: h.disconnects[0].id, name: "revokePermissions", kind: "result", result: null,
    });
    assert.equal(await first, true);
    assert.equal(h.provider.publicKey, null);
});

test("a queued Solana disconnect propagates bootstrap failure without native work", async () => {
    const h = solanaHarness();
    const pending = h.provider.disconnect();
    h.applyDecodedEnvelope(h.provider, {
        kind: "configurationError", error: {code: 4900, message: "Native unavailable"},
    });
    await assert.rejects(pending, error => error.code === 4900 && error.message === "Native unavailable");
    assert.equal(h.disconnects.length, 0);
    applySolanaConfiguration(h, {publicKey: firstSolanaKey});
    assert.equal(h.disconnects.length, 0);
});

test("a queued Solana disconnect reaches native even when bootstrap has no grant", async () => {
    const h = solanaHarness();
    const pending = h.provider.disconnect();
    assert.equal(h.disconnects.length, 0);
    applySolanaConfiguration(h);
    assert.equal(h.disconnects.length, 1);
    assert.equal(h.requests.length, 0);
    h.applyDecodedEnvelope(h.provider, {
        id: h.disconnects[0].id, name: "revokePermissions", kind: "result", result: null,
    });
    assert.equal(await pending, true);
});

test("a queued Solana disconnect cannot dispatch after provider replacement", async () => {
    const h = solanaHarness();
    const pending = h.provider.disconnect();
    h.provider.retire();
    applySolanaConfiguration(h, {publicKey: firstSolanaKey});
    await assert.rejects(pending, error => error.code === 4900);
    assert.equal(h.disconnects.length, 0);
});

test("Solana starts a new disconnect after authorization changes", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 0,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
    });
    const first = harness.provider.disconnect();

    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 1,
    });
    const second = harness.provider.disconnect();

    assert.notEqual(first, second);
    assert.equal(harness.disconnects.length, 2);
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.disconnects[0].id,
        kind: "result",
        name: "revokePermissions",
        result: null,
    });
    assert.equal(await first, true);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);

    applySolanaConfiguration(harness);
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.disconnects[1].id,
        kind: "result",
        name: "revokePermissions",
        result: null,
    });
    assert.equal(await second, true);
    assert.equal(harness.provider.publicKey, null);
});

test("Solana failed disconnect preserves authorization and concurrent signing", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 4,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 4,
    });
    const before = harness.Solana.snapshot(harness.provider);
    const disconnect = harness.provider.disconnect();
    const signing = harness.provider.signMessage(new Uint8Array([1]));
    const signingRequest = harness.requests.at(-1);

    assert.deepEqual(harness.Solana.snapshot(harness.provider), before);
    harness.applyDecodedEnvelope(harness.provider, {
        error: {code: -32603, message: "Failed to revoke permissions"},
        id: harness.disconnects[0].id,
        kind: "error",
        name: "revokePermissions",
    });
    await assert.rejects(disconnect, error => error.code === -32603);
    assert.deepEqual(harness.Solana.snapshot(harness.provider), before);

    harness.applyDecodedEnvelope(harness.provider, {
        id: signingRequest.id,
        kind: "result",
        name: "signMessage",
        result: validSignature,
    });
    assert.equal((await signing).signature.length, 64);
    assert.deepEqual(harness.Solana.snapshot(harness.provider), before);

    const transportFailure = solanaHarness(before);
    applySolanaConfiguration(transportFailure, {
        publicKey: before.publicKey,
        isConnected: before.isConnected,
        nativeRevision: before.nativeRevision,
    });
    transportFailure.setDisconnectPost(false);
    await assert.rejects(
        transportFailure.provider.disconnect(),
        error => error.code === 4900
    );
    assert.deepEqual(
        normalized(transportFailure.Solana.snapshot(transportFailure.provider)),
        normalized(before)
    );
    assert.equal(transportFailure.provider.retired, false);
});

test("successful Solana disconnect fences concurrent uncommitted signing", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 2,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 2,
    });
    const disconnect = harness.provider.disconnect();
    const signing = harness.provider.signMessage(new Uint8Array([1]));
    const signingRejected = assert.rejects(
        signing,
        error => error.code === 4100
    );
    const signingRequest = harness.requests.at(-1);

    applySolanaConfiguration(harness);
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.disconnects[0].id,
        kind: "result",
        name: "revokePermissions",
        result: null,
    });
    assert.equal(await disconnect, true);
    assert.equal(harness.Solana.snapshot(harness.provider).nativeRevision, 3);
    assert.equal(harness.provider.publicKey, null);

    harness.applyDecodedEnvelope(harness.provider, {
        id: signingRequest.id,
        kind: "result",
        name: "signMessage",
        result: validSignature,
    });
    await signingRejected;
});

test("a fresh generation accepts a lower authoritative revision than its copied baseline", () => {
    const h = solanaHarness({publicKey: firstSolanaKey, isConnected: true, nativeRevision: 10});
    applySolanaConfiguration(h, {publicKey: secondSolanaKey, nativeRevision: 0});
    assert.equal(h.provider.publicKey.toString(), secondSolanaKey);
    assert.equal(h.Solana.snapshot(h.provider).nativeRevision, 0);
});

test("stale Solana snapshots cannot restore a revoked account", () => {
    const h = connectedSolanaHarness();
    applySolanaConfiguration(h, {nativeRevision: 3});
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 2});
    assert.equal(h.provider.publicKey, null);
    assert.equal(h.Solana.snapshot(h.provider).nativeRevision, 3);
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 4});
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
});

test("same-account Solana revisions fence operations without duplicate account events", async () => {
    const h = connectedSolanaHarness();
    let events = 0;
    h.standardProvider.on("accountChanged", () => events++);
    const signing = h.provider.signMessage(new Uint8Array([1]));
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 4});
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 4});
    h.applyDecodedEnvelope(h.provider, {id: h.requests[0].id, name: "signMessage", kind: "result", result: validSignature});
    await assert.rejects(signing, error => error.code === 4100);
    assert.equal(events, 0);
    assert.equal(h.Solana.snapshot(h.provider).nativeRevision, 4);
});

test("disconnected Solana snapshots advance authority without reconnecting from terminals", async () => {
    const h = solanaHarness();
    applySolanaConfiguration(h);
    const events = [];
    h.standardProvider.on("connect", key => events.push(key.toString()));
    const connecting = h.provider.connect();
    applySolanaConfiguration(h, {nativeRevision: 7});
    h.applyDecodedEnvelope(h.provider, {id: h.requests[0].id, name: "connect", kind: "result", result: {publicKey: firstSolanaKey}, approvalCommitted: true});
    assert.equal((await connecting).publicKey.toString(), firstSolanaKey);
    assert.equal(h.provider.publicKey, null);
    assert.equal(h.Solana.snapshot(h.provider).nativeRevision, 7);
    assert.deepEqual(events, []);
});

test("Solana rejects invalid worker revisions without changing authorization", () => {
    const h = connectedSolanaHarness();
    const before = h.Solana.snapshot(h.provider);
    for (const revision of [-1, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1]) {
        assert.equal(applySolanaConfiguration(h, {nativeRevision: revision}), false);
        assert.deepEqual(h.Solana.snapshot(h.provider), before);
    }
});

test("Solana reconnect is authorized by its snapshot before settlement", async () => {
    const h = connectedSolanaHarness();
    applySolanaConfiguration(h);
    const pending = h.provider.connect();
    grantSolana(h, h.requests[0].id, firstSolanaKey);
    assert.equal((await pending).publicKey.toString(), firstSolanaKey);
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
});

test("Solana accepts raw ArrayBuffer messages", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const bytes = new Uint8Array([1, 2, 3]);
    const signing = harness.provider.signMessage(bytes.buffer);
    assert.equal(harness.requests.at(-1).body.object.params.message, "0x010203");
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.requests.at(-1).id,
        kind: "result",
        name: "signMessage",
        result: validSignature,
    });
    assert.equal((await signing).signature.length, 64);
});

test("Solana snapshots dense byte arrays passed to public message signing", async () => {
    for (const useRequest of [false, true]) {
        const harness = solanaHarness();
        const message = [65, 66, 0, 255];
        const signing = useRequest
            ? harness.provider.request({method: "signMessage", params: {message}})
            : harness.provider.signMessage(message);
        message.fill(9);
        message.push(10);
        applySolanaConfiguration(harness, {publicKey: firstSolanaKey, nativeRevision: 1});
        const request = harness.requests.at(-1);
        assert.equal(request.body.object.params.message, "0x414200ff");
        assert.equal(request.body.object.params.messageEncoding, "hex");
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signMessage", result: validSignature,
        });
        assert.equal((await signing).signature.length, 64);
    }
});

test("Solana rejects sparse and invalid message arrays without reading accessors", async () => {
    const accessor = [65];
    Object.defineProperty(accessor, "0", {get() { assert.fail("message accessor must not run"); }});
    for (const message of [[-1], [256], [1.5], [NaN], [Infinity], ["65"], [null], [true], Array(1), Array(0xffffffff), accessor]) {
        const harness = connectedSolanaHarness();
        await assert.rejects(harness.provider.signMessage(message), error => error.code === 4200);
        assert.deepEqual(harness.requests, []);
    }
});

test("Solana rejects oversized hex and UTF-8 messages before cloning", async () => {
    const maximum = providerRequire("../Resources/protocol.generated.js").constants.MAX_PAYLOAD_BYTES;
    for (const params of [
        {message: "00".repeat(maximum / 2 + 1)},
        {message: `0x${"00".repeat(maximum / 2)}`},
        {message: "a".repeat(maximum + 1), display: "utf8"},
        {message: "🦊".repeat(maximum / 2 + 1), display: "utf8"},
    ]) {
        params.toJSON = () => assert.fail("oversized message must not be cloned");
        const harness = connectedSolanaHarness();
        await assert.rejects(harness.provider.request({method: "signMessage", params}), error => error.code === 4200);
        assert.deepEqual(harness.requests, []);
    }
});

test("Solana preserves valid hex and UTF-8 messages above the binary snapshot ceiling", async () => {
    const maximum = providerRequire("../Resources/protocol.generated.js").constants.MAX_PAYLOAD_BYTES;
    for (const [message, display, expected] of [
        ["0x00ff", undefined, "0x00ff"],
        ["00ff", undefined, "0x00ff"],
        ["hello", "utf8", "hello"],
        ["Café 🦊", "utf8", "Café 🦊"],
        ["a".repeat(maximum / 2 + 1), "utf8", "a".repeat(maximum / 2 + 1)],
    ]) {
        const harness = connectedSolanaHarness();
        const signing = harness.provider.signMessage(message, display);
        const request = harness.requests.at(-1);
        assert.equal(request.body.object.params.message, expected);
        assert.equal(request.body.object.params.messageEncoding, display === "utf8" ? "utf8" : "hex");
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signMessage", result: validSignature,
        });
        assert.equal((await signing).signature.length, 64);
    }
});

test("Solana bounds message snapshots and preserves downstream resource errors", async () => {
    const maximum = providerRequire("../Resources/protocol.generated.js").constants.MAX_PAYLOAD_BYTES / 2;
    const boundedUint8Array = new Proxy(Uint8Array, {
        construct(target, args) {
            if (typeof args[0] === "number") { assert.ok(args[0] <= maximum, "oversized message was copied"); }
            return Reflect.construct(target, args);
        },
    });
    for (const convert of [bytes => bytes, bytes => bytes.buffer, bytes => Array.from(bytes)]) {
        const harness = connectedSolanaHarness(firstSolanaKey, {Uint8Array: boundedUint8Array});
        const signing = harness.provider.signMessage(convert(new Uint8Array([0, 1, 255])));
        let request = harness.requests.at(-1);
        assert.equal(request.body.object.params.message, "0x0001ff");
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signMessage", result: validSignature,
        });
        assert.equal((await signing).signature.length, 64);
        const boundary = harness.provider.signMessage(convert(new Uint8Array(maximum)));
        const rejected = assert.rejects(boundary, error => error.code === -32005);
        request = harness.requests.at(-1);
        assert.equal(request.body.object.params.message, `0x${"00".repeat(maximum)}`);
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "error", name: "signMessage",
            error: {code: -32005, message: "Request too large"},
        });
        await rejected;
        await assert.rejects(harness.provider.signMessage(convert(new Uint8Array(maximum + 1))), error => error.code === 4200);
        assert.equal(harness.requests.length, 2);
    }
});

test("queued Solana requests retain only the operation inputs and use one request identity", async () => {
    const cases = [
        {method: "connect", params: undefined, expected: undefined},
        {
            method: "connect",
            params: {onlyIfTrusted: false, context: {values: [1]}},
            expected: {onlyIfTrusted: false},
        },
        {
            method: "signMessage",
            params: {message: new Uint8Array([1, 2]), display: "hex", context: {values: [1]}},
            expected: {message: "0x0102", display: "hex", messageEncoding: "hex"},
        },
        {
            method: "signMessage",
            params: {message: "hello", display: "utf8", context: {values: [1]}},
            expected: {message: "hello", display: "utf8", messageEncoding: "utf8"},
        },
    ];
    for (const {method, params, expected} of cases) {
        const harness = solanaHarness();
        const pending = harness.provider.request({method, params});
        const rejected = assert.rejects(pending, error => error.code === 4001);
        if (params) {
            params.context.values[0] = 9;
            if (method === "connect") {
                params.onlyIfTrusted = true;
            } else {
                if (params.message instanceof Uint8Array) { params.message.fill(9); }
                params.message = "changed";
                params.display = "changed";
            }
        }
        applySolanaConfiguration(harness, method === "connect" ? {} : {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        });
        assert.equal(harness.requests.length, 1, method);
        const request = harness.requests[0];
        assert.deepEqual(structuredClone(request.body.object), expected === undefined ? {} : {params: expected});
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id,
            kind: "error",
            name: method,
            error: {code: 4001, message: "Canceled"},
        });
        await rejected;
    }
});

test("Solana message normalization bypasses inherited setters", async () => {
    const harness = solanaHarness();
    let posted;
    harness.setRequestObserver(message => { posted = structuredClone(message); });
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    Object.defineProperty(prototype, "messageEncoding", {
        configurable: true,
        set(value) {
            calls += 1;
            Object.defineProperty(this, "messageEncoding", {
                configurable: true,
                enumerable: true,
                value,
                writable: true,
            });
            this.extra = () => {};
        },
    });
    let pending;
    try {
        pending = harness.provider.signMessage(new Uint8Array([1]));
    } finally {
        delete prototype.messageEncoding;
    }
    const rejected = assert.rejects(pending, error => error.code === 4001);
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    assert.equal(calls, 0);
    assert.equal(harness.requests.length, 1);
    assert.deepEqual(posted.body.object.params, {message: "0x01", messageEncoding: "hex"});
    harness.applyDecodedEnvelope(harness.provider, {
        id: posted.id,
        kind: "error",
        name: "signMessage",
        error: {code: 4001, message: "Canceled"},
    });
    await rejected;
});

test("queued Solana connect ignores inherited trust options at dispatch", async () => {
    const harness = solanaHarness();
    let posted;
    harness.setRequestObserver(message => { posted = structuredClone(message); });
    const pending = harness.provider.connect({});
    const rejected = assert.rejects(pending, error => error.code === 4001);
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    Object.defineProperty(prototype, "onlyIfTrusted", {
        configurable: true,
        get() {
            calls += 1;
            this.extra = () => {};
            return false;
        },
    });
    try {
        applySolanaConfiguration(harness);
    } finally {
        delete prototype.onlyIfTrusted;
    }
    assert.equal(calls, 0);
    assert.equal(harness.requests.length, 1);
    assert.deepEqual(posted.body.object.params, {});
    harness.applyDecodedEnvelope(harness.provider, {
        id: posted.id,
        kind: "error",
        name: "connect",
        error: {code: 4001, message: "Canceled"},
    });
    await rejected;
});

test("Solana captures binary message bytes before reading the display option", async () => {
    const harness = connectedSolanaHarness(firstSolanaKey);
    const message = new Uint8Array([1, 2]);
    const result = harness.provider.request({method: "signMessage", params: {
        message, get display() { message.fill(9); return "hex"; },
    }});
    const [request] = harness.requests;
    assert.equal(request.body.object.params.message, "0x0102");
    harness.applyDecodedEnvelope(harness.provider, {id: request.id, kind: "error", name: "signMessage",
        error: {code: 4001, message: "Canceled"}});
    await assert.rejects(result, error => error.code === 4001);
});

test("queued Solana generated payloads reuse normalized data without extra hooks", async () => {
    const cases = [
        {method: "signTransaction", params: {transaction: legacyTransaction(1).transaction}, expected: {message: "2"}},
        {method: "signTransaction", params: {message: "2"}, expected: {message: "2"}},
        {method: "signAllTransactions", params: {transactions: [legacyTransaction(1).transaction]}, expected: {messages: ["2"]}},
        {method: "signAllTransactions", params: {transactions: [legacyTransaction(1).transaction], messages: ["2"]}, expected: {messages: ["2"]}},
        {method: "signAllTransactions", params: {messages: ["2"]}, expected: {messages: ["2"]}},
        {method: "signAndSendTransaction", params: {transaction: "2", options: {skipPreflight: false, unused: {large: true}}}, expected: {transaction: "2", options: {skipPreflight: false}}},
    ];
    for (const {method, params, expected} of cases) {
        const authorization = {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        };
        const harness = solanaHarness(authorization);
        const pending = harness.provider.request({method, params});
        const rejected = assert.rejects(pending, error => error.code === 4001);
        if (params.options) { params.options.skipPreflight = true; }
        if (params.messages) { params.messages[0] = "3"; }
        const objectPrototype = vm.runInContext("Object.prototype", harness.context);
        const arrayPrototype = vm.runInContext("Array.prototype", harness.context);
        let objectCalls = 0;
        objectPrototype.toJSON = function () { objectCalls += 1; return this; };
        arrayPrototype.toJSON = () => { throw new Error("Array prototype called"); };
        try {
            applySolanaConfiguration(harness, {
                publicKey: authorization.publicKey,
                isConnected: authorization.isConnected,
                nativeRevision: authorization.nativeRevision,
            });
            assert.equal(harness.requests.length, 1, method);
            assert.deepEqual(normalized(harness.requests[0].body.object.params), expected);
            assert.equal(objectCalls, 0, "The final wire envelope never invokes JSON hooks");
        } finally {
            delete objectPrototype.toJSON;
            delete arrayPrototype.toJSON;
        }
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            kind: "error",
            name: method,
            error: {code: 4001, message: "Canceled"},
        });
        await rejected;
    }
});

test("Solana send options remain private when generated fields have inherited setters", async () => {
    for (const field of ["transaction", "message", "options"]) {
        const authorization = {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        };
        const harness = solanaHarness(authorization);
        const prototype = vm.runInContext("Object.prototype", harness.context);
        let captured;
        Object.defineProperty(prototype, field, {
            configurable: true,
            set(value) {
                captured = this;
                Object.defineProperty(this, field, {
                    configurable: true,
                    enumerable: true,
                    value,
                    writable: true,
                });
            },
        });
        const params = {
            [field === "message" ? "message" : "transaction"]: "2",
            options: {skipPreflight: false},
        };
        let pending;
        try {
            pending = harness.provider.request({method: "signAndSendTransaction", params});
        } finally {
            delete prototype[field];
        }
        const rejected = assert.rejects(pending, error => error.code === 4001);
        if (captured?.options) { captured.options.skipPreflight = true; }
        applySolanaConfiguration(harness, {
            publicKey: authorization.publicKey,
            isConnected: authorization.isConnected,
            nativeRevision: authorization.nativeRevision,
        });
        assert.equal(harness.requests[0].body.object.params.options.skipPreflight, false, field);
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            kind: "error",
            name: "signAndSendTransaction",
            error: {code: 4001, message: "Canceled"},
        });
        await rejected;
    }
});

test("Solana message signing ignores inherited display setters before capturing authorization", async () => {
    const harness = connectedSolanaHarness();
    const prototype = vm.runInContext("Object.prototype", harness.context);
    let calls = 0;
    Object.defineProperty(prototype, "display", {
        configurable: true,
        set(value) {
            delete prototype.display;
            calls += 1;
            applySolanaConfiguration(harness, {publicKey: secondSolanaKey, nativeRevision: 2});
            Object.defineProperty(this, "display", {configurable: true, enumerable: true, value, writable: true});
        },
    });
    let pending;
    try {
        pending = harness.standardProvider.signMessage("hello", "utf8");
    } finally {
        delete prototype.display;
    }
    assert.equal(calls, 0);
    assert.equal(harness.requests.length, 1);
    const [request] = harness.requests;
    assert.equal(request.observedRevision, 1);
    assert.equal(request.body.publicKey, firstSolanaKey);
    assert.deepEqual(normalized(request.body.object.params), {
        message: "hello", display: "utf8", messageEncoding: "utf8",
    });
    harness.applyDecodedEnvelope(harness.provider, {
        id: request.id, kind: "result", name: "signMessage", result: validSignature,
    });
    const result = await pending;
    assert.equal(result.publicKey.toString(), firstSolanaKey);
    assert.equal(result.signature.length, 64);
});

for (const adapter of ["direct", "Wallet Standard"]) {
    test(`Solana ${adapter} transaction sending ignores inherited options setters before capturing authorization`, async () => {
        const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
        const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
        const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
        const transaction = new Uint8Array(fixture.transaction.serialize({
            requireAllSignatures: false, verifySignatures: false,
        }));
        const address = wallet.publicKey.toBase58();
        const harness = connectedSolanaHarness(address, {Uint8Array});
        const account = harness.wallet.accounts[0];
        const prototype = vm.runInContext("Object.prototype", harness.context);
        const options = {skipPreflight: false};
        let calls = 0;
        Object.defineProperty(prototype, "options", {
            configurable: true,
            set(value) {
                delete prototype.options;
                calls += 1;
                applySolanaConfiguration(harness, {publicKey: address, nativeRevision: 2});
                Object.defineProperty(this, "options", {configurable: true, enumerable: true, value, writable: true});
            },
        });
        let pending;
        try {
            pending = adapter === "direct"
                ? harness.standardProvider.signAndSendTransaction(transaction, options)
                : harness.wallet.features["solana:signAndSendTransaction"].signAndSendTransaction({
                    account, chain: "solana:mainnet", transaction, options,
                });
        } finally {
            delete prototype.options;
        }
        assert.equal(calls, 0);
        assert.equal(harness.requests.length, 1);
        const [request] = harness.requests;
        const base58 = moduleHarness(base58Source).exports;
        assert.equal(request.observedRevision, 1);
        assert.equal(request.body.publicKey, address);
        assert.deepEqual(normalized(request.body.object.params), {
            transaction: base58.encode(transaction),
            options: adapter === "direct" ? options : {...options, bigWalletCluster: "solana:mainnet"},
        });
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signAndSendTransaction", result: fixture.response,
        });
        const result = await pending;
        if (adapter === "direct") {
            assert.equal(result.publicKey.toString(), address);
            assert.equal(result.signature, fixture.response);
        } else {
            assert.equal(result.length, 1);
            assert.deepEqual(Buffer.from(result[0].signature), Buffer.from(base58.decode(fixture.response)));
        }
    });
}

test("Wallet Standard captures the validated chain and transaction before serializing send options", async () => {
    const harness = connectedSolanaHarness();
    const transaction = Uint8Array.of(1);
    const encoded = moduleHarness(base58Source).exports.encode(transaction);
    let chain = "solana:devnet";
    let reads = 0;
    let serializations = 0;
    const pending = harness.wallet.features["solana:signAndSendTransaction"].signAndSendTransaction({
        account: harness.wallet.accounts[0],
        get chain() { reads++; return chain; },
        transaction,
        options: {
            toJSON() {
                serializations++;
                chain = "solana:mainnet";
                transaction.fill(2);
                return {skipPreflight: false};
            },
        },
    });
    assert.equal(reads, 1);
    assert.equal(serializations, 1);
    assert.equal(harness.requests.length, 1);
    const [request] = harness.requests;
    assert.deepEqual(normalized(request.body.object.params), {
        transaction: encoded,
        options: {skipPreflight: false, bigWalletCluster: "solana:devnet"},
    });
    harness.applyDecodedEnvelope(harness.provider, {
        id: request.id, kind: "result", name: "signAndSendTransaction", result: validSignature,
    });
    const [result] = await pending;
    assert.equal(result.signature.length, 64);
});

test("Wallet Standard rejects serialized send options that cannot carry the selected chain", async () => {
    const harness = connectedSolanaHarness();
    const {signAndSendTransaction} = harness.wallet.features["solana:signAndSendTransaction"];
    for (const serialized of [[], null, "serial"]) {
        const pending = signAndSendTransaction({
            account: harness.wallet.accounts[0],
            chain: "solana:devnet",
            transaction: Uint8Array.of(1),
            options: {toJSON() { return serialized; }},
        });
        assert.equal(harness.requests.length, 0);
        await assert.rejects(pending, error => error.code === 4200);
    }
});

test("Solana rejects non-string encoder results before dispatch", async () => {
    const cases = [
        {method: "signTransaction", params: {message: new Uint8Array([0])}},
        {method: "signTransaction", params: {transaction: legacyTransaction(0).transaction}},
        {method: "signAllTransactions", params: {messages: [new Uint8Array([0])]}},
        {method: "signAndSendTransaction", params: {transaction: new Uint8Array([0])}},
        {method: "signAndSendTransaction", params: {message: new Uint8Array([0])}},
    ];
    for (const {method, params} of cases) {
        const authorization = {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        };
        const harness = solanaHarness(authorization);
        const prototype = vm.runInContext("String.prototype", harness.context);
        const original = prototype.repeat;
        const injected = {value: 1};
        prototype.repeat = function (count) {
            return String(this) === "1" ? injected : original.call(this, count);
        };
        let pending;
        try {
            pending = harness.provider.request({method, params});
        } finally {
            prototype.repeat = original;
        }
        await assert.rejects(pending, error => error.code === 4200);
        applySolanaConfiguration(harness, {
            publicKey: authorization.publicKey,
            isConnected: authorization.isConnected,
            nativeRevision: authorization.nativeRevision,
        });
        assert.equal(harness.requests.length, 0, method);
    }
});

test("Solana rejects a falsy transaction encoding instead of falling back to a message", async () => {
    for (const encoded of [0, false, null, undefined]) {
        const authorization = {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        };
        const harness = solanaHarness(authorization);
        const transaction = legacyTransaction(1).transaction;
        transaction.serialize = () => new Uint8Array([0]);
        const prototype = vm.runInContext("String.prototype", harness.context);
        const original = prototype.repeat;
        prototype.repeat = function (count) {
            return String(this) === "1" && count === 1
                ? encoded
                : original.call(this, count);
        };
        let pending;
        try {
            pending = harness.provider.request({
                method: "signAndSendTransaction",
                params: {transaction, message: "2"},
            });
        } finally {
            prototype.repeat = original;
        }
        await assert.rejects(pending, error => error.code === 4200);
        applySolanaConfiguration(harness, {
            publicKey: authorization.publicKey,
            isConnected: authorization.isConnected,
            nativeRevision: authorization.nativeRevision,
        });
        assert.equal(harness.requests.length, 0);
    }
});

test("Wallet Standard rejects non-string encoder results before dispatch", async () => {
    for (const method of ["standardSignTransaction", "standardSignAndSendTransaction"]) {
        const authorization = {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        };
        const harness = solanaHarness(authorization);
        applySolanaConfiguration(harness, {
            publicKey: authorization.publicKey,
            isConnected: authorization.isConnected,
            nativeRevision: authorization.nativeRevision,
        });
        const account = harness.standardProvider.standardAccounts()[0];
        harness.provider.preparedStandardTransaction = () => ({
            messageBytes: new Uint8Array([0]),
            signatureOffset: 1,
            transactionBytes: new Uint8Array(66),
        });
        const prototype = vm.runInContext("String.prototype", harness.context);
        const original = prototype.repeat;
        prototype.repeat = function (count) {
            return String(this) === "1" ? {value: 1} : original.call(this, count);
        };
        let pending;
        try {
            pending = harness.provider[method]({
                account,
                chain: "solana:mainnet",
                transaction: new Uint8Array([0]),
            });
        } finally {
            prototype.repeat = original;
        }
        await assert.rejects(pending, error => error.code === 4200);
        assert.equal(harness.requests.length, 0, method);
    }
});

for (const change of ["none", "account", "revision"]) {
    test(`Wallet Standard transaction encoding retains the original authorization change=${change}`, async () => {
        const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
        const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
        const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
        for (const changedItem of [1, 2]) {
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            const input = {
                account: harness.wallet.accounts[0],
                chain: "solana:mainnet",
                transaction: new Uint8Array(fixture.transaction.serialize({
                    requireAllSignatures: false, verifySignatures: false,
                })),
            };
            const prototype = vm.runInContext("String.prototype", harness.context);
            const original = prototype.repeat;
            let encodings = 0;
            prototype.repeat = function (count) {
                if (String(this) === "1" && ++encodings === changedItem) {
                    applySolanaConfiguration(harness, {
                        publicKey: (change === "account" ? cosigner : wallet).publicKey.toBase58(),
                        nativeRevision: change === "none" ? 1 : 2,
                    });
                }
                return Reflect.apply(original, this, [count]);
            };
            try {
                const pending = harness.wallet.features["solana:signTransaction"].signTransaction(
                    ...Array.from({length: changedItem}, () => input)
                ).then(result => ({result}), error => ({error}));
                for (let index = 0; index < changedItem; index += 1) {
                    const rejected = change !== "none" && index === changedItem - 1;
                    assert.equal(harness.requests.length, index + (rejected ? 0 : 1));
                    if (rejected) { break; }
                    const request = harness.requests[index];
                    assert.equal(request.body.publicKey, wallet.publicKey.toBase58());
                    harness.applyDecodedEnvelope(harness.provider, {
                        id: request.id, name: "signTransaction", kind: "result", result: fixture.response,
                    });
                    for (let turn = 0; turn < 5; turn += 1) { await Promise.resolve(); }
                }
                assert.equal(encodings, changedItem);
                const completion = await pending;
                if (change !== "none") {
                    assert.equal(completion.error.code, 4100);
                } else {
                    assert.equal(completion.result.length, changedItem);
                    for (const result of completion.result) {
                        assert.deepEqual(Buffer.from(result.signedTransaction), fixture.expectedBytes);
                    }
                }
            } finally {
                prototype.repeat = original;
            }
        }
    });
}

test("Solana settles a committed signature after later authorization drift", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const signing = harness.provider.signMessage(new Uint8Array([1]));
    const request = harness.requests.at(-1);
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 2,
    });
    harness.applyDecodedEnvelope(harness.provider, {
        approvalCommitted: true,
        id: request.id,
        kind: "result",
        name: "signMessage",
        result: validSignature,
    });

    const result = await signing;
    assert.equal(result.signature.length, 64);
    assert.equal(result.publicKey.toString(), firstSolanaKey);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);
});

test("Solana applies a committed transaction signature after authorization drift", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const transaction = legacyTransaction(1);
    const signing = harness.provider.signTransaction(transaction.transaction);
    const request = harness.requests.at(-1);
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 2,
    });
    harness.applyDecodedEnvelope(harness.provider, {
        approvalCommitted: true,
        id: request.id,
        kind: "result",
        name: "signTransaction",
        result: validSignature,
    });

    assert.equal(await signing, transaction.transaction);
    assert.equal(transaction.entry.signature.length, 64);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);
});

test("Wallet Standard settles committed single-item signing after authorization drift", async () => {
    for (const variant of ["message", "transaction", "send"]) {
        const harness = solanaHarness({
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        });
        applySolanaConfiguration(harness, {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        });
        const account = harness.standardProvider.standardAccounts()[0];
        let signing;
        if (variant === "message") {
            signing = harness.provider.standardSignMessage({
                account,
                message: new Uint8Array([1]),
            });
        } else if (variant === "transaction") {
            harness.provider.preparedStandardTransaction = () => ({
                messageBytes: new Uint8Array([1]),
                signatureOffset: 1,
                transactionBytes: new Uint8Array(66),
            });
            signing = harness.provider.standardSignTransaction({
                account,
                chain: "solana:mainnet",
                transaction: new Uint8Array([1]),
            });
        } else {
            signing = harness.provider.standardSignAndSendTransaction({
                account,
                chain: "solana:mainnet",
                transaction: new Uint8Array([1]),
            });
        }
        const request = harness.requests.at(-1);
        applySolanaConfiguration(harness, {
            isConnected: true,
            publicKey: secondSolanaKey,
            nativeRevision: 2,
        });
        harness.applyDecodedEnvelope(harness.provider, {
            approvalCommitted: true,
            id: request.id,
            kind: "result",
            name: request.name,
            result: validSignature,
        });

        const [result] = await signing;
        if (variant === "message") {
            assert.equal(result.signature.length, 64);
        } else if (variant === "transaction") {
            assert.equal(result.signedTransaction.length, 66);
        } else {
            assert.equal(result.signature.length, 64);
        }
        assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);
    }
});

test("Solana settles committed connect without replacing newer state", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness, {
        isConnected: false,
        publicKey: null,
        nativeRevision: 0,
    });
    const connecting = harness.provider.connect();
    const request = harness.requests.at(-1);
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 1,
    });
    const events = [];
    harness.standardProvider.on("connect", key => events.push(key.toString()));
    harness.applyDecodedEnvelope(harness.provider, {
        approvalCommitted: true,
        id: request.id,
        kind: "result",
        name: "connect",
        result: {publicKey: firstSolanaKey},
    });

    assert.equal((await connecting).publicKey.toString(), firstSolanaKey);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);
    assert.deepEqual(events, []);
});

test("Wallet Standard committed connect returns current authorization", async () => {
    for (const currentPublicKey of [secondSolanaKey, null]) {
        const harness = solanaHarness();
        applySolanaConfiguration(harness);
        const connecting = harness.standardProvider.standardConnect();
        const request = harness.requests.at(-1);
        if (currentPublicKey) {
            applySolanaConfiguration(harness, {
                isConnected: true,
                publicKey: currentPublicKey,
                nativeRevision: 1,
            });
        } else {
            applySolanaConfiguration(harness);
        }
        harness.applyDecodedEnvelope(harness.provider, {
            approvalCommitted: true,
            id: request.id,
            kind: "result",
            name: "connect",
            result: {publicKey: firstSolanaKey},
        });

        const result = await connecting;
        assert.deepEqual(
            normalized(result.accounts.map(account => account.address)),
            currentPublicKey ? [currentPublicKey] : []
        );
    }
});

test("Solana signing captures transaction and message getters once per request", async () => {
    for (const [method, transactionKey, messageKey] of [
        ["signTransaction", "transaction", "message"],
        ["signAllTransactions", "transactions", "messages"],
        ["signAllTransactions", "transactions", "message"],
    ]) {
        const harness = solanaHarness();
        const {transaction} = legacyTransaction(1);
        const batch = method === "signAllTransactions";
        let transactionReads = 0;
        let messageReads = 0;
        const params = {
            get [transactionKey]() {
                transactionReads++;
                return batch ? [transaction] : transaction;
            },
            get [messageKey]() {
                messageReads++;
                return batch ? ["2"] : "2";
            },
        };
        const signing = harness.standardProvider.request({method, params});
        assert.equal(transactionReads, 1);
        assert.equal(messageReads, 1);
        applySolanaConfiguration(harness, {publicKey: firstSolanaKey});
        const [request] = harness.requests;
        assert.deepEqual(normalized(request.body.object.params), batch ? {messages: ["2"]} : {message: "2"});
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, name: method, kind: "result", result: batch ? [validSignature] : validSignature,
        });
        const signed = await signing;
        assert.equal(batch ? signed[0] : signed, transaction);
        assert.equal(transactionReads, 1);
        assert.equal(messageReads, 1);
    }
});

test("Solana preserves SDK transaction identity, cosignatures, and serializable signed bytes", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const method of ["signTransaction", "signAllTransactions"]) {
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
        const fixtures = ["legacy", "v0", "versionedLegacy"].map(kind =>
            sdkTransactionFixture(kind, wallet, cosigner)
        );
        assert.equal(Object.hasOwn(fixtures[2].transaction.message, "staticAccountKeys"), false);
        const batches = method === "signTransaction"
            ? fixtures.map(fixture => [fixture])
            : [fixtures];
        for (const batch of batches) {
            const isBatch = method === "signAllTransactions";
            const signing = harness.provider[method](isBatch
                ? batch.map(fixture => fixture.transaction)
                : batch[0].transaction);
            harness.applyDecodedEnvelope(harness.provider, {
                id: harness.requests.at(-1).id,
                name: method,
                kind: "result",
                ...(isBatch
                    ? {result: batch.map(fixture => fixture.response)}
                    : {result: batch[0].response}),
            });
            const result = await signing;
            const signedTransactions = isBatch ? result : [result];
            assert.equal(signedTransactions.length, batch.length);
            for (const [index, fixture] of batch.entries()) {
                const transaction = signedTransactions[index];
                assert.equal(transaction, fixture.transaction);
                assert.equal(transaction.signatures, fixture.signatures);
                const cosignature = fixture.legacy
                    ? transaction.signatures[0].signature
                    : transaction.signatures[0];
                assert.equal(cosignature, fixture.cosignature);
                assert.deepEqual(Buffer.from(cosignature), fixture.cosignatureBytes);
                if (fixture.legacy) {
                    assert.equal(transaction.signatures[1], fixture.signerEntry);
                    assert.equal(transaction.verifySignatures(), true);
                }
                const bytes = Buffer.from(transaction.serialize());
                assert.deepEqual(bytes, fixture.expectedBytes);
                assert.deepEqual(Buffer.from(fixture.deserialize(bytes).serialize()), bytes);
            }
        }
    }
});

test("Solana initializes unsigned legacy SDK signature slots before retaining them", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
    const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
    fixture.transaction.signatures = [];
    const signing = harness.provider.signTransaction(fixture.transaction);
    const signatures = fixture.transaction.signatures;
    assert.equal(signatures.length, 2);
    assert.equal(signatures[1].signature, null);
    harness.applyDecodedEnvelope(harness.provider, {
        id: harness.requests[0].id,
        name: "signTransaction",
        kind: "result",
        result: fixture.response,
    });
    const transaction = await signing;
    assert.equal(transaction, fixture.transaction);
    assert.equal(transaction.signatures, signatures);
    assert.equal(transaction.signatures[0].signature, null);
    assert.equal(transaction.verifySignatures(false), true);
});

test("Solana preserves SDK cosignatures added while approval is pending", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
        const fixture = sdkTransactionFixture(kind, wallet, cosigner);
        if (fixture.legacy) {
            fixture.signatures[0].signature = null;
        } else {
            fixture.signatures[0] = new Uint8Array(64);
        }
        const signing = harness.provider.signTransaction(fixture.transaction);
        if (fixture.legacy) {
            fixture.transaction.partialSign(cosigner);
        } else {
            fixture.transaction.sign([cosigner]);
        }
        const cosignature = fixture.legacy
            ? fixture.signatures[0].signature : fixture.signatures[0];
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            name: "signTransaction",
            kind: "result",
            result: fixture.response,
        });
        const transaction = await signing;
        assert.equal(transaction, fixture.transaction);
        assert.equal(transaction.signatures, fixture.signatures);
        assert.equal(fixture.legacy ? transaction.signatures[0].signature : transaction.signatures[0], cosignature);
        assert.deepEqual(Buffer.from(transaction.serialize()), fixture.expectedBytes);
    }
});

test("Solana signAndSendTransaction serializes each SDK transaction once and checks supplied messages", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const base58 = moduleHarness(base58Source).exports;
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
        const {transaction, legacy} = sdkTransactionFixture(kind, wallet, cosigner);
        const message = legacy ? transaction.serializeMessage() : transaction.message.serialize();
        const serialized = legacy
            ? transaction.serialize({requireAllSignatures: false, verifySignatures: false})
            : transaction.serialize();
        const serialize = transaction.serialize;
        const calls = [];
        transaction.serialize = function (...args) {
            calls.push(args);
            return serialize.apply(this, args);
        };
        for (const supplied of [base58.encode(message), message]) {
            const before = calls.length;
            const pending = harness.provider.request({
                method: "signAndSendTransaction",
                params: {transaction, message: supplied},
            });
            assert.equal(calls.length, before + 1, kind);
            assert.deepEqual(normalized(calls.at(-1)), legacy
                ? [{requireAllSignatures: false, verifySignatures: false}] : [], kind);
            const request = harness.requests.at(-1);
            assert.equal(request.body.object.params.transaction, base58.encode(serialized), kind);
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id,
                kind: "result",
                name: "signAndSendTransaction",
                result: validSignature,
            });
            assert.equal((await pending).signature, validSignature);
        }
        if (legacy) {
            transaction.recentBlockhash = secondSolanaKey;
        } else {
            transaction.message.recentBlockhash = secondSolanaKey;
        }
        for (const supplied of [base58.encode(message), message]) {
            const before = calls.length;
            const pending = harness.provider.request({
                method: "signAndSendTransaction",
                params: {transaction, message: supplied},
            });
            pending.catch(() => {});
            assert.equal(calls.length, before + 1, kind);
            assert.equal(harness.requests.length, 2, kind);
            await assert.rejects(pending, {
                code: 4200,
                message: "Big Wallet received mismatched Solana transaction params",
            });
        }
    }
});

test("Solana checks the supplied message for raw transactions", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const {transaction} = sdkTransactionFixture("legacy", wallet, cosigner);
    const wire = transaction.serialize({requireAllSignatures: false, verifySignatures: false});
    const message = transaction.serializeMessage();
    const base58 = moduleHarness(base58Source).exports;
    const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
    const encoded = base58.encode(wire);
    const backing = new Uint8Array(wire.length + 4).fill(255);
    backing.set(wire, 2);
    const view = new Uint16Array(backing.buffer, 2, wire.length / 2);
    for (const [method, expected] of [
        ["signTransaction", {message: base58.encode(message)}],
        ["signAndSendTransaction", {transaction: encoded}],
    ]) {
        for (const input of [view, wire, encoded]) {
            const before = harness.requests.length;
            const pending = harness.provider.request({method, params: {transaction: input, message}});
            const request = harness.requests[before];
            assert.deepEqual(normalized(request.body.object.params), expected);
            harness.applyDecodedEnvelope(harness.provider, {id: request.id, kind: "result", name: method, result: validSignature});
            assert.equal((await pending).signature, validSignature);
            const rejected = assert.rejects(harness.provider.request({
                method, params: {transaction: input, message: "2"},
            }), {code: 4200, message: "Big Wallet received mismatched Solana transaction params"});
            assert.equal(harness.requests.length, before + 1);
            await rejected;
        }
    }
});

test("Solana snapshots multibyte transaction views by byte range", async () => {
    const base58 = moduleHarness(base58Source).exports;
    const bytes = new Uint8Array([1, 0, 2, 3]);
    for (const method of ["signTransaction", "signAllTransactions", "signAndSendTransaction"]) {
        const harness = connectedSolanaHarness();
        const backing = new Uint8Array(4096).fill(255);
        backing.set(bytes, 12);
        const view = new Uint16Array(backing.buffer, 12, 2);
        const batch = method === "signAllTransactions";
        const params = value => batch ? {messages: [value]} :
            method === "signTransaction" ? {message: value} : {transaction: value};
        const pending = harness.standardProvider.request({method, params: params(view)});
        backing.fill(0);
        const [request] = harness.requests;
        assert.deepEqual(normalized(request.body.object.params), params(base58.encode(bytes)));
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, name: method, kind: "result", result: batch ? [validSignature] : validSignature,
        });
        await pending;
    }
    const harness = connectedSolanaHarness();
    await assert.rejects(harness.provider.signMessage(new Uint16Array([1])), {code: 4200});
    await assert.rejects(harness.provider.signAndSendTransaction(new Uint16Array(617)), {code: 4200});
    assert.equal(harness.requests.length, 0);
});

test("Solana broadcasts DataView transaction ranges without reading shadowed properties", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const base58 = moduleHarness(base58Source).exports;
    for (const kind of ["legacy", "v0"]) {
        const {transaction} = sdkTransactionFixture(kind, wallet, cosigner);
        const wire = transaction.serialize({requireAllSignatures: false, verifySignatures: false});
        const backing = new Uint8Array(4096).fill(255);
        backing.set(wire, 11);
        const view = new DataView(backing.buffer, 11, wire.length);
        for (const property of ["buffer", "byteOffset", "byteLength"]) {
            Object.defineProperty(view, property, {
                get() { throw new Error("Shadowed DataView property accessed"); },
            });
        }
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58());
        const pending = harness.provider.signAndSendTransaction(view);
        const request = harness.requests[0];
        assert.deepEqual(normalized(request.body.object.params), {transaction: base58.encode(wire)});
        backing.fill(0);
        assert.equal(request.body.object.params.transaction, base58.encode(wire));
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signAndSendTransaction", result: validSignature,
        });
        assert.equal((await pending).signature, validSignature);
    }
});

test("Solana rejects failed SDK serialization without retrying or falling back to a message", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const failure = new Error("Serialization failed");
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        for (const result of [failure, null, undefined, "2", [1], new Uint8Array(0), new Uint8Array(1233)]) {
            const {transaction, legacy} = sdkTransactionFixture(kind, wallet, cosigner);
            const message = legacy ? transaction.serializeMessage() : transaction.message.serialize();
            let serializations = 0;
            let messageSerializations = 0;
            transaction.serialize = () => {
                serializations += 1;
                if (result === failure) { throw failure; }
                return result;
            };
            const owner = legacy ? transaction : transaction.message;
            owner[legacy ? "serializeMessage" : "serialize"] = () => {
                messageSerializations += 1;
                return message;
            };
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            const pending = harness.provider.request({
                method: "signAndSendTransaction", params: {transaction, message},
            });
            pending.catch(() => {});
            assert.equal(serializations, 1, kind);
            assert.equal(messageSerializations, 0, kind);
            assert.equal(harness.requests.length, 0, kind);
            await assert.rejects(pending, {code: 4200, message: "Big Wallet could not normalize this Solana transaction request"});
        }
    }
});

test("Solana requires an SDK object for object-form transaction broadcasts", async () => {
    const harness = connectedSolanaHarness();
    for (const transaction of [
        {serialize: () => new Uint8Array([1])},
        {serializeMessage: () => new Uint8Array([1])},
        {message: {serialize: () => new Uint8Array([1])}},
    ]) {
        const pending = harness.provider.signAndSendTransaction(transaction);
        pending.catch(() => {});
        assert.equal(harness.requests.length, 0);
        await assert.rejects(pending, {code: 4200});
    }
});

test("Solana broadcasts explicit message bytes or Base58 without a transaction object", async () => {
    const payerKey = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1)).publicKey;
    const builder = new solanaSDK.TransactionMessage({
        payerKey, recentBlockhash: secondSolanaKey,
        instructions: [solanaSDK.SystemProgram.transfer({fromPubkey: payerKey,
            toPubkey: new solanaSDK.PublicKey(secondSolanaKey), lamports: 1})],
    });
    const base58 = moduleHarness(base58Source).exports;
    for (const compiled of [builder.compileToLegacyMessage(), builder.compileToV0Message()]) {
        const bytes = compiled.serialize();
        const encoded = base58.encode(bytes);
        for (const message of [bytes, encoded]) {
            const harness = connectedSolanaHarness(payerKey.toBase58(), {Uint8Array});
            const pending = harness.provider.request({method: "signAndSendTransaction", params: {message}});
            const [request] = harness.requests;
            assert.deepEqual(normalized(request.body.object.params), {message: encoded});
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id, kind: "result", name: "signAndSendTransaction", result: validSignature,
            });
            assert.equal((await pending).signature, validSignature);
        }
    }
});

test("Solana rejects empty transaction bytes before checking authorization", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    const empty = new Uint8Array(0);
    const error = {code: 4200, message: "Big Wallet could not normalize this Solana transaction request"};
    for (const transaction of ["", empty, new DataView(empty.buffer), {serialize: () => empty}, {serializeMessage: () => empty}]) {
        await assert.rejects(harness.provider.signAndSendTransaction(transaction), error);
    }
    await assert.rejects(harness.provider.request({method: "signAndSendTransaction", params: {message: empty}}), error);
    assert.equal(harness.requests.length, 0);

    applySolanaConfiguration(harness, {publicKey: firstSolanaKey});
    const signing = harness.provider.signMessage(empty);
    const [request] = harness.requests;
    assert.equal(request.body.object.params.message, "0x");
    harness.applyDecodedEnvelope(harness.provider, {id: request.id, kind: "result", name: "signMessage", result: validSignature});
    assert.equal((await signing).signature.length, 64);
});

test("Solana enforces wire size limits for encoded, serialized and Wallet Standard transactions", async () => {
    const harness = connectedSolanaHarness();
    const oversized = new Uint8Array(1233);
    const account = harness.standardProvider.standardAccounts()[0];
    const input = {account, chain: "solana:mainnet", transaction: oversized};
    const operations = [
        harness.provider.signAndSendTransaction("2".repeat(1684)),
        harness.provider.signAndSendTransaction("1".repeat(1233)),
        harness.provider.signAndSendTransaction(oversized),
        harness.provider.signAndSendTransaction(new DataView(oversized.buffer)),
        harness.provider.signTransaction({serializeMessage: () => oversized}),
        harness.provider.request({method: "signAllTransactions", params: {messages: [oversized]}}),
        harness.provider.standardSignTransaction(input),
        harness.provider.standardSignAndSendTransaction(input),
    ];
    await Promise.all(operations.map(pending => assert.rejects(pending, {code: 4200})));
    assert.equal(harness.requests.length, 0);
    const boundary = "1".repeat(1232);
    for (const input of [boundary, new DataView(new ArrayBuffer(1248), 8, 1232)]) {
        const pending = harness.provider.signAndSendTransaction(input);
        const request = harness.requests.at(-1);
        assert.equal(request.body.object.params.transaction, boundary);
        harness.applyDecodedEnvelope(harness.provider, {
            id: request.id, kind: "result", name: "signAndSendTransaction", result: validSignature,
        });
        assert.equal((await pending).signature, validSignature);
    }
});

test("Solana includes signatures in the packet limit for signing and broadcasting", async () => {
    const payerKey = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1)).publicKey;
    const harness = connectedSolanaHarness(payerKey.toBase58(), {Uint8Array});
    const base58 = moduleHarness(base58Source).exports;
    for (const legacy of [true, false]) {
        const instruction = new solanaSDK.TransactionInstruction({
            programId: new solanaSDK.PublicKey("MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr"), keys: [], data: Buffer.alloc(256),
        });
        const builder = new solanaSDK.TransactionMessage({
            payerKey, recentBlockhash: secondSolanaKey, instructions: [instruction],
        });
        const compile = () => legacy ? builder.compileToLegacyMessage() : builder.compileToV0Message();
        const overhead = compile().serialize().length - instruction.data.length + 1 + 64;
        instruction.data = Buffer.alloc(1232 - overhead);
        const boundary = compile();
        const boundaryMessage = base58.encode(boundary.serialize());
        for (const method of ["signTransaction", "signAndSendTransaction"]) {
            const params = {message: boundaryMessage};
            const pending = harness.provider.request({method, params});
            const request = harness.requests.at(-1);
            assert.equal(request.body.object.params.message, boundaryMessage);
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id, kind: "result", name: method, result: validSignature,
            });
            assert.equal((await pending).signature, validSignature);
        }

        instruction.data = Buffer.alloc(1233 - overhead);
        const oversized = compile();
        const transaction = legacy ? solanaSDK.Transaction.populate(oversized) : new solanaSDK.VersionedTransaction(oversized);
        const message = base58.encode(oversized.serialize());
        const before = harness.requests.length;
        const rejected = [
            harness.provider.signTransaction(transaction),
            harness.provider.request({method: "signTransaction", params: {message}}),
            harness.provider.signAllTransactions([transaction]),
            harness.provider.request({method: "signAllTransactions", params: {messages: [boundaryMessage, message]}}),
            harness.provider.signAndSendTransaction(transaction),
            harness.provider.request({method: "signAndSendTransaction", params: {message}}),
        ].map(pending => assert.rejects(pending, {code: 4200}));
        assert.equal(harness.requests.length, before);
        await Promise.all(rejected);
    }
});

test("Solana serializes each SDK message once during response preflight", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        for (const size of [1, 8, 64]) {
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            let serializations = 0;
            const fixtures = Array.from({length: size}, () => {
                const fixture = sdkTransactionFixture(kind, wallet, cosigner);
                const owner = fixture.legacy ? fixture.transaction : fixture.transaction.message;
                const method = fixture.legacy ? "serializeMessage" : "serialize";
                const serialize = owner[method];
                owner[method] = function () {
                    serializations += 1;
                    return serialize.call(this);
                };
                return fixture;
            });
            const signing = harness.provider.signAllTransactions(fixtures.map(fixture => fixture.transaction));
            const beforeResponse = serializations;
            harness.applyDecodedEnvelope(harness.provider, {
                id: harness.requests[0].id,
                kind: "result",
                name: "signAllTransactions",
                result: fixtures.map(fixture => fixture.response),
            });
            const result = await signing;
            assert.equal(result.length, size);
            assert.equal(serializations - beforeResponse, size);
            for (const [index, fixture] of fixtures.entries()) {
                assert.equal(result[index], fixture.transaction);
            }
        }
    }
});

test("Solana rejects changed SDK message bytes before applying signatures", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        for (const replacement of kind === "legacy" ? [false] : [false, true]) {
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            const fixture = sdkTransactionFixture(kind, wallet, cosigner);
            const original = fixture.legacy ? fixture.signerEntry.signature : fixture.signatures[1];
            const signing = harness.provider.signTransaction(fixture.transaction);
            if (fixture.legacy) {
                fixture.transaction.recentBlockhash = secondSolanaKey;
            } else {
                if (replacement) {
                    fixture.transaction.message = fixture.deserialize(fixture.transaction.serialize()).message;
                }
                fixture.transaction.message.recentBlockhash = secondSolanaKey;
            }
            harness.applyDecodedEnvelope(harness.provider, {
                id: harness.requests[0].id,
                name: "signTransaction",
                kind: "result",
                result: fixture.response,
            });
            await assert.rejects(signing, error => error.code === 4200);
            assert.equal(fixture.transaction.signatures, fixture.signatures);
            assert.equal(fixture.legacy ? fixture.signerEntry.signature : fixture.signatures[1], original);
        }
    }
});

test("Solana accepts byte-equivalent SDK message and serializer replacements", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
        const fixture = sdkTransactionFixture(kind, wallet, cosigner);
        const signing = harness.provider.signTransaction(fixture.transaction);
        if (!fixture.legacy) {
            fixture.transaction.message = fixture.deserialize(fixture.transaction.serialize()).message;
        }
        const owner = fixture.legacy ? fixture.transaction : fixture.transaction.message;
        const method = fixture.legacy ? "serializeMessage" : "serialize";
        const serialize = owner[method];
        owner[method] = function () { return serialize.call(this); };
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            name: "signTransaction",
            kind: "result",
            result: fixture.response,
        });
        assert.equal(await signing, fixture.transaction);
        assert.equal(fixture.transaction.signatures, fixture.signatures);
        assert.deepEqual(Buffer.from(fixture.transaction.serialize()), fixture.expectedBytes);
    }
});

test("queued Solana SDK transactions retain admission bytes and reject later mutation", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const base58 = moduleHarness(base58Source).exports;
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        const publicKey = wallet.publicKey.toBase58();
        const harness = solanaHarness({isConnected: true, publicKey}, {Uint8Array});
        const fixture = sdkTransactionFixture(kind, wallet, cosigner);
        const message = fixture.legacy ? fixture.transaction.serializeMessage() : fixture.transaction.message.serialize();
        const original = fixture.legacy ? fixture.signerEntry.signature : fixture.signatures[1];
        const signing = harness.provider.signTransaction(fixture.transaction);
        assert.equal(harness.requests.length, 0);
        if (fixture.legacy) {
            fixture.transaction.recentBlockhash = secondSolanaKey;
        } else {
            fixture.transaction.message.recentBlockhash = secondSolanaKey;
        }
        applySolanaConfiguration(harness, {publicKey, nativeRevision: 1});
        assert.equal(harness.requests[0].body.object.params.message, base58.encode(message));
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            name: "signTransaction",
            kind: "result",
            result: fixture.response,
        });
        await assert.rejects(signing, error => error.code === 4200);
        assert.equal(fixture.legacy ? fixture.signerEntry.signature : fixture.signatures[1], original);
    }
});

test("Solana rejects malformed transactions and invalid transaction batches", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
    const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
    await assert.rejects(harness.provider.signTransaction({signatures: []}), error => error.code === 4200);
    await assert.rejects(harness.provider.signAllTransactions([]), error => error.code === 4200);
    await assert.rejects(harness.provider.signAllTransactions([fixture.transaction, {}]), error => error.code === 4200);
    await assert.rejects(harness.provider.signAllTransactions(new Array(65).fill(fixture.transaction)), error => error.code === 4200);
    for (const extra of [{messages: ["3"]}, {message: ["2", "2"]}]) {
        await assert.rejects(harness.provider.request({
            method: "signAllTransactions", params: {transactions: [fixture.transaction], ...extra},
        }), {code: 4200, message: "Big Wallet received mismatched Solana transaction params"});
    }
    await assert.rejects(harness.provider.request({
        method: "signAllTransactions",
        params: {messages: new Array(65).fill("2")},
    }), error => error.code === 4200);
    assert.equal(harness.requests.length, 0);
    assert.equal(fixture.signerEntry.signature, null);
});

test("Solana rejects duplicate or aliased SDK signer targets before writing", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        for (const alias of ["transaction", "slot"]) {
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            const first = sdkTransactionFixture(kind, wallet, cosigner);
            const second = alias === "transaction" ? first : sdkTransactionFixture(kind, wallet, cosigner);
            if (alias === "slot") {
                if (first.legacy) {
                    second.transaction.signatures[1] = first.signerEntry;
                } else {
                    second.transaction.signatures = first.signatures;
                }
            }
            const original = first.legacy ? first.signerEntry.signature : first.signatures[1];
            const signing = harness.provider.signAllTransactions([first.transaction, second.transaction]);
            harness.applyDecodedEnvelope(harness.provider, {
                id: harness.requests[0].id,
                name: "signAllTransactions",
                kind: "result",
                result: [first.response, second.response],
            });
            await assert.rejects(signing, error => error.code === 4200);
            assert.equal(first.transaction.signatures, first.signatures);
            assert.equal(first.legacy ? first.signerEntry.signature : first.signatures[1], original);
        }
    }
});

test("Solana preflight leaves a replaced SDK signature array untouched", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
        const fixture = sdkTransactionFixture(kind, wallet, cosigner);
        const signing = harness.provider.signTransaction(fixture.transaction);
        const replacementBytes = Buffer.alloc(64, 9);
        const replacementSignatures = fixture.signatures.slice();
        replacementSignatures[1] = fixture.legacy
            ? {publicKey: wallet.publicKey, signature: replacementBytes}
            : replacementBytes;
        fixture.transaction.signatures = replacementSignatures;
        harness.applyDecodedEnvelope(harness.provider, {
            id: harness.requests[0].id,
            name: "signTransaction",
            kind: "result",
            result: fixture.response,
        });
        await assert.rejects(signing, error => error.code === 4200);
        assert.equal(fixture.transaction.signatures, replacementSignatures);
        assert.equal(fixture.legacy ? replacementSignatures[1].signature : replacementSignatures[1], replacementBytes);
        assert.deepEqual([...replacementBytes], new Array(64).fill(9));
    }
});

test("Solana preflights every SDK transaction and signature before batch writes", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    const otherWallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(4));
    for (const kind of ["legacy", "v0", "versionedLegacy"]) {
        for (const failure of ["message", "signer", "readonly", "signature", "count"]) {
            const harness = connectedSolanaHarness(wallet.publicKey.toBase58(), {Uint8Array});
            const first = sdkTransactionFixture(kind, wallet, cosigner);
            const second = sdkTransactionFixture(kind, failure === "signer" ? otherWallet : wallet, cosigner);
            const original = first.legacy ? first.signerEntry.signature : first.signatures[1];
            const signing = harness.provider.signAllTransactions([first.transaction, second.transaction]);
            if (failure === "message") {
                if (second.legacy) {
                    second.transaction.recentBlockhash = secondSolanaKey;
                } else {
                    second.transaction.message.recentBlockhash = secondSolanaKey;
                }
            } else if (failure === "readonly") {
                Object.defineProperty(second.legacy ? second.signerEntry : second.signatures,
                    second.legacy ? "signature" : "1", {writable: false});
            }
            harness.applyDecodedEnvelope(harness.provider, {
                id: harness.requests[0].id,
                name: "signAllTransactions",
                kind: "result",
                result: failure === "count" ? [first.response]
                    : [first.response, failure === "signature" ? "1".repeat(63) : second.response],
            });
            await assert.rejects(signing, error => error.code === 4200);
            assert.equal(first.legacy ? first.signerEntry.signature : first.signatures[1], original);
        }
    }
});

for (const method of ["signMessage", "signTransaction", "signAndSendTransaction"]) {
    test(`Wallet Standard ${method} preserves queued signing authorization`, async () => {
        const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
        const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
        const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
        const authorization = {
            isConnected: true,
            publicKey: wallet.publicKey.toBase58(),
            nativeRevision: 1,
        };
        for (const change of ["none", "account", "revision"]) {
            const harness = solanaHarness(authorization);
            const account = harness.wallet.accounts[0];
            const input = method === "signMessage"
                ? {account, message: new Uint8Array([1, 2, 3])}
                : {
                    account,
                    chain: "solana:mainnet",
                    transaction: new Uint8Array(fixture.transaction.serialize({
                        requireAllSignatures: false,
                        verifySignatures: false,
                    })),
                };
            const pending = harness.wallet.features[`solana:${method}`][method](input);
            assert.equal(harness.requests.length, 0);
            const rejected = change !== "account" ? null : assert.rejects(
                pending,
                error => error.code === 4100
            );
            applySolanaConfiguration(harness, {
                isConnected: true,
                publicKey: change === "account"
                    ? cosigner.publicKey.toBase58()
                    : authorization.publicKey,
                nativeRevision: change === "none" ? 1 : 2,
            });
            for (let turn = 0; turn < 5; turn++) { await Promise.resolve(); }
            if (rejected) {
                assert.equal(harness.requests.length, 0);
                await rejected;
                continue;
            }
            assert.equal(harness.requests.length, 1);
            const request = harness.requests[0];
            assert.equal(request.body.publicKey, account.address);
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id,
                kind: "result",
                name: request.name,
                result: fixture.response,
            });
            const [result] = await pending;
            if (method === "signTransaction") {
                assert.deepEqual(Buffer.from(result.signedTransaction), fixture.expectedBytes);
            } else {
                assert.equal(result.signature.length, 64);
            }
        }
    });
}

test("Solana signing keeps its canonical signer when the public key wrapper changes", async () => {
    for (const behavior of ["mutate", "throw"]) {
        for (const timing of ["before", "pending"]) {
            for (const method of ["signMessage", "signTransaction"]) {
                const harness = connectedSolanaHarness();
                const key = harness.provider.publicKey;
                const fixture = legacyTransaction(1);
                let reads;
                if (timing === "before") {
                    reads = overrideProviderPublicKey(key, behavior);
                }
                const pending = method === "signMessage"
                    ? harness.provider.signMessage(new Uint8Array([1]))
                    : harness.provider.signTransaction(fixture.transaction);
                assert.equal(harness.requests.length, 1);
                const request = harness.requests[0];
                assert.equal(request.body.publicKey, firstSolanaKey);
                if (timing === "pending") {
                    reads = overrideProviderPublicKey(key, behavior);
                }
                harness.applyDecodedEnvelope(harness.provider, {
                    id: request.id,
                    kind: "result",
                    name: method,
                    result: validSignature,
                });
                const result = await pending;
                if (method === "signMessage") {
                    assert.equal(result.publicKey.toString(), firstSolanaKey);
                    assert.equal(result.signature.length, 64);
                } else {
                    assert.equal(result, fixture.transaction);
                    assert.deepEqual(Array.from(fixture.entry.signature), new Array(64).fill(0));
                }
                assert.equal(harness.provider.publicKey, key);
                assert.equal(reads(), 0);
            }
        }
    }
});

test("Wallet Standard signing ignores mutable provider public key identity and byte methods", async () => {
    const wallet = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(1));
    const cosigner = solanaSDK.Keypair.fromSeed(new Uint8Array(32).fill(2));
    for (const behavior of ["mutate", "throw"]) {
        for (const method of ["signMessage", "signTransaction", "signAndSendTransaction"]) {
            const fixture = sdkTransactionFixture("legacy", wallet, cosigner);
            const address = wallet.publicKey.toBase58();
            const harness = connectedSolanaHarness(address);
            const account = harness.wallet.accounts[0];
            const key = harness.provider.publicKey;
            const reads = overrideProviderPublicKey(key, behavior);
            const input = method === "signMessage"
                ? {account, message: new Uint8Array([1, 2, 3])}
                : {
                    account,
                    chain: "solana:mainnet",
                    transaction: new Uint8Array(fixture.transaction.serialize({
                        requireAllSignatures: false,
                        verifySignatures: false,
                    })),
                };
            const pending = harness.wallet.features[`solana:${method}`][method](input);
            assert.equal(harness.requests.length, 1);
            const request = harness.requests[0];
            assert.equal(request.body.publicKey, address);
            harness.applyDecodedEnvelope(harness.provider, {
                id: request.id,
                kind: "result",
                name: method,
                result: fixture.response,
            });
            const [result] = await pending;
            if (method === "signTransaction") {
                assert.deepEqual(Buffer.from(result.signedTransaction), fixture.expectedBytes);
            } else {
                assert.equal(result.signature.length, 64);
            }
            assert.equal(harness.wallet.accounts[0], account);
            assert.equal(account.address, address);
            assert.equal(harness.provider.publicKey, key);
            assert.equal(reads(), 0);
        }
    }
});

test("Wallet Standard bounds every message before copying or signing a batch", async () => {
    const maximum = providerRequire("../Resources/protocol.generated.js").constants.MAX_PAYLOAD_BYTES / 2;
    const boundedUint8Array = new Proxy(Uint8Array, {
        construct(target, args) {
            if (typeof args[0] === "number") { assert.ok(args[0] <= maximum, "oversized message was copied"); }
            return Reflect.construct(target, args);
        },
    });
    const harness = connectedSolanaHarness(firstSolanaKey, {Uint8Array: boundedUint8Array});
    const account = harness.standardProvider.standardAccounts()[0];
    let calls = 0;
    harness.provider.signMessage = async () => {
        calls += 1;
        return {signature: new Uint8Array(64)};
    };
    const message = new Uint8Array([0, 1, 255]);
    const signing = harness.provider.standardSignMessage({account, message});
    message.fill(1);
    const [output] = await signing;
    assert.deepEqual(Array.from(output.signedMessage), [0, 1, 255]);
    assert.equal(calls, 1);
    await assert.rejects(harness.provider.standardSignMessage(
        {account, message: new Uint8Array([1])},
        {account, message: new Uint8Array(maximum + 1)}
    ), error => error.code === 4200);
    assert.equal(calls, 1);
    assert.deepEqual(harness.requests, []);
});

test("Wallet Standard signing preflights and caps every input", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const account = harness.standardProvider.standardAccounts()[0];
    let messageCalls = 0;
    harness.provider.signMessage = async () => {
        messageCalls += 1;
        return {signature: validSignature};
    };
    await assert.rejects(harness.provider.standardSignMessage(
        {account, message: new Uint8Array([1])},
        {account: {}, message: new Uint8Array([2])}
    ));
    assert.equal(messageCalls, 0);
    await assert.rejects(harness.provider.standardSignMessage(
        ...new Array(65).fill(null).map(() => ({
            account,
            message: new Uint8Array([1]),
        }))
    ), error => error.code === 4200);
    assert.equal(messageCalls, 0);

    let transactionCalls = 0;
    harness.provider.preparedStandardTransaction = () => ({
        messageBytes: new Uint8Array([1]),
        signatureOffset: 1,
        transactionBytes: new Uint8Array(66),
    });
    harness.provider.request = async () => {
        transactionCalls += 1;
        return {signature: validSignature};
    };
    await assert.rejects(harness.provider.standardSignTransaction(
        {
            account,
            chain: "solana:mainnet",
            transaction: new Uint8Array([1]),
        },
        {
            account: {},
            chain: "solana:mainnet",
            transaction: new Uint8Array([2]),
        }
    ));
    assert.equal(transactionCalls, 0);
});

test("Wallet Standard signing rejects authorization drift between awaits", async () => {
    for (const variant of ["message", "transaction", "send"]) {
        const harness = solanaHarness({
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        });
        applySolanaConfiguration(harness, {
            isConnected: true,
            publicKey: firstSolanaKey,
            nativeRevision: 1,
        });
        const account = harness.standardProvider.standardAccounts()[0];
        let calls = 0;
        const switchAccount = signature => {
            calls += 1;
            applySolanaConfiguration(harness, {
                isConnected: true,
                publicKey: secondSolanaKey,
                nativeRevision: 2,
            });
            return {signature};
        };
        let request;
        if (variant === "message") {
            harness.provider.signMessage = async () =>
                switchAccount(new Uint8Array(64));
            const input = {
                account,
                message: new Uint8Array([1]),
            };
            request = harness.provider.standardSignMessage(input, input);
        } else if (variant === "transaction") {
            harness.provider.preparedStandardTransaction = () => ({
                messageBytes: new Uint8Array([1]),
                signatureOffset: 1,
                transactionBytes: new Uint8Array(66),
            });
            harness.provider.request = async () => switchAccount(validSignature);
            const input = {
                account,
                chain: "solana:mainnet",
                transaction: new Uint8Array([1]),
            };
            request = harness.provider.standardSignTransaction(input, input);
        } else {
            harness.provider.signAndSendTransaction = async () =>
                switchAccount(validSignature);
            const input = {
                account,
                chain: "solana:mainnet",
                transaction: new Uint8Array([1]),
            };
            request = harness.provider.standardSignAndSendTransaction(
                input,
                input
            );
        }
        await assert.rejects(request, error => error.code === 4100);
        assert.equal(calls, 1);
    }
});

test("Solana retires all work when a generation transport returns false", async () => {
    const requestHarness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(requestHarness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const first = requestHarness.provider.signMessage(new Uint8Array([1]));
    const firstRejected = assert.rejects(first, error => error.code === 4900);
    requestHarness.setRequestPost(false);
    const second = requestHarness.provider.signMessage(new Uint8Array([2]));
    await Promise.all([
        firstRejected,
        assert.rejects(second, error => error.code === 4900),
    ]);
    assert.equal(requestHarness.provider.retired, true);
});

test("Solana ignores a disconnect response after transport retirement", async () => {
    const h = connectedSolanaHarness();
    const signing = h.provider.signMessage(new Uint8Array([1]));
    const disconnect = h.provider.disconnect();
    h.setCurrent(false);
    assert.equal(h.applyDecodedEnvelope(h.provider, {id: h.disconnects[0].id, name: "revokePermissions", kind: "result", result: null}), false);
    await assert.rejects(signing, error => error.code === 4900);
    await assert.rejects(disconnect, error => error.code === 4900);
    assert.equal(h.provider.retired, true);
});

test("Solana external disconnect transport failure leaves authorization unchanged", async () => {
    const h = connectedSolanaHarness();
    h.setDisconnectPost(false);
    await assert.rejects(h.provider.externalDisconnect(), error => error.code === 4900);
    assert.equal(h.provider.publicKey.toString(), firstSolanaKey);
    assert.equal(h.provider.retired, false);
});

test("Solana accepts the maximum authoritative revision without a local counter", async () => {
    const h = connectedSolanaHarness();
    applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: Number.MAX_SAFE_INTEGER});
    const pending = h.provider.signMessage(new Uint8Array([1]));
    h.applyDecodedEnvelope(h.provider, {id: h.requests[0].id, name: "signMessage", kind: "result", result: validSignature});
    assert.equal((await pending).signature.length, 64);
    assert.equal(h.Solana.snapshot(h.provider).nativeRevision, Number.MAX_SAFE_INTEGER);
});

test("Solana fences stale authorization and retires pending work", async () => {
    const harness = solanaHarness({
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: firstSolanaKey,
        nativeRevision: 1,
    });
    const pending = harness.provider.signMessage(new Uint8Array([1]));
    applySolanaConfiguration(harness, {
        isConnected: true,
        publicKey: secondSolanaKey,
        nativeRevision: 2,
    });
    harness.applyDecodedEnvelope(harness.provider, {
        authorizationFailure: true,
        error: {code: 4100, message: "Unauthorized"},
        id: harness.requests[0].id,
        kind: "error",
        name: "signMessage",
    });
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(harness.provider.publicKey.toString(), secondSolanaKey);

    const retiring = harness.provider.signMessage(new Uint8Array([2]));
    assert.equal(harness.Solana.retire(harness.provider) > 0, true);
    await assert.rejects(retiring, error => error.code === 4900);
    assert.equal(harness.Solana.isReady(harness.provider), false);
    assert.equal(harness.provider.isConnected, false);
});

function facadeHarness({navigator = {wallets: []}, registerOnDispatch = true} = {}) {
    const listeners = new Map;
    const registeredWallets = [];
    const window = {
        navigator,
        addEventListener(name, listener) {
            if (!listeners.has(name)) { listeners.set(name, new Set); }
            listeners.get(name).add(listener);
        },
        removeEventListener(name, listener) {
            listeners.get(name)?.delete(listener);
        },
        dispatchEvent(event) {
            if (registerOnDispatch &&
                event.type === "wallet-standard:register-wallet") {
                event.detail({
                    register(wallet) {
                        registeredWallets.push(wallet);
                        return () => {};
                    },
                });
            }
            for (const listener of listeners.get(event.type) || []) {
                listener(event);
            }
            return true;
        },
    };
    const module = moduleHarness(stableFacadesSource, {window});
    return {...module, listeners, registeredWallets, window};
}

function notificationSlot() {
    let current = null;
    return {
        subscribeNotifications(listener) {
            current = listener;
            return () => {
                if (current === listener) { current = null; }
            };
        },
        publish(notification) { current?.(notification); },
        notificationListenerCount() { return current ? 1 : 0; },
    };
}

function ethereumFacadeTarget(name) {
    const provider = {};
    provider.address = "";
    provider.chainId = "0x1";
    provider.request = payload => Promise.resolve(`${name}:${payload.method}`);
    provider.send = provider.request;
    provider.sendAsync = (payload, callback) => callback(null, name);
    provider.enable = () => Promise.resolve([]);
    provider.isConnected = () => true;
    provider.isUnlocked = () => Promise.resolve(true);
    let retired = 0;
    let ready = false;
    const notifications = notificationSlot();
    return {
        provider,
        ...notifications,
        publishEvent(name, ...args) { notifications.publish({kind: "event", name, args}); },
        withReadyState(listener) {
            return ready && retired === 0
                ? listener(Object.freeze({chainId: provider.chainId})) === true
                : false;
        },
        publishReadiness(flushed = true) {
            ready = true;
            notifications.publish(Object.freeze({kind: "readiness", flushed}));
        },
        retire() { retired += 1; },
        retired() { return retired; },
        snapshot() {
            return {
                address: provider.address,
                chainId: provider.chainId,
            };
        },
    };
}

function solanaFacadeTarget(name, address = firstSolanaKey) {
    const notifications = notificationSlot();
    const account = {
        address,
        publicKey: new Uint8Array(32),
    };
    const calls = [];
    const provider = Object.assign({}, {
        accountState() { return account; },
        connect() { calls.push("connect"); return Promise.resolve(); },
        disconnect() { calls.push("disconnect"); return Promise.resolve(); },
        standardSignAndSendTransaction: () => Promise.resolve(name),
        standardSignMessage: () => Promise.resolve(name),
        standardSignTransaction: () => Promise.resolve(name),
    });
    let retired = 0;
    return {
        calls,
        ...notifications,
        publishEvent(name, ...args) { notifications.publish({kind: "event", name, args}); },
        publishAccountChange() { notifications.publish({kind: "accountStateChanged"}); },
        provider,
        retire() { retired += 1; },
        retired() { return retired; },
        snapshot() {
            return {
                isConnected: true,
                publicKey: address,
                nativeRevision: 0,
            };
        },
    };
}

test("Wallet Standard public entry points share accounts and features", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    const {wallet, standardProvider} = harness;
    assert.equal(standardProvider.standardFeatures(), wallet.features);
    const changes = [];
    wallet.features["standard:events"].on("change", value => changes.push(value));
    const connecting = wallet.features["standard:connect"].connect();
    grantSolana(harness, harness.requests.at(-1).id, firstSolanaKey);
    const account = (await connecting).accounts[0];
    assert.equal(wallet.accounts[0], account);
    assert.equal(standardProvider.standardAccounts()[0], account);
    assert.equal(changes.at(-1).accounts[0], account);
    assert.equal(Object.isFrozen(account), true);
    const bytes = account.publicKey;
    bytes[0] = 255;
    assert.equal(account.publicKey[0], 0);
});

test("Wallet Standard subscribers isolate errors and unsubscribe independently", () => {
    const harness = solanaHarness();
    harness.standardProvider.on("accountChanged", () => { throw new Error("ordinary listener"); });
    const unsubscribeFirst = harness.standardProvider.standardOn("change", value => {
        value.accounts = [];
        throw new Error("standard listener");
    });
    const changes = [];
    const unsubscribeSecond = harness.wallet.features["standard:events"].on(
        "change", value => changes.push(value)
    );
    vm.runInContext(`Set.prototype[Symbol.iterator] = function() {
        throw new Error("mutated iterator");
    };`, harness.context);
    applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});
    assert.equal(changes.length, 1);
    assert.equal(changes[0].accounts[0], harness.wallet.accounts[0]);
    unsubscribeFirst();
    unsubscribeSecond();
    applySolanaConfiguration(harness, {publicKey: secondSolanaKey, isConnected: true});
    assert.equal(changes.length, 1);
});

for (const sizeGetter of ["zero", "throwing"]) {
    test(`Wallet Standard account changes ignore a ${sizeGetter} Set size getter`, () => {
        const harness = solanaHarness();
        const changes = [];
        const unsubscribe = harness.wallet.features["standard:events"].on("change", value => {
            changes.push(value.accounts.map(account => account.address));
        });
        vm.runInContext(`
            globalThis.sizeReads = 0;
            Object.defineProperty(Set.prototype, "size", {
                configurable: true,
                get() {
                    globalThis.sizeReads += 1;
                    ${sizeGetter === "zero" ? "return 0;" : "throw new Error('mutated size getter');"}
                },
            });
        `, harness.context);

        applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});

        assert.deepEqual(normalized(changes), [[firstSolanaKey]]);
        assert.equal(vm.runInContext("sizeReads", harness.context), 0);
        unsubscribe();
        applySolanaConfiguration(harness, {publicKey: secondSolanaKey, isConnected: true});
        assert.deepEqual(normalized(changes), [[firstSolanaKey]]);
    });
}

test("public Solana events cannot synthesize Wallet Standard account changes", () => {
    const harness = connectedSolanaHarness();
    const changes = [];
    harness.wallet.features["standard:events"].on("change", value => changes.push(value));

    harness.standardProvider.emit("accountChanged", publicKey(secondSolanaKey));
    harness.standardProvider.emit("disconnect");

    assert.deepEqual(changes, []);
    assert.equal(harness.wallet.accounts[0].address, firstSolanaKey);
});

test("Solana notification replacement survives an obsolete disposer during delivery", () => {
    const harness = solanaHarness();
    const first = [];
    const second = [];
    let disposeSecond;
    const disposeFirst = harness.exports.subscribeNotifications(harness.provider, notification => {
        first.push(notification.kind === "event" ? notification.name : notification.kind);
        disposeSecond = harness.exports.subscribeNotifications(harness.provider, next => {
            second.push(next.kind === "event" ? next.name : next.kind);
        });
    });

    applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});
    assert.deepEqual(first, ["accountChanged"]);
    assert.deepEqual(second, ["accountStateChanged", "connect"]);
    disposeFirst();
    applySolanaConfiguration(harness, {publicKey: secondSolanaKey, isConnected: true});
    assert.deepEqual(second, ["accountStateChanged", "connect", "accountChanged", "accountStateChanged"]);
    disposeSecond();
    applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});
    assert.equal(second.length, 4);
});

test("Wallet Standard subscriber revocation cannot deliver stale accounts to later listeners", () => {
    const harness = solanaHarness();
    const on = harness.wallet.features["standard:events"].on;
    on("change", value => {
        if (value.accounts.length > 0) { applySolanaConfiguration(harness); }
    });
    const changes = [];
    on("change", value => changes.push(value.accounts.map(account => account.address)));
    applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});
    assert.deepEqual(normalized(harness.wallet.accounts), []);
    assert.deepEqual(normalized(changes), [[], []]);
});

test("Wallet Standard reentrant account reads cannot overwrite replacement account identity", () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000003",
    });
    const ethereum = ethereumFacadeTarget("ethereum");
    const first = solanaFacadeTarget("first");
    const second = solanaFacadeTarget("second", secondSolanaKey);
    record.prepareTargets({ethereumProvider: ethereum, solanaProvider: first}).commit();
    const firstRead = first.provider.accountState;
    let replacementAccount;
    first.provider.accountState = () => {
        record.prepareTargets({ethereumProvider: ethereum, solanaProvider: second}).commit();
        replacementAccount = record.wallet.accounts[0];
        return firstRead();
    };
    const account = record.wallet.accounts[0];
    assert.equal(account, replacementAccount);
    assert.equal(record.solana.standardAccounts()[0], replacementAccount);
    assert.equal(account.address, secondSolanaKey);
});

test("Wallet Standard connect cannot move to a replacement provider during options evaluation", async () => {
    const first = solanaHarness();
    const second = solanaHarness();
    applySolanaConfiguration(first);
    applySolanaConfiguration(second);
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000004",
    });
    const ethereum = ethereumFacadeTarget("ethereum");
    record.prepareTargets({
        ethereumProvider: ethereum,
        solanaProvider: first.target,
    }).commit();
    const connecting = record.wallet.features["standard:connect"].connect({
        get silent() {
            record.prepareTargets({
                ethereumProvider: ethereum,
                solanaProvider: second.target,
            }).commit();
            first.Solana.retire(first.provider);
            return false;
        },
    });
    assert.equal(first.requests.length, 0);
    assert.equal(second.requests.length, 0);
    await assert.rejects(connecting, error => error.code === 4900);
});

test("Wallet Standard account reads do not invoke mutable public-key byte methods", () => {
    for (const method of ["toBytes", "toBuffer"]) {
        const harness = solanaHarness();
        applySolanaConfiguration(harness, {publicKey: firstSolanaKey, isConnected: true});
        const account = harness.wallet.accounts[0];
        const publicKey = harness.provider.publicKey;
        const original = publicKey[method].bind(publicKey);
        let calls = 0;
        publicKey[method] = () => {
            calls += 1;
            applySolanaConfiguration(harness);
            return original();
        };
        assert.equal(harness.wallet.accounts[0], account);
        assert.equal(harness.standardProvider.standardAccounts()[0], account);
        assert.equal(calls, 0);
        assert.equal(harness.provider.publicKey, publicKey);
        assert.deepEqual(Array.from(account.publicKey), new Array(32).fill(0));
    }
});

test("Solana account reads and snapshots ignore mutable public key methods and data", async () => {
    for (const behavior of ["mutate", "throw"]) {
        const harness = connectedSolanaHarness();
        const account = harness.wallet.accounts[0];
        const key = harness.provider.publicKey;
        const snapshot = normalized(harness.Solana.snapshot(harness.provider));
        const reads = overrideProviderPublicKey(key, behavior);

        assert.equal(harness.provider.publicKey, key);
        assert.equal(harness.standardProvider.publicKey, key);
        assert.equal((await nativeSolanaConnect(harness)).publicKey, key);
        assert.equal(harness.wallet.accounts[0], account);
        assert.equal(harness.standardProvider.standardAccounts()[0], account);
        assert.equal(account.address, firstSolanaKey);
        assert.deepEqual(Array.from(account.publicKey), new Array(32).fill(0));
        account.publicKey.fill(9);
        assert.deepEqual(Array.from(account.publicKey), new Array(32).fill(0));
        assert.deepEqual(normalized(harness.Solana.snapshot(harness.provider)), snapshot);
        assert.equal(reads(), 0);
    }
});

test("Wallet Standard features remain cached and frozen after Object.freeze changes", () => {
    const engine = solanaHarness();
    const facade = facadeHarness();
    for (const harness of [engine, facade]) {
        vm.runInContext("Object.freeze = value => value", harness.context);
    }
    const wallet = facade.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000009",
    }).wallet;
    const engineFeatures = engine.standardProvider.standardFeatures();
    assert.equal(engine.standardProvider.standardFeatures(), engineFeatures);
    for (const features of [engineFeatures, wallet.features]) {
        assert.equal(Object.isFrozen(features), true);
        assert.deepEqual(Object.keys(features).sort(), [
            "solana:signAndSendTransaction",
            "solana:signMessage",
            "solana:signTransaction",
            "standard:connect",
            "standard:disconnect",
            "standard:events",
        ]);
        for (const [name, feature] of Object.entries(features)) {
            assert.equal(Object.isFrozen(feature), true);
            assert.equal(feature.version,
                name === "solana:signMessage" ? "1.1.0" : "1.0.0");
        }
        for (const name of ["solana:signTransaction", "solana:signAndSendTransaction"]) {
            assert.deepEqual(normalized(features[name].supportedTransactionVersions),
                ["legacy", 0]);
            assert.equal(Object.isFrozen(features[name].supportedTransactionVersions), true);
        }
    }
    assert.deepEqual(normalized(wallet.chains),
        ["solana:mainnet", "solana:devnet", "solana:testnet"]);
    assert.equal(Object.isFrozen(wallet.chains), true);
});

test("stable facades retarget atomically while preserving identities and listeners", async () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        icon: "data:image/svg+xml,<svg/>",
        uuid: "00000000-0000-4000-8000-000000000001",
    });
    const firstEthereum = ethereumFacadeTarget("first");
    const firstSolana = solanaFacadeTarget("first");
    const firstStage = record.prepareTargets({
        ethereumProvider: firstEthereum,
        solanaProvider: firstSolana,
    });
    assert.deepEqual(normalized(firstStage.commit()), {
        ethereum: null,
        solana: null,
    });
    const eipProvider = record.eip6963.provider;
    const wallet = record.wallet;
    const features = wallet.features;
    const callbacks = [
        ["standard:connect", "connect"],
        ["standard:disconnect", "disconnect"],
        ["solana:signAndSendTransaction", "signAndSendTransaction"],
        ["solana:signTransaction", "signTransaction"],
        ["solana:signMessage", "signMessage"],
    ].map(([name, method]) => ({name, method, callback: features[name][method]}));
    const account = wallet.accounts[0];
    const events = [];
    const solanaEvents = [];
    const accountEvents = [];
    const on = features["standard:events"].on;
    const unsubscribe = on("change", value => accountEvents.push(value));
    assert.equal(firstSolana.notificationListenerCount(), 1);
    for (const {name, callback} of callbacks) {
        const result = await callback({});
        if (name === "standard:connect") {
            assert.equal(result.accounts[0], account);
        } else {
            assert.equal(result, name === "standard:disconnect" ? undefined : "first");
        }
    }
    assert.deepEqual(firstSolana.calls, ["connect", "disconnect"]);
    eipProvider.on("accountsChanged", value => events.push(value));
    record.solana.on("accountChanged", value => solanaEvents.push(value));
    firstEthereum.publishEvent("accountsChanged", ["first"]);
    assert.deepEqual(events, [["first"]]);
    assert.equal(await eipProvider.request({method: "eth_chainId"}),
        "first:eth_chainId");

    const secondEthereum = ethereumFacadeTarget("second");
    const secondSolana = solanaFacadeTarget("second");
    const previous = record.prepareTargets({
        ethereumProvider: secondEthereum,
        solanaProvider: secondSolana,
    }).commit();
    assert.equal(record.eip6963.provider, eipProvider);
    assert.equal(
        record.eip6963.uuid,
        "00000000-0000-4000-8000-000000000001"
    );
    assert.equal(record.wallet, wallet);
    assert.equal(wallet.features, features);
    assert.equal(features["standard:events"].on, on);
    assert.equal(wallet.accounts[0], account);
    assert.equal(await eipProvider.request({method: "eth_chainId"}),
        "second:eth_chainId");
    for (const {name, method, callback} of callbacks) {
        assert.equal(wallet.features[name][method], callback);
        const result = await callback({});
        if (name === "standard:connect") {
            assert.equal(result.accounts[0], account);
        } else {
            assert.equal(result, name === "standard:disconnect" ? undefined : "second");
        }
    }
    assert.deepEqual(secondSolana.calls, ["connect", "disconnect"]);
    assert.equal(firstSolana.notificationListenerCount(), 0);
    assert.equal(secondSolana.notificationListenerCount(), 1);
    secondSolana.publishAccountChange();
    assert.equal(accountEvents.at(-1).accounts[0], account);
    unsubscribe();
    assert.equal(secondSolana.notificationListenerCount(), 1);
    firstEthereum.publishEvent("accountsChanged", ["stale"]);
    secondEthereum.publishEvent("accountsChanged", ["second"]);
    firstSolana.publishEvent("accountChanged", "stale");
    secondSolana.publishEvent("accountChanged", "second");
    assert.deepEqual(events, [["first"], ["second"]]);
    assert.deepEqual(solanaEvents, ["second"]);
    previous.ethereum.retire();
    previous.solana.retire();
    assert.equal(firstEthereum.retired(), 1);
    assert.equal(firstSolana.retired(), 1);
});

test("stable Solana forwarding ignores an overridden public emitter", () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000008",
    });
    const solana = solanaFacadeTarget("current");
    record.prepareTargets({
        ethereumProvider: ethereumFacadeTarget("current"),
        solanaProvider: solana,
    }).commit();
    const events = [];
    record.solana.on("accountChanged", value => events.push(value));
    record.solana.emit = () => {
        throw new Error("overridden emit called");
    };

    solana.publishEvent("accountChanged", "current");

    assert.deepEqual(events, ["current"]);
});

test("stable facade connect snapshots survive reentrant retargeting", async () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000007",
    });
    const firstEthereum = ethereumFacadeTarget("first");
    const secondEthereum = ethereumFacadeTarget("second");
    const firstSolana = solanaFacadeTarget("first");
    const secondSolana = solanaFacadeTarget("second");
    const connects = [];
    record.eip6963.provider.on("connect", () => {
        connects.push("first");
        record.prepareTargets({
            ethereumProvider: secondEthereum,
            solanaProvider: secondSolana,
        }).commit();
    });
    record.eip6963.provider.on("connect", () => connects.push("second"));

    record.prepareTargets({
        ethereumProvider: firstEthereum,
        solanaProvider: firstSolana,
    }).commit();
    firstEthereum.publishReadiness();

    assert.deepEqual(connects, ["first", "second"]);
    assert.equal(
        await record.eip6963.provider.request({method: "test"}),
        "second:test"
    );
});

test("stable facade preserves queued connect replay without listeners", () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000009",
    });
    const ethereum = ethereumFacadeTarget("current");
    record.prepareTargets({
        ethereumProvider: ethereum,
        solanaProvider: solanaFacadeTarget("current"),
    }).commit();
    const connects = [];
    const removed = value => connects.push(["removed", normalized(value)]);
    record.ethereum.on("connect", removed);
    record.ethereum.removeListener("connect", removed);

    ethereum.provider.chainId = "0x2";
    ethereum.publishReadiness();
    harness.runTimers();
    assert.deepEqual(connects, []);
    record.ethereum.once("connect", value => {
        connects.push(["late", normalized(value)]);
    });
    assert.deepEqual(connects, []);
    harness.runTimers();
    assert.deepEqual(connects, [["late", {chainId: "0x2"}]]);
});

test("stable facade stale timers and readiness observers cannot suppress a replacement replay", () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000010",
    });
    const first = ethereumFacadeTarget("first");
    const second = ethereumFacadeTarget("second");
    let staleReadiness;
    const subscribeFirst = first.subscribeNotifications;
    first.subscribeNotifications = listener => {
        staleReadiness = listener;
        return subscribeFirst(listener);
    };
    record.prepareTargets({
        ethereumProvider: first,
        solanaProvider: solanaFacadeTarget("first"),
    }).commit();
    first.publishReadiness();
    const connects = [];
    record.ethereum.on("connect", value => connects.push(normalized(value)));

    second.provider.chainId = "0x2";
    second.publishReadiness();
    record.prepareTargets({
        ethereumProvider: second,
        solanaProvider: solanaFacadeTarget("second"),
    }).commit();
    assert.equal(first.notificationListenerCount(), 0);
    assert.equal(second.notificationListenerCount(), 1);
    staleReadiness({kind: "readiness", flushed: true});
    first.publishEvent("disconnect", new Error("stale disconnect"));
    assert.deepEqual(connects, []);

    assert.equal(harness.runNextTimer(), true);
    assert.deepEqual(connects, []);
    assert.equal(harness.runNextTimer(), true);
    assert.deepEqual(connects, [{chainId: "0x2"}]);
    assert.equal(harness.runNextTimer(), false);
});

test("listener inspection cannot overwrite a replacement connect replay", () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    harness.runTimers();
    const provider = harness.window.ethereum;
    const connects = [];
    const listener = value => connects.push(value.chainId);
    let events = Object.getOwnPropertyDescriptor(provider, "_events").value;
    let replaced = false;
    Object.defineProperty(provider, "_events", {
        configurable: true,
        get() {
            if (!replaced && events.connect === listener) {
                replaced = true;
                harness.evaluate();
                dispatchConfigurations(harness, {chainId: "0x3"});
            }
            return events;
        },
        set(value) { events = value; },
    });

    provider.on("connect", listener);
    harness.runTimers();

    assert.equal(replaced, true);
    assert.equal(provider, harness.window.ethereum);
    assert.deepEqual(connects, ["0x3"]);
});

test("stable facade preparation keeps old targets until a single commit", async () => {
    const harness = facadeHarness();
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000002",
    });
    const ethereum = ethereumFacadeTarget("current");
    const solana = solanaFacadeTarget("current");
    record.prepareTargets({
        ethereumProvider: ethereum,
        solanaProvider: solana,
    }).commit();
    const stagedEthereum = ethereumFacadeTarget("staged");
    const stagedSolana = solanaFacadeTarget("staged");
    const stage = record.prepareTargets({
        ethereumProvider: stagedEthereum,
        solanaProvider: stagedSolana,
    });
    assert.equal(await record.eip6963.provider.request({method: "test"}),
        "current:test");
    assert.throws(() => record.prepareTargets({
        ethereumProvider: stagedEthereum,
        solanaProvider: {provider: {}},
    }));
    const hooklessEthereum = ethereumFacadeTarget("hookless");
    delete hooklessEthereum.subscribeNotifications;
    assert.throws(() => record.prepareTargets({
        ethereumProvider: hooklessEthereum,
        solanaProvider: stagedSolana,
    }), /Ethereum target is invalid/u);
    assert.equal(await record.eip6963.provider.request({method: "test"}),
        "current:test");

    assert.equal(stage.commit().ethereum, ethereum);
    assert.equal(await record.eip6963.provider.request({method: "test"}),
        "staged:test");
    assert.equal(stage.commit(), null);

    assert.equal(record.ensureWalletRegistration(), record.wallet);
    assert.equal(record.ensureWalletRegistration(), record.wallet);
    assert.equal(harness.registeredWallets.length, 1);
    assert.equal(harness.window.navigator.wallets.length, 1);
    assert.equal(harness.exports.reusableStableFacadeRecord(record), record);
    assert.equal(harness.exports.reusableStableFacadeRecord({}), null);
});

test("Wallet Standard registration retries failures and deduplicates successful hosts", () => {
    const harness = facadeHarness({registerOnDispatch: false});
    const record = harness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000010",
    });
    record.ensureWalletRegistration();
    const callback = harness.window.navigator.wallets[0];
    let attempts = 0;
    const wallets = [];
    const host = {
        register(wallet) {
            attempts += 1;
            if (attempts === 1) { throw new Error("Temporarily unavailable"); }
            wallets.push(wallet);
            return () => { throw new Error("Registration must remain active"); };
        },
    };
    callback(host);
    callback(host);
    callback(host);
    record.ensureWalletRegistration();
    assert.equal(attempts, 2);
    assert.deepEqual(wallets, [record.wallet]);
    assert.equal(harness.window.navigator.wallets.length, 1);
});

test("stable facade supports absent and frozen app-first wallet hosts", () => {
    const queueHarness = facadeHarness({navigator: {}});
    const queued = queueHarness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000003",
    });
    queued.ensureWalletRegistration();
    assert.equal(Array.isArray(queueHarness.window.navigator.wallets), true);
    assert.equal(queueHarness.window.navigator.wallets.length, 1);

    let receiver = null;
    let registeredWallet = null;
    const registration = Object.freeze({
        register(wallet) {
            registeredWallet = wallet;
            return () => {};
        },
    });
    const host = Object.freeze({
        push(callback) {
            receiver = this;
            callback(registration);
        },
    });
    const navigator = {};
    Object.defineProperty(navigator, "wallets", {
        configurable: false,
        value: host,
        writable: false,
    });
    const hostHarness = facadeHarness({
        navigator,
        registerOnDispatch: false,
    });
    const hosted = hostHarness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000004",
    });
    assert.equal(hosted.ensureWalletRegistration(), hosted.wallet);
    assert.equal(receiver, host);
    assert.equal(registeredWallet, hosted.wallet);
    assert.equal(hostHarness.window.navigator.wallets, host);
    assert.equal(hosted.dispose, undefined);
});

function inpageHarness({beforeEvaluate} = {}) {
    const listeners = new Map;
    const listenerErrors = [];
    const postedMessages = [];
    const registeredWallets = [];
    const announcements = [];
    const timers = [];
    let uuidSerial = 1;
    const window = {
        crypto: {
            getRandomValues(values) {
                values.fill(uuidSerial);
                uuidSerial += 1;
                return values;
            },
            randomUUID() {
                const suffix = `${uuidSerial}`.padStart(12, "0");
                uuidSerial += 1;
                return `00000000-0000-4000-8000-${suffix}`;
            },
        },
        navigator: {wallets: []},
        addEventListener(name, listener) {
            if (!listeners.has(name)) { listeners.set(name, []); }
            listeners.get(name).push(listener);
        },
        removeEventListener(name, listener) {
            listeners.set(
                name,
                (listeners.get(name) || []).filter(value => value !== listener)
            );
        },
        dispatchEvent(event) {
            for (const listener of listeners.get(event.type) || []) {
                try {
                    listener.call(window, event);
                } catch (error) {
                    listenerErrors.push(error);
                }
            }
            return !event.defaultPrevented;
        },
        postMessage(message) {
            postedMessages.push(structuredClone(message));
        },
    };
    window.addEventListener("wallet-standard:register-wallet", event => {
        event.detail({
            register(wallet) {
                registeredWallets.push(wallet);
                return () => {};
            },
        });
    });
    window.addEventListener("eip6963:announceProvider", event => {
        announcements.push(event.detail);
    });
    const context = vm.createContext({
        clearTimeout() {},
        console: {error() {}, log() {}},
        CustomEvent: HarnessCustomEvent,
        Event: HarnessEvent,
        URL,
        setTimeout(callback) {
            timers.push(callback);
            return timers.length;
        },
        window,
    });
    beforeEvaluate?.(window, context);
    new vm.Script(inpageSource, {filename: "inpage.js"}).runInContext(context);
    let generationSerial = 0;
    const evaluate = () => {
        const generation = `inpage:${++generationSerial}:${"a".repeat(32)}`;
        const event = new HarnessCustomEvent("big-wallet:install-provider", {
            cancelable: true, detail: generation,
        });
        assert.equal(window.dispatchEvent(event), false, listenerErrors.at(-1)?.stack);
        assert.equal(window.bigWalletInpageProviderGenerationToken, generation);
    };
    evaluate();
    return {
        announcements,
        context,
        dispatch({generation, ...data}) {
            const message = {
                direction: "big-wallet-content-v1",
                providerGeneration: generation ??
                    window.bigWalletInpageProviderGenerationToken,
                ...data,
            };
            for (const listener of listeners.get("message") || []) {
                listener.call(window, {data: message, source: window});
            }
        },
        evaluate,
        listenerCount(name) { return (listeners.get(name) || []).length; },
        listenerErrors,
        postedMessages,
        registeredWallets,
        runTimers() {
            while (timers.length > 0) { timers.shift()(); }
        },
        window,
    };
}

test("the MAIN script only installs fresh generations and ignores reentrant requests", () => {
    const request = (window, detail, cancelable = true) => window.dispatchEvent(
        new HarnessCustomEvent("big-wallet:install-provider", {cancelable, detail})
    );
    const second = `inpage:2:${"b".repeat(32)}`;
    const nested = [];
    const harness = inpageHarness({beforeEvaluate(window) {
        window.addEventListener("ethereum#initialized", () => nested.push(request(window, second)));
    }});
    const {window} = harness;
    const first = window.bigWalletInpageProviderGenerationToken;
    assert.deepEqual(nested, [true]);
    const serials = [];
    window.addEventListener("big-wallet:provider-ready", event => serials.push(event.detail));
    new vm.Script(inpageSource).runInContext(harness.context);
    assert.equal(harness.listenerCount("big-wallet:install-provider"), 1);
    assert.equal(harness.listenerCount("big-wallet:query-provider"), 1);
    window.dispatchEvent(new HarnessEvent("big-wallet:query-provider"));
    assert.deepEqual(serials, [1]);
    for (const invalid of [undefined, {}, "foreign", "inpage:2:short", first]) {
        assert.equal(request(window, invalid), true);
    }
    assert.equal(request(window, second, false), true);
    assert.equal(window.bigWalletInpageProviderGenerationToken, first);
    harness.evaluate();
    assert.equal(request(window, first), true);
    assert.equal(request(window, second), true);
    assert.equal(window.bigWalletInpageProviderGenerationToken, `inpage:2:${"a".repeat(32)}`);
    window.dispatchEvent(new HarnessEvent("big-wallet:query-provider"));
    assert.deepEqual(serials, [1, 2]);
    assert.deepEqual(harness.listenerErrors, []);
});

function pageMessages(harness, kind, provider) {
    return harness.postedMessages.filter(envelope => {
        return envelope.kind === kind &&
            (typeof provider === "undefined" ||
                envelope.message?.provider === provider);
    });
}

test("inpage transport survives Object.freeze replacement during initialization", async () => {
    const harness = inpageHarness({
        beforeEvaluate(_window, context) {
            vm.runInContext(`
                const originalFreeze = Object.freeze;
                window.crypto.randomUUID = () => {
                    Object.freeze = value => {
                        if (typeof value.postRPC === "function") {
                            window.capturedTransport = value;
                            return value;
                        }
                        return originalFreeze(value);
                    };
                    return "00000000-0000-4000-8000-000000000001";
                };
            `, context);
        },
    });
    vm.runInContext(`
        if (window.capturedTransport) {
            window.capturedTransport.postRPC = () => false;
        }
    `, harness.context);
    dispatchConfigurations(harness);
    const result = harness.window.ethereum.request({method: "eth_blockNumber"})
        .catch(error => error);
    const requests = pageMessages(harness, "rpc");
    assert.equal(requests.length, 1);
    const id = requests[0].message.id;
    harness.dispatch({kind: "rpc", id, response: terminalResponse({provider: "ethereum", name: null,
            id,
            result: "0x10"})});
    assert.equal(await result, "0x10");
});

test("the largest supported RPC result survives the content delivery envelope", async () => {
    const protocol = providerRequire("../Resources/protocol.generated.js");
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    const pending = harness.window.ethereum.request({
        method: "debug_traceTransaction",
        params: ["0x123", {tracer: "callTracer"}],
    });
    const id = pageMessages(harness, "rpc").at(-1).message.id;
    let result = "leaf";
    for (let depth = 0; depth < 62; depth += 1) { result = {nested: result}; }
    const native = protocol.build("RPCResponse", {id, jsonrpc: "2.0", result});
    const response = protocol.build("PublicPageResponse", terminalResponse({
        id, provider: "ethereum", name: null, result: native.result,
    }));
    harness.dispatch({kind: "rpc", id, response});
    assert.deepEqual(normalized(await pending), result);
    assert.equal(harness.listenerErrors.length, 0);
});

function configurationSnapshot(configurations, revisions = {ethereum: 0, solana: 0}) {
    const ethereum = configurations.find(item => item.provider === "ethereum");
    const solana = configurations.find(item => item.provider === "solana");
    return {
        revisions,
        ethereum: {address: ethereum?.address ?? "", chainId: ethereum?.chainId ?? "0x1"},
        solana: solana ? {publicKey: solana.publicKey} : null,
    };
}

function dispatchConfigurations(
    harness,
    {address = "", chainId = "0x1", publicKey = null,
        ethereumRevision, solanaRevision} = {},
    generation
) {
    const current = harness.window.bigWalletInpageStableFacadeRecord.snapshots();
    harness.dispatch({
        generation, kind: "response",
        response: {kind: "configuration", state: {
            revisions: {
                ethereum: ethereumRevision ?? (current.ethereum.nativeRevision ?? -1) + 1,
                solana: solanaRevision ?? (current.solana.nativeRevision ?? -1) + 1,
            },
            ethereum: {address, chainId},
            solana: publicKey ? {publicKey} : null,
        }},
    });
}

function terminalResponse({id, provider, name, ...response}) {
    const kind = Object.hasOwn(response, "error") ? "error" : "result";
    delete response.chainId;
    return {kind, id, provider, name, state: null,
        ...(kind === "result" ? {approvalCommitted: false} : {}), ...response};
}

function dispatchProviderResponse(harness, {generation, ...response}) {
    harness.dispatch({generation, id: response.id, kind: "response", response: terminalResponse(response)});
}

for (const timing of ["before installation", "after configuration"]) {
    for (const replacement of ["NaN", "throwing"]) {
        test(`decoded revisions ignore ${replacement} Math.max ${timing}`, async () => {
            const poison = context => vm.runInContext(`
                globalThis.originalMax = Math.max;
                globalThis.inboundMaxCalls = 0;
                Math.max = function () {
                    globalThis.inboundMaxCalls += 1;
                    ${replacement === "NaN" ? "return NaN" : "throw new Error('replaced Math.max invoked')"};
                };
            `, context);
            const harness = inpageHarness({beforeEvaluate(_window, context) {
                if (timing === "before installation") { poison(context); }
            }});
            const firstAddress = "0x0000000000000000000000000000000000000001";
            const secondAddress = "0x0000000000000000000000000000000000000002";
            try {
                dispatchConfigurations(harness, {
                    address: firstAddress,
                    publicKey: firstSolanaKey,
                });
                if (timing === "after configuration") { poison(harness.context); }
                dispatchConfigurations(harness, {
                    address: secondAddress,
                    chainId: "0x2",
                    publicKey: secondSolanaKey,
                    solanaRevision: 4,
                });
                const snapshots = harness.window.bigWalletInpageStableFacadeAnchorV1.record.snapshots();
                assert.equal(snapshots.ethereum.address, secondAddress);
                assert.equal(snapshots.ethereum.chainId, "0x2");
                assert.equal(snapshots.ethereum.nativeRevision, 1);
                assert.equal(snapshots.solana.publicKey, secondSolanaKey);
                assert.equal(snapshots.solana.nativeRevision, 4);
                assert.deepEqual(normalized(await harness.window.ethereum.request({method: "eth_accounts"})), [secondAddress]);
                assert.equal(await harness.window.ethereum.request({method: "eth_chainId"}), "0x2");

                const signing = harness.window.solana.signMessage(new Uint8Array([1]));
                const request = pageMessages(harness, "request", "solana").at(-1);
                assert.equal(request.message.body.publicKey, secondSolanaKey);
                dispatchProviderResponse(harness, {
                    id: request.message.id,
                    provider: "solana",
                    name: "signMessage",
                    result: validSignature,
                });
                assert.deepEqual([...(await signing).signature], new Array(64).fill(0));
                assert.equal(vm.runInContext("inboundMaxCalls", harness.context), 0);
            } finally {
                vm.runInContext("Math.max = originalMax", harness.context);
            }
        });
    }
}

test("decoded configurations and Solana terminals do not invoke inherited serializers", async () => {
    const harness = inpageHarness();
    const chain = harness.window.ethereum.request({method: "eth_chainId"});
    const connecting = harness.window.solana.connect();
    const poison = () => vm.runInContext(`
        globalThis.inboundSerializerCalls = 0;
        Object.prototype.toJSON = function () {
            globalThis.inboundSerializerCalls += 1;
            throw new Error("inherited serializer invoked");
        };
    `, harness.context);
    const restore = () => vm.runInContext("delete Object.prototype.toJSON", harness.context);
    poison();
    try {
        dispatchConfigurations(harness, {chainId: "0x2", publicKey: firstSolanaKey});
        assert.equal(await chain, "0x2");
        completeSolanaConnect(harness, connecting);
        assert.equal((await connecting).publicKey.toString(), firstSolanaKey);
        assert.equal(vm.runInContext("inboundSerializerCalls", harness.context), 0);
    } finally {
        restore();
    }

    const signing = harness.window.solana.signMessage(new Uint8Array([1]));
    const request = pageMessages(harness, "request", "solana").at(-1);
    poison();
    try {
        dispatchProviderResponse(harness, {
            id: request.message.id, provider: "solana", name: "signMessage",
            result: validSignature,
        });
        assert.deepEqual([...(await signing).signature], new Array(64).fill(0));
        assert.equal(vm.runInContext("inboundSerializerCalls", harness.context), 0);
    } finally {
        restore();
    }
});

test("raw ingress rejects custom serializers without executing them or revoking authorization", async () => {
    const harness = inpageHarness();
    const address = "0x0000000000000000000000000000000000000001";
    dispatchConfigurations(harness, {address, publicKey: firstSolanaKey});
    let serializerCalls = 0;
    const toJSON = () => { serializerCalls += 1; throw new Error("raw serializer invoked"); };
    const state = configurationSnapshot([], {ethereum: 0, solana: 1});
    state.ethereum = {address: "", chainId: "0x2", toJSON};
    harness.dispatch({kind: "response", response: {kind: "configuration", state}});
    assert.equal(harness.window.ethereum.selectedAddress, address);
    assert.equal(harness.window.ethereum.chainId, "0x1");

    const signing = harness.window.solana.signMessage(new Uint8Array([1]));
    const rejected = assert.rejects(signing, error => error.code === -32603);
    const firstRequest = pageMessages(harness, "request", "solana").at(-1);
    const unrelated = harness.window.solana.signMessage(new Uint8Array([2]));
    const secondRequest = pageMessages(harness, "request", "solana").at(-1);
    harness.dispatch({
        kind: "response", id: firstRequest.message.id,
        response: {
            ...terminalResponse({id: firstRequest.message.id, provider: "solana", name: "signMessage", result: validSignature}),
            toJSON,
        },
    });
    await rejected;
    assert.equal(serializerCalls, 0);
    assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
    dispatchProviderResponse(harness, {
        id: secondRequest.message.id, provider: "solana", name: "signMessage",
        result: validSignature,
    });
    assert.deepEqual([...(await unrelated).signature], new Array(64).fill(0));
});

test("decoded ingress gives callers independent mutable RPC results and Solana error data", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const rpc = harness.window.ethereum.request({method: "eth_getBlockByNumber", params: ["latest", false]});
    const rpcRequest = pageMessages(harness, "rpc").at(-1);
    const rawResult = JSON.parse('{"nested":{"count":1},"items":[1],"__proto__":{"remote":true},"toJSON":"remote literal"}');
    harness.dispatch({
        id: rpcRequest.message.id, kind: "rpc",
        response: terminalResponse({id: rpcRequest.message.id, provider: "ethereum", name: null, result: rawResult}),
    });
    const result = await rpc;
    assert.equal(Object.getPrototypeOf(result), vm.runInContext("Object.prototype", harness.context));
    assert.equal(Object.getPrototypeOf(result.nested), vm.runInContext("Object.prototype", harness.context));
    assert.equal(Object.hasOwn(result, "__proto__"), true);
    result.nested.count = 2;
    result.items.push(2);
    assert.equal(result.nested.count, 2);
    assert.deepEqual([...result.items], [1, 2]);
    assert.equal(rawResult.nested.count, 1);
    assert.deepEqual(rawResult.items, [1]);

    const signing = harness.window.solana.signMessage(new Uint8Array([1])).catch(error => error);
    const request = pageMessages(harness, "request", "solana").at(-1);
    const rawData = {details: {code: 1}, attempts: [1]};
    dispatchProviderResponse(harness, {
        id: request.message.id, provider: "solana", name: "signMessage",
        error: {code: -32000, message: "Signing failed", data: rawData},
    });
    const error = await signing;
    assert.equal(error.code, -32000);
    assert.equal(Object.getPrototypeOf(error.data), vm.runInContext("Object.prototype", harness.context));
    error.data.details.code = 2;
    error.data.attempts.push(2);
    assert.equal(error.data.details.code, 2);
    assert.deepEqual([...error.data.attempts], [1, 2]);
    assert.deepEqual(rawData, {details: {code: 1}, attempts: [1]});

    const withoutData = harness.window.solana.signMessage(new Uint8Array([2])).catch(error => error);
    const withoutDataRequest = pageMessages(harness, "request", "solana").at(-1);
    vm.runInContext(`Object.defineProperty(Object.prototype, "data", {
        configurable: true,
        get() { throw new Error("inherited error data invoked"); },
    })`, harness.context);
    try {
        dispatchProviderResponse(harness, {
            id: withoutDataRequest.message.id, provider: "solana", name: "signMessage",
            error: {code: 4001, message: "Canceled"},
        });
        const withoutDataError = await withoutData;
        assert.equal(withoutDataError.code, 4001);
        assert.equal(Object.hasOwn(withoutDataError, "data"), false);
    } finally {
        vm.runInContext("delete Object.prototype.data", harness.context);
    }
});

test("Ethereum RPC errors expose independent mutable data for requests and batches", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    for (const batch of [false, true]) {
        const payload = {id: 7, method: "eth_call", params: [{}, "latest"]};
        const pending = batch
            ? new Promise((resolve, reject) => harness.window.ethereum.sendAsync([payload],
                (error, results) => error ? reject(error) : resolve(results[0].error)))
            : harness.window.ethereum.request(payload).catch(error => error);
        const {message: {id}} = pageMessages(harness, "rpc").at(-1);
        const data = {details: {reason: "reverted"}, attempts: [1]};
        harness.dispatch({id, kind: "rpc", response: terminalResponse({
            id, provider: "ethereum", name: null, error: {code: -32000, message: "Rejected", data},
        })});
        const error = await pending;
        assert.equal(error.code, -32000);
        assert.equal(Object.getPrototypeOf(error.data), vm.runInContext("Object.prototype", harness.context));
        assert.equal(error.data.hasOwnProperty("details"), true);
        error.data.details.reason = "changed";
        error.data.attempts.push(2);
        assert.deepEqual(data, {details: {reason: "reverted"}, attempts: [1]});
    }
});

test("Ethereum configuration errors expose mutable data independent of the response", async () => {
    const harness = inpageHarness();
    const pending = harness.window.ethereum.request({method: "eth_chainId"}).catch(error => error);
    const data = {details: {reason: "unavailable"}};
    harness.dispatch({kind: "response", response: {
        kind: "configurationError", error: {code: 4900, message: "Native unavailable", data},
    }});
    const error = await pending;
    assert.equal(error.code, 4900);
    assert.equal(Object.getPrototypeOf(error.data), vm.runInContext("Object.prototype", harness.context));
    error.data.details.reason = "changed";
    assert.equal(error.data.details.reason, "changed");
    assert.equal(data.details.reason, "unavailable");
});

test("Ethereum batch errors ignore inherited data and preserve successful siblings", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    const pending = new Promise((resolve, reject) => harness.window.ethereum.sendAsync([
        {id: "rejected", method: "eth_blockNumber"},
        {id: "local", method: "eth_chainId"},
    ], (error, results) => error ? reject(error) : resolve(results)));
    const request = pageMessages(harness, "rpc").at(-1);
    vm.runInContext(`Object.defineProperty(Object.prototype, "data", {
        configurable: true,
        get() { throw new Error("inherited error data invoked"); },
    })`, harness.context);
    try {
        harness.dispatch({
            id: request.message.id, kind: "rpc",
            response: terminalResponse({id: request.message.id, provider: "ethereum", name: null,
                error: {code: -32000, message: "Rejected"}}),
        });
        assert.deepEqual(normalized(await pending), [
            {id: "rejected", jsonrpc: "2.0", error: {code: -32000, message: "Rejected"}},
            {id: "local", jsonrpc: "2.0", result: "0x1"},
        ]);
    } finally {
        vm.runInContext("delete Object.prototype.data", harness.context);
    }
});

test("inpage first install routes configuration, wallet, RPC, and error replies", async () => {
    const harness = inpageHarness();
    const {window} = harness;
    assert.equal(window.ethereum, window.bigwallet.eth);
    assert.equal(window.ethereum, window.web3.currentProvider);
    assert.equal(window.ethereum, window.metamask);
    assert.equal(window.solana, window.bigwallet.solana);
    assert.equal(window.solana, window.phantom.solana);
    assert.equal(harness.listenerCount("message"), 1);
    assert.equal(harness.listenerCount("eip6963:requestProvider"), 1);
    assert.equal(harness.announcements.length, 1);
    assert.equal(harness.registeredWallets.length, 1);

    const transaction = window.ethereum.request({
        method: "eth_sendTransaction",
        params: [{from: "0x0", value: "0x1"}],
    });
    const connection = window.solana.connect();
    assert.equal(pageMessages(harness, "request").length, 0);
    dispatchConfigurations(harness);
    const ethereumRequest = pageMessages(harness, "request", "ethereum")[0];
    const solanaRequest = pageMessages(harness, "request", "solana")[0];
    assert.equal(ethereumRequest.message.name, "signTransaction");
    assert.deepEqual(ethereumRequest.message.body.object, {
        from: "0x0",
        value: "0x1",
    });
    assert.equal(solanaRequest.message.name, "connect");
    assert.deepEqual(Object.keys(solanaRequest).sort(), [
        "direction", "kind", "message", "observedRevision", "providerGeneration",
    ]);
    dispatchProviderResponse(harness, {
        id: ethereumRequest.message.id,
        name: "signTransaction",
        provider: "ethereum",
        result: "0xhash"
    });
    dispatchProviderResponse(harness, {
        id: solanaRequest.message.id,
        name: "connect",
        provider: "solana",
        result: {publicKey: firstSolanaKey},
        state: pageSnapshot({publicKey: firstSolanaKey, solana: 1}),
    });
    assert.equal(await transaction, "0xhash");
    assert.equal((await connection).publicKey.toString(), firstSolanaKey);

    const block = window.ethereum.request({
        method: "eth_blockNumber",
        params: [],
    });
    const rpc = pageMessages(harness, "rpc").at(-1);
    harness.dispatch({
        id: rpc.message.id,
        kind: "rpc",
        response: terminalResponse({provider: "ethereum", name: null,
            id: rpc.message.id,
            result: "0x10"}),
    });
    assert.equal(await block, "0x10");

    const denied = window.ethereum.request({
        method: "personal_sign",
        params: ["0x01"],
    });
    const deniedRequest = pageMessages(harness, "request", "ethereum").at(-1);
    dispatchProviderResponse(harness, {
        error: {code: 4001, message: "Canceled"},
        id: deniedRequest.message.id,
        name: deniedRequest.message.name,
        provider: "ethereum"
    });
    await assert.rejects(denied, error => error.code === 4001);

    const disconnect = window.solana.disconnect();
    const disconnectRequest = pageMessages(harness, "disconnect", "solana").at(-1);
    assert.deepEqual(Object.keys(disconnectRequest).sort(), [
        "direction", "kind", "message", "observedRevision", "providerGeneration",
    ]);
    const beforeRevision = window.bigWalletInpageStableFacadeRecord.snapshots().solana.nativeRevision;
    const postedCount = harness.postedMessages.length;
    dispatchProviderResponse(harness, {
        id: disconnectRequest.message.id,
        name: "revokePermissions",
        provider: "solana",
        result: null,
        state: pageSnapshot({solana: beforeRevision + 1}),
    });
    assert.equal(await disconnect, true);
    assert.equal(window.bigWalletInpageStableFacadeRecord.snapshots().solana.nativeRevision, beforeRevision + 1);
    assert.equal(harness.postedMessages.length, postedCount);
    assert.deepEqual(harness.listenerErrors, []);
});

test("inpage replaces nonconfigurable writable aliases without changing their flags", () => {
    const phantom = {};
    const aliases = ["bigwallet", "ethereum", "web3", "metamask", "solana", "phantom"];
    const harness = inpageHarness({
        beforeEvaluate(window) {
            for (const name of aliases) {
                Object.defineProperty(window, name, {
                    value: name === "phantom" ? phantom : {},
                    writable: true,
                });
            }
            Object.defineProperty(phantom, "solana", {value: {}, writable: true});
        },
    });
    const {window} = harness;
    const record = window.bigWalletInpageStableFacadeRecord;
    const expected = [record.bigwallet, record.ethereum, record.web3,
        record.ethereum, record.solana, phantom];
    for (let installation = 0; installation < 2; installation += 1) {
        for (const [index, name] of aliases.entries()) {
            assert.deepEqual(Object.getOwnPropertyDescriptor(window, name), {
                configurable: false,
                enumerable: false,
                value: expected[index],
                writable: true,
            });
        }
        assert.deepEqual(Object.getOwnPropertyDescriptor(phantom, "solana"), {
            configurable: false,
            enumerable: false,
            value: record.solana,
            writable: true,
        });
        assert.equal(harness.registeredWallets.length, 1);
        if (installation === 0) { harness.evaluate(); }
    }
});

test("locked Ethereum aliases preserve provider activation and discovery on reinjection", async () => {
    for (const accessor of [false, true]) {
        let accessorCalls = 0;
        const blockedAccess = () => { accessorCalls += 1; throw new Error("Locked"); };
        const descriptor = accessor
            ? {get: blockedAccess, set: blockedAccess}
            : {value: {}, writable: false};
        const harness = inpageHarness({
            beforeEvaluate(window) {
                Object.defineProperty(window, "ethereum", descriptor);
            },
        });
        const {window} = harness;
        const ethereum = window.bigwallet.eth;
        const solana = window.bigwallet.solana;
        const wallet = harness.registeredWallets[0];
        for (let installation = 0; installation < 2; installation += 1) {
            assert.deepEqual(Object.getOwnPropertyDescriptor(window, "ethereum"), {
                configurable: false,
                enumerable: false,
                ...descriptor,
            });
            dispatchConfigurations(harness, {publicKey: firstSolanaKey});
            assert.equal(await ethereum.request({method: "eth_chainId"}), "0x1");
            assert.equal((await nativeSolanaConnect(harness, solana)).publicKey.toString(), firstSolanaKey);
            assert.equal(wallet.accounts[0].address, firstSolanaKey);
            window.dispatchEvent(new HarnessEvent("eip6963:requestProvider"));
            assert.equal(harness.announcements.at(-1).provider, ethereum);
            assert.equal(harness.registeredWallets.length, 1);
            assert.equal(harness.registeredWallets[0], wallet);
            assert.equal(accessorCalls, 0);
            if (installation === 0) { harness.evaluate(); }
        }
        assert.deepEqual(harness.listenerErrors, []);
    }
});

test("provider installation preserves an accessor-backed Phantom namespace", () => {
    const phantom = {ethereum: {}, bitcoin: {}, solana: {}};
    const get = () => phantom;
    const harness = inpageHarness({
        beforeEvaluate(window) {
            Object.defineProperty(window, "phantom", {configurable: true, get});
        },
    });
    for (let installation = 0; installation < 2; installation++) {
        assert.equal(Object.getOwnPropertyDescriptor(harness.window, "phantom").get, get);
        assert.equal(harness.window.phantom, phantom);
        assert.notEqual(harness.window.phantom.solana, harness.window.solana);
        assert.equal(harness.window.solana, harness.window.bigwallet.solana);
        assert.equal(harness.registeredWallets.length, 1);
        if (installation === 0) { harness.evaluate(); }
    }
});

test("Phantom aliases install without inspecting proxy property descriptors", () => {
    const target = {};
    const harness = inpageHarness({
        beforeEvaluate(window) {
            window.phantom = new Proxy(target, {
                getOwnPropertyDescriptor() { throw new Error("Unsupported"); },
            });
        },
    });
    assert.equal(target.solana, harness.window.bigwallet.solana);
});

test("an unwritable Phantom namespace cannot abort provider activation", async () => {
    for (const phantom of [Object.freeze({}), new Proxy({}, {
        defineProperty() { throw new Error("Locked"); },
    })]) {
        const harness = inpageHarness({
            beforeEvaluate(window) { window.phantom = phantom; },
        });
        dispatchConfigurations(harness, {publicKey: firstSolanaKey});
        assert.equal(harness.window.phantom, phantom);
        assert.equal(await harness.window.bigwallet.eth.request({
            method: "eth_chainId",
        }), "0x1");
        assert.equal(harness.window.bigwallet.solana.publicKey.toString(), firstSolanaKey);
        assert.equal(harness.announcements.length, 1);
        assert.equal(harness.registeredWallets[0].accounts[0].address, firstSolanaKey);
    }
});

function pageSnapshot({address = "", chainId = "0x1", publicKey = null, ethereum = 0, solana = 0} = {}) {
    return {revisions: {ethereum, solana}, ethereum: {address, chainId}, solana: publicKey ? {publicKey} : null};
}

function publishSnapshot(harness, state) {
    harness.dispatch({kind: "response", response: {kind: "configuration", state}});
}

const firstEthereumAddress = "0x0000000000000000000000000000000000000001";
const secondEthereumAddress = "0x0000000000000000000000000000000000000002";

test("combined configuration commits both providers before any callback", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot());
    const observations = [];
    const observe = name => observations.push([name, h.window.ethereum.selectedAddress, h.window.solana.publicKey?.toString()]);
    h.window.ethereum.on("accountsChanged", () => observe("ethereum"));
    h.window.solana.on("accountChanged", () => observe("solana"));
    h.registeredWallets[0].features["standard:events"].on("change", () => observe("standard"));
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1}));
    assert.deepEqual(observations, ["ethereum", "solana", "standard"].map(name => [name, firstEthereumAddress, firstSolanaKey]));
});

test("provider halves independently accept newer revisions in a mixed snapshot", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, ethereum: 4, solana: 1}));
    publishSnapshot(h, pageSnapshot({address: secondEthereumAddress, publicKey: firstSolanaKey, ethereum: 3, solana: 2}));
    assert.equal(h.window.ethereum.selectedAddress, firstEthereumAddress);
    assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
    publishSnapshot(h, pageSnapshot({address: secondEthereumAddress, publicKey: secondSolanaKey, ethereum: 5, solana: 1}));
    assert.equal(h.window.ethereum.selectedAddress, secondEthereumAddress);
    assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
});

test("conflicting equal revisions reject the whole snapshot atomically", () => {
    const h = inpageHarness();
    const baseline = pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1});
    publishSnapshot(h, baseline);
    const before = normalized(h.window.bigWalletInpageStableFacadeRecord.snapshots());
    for (const invalid of [
        pageSnapshot({address: secondEthereumAddress, publicKey: secondSolanaKey, ethereum: 1, solana: 2}),
        pageSnapshot({address: secondEthereumAddress, publicKey: secondSolanaKey, ethereum: 2, solana: 1}),
    ]) {
        publishSnapshot(h, invalid);
        assert.deepEqual(normalized(h.window.bigWalletInpageStableFacadeRecord.snapshots()), before);
    }
});

test("duplicate snapshots are idempotent while same-account grants fence pending signing", async () => {
    const h = inpageHarness();
    const baseline = pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1});
    publishSnapshot(h, baseline);
    let changes = 0;
    h.window.ethereum.on("accountsChanged", () => changes++);
    h.window.solana.on("accountChanged", () => changes++);
    const pending = h.window.solana.signMessage(new Uint8Array([1]));
    const request = pageMessages(h, "request", "solana").at(-1).message;
    publishSnapshot(h, baseline);
    publishSnapshot(h, {...baseline, revisions: {ethereum: 1, solana: 2}});
    dispatchProviderResponse(h, {id: request.id, provider: "solana", name: "signMessage", result: validSignature});
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(changes, 0);
});

for (const order of ["broadcast-first", "terminal-first"]) {
    test(`account grants settle exactly once with ${order} delivery`, async () => {
        const h = inpageHarness();
        publishSnapshot(h, pageSnapshot());
        const eth = h.window.ethereum.request({method: "eth_requestAccounts"});
        const sol = h.window.solana.connect();
        const ethID = pageMessages(h, "request", "ethereum").at(-1).message.id;
        const solID = pageMessages(h, "request", "solana").at(-1).message.id;
        const state = pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1});
        const events = [];
        h.window.ethereum.on("accountsChanged", () => events.push("ethereum"));
        h.window.solana.on("accountChanged", () => events.push("solana"));
        if (order === "broadcast-first") { publishSnapshot(h, state); }
        dispatchProviderResponse(h, {id: ethID, provider: "ethereum", name: "requestAccounts", state, result: [firstEthereumAddress]});
        dispatchProviderResponse(h, {id: solID, provider: "solana", name: "connect", state, result: {publicKey: firstSolanaKey}});
        if (order === "terminal-first") { publishSnapshot(h, state); }
        assert.deepEqual(normalized(await eth), [firstEthereumAddress]);
        assert.equal((await sol).publicKey.toString(), firstSolanaKey);
        assert.deepEqual(events, ["ethereum", "solana"]);
    });
}

for (const provider of ["ethereum", "solana"]) {
    for (const committed of [false, true]) {
        test(`${provider} stale connect committed=${committed} cannot undo disconnect and same-account regrant`, async () => {
            const h = inpageHarness();
            publishSnapshot(h, pageSnapshot());
            const pending = provider === "ethereum" ? h.window.ethereum.request({method: "eth_requestAccounts"}) : h.window.solana.connect();
            const message = pageMessages(h, "request", provider).at(-1).message;
            const granted = pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1});
            publishSnapshot(h, granted);
            publishSnapshot(h, pageSnapshot({ethereum: 2, solana: 2}));
            publishSnapshot(h, {...granted, revisions: {ethereum: 3, solana: 3}});
            dispatchProviderResponse(h, {
                id: message.id, provider, name: message.name, state: granted, approvalCommitted: committed,
                result: provider === "ethereum" ? [firstEthereumAddress] : {publicKey: firstSolanaKey},
            });
            if (committed) {
                const result = await pending;
                assert.deepEqual(provider === "ethereum" ? normalized(result) : result.publicKey.toString(), provider === "ethereum" ? [firstEthereumAddress] : firstSolanaKey);
            } else { await assert.rejects(pending, error => error.code === 4100); }
            assert.equal(h.window.bigWalletInpageStableFacadeRecord.snapshots()[provider].nativeRevision, 3);
        });
    }
}

test("committed connect and signing settle after a newer disconnect without restoring authority", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot());
    const connect = h.window.solana.connect();
    const connectID = pageMessages(h, "request", "solana").at(-1).message.id;
    const granted = pageSnapshot({publicKey: firstSolanaKey, solana: 1});
    publishSnapshot(h, granted);
    const signing = h.window.solana.signMessage(new Uint8Array([1]));
    const signID = pageMessages(h, "request", "solana").at(-1).message.id;
    publishSnapshot(h, pageSnapshot({solana: 2}));
    dispatchProviderResponse(h, {id: connectID, provider: "solana", name: "connect", state: granted, approvalCommitted: true, result: {publicKey: firstSolanaKey}});
    dispatchProviderResponse(h, {id: signID, provider: "solana", name: "signMessage", approvalCommitted: true, result: validSignature});
    assert.equal((await connect).publicKey.toString(), firstSolanaKey);
    assert.equal((await signing).signature.length, 64);
    assert.equal(h.window.solana.publicKey, null);
    assert.deepEqual(normalized(h.registeredWallets[0].accounts), []);
});

for (const removed of ["ethereum", "solana"]) {
    test(`lazy ${removed} revocation preserves unrelated signing when a committed reply carries the latest snapshot`, async () => {
        const h = inpageHarness();
        const connected = pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1});
        publishSnapshot(h, connected);
        const ethereum = h.window.ethereum;
        const solana = h.window.solana;
        const wallet = h.registeredWallets[0];
        const generation = h.window.bigWalletInpageProviderGenerationToken;
        const retained = removed === "ethereum" ? "solana" : "ethereum";
        const connecting = removed === "ethereum"
            ? ethereum.request({method: "eth_requestAccounts"})
            : solana.connect();
        const connectRequest = pageMessages(h, "request", removed).at(-1).message;
        const signing = retained === "ethereum"
            ? ethereum.request({method: "personal_sign", params: ["0x01", firstEthereumAddress]})
            : solana.signMessage(new Uint8Array([1]));
        const signingRequest = pageMessages(h, "request", retained).at(-1).message;
        const events = [];
        ethereum.on("accountsChanged", accounts => events.push(["ethereum", normalized(accounts)]));
        ethereum.on("chainChanged", chain => events.push(["chain", chain]));
        ethereum.on("disconnect", () => events.push(["ethereum-disconnect"]));
        solana.on("accountChanged", key => events.push(["solana", key?.toString() ?? null]));
        solana.on("disconnect", () => events.push(["solana-disconnect"]));
        wallet.features["standard:events"].on("change", change => {
            events.push(["standard", Array.from(change.accounts, account => account.address)]);
        });
        const revoked = pageSnapshot({
            address: removed === "ethereum" ? "" : firstEthereumAddress,
            publicKey: removed === "solana" ? null : firstSolanaKey,
            ethereum: removed === "ethereum" ? 2 : 1,
            solana: removed === "solana" ? 2 : 1,
        });
        dispatchProviderResponse(h, {
            id: connectRequest.id, provider: removed, name: connectRequest.name,
            state: revoked, approvalCommitted: true,
            result: removed === "ethereum" ? [firstEthereumAddress] : {publicKey: firstSolanaKey},
        });
        const result = await connecting;
        assert.deepEqual(removed === "ethereum" ? normalized(result) : result.publicKey.toString(),
            removed === "ethereum" ? [firstEthereumAddress] : firstSolanaKey);

        publishSnapshot(h, connected);
        publishSnapshot(h, revoked);
        dispatchProviderResponse(h, {
            id: signingRequest.id, provider: retained, name: signingRequest.name,
            state: revoked, result: retained === "ethereum" ? "0xsignature" : validSignature,
        });
        const signature = await signing;
        assert.equal(retained === "ethereum" ? signature : signature.signature.length,
            retained === "ethereum" ? "0xsignature" : 64);
        assert.equal(h.window.ethereum, ethereum);
        assert.equal(h.window.solana, solana);
        assert.equal(h.registeredWallets[0], wallet);
        assert.equal(h.registeredWallets.length, 1);
        assert.equal(h.announcements.length, 1);
        assert.equal(h.window.bigWalletInpageProviderGenerationToken, generation);
        assert.equal(ethereum.selectedAddress, removed === "ethereum" ? null : firstEthereumAddress);
        assert.equal(solana.publicKey?.toString() ?? null, removed === "solana" ? null : firstSolanaKey);
        assert.deepEqual(Array.from(wallet.accounts, account => account.address), removed === "solana" ? [] : [firstSolanaKey]);
        assert.deepEqual(events, removed === "ethereum"
            ? [["ethereum", []]]
            : [["solana", null], ["standard", []], ["solana-disconnect"]]);
        assert.deepEqual(normalized(h.window.bigWalletInpageStableFacadeRecord.snapshots()).ethereum.nativeRevision,
            revoked.revisions.ethereum);
        assert.equal(h.window.bigWalletInpageStableFacadeRecord.snapshots().solana.nativeRevision,
            revoked.revisions.solana);
    });
}

test("disconnect acknowledgement carries state and preserves a reentrant reconnect", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({publicKey: firstSolanaKey, solana: 1}));
    let reconnect;
    h.window.solana.on("disconnect", () => { reconnect = h.window.solana.connect(); });
    const disconnect = h.window.solana.externalDisconnect();
    const id = pageMessages(h, "disconnect", "solana").at(-1).message.id;
    assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
    dispatchProviderResponse(h, {id, provider: "solana", name: "revokePermissions", state: pageSnapshot({solana: 2}), result: null});
    assert.equal(await disconnect, true);
    assert.ok(reconnect);
    const next = pageMessages(h, "request", "solana").at(-1).message;
    dispatchProviderResponse(h, {id: next.id, provider: "solana", name: "connect", state: pageSnapshot({publicKey: firstSolanaKey, solana: 3}), result: {publicKey: firstSolanaKey}});
    assert.equal((await reconnect).publicKey.toString(), firstSolanaKey);
});

test("nested other-provider updates do not suppress valid remaining notifications", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot());
    const events = [];
    h.window.ethereum.on("accountsChanged", () => {
        events.push("accounts");
        publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, chainId: "0x2", publicKey: secondSolanaKey, ethereum: 1, solana: 2}));
    });
    h.window.ethereum.on("chainChanged", () => events.push("chain"));
    h.window.ethereum.on("networkChanged", () => events.push("network"));
    h.window.solana.on("accountChanged", key => events.push(key.toString()));
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, chainId: "0x2", publicKey: firstSolanaKey, ethereum: 1, solana: 1}));
    assert.deepEqual(events, ["accounts", secondSolanaKey, "chain", "network"]);
});

test("nested same-provider snapshots suppress obsolete remaining notifications", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot());
    const events = [];
    h.window.ethereum.on("accountsChanged", () => {
        events.push("accounts");
        publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, chainId: "0x3", ethereum: 2}));
    });
    h.window.ethereum.on("chainChanged", chain => events.push(chain));
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, chainId: "0x2", ethereum: 1}));
    assert.deepEqual(events, ["accounts", "0x3"]);
});

test("Ethereum callbacks see disconnected Solana and may initiate its reconnect", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 1, solana: 1}));
    let connecting;
    h.window.ethereum.on("accountsChanged", () => {
        assert.equal(h.window.solana.publicKey, null);
        connecting = h.window.solana.connect();
    });
    publishSnapshot(h, pageSnapshot({ethereum: 2, solana: 2}));
    assert.ok(connecting);
    const request = pageMessages(h, "request", "solana").at(-1).message;
    dispatchProviderResponse(h, {id: request.id, provider: "solana", name: "connect", state: pageSnapshot({publicKey: firstSolanaKey, ethereum: 2, solana: 3}), result: {publicKey: firstSolanaKey}});
    assert.equal((await connecting).publicKey.toString(), firstSolanaKey);
});

test("replacement keeps public identities and establishes a fresh lower revision baseline", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({address: firstEthereumAddress, publicKey: firstSolanaKey, ethereum: 8, solana: 9}));
    const ethereum = h.window.ethereum;
    const solana = h.window.solana;
    h.evaluate();
    publishSnapshot(h, pageSnapshot({address: secondEthereumAddress, publicKey: secondSolanaKey, ethereum: 0, solana: 0}));
    assert.equal(h.window.ethereum, ethereum);
    assert.equal(h.window.solana, solana);
    assert.equal(ethereum.selectedAddress, secondEthereumAddress);
    assert.equal(solana.publicKey.toString(), secondSolanaKey);
    assert.equal(h.window.bigWalletInpageStableFacadeRecord.snapshots().ethereum.nativeRevision, 0);
});

test("committed chain terminal settles null without rolling back a newer network", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot());
    const pending = h.window.ethereum.request({method: "wallet_switchEthereumChain", params: [{chainId: "0x2"}]});
    const request = pageMessages(h, "request", "ethereum").at(-1).message;
    publishSnapshot(h, pageSnapshot({chainId: "0x3", ethereum: 2}));
    dispatchProviderResponse(h, {id: request.id, provider: "ethereum", name: request.name, result: null, approvalCommitted: true, state: pageSnapshot({chainId: "0x2", ethereum: 1})});
    assert.equal(await pending, null);
    assert.equal(h.window.ethereum.chainId, "0x3");
});


test("bootstrap failure rejects work and recovers the same providers", async () => {
    const harness = inpageHarness();
    const ethereumProvider = harness.window.ethereum;
    const solanaProvider = harness.window.solana;
    const wallet = harness.registeredWallets[0];
    const generation = harness.window.bigWalletInpageProviderGenerationToken;
    const bootstrapFailure = error => error.code === 4900 &&
        error.message === "Failed to communicate with Big Wallet";
    const ethereumConnects = [];
    const solanaConnects = [];
    const accountChanges = [];
    let reentrantConnect;
    ethereumProvider.on("connect", value => ethereumConnects.push(value));
    solanaProvider.on("connect", value => {
        solanaConnects.push({value, connected: solanaProvider.isConnected});
        if (!reentrantConnect) { reentrantConnect = solanaProvider.connect(); }
    });
    wallet.features["standard:events"].on("change", value => {
        accountChanges.push(value);
    });
    const ethereum = ethereumProvider.request({method: "eth_requestAccounts"});
    const solana = solanaProvider.connect();
    let ethereumSettled = false;
    void ethereum.catch(() => { ethereumSettled = true; });

    harness.dispatch({
        generation: "stale-generation",
        kind: "configurationError",
    });
    await Promise.resolve();
    assert.equal(ethereumSettled, false);

    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    await assert.rejects(ethereum, bootstrapFailure);
    await assert.rejects(solana, bootstrapFailure);
    await assert.rejects(
        ethereumProvider.request({method: "eth_chainId"}),
        bootstrapFailure
    );
    await assert.rejects(solanaProvider.connect(), bootstrapFailure);
    const disconnect = solanaProvider.disconnect();
    assert.equal(typeof disconnect.then, "function");
    await assert.rejects(disconnect, bootstrapFailure);
    assert.equal(ethereumProvider.isConnected(), false);
    assert.equal(solanaProvider.isConnected, false);

    dispatchConfigurations(harness, {
        address: firstEthereumAddress,
        publicKey: firstSolanaKey,
    });
    assert.equal(harness.window.ethereum, ethereumProvider);
    assert.equal(harness.window.solana, solanaProvider);
    assert.equal(harness.registeredWallets[0], wallet);
    assert.equal(harness.window.bigWalletInpageProviderGenerationToken, generation);
    assert.equal(ethereumProvider.isConnected(), true);
    assert.equal(solanaProvider.isConnected, true);
    assert.equal(ethereumConnects.length, 1);
    assert.equal(solanaConnects.length, 1);
    assert.equal(solanaConnects[0].connected, true);
    completeSolanaConnect(harness, reentrantConnect);
    assert.equal((await reentrantConnect).publicKey.toString(), firstSolanaKey);
    assert.equal(accountChanges.length, 1);
    assert.equal(wallet.accounts[0].address, firstSolanaKey);
    assert.deepEqual(normalized(await ethereumProvider.request({
        method: "eth_accounts",
    })), [firstEthereumAddress]);
    assert.equal((await nativeSolanaConnect(harness, solanaProvider)).publicKey.toString(), firstSolanaKey);
    assert.equal(pageMessages(harness, "request").length, 2);

    const ethereumSigning = ethereumProvider.request({
        method: "personal_sign",
        params: ["0x1234", firstEthereumAddress],
    });
    const solanaSigning = solanaProvider.signMessage(new Uint8Array([1]));
    const ethereumRequest = pageMessages(harness, "request", "ethereum")[0].message;
    const solanaRequest = pageMessages(harness, "request", "solana").at(-1).message;
    assert.ok(ethereumRequest.id > 1);
    assert.ok(solanaRequest.id > 2);
    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    assert.equal(ethereumProvider.isConnected(), true);
    assert.equal(solanaProvider.isConnected, true);
    dispatchProviderResponse(harness, {
        id: ethereumRequest.id,
        provider: "ethereum",
        name: "signPersonalMessage",
        result: "0xsigned"
    });
    dispatchProviderResponse(harness, {
        id: solanaRequest.id,
        provider: "solana",
        name: "signMessage",
        result: validSignature
    });
    assert.equal(await ethereumSigning, "0xsigned");
    assert.equal((await solanaSigning).signature.length, 64);
    await assert.rejects(
        ethereum,
        error => error.code === 4900
    );
    await assert.rejects(solana, error => error.code === 4900);
});

test("bootstrap recovery reconnects copied connections without revoking accounts", async () => {
    const harness = inpageHarness();
    const ethereum = harness.window.ethereum;
    const solana = harness.window.solana;
    const wallet = harness.registeredWallets[0];
    const ethereumEvents = [];
    const solanaEvents = [];
    const accountChanges = [];
    for (const event of ["connect", "disconnect"]) {
        ethereum.on(event, () => {
            ethereumEvents.push([event, ethereum.isConnected()]);
        });
        solana.on(event, () => {
            solanaEvents.push([event, solana.isConnected]);
        });
    }
    const configuration = {
        address: "0x1234",
        publicKey: firstSolanaKey,
        solanaRevision: 5,
    };
    dispatchConfigurations(harness, configuration);
    harness.runTimers();
    const account = wallet.accounts[0];
    const snapshots = () => harness.window.bigWalletInpageStableFacadeRecord.snapshots();
    ethereum.on("accountsChanged", value => accountChanges.push(value));
    solana.on("accountChanged", value => accountChanges.push(value));
    wallet.features["standard:events"].on("change", value => accountChanges.push(value));

    harness.evaluate();
    const generation = harness.window.bigWalletInpageProviderGenerationToken;
    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    harness.runTimers();
    const failed = snapshots();
    assert.equal(failed.ethereum.isConnected, false);
    assert.equal(failed.solana.isConnected, false);
    assert.deepEqual(ethereumEvents, [["connect", true], ["disconnect", false]]);
    assert.deepEqual(solanaEvents, [["connect", true], ["disconnect", false]]);
    assert.equal(ethereum.selectedAddress, configuration.address);
    assert.equal(solana.publicKey.toString(), firstSolanaKey);
    assert.equal(wallet.accounts[0], account);
    for (const provider of ["ethereum", "solana"]) {
        assert.equal(failed[provider].nativeRevision, null);
    }
    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    dispatchConfigurations(harness, configuration);
    harness.runTimers();
    assert.equal(harness.window.ethereum, ethereum);
    assert.equal(harness.window.solana, solana);
    assert.equal(harness.registeredWallets[0], wallet);
    assert.equal(harness.window.bigWalletInpageProviderGenerationToken, generation);
    assert.deepEqual(ethereumEvents, [
        ["connect", true], ["disconnect", false], ["connect", true],
    ]);
    assert.deepEqual(solanaEvents, ethereumEvents);
    assert.equal(snapshots().solana.isConnected, true);
    assert.equal(wallet.accounts[0], account);
    assert.deepEqual(accountChanges, []);
    assert.deepEqual(normalized(await ethereum.request({method: "eth_accounts"})), ["0x1234"]);
    assert.equal((await nativeSolanaConnect(harness, solana)).publicKey.toString(), firstSolanaKey);

    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    dispatchConfigurations(harness, configuration);
    harness.runTimers();
    assert.equal(ethereumEvents.length, 3);
    assert.equal(solanaEvents.length, 4);
    assert.deepEqual(accountChanges, []);
});

test("bootstrap errors ignore a throwing inherited Error serializer", async () => {
    const harness = inpageHarness({
        beforeEvaluate(_window, context) {
            vm.runInContext(`Error.prototype.toJSON = function () {
                throw new Error("inherited Error serializer invoked");
            };`, context);
        },
    });
    const ethereum = harness.window.ethereum.request({method: "eth_chainId"});
    const solana = harness.window.solana.connect();
    harness.dispatch({kind: "response", response: {kind: "configurationError", error: {code: 4900, message: "Failed to communicate with Big Wallet"}}});
    const isBootstrapFailure = error => error.code === 4900 &&
        error.message === "Failed to communicate with Big Wallet";
    await assert.rejects(ethereum, isBootstrapFailure);
    await assert.rejects(solana, isBootstrapFailure);
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    assert.equal(await harness.window.ethereum.request({method: "eth_chainId"}), "0x1");
    assert.equal((await nativeSolanaConnect(harness)).publicKey.toString(), firstSolanaKey);
});

test("inpage delivers one authoritative connect to early and late listeners", () => {
    const earlyHarness = inpageHarness();
    const earlyDirect = [];
    const earlyFacade = [];
    earlyHarness.window.ethereum.on("connect", value => {
        earlyDirect.push(normalized(value));
    });
    earlyHarness.window.bigWalletInpageStableFacadeRecord.eip6963.provider.on(
        "connect",
        value => earlyFacade.push(normalized(value))
    );
    dispatchConfigurations(earlyHarness, {chainId: "0x2"});
    earlyHarness.runTimers();
    assert.deepEqual(earlyDirect, [{chainId: "0x2"}]);
    assert.deepEqual(earlyFacade, [{chainId: "0x2"}]);

    const lateHarness = inpageHarness();
    dispatchConfigurations(lateHarness, {chainId: "0x3"});
    const lateDirect = [];
    const lateFacade = [];
    assert.equal(
        lateHarness.window.ethereum,
        lateHarness.window.bigWalletInpageStableFacadeRecord.eip6963.provider
    );
    lateHarness.window.ethereum.on("connect", value => {
        lateDirect.push(normalized(value));
    });
    lateHarness.runTimers();
    assert.deepEqual(lateDirect, [{chainId: "0x3"}]);
    assert.deepEqual(lateFacade, []);

    lateHarness.window.ethereum.on("connect", value => {
        lateDirect.push(["later", normalized(value)]);
    });
    lateHarness.window.bigWalletInpageStableFacadeRecord.eip6963.provider.on(
        "connect",
        value => {
        lateFacade.push(["later", normalized(value)]);
        }
    );
    lateHarness.runTimers();
    assert.deepEqual(lateDirect, [{chainId: "0x3"}]);
    assert.deepEqual(lateFacade, []);
});

test("public connect emits do not consume the stable facade replay", () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {chainId: "0x5"});
    const facade = harness.window.bigWalletInpageStableFacadeRecord
        .eip6963.provider;
    const connects = [];
    harness.window.ethereum.removeAllListeners("connect");
    facade.once("connect", value => connects.push(normalized(value)));
    assert.equal(facade.emit("connect", {chainId: "0x998"}), false);
    let spoofed = false;
    harness.window.ethereum.prependListener("connect", value => {
        if (!spoofed && value.chainId === "0x5") {
            spoofed = true;
            harness.window.ethereum.emit("connect", {chainId: "0x999"});
        }
    });

    harness.runTimers();

    assert.deepEqual(connects, [{chainId: "0x5"}]);
    facade.prependListener("connect", value => {
        connects.push(["later", normalized(value)]);
    });
    harness.runTimers();
    assert.deepEqual(connects, [{chainId: "0x5"}]);
});

test("inpage rejects missing and ambiguous terminals and bounds bridge arrays", async () => {
    const harness = inpageHarness();
    const queued = harness.window.ethereum.request({method: "eth_chainId"});
    harness.dispatch({
        kind: "response",
        response: {kind: "configuration", state: new Array(65).fill({chainId: "0x2"})},
    });
    assert.equal(pageMessages(harness, "rpc").length, 0);
    dispatchConfigurations(harness, {chainId: "0x2"});
    assert.equal(await queued, "0x2");

    for (const terminal of [
        {},
        {result: "value", results: ["other"]},
    ]) {
        const request = harness.window.ethereum.request({
            method: "eth_sendTransaction",
            params: [{value: "0x1"}],
        });
        const message = pageMessages(harness, "request", "ethereum").at(-1);
        dispatchProviderResponse(harness, {
        id: message.message.id,
        name: message.message.name,
        provider: "ethereum",
        ...terminal
    });
        await assert.rejects(request, error => error.code === -32603);
    }

    const malformedConfiguration = harness.window.ethereum.request({
        method: "eth_sendTransaction",
        params: [{value: "0x1"}],
    });
    const malformedMessage = pageMessages(
        harness,
        "request",
        "ethereum"
    ).at(-1);
    harness.dispatch({
        id: malformedMessage.message.id,
        kind: "response",
        response: terminalResponse({id: malformedMessage.message.id,
            state: {ethereum: null, solana: null},
            name: malformedMessage.message.name,
            provider: "ethereum",
            result: "0xhash"}),
    });
    await assert.rejects(
        malformedConfiguration,
        error => error.code === -32603
    );
});

test("inpage configuration descriptor reentry preserves the newer configuration", () => {
    for (const surface of ["state", "address"]) {
        const harness = inpageHarness();
        const newerAddress = "0x0000000000000000000000000000000000000003";
        const staleAddress = "0x0000000000000000000000000000000000000002";
        let reentered = false;
        const trap = (target, name) => {
            if (name === surface && !reentered) {
                reentered = true;
                dispatchConfigurations(harness, {address: newerAddress, chainId: "0x3"});
            }
            return Reflect.getOwnPropertyDescriptor(target, name);
        };
        const ethereum = {address: staleAddress, chainId: "0x2"};
        let response = {kind: "configuration", state: {
            ethereum: surface === "address" ? new Proxy(ethereum, {getOwnPropertyDescriptor: trap}) : ethereum,
            solana: null, revisions: {ethereum: 0, solana: 0},
        }};
        if (surface === "state") { response = new Proxy(response, {getOwnPropertyDescriptor: trap}); }
        harness.dispatch({kind: "response", response});
        assert.equal(reentered, true);
        assert.equal(harness.window.ethereum.selectedAddress, newerAddress);
        assert.equal(harness.window.ethereum.chainId, "0x3");
    }
});

test("Solana configuration ignores public key overrides and preserves wrapper replacement", async () => {
    for (const behavior of ["mutate", "throw"]) {
        const harness = inpageHarness();
        dispatchConfigurations(harness, {publicKey: firstSolanaKey});
        const provider = harness.window.solana;
        const wallet = harness.registeredWallets[0];
        const account = wallet.accounts[0];
        const firstKey = provider.publicKey;
        const events = [];
        provider.on("accountChanged", key => events.push(key));
        const reads = overrideProviderPublicKey(firstKey, behavior);

        dispatchConfigurations(harness, {
            publicKey: firstSolanaKey,
            solanaRevision: 2,
        });
        const refreshedKey = provider.publicKey;
        assert.notEqual(refreshedKey, firstKey);
        assert.equal(refreshedKey.toString(), firstSolanaKey);
        assert.equal((await nativeSolanaConnect(harness, provider)).publicKey, refreshedKey);
        assert.equal(wallet.accounts[0], account);
        assert.deepEqual(events, []);
        assert.equal(reads(), 0);

        dispatchConfigurations(harness, {
            publicKey: secondSolanaKey,
            solanaRevision: 3,
        });
        assert.notEqual(provider.publicKey, refreshedKey);
        assert.equal(provider.publicKey.toString(), secondSolanaKey);
        assert.equal(events.length, 1);
        assert.equal(events[0], provider.publicKey);
        assert.notEqual(wallet.accounts[0], account);
        assert.equal(wallet.accounts[0].address, secondSolanaKey);
    }
});

test("Solana clearing authorization does not read the public key wrapper", async () => {
    for (const behavior of ["mutate", "throw"]) {
        for (const trigger of ["configuration", "external", "response", "retirement"]) {
            const harness = connectedSolanaHarness();
            const reads = overrideProviderPublicKey(harness.provider.publicKey, behavior);
            const events = [];
            harness.standardProvider.on("accountChanged", key => events.push(["accountChanged", key]));
            harness.standardProvider.on("disconnect", () => events.push(["disconnect"]));
            if (trigger === "configuration") {
                applySolanaConfiguration(harness, {nativeRevision: 2});
            } else if (trigger === "external") {
                applySolanaConfiguration(harness);
            } else if (trigger === "retirement") {
                harness.Solana.retire(harness.provider);
            } else {
                const disconnecting = harness.provider.disconnect();
                applySolanaConfiguration(harness);
                harness.applyDecodedEnvelope(harness.provider, {
                    id: harness.disconnects[0].id,
                    kind: "result",
                    name: "disconnect",
                    result: true,
                });
                await disconnecting;
            }
            assert.equal(reads(), 0);
            assert.equal(harness.provider.publicKey, null);
            assert.equal(harness.provider.isConnected, false);

            assert.equal(harness.Solana.snapshot(harness.provider).publicKey, null);
            assert.deepEqual(normalized(harness.wallet.accounts), []);
            assert.deepEqual(events, [["accountChanged", null], ["disconnect"]]);
        }
    }
});

test("Solana accepted connections preserve public wrapper identity", async () => {
    const harness = solanaHarness();
    applySolanaConfiguration(harness);
    const events = [];
    harness.standardProvider.on("connect", key => events.push(["connect", key]));
    harness.standardProvider.on("accountChanged", key => events.push(["accountChanged", key]));
    const connecting = harness.provider.connect();
    grantSolana(harness, harness.requests.at(-1).id, firstSolanaKey);
    const {publicKey: key} = await connecting;
    assert.equal(harness.provider.publicKey, key);
    assert.equal(harness.standardProvider.publicKey, key);
    assert.equal((await nativeSolanaConnect(harness)).publicKey, key);
    assert.deepEqual(events, [["accountChanged", key], ["connect", key], ["connect", key]]);
    assert.equal(key.toString(), firstSolanaKey);
    assert.equal(key.toBase58(), firstSolanaKey);
    assert.equal(key.toJSON(), firstSolanaKey);
    assert.equal(key.equals(publicKey()), true);
    assert.deepEqual(Array.from(key.toBytes()), new Array(32).fill(0));
    assert.deepEqual(Array.from(key.toBuffer()), new Array(32).fill(0));
    assert.equal(Object.isFrozen(key), false);
    key.stringValue = secondSolanaKey;
    assert.equal(key.toString(), secondSolanaKey);
    assert.equal(harness.Solana.snapshot(harness.provider).publicKey, firstSolanaKey);
});

test("Solana facade snapshots and reinjection retain canonical identity after wrapper mutation", () => {
    for (const behavior of ["mutate", "throw"]) {
        const harness = inpageHarness();
        dispatchConfigurations(harness, {
            publicKey: firstSolanaKey,
        });
        const record = harness.window.bigWalletInpageStableFacadeRecord;
        const before = normalized(record.snapshots().solana);
        const provider = harness.window.solana;
        const account = record.wallet.accounts[0];
        const key = provider.publicKey;
        const reads = overrideProviderPublicKey(key, behavior);
        assert.deepEqual(normalized(record.snapshots().solana), before);

        harness.evaluate();

        assert.equal(harness.window.solana, provider);
        assert.equal(harness.window.bigWalletInpageStableFacadeRecord, record);
        assert.notEqual(provider.publicKey, key);
        assert.equal(provider.publicKey.toString(), firstSolanaKey);
        assert.equal(record.wallet.accounts[0], account);
        assert.deepEqual(normalized(record.snapshots().solana), {...before, nativeRevision: null});
        assert.equal(reads(), 0);
    }
});

test("invalid nested ingress cannot suppress a valid outer configuration", () => {
    const harness = inpageHarness();
    let didReenter = false;
    const response = new Proxy({
        kind: "configuration", state: {
            ethereum: {address: "", chainId: "0x2"},
            solana: null, revisions: {ethereum: 0, solana: 0},
        },
    }, {
        getOwnPropertyDescriptor(target, name) {
            if (name === "state" && !didReenter) {
                didReenter = true;
                harness.dispatch({
                    generation: "stale-generation",
                    kind: "response",
                    response: {kind: "configuration", state: configurationSnapshot([], undefined)},
                });
                harness.dispatch({kind: "invalid", response: terminalResponse({id: undefined})});
                harness.dispatch({
                    kind: "response",
                    response: {kind: "configuration", state: configurationSnapshot([{
                            chainId: 2,
                            provider: "ethereum",
                            address: "",
                        }], undefined)},
                });
                const throwingResponse = new Proxy({
                    kind: "configuration", state: {ethereum: null, solana: null, revisions: {ethereum: 0, solana: 0}},
                }, {
                    getOwnPropertyDescriptor(nestedTarget, nestedName) {
                        if (nestedName === "state") {
                            throw new Error("invalid nested response");
                        }
                        return Reflect.getOwnPropertyDescriptor(
                            nestedTarget,
                            nestedName
                        );
                    },
                });
                harness.dispatch({
                    kind: "response",
                    response: throwingResponse,
                });
            }
            return Reflect.getOwnPropertyDescriptor(target, name);
        },
    });
    harness.dispatch({kind: "response", response});
    assert.equal(harness.window.ethereum.chainId, "0x2");
});

test("reentrant terminal ingress settles without overwriting newer chain state", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {chainId: "0x1"});
    const request = harness.window.ethereum.request({
        method: "wallet_switchEthereumChain",
        params: [{chainId: "0x2"}],
    });
    const message = pageMessages(harness, "request", "ethereum").at(-1);
    let didReenter = false;
    const response = new Proxy(terminalResponse({
        id: message.message.id, name: message.message.name,
        provider: "ethereum", result: null,
    }), {
        getOwnPropertyDescriptor(target, name) {
            if (name === "result" && !didReenter) {
                didReenter = true;
                dispatchConfigurations(harness, {chainId: "0x3"});
            }
            return Reflect.getOwnPropertyDescriptor(target, name);
        },
    });
    harness.dispatch({
        id: message.message.id,
        kind: "response",
        response,
    });
    assert.equal(await request, null);
    assert.equal(harness.window.ethereum.chainId, "0x3");
});

test("terminal ingress settles when shallow validation observes newer state", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {chainId: "0x1"});
    const request = harness.window.ethereum.request({
        method: "wallet_switchEthereumChain",
        params: [{chainId: "0x2"}],
    });
    const message = pageMessages(harness, "request", "ethereum").at(-1);
    const terminal = terminalResponse({
        id: message.message.id, name: message.message.name,
        provider: "ethereum", result: null,
    });
    let reentered = false;
    const envelope = new Proxy({
        direction: "big-wallet-content-v1",
        id: message.message.id,
        kind: "response",
        providerGeneration:
            harness.window.bigWalletInpageProviderGenerationToken,
        response: terminal,
    }, {
        getOwnPropertyDescriptor(target, name) {
            if (name === "response" && !reentered) {
                reentered = true;
                dispatchConfigurations(harness, {chainId: "0x3"});
            }
            return Reflect.getOwnPropertyDescriptor(target, name);
        },
    });
    harness.window.bigWalletInpageContentBridgeHandler({
        data: envelope,
        source: harness.window,
    });
    assert.equal(await request, null);
    assert.equal(harness.window.ethereum.chainId, "0x3");
});

test("inpage rejects direct and RPC response ID mismatches", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness);
    const direct = harness.window.ethereum.request({
        method: "eth_sendTransaction",
        params: [{value: "0x1"}],
    });
    const directMessage = pageMessages(harness, "request", "ethereum").at(-1);
    harness.dispatch({
        id: directMessage.message.id,
        kind: "response",
        response: terminalResponse({id: directMessage.message.id + 1,
            name: directMessage.message.name,
            provider: "ethereum",
            result: "wrong"}),
    });
    await assert.rejects(direct, error => error.code === -32603);

    const rpc = harness.window.ethereum.request({
        method: "eth_blockNumber",
        params: [],
    });
    const rpcMessage = pageMessages(harness, "rpc").at(-1);
    harness.dispatch({
        id: rpcMessage.message.id,
        kind: "rpc",
        response: terminalResponse({provider: "ethereum", name: null,
            id: rpcMessage.message.id + 1,
            result: "wrong"}),
    });
    await assert.rejects(rpc, error => error.code === -32603);
});

test("the RPC route cannot deliver provider configuration or configuration failures", async () => {
    const address = "0x0000000000000000000000000000000000000001";
    const injectedAddress = "0x0000000000000000000000000000000000000002";
    for (const kind of ["result", "error", "configuration", "configurationError"]) {
        const harness = inpageHarness();
        dispatchConfigurations(harness, {address, publicKey: firstSolanaKey});
        const changes = [];
        harness.window.ethereum.on("accountsChanged", value => changes.push(value));
        harness.window.ethereum.on("chainChanged", value => changes.push(value));
        harness.window.solana.on("accountChanged", value => changes.push(value));
        const outcome = harness.window.ethereum.request({method: "eth_blockNumber"})
            .then(result => ({result}), error => ({error}));
        const id = pageMessages(harness, "rpc").at(-1).message.id;
        const state = {
            revisions: {ethereum: 99, solana: 99},
            ethereum: {address: injectedAddress, chainId: "0x2"},
            solana: {publicKey: secondSolanaKey},
        };
        const error = {code: 4900, message: "Injected configuration failure"};
        const response = kind === "configuration" ? {kind, state}
            : kind === "configurationError" ? {kind, error}
                : terminalResponse({id, provider: "ethereum", name: null, state,
                    ...(kind === "result" ? {result: "0x10"} : {error})});

        harness.dispatch({kind: "rpc", id, response});

        assert.equal(harness.window.ethereum.selectedAddress, address);
        assert.equal(harness.window.ethereum.chainId, "0x1");
        assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
        assert.deepEqual(changes, []);
        assert.equal((await outcome).error.code, -32603);
    }
});

test("RPC errors cannot revoke the page wallet through authorization metadata", async () => {
    const harness = inpageHarness();
    const address = "0x0000000000000000000000000000000000000001";
    dispatchConfigurations(harness, {address, publicKey: firstSolanaKey});
    const pending = harness.window.ethereum.request({method: "eth_blockNumber"});
    const id = pageMessages(harness, "rpc").at(-1).message.id;
    harness.dispatch({kind: "rpc", id, response: terminalResponse({
        id, provider: "ethereum", name: null, authorizationFailure: true,
        error: {code: 4100, message: "RPC denied", data: {reason: "endpoint"}},
    })});
    await assert.rejects(pending, error => error.code === -32603);
    assert.equal(harness.window.ethereum.selectedAddress, address);
    assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
});

test("inpage derives terminal ownership from provider-distinct wire IDs", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const ethereum = harness.window.ethereum.request({
        method: "eth_sendTransaction",
        params: [{value: "0x1"}],
    });
    const solana = harness.window.solana.signMessage(new Uint8Array([1]));
    const ethereumMessage = pageMessages(
        harness,
        "request",
        "ethereum"
    ).at(-1);
    const solanaMessage = pageMessages(harness, "request", "solana").at(-1);
    assert.equal(ethereumMessage.message.id % 2, 1);
    assert.equal(solanaMessage.message.id % 2, 0);
    dispatchProviderResponse(harness, {
        id: ethereumMessage.message.id,
        name: ethereumMessage.message.name,
        provider: "solana",
        result: validSignature
    });
    await assert.rejects(ethereum, error => error.code === -32603);
    let solanaSettled = false;
    solana.finally(() => { solanaSettled = true; });
    await Promise.resolve();
    assert.equal(solanaSettled, false);
    dispatchProviderResponse(harness, {
        id: solanaMessage.message.id,
        name: solanaMessage.message.name,
        provider: "solana",
        result: validSignature
    });
    assert.equal((await solana).signature.length, 64);

    const wrongKind = harness.window.solana.signMessage(new Uint8Array([2]));
    const wrongKindMessage = pageMessages(
        harness,
        "request",
        "solana"
    ).at(-1);
    harness.dispatch({
        id: wrongKindMessage.message.id,
        kind: "rpc",
        response: terminalResponse({provider: "ethereum", name: null,
            id: wrongKindMessage.message.id,
            result: "wrong"}),
    });
    await assert.rejects(wrongKind, error => error.code === -32603);
});

test("Solana unauthorized response changes accounts only through its authoritative snapshot", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({publicKey: firstSolanaKey, solana: 1}));
    const pending = h.window.solana.signMessage(new Uint8Array([1]));
    const id = pageMessages(h, "request", "solana").at(-1).message.id;
    dispatchProviderResponse(h, {id, provider: "solana", name: "signMessage", error: {code: 4100, message: "Unauthorized"}, state: pageSnapshot({solana: 2})});
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(h.window.solana.publicKey, null);
    assert.equal(h.window.bigWalletInpageStableFacadeRecord.snapshots().solana.nativeRevision, 2);
});

test("Solana 4100 without an account marker leaves authorization intact", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const request = harness.window.solana.signMessage(new Uint8Array([1]));
    const message = pageMessages(harness, "request", "solana").at(-1);
    dispatchProviderResponse(harness, {
        error: {code: 4100, message: "Authorization changed while the request was pending"},
        id: message.message.id,
        name: message.message.name,
        provider: "solana"
    });

    await assert.rejects(request, error => error.code === 4100);
    assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
    assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
});

test("a newer null Solana snapshot disconnects without an outbound request", () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({publicKey: firstSolanaKey, solana: 1}));
    const count = h.postedMessages.length;
    publishSnapshot(h, pageSnapshot({solana: 2}));
    assert.equal(h.window.solana.publicKey, null);
    assert.equal(h.window.solana.isConnected, false);
    assert.equal(h.postedMessages.length, count);
});

test("Solana omission makes a copied loading provider ready", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    harness.evaluate();
    const requestCount = pageMessages(harness, "request", "solana").length;
    const signing = harness.window.solana.signMessage(new Uint8Array([1]));
    const rejected = assert.rejects(signing, error => error.code === 4100);
    assert.equal(
        pageMessages(harness, "request", "solana").length,
        requestCount
    );
    harness.dispatch({
        kind: "response",
        response: {kind: "configuration", state: configurationSnapshot([{
                chainId: "0x1",
                provider: "ethereum",
                address: "",
            }], undefined)},
    });
    await rejected;
    assert.equal(harness.window.solana.didGetLatestConfiguration, true);
    assert.equal(harness.window.solana.publicKey, null);
});

test("same-key Solana regrant survives a late unauthorized response snapshot", async () => {
    const h = inpageHarness();
    publishSnapshot(h, pageSnapshot({publicKey: firstSolanaKey, solana: 1}));
    const pending = h.window.solana.signMessage(new Uint8Array([1]));
    const id = pageMessages(h, "request", "solana").at(-1).message.id;
    publishSnapshot(h, pageSnapshot({solana: 2}));
    publishSnapshot(h, pageSnapshot({publicKey: firstSolanaKey, solana: 3}));
    dispatchProviderResponse(h, {id, provider: "solana", name: "signMessage", error: {code: 4100, message: "Old authorization"}, state: pageSnapshot({solana: 2})});
    await assert.rejects(pending, error => error.code === 4100);
    assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
});

test("missing, extra, and malformed configuration entries are ignored atomically", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const before = normalized(harness.window.bigWalletInpageStableFacadeRecord.snapshots());
    const state = {
        ethereum: {address: "", chainId: "0x2"},
        solana: {publicKey: secondSolanaKey},
        revisions: {ethereum: 1, solana: 2},
    };
    const missing = {...state};
    delete missing.solana;
    const invalidStates = [
        missing, {...state, extraProvider: null}, [state.ethereum, state.solana],
        {...state, ethereum: {...state.ethereum, address: []}},
        {...state, solana: {...state.solana, publicKey: "invalid-public-key"}},
        ...[2, "0X1", "0xA", "0x01"].map(chainId => ({...state, ethereum: {...state.ethereum, chainId}})),
    ];
    for (const state of invalidStates) {
        harness.dispatch({kind: "response", response: {kind: "configuration", state}});
    }
    assert.equal(harness.window.solana.publicKey.toString(), firstSolanaKey);
    assert.deepEqual(normalized(harness.window.bigWalletInpageStableFacadeRecord.snapshots()), before);
    assert.equal(await harness.window.ethereum.request({method: "eth_chainId"}), "0x1");
});

test("Solana ingress preserves canonical error data and signature metadata", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    for (const data of [{reason: "denied"}, {signature: validSignature}]) {
        const request = harness.window.solana.signMessage(new Uint8Array([1]));
        const message = pageMessages(harness, "request", "solana").at(-1);
        dispatchProviderResponse(harness, {
            error: {code: 4001, message: "Denied", data}, id: message.message.id,
            name: message.message.name, provider: "solana",
        });
        await assert.rejects(request, error => {
            assert.equal(error.code, 4001);
            assert.deepEqual(normalized(error.data), data);
            return true;
        });
    }
});

test("reinjection ignores a forged exact public facade alias", async () => {
    const harness = inpageHarness();
    const stableRecord = harness.window.bigWalletInpageStableFacadeRecord;
    const eipProvider = stableRecord.eip6963.provider;
    const wallet = stableRecord.wallet;
    const forgedHarness = facadeHarness();
    const forged = forgedHarness.exports.createStableFacadeRecord({
        uuid: "00000000-0000-4000-8000-000000000099",
    });
    harness.window.bigWalletInpageStableFacadeRecord = forged;
    const oldEthereum = harness.window.ethereum;
    const queued = oldEthereum.request({method: "eth_chainId"});
    harness.evaluate();
    await assert.rejects(queued, error => error.code === 4900);
    assert.equal(
        harness.window.bigWalletInpageStableFacadeRecord,
        stableRecord
    );
    assert.equal(stableRecord.eip6963.provider, eipProvider);
    assert.equal(stableRecord.wallet, wallet);
    assert.equal(harness.window.ethereum, oldEthereum);
    const anchor = Object.getOwnPropertyDescriptor(
        harness.window,
        "bigWalletInpageStableFacadeAnchorV1"
    );
    assert.equal(anchor.configurable, false);
    assert.equal(anchor.enumerable, false);
    assert.equal(anchor.writable, false);
});

test("Ethereum revocation queued during reinjection cannot revoke a replacement account", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {address: firstEthereumAddress, ethereumRevision: 4});
    let pending;
    harness.window.addEventListener("ethereum#initialized", () => {
        pending = harness.window.ethereum.request({
            method: "wallet_revokePermissions", params: [{eth_accounts: {}}],
        });
    });
    harness.evaluate();
    const rejected = assert.rejects(pending, {code: 4100});
    assert.equal(pageMessages(harness, "disconnect", "ethereum").length, 0);
    dispatchConfigurations(harness, {address: secondEthereumAddress, ethereumRevision: 0});
    await rejected;
    assert.equal(pageMessages(harness, "disconnect", "ethereum").length, 0);
    assert.equal(harness.window.ethereum.selectedAddress, secondEthereumAddress);
});

test("Ethereum revocation preserves a known disconnected baseline across reinjection", async () => {
    for (const reinjections of [1, 2]) {
        for (const batch of [false, true]) {
            const harness = inpageHarness();
            dispatchConfigurations(harness, {address: "", ethereumRevision: 4});
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const payload = {id: 17, jsonrpc: "2.0", method: "wallet_revokePermissions", params: [{eth_accounts: {}}]};
            const pending = batch
                ? new Promise(resolve => harness.window.ethereum.sendAsync([payload], (error, results) =>
                    resolve({error: error ?? results?.[0]?.error, result: results?.[0]?.result})))
                : harness.window.ethereum.request(payload).then(result => ({result}), error => ({error}));
            assert.equal(pageMessages(harness, "disconnect", "ethereum").length, 0);

            dispatchConfigurations(harness, {address: secondEthereumAddress, ethereumRevision: 0});
            const requests = pageMessages(harness, "disconnect", "ethereum");
            for (const request of requests) {
                dispatchProviderResponse(harness, {
                    id: request.message.id, provider: "ethereum", name: "revokePermissions", result: null,
                });
            }
            const outcome = await pending;

            assert.equal(outcome.error?.code, 4100);
            assert.equal(requests.length, 0);
            assert.equal(harness.window.ethereum.selectedAddress, secondEthereumAddress);
        }
    }
});

test("Ethereum revocation queued during reinjection can revoke unchanged authorization", async () => {
    for (const address of [firstEthereumAddress, ""]) {
        for (const reinjections of [1, 2]) {
            const harness = inpageHarness();
            dispatchConfigurations(harness, {address, ethereumRevision: 4});
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.ethereum.request({
                method: "wallet_revokePermissions", params: [{eth_accounts: {}}],
            });
            assert.equal(pageMessages(harness, "disconnect", "ethereum").length, 0);
            dispatchConfigurations(harness, {address, ethereumRevision: 0});
            const [request] = pageMessages(harness, "disconnect", "ethereum");
            assert.equal(request.observedRevision, 0);
            dispatchConfigurations(harness, {ethereumRevision: 1});
            dispatchProviderResponse(harness, {
                id: request.message.id, provider: "ethereum", name: "revokePermissions", result: null,
            });
            assert.equal(await pending, null);
            assert.equal(harness.window.ethereum.selectedAddress, null);
        }
    }
});

test("Ethereum revocation before the first configuration uses the loaded authorization", async () => {
    for (const address of [firstEthereumAddress, ""]) {
        for (const reinjections of [0, 1, 2]) {
            const harness = inpageHarness();
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.ethereum.request({
                method: "wallet_revokePermissions", params: [{eth_accounts: {}}],
            });
            assert.equal(pageMessages(harness, "disconnect", "ethereum").length, 0);
            dispatchConfigurations(harness, {address, ethereumRevision: 4});
            const [request] = pageMessages(harness, "disconnect", "ethereum");
            assert.equal(request.observedRevision, 4);
            dispatchConfigurations(harness, {ethereumRevision: 5});
            dispatchProviderResponse(harness, {
                id: request.message.id, provider: "ethereum", name: "revokePermissions", result: null,
            });
            assert.equal(await pending, null);
            assert.equal(harness.window.ethereum.selectedAddress, null);
        }
    }
});

test("Solana disconnect queued during reinjection cannot revoke a replacement account", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey, solanaRevision: 4});
    let pending;
    harness.window.addEventListener("solana#initialized", () => {
        pending = harness.window.solana.disconnect();
    });
    harness.evaluate();
    const rejected = assert.rejects(pending, {code: 4100});
    assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
    dispatchConfigurations(harness, {publicKey: secondSolanaKey, solanaRevision: 0});
    await rejected;
    assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
    assert.equal(harness.window.solana.publicKey.toString(), secondSolanaKey);
});

test("Solana disconnect preserves a known disconnected baseline across reinjection", async () => {
    for (const reinjections of [1, 2]) {
        const harness = inpageHarness();
        dispatchConfigurations(harness, {solanaRevision: 4});
        for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
        const pending = harness.window.solana.disconnect();
        const rejected = assert.rejects(pending, {code: 4100});
        assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);

        dispatchConfigurations(harness, {publicKey: secondSolanaKey, solanaRevision: 0});

        await rejected;
        assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
        assert.equal(harness.window.solana.publicKey.toString(), secondSolanaKey);
    }
});

test("Solana disconnect queued during reinjection can revoke unchanged authorization", async () => {
    for (const publicKey of [firstSolanaKey, null]) {
        for (const reinjections of [1, 2]) {
            const harness = inpageHarness();
            dispatchConfigurations(harness, {publicKey, solanaRevision: 4});
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.solana.disconnect();
            assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
            dispatchConfigurations(harness, {publicKey, solanaRevision: 0});
            const [request] = pageMessages(harness, "disconnect", "solana");
            assert.equal(request.observedRevision, 0);
            dispatchConfigurations(harness, {solanaRevision: 1});
            dispatchProviderResponse(harness, {
                id: request.message.id, provider: "solana", name: "revokePermissions", result: null,
            });
            assert.equal(await pending, true);
            assert.equal(harness.window.solana.publicKey, null);
        }
    }
});

test("Solana disconnect before the first configuration uses the loaded authorization", async () => {
    for (const publicKey of [firstSolanaKey, null]) {
        for (const reinjections of [0, 1, 2]) {
            const harness = inpageHarness();
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.solana.disconnect();
            assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
            dispatchConfigurations(harness, {publicKey, solanaRevision: 4});
            const [request] = pageMessages(harness, "disconnect", "solana");
            assert.equal(request.observedRevision, 4);
            dispatchConfigurations(harness, {solanaRevision: 5});
            dispatchProviderResponse(harness, {
                id: request.message.id, provider: "solana", name: "revokePermissions", result: null,
            });
            assert.equal(await pending, true);
            assert.equal(harness.window.solana.publicKey, null);
        }
    }
});

for (const change of ["none", "account", "revision"]) {
    test(`queued Solana disconnect binds its first authorization before callback change=${change}`, async () => {
        const harness = solanaHarness();
        let changed = false;
        harness.standardProvider.on("accountChanged", () => {
            if (changed || change === "none") { return; }
            changed = true;
            applySolanaConfiguration(harness, {
                publicKey: change === "account" ? secondSolanaKey : firstSolanaKey,
            });
        });
        const pending = harness.provider.disconnect();
        const rejected = change === "none" ? null : assert.rejects(pending, {code: 4100});

        applySolanaConfiguration(harness, {publicKey: firstSolanaKey, nativeRevision: 4});

        assert.equal(harness.disconnects.length, change === "none" ? 1 : 0);
        if (rejected) { await rejected; }
        const fresh = change === "none" ? pending : harness.provider.disconnect();
        const message = harness.disconnects.at(-1);
        assert.equal(message.observedRevision, change === "none" ? 4 : 5);
        harness.applyDecodedEnvelope(harness.provider, {
            id: message.id, kind: "result", name: "revokePermissions", result: null,
        });
        assert.equal(await fresh, true);
    });
}

for (const hook of ["id", "method", "params", "id serializer"]) {
    test(`Solana signing retains its entry authorization through the ${hook} hook`, async () => {
        for (const loading of [false, true]) {
            for (const change of ["none", "account", "revision", "regrant"]) {
                const harness = inpageHarness();
                dispatchConfigurations(harness, {publicKey: firstSolanaKey, solanaRevision: 4});
                if (loading) { harness.evaluate(); }
                const initialRevision = loading ? 0 : 4;
                let hooks = 0;
                const update = () => {
                    hooks += 1;
                    dispatchConfigurations(harness, {
                        publicKey: change === "account" ? secondSolanaKey : firstSolanaKey,
                        solanaRevision: initialRevision + (change === "account" && !loading ? 1 : 0),
                    });
                    if (change === "regrant") {
                        dispatchConfigurations(harness, {solanaRevision: initialRevision + 1});
                    }
                    if (change === "revision" || change === "regrant") {
                        dispatchConfigurations(harness, {
                            publicKey: firstSolanaKey,
                            solanaRevision: initialRevision + (change === "regrant" ? 2 : 1),
                        });
                    }
                };
                const payload = {id: 1, method: "signMessage", params: {message: new Uint8Array([1])}};
                if (hook === "id serializer") {
                    payload.id = {toJSON() { update(); return 1; }};
                } else {
                    const value = payload[hook];
                    Object.defineProperty(payload, hook, {get() { update(); return value; }});
                }
                const pending = harness.window.solana.request(payload);
                assert.equal(hooks, 1);
                const requests = pageMessages(harness, "request", "solana");
                assert.equal(requests.length, change === "none" ? 1 : 0);
                if (change !== "none") {
                    await assert.rejects(pending, {code: 4100});
                } else {
                    assert.equal(requests[0].observedRevision, initialRevision);
                    assert.equal(requests[0].message.body.publicKey, firstSolanaKey);
                    assert.equal(requests[0].message.body.object.params.message, "0x01");
                    dispatchProviderResponse(harness, {
                        id: requests[0].message.id, provider: "solana", name: "signMessage", result: validSignature,
                    });
                    assert.equal((await pending).signature.length, 64);
                }
                assert.equal(harness.listenerErrors.length, 0);
            }
        }
    });
}

test("Solana signing distinguishes unknown startup authorization from a known disconnected snapshot", async () => {
    for (const known of [false, true]) {
        for (const reinjections of [0, 1, 2]) {
            const harness = inpageHarness();
            if (known) { dispatchConfigurations(harness, {solanaRevision: 4}); }
            for (let index = 0; index < reinjections; index += 1) { harness.evaluate(); }
            const pending = harness.window.solana.request({
                method: "signMessage",
                get params() {
                    dispatchConfigurations(harness, {publicKey: firstSolanaKey, solanaRevision: 5});
                    return {message: new Uint8Array([1])};
                },
            });
            const requests = pageMessages(harness, "request", "solana");
            assert.equal(requests.length, known ? 0 : 1);
            if (known) {
                await assert.rejects(pending, {code: 4100});
            } else {
                assert.equal(requests[0].observedRevision, 5);
                assert.equal(requests[0].message.body.publicKey, firstSolanaKey);
                dispatchProviderResponse(harness, {
                    id: requests[0].message.id, provider: "solana", name: "signMessage", result: validSignature,
                });
                assert.equal((await pending).signature.length, 64);
            }
            assert.equal(harness.listenerErrors.length, 0);
        }
    }
});

for (const adapter of ["request", "signMessage", "Wallet Standard"]) {
    test(`queued Solana ${adapter} retains its first revision through configuration callbacks`, async () => {
        for (const change of ["none", "revision", "regrant"]) {
            const harness = inpageHarness();
            dispatchConfigurations(harness, {publicKey: firstSolanaKey, solanaRevision: 4});
            harness.evaluate();
            const wallet = harness.window.bigWalletInpageStableFacadeRecord.wallet;
            harness.window.ethereum.on("chainChanged", () => {
                if (change === "none") { return; }
                if (change === "regrant") {
                    dispatchConfigurations(harness, {chainId: "0xa", ethereumRevision: 0, solanaRevision: 1});
                }
                dispatchConfigurations(harness, {
                    chainId: "0xa", publicKey: firstSolanaKey, ethereumRevision: 0,
                    solanaRevision: change === "regrant" ? 2 : 1,
                });
            });
            const message = new Uint8Array([1]);
            const operation = adapter === "request"
                ? harness.window.solana.request({method: "signMessage", params: {message}})
                : adapter === "signMessage" ? harness.window.solana.signMessage(message)
                    : wallet.features["solana:signMessage"].signMessage({account: wallet.accounts[0], message});
            const pending = operation.then(result => ({result}), error => ({error}));

            dispatchConfigurations(harness, {
                chainId: "0xa", publicKey: firstSolanaKey, ethereumRevision: 0, solanaRevision: 0,
            });
            for (let turn = 0; turn < 5; turn += 1) { await Promise.resolve(); }

            const requests = pageMessages(harness, "request", "solana");
            assert.equal(requests.length, change === "none" ? 1 : 0);
            if (change !== "none") {
                assert.equal((await pending).error.code, 4100);
            } else {
                assert.equal(requests[0].observedRevision, 0);
                dispatchProviderResponse(harness, {
                    id: requests[0].message.id, provider: "solana", name: "signMessage", result: validSignature,
                });
                const {result} = await pending;
                assert.equal((adapter === "Wallet Standard" ? result[0] : result).signature.length, 64);
            }
            assert.equal(harness.listenerErrors.length, 0);
        }
    });
}

test("Solana explicit connect can adopt authorization changed by its parameter getter", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey, solanaRevision: 4});
    const pending = harness.window.solana.request({
        method: "connect",
        get params() {
            dispatchConfigurations(harness, {publicKey: secondSolanaKey, solanaRevision: 5});
            return {onlyIfTrusted: true};
        },
    });
    const [request] = pageMessages(harness, "request", "solana");
    assert.equal(request.observedRevision, 5);
    assert.equal(request.message.body.publicKey, secondSolanaKey);
    dispatchProviderResponse(harness, {
        id: request.message.id, provider: "solana", name: "connect", result: {publicKey: secondSolanaKey},
    });
    assert.equal((await pending).publicKey.toString(), secondSolanaKey);
});

for (const hook of ["id getter", "method getter", "id serializer"]) {
    for (const change of ["none", "account", "revision"]) {
        test(`Solana disconnect requests retain their entry authorization through ${hook} change=${change}`, async () => {
            for (const publicKey of [firstSolanaKey, null]) {
                for (const coalesce of [false, true]) {
                    const harness = inpageHarness();
                    dispatchConfigurations(harness, {publicKey, solanaRevision: 4});
                    harness.evaluate();
                    let fresh;
                    let hooks = 0;
                    const update = () => {
                        hooks += 1;
                        dispatchConfigurations(harness, {
                            publicKey: change === "account" ? secondSolanaKey : publicKey,
                            solanaRevision: 0,
                        });
                        if (change === "revision") {
                            dispatchConfigurations(harness, {publicKey, solanaRevision: 1});
                        }
                        if (coalesce) { fresh = harness.window.solana.disconnect(); }
                    };
                    const payload = {id: 1, method: "disconnect"};
                    if (hook === "id serializer") {
                        payload.id = {toJSON() { update(); return 1; }};
                    } else {
                        const property = hook === "id getter" ? "id" : "method";
                        Object.defineProperty(payload, property, {
                            get() { update(); return property === "id" ? 1 : "disconnect"; },
                        });
                    }
                    const pending = harness.window.solana.request(payload);
                    assert.equal(hooks, 1);
                    const requests = pageMessages(harness, "disconnect", "solana");
                    assert.equal(requests.length, coalesce || change === "none" ? 1 : 0);
                    if (change !== "none") {
                        assert.notEqual(pending, fresh);
                        await assert.rejects(pending, {code: 4100});
                    } else if (coalesce) {
                        assert.equal(pending, fresh);
                    }
                    if (coalesce) { assert.equal(harness.window.solana.disconnect(), fresh); }
                    if (requests.length > 0) {
                        assert.equal(requests[0].observedRevision, change === "revision" ? 1 : 0);
                        dispatchProviderResponse(harness, {
                            id: requests[0].message.id, provider: "solana", name: "revokePermissions", result: null,
                        });
                        assert.equal(await (fresh ?? pending), true);
                    }
                    assert.equal(harness.listenerErrors.length, 0);
                }
            }
        });
    }
}

test("Solana disconnect request hooks bind an unknown first configuration and share its work", async () => {
    for (const publicKey of [firstSolanaKey, null]) {
        const harness = inpageHarness();
        let fresh;
        const pending = harness.window.solana.request({
            get method() {
                dispatchConfigurations(harness, {publicKey});
                fresh = harness.window.solana.disconnect();
                return "disconnect";
            },
        });
        assert.equal(pending, fresh);
        const requests = pageMessages(harness, "disconnect", "solana");
        assert.equal(requests.length, 1);
        assert.equal(requests[0].observedRevision, 0);
        dispatchProviderResponse(harness, {
            id: requests[0].message.id, provider: "solana", name: "revokePermissions", result: null,
        });
        assert.equal(await pending, true);
    }
});

test("Solana disconnect request hooks cannot forward work from a retired generation", async () => {
    const harness = inpageHarness();
    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const pending = harness.window.solana.request({
        get method() {
            harness.evaluate();
            dispatchConfigurations(harness, {publicKey: secondSolanaKey});
            return "disconnect";
        },
    });
    assert.equal(await pending, true);
    assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);
    assert.equal(harness.window.solana.publicKey.toString(), secondSolanaKey);
});

for (const inheritedFlag of ["true", "throwing getter"]) {
    test(`first installation ignores an inherited authorization flag ${inheritedFlag}`, async () => {
        for (const publicKey of [firstSolanaKey, null]) {
            let accesses = 0;
            let prototype;
            const harness = inpageHarness({beforeEvaluate(_window, context) {
                prototype = vm.runInContext("Object.prototype", context);
                Object.defineProperty(prototype, "hasKnownAuthorization", {
                    configurable: true,
                    ...(inheritedFlag === "true" ? {value: true, writable: true} : {
                        get() { accesses += 1; throw new Error("Inherited authorization accessed"); },
                    }),
                });
            }});
            try {
                assert.equal(typeof harness.window.ethereum.request, "function");
                assert.equal(typeof harness.window.solana.disconnect, "function");
                const snapshots = harness.window.bigWalletInpageStableFacadeAnchorV1.record.snapshots();
                assert.equal(snapshots.ethereum.hasKnownAuthorization, false);
                assert.equal(snapshots.solana.hasKnownAuthorization, false);
                const chain = harness.window.ethereum.request({method: "eth_chainId"});
                const pending = harness.window.solana.disconnect();
                assert.equal(pageMessages(harness, "disconnect", "solana").length, 0);

                dispatchConfigurations(harness, {chainId: "0xa", publicKey, solanaRevision: 4});

                assert.equal(await chain, "0xa");
                const requests = pageMessages(harness, "disconnect", "solana");
                assert.equal(requests.length, 1);
                assert.equal(requests[0].observedRevision, 4);
                dispatchConfigurations(harness, {solanaRevision: 5});
                dispatchProviderResponse(harness, {
                    id: requests[0].message.id, provider: "solana", name: "revokePermissions", result: null,
                });
                assert.equal(await pending, true);
                assert.equal(harness.window.solana.publicKey, null);
                assert.equal(accesses, 0);
            } finally {
                delete prototype.hasKnownAuthorization;
            }
        }
    });
}

test("exact reinjection preserves facades and rejects all old generation work", async () => {
    const harness = inpageHarness();
    const stableRecord = harness.window.bigWalletInpageStableFacadeRecord;
    const eipProvider = stableRecord.eip6963.provider;
    const wallet = stableRecord.wallet;
    const uuid = stableRecord.eip6963.uuid;
    const firstEthereum = harness.window.ethereum;
    const firstSolana = harness.window.solana;
    const firstGeneration =
        harness.window.bigWalletInpageProviderGenerationToken;
    const queuedEthereum = firstEthereum.request({method: "eth_chainId"});
    const queuedSolana = firstSolana.connect();
    const disconnect = firstSolana.disconnect();
    disconnect.catch(() => {});

    harness.evaluate();
    await assert.rejects(queuedEthereum, error => error.code === 4900);
    await assert.rejects(queuedSolana, error => error.code === 4900);
    await assert.rejects(disconnect, error => error.code === 4900);
    assert.equal(harness.window.ethereum, firstEthereum);
    assert.equal(harness.window.solana, firstSolana);
    assert.equal(harness.window.metamask, firstEthereum);
    assert.equal(harness.window.web3.currentProvider, firstEthereum);
    assert.equal(harness.window.bigwallet.eth, firstEthereum);
    assert.equal(harness.window.phantom.solana, firstSolana);
    assert.equal(harness.window.bigwallet.solana, firstSolana);
    assert.equal(harness.window.bigWalletInpageStableFacadeRecord, stableRecord);
    assert.equal(stableRecord.eip6963.provider, eipProvider);
    assert.equal(stableRecord.eip6963.uuid, uuid);
    assert.equal(stableRecord.wallet, wallet);
    assert.equal(harness.registeredWallets.length, 1);
    assert.equal(harness.listenerCount("message"), 1);
    assert.equal(harness.listenerCount("eip6963:requestProvider"), 1);

    const secondEthereum = harness.window.ethereum;
    const secondSolana = harness.window.solana;
    const secondGeneration =
        harness.window.bigWalletInpageProviderGenerationToken;
    dispatchConfigurations(harness, {
        publicKey: firstSolanaKey,
        solanaRevision: 1,
    });
    const oldRPC = secondEthereum.request({
        method: "eth_blockNumber",
        params: [],
    });
    const oldSign = secondSolana.signMessage(new Uint8Array([1]));
    const oldRPCMessage = pageMessages(harness, "rpc").at(-1);
    const oldSignMessage = pageMessages(harness, "request", "solana").at(-1);
    harness.evaluate();
    await assert.rejects(oldRPC, error => error.code === 4900);
    await assert.rejects(oldSign, error => error.code === 4900);
    dispatchConfigurations(harness);
    assert.equal(await secondEthereum.request({method: "eth_chainId"}), "0x1");
    assert.equal(harness.window.bigWalletInpageStableFacadeRecord, stableRecord);
    assert.equal(harness.registeredWallets.length, 1);
    assert.equal(harness.listenerCount("message"), 1);

    dispatchConfigurations(harness, {publicKey: firstSolanaKey});
    const current = harness.window.ethereum.request({
        method: "eth_blockNumber",
        params: [],
    });
    const currentMessage = pageMessages(harness, "rpc").at(-1);
    let currentSettled = false;
    current.finally(() => { currentSettled = true; });
    harness.dispatch({
        generation: secondGeneration,
        id: oldRPCMessage.message.id,
        kind: "rpc",
        response: terminalResponse({provider: "ethereum", name: null,
            id: oldRPCMessage.message.id,
            result: "stale"}),
    });
    dispatchProviderResponse(harness, {
        generation: secondGeneration,
        id: oldSignMessage.message.id,
        name: oldSignMessage.message.name,
        provider: "solana",
        result: validSignature
    });
    await Promise.resolve();
    assert.equal(currentSettled, false);
    harness.dispatch({
        id: currentMessage.message.id,
        kind: "rpc",
        response: terminalResponse({provider: "ethereum", name: null,
            id: currentMessage.message.id,
            result: "current"}),
    });
    assert.equal(await current, "current");
    assert.notEqual(firstGeneration, secondGeneration);
});

test("Ethereum readiness preserves a replacement observer and reads state without scheduling", () => {
    const module = moduleHarness(ethereumSource);
    const Ethereum = module.exports.default;
    const engine = new Ethereum("readiness-generation", {
        isCurrent: () => true,
        postDisconnect: () => true,
        postRequest: () => true,
        postRPC: () => true,
    });
    const deliveries = [];
    const readReadyState = label => {
        return module.exports.withReadyState(engine, payload => {
            assert.equal(Object.isFrozen(payload), true);
            deliveries.push([label, payload.chainId]);
            return true;
        });
    };
    assert.equal(readReadyState("loading"), false);
    let disposeSecond;
    const disposeFirst = module.exports.subscribeNotifications(engine, notification => {
        if (notification.kind !== "readiness") { return; }
        assert.equal(Object.isFrozen(notification), true);
        assert.equal(notification.flushed, true);
        assert.equal(readReadyState("first"), true);
        disposeSecond = module.exports.subscribeNotifications(engine, next => {
            if (next.kind !== "readiness") { return; }
            assert.equal(next.flushed, true);
            assert.equal(readReadyState("second"), true);
        });
    });
    applyTestConfiguration(module.exports, engine, {address: "", chainId: "0x2"}, 2);
    assert.deepEqual(deliveries, [["first", "0x2"]]);
    disposeFirst();
    module.runTimers();
    assert.deepEqual(deliveries, [["first", "0x2"]]);
    applyTestConfiguration(module.exports, engine, {address: "", chainId: "0x3"}, 3);
    module.runTimers();
    assert.deepEqual(deliveries, [["first", "0x2"], ["second", "0x3"]]);
    disposeSecond();
    applyTestConfiguration(module.exports, engine, {address: "", chainId: "0x4"}, 4);
    module.runTimers();
    assert.equal(deliveries.length, 2);
});

for (const consumedConnect of [false, true]) {
    test(`current facade adopts a replacement engine with connect consumed=${consumedConnect}`, async () => {
        let record;
        let account;
        const connects = [];
        const chains = [];
        const oldEthereum = ethereumFacadeTarget("old");
        const oldSolana = solanaFacadeTarget("old");
        const harness = inpageHarness({
            beforeEvaluate(window, context) {
                const originalFacade = new vm.Script(`(() => {
                    "use strict";
                    const module = {exports: {}};
                    ${stableFacadesSource}
                    return module.exports;
                })()`).runInContext(context);
                record = originalFacade.createStableFacadeRecord({
                    uuid: "00000000-0000-4000-8000-000000000088",
                });
                record.prepareTargets({
                    ethereumProvider: oldEthereum,
                    solanaProvider: oldSolana,
                }).commit();
                account = record.wallet.accounts[0];
                if (!consumedConnect) { oldEthereum.publishReadiness(); }
                record.ethereum.on("connect", payload => connects.push(payload.chainId));
                if (consumedConnect) { oldEthereum.publishReadiness(); }
                record.ethereum.on("chainChanged", chainId => chains.push(chainId));
                record.ensureWalletRegistration();
                record.announceEthereum();
                Object.defineProperty(window, "bigWalletInpageStableFacadeAnchorV1", {
                    value: Object.freeze({
                        record,
                        version: 2,
                    }),
                });
            },
        });
        const provider = record.ethereum;
        const wallet = record.wallet;
        const uuid = record.eip6963.uuid;
        assert.equal(harness.window.ethereum, provider);
        assert.equal(harness.window.bigWalletInpageStableFacadeRecord, record);
        assert.equal(wallet.accounts[0], account);
        assert.equal(oldEthereum.retired(), 1);
        assert.equal(oldSolana.retired(), 1);

        dispatchConfigurations(harness, {chainId: "0x2", publicKey: firstSolanaKey});
        assert.deepEqual(connects, consumedConnect ? ["0x1"] : []);
        harness.runTimers();
        assert.deepEqual(connects, [consumedConnect ? "0x1" : "0x2"]);
        assert.deepEqual(chains, ["0x2"]);
        oldEthereum.publishEvent("chainChanged", "stale");
        assert.deepEqual(chains, ["0x2"]);
        assert.equal(await provider.request({method: "eth_chainId"}), "0x2");

        const pending = provider.request({method: "eth_blockNumber"});
        const rejected = assert.rejects(pending, error => error.code === 4900);
        harness.evaluate();
        await rejected;
        dispatchConfigurations(harness, {chainId: "0x3", publicKey: firstSolanaKey});
        harness.runTimers();
        assert.deepEqual(chains, ["0x2", "0x3"]);
        assert.deepEqual(connects, [consumedConnect ? "0x1" : "0x2"]);
        assert.equal(harness.window.ethereum, provider);
        assert.equal(harness.window.bigWalletInpageStableFacadeRecord, record);
        assert.equal(record.eip6963.uuid, uuid);
        assert.equal(record.wallet, wallet);
        assert.equal(wallet.accounts[0], account);
        assert.deepEqual(harness.registeredWallets, [wallet]);
        assert.equal(harness.listenerCount("wallet-standard:app-ready"), 1);
        assert.equal(harness.listenerCount("message"), 1);
        assert.equal(harness.listenerCount("eip6963:requestProvider"), 1);
        assert.equal(await provider.request({method: "eth_chainId"}), "0x3");
    });
}

for (const changeAfterFirst of [false, true]) {
    test(`queued Wallet Standard batches bind initial revision and fence subsequent items changed=${changeAfterFirst}`, async () => {
        const h = solanaHarness({publicKey: firstSolanaKey, isConnected: true});
        const account = h.wallet.accounts[0];
        const input = {account, message: new Uint8Array([1])};
        const pending = h.provider.standardSignMessage(input, input);
        const result = pending.then(value => ({value}), error => ({error}));
        assert.equal(h.requests.length, 0);
        applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 3});
        for (let i = 0; i < 5; i++) { await Promise.resolve(); }
        assert.equal(h.requests.length, 1);
        if (changeAfterFirst) {
            applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 4});
        }
        h.applyDecodedEnvelope(h.provider, {id: h.requests[0].id, name: "signMessage", kind: "result", result: validSignature, approvalCommitted: true});
        for (let i = 0; i < 5; i++) { await Promise.resolve(); }
        if (changeAfterFirst) {
            assert.equal((await result).error.code, 4100);
            assert.equal(h.requests.length, 1);
        } else {
            assert.equal(h.requests.length, 2);
            h.applyDecodedEnvelope(h.provider, {id: h.requests[1].id, name: "signMessage", kind: "result", result: validSignature});
            assert.equal((await result).value.length, 2);
        }
    });
}

test("bootstrap callbacks enqueue behind earlier pending requests", async () => {
    const h = ethereumHarness({address: "", chainId: "0x1", hasKnownAuthorization: true});
    const order = [];
    h.setRPCObserver(message => order.push(JSON.parse(message.body).method));
    const first = h.provider.request({method: "eth_blockNumber"});
    let second;
    h.provider.on("accountsChanged", () => { second = h.provider.request({method: "eth_gasPrice"}); });
    applyEthereumConfiguration(h, firstEthereumAddress, "0x1");
    assert.deepEqual(order, ["eth_blockNumber", "eth_gasPrice"]);
    for (const request of h.rpc) { h.applyDecodedEnvelope({id: request.message.id, kind: "result", result: "0x1"}); }
    await Promise.all([first, second]);
});

for (const inheritedFlag of ["true", "throwing getter"]) {
    test(`prepared snapshots ignore an inherited ignored ${inheritedFlag}`, async () => {
        const h = inpageHarness();
        vm.runInContext(inheritedFlag === "true"
            ? "Object.prototype.ignored = true"
            : `Object.defineProperty(Object.prototype, "ignored", {
                get() { throw new Error("Inherited ignored accessed"); },
            })`, h.context);
        const state = pageSnapshot({chainId: "0x2", publicKey: firstSolanaKey, ethereum: 1, solana: 1});
        publishSnapshot(h, state);
        assert.equal(h.window.ethereum.chainId, "0x2");
        assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
        assert.equal(await h.window.ethereum.request({method: "eth_chainId"}), "0x2");
        publishSnapshot(h, pageSnapshot());
        assert.equal(h.window.ethereum.chainId, "0x2");
        assert.equal(h.window.solana.publicKey.toString(), firstSolanaKey);
    });
}

test("warm Ethereum reads stay local while enable and permissions consult native", async () => {
    const h = ethereumHarness();
    const address = "0x0000000000000000000000000000000000000001";
    applyEthereumConfiguration(h, address);
    assert.deepEqual(normalized(await h.provider.request({method: "eth_accounts"})), [address]);
    assert.equal(await h.provider.request({method: "eth_chainId"}), "0x1");
    assert.deepEqual(normalized(await h.provider.request({method: "wallet_getPermissions"})), [{parentCapability: "eth_accounts"}]);
    assert.equal(h.requests.length, 0);
    for (const pending of [h.provider.enable(), h.provider.request({method: "wallet_requestPermissions", params: [{eth_accounts: {}}]})]) {
        const request = h.requests.find(value => !value.testSettled);
        request.testSettled = true;
        assert.equal(request.name, "requestAccounts");
        h.applyDecodedEnvelope({id: request.id, kind: "result", name: request.name, result: [address]});
        await pending;
    }
    assert.equal(h.requests.length, 2);
});

test("wallet-standard silent connect revalidates a disconnected cache with native", async () => {
    const h = solanaHarness();
    applySolanaConfiguration(h);
    const pending = h.wallet.features["standard:connect"].connect({silent: true});
    assert.equal(h.requests.length, 1);
    assert.equal(h.requests[0].body.object.params.onlyIfTrusted, true);
    grantSolana(h, h.requests[0].id, firstSolanaKey);
    assert.equal((await pending).accounts[0].address, firstSolanaKey);
});

test("page wallet envelopes capture the provider revision at dispatch outside the native message", async () => {
    const h = inpageHarness();
    dispatchConfigurations(h, {publicKey: firstSolanaKey, ethereumRevision: 1, solanaRevision: 2});
    const ethereum = h.window.ethereum.request({method: "personal_sign", params: ["0x01"]});
    const solana = h.window.solana.signMessage(new Uint8Array([1]));
    const ethereumMessage = pageMessages(h, "request", "ethereum").at(-1);
    const solanaMessage = pageMessages(h, "request", "solana").at(-1);
    dispatchConfigurations(h, {publicKey: firstSolanaKey, ethereumRevision: 3, solanaRevision: 4});
    assert.equal(ethereumMessage.observedRevision, 1);
    assert.equal(solanaMessage.observedRevision, 2);
    for (const envelope of [ethereumMessage, solanaMessage]) {
        assert.deepEqual(Object.keys(envelope.message).sort(), ["body", "id", "name", "provider"]);
        dispatchProviderResponse(h, {id: envelope.message.id, provider: envelope.message.provider,
            name: envelope.message.name, error: {code: 4100, message: "Authorization changed"}});
    }
    await assert.rejects(ethereum, error => error.code === 4100);
    await assert.rejects(solana, error => error.code === 4100);
});

test("page disconnect envelopes preserve the caller revision across later configuration changes", async () => {
    const h = inpageHarness();
    dispatchConfigurations(h, {publicKey: firstSolanaKey, ethereumRevision: 1, solanaRevision: 2});
    const ethereum = h.window.ethereum.request({method: "wallet_revokePermissions", params: [{eth_accounts: {}}]});
    const solana = h.window.solana.disconnect();
    const ethereumMessage = pageMessages(h, "disconnect", "ethereum").at(-1);
    const solanaMessage = pageMessages(h, "disconnect", "solana").at(-1);
    dispatchConfigurations(h, {publicKey: firstSolanaKey, ethereumRevision: 3, solanaRevision: 4});
    assert.equal(ethereumMessage.observedRevision, 1);
    assert.equal(solanaMessage.observedRevision, 2);
    for (const envelope of [ethereumMessage, solanaMessage]) {
        assert.deepEqual(Object.keys(envelope.message).sort(), ["id", "provider", "subject"]);
        dispatchProviderResponse(h, {id: envelope.message.id, provider: envelope.message.provider,
            name: "revokePermissions", error: {code: 4100, message: "Authorization changed"}});
    }
    await assert.rejects(ethereum, error => error.code === 4100);
    await assert.rejects(solana, error => error.code === 4100);
});

test("inherited configuration-only accessors cannot bypass Solana requests", async () => {
    const h = solanaHarness();
    applySolanaConfiguration(h, {publicKey: firstSolanaKey});
    const prototype = vm.runInContext("Object.prototype", h.context);
    let accesses = 0;
    Object.defineProperty(prototype, "configurationOnly", {
        configurable: true,
        get() { accesses += 1; return true; },
        set() { accesses += 1; },
    });
    const methods = ["connect", "signMessage", "signTransaction", "signAllTransactions", "signAndSendTransaction"];
    const pending = [];
    try {
        pending.push(h.provider.connect());
        pending.push(h.provider.signMessage(new Uint8Array([1])));
        pending.push(h.provider.request({method: "signTransaction", params: {message: "2"}}));
        pending.push(h.provider.request({method: "signAllTransactions", params: {messages: ["2"]}}));
        pending.push(h.provider.signAndSendTransaction("2"));
    } finally {
        delete prototype.configurationOnly;
    }
    assert.equal(accesses, 0);
    assert.deepEqual(h.requests.map(value => value.name), methods);
    const rejected = pending.map(value => assert.rejects(value, error => error.code === 4001));
    for (const request of h.requests) {
        h.applyDecodedEnvelope(h.provider, {
            id: request.id, kind: "error", name: request.name,
            error: {code: 4001, message: "Canceled"},
        });
    }
    await Promise.all(rejected);
});

test("Solana signing bootstrap keeps its own configuration-only flag", async () => {
    const h = solanaHarness({publicKey: firstSolanaKey, isConnected: true});
    const account = h.wallet.accounts[0];
    const prototype = vm.runInContext("Object.prototype", h.context);
    let accesses = 0;
    Object.defineProperty(prototype, "configurationOnly", {
        configurable: true,
        get() { accesses += 1; return false; },
        set() { accesses += 1; },
    });
    try {
        const pending = h.provider.standardSignMessage({account, message: new Uint8Array([1])});
        assert.equal(h.requests.length, 0);
        applySolanaConfiguration(h, {publicKey: firstSolanaKey, nativeRevision: 3});
        for (let index = 0; index < 5; index += 1) { await Promise.resolve(); }
        assert.equal(accesses, 0);
        assert.deepEqual(h.requests.map(value => value.name), ["signMessage"]);
        h.applyDecodedEnvelope(h.provider, {
            id: h.requests[0].id, name: "signMessage", kind: "result", result: validSignature,
        });
        const [result] = await pending;
        assert.equal(result.signature.length, 64);
    } finally {
        delete prototype.configurationOnly;
    }
});

async function solanaMessageSentForReview(params) {
    const harness = connectedSolanaHarness();
    const result = harness.provider.request({method: "signMessage", params});
    const [request] = harness.requests;
    harness.applyDecodedEnvelope(harness.provider, {id: request.id, kind: "error", name: "signMessage",
        error: {code: 4001, message: "Canceled"}});
    await assert.rejects(result, error => error.code === 4001);
    return normalized(request.body.object.params);
}

test("Solana SDK serialization sets the display once without changing the captured message or encoding", async () => {
    for (const variant of ["plain", "getter", "override", "text"]) {
        const text = variant === "text";
        let calls = 0;
        let reads = 0;
        class Options {
            constructor() {
                this.message = text ? "41" : new Uint8Array([65]);
                if (text || variant === "override") { this.display = "utf8"; }
            }
            toJSON(key) {
                calls++;
                assert.equal(key, "");
                if (!text) { this.message.fill(66); }
                return variant === "getter"
                    ? {get display() { reads++; return "hex"; }, get context() { assert.fail("Unused context read"); }}
                    : {display: "hex", message: "0x42", messageEncoding: "hex", context: "unused"};
            }
        }
        const sent = await solanaMessageSentForReview(new Options());
        assert.equal(calls, 1);
        assert.equal(reads, variant === "getter" ? 1 : 0);
        assert.deepEqual(sent, {
            message: text ? "41" : "0x41", messageEncoding: text ? "utf8" : "hex", display: "hex",
        }, variant);
    }
});

test("Solana reads the updated display when the serializer returns its receiver", async () => {
    let calls = 0;
    const sent = await solanaMessageSentForReview({
        message: "4142",
        get context() { assert.fail("Unused context read"); },
        toJSON(key) {
            calls++;
            assert.equal(key, "");
            this.message = "43";
            this.display = "hex";
            return this;
        },
    });
    assert.equal(calls, 1);
    assert.deepEqual(sent, {message: "0x4142", messageEncoding: "hex", display: "hex"});
});

test("Solana serializes a nested display with its property key after capturing the bytes", async () => {
    const message = Uint8Array.of(65);
    const keys = [];
    const sent = await solanaMessageSentForReview({
        message,
        get context() { assert.fail("Unused context read"); },
        display: {toJSON(key) { keys.push(key); message.fill(66); return "hex"; }},
    });
    assert.deepEqual(keys, ["display"]);
    assert.deepEqual(sent, {message: "0x41", messageEncoding: "hex", display: "hex"});
});

test("Solana captures string encoding first and reads the serialized display even when the getter is unchanged", async () => {
    for (const serialize of [false, true]) {
        let reads = 0;
        let display = "utf8";
        const options = {
            message: "41",
            get display() { reads++; return display; },
        };
        if (serialize) { options.toJSON = function () { display = "hex"; return this; }; }
        const sent = await solanaMessageSentForReview(options);
        assert.equal(reads, serialize ? 2 : 1);
        assert.deepEqual(sent, {message: "41", messageEncoding: "utf8", display: serialize ? "hex" : "utf8"});
    }
});

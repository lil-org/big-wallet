// ∅ 2026 lil org

"use strict";

import {
    applyFunction,
    createObjectNormally,
    definePropertyNormally,
    freezeObjectNormally,
    getOwnPropertyDescriptorNormally,
    hasOwnProperty,
    isArrayNormally,
    isSafeIntegerNormally,
} from "./intrinsics";

import OperationRuntime from "./operation_runtime";
import {
    nativeJSONClone,
    outboundDataSnapshot,
    trustedOutboundArray,
    trustedOutboundRecord,
} from "./outbound_snapshot";
import Base58 from "./base58";
import Utils from "./utils";
import BigWalletProtocol from "../Resources/protocol.generated";
import ProviderRpcError, {
    normalizeSolanaProviderError,
    providerReplacementError,
} from "./error";
import {
    solanaDevnetChain,
    solanaMainnetChain,
    solanaTestnetChain,
} from "./wallet_standard";

const invalidSolanaMessageRequest =
    "Big Wallet could not normalize this Solana message request";
const invalidSolanaSignatureResponse =
    "Big Wallet received an invalid Solana signature response";
const invalidSolanaTransactionBatchRequest =
    "Big Wallet could not normalize this Solana transaction batch";
const invalidSolanaTransactionRequest =
    "Big Wallet could not normalize this Solana transaction request";
const invalidSolanaTransactionOptions =
    "Big Wallet received unsupported Solana transaction options";
const ambiguousSolanaTransactionParams =
    "Big Wallet received ambiguous Solana transaction params";
const mismatchedSolanaTransactionParams =
    "Big Wallet received mismatched Solana transaction params";
const mismatchedSolanaTransactionSignatures =
    "Big Wallet received mismatched Solana transaction signatures";
const providerNotReadyMessage = "provider is not ready";
const solanaSignatureApplicationError =
    "Big Wallet could not apply the Solana signature";
const unsupportedSolanaChain = "Big Wallet does not support this Solana chain";
const malformedSolanaResponse = "Failed to process Solana response";
const maximumTransactionBatchSize = 64;
const maximumWireBytes = 1_232;
const maximumWireBase58Length = 1_683;
const maximumMessageSnapshotBytes = BigWalletProtocol.constants.MAX_PAYLOAD_BYTES / 2;
const maximumMessageStringLength = BigWalletProtocol.constants.MAX_PAYLOAD_BYTES;
const arrayBufferByteLengthNormally = getOwnPropertyDescriptorNormally(
    ArrayBuffer.prototype,
    "byteLength"
).get;
const dataViewBufferNormally = getOwnPropertyDescriptorNormally(DataView.prototype, "buffer").get;
const dataViewByteOffsetNormally = getOwnPropertyDescriptorNormally(DataView.prototype, "byteOffset").get;
const dataViewByteLengthNormally = getOwnPropertyDescriptorNormally(DataView.prototype, "byteLength").get;
const isArrayBufferViewNormally = ArrayBuffer.isView;
const getPrototypeOfNormally = Object.getPrototypeOf;
const typedArrayPrototype = getPrototypeOfNormally(Uint8Array.prototype);
const typedArrayBufferNormally = getOwnPropertyDescriptorNormally(typedArrayPrototype, "buffer").get;
const typedArrayByteOffsetNormally = getOwnPropertyDescriptorNormally(typedArrayPrototype, "byteOffset").get;
const typedArrayByteLengthNormally = getOwnPropertyDescriptorNormally(typedArrayPrototype, "byteLength").get;
const ProxyConstructor = Proxy;
const objectPrototype = Object.prototype;
const functionToString = Function.prototype.toString;
const objectConstructorSource = applyFunction(functionToString, Object, []);
const providerStates = new WeakMap;

function getProviderState(provider) {
    const state = providerStates.get(provider);
    if (!state) {
        throw new TypeError("Invalid Solana provider");
    }
    return state;
}

function providerState(provider) {
    return providerStates.get(provider);
}

function setProviderState(provider, state) {
    providerStates.set(provider, state);
}

function isArrayBuffer(value) {
    try {
        applyFunction(arrayBufferByteLengthNormally, value, []);
        return true;
    } catch {
        return false;
    }
}

function byteView(value, allowMultibyte = false) {
    try {
        if (isArrayBuffer(value)) {
            return new Uint8Array(value);
        }
        if (!isArrayBufferViewNormally(value)) { return null; }
        try {
            return new Uint8Array(
                applyFunction(dataViewBufferNormally, value, []),
                applyFunction(dataViewByteOffsetNormally, value, []),
                applyFunction(dataViewByteLengthNormally, value, [])
            );
        } catch {}
        if (!allowMultibyte && value.BYTES_PER_ELEMENT !== 1) { return null; }
        return new Uint8Array(
            applyFunction(typedArrayBufferNormally, value, []),
            applyFunction(typedArrayByteOffsetNormally, value, []),
            applyFunction(typedArrayByteLengthNormally, value, [])
        );
    } catch {
        return null;
    }
}

function isByteArray(value) {
    return byteView(value) !== null;
}

function isTransactionObject(value) {
    return value && typeof value === "object" && !isArrayBufferViewNormally(value) && !isArrayBuffer(value);
}

function transactionBytesSnapshot(value, message = invalidSolanaTransactionRequest) {
    return bytesSnapshot(value, message, 1, maximumWireBytes, true);
}

function bytesSnapshot(value, message, minimumLength = 0, maximumLength = Infinity, allowMultibyte = false) {
    const source = byteView(value, allowMultibyte);
    if (!source || source.length < minimumLength || source.length > maximumLength) {
        throw new ProviderRpcError(4200, message);
    }
    const snapshot = new Uint8Array(source.length);
    for (let index = 0; index < source.length; index += 1) {
        snapshot[index] = source[index];
    }
    return snapshot;
}

function signatureBytes(value) {
    if (typeof value !== "string" || value.length > 88) {
        throw new ProviderRpcError(4200, invalidSolanaSignatureResponse);
    }
    let decoded;
    try {
        decoded = Base58.decode(value);
    } catch {
        throw new ProviderRpcError(4200, invalidSolanaSignatureResponse);
    }
    if (decoded.length !== 64) {
        throw new ProviderRpcError(4200, invalidSolanaSignatureResponse);
    }
    return decoded;
}

function validPublicKeyString(value) {
    if (typeof value !== "string" || value.length === 0 || value.length > 44) { return false; }
    try {
        return Base58.decode(value).length === 32;
    } catch {
        return false;
    }
}

function safePublicKeyString(value) {
    if (!value || typeof value.toString !== "function") { return null; }
    try {
        const stringValue = value.toString();
        return validPublicKeyString(stringValue) ? stringValue : null;
    } catch {
        return null;
    }
}

function ownDataDescriptor(value, name) {
    if (!value || (typeof value !== "object" && typeof value !== "function")) {
        return null;
    }
    const descriptor = getOwnPropertyDescriptorNormally(value, name);
    return descriptor && hasOwnProperty(descriptor, "value") ? descriptor : null;
}

function notify(provider, notification) {
    const listener = getProviderState(provider).notificationListener;
    if (typeof listener !== "function") { return; }
    try {
        applyFunction(listener, undefined, [notification]);
    } catch {}
}

function emitProvider(provider, name, ...args) {
    notify(provider, {kind: "event", name, args});
}

function notifyAccountChange(provider) {
    notify(provider, {kind: "accountStateChanged"});
}

function subscribeNotifications(provider, listener) {
    const state = getProviderState(provider);
    if (state.runtime.phase === "retired" || typeof listener !== "function") {
        return () => {};
    }
    state.notificationListener = listener;
    return () => {
        if (state.notificationListener === listener) {
            state.notificationListener = null;
        }
    };
}

class PublicKey {

    constructor(value) {
        if (!validPublicKeyString(value)) {
            throw new ProviderRpcError(4200, providerNotReadyMessage);
        }
        definePropertyNormally(this, "stringValue", {__proto__: null, configurable: true, enumerable: true, value, writable: true});
    }

    equals(publicKey) {
        return this.stringValue === safePublicKeyString(publicKey);
    }

    toBase58() {
        return this.stringValue;
    }

    toJSON() {
        return this.stringValue;
    }

    toBytes() {
        return this.toBuffer();
    }

    toBuffer() {
        return Base58.decode(this.stringValue);
    }

    toString() {
        return this.stringValue;
    }
}

function commitPublicKey(state, publicKeyString, publicKey = publicKeyString === null
    ? null : new PublicKey(publicKeyString)) {
    state.publicKeyString = publicKeyString;
    state.publicKey = publicKey;
}

function authorizationSnapshot(state) {
    return {
        revision: state.nativeRevision,
        publicKey: state.publicKeyString,
        hasKnownAuthorization: state.hasKnownAuthorization,
    };
}

function requestAuthorization(state) {
    return state.nativeRevision === null
        ? state.bootstrapRequestAuthorization : authorizationSnapshot(state);
}

function authorizationMatches(state, authorization) {
    return !!authorization && authorization.revision === state.nativeRevision &&
        authorization.publicKey === state.publicKeyString;
}

function operationIsCurrent(provider, record, approvalCommitted = false) {
    const state = getProviderState(provider);
    return state.runtime.owns(record) && state.transport.isCurrent() === true &&
        (approvalCommitted || authorizationMatches(state, record.metadata.authorization));
}

function requireAuthorization(provider, authorization) {
    const state = getProviderState(provider);
    if (state.runtime.phase === "retired" ||
        !authorizationMatches(state, authorization)) {
        throw new ProviderRpcError(4100, providerNotReadyMessage);
    }
}

async function bootstrapAuthorization(provider, expected) {
    await registerOperation(provider, "connect", undefined, null, true);
    const state = getProviderState(provider);
    if (!authorizationMatches(state, expected) ||
        state.runtime.phase === "retired" || state.transport.isCurrent() !== true) {
        throw new ProviderRpcError(4100, providerNotReadyMessage);
    }
    return expected;
}

function rejectOperation(provider, record, error) {
    const state = getProviderState(provider);
    return state.runtime.reject(
        record,
        error instanceof Error ? error : normalizeSolanaProviderError(error)
    );
}

function requireBase58String(value, message = invalidSolanaTransactionRequest) {
    if (typeof value !== "string") {
        throw new ProviderRpcError(4200, message);
    }
    return value;
}

function wirePayloadBytes(value, message) {
    if (typeof value === "string") {
        if (value.length > 0 && value.length <= maximumWireBase58Length) {
            try {
                const bytes = Base58.decode(value);
                if (bytes.length <= maximumWireBytes) { return bytes; }
            } catch {}
        }
        throw new ProviderRpcError(4200, message);
    }
    return transactionBytesSnapshot(value, message);
}

function normalizedTransactionMessage(value, message = invalidSolanaTransactionRequest) {
    return encodedTransactionMessage(wirePayloadBytes(value, message), message, value);
}

function encodedTransactionMessage(bytes, message = invalidSolanaTransactionRequest, original) {
    const signatureCount = bytes[(bytes[0] & 0x80) === 0 ? 0 : 1];
    const countLength = signatureCount < 128 ? 1 : 2;
    if (signatureCount === undefined || countLength + 64 * signatureCount + bytes.length > maximumWireBytes) {
        throw new ProviderRpcError(4200, message);
    }
    return typeof original === "string" ? original : requireBase58String(Base58.encode(bytes), message);
}

function decodeShortVec(bytes, offset) {
    let value = 0;
    let shift = 0;
    let cursor = offset;
    while (cursor < bytes.length) {
        const element = bytes[cursor];
        cursor += 1;
        if (shift >= 32) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        value += (element & 0x7f) * Math.pow(2, shift);
        if ((element & 0x80) === 0) {
            return {value, offset: cursor};
        }
        shift += 7;
    }
    throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
}

function transactionMessageLayout(bytes) {
    const count = decodeShortVec(bytes, 0);
    const messageStart = count.offset + count.value * 64;
    if (count.value === 0 || messageStart >= bytes.length) {
        throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
    }
    return {signaturesStart: count.offset, signatureCount: count.value, messageStart};
}

function checkedTransactionMessage(bytes, suppliedMessage) {
    const {messageStart} = transactionMessageLayout(bytes);
    const expected = Base58.encode(bytes.subarray(messageStart));
    if (normalizedTransactionMessage(suppliedMessage) !== expected) {
        throw new ProviderRpcError(4200, mismatchedSolanaTransactionParams);
    }
    return expected;
}

function normalizedHexMessage(value) {
    if (typeof value !== "string") {
        if (isArrayNormally(value)) {
            const length = ownDataDescriptor(value, "length")?.value;
            if (!isSafeIntegerNormally(length) || length < 0 || length > maximumMessageSnapshotBytes) {
                throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
            }
            const bytes = new Uint8Array(length);
            for (let index = 0; index < bytes.length; index += 1) {
                const descriptor = ownDataDescriptor(value, `${index}`);
                const byte = descriptor?.value;
                if (!isSafeIntegerNormally(byte) || byte < 0 || byte > 255) {
                    throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
                }
                bytes[index] = byte;
            }
            return Utils.bufferToHex(bytes);
        }
        return Utils.bufferToHex(bytesSnapshot(value, invalidSolanaMessageRequest, 0, maximumMessageSnapshotBytes));
    }
    const rawValue = value.startsWith("0x") ? value.slice(2) : value;
    if (rawValue.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(rawValue)) {
        throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
    }
    return `0x${rawValue}`;
}

function serializedMessage(adapter) {
    let value;
    try {
        value = adapter.type === "versioned"
            ? adapter.transaction.message.serialize()
            : adapter.transaction.serializeMessage();
    } catch {
        throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
    }
    return transactionBytesSnapshot(value);
}

function serializedTransactionBytes(transaction) {
    let serialized;
    try {
        const legacy = typeof transaction.serializeMessage === "function";
        if (typeof transaction.serialize !== "function" ||
            !legacy && typeof transaction.message?.serialize !== "function") {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        serialized = legacy
            ? transaction.serialize({requireAllSignatures: false, verifySignatures: false})
            : transaction.serialize();
    } catch {
        throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
    }
    return transactionBytesSnapshot(serialized);
}

function transactionAdapter(transaction, message = invalidSolanaTransactionRequest) {
    if (!transaction || typeof transaction !== "object") {
        throw new ProviderRpcError(4200, message);
    }
    const versionedMessage = transaction.message;
    const accountKeys = versionedMessage?.staticAccountKeys ?? versionedMessage?.accountKeys;
    const requiredSignatures = versionedMessage?.header?.numRequiredSignatures;
    const isVersioned = isArrayNormally(accountKeys) &&
        Number.isSafeInteger(requiredSignatures) &&
        requiredSignatures > 0 &&
        requiredSignatures <= accountKeys.length &&
        typeof versionedMessage.serialize === "function";
    if (!isVersioned && typeof transaction.serializeMessage !== "function") {
        throw new ProviderRpcError(4200, message);
    }
    const adapter = {
        transaction,
        type: isVersioned ? "versioned" : "legacy",
        message: null,
        signatures: null,
    };
    adapter.message = encodedTransactionMessage(serializedMessage(adapter), message);
    const signatures = transaction.signatures;
    if (!isArrayNormally(signatures) ||
        isVersioned && requiredSignatures > signatures.length) {
        throw new ProviderRpcError(4200, message);
    }
    adapter.signatures = signatures;
    if (!isVersioned) {
        if (signatures.length === 0) {
            throw new ProviderRpcError(4200, message);
        }
        for (let index = 0; index < signatures.length; index += 1) {
            const entry = signatures[index];
            if (!safePublicKeyString(entry?.publicKey) ||
                (entry.signature !== null && !isByteArray(entry.signature))) {
                throw new ProviderRpcError(4200, message);
            }
        }
    }
    return adapter;
}

function transactionMessageMatches(adapter) {
    try {
        return adapter.transaction.signatures === adapter.signatures &&
            Base58.encode(serializedMessage(adapter)) === adapter.message &&
            adapter.transaction.signatures === adapter.signatures;
    } catch {
        return false;
    }
}

function signerPlan(adapter, publicKey, signature) {
    if (adapter.type === "versioned") {
        const message = adapter.transaction.message;
        const accountKeys = message?.staticAccountKeys ?? message?.accountKeys;
        const requiredSignatures = message?.header?.numRequiredSignatures;
        if (!isArrayNormally(accountKeys) || !Number.isSafeInteger(requiredSignatures) ||
            requiredSignatures <= 0 || requiredSignatures > accountKeys.length ||
            requiredSignatures > adapter.signatures.length) {
            throw new ProviderRpcError(4200, solanaSignatureApplicationError);
        }
        let index = -1;
        for (let candidate = 0;
            candidate < requiredSignatures;
            candidate += 1) {
            if (safePublicKeyString(accountKeys[candidate]) === publicKey) {
                index = candidate;
                break;
            }
        }
        if (index < 0 || index >= adapter.signatures.length) {
            throw new ProviderRpcError(4200, solanaSignatureApplicationError);
        }
        const descriptor = getOwnPropertyDescriptorNormally(
            adapter.signatures,
            `${index}`
        );
        if (!descriptor || !("value" in descriptor) || !descriptor.writable ||
            !isByteArray(descriptor.value)) {
            throw new ProviderRpcError(4200, solanaSignatureApplicationError);
        }
        return {
            target: adapter.signatures,
            property: `${index}`,
            signature: new Uint8Array(signature),
        };
    }
    for (let index = 0; index < adapter.signatures.length; index += 1) {
        const entry = adapter.signatures[index];
        if (safePublicKeyString(entry?.publicKey) === publicKey) {
            const signatureDescriptor = ownDataDescriptor(entry, "signature");
            if (!signatureDescriptor?.writable) {
                throw new ProviderRpcError(4200, solanaSignatureApplicationError);
            }
            return {
                target: entry,
                property: "signature",
                signature,
            };
        }
    }
    throw new ProviderRpcError(4200, solanaSignatureApplicationError);
}

function applyTransactionSignatures(adapters, publicKey, signatures, assertCurrent) {
    const plans = [];
    const signerTargets = new Map;
    for (let index = 0; index < adapters.length; index += 1) {
        const adapter = adapters[index];
        if (!transactionMessageMatches(adapter)) {
            throw new ProviderRpcError(
                4200,
                mismatchedSolanaTransactionSignatures
            );
        }
        const plan = signerPlan(adapter, publicKey, signatures[index]);
        let properties = signerTargets.get(plan.target);
        if (!properties) {
            properties = new Set;
            signerTargets.set(plan.target, properties);
        }
        if (properties.has(plan.property)) {
            throw new ProviderRpcError(4200, solanaSignatureApplicationError);
        }
        properties.add(plan.property);
        plans[index] = plan;
    }
    assertCurrent();
    for (let index = 0; index < plans.length; index += 1) {
        const plan = plans[index];
        plan.target[plan.property] = plan.signature;
    }
    assertCurrent();
}

function normalizedTransactionBatch(transactions, message) {
    if (!isArrayNormally(transactions) || transactions.length === 0 ||
        transactions.length > maximumTransactionBatchSize) {
        throw new ProviderRpcError(4200, message);
    }
    const adapters = [];
    for (let index = 0; index < transactions.length; index += 1) {
        adapters[index] = transactionAdapter(transactions[index], message);
    }
    return adapters;
}

function normalizedMessages(values, message) {
    if (!isArrayNormally(values) || values.length === 0 ||
        values.length > maximumTransactionBatchSize) {
        throw new ProviderRpcError(4200, message);
    }
    const messages = [];
    for (let index = 0; index < values.length; index += 1) {
        messages.push(normalizedTransactionMessage(values[index], message));
    }
    return messages;
}

function messagePayload(message) {
    return trustedOutboundRecord({message: requireBase58String(message)});
}

function messagesPayload(messages) {
    for (let index = 0; index < messages.length; index += 1) {
        requireBase58String(messages[index], invalidSolanaTransactionBatchRequest);
    }
    return trustedOutboundRecord({messages: trustedOutboundArray(messages)});
}

function createMetadata(method) {
    return {
        adapters: null,
        authorization: null,
        configurationOnly: false,
        connectionEpoch: 0,
        dispatched: false,
        signatureCount: 1,
        method,
        respondWithBuffer: false,
    };
}

function isObjectPrototype(owner) {
    if (owner === objectPrototype) { return true; }
    if (getPrototypeOfNormally(owner) !== null) { return false; }
    const constructor = ownDataDescriptor(owner, "constructor")?.value;
    return typeof constructor === "function" &&
        ownDataDescriptor(constructor, "prototype")?.value === owner &&
        applyFunction(functionToString, constructor, []) === objectConstructorSource;
}

function connectOptions(params) {
    if (!params || typeof params !== "object") { return {source: params, trust: undefined}; }
    const seen = new Set;
    for (let owner = params; owner !== null; owner = getPrototypeOfNormally(owner)) {
        if (seen.has(owner)) { throw new ProviderRpcError(-32602, "Invalid connection options"); }
        seen.add(owner);
        const descriptor = getOwnPropertyDescriptorNormally(owner, "onlyIfTrusted");
        if (!descriptor) { continue; }
        if (isObjectPrototype(owner)) { break; }
        const isData = hasOwnProperty(descriptor, "value");
        const trust = isData ? descriptor.value : params.onlyIfTrusted;
        if (trust !== undefined && typeof trust !== "boolean") {
            throw new ProviderRpcError(-32602, "onlyIfTrusted must be a boolean");
        }
        if (isData || owner !== params || !descriptor.enumerable || isArrayNormally(params)) {
            return {source: params, trust};
        }
        const serialize = params.toJSON;
        const root = typeof serialize === "function" ? applyFunction(serialize, params, [""]) : params;
        // Reuse the captured getter value when JSON enumerates the original options.
        const value = root === params ? new ProxyConstructor(params, {
            __proto__: null,
            get: (target, key) => key === "onlyIfTrusted" ? trust : target[key],
        }) : root;
        return {source: {__proto__: null, toJSON: () => value}, trust};
    }
    return {source: params, trust: undefined};
}

function messageDisplay(params, isStringMessage, capturedDisplay) {
    const serialize = params.toJSON;
    let display;
    if (typeof serialize === "function") {
        const options = applyFunction(serialize, params, [""]);
        if (!options || typeof options !== "object" || isArrayNormally(options)) { return undefined; }
        const field = getOwnPropertyDescriptorNormally(options, "display");
        if (!field?.enumerable) { return undefined; }
        display = options.display;
    } else {
        display = isStringMessage ? capturedDisplay : params.display;
    }
    if (display === undefined || typeof display === "string") { return display; }
    return ownDataDescriptor(nativeJSONClone({__proto__: null, display}), "display")?.value;
}

function normalizeRequest(method, params) {
    const metadata = createMetadata(method);
    let normalizedParams;
    switch (method) {
        case "connect": {
            const {source, trust} = connectOptions(params);
            if (source === undefined) { break; }
            const snapshot = outboundDataSnapshot(source);
            const serialized = ownDataDescriptor(snapshot, "onlyIfTrusted");
            if (serialized && typeof serialized.value !== "boolean") {
                throw new ProviderRpcError(-32602, "onlyIfTrusted must be a boolean");
            }
            if (trust !== undefined && (!snapshot || typeof snapshot !== "object" || isArrayNormally(snapshot) ||
                (serialized && serialized.value !== trust))) {
                throw new ProviderRpcError(-32602, "Invalid connection options");
            }
            const onlyIfTrusted = trust ?? serialized?.value;
            normalizedParams = trustedOutboundRecord(onlyIfTrusted === undefined ? {} : {onlyIfTrusted});
            break;
        }
        case "signMessage": {
            const raw = params || {};
            if (!("message" in raw)) {
                throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
            }
            const rawMessage = raw.message;
            const isString = typeof rawMessage === "string";
            if (isString && rawMessage.length > maximumMessageStringLength) {
                throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
            }
            const rawDisplay = isString ? raw.display : undefined;
            const signsUTF8 = typeof rawDisplay === "string" && rawDisplay.toLowerCase() === "utf8";
            const message = signsUTF8 ? rawMessage : normalizedHexMessage(rawMessage);
            const display = messageDisplay(raw, isString, rawDisplay);
            normalizedParams = trustedOutboundRecord({
                message,
                messageEncoding: signsUTF8 ? "utf8" : "hex",
                ...(typeof display === "string" ? {display} : {}),
            });
            metadata.respondWithBuffer = true;
            break;
        }
        case "signTransaction": {
            const {transaction, message} = params || {};
            if (isTransactionObject(transaction)) {
                const adapter = transactionAdapter(transaction);
                const supplied = message === undefined
                    ? adapter.message
                    : normalizedTransactionMessage(message);
                if (supplied !== adapter.message) {
                    throw new ProviderRpcError(
                        4200,
                        mismatchedSolanaTransactionParams
                    );
                }
                normalizedParams = messagePayload(adapter.message);
                metadata.adapters = [adapter];
            } else if (message !== undefined) {
                const normalized = transaction === undefined
                    ? normalizedTransactionMessage(message)
                    : checkedTransactionMessage(wirePayloadBytes(transaction, invalidSolanaTransactionRequest), message);
                normalizedParams = messagePayload(normalized);
            } else {
                throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
            }
            break;
        }
        case "signAllTransactions": {
            const raw = params || {};
            const {messages: plural, message: singular} = raw;
            if (plural !== undefined && singular != null) {
                throw new ProviderRpcError(4200, ambiguousSolanaTransactionParams);
            }
            const values = plural === undefined ? singular : plural;
            const transactions = raw.transactions;
            if (isArrayNormally(transactions)) {
                const adapters = normalizedTransactionBatch(
                    transactions,
                    invalidSolanaTransactionBatchRequest
                );
                const messages = [];
                for (let index = 0; index < adapters.length; index += 1) {
                    messages.push(adapters[index].message);
                }
                if (plural !== undefined || singular != null) {
                    const supplied = normalizedMessages(values, invalidSolanaTransactionBatchRequest);
                    if (supplied.length !== messages.length) {
                        throw new ProviderRpcError(4200, mismatchedSolanaTransactionParams);
                    }
                    for (let index = 0; index < messages.length; index += 1) {
                        if (messages[index] !== supplied[index]) {
                            throw new ProviderRpcError(4200, mismatchedSolanaTransactionParams);
                        }
                    }
                }
                normalizedParams = messagesPayload(messages);
                metadata.adapters = adapters;
            } else {
                const messages = normalizedMessages(
                    values,
                    invalidSolanaTransactionBatchRequest
                );
                normalizedParams = messagesPayload(messages);
            }
            metadata.signatureCount = normalizedParams.messages.length;
            break;
        }
        case "signAndSendTransaction": {
            const raw = params || {};
            const normalized = createObjectNormally(null);
            const transaction = raw.transaction;
            const suppliedMessage = raw.message;
            if (transaction === undefined) {
                normalized.message = normalizedTransactionMessage(suppliedMessage);
            } else {
                const bytes = isTransactionObject(transaction)
                    ? serializedTransactionBytes(transaction)
                    : wirePayloadBytes(transaction, invalidSolanaTransactionRequest);
                normalized.transaction = typeof transaction === "string" ? transaction : requireBase58String(Base58.encode(bytes));
                if (suppliedMessage !== undefined) {
                    checkedTransactionMessage(bytes, suppliedMessage);
                }
            }
            const suppliedOptions = raw.options;
            if (suppliedOptions !== undefined) {
                const options = outboundDataSnapshot(suppliedOptions);
                if (options && typeof options === "object" && !isArrayNormally(options)) {
                    const selected = createObjectNormally(null);
                    for (const key of BigWalletProtocol.constants.WORKFLOW_POLICY.solanaSendOptionKeys) {
                        if (hasOwnProperty(options, key)) { selected[key] = options[key]; }
                    }
                    normalized.options = trustedOutboundRecord(selected);
                }
            }
            normalizedParams = trustedOutboundRecord(normalized);
            break;
        }
        default:
            throw new ProviderRpcError(
                4200,
                `Big Wallet does not support ${method}`
            );
    }
    return {metadata, params: normalizedParams};
}

function dispatchOperation(provider, record) {
    const state = getProviderState(provider);
    if (!state.runtime.owns(record)) { return false; }
    if (state.transport.isCurrent() !== true) {
        retire(provider, providerReplacementError());
        return false;
    }
    const method = record.metadata.method;
    if (method === "disconnect") { return dispatchDisconnect(state, record); }
    if (record.metadata.configurationOnly) {
        return state.publicKeyString ? state.runtime.resolve(record, {publicKey: state.publicKey})
            : rejectOperation(provider, record, new ProviderRpcError(4100, providerNotReadyMessage));
    }
    if (method !== "connect" && !state.publicKeyString) {
        rejectOperation(
            provider,
            record,
            new ProviderRpcError(4100, providerNotReadyMessage)
        );
        return false;
    }
    const previousAuthorization = record.metadata.authorization;
    if (previousAuthorization && (previousAuthorization.publicKey !== state.publicKeyString ||
        previousAuthorization.revision !== null && previousAuthorization.revision !== state.nativeRevision)) {
        rejectOperation(provider, record, new ProviderRpcError(4100, providerNotReadyMessage));
        return false;
    }
    const authorization = authorizationSnapshot(state);
    if (!isSafeIntegerNormally(authorization.revision) || authorization.revision < 0) {
        rejectOperation(provider, record, new ProviderRpcError(4100, providerNotReadyMessage));
        return false;
    }
    record.metadata.authorization = authorization;
    const message = {
        body: {
            object: record.payload,
            publicKey: authorization.publicKey || "",
        },
        id: record.wireId,
        name: method,
        observedRevision: authorization.revision,
        provider: "solana",
        providerGeneration: state.generation,
    };
    record.payload = undefined;
    if (!state.runtime.owns(record)) {
        return false;
    }
    if (state.transport.isCurrent() !== true) {
        retire(provider, providerReplacementError());
        return false;
    }
    let didPost = false;
    try {
        record.metadata.dispatched = true;
        didPost = state.transport.postRequest(message) === true;
    } catch (error) {
        rejectOperation(provider, record, error);
        return false;
    }
    if (!didPost) {
        retire(provider, providerReplacementError());
        return false;
    }
    return true;
}

function dispatchDisconnect(state, record) {
    const previousAuthorization = record.metadata.authorization;
    if (previousAuthorization && (
        (previousAuthorization.hasKnownAuthorization || previousAuthorization.publicKey !== null) &&
            previousAuthorization.publicKey !== state.publicKeyString ||
        previousAuthorization.revision !== null && previousAuthorization.revision !== state.nativeRevision
    )) {
        return state.runtime.reject(record, new ProviderRpcError(4100, providerNotReadyMessage));
    }
    record.metadata.authorization = authorizationSnapshot(state);
    let posted = false;
    try {
        record.metadata.dispatched = true;
        posted = state.transport.postDisconnect({
            id: record.wireId,
            observedRevision: record.metadata.authorization.revision,
            provider: "solana",
            providerGeneration: state.generation,
        }) === true;
    } catch (error) {
        state.runtime.reject(record, error);
        return false;
    }
    if (!posted) { state.runtime.reject(record, providerReplacementError()); }
    return posted;
}

function disconnectOperation(provider, authorization) {
    const state = getProviderState(provider);
    if (state.runtime.phase === "retired") {
        return Promise.resolve(true);
    }
    if (!authorizationMatches(state, authorization)) {
        return Promise.reject(new ProviderRpcError(4100, providerNotReadyMessage));
    }
    if (state.activeDisconnect &&
        state.runtime.owns(state.activeDisconnect) &&
        authorizationMatches(
            state,
            state.activeDisconnect.metadata.authorization
        )) {
        return state.activeDisconnect.promise;
    }
    const metadata = createMetadata("disconnect");
    let record;
    try {
        record = state.runtime.register({
            metadata,
        });
    } catch (error) {
        return Promise.reject(error);
    }
    state.activeDisconnect = record;
    record.promise.then(
        () => {
            if (state.activeDisconnect === record) {
                state.activeDisconnect = null;
            }
        },
        () => {
            if (state.activeDisconnect === record) {
                state.activeDisconnect = null;
            }
        }
    );
    metadata.authorization = authorization;
    if (state.runtime.phase === "ready") {
        dispatchOperation(provider, record);
    } else if (!state.runtime.enqueue(record)) {
        state.runtime.reject(record, providerReplacementError());
    }
    return record.promise;
}

function registerOperation(provider, method, params, authorization, configurationOnly = false) {
    const state = getProviderState(provider);
    const connectionEpoch = state.connectionEpoch;
    if (state.runtime.phase === "retired") {
        return Promise.reject(providerReplacementError());
    }
    if (state.transport.isCurrent() !== true) {
        retire(provider, providerReplacementError());
        return Promise.reject(providerReplacementError());
    }
    const normalized = normalizeRequest(method, params);
    normalized.metadata.authorization = method === "connect" ? null : authorization;
    normalized.metadata.configurationOnly = configurationOnly;
    normalized.metadata.connectionEpoch = connectionEpoch;
    if (state.runtime.phase === "retired" ||
        state.transport.isCurrent() !== true) {
        retire(provider, providerReplacementError());
        return Promise.reject(providerReplacementError());
    }
    const record = state.runtime.register({
        metadata: normalized.metadata,
        payload: trustedOutboundRecord(normalized.params === undefined ? {} : {params: normalized.params}),
    });
    if (state.runtime.phase === "ready") {
        dispatchOperation(provider, record);
    } else if (!state.runtime.enqueue(record)) {
        rejectOperation(provider, record, providerReplacementError());
    }
    return record.promise;
}

function signedResult(
    provider,
    record,
    encodedSignatures,
    approvalCommitted = false
) {
    const state = getProviderState(provider);
    const metadata = record.metadata;
    if (!operationIsCurrent(provider, record, approvalCommitted)) {
        rejectOperation(provider, record, new ProviderRpcError(4100, providerNotReadyMessage));
        return false;
    }
    if (metadata.signatureCount !== encodedSignatures.length) {
        rejectOperation(
            provider,
            record,
            new ProviderRpcError(4200, mismatchedSolanaTransactionSignatures)
        );
        return false;
    }
    let signatures;
    let signerPublicKey;
    try {
        signatures = [];
        for (let index = 0; index < encodedSignatures.length; index += 1) {
            signatures[index] = signatureBytes(encodedSignatures[index]);
        }
        if (!validPublicKeyString(metadata.authorization?.publicKey)) {
            throw providerReplacementError();
        }
        signerPublicKey = new PublicKey(metadata.authorization.publicKey);
    } catch (error) {
        rejectOperation(provider, record, error);
        return false;
    }
    if (!metadata.adapters) {
        if (metadata.method === "signAllTransactions") {
            const encoded = [];
            for (let index = 0; index < encodedSignatures.length; index += 1) {
                encoded[index] = encodedSignatures[index];
            }
            return state.runtime.resolve(record, {
                publicKey: signerPublicKey,
                signatures: encoded,
            });
        }
        const encoded = encodedSignatures[0];
        return state.runtime.resolve(record, {
            publicKey: signerPublicKey,
            signature: metadata.respondWithBuffer
                ? Utils.messageToBuffer(signatures[0])
                : encoded,
        });
    }
    if (metadata.adapters.length !== signatures.length) {
        rejectOperation(
            provider,
            record,
            new ProviderRpcError(4200, mismatchedSolanaTransactionSignatures)
        );
        return false;
    }
    try {
        applyTransactionSignatures(
            metadata.adapters,
            metadata.authorization.publicKey,
            signatures,
            () => {
                if (!operationIsCurrent(provider, record, approvalCommitted)) {
                    throw providerReplacementError();
                }
            }
        );
        let result = metadata.adapters[0].transaction;
        if (metadata.method === "signAllTransactions") {
            result = [];
            for (let index = 0; index < metadata.adapters.length; index += 1) {
                result[index] = metadata.adapters[index].transaction;
            }
        }
        const settled = state.runtime.resolve(
            record,
            result
        );
        if (!settled) { throw providerReplacementError(); }
        return true;
    } catch (error) {
        if (state.runtime.owns(record)) {
            rejectOperation(provider, record, error);
        }
        return false;
    }
}

function prepareConfiguration(provider, configuration, revision) {
    const state = providerState(provider);
    if (!state || state.runtime.phase === "retired" ||
        !isSafeIntegerNormally(revision) || revision < 0) { return null; }
    const publicKey = configuration?.publicKey ?? null;
    if (publicKey !== null && !validPublicKeyString(publicKey)) { return null; }
    if (state.nativeRevision !== null && revision < state.nativeRevision) {
        return {__proto__: null, ignored: true};
    }
    if (revision === state.nativeRevision && publicKey !== state.publicKeyString) {
        return null;
    }
    return {
        __proto__: null,
        publicKey, revision,
        wrapper: publicKey === state.publicKeyString && revision === state.nativeRevision ? state.publicKey :
            publicKey === null ? null : new PublicKey(publicKey),
    };
}

function commitConfiguration(provider, prepared) {
    const state = providerState(provider);
    if (!state || !prepared || prepared.ignored || state.runtime.phase === "retired") {
        return null;
    }
    const previousKey = state.publicKeyString;
    const wasConnected = state.isConnected;
    if (state.nativeRevision === null) {
        const authorization = state.bootstrapRequestAuthorization;
        if (!authorization.hasKnownAuthorization && authorization.publicKey === null) {
            authorization.publicKey = prepared.publicKey;
        }
        authorization.revision = prepared.revision;
        authorization.hasKnownAuthorization = true;
    }
    state.publicKeyString = prepared.publicKey;
    state.publicKey = prepared.wrapper;
    state.isConnected = prepared.publicKey !== null;
    if (!wasConnected && state.isConnected) { state.connectionEpoch += 1; }
    if (state.nativeRevision !== prepared.revision) { state.notificationEpoch += 1; }
    state.nativeRevision = prepared.revision;
    state.hasKnownAuthorization = true;
    state.runtime.activate();
    return {
        epoch: state.notificationEpoch,
        accountChanged: previousKey !== state.publicKeyString,
        connected: !wasConnected && state.isConnected,
        disconnected: wasConnected && !state.isConnected,
    };
}

function emitConfiguration(provider, change) {
    const state = providerState(provider);
    if (!state || !change) { return; }
    const current = () => state.runtime.phase !== "retired" &&
        state.notificationEpoch === change.epoch && state.transport.isCurrent() === true;
    if (change.accountChanged && current()) {
        emitProvider(provider, "accountChanged", state.publicKey);
        if (current()) { notifyAccountChange(provider); }
    }
    if (change.connected && current()) { emitProvider(provider, "connect", state.publicKey); }
    if (change.disconnected && current()) { emitProvider(provider, "disconnect"); }
}

function finishConfiguration(provider, change) {
    const state = providerState(provider);
    if (!state || !change || state.runtime.phase === "retired" ||
        state.notificationEpoch !== change.epoch) { return; }
    state.runtime.drain(record => dispatchOperation(provider, record));
}

function currentProviderState(provider) {
    const state = providerState(provider);
    if (!state || state.runtime.phase === "retired") {
        return null;
    }
    if (state.transport.isCurrent() !== true) {
        retire(provider, providerReplacementError());
        return null;
    }
    return state;
}

function applyDecodedEnvelope(provider, envelope) {
    const state = currentProviderState(provider);
    if (!state) { return false; }
    if (envelope.kind === "configurationError") {
        const error = normalizeSolanaProviderError(envelope.error);
        if (!state.runtime.failLoading(error)) { return false; }
        const wasConnected = state.isConnected;
        state.isConnected = false;
        if (wasConnected) { emitProvider(provider, "disconnect"); }
        return true;
    }
    const record = state.runtime.operation(envelope.id);
    if (!record || !state.runtime.owns(record) ||
        record.metadata.dispatched !== true) {
        return false;
    }
    const expectedName = record.metadata.method === "disconnect"
        ? ["disconnect", "revokePermissions"]
        : [record.metadata.method];
    if (envelope.name !== expectedName[0] &&
        envelope.name !== expectedName[1]) {
        return state.runtime.reject(
            record,
            new ProviderRpcError(-32603, malformedSolanaResponse)
        );
    }
    if (envelope.kind === "error") {
        return state.runtime.reject(
            record,
            normalizeSolanaProviderError(
                envelope.error,
                envelope.error?.code,
                getOwnPropertyDescriptorNormally(envelope.error, "data")
                    ? nativeJSONClone(envelope.error.data)
                    : undefined
            )
        );
    }
    if (record.metadata.method === "disconnect") {
        if (envelope.kind !== "result") {
            return state.runtime.reject(
                record,
                new ProviderRpcError(-32603, malformedSolanaResponse)
            );
        }
        return state.runtime.resolve(record, true);
    }
    if (envelope.kind === "result" && record.metadata.method === "signAllTransactions") {
        if (!isArrayNormally(envelope.result) ||
            envelope.result.length === 0 ||
            envelope.result.length > maximumTransactionBatchSize) {
            rejectOperation(
                provider,
                record,
                new ProviderRpcError(4200, invalidSolanaSignatureResponse)
            );
            return false;
        }
        return signedResult(
            provider,
            record,
            envelope.result,
            envelope.approvalCommitted === true
        );
    }
    if (envelope.kind !== "result") {
        return state.runtime.reject(
            record,
            new ProviderRpcError(-32603, malformedSolanaResponse)
        );
    }
    if (record.metadata.method === "connect") {
        const publicKeyValue = envelope.result?.publicKey;
        if (!validPublicKeyString(publicKeyValue)) {
            return state.runtime.reject(
                record,
                new ProviderRpcError(4100, providerNotReadyMessage)
            );
        }
        const resultPublicKey = new PublicKey(publicKeyValue);
        if (envelope.approvalCommitted !== true && (state.publicKeyString !== publicKeyValue ||
            (envelope.state ? envelope.state.revisions.solana !== state.nativeRevision :
                !authorizationMatches(state, record.metadata.authorization)))) {
            return rejectOperation(provider, record, new ProviderRpcError(4100, providerNotReadyMessage));
        }
        const settled = state.runtime.resolve(record, {
            publicKey: state.publicKeyString === publicKeyValue ? state.publicKey : resultPublicKey,
        });
        if (settled && currentProviderState(provider) === state && state.isConnected &&
            state.publicKeyString === publicKeyValue &&
            state.connectionEpoch === record.metadata.connectionEpoch) {
            emitProvider(provider, "connect", state.publicKey);
        }
        return settled;
    }
    const value = envelope.result;
    if (record.metadata.method === "signMessage" ||
        record.metadata.method === "signTransaction" ||
        record.metadata.method === "signAndSendTransaction") {
        if (typeof value !== "string") {
            rejectOperation(
                provider,
                record,
                new ProviderRpcError(4200, invalidSolanaSignatureResponse)
            );
            return false;
        }
        return signedResult(
            provider,
            record,
            [value],
            envelope.approvalCommitted === true
        );
    }
    return state.runtime.resolve(record, envelope.result);
}

function retire(provider, error = providerReplacementError()) {
    const state = providerState(provider);
    if (!state || state.runtime.phase === "retired") { return 0; }
    const hadAccount = state.publicKeyString !== null;
    const wasConnected = state.isConnected;
    const count = state.runtime.retire(error);
    state.activeDisconnect = null;
    state.notificationEpoch += 1;
    commitPublicKey(state, null);
    state.isConnected = false;
    if (hadAccount) {
        emitProvider(provider, "accountChanged", null);
        notifyAccountChange(provider);
    }
    if (wasConnected) { emitProvider(provider, "disconnect"); }
    state.notificationListener = null;
    return count;
}

function snapshot(provider) {
    const state = providerState(provider);
    if (!state) { return null; }
    const publicKey = state.publicKeyString;
    if (publicKey !== null && !validPublicKeyString(publicKey)) { return null; }
    return freezeObjectNormally({
        nativeRevision: state.nativeRevision,
        hasKnownAuthorization: state.hasKnownAuthorization,
        isConnected: state.isConnected === true && publicKey !== null,
        publicKey,
    });
}

function isReady(provider) {
    return providerState(provider)?.runtime.phase === "ready";
}

function initialAuthorization(initialState) {
    let initial = createObjectNormally(null);
    if (initialState && typeof initialState === "object") {
        try {
            initial = outboundDataSnapshot(initialState);
        } catch {
        }
    }
    const publicKeyString = validPublicKeyString(initial.publicKey) ? initial.publicKey : null;
    return {
        nativeRevision: null,
        hasKnownAuthorization: getOwnPropertyDescriptorNormally(initial, "hasKnownAuthorization")?.value === true,
        isConnected: publicKeyString !== null && initial.isConnected === true,
        publicKey: publicKeyString === null ? null : new PublicKey(publicKeyString),
        publicKeyString,
    };
}

class BigWalletSolana {

    constructor(providerGeneration, transport, initialState = null) {
        if (typeof providerGeneration !== "string" ||
            providerGeneration.length === 0) {
            throw new TypeError("Invalid Solana provider generation");
        }
        const authorization = initialAuthorization(initialState);
        setProviderState(this, {
            activeDisconnect: null,
            bootstrapRequestAuthorization: authorizationSnapshot(authorization),
            connectionEpoch: 0,
            notificationEpoch: 0,
            generation: providerGeneration,
            runtime: new OperationRuntime(providerGeneration, {
                firstWireId: 2,
                wireIdStep: 2,
            }),
            notificationListener: null,
            transport,
            ...authorization,
        });
        definePropertyNormally(this, "isPhantom", {
            configurable: true,
            enumerable: true,
            value: true,
            writable: true,
        });
        definePropertyNormally(this, "isBigWallet", {
            configurable: true,
            enumerable: true,
            value: true,
            writable: true,
        });
        this.connect = this.connect.bind(this);
        this.disconnect = this.disconnect.bind(this);
        this.request = this.request.bind(this);
        this.signMessage = this.signMessage.bind(this);
        this.signTransaction = this.signTransaction.bind(this);
        this.signAllTransactions = this.signAllTransactions.bind(this);
        this.signAndSendTransaction = this.signAndSendTransaction.bind(this);
        this.standardSignMessage = this.standardSignMessage.bind(this);
        this.standardSignTransaction = this.standardSignTransaction.bind(this);
        this.standardSignAndSendTransaction =
            this.standardSignAndSendTransaction.bind(this);
    }

    get providerGeneration() {
        return getProviderState(this).generation;
    }

    get publicKey() {
        return getProviderState(this).publicKey;
    }

    set publicKey(_) {}

    get isConnected() {
        return getProviderState(this).isConnected;
    }

    set isConnected(_) {}

    get didGetLatestConfiguration() {
        return isReady(this);
    }

    set didGetLatestConfiguration(_) {}

    get retired() {
        return getProviderState(this).runtime.phase === "retired";
    }

    set retired(value) {
        if (value === true) { retire(this); }
    }

    connect(params) {
        return this.request({method: "connect", params});
    }

    request(payload) {
        try {
            const authorization = requestAuthorization(getProviderState(this));
            const shell = outboundDataSnapshot({
                id: payload?.id,
                method: payload?.method,
            });
            if (shell.method === "disconnect") {
                return disconnectOperation(this, authorization);
            }
            return registerOperation(
                this,
                shell.method,
                payload?.params,
                authorization
            );
        } catch (error) {
            return Promise.reject(error);
        }
    }

    disconnect() {
        return disconnectOperation(this, requestAuthorization(getProviderState(this)));
    }

    externalDisconnect() {
        return this.disconnect();
    }

    retire(error) {
        return retire(this, error);
    }

    signMessage(message, display) {
        const params = {__proto__: null, message};
        if (typeof display !== "undefined") { params.display = display; }
        return this.request({method: "signMessage", params});
    }

    signTransactionPayload(message) {
        return {method: "signTransaction", params: {message}};
    }

    signTransaction(transaction) {
        return this.request({
            method: "signTransaction",
            params: {transaction},
        });
    }

    signAllTransactions(transactions) {
        return this.request({
            method: "signAllTransactions",
            params: {transactions},
        });
    }

    signAndSendTransaction(transaction, options) {
        const params = {__proto__: null, transaction};
        if (typeof options !== "undefined") { params.options = options; }
        return this.request({method: "signAndSendTransaction", params});
    }

    accountState() {
        const state = getProviderState(this);
        const {publicKeyString: address, nativeRevision} = state;
        if (address === null) { return null; }
        const bytes = new Uint8Array(Base58.decode(address));
        if (state.publicKeyString !== address || state.nativeRevision !== nativeRevision) {
            throw providerReplacementError();
        }
        return {address, publicKey: bytes};
    }

    assertStandardAccount(account) {
        const address = getProviderState(this).publicKeyString;
        if (!address || !account || account.address !== address) {
            throw new ProviderRpcError(4100, providerNotReadyMessage);
        }
    }

    assertSupportedStandardChain(chain, isRequired) {
        if ((!isRequired && typeof chain === "undefined") ||
            (chain === solanaMainnetChain || chain === solanaDevnetChain ||
                chain === solanaTestnetChain)) {
            return;
        }
        throw new ProviderRpcError(4200, unsupportedSolanaChain);
    }

    standardBytesSnapshot(value, message) {
        return bytesSnapshot(value, message);
    }

    standardSignatureBytes(value) {
        const signature = bytesSnapshot(value, invalidSolanaSignatureResponse);
        if (signature.length !== 64) {
            throw new ProviderRpcError(4200, invalidSolanaSignatureResponse);
        }
        return signature;
    }

    standardBase58Signature(value) {
        return this.standardSignatureBytes(signatureBytes(value));
    }

    standardSignAndSendOptions(rawOptions, chain) {
        const options = outboundDataSnapshot(rawOptions ?? {});
        if (!options || typeof options !== "object" || isArrayNormally(options) ||
            (typeof options.mode !== "undefined" && options.mode !== "serial")) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionOptions);
        }
        return {__proto__: null, ...options, bigWalletCluster: chain};
    }

    signerDetailsForMessage(messageBytes, publicKeyBytes) {
        if (messageBytes.length === 0) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        const firstByte = messageBytes[0];
        let requiredSignaturesCount;
        let accountCountOffset;
        if ((firstByte & 0x80) === 0) {
            requiredSignaturesCount = firstByte;
            accountCountOffset = 3;
        } else {
            const version = firstByte & 0x7f;
            if (version !== 0 || messageBytes.length < 4) {
                throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
            }
            requiredSignaturesCount = messageBytes[1];
            accountCountOffset = 4;
        }
        const accountCount = decodeShortVec(
            messageBytes,
            accountCountOffset
        );
        if (accountCount.value < requiredSignaturesCount) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        const accountKeysStart = accountCount.offset;
        if (accountKeysStart + accountCount.value * 32 > messageBytes.length) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        for (let index = 0; index < requiredSignaturesCount; index += 1) {
            const keyOffset = accountKeysStart + index * 32;
            let matches = true;
            for (let byteIndex = 0; byteIndex < 32; byteIndex += 1) {
                if (messageBytes[keyOffset + byteIndex] !==
                    publicKeyBytes[byteIndex]) {
                    matches = false;
                    break;
                }
            }
            if (matches) {
                return {requiredSignaturesCount, signerIndex: index};
            }
        }
        throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
    }

    preparedStandardTransaction(transaction) {
        const transactionBytes = transactionBytesSnapshot(transaction);
        const {signatureCount, signaturesStart, messageStart} = transactionMessageLayout(transactionBytes);
        const address = getProviderState(this).publicKeyString;
        if (!address) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        const messageBytes = transactionBytes.slice(messageStart);
        const signer = this.signerDetailsForMessage(
            messageBytes,
            new Uint8Array(Base58.decode(address))
        );
        if (signatureCount !== signer.requiredSignaturesCount ||
            signer.signerIndex >= signatureCount) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionRequest);
        }
        return {
            messageBytes,
            signatureOffset: signaturesStart + signer.signerIndex * 64,
            transactionBytes,
        };
    }

    async standardSignMessage(...inputs) {
        if (inputs.length > maximumTransactionBatchSize) {
            throw new ProviderRpcError(4200, invalidSolanaMessageRequest);
        }
        let authorization = requestAuthorization(getProviderState(this));
        const prepared = [];
        for (let index = 0; index < inputs.length; index += 1) {
            const input = inputs[index];
            this.assertStandardAccount(input?.account);
            prepared[index] = bytesSnapshot(
                input?.message,
                invalidSolanaMessageRequest,
                0,
                maximumMessageSnapshotBytes
            );
        }
        if (prepared.length > 0 && authorization.revision === null) {
            authorization = await bootstrapAuthorization(this, authorization);
        }
        const outputs = [];
        for (let index = 0; index < prepared.length; index += 1) {
            const message = prepared[index];
            requireAuthorization(this, authorization);
            const response = await this.signMessage(message);
            outputs[index] = {
                signedMessage: message,
                signature: this.standardSignatureBytes(response.signature),
            };
        }
        return outputs;
    }

    async standardSignTransaction(...inputs) {
        if (inputs.length > maximumTransactionBatchSize) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionBatchRequest);
        }
        let authorization = requestAuthorization(getProviderState(this));
        const prepared = [];
        for (let index = 0; index < inputs.length; index += 1) {
            const input = inputs[index];
            this.assertStandardAccount(input?.account);
            this.assertSupportedStandardChain(input?.chain, false);
            prepared[index] = this.preparedStandardTransaction(
                input?.transaction
            );
        }
        if (prepared.length > 0 && authorization.revision === null) {
            authorization = await bootstrapAuthorization(this, authorization);
        }
        const outputs = [];
        for (let index = 0; index < prepared.length; index += 1) {
            const transaction = prepared[index];
            requireAuthorization(this, authorization);
            const payload = this.signTransactionPayload(requireBase58String(
                Base58.encode(transaction.messageBytes)
            ));
            requireAuthorization(this, authorization);
            const response = await this.request(payload);
            const signature = this.standardBase58Signature(response.signature);
            const signedTransaction = new Uint8Array(
                transaction.transactionBytes
            );
            signedTransaction.set(signature, transaction.signatureOffset);
            outputs[index] = {signedTransaction};
        }
        return outputs;
    }

    async standardSignAndSendTransaction(...inputs) {
        if (inputs.length > maximumTransactionBatchSize) {
            throw new ProviderRpcError(4200, invalidSolanaTransactionBatchRequest);
        }
        let authorization = requestAuthorization(getProviderState(this));
        const prepared = [];
        for (let index = 0; index < inputs.length; index += 1) {
            const input = inputs[index];
            this.assertStandardAccount(input?.account);
            const chain = input?.chain;
            this.assertSupportedStandardChain(chain, true);
            prepared[index] = {
                transaction: transactionBytesSnapshot(input?.transaction),
                options: this.standardSignAndSendOptions(input?.options, chain),
            };
        }
        if (prepared.length > 0 && authorization.revision === null) {
            authorization = await bootstrapAuthorization(this, authorization);
        }
        const outputs = [];
        for (let index = 0; index < prepared.length; index += 1) {
            requireAuthorization(this, authorization);
            const response = await this.signAndSendTransaction(
                prepared[index].transaction,
                prepared[index].options
            );
            outputs[index] = {
                signature: this.standardBase58Signature(response.signature),
            };
        }
        return outputs;
    }
}

BigWalletSolana.retire = retire;
BigWalletSolana.snapshot = snapshot;
BigWalletSolana.isReady = isReady;

export { applyDecodedEnvelope, prepareConfiguration, commitConfiguration, emitConfiguration, finishConfiguration, isReady, retire, snapshot, subscribeNotifications };
export default BigWalletSolana;

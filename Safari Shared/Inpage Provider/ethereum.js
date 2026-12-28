// ∅ 2026 lil org

"use strict";

import {
    applyFunction,
    createObjectNormally,
    freezeObjectNormally,
    isArrayNormally,
    isSafeIntegerNormally,
    hasOwnProperty,
} from "./intrinsics";

import ProviderRpcError, {
    normalizeEthereumProviderError,
    providerReplacementError,
} from "./error";
import OperationRuntime from "./operation_runtime";
import {
    nativeJSONClone,
    neutralizeSnapshot,
    outboundDataSnapshot,
    outboundJSONSerialize,
    trustedOutboundRecord,
} from "./outbound_snapshot";
import Utils from "./utils";
import BigWalletBridgeWire from "../Resources/bridge_wire";

const objectKeysNormally = Object.keys;
const isFiniteNumber = Number.isFinite;
const stringStartsWithNormally = String.prototype.startsWith;
const stringToLowerCaseNormally = String.prototype.toLowerCase;
const bigIntegerNormally = BigInt;
const bigIntegerToStringNormally = BigInt.prototype.toString;
const setTimeoutNormally = setTimeout;
const arrayIncludesNormally = Array.prototype.includes;
const providerStates = new WeakMap;
const invalidParametersMessage = "Invalid parameters";
const providerStateMessage = "Failed to update provider state";
const authorizationChangedMessage =
    "Authorization changed while the request was pending";

function stateFor(provider) {
    return providerStates.get(provider);
}

function invalidParameters() {
    return new ProviderRpcError(-32602, invalidParametersMessage);
}

function invalidRequest() {
    return new ProviderRpcError(-32600, "Invalid request");
}

function providerStateError() {
    return new ProviderRpcError(-32603, providerStateMessage);
}

function authorizationChangedError() {
    return new ProviderRpcError(4100, authorizationChangedMessage);
}

function reportListenerError(error) {
    try {
        console.error("Big Wallet: Ethereum listener failed", error);
    } catch {
    }
}

function normalizedNetworkVersion(chainId) {
    const value = applyFunction(bigIntegerNormally, undefined, [chainId]);
    return applyFunction(bigIntegerToStringNormally, value, []);
}

function normalizedAddress(address) {
    return typeof address === "string" ? applyFunction(stringToLowerCaseNormally, address, []) : "";
}

function validChainId(chainId) {
    return BigWalletBridgeWire.isCanonicalEthereumChainId(chainId);
}

function transportIsCurrent(state) {
    return state.transport.isCurrent() === true;
}

function emitSafely(provider, eventName, values, isCurrent = null) {
    const listener = stateFor(provider)?.notificationListener;
    if (typeof listener !== "function" || isCurrent && !isCurrent()) {
        return false;
    }
    try {
        applyFunction(listener, provider, [{kind: "event", name: eventName, args: values}]);
    } catch (error) {
        reportListenerError(error);
    }
    return true;
}

function withReadyState(provider, listener) {
    const state = stateFor(provider);
    if (!state || typeof listener !== "function" ||
        !isReady(provider) || !transportIsCurrent(state)) {
        return false;
    }
    const payload = freezeObjectNormally({chainId: state.chainId});
    try {
        return applyFunction(listener, undefined, [payload]) === true;
    } catch (error) {
        reportListenerError(error);
        return false;
    }
}

function subscribeNotifications(provider, listener) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired" || typeof listener !== "function") {
        return () => {};
    }
    state.notificationListener = listener;
    return () => {
        if (state.notificationListener === listener) {
            state.notificationListener = null;
        }
    };
}

function notifyReadiness(provider, flushed) {
    const state = stateFor(provider);
    const listener = state?.notificationListener;
    if (!state || state.runtime.phase === "retired" || typeof listener !== "function") { return; }
    try {
        applyFunction(listener, undefined, [freezeObjectNormally({kind: "readiness", flushed})]);
    } catch (error) {
        reportListenerError(error);
    }
}

function authorizationSnapshot(state) {
    return {
        revision: state.nativeRevision,
        address: state.address,
    };
}

function authorizationIsCurrent(state, authorization) {
    return authorization?.revision === state.nativeRevision &&
        authorization.address === state.address;
}

function signingResponse(name) {
    return name === "signPersonalMessage" ||
        name === "signTypedMessage" || name === "signTransaction";
}

function responseValue(record, result) {
    if (!record.metadata.wrapResult) { return result; }
    return {
        id: typeof record.originalId === "undefined"
            ? record.wireId
            : record.originalId,
        jsonrpc: "2.0",
        result,
    };
}

function settleResult(state, record, result) {
    return state.runtime.resolve(record, responseValue(record, result));
}

function decodedProviderError(error) {
    try {
        const data = hasOwnProperty(error, "data") ? error.data : undefined;
        return normalizeEthereumProviderError(error, undefined,
            data !== null && typeof data === "object" ? nativeJSONClone(data) : data);
    } catch {
        return providerStateError();
    }
}

function normalizeRequestPayload(payload, versionedBatchRequest) {
    if (!payload || typeof payload !== "object") {
        throw invalidRequest();
    }
    let method;
    try { method = payload.method; } catch { throw invalidRequest(); }
    if (typeof method !== "string" || method.length === 0) {
        throw invalidRequest();
    }
    const normalized = createObjectNormally(null);
    normalized.method = method;
    if (method === "eth_sign" && !versionedBatchRequest) { return normalized; }
    try {
        const params = payload.params;
        if (typeof params !== "undefined") { normalized.params = nativeJSONClone(params); }
    } catch {
        throw invalidParameters();
    }
    return normalized;
}

function operationMetadata(wrapResult, baseline) {
    return {
        authorization: null,
        baseline,
        dispatched: false,
        responseName: null,
        wrapResult,
    };
}

function requireCurrentProvider(provider, state) {
    if (!state || state !== stateFor(provider) || state.runtime.phase === "retired") {
        throw providerReplacementError();
    }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        throw providerReplacementError();
    }
}

function registerOperation(provider, state, payload, {originalId, baseline, wrapResult}) {
    requireCurrentProvider(provider, state);
    const approval = payload.method === "eth_sendTransaction" || payload.method === "wallet_addEthereumChain";
    try {
        neutralizeSnapshot(payload.params, approval ? BigWalletBridgeWire.maximumApprovalDepth + 1 : undefined);
    } catch {
        throw invalidParameters();
    }
    if (payload.method === "eth_sign") {
        throw new ProviderRpcError(4200, "Big Wallet does not support eth_sign");
    }
    if (payload.method === "eth_requestAccounts") {
        delete payload.params;
    } else if (approval) {
        const name = payload.method === "eth_sendTransaction" ? "signTransaction" : "addEthereumChain";
        const source = isArrayNormally(payload.params) ? requireParameter(payload.params, 0) : null;
        const result = BigWalletBridgeWire.ethereumApprovalParameters(name, source);
        if (result.error) { throw normalizeEthereumProviderError(result.error); }
        payload.params = [neutralizeSnapshot(result.object)];
    } else if (payload.method === "wallet_switchEthereumChain" && isArrayNormally(payload.params)) {
        const chain = requireParameter(payload.params, 0);
        if (chain && typeof chain === "object" && !isArrayNormally(chain)) {
            if (!hasOwnProperty(chain, "chainId")) { throw invalidParameters(); }
            payload.params = [{__proto__: null, chainId: chain.chainId}];
        }
    }
    const record = state.runtime.register({
        metadata: operationMetadata(wrapResult, baseline),
        originalId,
        payload,
    });
    if (state.runtime.phase === "ready") {
        try {
            dispatchOperation(provider, record);
        } catch (error) {
            state.runtime.reject(record, error);
        }
    } else if (!state.runtime.enqueue(record)) {
        state.runtime.reject(record, normalizeEthereumProviderError(BigWalletBridgeWire.rpcAdmissionError("busy")));
    }
    return record;
}

function authorizationBaseline(state) {
    return {
        expectedAddress: state?.hasKnownAuthorization ? state.address : null,
        expectedChainId: state?.hasKnownAuthorization ? state.chainId : null,
        expectedTransactionChainId: state && (state.hasCopiedStateBaseline || state.nativeRevision !== null)
            ? state.chainId : null,
        expectedRevision: state?.nativeRevision ?? null,
    };
}

function requestBaseline(state) {
    return state?.nativeRevision === null ? state.bootstrapBaseline : authorizationBaseline(state);
}

function requestOperation(provider, payload, wrapResult = false) {
    try {
        const state = stateFor(provider);
        const baseline = requestBaseline(state);
        const originalId = payload?.id;
        requireCurrentProvider(provider, state);
        const normalized = normalizeRequestPayload(payload, false);
        return registerOperation(provider, state, normalized, {baseline, originalId, wrapResult}).promise;
    } catch (error) {
        return Promise.reject(error);
    }
}

function batchOperation(provider, payload, index, baseline) {
    let id = null;
    let pending;
    let notification = false;
    try {
        const state = stateFor(provider);
        let request;
        let originalId;
        let versionedBatchRequest;
        try {
            request = payload[index];
            originalId = request?.id;
            if (originalId !== undefined && originalId !== null &&
                typeof originalId !== "string" && !isFiniteNumber(originalId)) {
                throw invalidRequest();
            }
            id = originalId ?? null;
            versionedBatchRequest = request !== null && typeof request === "object" && "jsonrpc" in request;
            if (versionedBatchRequest && request.jsonrpc !== "2.0") { throw invalidRequest(); }
        } catch {
            throw invalidRequest();
        }
        if (!versionedBatchRequest || originalId !== undefined) { requireCurrentProvider(provider, state); }
        const normalized = normalizeRequestPayload(request, versionedBatchRequest);
        if (versionedBatchRequest) {
            if (isArrayNormally(request) || normalized.params === null ||
                (normalized.params !== undefined && typeof normalized.params !== "object")) {
                throw invalidRequest();
            }
            notification = originalId === undefined;
        }
        const record = registerOperation(provider, state, normalized, {
            baseline,
            originalId, wrapResult: true,
        });
        if (originalId === undefined) { id = record.wireId; }
        pending = record.promise;
    } catch (error) {
        pending = Promise.reject(error);
    }
    if (notification) { return pending.then(() => undefined, () => undefined); }
    return pending.catch(error => {
        const code = error != null && hasOwnProperty(error, "code") ? error.code : undefined;
        const message = error != null && hasOwnProperty(error, "message") ? error.message : undefined;
        const data = error != null && hasOwnProperty(error, "data") ? error.data : undefined;
        const failure = {
            code: BigWalletBridgeWire.isMessage("ErrorCode", code) ? code : -32603,
            message: typeof message === "string" ? message : "Big Wallet request failed",
        };
        if (data !== undefined) { failure.data = data; }
        return {jsonrpc: "2.0", id, error: failure};
    });
}

function paramsFor(record) {
    return isArrayNormally(record.payload.params)
        ? record.payload.params
        : [];
}

function requireParameter(params, index) {
    if (!hasOwnProperty(params, index)) { throw invalidParameters(); }
    return params[index];
}

function requireMessageSigner(state, address) {
    if (typeof address !== "string" || !/^(?:0x)?[0-9a-fA-F]{40}$/.test(address)) {
        throw invalidParameters();
    }
    const canonical = value => normalizedAddress(value.length === 40 ? "0x" + value : value);
    if (canonical(address) !== canonical(state.address)) {
        throw new ProviderRpcError(4100, "The requested signing account is not authorized");
    }
}

function localAccounts(state) {
    return state.address ? [state.address] : [];
}

function validAccountResult(value) {
    if (!isArrayNormally(value)) { return false; }
    for (let index = 0; index < value.length; index += 1) {
        if (!hasOwnProperty(value, index) || typeof value[index] !== "string") {
            return false;
        }
    }
    return true;
}

function setDispatchAuthorization(state, record) {
    record.metadata.authorization = authorizationSnapshot(state);
}

function walletMessage(state, record, name, data) {
    const requiresSnapshot = (name === "signPersonalMessage" &&
        typeof data.data !== "string") ||
        isArrayNormally(data);
    return {
        address: state.address,
        chainId: state.chainId,
        data: requiresSnapshot
            ? outboundDataSnapshot(data)
            : trustedOutboundRecord(data),
        generation: state.runtime.generation,
        id: record.wireId,
        kind: "request",
        name,
        observedRevision: record.metadata.authorization.revision,
        provider: "ethereum",
    };
}

function postWalletRequest(provider, state, record, name, data) {
    if (!isSafeIntegerNormally(state.nativeRevision) || state.nativeRevision < 0) { throw providerStateError(); }
    setDispatchAuthorization(state, record);
    record.metadata.responseName = name;
    const message = walletMessage(state, record, name, data);
    delete record.payload.params;
    const baseline = record.metadata.baseline;
    if (signingResponse(name) && (
        baseline.expectedAddress !== null && baseline.expectedAddress !== state.address ||
        baseline.expectedChainId !== null && baseline.expectedChainId !== state.chainId ||
        baseline.expectedRevision !== null && baseline.expectedRevision !== state.nativeRevision ||
        !authorizationIsCurrent(state, record.metadata.authorization)
    )) {
        throw authorizationChangedError();
    }
    if (!state.runtime.owns(record)) { return false; }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        return false;
    }
    let posted;
    try {
        record.metadata.dispatched = true;
        posted = state.transport.postRequest(message);
    } catch (error) {
        state.runtime.reject(record, error);
        return false;
    }
    if (posted === false) {
        retire(provider, providerReplacementError());
        return false;
    }
    return true;
}

function validPermissions(params) {
    if (params.length !== 1 || !params[0] ||
        typeof params[0] !== "object" || isArrayNormally(params[0])) {
        return false;
    }
    const keys = objectKeysNormally(params[0]);
    return keys.length === 1 && keys[0] === "eth_accounts" &&
        !!params[0].eth_accounts &&
        typeof params[0].eth_accounts === "object" &&
        !isArrayNormally(params[0].eth_accounts);
}

function postPermissionRevocation(provider, state, record) {
    const params = paramsFor(record);
    if (!validPermissions(params)) { throw invalidParameters(); }
    delete record.payload.params;
    const baseline = record.metadata.baseline;
    if (baseline.expectedAddress !== null && baseline.expectedAddress !== state.address ||
        baseline.expectedRevision !== null && baseline.expectedRevision !== state.nativeRevision) {
        throw authorizationChangedError();
    }
    setDispatchAuthorization(state, record);
    record.metadata.responseName = "revokePermissions";
    const message = {
        address: state.address,
        generation: state.runtime.generation,
        id: record.wireId,
        kind: "disconnect",
        observedRevision: record.metadata.authorization.revision,
        provider: "ethereum",
    };
    if (!state.runtime.owns(record)) { return false; }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        return false;
    }
    let posted;
    try {
        record.metadata.dispatched = true;
        posted = state.transport.postDisconnect(message);
    } catch (error) {
        state.runtime.reject(record, error);
        return false;
    }
    if (posted === false) {
        retire(provider, providerReplacementError());
        return false;
    }
    return true;
}

function rpcMessage(chainId, wireId, normalizedPayload) {
    const request = createObjectNormally(null);
    request.id = wireId;
    request.jsonrpc = "2.0";
    request.method = normalizedPayload.method;
    if (hasOwnProperty(normalizedPayload, "params")) {
        request.params = normalizedPayload.params;
    }
    const message = createObjectNormally(null);
    message.body = outboundJSONSerialize(request);
    message.chainId = chainId;
    message.id = wireId;
    message.subject = "rpc";
    return message;
}

function dispatchRPC(provider, state, record) {
    const baseline = record.metadata.baseline;
    const knownRead = applyFunction(arrayIncludesNormally, BigWalletBridgeWire.RPC_POLICY.knownReadMethods, [record.payload.method]);
    const expectedChainId = knownRead ? baseline.expectedChainId : baseline.expectedTransactionChainId;
    if (expectedChainId !== null && expectedChainId !== state.chainId) {
        throw authorizationChangedError();
    }
    setDispatchAuthorization(state, record);
    record.metadata.responseName = null;
    const message = rpcMessage(state.chainId, record.wireId, record.payload);
    delete record.payload.params;
    if (BigWalletBridgeWire.rpcRequestByteCount(message.body) === null) {
        const error = BigWalletBridgeWire.rpcAdmissionError("request_too_large");
        return state.runtime.reject(record, new ProviderRpcError(error.code, error.message, error.data));
    }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        return false;
    }
    record.metadata.dispatched = true;
    const posted = state.transport.postRPC(message, state.runtime.generation);
    if (posted === false) {
        retire(provider, providerReplacementError());
        return false;
    }
    return true;
}

function dispatchOperation(provider, record) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired" || !state.runtime.owns(record)) { return false; }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        return false;
    }
    const method = record.payload.method;
    const params = paramsFor(record);
    const baseline = record.metadata.baseline;
    if (baseline.expectedAddress !== null &&
        baseline.expectedAddress !== state.address &&
        (method === "personal_sign" ||
            applyFunction(stringStartsWithNormally, method, ["eth_signTypedData"]) || method === "eth_sendTransaction")) {
        throw authorizationChangedError();
    }
    if (method === "eth_sendTransaction" &&
        baseline.expectedTransactionChainId !== null &&
        baseline.expectedTransactionChainId !== state.chainId) {
        throw authorizationChangedError();
    }
    switch (method) {
        case "eth_accounts":
            return settleResult(state, record, localAccounts(state));
        case "eth_coinbase":
            return settleResult(state, record, state.address);
        case "net_version":
            return settleResult(state, record, state.networkVersion);
        case "eth_chainId":
            return settleResult(state, record, state.chainId);
        case "wallet_getPermissions":
            return settleResult(state, record, state.address ? [{parentCapability: "eth_accounts"}] : []);
        case "wallet_requestPermissions":
            if (!validPermissions(params)) { throw invalidParameters(); }
            return postWalletRequest(provider, state, record, "requestAccounts", {});
        case "eth_requestAccounts":
            return postWalletRequest(provider, state, record, "requestAccounts", {});
        case "personal_sign": {
            const message = requireParameter(params, 0);
            if (params.length > 1) { requireMessageSigner(state, params[1]); }
            const buffer = Utils.messageToBuffer(message);
            return postWalletRequest(
                provider,
                state,
                record,
                "signPersonalMessage",
                {data: buffer.length === 0 && message !== "0x" ? Utils.bufferToHex(message) : message}
            );
        }
        case "personal_ecRecover":
            return postWalletRequest(provider, state, record, "ecRecover", {
                message: requireParameter(params, 0),
                signature: requireParameter(params, 1),
            });
        case "eth_signTypedData_v3":
        case "eth_signTypedData":
        case "eth_signTypedData_v4":
            requireMessageSigner(state, requireParameter(params, 0));
            return postWalletRequest(
                provider,
                state,
                record,
                "signTypedMessage",
                {raw: requireParameter(params, 1)}
            );
        case "eth_sendTransaction": {
            const transaction = requireParameter(params, 0);
            if (!transaction || typeof transaction !== "object" ||
                isArrayNormally(transaction)) {
                throw invalidParameters();
            }
            return postWalletRequest(
                provider,
                state,
                record,
                "signTransaction",
                transaction
            );
        }
        case "wallet_switchEthereumChain":
        case "wallet_addEthereumChain": {
            const request = requireParameter(params, 0);
            if (!request || typeof request !== "object" || isArrayNormally(request) ||
                typeof request.chainId !== "string" ||
                !applyFunction(stringStartsWithNormally, request.chainId, ["0x"])) {
                throw invalidParameters();
            }
            request.chainId = applyFunction(
                stringToLowerCaseNormally,
                request.chainId,
                []
            );
            if (!validChainId(request.chainId)) { throw invalidParameters(); }
            const name = method === "wallet_switchEthereumChain"
                ? "switchEthereumChain"
                : "addEthereumChain";
            return postWalletRequest(
                provider,
                state,
                record,
                name,
                request
            );
        }
        case "wallet_revokePermissions":
            return postPermissionRevocation(provider, state, record);
        case "eth_newFilter":
        case "eth_newBlockFilter":
        case "eth_newPendingTransactionFilter":
        case "eth_uninstallFilter":
        case "eth_subscribe":
        case "eth_unsubscribe":
            throw new ProviderRpcError(
                4200,
                `Big Wallet does not support ${method}`
            );
        default:
            return dispatchRPC(provider, state, record);
    }
}

function prepareConfiguration(provider, configuration, revision) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired" || !isSafeIntegerNormally(revision) || revision < 0) {
        return null;
    }
    const address = normalizedAddress(configuration.address);
    const chainId = configuration.chainId;
    if (!validChainId(chainId)) { return null; }
    if (state.nativeRevision !== null && revision < state.nativeRevision) {
        return {__proto__: null, ignored: true};
    }
    if (revision === state.nativeRevision &&
        (address !== state.address || chainId !== state.chainId)) {
        return null;
    }
    return {
        __proto__: null,
        address, chainId, revision,
        networkVersion: normalizedNetworkVersion(chainId),
    };
}

function commitConfiguration(provider, prepared) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired" || !prepared || prepared.ignored) { return null; }
    const wasReady = state.runtime.phase === "ready";
    const accountsChanged = state.address !== prepared.address;
    const chainChanged = state.chainId !== prepared.chainId;
    if (state.nativeRevision === null) {
        if (!state.hasKnownAuthorization) {
            state.bootstrapBaseline.expectedAddress = prepared.address;
            state.bootstrapBaseline.expectedChainId = prepared.chainId;
        }
        if (state.bootstrapBaseline.expectedTransactionChainId === null) {
            state.bootstrapBaseline.expectedTransactionChainId = prepared.chainId;
        }
        state.bootstrapBaseline.expectedRevision = prepared.revision;
    }
    state.address = prepared.address;
    state.hasKnownAuthorization = true;
    state.chainId = prepared.chainId;
    state.networkVersion = prepared.networkVersion;
    if (state.nativeRevision !== prepared.revision) { state.stateEpoch += 1; }
    state.nativeRevision = prepared.revision;
    state.runtime.activate();
    return {
        epoch: state.stateEpoch,
        accountsChanged: (wasReady || state.hasCopiedStateBaseline) && accountsChanged,
        chainChanged: (wasReady || state.hasCopiedStateBaseline) && chainChanged,
    };
}

function emitConfiguration(provider, change) {
    const state = stateFor(provider);
    if (!state || !change) { return; }
    const current = () => stateFor(provider) === state && state.runtime.phase !== "retired" &&
        state.stateEpoch === change.epoch && transportIsCurrent(state);
    if (change.accountsChanged && current()) {
        emitSafely(provider, "accountsChanged", [localAccounts(state)], current);
    }
    if (change.chainChanged && current()) {
        emitSafely(provider, "chainChanged", [state.chainId], current);
        if (current()) {
            emitSafely(provider, "networkChanged", [state.networkVersion], current);
        }
    }
}

function finishConfiguration(provider, change) {
    const state = stateFor(provider);
    if (!state || !change || state.runtime.phase === "retired" || state.stateEpoch !== change.epoch) { return; }
    state.hasCopiedStateBaseline = false;
    state.runtime.drain(record => dispatchOperation(provider, record));
    if (state.stateEpoch === change.epoch && state.runtime.phase !== "retired") {
        notifyReadiness(provider, true);
    }
}

function responseRecord(state, envelope) {
    const id = envelope.id;
    return state.runtime.operation(id);
}

function matchingResponseName(record, name) {
    if (record.metadata.responseName === null) {
        return name === null || typeof name === "undefined";
    }
    return record.metadata.responseName === name;
}

function applyResultEnvelope(provider, state, envelope) {
    const record = responseRecord(state, envelope);
    if (!record || !record.metadata.dispatched) { return false; }
    const name = envelope.name;
    if (!matchingResponseName(record, name)) {
        return state.runtime.reject(record, providerStateError());
    }
    let result;
    try {
        result = nativeJSONClone(envelope.result);
    } catch {
        return state.runtime.reject(record, providerStateError());
    }
    if (!state.runtime.owns(record)) { return false; }
    if (name === "requestAccounts" && !validAccountResult(result) ||
        (name === "switchEthereumChain" || name === "addEthereumChain") && result !== null) {
        return state.runtime.reject(record, providerStateError());
    }
    if (envelope.approvalCommitted !== true && (
        signingResponse(name) && !authorizationIsCurrent(state, record.metadata.authorization) ||
        name === "requestAccounts" && (normalizedAddress(result[0]) !== state.address ||
            (envelope.state ? envelope.state.revisions.ethereum !== state.nativeRevision :
                !authorizationIsCurrent(state, record.metadata.authorization)))
    )) {
        return state.runtime.reject(record, authorizationChangedError());
    }
    return settleResult(state, record, record.payload.method === "wallet_requestPermissions"
        ? [{parentCapability: "eth_accounts"}]
        : name === "switchEthereumChain" || name === "addEthereumChain" ? null : result);
}

function applyErrorEnvelope(provider, state, envelope) {
    const record = responseRecord(state, envelope);
    if (!record || !record.metadata.dispatched) { return false; }
    const name = envelope.name;
    return state.runtime.reject(record, matchingResponseName(record, name)
        ? decodedProviderError(envelope.error) : providerStateError());
}

function applyDecodedEnvelope(provider, envelope) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired") {
        return false;
    }
    if (!transportIsCurrent(state)) {
        retire(provider, providerReplacementError());
        return false;
    }
    const kind = envelope.kind;
    if (kind === "configurationError") {
        const error = decodedProviderError(envelope.error);
        if (!state.runtime.failLoading(error)) { return false; }
        state.stateEpoch += 1;
        emitSafely(provider, "disconnect", [error]);
        return true;
    }
    if (kind === "result") {
        return applyResultEnvelope(provider, state, envelope);
    }
    if (kind === "error") {
        return applyErrorEnvelope(provider, state, envelope);
    }
    return false;
}

function retire(provider, error = providerReplacementError()) {
    const state = stateFor(provider);
    if (!state || state.runtime.phase === "retired") { return false; }
    state.stateEpoch += 1;
    const hadAccount = state.address.length > 0;
    state.address = "";
    state.runtime.retire(error);
    emitSafely(provider, "disconnect", [error]);
    if (hadAccount) { emitSafely(provider, "accountsChanged", [[]]); }
    state.notificationListener = null;
    return true;
}

function snapshot(provider) {
    const state = stateFor(provider);
    if (!state) { return null; }
    return freezeObjectNormally({
        nativeRevision: state.nativeRevision,
        hasKnownAuthorization: state.hasKnownAuthorization,
        address: state.address,
        chainId: state.chainId,
        generation: state.runtime.generation,
        isConnected: state.runtime.phase !== "retired" && state.runtime.phase !== "failed",
        phase: state.runtime.phase,
        ready: isReady(provider),
    });
}

function isReady(provider) {
    const state = stateFor(provider);
    return !!state && state.runtime.phase === "ready";
}

const metamaskAPI = freezeObjectNormally({
    isUnlocked() {
        return Promise.resolve(true);
    },
});

class BigWalletEthereum {

    constructor(providerGeneration, transport, initialState = null) {
        let initial = null;
        if (initialState !== null) {
            initial = outboundDataSnapshot(initialState);
        }
        const copiedInitialState = !!initial &&
            typeof initial.address === "string" &&
            validChainId(initial.chainId);
        const chainId = validChainId(initial?.chainId)
            ? initial.chainId
            : "0x1";
        const state = {
            bootstrapBaseline: null,
            nativeRevision: null,
            address: normalizedAddress(initial?.address),
            chainId,
            hasCopiedStateBaseline: copiedInitialState,
            hasKnownAuthorization: copiedInitialState && initial.hasKnownAuthorization === true,
            notificationListener: null,
            networkVersion: normalizedNetworkVersion(chainId),
            runtime: new OperationRuntime(providerGeneration, {
                firstWireId: 1,
                wireIdStep: 2,
            }),
            stateEpoch: 0,
            transport,
        };
        state.bootstrapBaseline = authorizationBaseline(state);
        providerStates.set(this, state);
        try {
            applyFunction(setTimeoutNormally, undefined, [() => {
                if (state.runtime.phase !== "retired") { emitSafely(this, "_initialized", []); }
            }, 1]);
        } catch {
        }
    }

    get _initialized() { return true; }
    get _isConnected() { return this.isConnected(); }
    get _isUnlocked() { return true; }
    get _metamask() { return metamaskAPI; }
    get address() { return stateFor(this)?.address || ""; }
    get chainId() { return stateFor(this)?.chainId || "0x1"; }
    get isBigWallet() { return true; }
    get isMetaMask() { return true; }
    get networkVersion() { return stateFor(this)?.networkVersion || null; }
    get ready() { return !!stateFor(this)?.address; }
    get selectedAddress() { return stateFor(this)?.address || null; }

    request(payload) {
        return requestOperation(this, payload);
    }

    send(payload, paramsOrCallback) {
        const callback = typeof paramsOrCallback === "function" ? paramsOrCallback : null;
        const requestPayload = typeof payload === "string"
            ? {__proto__: null, method: payload, params: callback ? undefined : paramsOrCallback}
            : payload;
        if (callback) {
            this.sendAsync(requestPayload, callback);
            return;
        }
        return requestOperation(this, requestPayload);
    }

    sendAsync(payload, callback) {
        const requests = [];
        const isBatch = isArrayNormally(payload);
        if (isBatch) {
            const state = stateFor(this);
            const baseline = requestBaseline(state);
            const count = payload.length;
            for (let index = 0; index < count; index += 1) {
                requests[index] = batchOperation(this, payload, index, baseline);
            }
        } else {
            requests[0] = requestOperation(this, payload, true);
        }
        Promise.all(requests).then(
            results => {
                if (!isBatch) { return callback(null, results[0]); }
                if (results.length === 0) {
                    return callback(null, {jsonrpc: "2.0", id: null, error: {code: -32600, message: "Invalid request"}});
                }
                const replies = [];
                for (let index = 0; index < results.length; index += 1) {
                    if (results[index] !== undefined) { replies[replies.length] = results[index]; }
                }
                callback(null, replies.length ? replies : undefined);
            },
            error => callback(error, null)
        );
    }

    enable() {
        return this.request({
            method: "eth_requestAccounts",
            params: [],
        });
    }

    isConnected() {
        const state = stateFor(this);
        return !!state && state.runtime.phase !== "retired" && state.runtime.phase !== "failed";
    }

    isUnlocked() {
        return Promise.resolve(true);
    }
}

BigWalletEthereum.isReady = isReady;
BigWalletEthereum.retire = retire;
BigWalletEthereum.snapshot = snapshot;

export {
    applyDecodedEnvelope,
    prepareConfiguration,
    commitConfiguration,
    emitConfiguration,
    finishConfiguration,
    isReady,
    subscribeNotifications,
    withReadyState,
    retire,
    snapshot,
};
export default BigWalletEthereum;

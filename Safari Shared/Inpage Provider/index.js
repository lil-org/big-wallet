// ∅ 2026 lil org

"use strict";

import {
    applyFunction,
    definePropertyNormally,
    freezeObjectNormally,
    getOwnPropertyDescriptorNormally,
    hasOwnProperty,
    isSafeIntegerNormally,
} from "./intrinsics";

import BigWalletEthereum, {
    applyDecodedEnvelope as applyEthereumDecodedEnvelope,
    prepareConfiguration as prepareEthereumConfiguration,
    commitConfiguration as commitEthereumConfiguration,
    emitConfiguration as emitEthereumConfiguration,
    finishConfiguration as finishEthereumConfiguration,
    subscribeNotifications as ethereumSubscribeNotifications,
    withReadyState as ethereumWithReadyState,
} from "./ethereum";
import BigWalletSolana, {
    applyDecodedEnvelope as applySolanaDecodedEnvelope,
    prepareConfiguration as prepareSolanaConfiguration,
    commitConfiguration as commitSolanaConfiguration,
    emitConfiguration as emitSolanaConfiguration,
    finishConfiguration as finishSolanaConfiguration,
    subscribeNotifications as solanaSubscribeNotifications,
} from "./solana";
import {providerReplacementError} from "./error";
import {
    createStableFacadeRecord,
    reusableStableFacadeRecord,
    stableFacadeVersion,
} from "./stable_facades";
import BigWalletBridgeWire from "../Resources/bridge_wire";

const {
    CONTENT_TO_PAGE_DIRECTION,
    PAGE_TO_CONTENT_DIRECTION,
} = BigWalletBridgeWire;

const isFrozenNormally = Object.isFrozen;
const postWindowMessageNormally = window.postMessage;
const addWindowEventListenerNormally = window.addEventListener;
const stableFacadeAnchorProperty = "bigWalletInpageStableFacadeAnchorV1";
const stableFacadeProperty = "bigWalletInpageStableFacadeRecord";
const contentHandlerProperty = "bigWalletInpageContentBridgeHandler";
const contentSetupProperty = "bigWalletInpageResponseBridgeSetup";
const announceHandlerProperty = "bigWalletInpageEIP6963AnnounceHandler";
const announceSetupProperty = "bigWalletInpageEIP6963RequestSetup";
const bigWalletIcon = "data:image/svg+xml;base64,PHN2ZyB3aWR0aD0iMTAyNCIgaGVpZ2h0PSIxMDI0IiB2aWV3Qm94PSIwIDAgMTAyNCAxMDI0IiBmaWxsPSJub25lIiB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciPgo8cmVjdCB3aWR0aD0iMTAyNCIgaGVpZ2h0PSIxMDI0IiBmaWxsPSJ3aGl0ZSIvPgo8cGF0aCBkPSJNODI3IDUxMkM4MjcgMzM4LjAzMSA2ODUuOTY5IDE5NyA1MTIgMTk3QzMzOC4wMzEgMTk3IDE5NyAzMzguMDMxIDE5NyA1MTJDMTk3IDY4NS45NjkgMzM4LjAzMSA4MjcgNTEyIDgyN0M2ODUuOTY5IDgyNyA4MjcgNjg1Ljk2OSA4MjcgNTEyWiIgZmlsbD0idXJsKCNwYWludDBfbGluZWFyXzFfMTQpIi8+CjxkZWZzPgo8bGluZWFyR3JhZGllbnQgaWQ9InBhaW50MF9saW5lYXJfMV8xNCIgeDE9IjUxMiIgeTE9IjE5NyIgeDI9IjUxMiIgeTI9IjgyNyIgZ3JhZGllbnRVbml0cz0idXNlclNwYWNlT25Vc2UiPgo8c3RvcCBzdG9wLWNvbG9yPSIjNjJDQ0Y5Ii8+CjxzdG9wIG9mZnNldD0iMSIgc3RvcC1jb2xvcj0iIzAwN0FGRiIvPgo8L2xpbmVhckdyYWRpZW50Pgo8L2RlZnM+Cjwvc3ZnPgo=";

function descriptor(object, name) {
    if (!object || (typeof object !== "object" && typeof object !== "function")) {
        return undefined;
    }
    return getOwnPropertyDescriptorNormally(object, name);
}

function ownValue(object, name) {
    const valueDescriptor = descriptor(object, name);
    return valueDescriptor && "value" in valueDescriptor
        ? valueDescriptor.value
        : undefined;
}

function defineValue(object, name, value) {
    definePropertyNormally(object, name, {
        configurable: true,
        enumerable: true,
        value,
        writable: true,
    });
}

function defineProviderAlias(object, name, value) {
    try {
        defineValue(object, name, value);
    } catch {
        try { definePropertyNormally(object, name, {value}); } catch {}
    }
}

function trustedStableFacadeAnchor() {
    const anchorDescriptor = descriptor(window, stableFacadeAnchorProperty);
    if (!anchorDescriptor || !("value" in anchorDescriptor) ||
        anchorDescriptor.configurable || anchorDescriptor.enumerable ||
        anchorDescriptor.writable) {
        return null;
    }
    const anchor = anchorDescriptor.value;
    if (!anchor || !isFrozenNormally(anchor) ||
        ownValue(anchor, "version") !== stableFacadeVersion) {
        return null;
    }
    return reusableStableFacadeRecord(ownValue(anchor, "record"))
        ? anchor
        : null;
}

function ensureStableFacadeAnchor(record) {
    const anchor = trustedStableFacadeAnchor();
    const trusted = ownValue(anchor, "record");
    if (trusted) {
        if (trusted !== record) {
            throw new Error("Stable facade anchor changed");
        }
        return trusted;
    }
    const current = descriptor(window, stableFacadeAnchorProperty);
    if (current && current.configurable !== true) {
        throw new Error("Stable facade anchor is unavailable");
    }
    const value = freezeObjectNormally({
        record,
        version: stableFacadeVersion,
    });
    definePropertyNormally(window, stableFacadeAnchorProperty, {
        configurable: false,
        enumerable: false,
        value,
        writable: false,
    });
    return record;
}


function sessionUUID() {
    try {
        const randomUUID = window.crypto?.randomUUID;
        if (typeof randomUUID === "function") {
            return applyFunction(randomUUID, window.crypto, []);
        }
    } catch {
    }
    const bytes = new Uint8Array(16);
    try {
        window.crypto.getRandomValues(bytes);
    } catch {
        for (let index = 0; index < bytes.length; index += 1) {
            bytes[index] = Math.floor(Math.random() * 256);
        }
    }
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    const hex = [];
    for (let index = 0; index < bytes.length; index += 1) {
        hex[index] = bytes[index].toString(16).padStart(2, "0");
    }
    return `${hex.slice(0, 4).join("")}-${hex.slice(4, 6).join("")}-` +
        `${hex.slice(6, 8).join("")}-${hex.slice(8, 10).join("")}-` +
        hex.slice(10).join("");
}

function malformedError() {
    return {code: -32603, message: "Failed to process provider response"};
}

function providerForWireId(id) {
    if (!isSafeIntegerNormally(id) || id <= 0) { return null; }
    return id % 2 === 1 ? "ethereum" : "solana";
}

function contentMessageTrampoline(event) {
    const handler = ownValue(window, contentHandlerProperty);
    if (typeof handler === "function") {
        try { applyFunction(handler, undefined, [event]); } catch {}
    }
}

function announceTrampoline() {
    const handler = ownValue(window, announceHandlerProperty);
    if (typeof handler === "function") {
        try { applyFunction(handler, undefined, []); } catch {}
    }
}

function retireTarget(target, error) {
    try {
        if (typeof target?.retire === "function") {
            applyFunction(target.retire, undefined, [error]);
        }
    } catch {}
}

function dispatchInitialized(name) {
    try { window.dispatchEvent(new Event(name)); } catch {}
}

function installProvider(generation) {
    const reusableAnchor = trustedStableFacadeAnchor();
    const reusableFacades = ownValue(reusableAnchor, "record");
    const stableFacades = reusableFacades || createStableFacadeRecord({
        icon: bigWalletIcon,
        uuid: sessionUUID(),
    });
    const facadeSnapshots = reusableFacades
        ? stableFacades.snapshots()
        : {ethereum: null, solana: null};
    const initialSnapshots = freezeObjectNormally({
        ethereum: facadeSnapshots.ethereum,
        solana: facadeSnapshots.solana,
    });
    ensureStableFacadeAnchor(stableFacades);
    let committed = false;
    let ethereumProvider;
    let solanaProvider;
    function isCurrentInstallation() {
        return committed &&
            ownValue(window, "bigWalletInpageProviderGenerationToken") === generation &&
            ownValue(window, contentHandlerProperty) === handleContentBridgeMessage;
    }

    function postToPage(message) {
        if (!isCurrentInstallation()) { return false; }
        applyFunction(postWindowMessageNormally, window, [message, "*"]);
        return isCurrentInstallation();
    }

    const transport = freezeObjectNormally({
        isCurrent: isCurrentInstallation,
        postRequest(message) {
            if (!message || typeof message !== "object") { return false; }
            const provider = message.provider;
            const id = message.id;
            const name = message.name;
            const observedRevision = message.observedRevision;
            if (!isSafeIntegerNormally(observedRevision) || observedRevision < 0) { return false; }
            let body;
            if (provider === "ethereum") {
                body = {
                    address: message.address,
                    chainId: message.chainId,
                    object: message.data,
                };
            } else if (provider === "solana") {
                body = message.body;
            } else {
                return false;
            }
            const envelope = {
                direction: PAGE_TO_CONTENT_DIRECTION,
                kind: "request",
                message: {body, id, name, provider},
                observedRevision,
                providerGeneration: generation,
            };
            return postToPage(envelope);
        },
        postRPC(message, messageGeneration) {
            if (messageGeneration !== generation) { return false; }
            return postToPage({
                direction: PAGE_TO_CONTENT_DIRECTION,
                kind: "rpc",
                message,
                providerGeneration: generation,
            });
        },
        postDisconnect(message) {
            if (!message || typeof message !== "object") { return false; }
            const provider = message.provider;
            if (provider !== "ethereum" && provider !== "solana") { return false; }
            const observedRevision = message.observedRevision;
            if (!isSafeIntegerNormally(observedRevision) || observedRevision < 0) { return false; }
            const request = {provider, subject: "disconnect"};
            const id = message.id;
            if (typeof id !== "undefined") { request.id = id; }
            const envelope = {
                direction: PAGE_TO_CONTENT_DIRECTION,
                kind: "disconnect",
                message: request,
                observedRevision,
                providerGeneration: generation,
            };
            return postToPage(envelope);
        },
    });

    function applyDecoded(providerName, envelope) {
        const delivery = freezeObjectNormally({__proto__: null, ...envelope});
        try {
            return providerName === "ethereum"
                ? applyEthereumDecodedEnvelope(ethereumProvider, delivery)
                : applySolanaDecodedEnvelope(solanaProvider, delivery);
        } catch {
            return false;
        }
    }

    function prepareConfigurations(snapshot) {
        if (!snapshot) { return {ethereum: null, solana: null}; }
        try {
            const ethereum = prepareEthereumConfiguration(
                ethereumProvider, snapshot.ethereum, snapshot.revisions.ethereum
            );
            const solana = prepareSolanaConfiguration(
                solanaProvider, snapshot.solana, snapshot.revisions.solana
            );
            return ethereum && solana ? {ethereum, solana} : null;
        } catch {
            return null;
        }
    }

    function rejectMalformedCorrelation(id, name) {
        const providerName = providerForWireId(id);
        if (!providerName) { return false; }
        return applyDecoded(providerName, {
            error: malformedError(), id, kind: "error", name,
        });
    }

    function handleContentBridgeMessage(event) {
        let data;
        let source;
        try {
            data = event.data;
            source = event.source;
        } catch { return; }
        if (source !== window || !data ||
            ownValue(data, "direction") !== CONTENT_TO_PAGE_DIRECTION ||
            ownValue(data, "providerGeneration") !== generation ||
            !isCurrentInstallation()) { return; }
        const kind = ownValue(data, "kind");
        if (kind !== "response" && kind !== "rpc") { return; }
        const raw = ownValue(data, "response");
        const id = ownValue(data, "id");
        const envelope = BigWalletBridgeWire.decodeMessage("ContentToPage", data);
        if (!isCurrentInstallation()) { return; }
        const response = envelope?.providerGeneration === generation ? envelope.response : null;
        if (!response || (response.kind === "result" || response.kind === "error") &&
            typeof id !== "undefined" && response.id !== id) {
            rejectMalformedCorrelation(id, raw && typeof raw === "object" ? ownValue(raw, "name") : null);
            return;
        }
        if (kind === "rpc") {
            if ((response.kind !== "result" && response.kind !== "error") ||
                response.provider !== "ethereum" || response.name !== null ||
                providerForWireId(response.id) !== "ethereum" || response.state !== null) {
                rejectMalformedCorrelation(id, null);
            } else {
                applyDecoded("ethereum", {...response, approvalCommitted: false});
            }
            return;
        }
        if (response.kind === "configurationError") {
            applyDecoded("ethereum", response);
            applyDecoded("solana", response);
            return;
        }
        if (response.kind !== "configuration" &&
            providerForWireId(response.id) !== response.provider) {
            rejectMalformedCorrelation(response.id, response.name);
            return;
        }
        const prepared = prepareConfigurations(response.state);
        if (!prepared || !isCurrentInstallation()) {
            if (response.kind !== "configuration") { rejectMalformedCorrelation(response.id, response.name); }
            return;
        }
        const ethereumChange = commitEthereumConfiguration(ethereumProvider, prepared.ethereum);
        const solanaChange = commitSolanaConfiguration(solanaProvider, prepared.solana);
        if (response.kind !== "configuration") { applyDecoded(response.provider, response); }
        emitEthereumConfiguration(ethereumProvider, ethereumChange);
        emitSolanaConfiguration(solanaProvider, solanaChange);
        finishEthereumConfiguration(ethereumProvider, ethereumChange);
        finishSolanaConfiguration(solanaProvider, solanaChange);
    }

    ethereumProvider = new BigWalletEthereum(
        generation,
        transport,
        initialSnapshots.ethereum
    );
    solanaProvider = new BigWalletSolana(
        generation,
        transport,
        initialSnapshots.solana
    );
    const facadeTransaction = stableFacades.prepareTargets({
        ethereumProvider: Object.freeze({
            provider: ethereumProvider,
            subscribeNotifications: listener => ethereumSubscribeNotifications(
                ethereumProvider,
                listener
            ),
            withReadyState: listener => ethereumWithReadyState(
                ethereumProvider,
                listener
            ),
            retire: error => BigWalletEthereum.retire(ethereumProvider, error),
            snapshot: () => BigWalletEthereum.snapshot(ethereumProvider),
        }),
        solanaProvider: Object.freeze({
            provider: solanaProvider,
            subscribeNotifications: listener => solanaSubscribeNotifications(
                solanaProvider,
                listener
            ),
            retire: error => BigWalletSolana.retire(solanaProvider, error),
            snapshot: () => BigWalletSolana.snapshot(solanaProvider),
        }),
    });
    if (ownValue(window, contentSetupProperty) !== true) {
        applyFunction(addWindowEventListenerNormally, window, [
            "message",
            contentMessageTrampoline,
        ]);
    }
    if (ownValue(window, announceSetupProperty) !== true) {
        applyFunction(addWindowEventListenerNormally, window, [
            "eip6963:requestProvider",
            announceTrampoline,
        ]);
    }
    const phantomProperty = descriptor(window, "phantom");
    if (!("phantom" in window) || (phantomProperty && hasOwnProperty(phantomProperty, "value"))) {
        const namespace = phantomProperty?.value;
        if (namespace && (typeof namespace === "object" || typeof namespace === "function")) {
            defineProviderAlias(namespace, "solana", stableFacades.solana);
        } else {
            defineProviderAlias(window, "phantom", {solana: stableFacades.solana});
        }
    }
    defineValue(window, "bigWalletInpageProviderGenerationToken", generation);
    defineValue(window, stableFacadeProperty, stableFacades);
    defineValue(window, contentHandlerProperty, handleContentBridgeMessage);
    defineValue(window, contentSetupProperty, true);
    defineValue(window, announceHandlerProperty, () => stableFacades.announceEthereum());
    defineValue(window, announceSetupProperty, true);
    defineProviderAlias(window, "bigwallet", stableFacades.bigwallet);
    defineProviderAlias(window, "ethereum", stableFacades.ethereum);
    defineProviderAlias(window, "web3", stableFacades.web3);
    defineProviderAlias(window, "metamask", stableFacades.ethereum);
    defineProviderAlias(window, "solana", stableFacades.solana);
    committed = true;
    const facadePreviousTargets = facadeTransaction.commit();
    if (!facadePreviousTargets) { throw new Error("Facade commit failed"); }

    const replacementError = providerReplacementError();
    retireTarget(facadePreviousTargets.ethereum, replacementError);
    retireTarget(facadePreviousTargets.solana, replacementError);
    try { stableFacades.ensureWalletRegistration(); } catch {}
    if (!reusableFacades) {
        try { stableFacades.announceEthereum(); } catch {}
    }
    dispatchInitialized("ethereum#initialized");
    dispatchInitialized("solana#initialized");
}

if (ownValue(window, "bigWalletInpageInstallSetup") !== true) {
    let installedSerial = 0;
    let installing = false;
    window.addEventListener(BigWalletBridgeWire.INSTALL_PROVIDER_EVENT, event => {
        const generation = event.detail;
        if (installing || !event.cancelable || typeof generation !== "string") { return; }
        const match = /^inpage:([1-9][0-9]{0,15}):[0-9a-f]{32}$/u.exec(generation);
        const serial = match && Number(match[1]);
        if (!isSafeIntegerNormally(serial) || serial <= installedSerial) { return; }
        installing = true;
        try {
            installProvider(generation);
            installedSerial = serial;
            event.preventDefault();
        } finally {
            installing = false;
        }
    });
    const announceReady = () => window.dispatchEvent(new CustomEvent(
        BigWalletBridgeWire.PROVIDER_READY_EVENT, {detail: installedSerial}
    ));
    window.addEventListener(BigWalletBridgeWire.PROVIDER_QUERY_EVENT, announceReady);
    defineValue(window, "bigWalletInpageInstallSetup", true);
    announceReady();
}

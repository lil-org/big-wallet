// ∅ 2026 lil org

(function (root, factory) {
    const wire = factory(typeof module === "object" && module.exports
        ? require("./protocol.generated.js") : root.BigWalletProtocol);
    if (typeof module === "object" && module.exports) {
        module.exports = wire;
    } else {
        root.BigWalletBridgeWire = wire;
    }
})(typeof globalThis !== "undefined" ? globalThis : this, function (protocol) {
    const BUILD_VERSION = "1.0.99+148";
    const {
        WORKFLOW_VERSION, PAGE_TO_CONTENT_DIRECTION, CONTENT_TO_PAGE_DIRECTION,
        PROVIDER_REPLACED_ERROR_CODE, PROVIDER_REPLACED_MESSAGE, NATIVE_CONTEXT_KEY,
        MANUAL_SWITCH_INTENT_SUBJECT,
        MANUAL_SWITCH_ACKNOWLEDGED_SUBJECT, MAX_MANUAL_SWITCH_JSON_LENGTH,
        WORKFLOW_POLICY, RPC_POLICY, RUNTIME_MESSAGE_SUBJECTS,
    } = protocol.constants;
    const hasOwn = (value, key) => Object.prototype.hasOwnProperty.call(value, key);
    const ownDescriptor = Object.getOwnPropertyDescriptor;
    const isSafeInteger = Number.isSafeInteger;
    const freeze = Object.freeze;
    const apply = Reflect.apply;
    const charCodeAt = String.prototype.charCodeAt;
    const lowercase = String.prototype.toLowerCase;
    const slice = String.prototype.slice;
    const stringify = JSON.stringify;
    const decodeMessage = protocol.decode;
    const isMessage = protocol.isValid;

    function pageValue(value, key) {
        const descriptor = ownDescriptor(value, key);
        if (!descriptor || !("value" in descriptor)) {
            throw new Error("Invalid page response");
        }
        return descriptor.value;
    }

    function optionalPageValue(value, key) {
        return ownDescriptor(value, key) ? pageValue(value, key) : undefined;
    }

    function decodeConfigurationSnapshot(value) {
        return decodeMessage("ConfigurationSnapshot", value);
    }

    function decodePageResponse(value, correlationId) {
        const decoded = decodeMessage("PageResponse", value);
        if (!decoded) { return null; }
        return (decoded.kind === "result" || decoded.kind === "error") &&
            typeof correlationId !== "undefined" && decoded.id !== correlationId
            ? null : decoded;
    }

    function isRecord(value) {
        return value !== null && typeof value === "object" && !Array.isArray(value);
    }

    function selectFields(source, keys) {
        const selected = {__proto__: null};
        if (isRecord(source)) {
            for (const key of keys) {
                if (hasOwn(source, key)) { selected[key] = source[key]; }
            }
        }
        return selected;
    }

    function preferredRPC(urls) {
        let http;
        for (const value of urls) {
            if (!/^https?:\/\/[^/?#\\\s\x00-\x1f\x7f]+(?:[/?#]|$)/i.test(value)) { continue; }
            let url;
            try { url = new URL(value); } catch { continue; }
            if (!url.hostname) { continue; }
            if (url.protocol === "https:") { return [value]; }
            if (url.protocol === "http:") { http ??= value; }
        }
        return http ? [http] : [];
    }

    function stringArray(value) {
        return Array.isArray(value) && value.every(item => typeof item === "string");
    }

    function normalizeTransaction(object, rule) {
        for (const key of rule.fields) {
            if (key === "accessList" || !hasOwn(object, key)) { continue; }
            if (typeof object[key] !== "string" && !(key === "to" && object.to === null)) { return false; }
        }
        let data;
        for (const key of ["data", "input"]) {
            if (!hasOwn(object, key)) { continue; }
            const value = object[key];
            const digits = apply(slice, value, [value[0] === "0" && value[1] === "x" ? 2 : 0]);
            if (/[^a-fA-F0-9]/.test(digits) || (!object.to && (!digits || digits.length % 2))) { return false; }
            const normalized = (digits.length % 2 ? "0x0" : "0x") + apply(lowercase, digits, []);
            if (data !== undefined && data !== normalized) { return false; }
            data = normalized;
        }
        if (data !== undefined) { object.data = data; delete object.input; }
        if (hasOwn(object, "accessList")) {
            if (!Array.isArray(object.accessList)) { return false; }
            const entries = [];
            for (const entry of object.accessList) {
                const selected = selectFields(entry, rule.accessListEntry);
                if (typeof selected.address !== "string" || !stringArray(selected.storageKeys)) { return false; }
                entries.push(selected);
            }
            object.accessList = entries;
        }
        return true;
    }

    function approvalError(code, message) {
        return {__proto__: null, error: {__proto__: null, code, message}};
    }

    function ethereumApprovalParameters(name, source) {
        const invalid = approvalError(-32602, "Invalid parameters");
        if (!isRecord(source)) { return invalid; }
        if (utf8ByteCount(stringify(source), protocol.constants.MAX_PAYLOAD_BYTES) === null) {
            return {__proto__: null, error: nativeAdmissionError({code: -32005, reason: "request_too_large"})};
        }
        const rule = WORKFLOW_POLICY.approvalFields.ethereum[name];
        const object = selectFields(source, rule.fields);
        if (name === "signTransaction") {
            if (rule.unsupported.some(key => hasOwn(source, key))) {
                return approvalError(4200, "Unsupported transaction instructions");
            }
            if (!normalizeTransaction(object, rule)) { return invalid; }
        } else {
            if (hasOwn(source, "blockExplorerUrls") && !stringArray(source.blockExplorerUrls)) { return invalid; }
            if (hasOwn(object, "rpcUrls")) {
                if (!stringArray(object.rpcUrls)) { return invalid; }
                object.rpcUrls = preferredRPC(object.rpcUrls);
            }
            if (hasOwn(object, "nativeCurrency")) {
                const currency = selectFields(object.nativeCurrency, rule.nativeCurrency);
                if (typeof currency.name !== "string" || typeof currency.symbol !== "string" ||
                    !isSafeInteger(currency.decimals) || currency.decimals < 0 || currency.decimals > 255) { return invalid; }
                object.nativeCurrency = currency;
            }
            for (const key of ["chainId", "chainName"]) {
                if (hasOwn(object, key) && typeof object[key] !== "string") { return invalid; }
            }
        }
        return {__proto__: null, object};
    }

    function approvalBody({provider, name, body}) {
        const fields = WORKFLOW_POLICY.approvalFields[provider][name];
        const source = provider === "solana" ? body.object.params : body.object;
        if (source === undefined) { return {__proto__: null, body}; }
        if (provider === "ethereum" && (name === "signTransaction" || name === "addEthereumChain")) {
            const result = ethereumApprovalParameters(name, source);
            return result.error ? result : {__proto__: null, body: {...body, object: result.object}};
        }
        const selected = selectFields(source, fields);
        if (provider === "solana") {
            if (hasOwn(selected, "options")) {
                const options = selected.options;
                delete selected.options;
                if (isRecord(options)) {
                    selected.options = {};
                    for (const key of WORKFLOW_POLICY.solanaSendOptionKeys) {
                        if (hasOwn(options, key)) { selected.options[key] = options[key]; }
                    }
                }
            }
            return {__proto__: null, body: {publicKey: body.publicKey, object: {params: selected}}};
        }
        return {__proto__: null, body: {...body, object: selected}};
    }

    function isValidRequestId(value) { return isMessage("RequestID", value); }
    function isPrivateToken(value) { return isMessage("PrivateToken", value); }
    function isRequestToken(value) { return isMessage("RequestToken", value); }

    function hasBoundedJSON(value) {
        try {
            const json = JSON.stringify(value);
            return typeof json === "string" &&
                json.length <= MAX_MANUAL_SWITCH_JSON_LENGTH;
        } catch {
            return false;
        }
    }

    function isAuthorityVersion(value) { return isMessage("AuthorityVersion", value); }

    function rpcRequestByteCount(body) {
        return utf8ByteCount(body, RPC_POLICY.maximumRequestBytes);
    }

    function utf8ByteCount(body, maximum) {
        if (typeof body !== "string" || body.length > maximum) { return null; }
        let bytes = 0;
        for (let index = 0; index < body.length; index += 1) {
            const code = apply(charCodeAt, body, [index]);
            if (code < 0x80) { bytes += 1; }
            else if (code < 0x800) { bytes += 2; }
            else if (code >= 0xd800 && code <= 0xdbff && index + 1 < body.length &&
                apply(charCodeAt, body, [index + 1]) >= 0xdc00 && apply(charCodeAt, body, [index + 1]) <= 0xdfff) {
                bytes += 4;
                index += 1;
            } else { bytes += 3; }
            if (bytes > maximum) { return null; }
        }
        return bytes;
    }

    function rpcAdmissionError(reason) {
        return {
            code: -32005,
            message: reason === "request_too_large" ? "RPC request is too large" : "Too many pending RPC requests",
            data: {reason, dispatched: false},
        };
    }

    function createRPCRequestBudget(maximumOutstanding = RPC_POLICY.maximumOutstandingRequests) {
        const origins = new Map;
        let outstanding = 0;
        let retainedBytes = 0;
        return freeze({
            reserve(origin, bytes) {
                const originCount = origins.get(origin) ?? 0;
                if (outstanding >= maximumOutstanding || originCount >= RPC_POLICY.maximumOutstandingPerOrigin ||
                    retainedBytes + bytes > RPC_POLICY.maximumRetainedRequestBytes) { return null; }
                outstanding += 1;
                retainedBytes += bytes;
                origins.set(origin, originCount + 1);
                let released = false;
                return () => {
                    if (released) { return; }
                    released = true;
                    outstanding -= 1;
                    retainedBytes -= bytes;
                    const remaining = origins.get(origin) - 1;
                    if (remaining === 0) { origins.delete(origin); }
                    else { origins.set(origin, remaining); }
                };
            },
        });
    }

    function isNativeEnqueueAcknowledgement(response, id) {
        const decoded = decodeMessage("NativeEnqueueAcknowledgement", response);
        return decoded !== null && decoded.id === id;
    }

    function isBroadcastRequest(message) {
        return protocol.isBroadcastRequest(message?.provider, message?.name);
    }

    function hasAdmissionRefusal(value) {
        return isRecord(value) && hasOwn(value, "admissionRefusal");
    }

    function decodeAdmissionRefusal(contract, value, message) {
        const envelope = decodeMessage(contract, value);
        if (!envelope) { return null; }
        const {admissionRefusal, reply} = envelope;
        const terminal = reply.response ?? reply;
        if (terminal.id !== message.id || terminal.provider !== message.provider ||
            terminal.name !== message.name) { return null; }
        return {admissionRefusal, terminal, state: reply.state ?? null};
    }

    function decodeNativeAdmissionRejection(response, id) {
        const decoded = decodeMessage("NativeAdmissionRejection", response);
        return decoded && (id === undefined || decoded.id === id) ? decoded : null;
    }

    function nativeAdmissionError(rejection) {
        return {
            code: rejection.code,
            message: rejection.reason === "busy" ? "Big Wallet is busy. Try again shortly."
                : rejection.reason === "request_too_large" ? "Request exceeds the size limit"
                : "Request exceeds the complexity limit",
            data: {reason: rejection.reason, dispatched: false},
        };
    }

    function decodeNativeResponse(value, correlationId) {
        const decoded = decodeMessage("NativeResponse", value);
        if (!decoded || correlationId !== undefined && decoded.id !== correlationId ||
            decoded.provider === "multiple" && !hasBoundedJSON(decoded)) { return null; }
        return decoded;
    }

    function isCanonicalConfigurationKey(key) {
        return typeof key === "string" && configurationIdentityForURL(key)?.configurationKey === key;
    }

    function isValidCompletionBatch(items) {
        return items.every(item => isCanonicalConfigurationKey(item.configurationKey)) &&
            new Set(items.map(item => item.requestToken)).size === items.length;
    }

    function decodeCompletionBatchReply(value, expectedID, items) {
        const reply = protocol.decodeNativeReply("applyCompletedResponses", value, expectedID);
        return reply && reply.results.length === items.length &&
            reply.results.every((result, index) => result.requestToken === items[index].requestToken) ? reply : null;
    }

    function isCanonicalEthereumChainId(value) { return isMessage("EthereumChainID", value); }
    function isSolanaPublicKey(value) { return isMessage("SolanaPublicKey", value); }

    function configurationIdentityForURL(value) {
        if (typeof value !== "string") { return null; }
        try {
            const url = new URL(value);
            if ((url.protocol === "http:" || url.protocol === "https:") && url.host) {
                return {
                    host: url.host,
                    configurationKey: url.origin,
                };
            }
            if (url.protocol === "file:") {
                url.search = "";
                url.hash = "";
                return {
                    host: url.href,
                    configurationKey: url.href,
                };
            }
        } catch {}
        return null;
    }

    function privacyForTab(tab, privateContext) {
        if (privateContext === true || tab?.incognito === true) { return "private"; }
        if (privateContext !== undefined && typeof privateContext !== "boolean") { return "unknown"; }
        return typeof tab?.incognito === "boolean" ? "normal" : "unknown";
    }

    function makeNativeContext(source, privateBrowsing, metadata = {}) {
        if (typeof privateBrowsing !== "boolean") { return null; }
        const context = decodeMessage("NativeTransportContext", {source, privateBrowsing, ...metadata});
        if (!context || source === "site" && (
            configurationIdentityForURL(context.site.configurationKey)?.configurationKey !== context.site.configurationKey ||
            configurationIdentityForURL(context.site.configurationKey)?.host !== context.site.host
        )) { return null; }
        return context;
    }

    function popupNativeContext(tab, privateContext) {
        const privacy = privacyForTab(tab, privateContext);
        return makeNativeContext("popup", privacy === "unknown" ? undefined : privacy === "private");
    }

    function workerNativeContext(privateBrowsing) {
        return makeNativeContext("worker", privateBrowsing);
    }

    function runtimeNativeContext(context, request) {
        if (context?.kind === "content") {
            const documentSession = protocol.decode("PrivateToken", request?.documentSession);
            if (!documentSession) { return null; }
            return makeNativeContext("site", context.privacy === "unknown" ? undefined : context.privacy === "private", {
                site: context.identity,
                document: {...context.document, documentSession},
            });
        }
        if (context?.kind === "popup") {
            const asserted = decodeMessage("NativePopupContext", request?.[NATIVE_CONTEXT_KEY]);
            if (!asserted) { return null; }
            return context.privacy === "private" ? makeNativeContext("popup", true) : asserted;
        }
        return null;
    }

    function authorizeRuntimeMessage(receiver, request, sender, runtime) {
        try {
            if (typeof receiver !== "string" || !isRecord(request) || !isRecord(sender)) {
                return null;
            }
            const extensionId = runtime?.id;
            const subject = pageValue(request, "subject");
            const url = pageValue(sender, "url");
            if (typeof extensionId !== "string" || extensionId.length === 0 ||
                pageValue(sender, "id") !== extensionId || typeof subject !== "string" ||
                typeof url !== "string") {
                return null;
            }
            const tab = optionalPageValue(sender, "tab");
            const privateContext = optionalPageValue(sender, "incognito");
            if (privateContext !== undefined && typeof privateContext !== "boolean") { return null; }
            let kind;
            let identity = null;
            let tabId = null;
            let document = null;
            let privacy = privateContext === true ? "private" : "unknown";
            if (tab !== undefined) {
                if (!hasOwn(sender, "tab") || !isRecord(tab)) { return null; }
                tabId = pageValue(tab, "id");
                if (!isSafeInteger(tabId) || tabId < 0 || pageValue(sender, "frameId") !== 0) {
                    return null;
                }
                identity = configurationIdentityForURL(url);
                if (!identity) { return null; }
                const origin = optionalPageValue(sender, "origin");
                if (!identity.configurationKey.startsWith("file:") && origin !== undefined && origin !== identity.configurationKey) {
                    return null;
                }
                const documentId = optionalPageValue(sender, "documentId");
                if (documentId !== undefined && (typeof documentId !== "string" ||
                    documentId.length === 0 || documentId.length > 128)) { return null; }
                document = freeze({tabId, frameId: 0, ...(documentId === undefined ? {} : {documentId})});
                privacy = privacyForTab({incognito: optionalPageValue(tab, "incognito")}, privateContext);
                kind = "content";
                freeze(identity);
            } else if (url === runtime.getURL("popup.html")) {
                kind = "popup";
            } else {
                const rootURL = runtime.getURL("");
                if (url !== runtime.getURL("service_worker.js") &&
                    url !== rootURL && `${url}/` !== rootURL) {
                    return null;
                }
                kind = "worker";
            }
            if (!RUNTIME_MESSAGE_SUBJECTS[receiver]?.[kind]?.includes(subject)) { return null; }
            return freeze({
                kind,
                identity,
                document,
                privacy,
                tabId,
            });
        } catch {
            return null;
        }
    }

    function isProviderRevisions(value) { return isMessage("ProviderRevisions", value); }

    function isManualSwitchAcknowledgement(value, id, configurationKey) {
        const decoded = decodeMessage("ManualSwitchAcknowledgement", value);
        return decoded !== null && decoded.id === id &&
            decoded.configurationKey === configurationKey &&
            isCanonicalConfigurationKey(configurationKey) &&
            hasBoundedJSON(decoded);
    }

    function isManualSwitchTerminalResponse(response, id) {
        const terminal = decodeNativeResponse(response, id);
        return terminal !== null && terminal.name === "switchAccount" &&
            terminal.provider === "multiple" && (terminal.kind === "error" ||
                terminal.result === null);
    }

    function isPendingRequestAvailable(request) { return isMessage("PendingRequestAvailable", request); }

    function isConfigurationInvalidated(request) {
        const decoded = decodeMessage("ConfigurationInvalidated", request);
        return decoded !== null && isCanonicalConfigurationKey(decoded.configurationKey);
    }

    function genId() {
        return Date.now() + Math.floor(Math.random() * 1000);
    }

    function genPrivateToken() {
        const values = new Uint32Array(4);
        crypto.getRandomValues(values);
        return Array.from(values, value => value.toString(16).padStart(8, "0")).join("");
    }

    function withTimeout(value, milliseconds) {
        return new Promise((resolve, reject) => {
            let settled = false;
            const finish = (action, result) => {
                if (settled) { return; }
                settled = true;
                clearTimeout(timer);
                action(result);
            };
            const timer = setTimeout(() => {
                const error = new Error("Operation timed out");
                error.name = "TimeoutError";
                finish(reject, error);
            }, milliseconds);
            Promise.resolve(value).then(
                result => finish(resolve, result),
                error => finish(reject, error)
            );
        });
    }

    function createTrustedNativeMessageSender({sendRawNativeMessage}) {
        return function sendTrustedNativeMessage(message, trustedContext) {
            if (!trustedContext) { throw new TypeError("Native request context is unavailable"); }
            const payload = {...message};
            if (hasOwn(payload, NATIVE_CONTEXT_KEY)) { throw new TypeError("Native request context must be supplied separately"); }
            const type = Object.prototype.hasOwnProperty.call(payload, "subject") ? "NativeCommand" : "DappRequest";
            if (trustedContext.source === "site") {
                for (const name of ["host", "configurationKey"]) {
                    if (hasOwn(payload, name) && payload[name] !== trustedContext.site[name]) {
                        throw new TypeError("Native request identity changed");
                    }
                }
                if (type === "DappRequest") { payload.host = trustedContext.site.host; }
                if (type === "DappRequest" || ["getLatestConfiguration", "disconnect", "pollResponse", "acknowledgeResponse", "releaseResponse", "confirmResponse", "showApproval"].includes(payload.subject)) {
                    payload.configurationKey = trustedContext.site.configurationKey;
                }
            }
            const checked = protocol.build(type, payload);
            const response = sendRawNativeMessage({
                ...checked,
                [NATIVE_CONTEXT_KEY]: trustedContext,
            });
            return Promise.resolve(response).then(value => {
                if (!isRecord(value) || !hasOwn(value, "nativeAdmissionRejected")) { return value; }
                const rejection = decodeNativeAdmissionRejection(value, checked.id);
                if (!rejection) { throw new TypeError("Invalid native admission response"); }
                return rejection;
            });
        };
    }

    return Object.freeze({
        BUILD_VERSION,
        CONTENT_TO_PAGE_DIRECTION,
        INSTALL_PROVIDER_EVENT: "big-wallet:install-provider",
        MANUAL_SWITCH_ACKNOWLEDGED_SUBJECT,
        MANUAL_SWITCH_INTENT_SUBJECT,
        PAGE_TO_CONTENT_DIRECTION,
        NATIVE_CONTEXT_KEY,
        PROVIDER_QUERY_EVENT: "big-wallet:query-provider",
        PROVIDER_READY_EVENT: "big-wallet:provider-ready",
        PROVIDER_REPLACED_ERROR_CODE,
        PROVIDER_REPLACED_MESSAGE,
        WORKFLOW_POLICY,
        RPC_POLICY,
        WORKFLOW_VERSION,
        approvalBody,
        ethereumApprovalParameters,
        maximumApprovalDepth: protocol.constants.MAX_JSON_DEPTH - 3,
        authorizeRuntimeMessage,
        configurationIdentityForURL,
        decodeMessage,
        isMessage,
        decodeConfigurationSnapshot,
        decodePageResponse,
        decodeNativeResponse,
        decodeNativeReply: protocol.decodeNativeReply,
        decodeCompletionBatchReply,
        decodeNativeAdmissionRejection,
        nativeAdmissionError,
        createTrustedNativeMessageSender,
        popupNativeContext,
        privacyForTab,
        runtimeNativeContext,
        rpcRequestByteCount,
        rpcAdmissionError,
        createRPCRequestBudget,
        workerNativeContext,
        genId,
        genPrivateToken,
        isBroadcastRequest,
        hasAdmissionRefusal,
        decodeAdmissionRefusal,
        isConfigurationInvalidated,
        isAuthorityVersion,
        isCanonicalConfigurationKey,
        isCanonicalEthereumChainId,
        isValidCompletionBatch,
        isManualSwitchAcknowledgement,
        isManualSwitchTerminalResponse,
        isNativeEnqueueAcknowledgement,
        isPendingRequestAvailable,
        isPrivateToken,
        isProviderRevisions,
        isRecord,
        isRequestToken,
        isValidRequestId,
        withTimeout,
    });
});

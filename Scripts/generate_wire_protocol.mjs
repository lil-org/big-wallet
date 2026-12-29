#!/usr/bin/env node

import {readFileSync, writeFileSync, mkdirSync} from "node:fs";
import {dirname, resolve} from "node:path";
import {fileURLToPath} from "node:url";

const arguments_ = process.argv.slice(2);
let mode = null;
let root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
let definitionPath;
for (let index = 0; index < arguments_.length; index += 1) {
    const argument = arguments_[index];
    if (argument === "--write" || argument === "--check") {
        if (mode) { throw new Error("Choose exactly one of --write and --check"); }
        mode = argument;
    } else if (argument === "--root" || argument === "--definition") {
        const value = arguments_[++index];
        if (!value || value.startsWith("--")) { throw new Error(`Missing value for ${argument}`); }
        if (argument === "--root") { root = resolve(value); }
        else { definitionPath = resolve(value); }
    } else { throw new Error(`Unknown argument: ${argument}`); }
}
if (!mode) { throw new Error("Usage: generate_wire_protocol.mjs --write|--check [--root path] [--definition path]"); }
definitionPath ??= resolve(root, "Safari Shared/Protocol/wire-protocol.json");
const definition = JSON.parse(readFileSync(definitionPath, "utf8"));
const object = value => value !== null && typeof value === "object" && !Array.isArray(value);
function keys(value, allowed, required = allowed) {
    if (!object(value) || Object.keys(value).some(key => !allowed.includes(key)) ||
        required.some(key => !Object.hasOwn(value, key))) { throw new Error("Invalid definition keys"); }
}
keys(definition, ["definitionVersion", "constants", "types", "depthReservations", "nativeReplies"]);
if (definition.definitionVersion !== 1 || !object(definition.constants) || !object(definition.types)) {
    throw new Error("Unsupported protocol definition");
}
const constants = definition.constants;
const numericConstants = ["WORKFLOW_VERSION", "PROVIDER_REPLACED_ERROR_CODE", "MAX_MANUAL_SWITCH_JSON_LENGTH", "MAX_PAYLOAD_BYTES", "MAX_POPUP_RESPONSE_BYTES", "MAX_JSON_DEPTH"];
const stringConstants = ["PAGE_TO_CONTENT_DIRECTION", "CONTENT_TO_PAGE_DIRECTION", "PROVIDER_REPLACED_MESSAGE", "NATIVE_CONTEXT_KEY", "MANUAL_SWITCH_INTENT_SUBJECT", "MANUAL_SWITCH_ACKNOWLEDGED_SUBJECT"];
keys(constants, [...numericConstants, ...stringConstants, "WORKFLOW_POLICY", "RPC_POLICY", "RUNTIME_MESSAGE_SUBJECTS"]);
for (const key of numericConstants) { if (!Number.isSafeInteger(constants[key]) || constants[key] <= 0) { throw new Error(`Invalid constant ${key}`); } }
for (const key of stringConstants) { if (typeof constants[key] !== "string" || constants[key].length === 0) { throw new Error(`Invalid constant ${key}`); } }
const policy = constants.WORKFLOW_POLICY;
const policyNumbers = ["maximumOrigins", "maximumRequests", "maximumRequestsPerHost", "maximumRetainedRequests", "requestTTLMilliseconds", "responseExpiryMilliseconds"];
keys(policy, ["maximumNativeChainIdHex", ...policyNumbers, "approvalFields", "broadcastMethods", "selectionAccountCoins", "solanaClusterValues", "solanaSendOptionKeys"]);
for (const key of policyNumbers) { if (!Number.isSafeInteger(policy[key]) || policy[key] <= 0) { throw new Error(`Invalid workflow policy ${key}`); } }
const rpcPolicy = constants.RPC_POLICY;
const rpcPolicyNumbers = ["maximumRequestBytes", "maximumResponseBytes", "maximumActivePerOrigin", "maximumActiveRequests", "maximumOutstandingPerOrigin", "maximumOutstandingRequests", "maximumRetainedRequestBytes", "maximumBufferedResponseBytes", "maximumQueueWaitMilliseconds", "maximumLifetimeMilliseconds"];
keys(rpcPolicy, [...rpcPolicyNumbers, "knownReadMethods"]);
for (const key of rpcPolicyNumbers) { if (!Number.isSafeInteger(rpcPolicy[key]) || rpcPolicy[key] <= 0) { throw new Error(`Invalid RPC policy ${key}`); } }
if (typeof policy.maximumNativeChainIdHex !== "string" || !/^[1-9a-f][0-9a-f]{0,15}$/.test(policy.maximumNativeChainIdHex) || policy.maximumNativeChainIdHex.length === 16 && policy.maximumNativeChainIdHex > "7fffffffffffffff") { throw new Error("Invalid native chain bound"); }
function stringList(value) {
    return Array.isArray(value) && value.length > 0 && value.every(item => typeof item === "string" && item.length > 0) && new Set(value).size === value.length;
}
if (!stringList(rpcPolicy.knownReadMethods) || rpcPolicy.knownReadMethods.some(method =>
    !/^[A-Za-z]/.test(method) || /[^A-Za-z0-9_]/.test(method))) {
    throw new Error("Invalid RPC policy knownReadMethods");
}
for (const key of ["selectionAccountCoins", "solanaClusterValues", "solanaSendOptionKeys"]) { if (!stringList(policy[key])) { throw new Error(`Invalid workflow policy ${key}`); } }
keys(policy.approvalFields, ["ethereum", "solana"]);
keys(policy.broadcastMethods, Object.keys(policy.approvalFields));
const broadcasts = Object.entries(policy.broadcastMethods).flatMap(([provider, methods]) => {
    if (!stringList(methods) || methods.some(method => !Object.hasOwn(policy.approvalFields[provider], method))) {
        throw new Error(`Invalid broadcast methods for ${provider}`);
    }
    return methods.map(method => [provider, method]);
});
function validateApprovalFields(fields, allowEmpty) {
    if (!Array.isArray(fields) || (!allowEmpty || fields.length) && !stringList(fields) ||
        fields.some(key => !/^[A-Za-z][A-Za-z0-9]*$/.test(key))) {
        throw new Error("Invalid approval field list");
    }
}
for (const [provider, methods] of Object.entries(policy.approvalFields)) {
    for (const contract of ["ProviderRequest", "DappRequest"]) {
        const entry = definition.types[contract].oneOf.find(rule => rule.required.provider.const === provider);
        keys(methods, entry.required.name.enum);
    }
    for (const [name, rule] of Object.entries(methods)) {
        if (provider === "ethereum" && name === "signTransaction") {
            keys(rule, ["fields", "accessListEntry", "unsupported"]);
        } else if (provider === "ethereum" && name === "addEthereumChain") {
            keys(rule, ["fields", "nativeCurrency"]);
        } else {
            validateApprovalFields(rule, true);
            continue;
        }
        for (const fields of Object.values(rule)) { validateApprovalFields(fields, false); }
        if (rule.unsupported?.some(key => rule.fields.includes(key))) { throw new Error("Conflicting approval fields"); }
    }
}
const routes = constants.RUNTIME_MESSAGE_SUBJECTS;
keys(routes, ["worker", "content", "popup"]);
keys(routes.worker, ["content", "popup"]);
keys(routes.content, ["worker", "popup"]);
keys(routes.popup, ["worker"]);
for (const receivers of Object.values(routes)) { for (const subjects of Object.values(receivers)) { if (!stringList(subjects)) { throw new Error("Invalid runtime routes"); } } }
const types = {...definition.types};
keys(types.AdmissionRefusalReason, ["cases"]);
const refusals = types.AdmissionRefusalReason.cases;
if (!object(refusals)) { throw new Error("Invalid admission refusal cases"); }
const refusalReasons = Object.keys(refusals);
for (const rule of Object.values(refusals)) {
    keys(rule, ["requiresState", "provider"], ["requiresState"]);
    if (typeof rule.requiresState !== "boolean" ||
        rule.provider !== undefined && (typeof rule.provider !== "string" || !Object.hasOwn(policy.broadcastMethods, rule.provider))) {
        throw new Error("Invalid admission refusal policy");
    }
}
types.AdmissionRefusalReason = {enum: refusalReasons};

function broadcastRefusal(layout) {
    const record = required => ({type: "object", required, optional: {}});
    const id = {ref: "RequestID"};
    const state = {ref: "ConfigurationSnapshot"};
    const oneOf = [];
    for (const [reason, rule] of Object.entries(refusals)) {
        for (const [provider, methods] of Object.entries(policy.broadcastMethods)) {
            if (rule.provider !== undefined && provider !== rule.provider) { continue; }
            const fields = {id, provider: {const: provider}, name: {enum: methods}, kind: {const: "error"}, error: {ref: "ProviderError"}};
            let reply;
            if (layout === "native") {
                const response = record({...fields, approvalCommitted: {const: false}, authorizationFailure: {const: false}});
                reply = rule.requiresState ? {...record({id, response, state}), matchingResponseID: "response"} : response;
            } else {
                reply = record({...fields, state: rule.requiresState ? state : {type: "null"}});
            }
            oneOf.push(record({admissionRefusal: {const: reason}, reply}));
        }
    }
    return {oneOf};
}
for (const [name, layout] of [["NativeAdmissionRefusal", "native"], ["PageAdmissionRefusal", "page"]]) {
    keys(types[name], ["broadcastRefusal"]);
    if (types[name].broadcastRefusal !== layout) { throw new Error(`Invalid refusal layout for ${name}`); }
    types[name] = broadcastRefusal(layout);
}
const depthReservations = definition.depthReservations;
if (!object(depthReservations)) { throw new Error("Invalid depth reservations"); }
for (const [name, reserved] of Object.entries(depthReservations)) {
    if (!Object.hasOwn(types, name) || !Number.isSafeInteger(reserved) || reserved < 0 || reserved >= constants.MAX_JSON_DEPTH) {
        throw new Error(`Invalid depth reservation ${name}`);
    }
}
const formats = ["privateToken", "uuid", "authorityContext", "ethereumChain", "ethereumTransactionHash", "solanaPublicKey"];
function validateRule(rule) {
    if (!object(rule)) { throw new Error("Invalid rule"); }
    if (Object.hasOwn(rule, "constant")) {
        keys(rule, ["constant"]);
        if (!Object.hasOwn(definition.constants, rule.constant) || !["string", "boolean", "number"].includes(typeof definition.constants[rule.constant])) { throw new Error(`Unknown scalar constant ${rule.constant}`); }
    } else if (Object.hasOwn(rule, "ref")) {
        keys(rule, ["ref"]);
        if (!Object.hasOwn(types, rule.ref)) { throw new Error(`Unknown reference ${rule.ref}`); }
    } else if (Object.hasOwn(rule, "const")) {
        keys(rule, ["const"]);
        if (!["string", "boolean", "number"].includes(typeof rule.const) && rule.const !== null) { throw new Error("Invalid constant"); }
        if (typeof rule.const === "number" && !Number.isFinite(rule.const)) { throw new Error("Nonfinite constant"); }
    } else if (Object.hasOwn(rule, "enum")) {
        keys(rule, ["enum"]);
        if (!Array.isArray(rule.enum) || rule.enum.length === 0 || rule.enum.some(value => typeof value !== "string") || new Set(rule.enum).size !== rule.enum.length) { throw new Error("Invalid enum"); }
    } else if (Object.hasOwn(rule, "oneOf")) {
        keys(rule, ["oneOf"]);
        if (!Array.isArray(rule.oneOf) || rule.oneOf.length < 2) { throw new Error("Invalid union"); }
        rule.oneOf.forEach(validateRule);
    } else {
        switch (rule.type) {
        case "object":
            keys(rule, ["type", "required", "optional", "matchingResponseID"], ["type", "required", "optional"]);
            if (!object(rule.required) || !object(rule.optional) || Object.keys(rule.required).some(key => Object.hasOwn(rule.optional, key))) { throw new Error("Invalid fields"); }
            for (const [name, child] of Object.entries({...rule.required, ...rule.optional})) {
                if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(name) && name !== constants.NATIVE_CONTEXT_KEY) { throw new Error(`Invalid field ${name}`); }
                validateRule(child);
            }
            break;
        case "array":
            keys(rule, ["type", "items", "minItems", "maxItems"], ["type", "items"]);
            validateRule(rule.items);
            for (const bound of [rule.minItems, rule.maxItems]) { if (bound !== undefined && (!Number.isSafeInteger(bound) || bound < 0)) { throw new Error("Invalid array bound"); } }
            if (rule.minItems > rule.maxItems) { throw new Error("Inverted array bounds"); }
            break;
        case "dictionary":
            keys(rule, ["type", "values"]); validateRule(rule.values); break;
        case "string":
            keys(rule, ["type", "minLength", "maxLength", "format", "excluding"], ["type"]);
            for (const bound of [rule.minLength, rule.maxLength]) { if (bound !== undefined && (!Number.isSafeInteger(bound) || bound < 0)) { throw new Error("Invalid string bound"); } }
            if (rule.minLength > rule.maxLength || rule.format !== undefined && !formats.includes(rule.format)) { throw new Error("Invalid string constraint"); }
            if (rule.excluding !== undefined && (!Array.isArray(rule.excluding) || rule.excluding.some(value => typeof value !== "string"))) { throw new Error("Invalid string exclusion"); }
            break;
        case "integer":
            keys(rule, ["type", "minimum", "maximum"]);
            if (!Number.isSafeInteger(rule.minimum) || !Number.isSafeInteger(rule.maximum) || rule.minimum > rule.maximum) { throw new Error("Invalid integer bounds"); }
            break;
        case "wholeNumber":
            keys(rule, ["type", "minimum", "maximum"]);
            if (!Number.isInteger(rule.minimum) || !Number.isInteger(rule.maximum) || rule.minimum > rule.maximum) { throw new Error("Invalid whole number bounds"); }
            break;
        case "boolean": case "number": case "null": case "json": keys(rule, ["type"]); break;
        default: throw new Error(`Unsupported rule ${rule.type}`);
        }
    }
}
for (const [name, rule] of Object.entries(types)) {
    if (!/^[A-Z][A-Za-z0-9]*$/.test(name)) { throw new Error(`Invalid type name ${name}`); }
    validateRule(rule);
}
function checkReferences(name, active = new Set()) {
    if (active.has(name)) { throw new Error(`Recursive schema reference ${name}`); }
    const next = new Set(active).add(name);
    function visit(rule) {
        if (rule.ref) { checkReferences(rule.ref, next); }
        else if (rule.oneOf) { rule.oneOf.forEach(visit); }
        else if (rule.type === "object") { Object.values({...rule.required, ...rule.optional}).forEach(visit); }
        else if (rule.type === "array") { visit(rule.items); }
        else if (rule.type === "dictionary") { visit(rule.values); }
    }
    visit(types[name]);
}
Object.keys(types).forEach(name => checkReferences(name));

function objectBranches(rule) {
    if (rule.ref) { return objectBranches(types[rule.ref]); }
    return rule.oneOf ? rule.oneOf.flatMap(objectBranches) : [rule];
}

function requiresID(rule) {
    return rule && objectBranches(rule).every(branch => branch.required?.id?.ref === "RequestID");
}

const nativeReplies = definition.nativeReplies;
keys(nativeReplies, types.NativeCommand.oneOf.map(branch => branch.required?.subject?.const));
for (const name of Object.values(nativeReplies)) {
    if (typeof name !== "string" || !Object.hasOwn(types, name) ||
        !["PopupQueueReply", "PopupCommandResult"].includes(name) && !requiresID(types[name])) {
        throw new Error(`Invalid native reply contract ${name}`);
    }
}

const nodes = [];
const nodeIDs = new Map();
function node(rule) {
    if (rule.matchingResponseID !== undefined && (typeof rule.matchingResponseID !== "string" ||
        !requiresID(rule) || !requiresID(rule.required[rule.matchingResponseID]))) {
        throw new Error("Response ID comparison requires two request IDs");
    }
    const serialized = JSON.stringify(rule);
    if (nodeIDs.has(serialized)) { return nodeIDs.get(serialized); }
    const id = nodes.length;
    nodes.push(rule); nodeIDs.set(serialized, id);
    if (rule.oneOf) { rule.oneOf.forEach(node); }
    if (rule.type === "object") { Object.values({...rule.required, ...rule.optional}).forEach(node); }
    if (rule.items) { node(rule.items); }
    if (rule.values) { node(rule.values); }
    return id;
}
Object.values(types).forEach(node);
const quote = JSON.stringify;
const lowerCamel = name => name.replace(/^[A-Z]+(?=[A-Z][a-z]|$)/, value => value.toLowerCase()).replace(/^[A-Z]/, value => value.toLowerCase());
const reservedNames = new Set([
    "Message", "JSONValue", "JSONObject", "ValidatedObject", "Key", "WireProtocol", "NativeCommandSubject", "Replies",
    "String", "Double", "Bool", "Int", "Int64", "UInt64", "Decimal", "NSNumber", "NSDecimalNumber", "NSNull",
    "Data", "JSONSerialization", "NSDictionary", "Array", "Set", "Any", "Type", "UUID", "Sendable", "RawRepresentable", "CaseIterable",
    "Decoder", "Encoder", "CodingKey", "Codable", "Decodable", "DecodingError", "EncodingError",
    "ProtocolJSONValue", "ProtocolTypeName",
]);
const swiftCases = new Set();
const swiftKeywords = new Set([
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout",
    "internal", "let", "operator", "precedencegroup", "private", "protocol", "public", "rethrows", "static",
    "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue", "default", "defer", "do",
    "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch", "throw", "where", "while",
    "Any", "as", "false", "is", "nil", "self", "Self", "super", "throws", "true", "try",
]);
for (const name of Object.keys(types)) {
    const caseName = lowerCamel(name);
    if (reservedNames.has(name) || swiftCases.has(caseName) || swiftKeywords.has(caseName)) { throw new Error(`Conflicting generated type name ${name}`); }
    swiftCases.add(caseName);
}
if (!stringList(refusalReasons) || refusalReasons.some(reason =>
    !/^[a-z]/.test(reason) || /[^A-Za-z0-9]/.test(reason) || swiftKeywords.has(reason) || reason === "rawValue")) {
    throw new Error("Invalid admission refusal reason");
}
const jsCall = (rule, value) => `n${node(rule)}(${value}, context)`;
function jsNode(rule, id) {
    if (rule.constant) { rule = {const: definition.constants[rule.constant]}; }
    let body;
    if (rule.ref) { body = `return ${jsCall(types[rule.ref], "value")};`; }
    else if (Object.hasOwn(rule, "const")) { body = `if (value !== ${quote(rule.const)}) { invalid(); } return value;`; }
    else if (rule.enum) { body = `if (${rule.enum.map(value => `value !== ${quote(value)}`).join(" && ")}) { invalid(); } return value;`; }
    else if (rule.oneOf) { body = rule.oneOf.map(child => `try { return ${jsCall(child, "value")}; } catch {}`).join("\n        ") + "\n        return invalid();"; }
    else switch (rule.type) {
    case "string": body = `if (typeof value !== "string"${rule.minLength !== undefined ? ` || value.length < ${rule.minLength}` : ""}${rule.maxLength !== undefined ? ` || value.length > ${rule.maxLength}` : ""}${rule.format ? ` || !format${rule.format}(value)` : ""}${(rule.excluding || []).map(value => ` || value === ${quote(value)}`).join("")}) { invalid(); } return value;`; break;
    case "integer": body = `if (!integer(value) || value < ${rule.minimum} || value > ${rule.maximum}) { invalid(); } return value;`; break;
    case "wholeNumber": body = `if (!wholeNumber(value) || value < ${rule.minimum} || value > ${rule.maximum}) { invalid(); } return value;`; break;
    case "number": body = `if (typeof value !== "number" || !finite(value)) { invalid(); } return value;`; break;
    case "boolean": body = `if (typeof value !== "boolean") { invalid(); } return value;`; break;
    case "null": body = `if (value !== null) { invalid(); } return null;`; break;
    case "json": body = "return json(value, context);"; break;
    case "array": body = `return array(value, context, n${node(rule.items)}, ${rule.minItems ?? 0}, ${rule.maxItems ?? "Infinity"});`; break;
    case "dictionary": body = `return dictionary(value, context, n${node(rule.values)});`; break;
    case "object": {
        const required = Object.keys(rule.required), optional = Object.keys(rule.optional);
        const lines = [`record(value, ${quote(required)}, ${quote(optional)});`, "const previous = enter(value, context);", "try {", "    const result = create(null);"];
        for (const [key, child] of Object.entries(rule.required)) { lines.push(`    put(result, ${quote(key)}, ${jsCall(child, `read(value, ${quote(key)})`)});`); }
        for (const [key, child] of Object.entries(rule.optional)) { lines.push(`    if (descriptor(value, ${quote(key)})) { put(result, ${quote(key)}, ${jsCall(child, `read(value, ${quote(key)})`)}); }`); }
        if (rule.matchingResponseID) { lines.push(`    if (result.id !== result.${rule.matchingResponseID}.id) { invalid(); }`); }
        lines.push("    return freeze(result);", "} finally { context.path = previous; }");
        body = lines.join("\n        "); break;
    }
    }
    return `    function n${id}(value, context) {\n        ${body}\n    }`;
}

const jsRuntime = String.raw`
    const descriptor = Object.getOwnPropertyDescriptor;
    const ownKeys = Reflect.ownKeys;
    const create = Object.create;
    const define = Object.defineProperty;
    const freeze = Object.freeze;
    const isArray = Array.isArray;
    const integer = Number.isSafeInteger;
    const wholeNumber = Number.isInteger;
    const finite = Number.isFinite;
    const apply = Reflect.apply;
    const hasOwn = Object.prototype.hasOwnProperty;
    const string = String;
    const regexpExec = RegExp.prototype.exec;
    const indexOf = String.prototype.indexOf;
    const slice = String.prototype.slice;
    const normalize = String.prototype.normalize;
    const ErrorType = TypeError;
    const patterns = freeze({
        privateToken: /^[0-9a-f]{32}$/,
        uuid: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
        authorityContext: /^[0-9a-f]{64}$/,
        ethereumChain: /^0x[1-9a-f][0-9a-f]*$/,
        ethereumTransactionHash: /^0x[0-9a-f]{64}$/i,
    });
    function invalid() { throw new ErrorType("Invalid Big Wallet protocol value"); }
    function read(value, key) {
        const property = descriptor(value, key);
        if (!property || !apply(hasOwn, property, ["value"])) { return invalid(); }
        return property.value;
    }
    function put(value, key, item) {
        define(value, key, {__proto__: null, enumerable: true, value: item});
    }
    function isBroadcastRequest(provider, method) {
        return ${broadcasts.map(([provider, method]) =>
            `(provider === ${quote(provider)} && method === ${quote(method)})`).join(" ||\n            ")};
    }
    function decodeNativeReply(subject, value, expectedID) {
        if (!integer(expectedID)) { return null; }
        let contract;
        switch (subject) {
${Object.entries(nativeReplies).map(([subject, name]) => `        case ${quote(subject)}: contract = ${quote(name)}; break;`).join("\n")}
        default: return null;
        }
        const reply = decode(contract, value);
        if (contract === "PopupQueueReply") { return reply; }
        if (contract === "PopupCommandResult") {
            return reply?.approval && reply.approval.id !== expectedID ? null : reply;
        }
        return reply?.id === expectedID ? reply : null;
    }
    function maximumJSONDepth(typeName) {
        switch (typeName) {
${Object.entries(depthReservations).map(([name, reserved]) => `        case ${quote(name)}: return ${constants.MAX_JSON_DEPTH - reserved};`).join("\n")}
        default: return ${constants.MAX_JSON_DEPTH};
        }
    }
    function enter(value, context) {
        const previous = context.path;
        const depth = previous ? previous.depth + 1 : 1;
        if (depth > context.maximumDepth) { invalid(); }
        for (let path = previous; path; path = path.parent) {
            if (path.value === value) { invalid(); }
        }
        context.path = {__proto__: null, value, parent: previous, depth};
        return previous;
    }
    function record(value, required, optional) {
        if (!value || typeof value !== "object" || isArray(value)) { invalid(); }
        const names = ownKeys(value);
        if (names.length < required.length || names.length > required.length + optional.length) { invalid(); }
        for (let index = 0; index < names.length; index += 1) {
            const name = names[index];
            let allowed = false;
            for (let i = 0; i < required.length; i += 1) { if (name === required[i]) { allowed = true; } }
            for (let i = 0; i < optional.length; i += 1) { if (name === optional[i]) { allowed = true; } }
            if (!allowed) { invalid(); }
            read(value, name);
        }
        for (let index = 0; index < required.length; index += 1) { read(value, required[index]); }
    }
    function array(value, context, decodeItem, minimum, maximum) {
        if (!isArray(value)) { return invalid(); }
        const length = read(value, "length");
        if (!integer(length) || length < minimum || length > maximum) { invalid(); }
        const names = ownKeys(value);
        let hasToJSON = false;
        for (let index = 0; index < names.length; index += 1) {
            const name = names[index];
            if (name === "length") { continue; }
            if (name === "toJSON") {
                const property = descriptor(value, name);
                if (property.enumerable || !apply(hasOwn, property, ["value"]) || property.value !== undefined) { invalid(); }
                hasToJSON = true;
                continue;
            }
            if (typeof name !== "string" || !integer(+name) || +name < 0 || +name >= length || string(+name) !== name) { invalid(); }
        }
        if (names.length !== length + 1 + (hasToJSON ? 1 : 0)) { invalid(); }
        const previous = enter(value, context);
        try {
            const result = [];
            for (let index = 0; index < length; index += 1) { put(result, index, decodeItem(read(value, string(index)), context)); }
            define(result, "toJSON", {__proto__: null, value: undefined});
            return freeze(result);
        } finally { context.path = previous; }
    }
    function dictionary(value, context, decodeItem) {
        if (!value || typeof value !== "object" || isArray(value)) { return invalid(); }
        const previous = enter(value, context);
        try {
            const names = ownKeys(value);
            const canonicalNames = create(null);
            for (let index = 0; index < names.length; index += 1) {
                if (typeof names[index] !== "string") { invalid(); }
                const canonicalName = apply(normalize, names[index], ["NFC"]);
                if (apply(hasOwn, canonicalNames, [canonicalName])) { invalid(); }
                put(canonicalNames, canonicalName, true);
            }
            const result = create(null);
            for (let index = 0; index < names.length; index += 1) {
                put(result, names[index], decodeItem(read(value, names[index]), context));
            }
            return freeze(result);
        } finally { context.path = previous; }
    }
    function json(value, context) {
        if (value === null || typeof value === "string" || typeof value === "boolean" || typeof value === "number" && finite(value)) { return value; }
        return isArray(value) ? array(value, context, json, 0, Infinity) : dictionary(value, context, json);
    }
    function matches(pattern, value) {
        const match = apply(regexpExec, pattern, [value]);
        return match !== null && read(match, "0").length === value.length;
    }
    function formatprivateToken(value) { return matches(patterns.privateToken, value); }
    function formatuuid(value) { return matches(patterns.uuid, value); }
    function formatauthorityContext(value) { return matches(patterns.authorityContext, value); }
    function formatethereumTransactionHash(value) { return matches(patterns.ethereumTransactionHash, value); }
    function formatethereumChain(value) {
        if (!matches(patterns.ethereumChain, value)) { return false; }
        const digits = apply(slice, value, [2]);
        return digits.length < ${policy.maximumNativeChainIdHex.length} || digits.length === ${policy.maximumNativeChainIdHex.length} && digits <= ${quote(policy.maximumNativeChainIdHex)};
    }
    function formatsolanaPublicKey(value) {
        if (value.length < 32 || value.length > 44) { return false; }
        const bytes = create(null);
        bytes[0] = 0;
        let count = 1;
        for (let index = 0; index < value.length; index += 1) {
            let carry = apply(indexOf, "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz", [value[index]]);
            if (carry < 0) { return false; }
            for (let byte = 0; byte < count; byte += 1) { carry += bytes[byte] * 58; bytes[byte] = carry & 255; carry >>= 8; }
            while (carry > 0) { bytes[count++] = carry & 255; carry >>= 8; }
        }
        let zeros = 0;
        while (zeros < value.length && value[zeros] === "1") { zeros += 1; }
        return zeros + (count === 1 && bytes[0] === 0 ? 0 : count) === 32;
    }
`;

function jsType(rule) {
    if (rule.ref) { return rule.ref; }
    if (rule.constant) { return quote(definition.constants[rule.constant]); }
    if (Object.hasOwn(rule, "const")) { return quote(rule.const); }
    if (rule.enum) { return `(${rule.enum.map(quote).join("|")})`; }
    if (rule.oneOf) { return `(${rule.oneOf.map(jsType).join("|")})`; }
    switch (rule.type) {
    case "string": case "number": case "boolean": case "null": return rule.type;
    case "integer": case "wholeNumber": return "number";
    case "json": return "ProtocolJSONValue";
    case "array": return `Array<${jsType(rule.items)}>`;
    case "dictionary": return `Object<string, ${jsType(rule.values)}>`;
    case "object": return `{${[
        ...Object.entries(rule.required).map(([name, child]) => `${name}: ${jsType(child)}`),
        ...Object.entries(rule.optional).map(([name, child]) => `${name}?: ${jsType(child)}`),
    ].join(", ")}}`;
    }
}

function javascript() {
    return `// Generated by Scripts/generate_wire_protocol.mjs.\n(function (root, factory) {\n    const protocol = factory();\n    if (typeof module === "object" && module.exports) { module.exports = protocol; }\n    else { root.BigWalletProtocol = protocol; }\n})(typeof globalThis !== "undefined" ? globalThis : this, function () {\n    "use strict";\n${jsRuntime}\n${nodes.map(jsNode).join("\n\n")}\n\n    const constants = json(${quote(definition.constants)}, {__proto__: null, path: null, nodes: 0, maximumDepth: ${constants.MAX_JSON_DEPTH}});\n    /** @typedef {null|boolean|number|string|Array<ProtocolJSONValue>|Object<string, ProtocolJSONValue>} ProtocolJSONValue */\n${Object.entries(types).map(([name, rule]) => `    /** @typedef {${jsType(rule).replaceAll("*/", "*\\/")}} ${name} */`).join("\n")}\n    /** @typedef {${Object.keys(types).map(quote).join("|")}} ProtocolTypeName */\n\n    /**\n     * @param {ProtocolTypeName} typeName\n     * @param {unknown} value\n     * @returns {ProtocolJSONValue|null}\n     */\n    function decode(typeName, value) {\n        try {\n            const context = {__proto__: null, path: null, nodes: 0, maximumDepth: maximumJSONDepth(typeName)};\n            switch (typeName) {\n${Object.entries(types).map(([name, rule]) => `            case ${quote(name)}: return ${jsCall(rule, "value")};`).join("\n")}\n            default: return null;\n            }\n        } catch { return null; }\n    }\n    /** @param {ProtocolTypeName} typeName @param {unknown} value @returns {boolean} */\n    function isValid(typeName, value) {\n        if (value === null) {\n            try {\n                const context = {__proto__: null, path: null, nodes: 0, maximumDepth: maximumJSONDepth(typeName)};\n                switch (typeName) {\n${Object.entries(types).map(([name, rule]) => `                case ${quote(name)}: ${jsCall(rule, "value")}; return true;`).join("\n")}\n                default: return false;\n                }\n            } catch { return false; }\n        }\n        return decode(typeName, value) !== null;\n    }\n    /**\n     * @param {ProtocolTypeName} typeName\n     * @param {unknown} value\n     * @returns {ProtocolJSONValue}\n     * @throws {TypeError} When the value does not match the named contract.\n     */\n    function build(typeName, value) {\n        const result = decode(typeName, value);\n        if (result === null && !isValid(typeName, value)) { invalid(); }\n        return result;\n    }\n    return freeze({constants, isBroadcastRequest, maximumJSONDepth, decodeNativeReply, decode, isValid, build});\n});\n`;
}

function swiftLiteral(value) {
    if (typeof value === "string") {
        let result = '"';
        for (const character of value) {
            const code = character.codePointAt(0);
            if (character === '"' || character === "\\") { result += "\\" + character; }
            else if (code < 32 || code === 0x7f || code === 0x2028 || code === 0x2029) { result += `\\u{${code.toString(16)}}`; }
            else { result += character; }
        }
        return result + '"';
    }
    if (value === null) { return "NSNull()"; }
    return String(value);
}
const swiftCall = (rule, value) => `n${node(rule)}(${value})`;
function swiftNode(rule, id) {
    if (rule.constant) { rule = {const: definition.constants[rule.constant]}; }
    let body;
    if (rule.ref) { body = `return ${swiftCall(types[rule.ref], "value")}`; }
    else if (Object.hasOwn(rule, "const")) {
        body = typeof rule.const === "boolean" ? `return boolean(value) == ${rule.const}` : typeof rule.const === "number" ? `return number(value) == ${rule.const}` : rule.const === null ? "return value is NSNull" : `guard let value = value as? String else { return false }\n        return exactString(value, ${swiftLiteral(rule.const)})`;
    } else if (rule.enum) { body = `guard let value = value as? String else { return false }\n        return ${rule.enum.map(item => `exactString(value, ${swiftLiteral(item)})`).join(" || ")}`; }
    else if (rule.oneOf) { body = `return ${rule.oneOf.map(child => swiftCall(child, "value")).join(" || ")}`; }
    else switch (rule.type) {
    case "string": {
        const checks = [rule.minLength !== undefined ? `value.utf16.count >= ${rule.minLength}` : null, rule.maxLength !== undefined ? `value.utf16.count <= ${rule.maxLength}` : null, rule.format ? `format${rule.format}(value)` : null, ...(rule.excluding || []).map(value => `!exactString(value, ${swiftLiteral(value)})`)].filter(Boolean);
        body = checks.length ? `guard let value = value as? String else { return false }\n        return ${checks.join(" && ")}` : "return value is String";
        break;
    }
    case "integer": body = `guard let value = number(value), value.rounded(.towardZero) == value else { return false }\n        return value >= ${rule.minimum}.0 && value <= ${rule.maximum}.0`; break;
    case "wholeNumber": body = `guard let value = number(value), value.rounded(.towardZero) == value else { return false }\n        return value >= ${rule.minimum}.0 && value <= ${rule.maximum}.0`; break;
    case "number": body = "return number(value) != nil"; break;
    case "boolean": body = "return boolean(value) != nil"; break;
    case "null": body = "return value is NSNull"; break;
    case "json": body = "return true"; break;
    case "array": body = `guard let values = value as? [Any], values.count >= ${rule.minItems ?? 0}${rule.maxItems === undefined ? "" : `, values.count <= ${rule.maxItems}`} else { return false }\n        return values.allSatisfy { ${swiftCall(rule.items, "$0")} }`; break;
    case "dictionary": body = `guard let values = value as? [String: Any] else { return false }\n        return values.values.allSatisfy { ${swiftCall(rule.values, "$0")} }`; break;
    case "object": {
        const required = Object.keys(rule.required), optional = Object.keys(rule.optional);
        const list = values => `[${values.map(quote).join(", ")}]`;
        const lines = [`guard let value = value as? [String: Any], exactKeys(value, required: ${list(required)}, optional: ${list(optional)}) else { return false }`];
        for (const [key, child] of Object.entries(rule.required)) { lines.push(`guard let field${required.indexOf(key)} = value[${quote(key)}], ${swiftCall(child, `field${required.indexOf(key)}`)} else { return false }`); }
        for (const [key, child] of Object.entries(rule.optional)) { lines.push(`if let field = value[${quote(key)}], !${swiftCall(child, "field")} { return false }`); }
        if (rule.matchingResponseID) {
            lines.push(`guard let id = value["id"], let response = value["${rule.matchingResponseID}"] as? [String: Any],`,
                '      let responseID = response["id"], number(id) == number(responseID) else { return false }');
        }
        lines.push("return true"); body = lines.join("\n        "); break;
    }
    }
    return `    private static func n${id}(_ value: Any) -> Bool {\n        ${body}\n    }`;
}

const swiftRuntime = String.raw`
    enum AdmissionRefusalReason: String, Sendable {
${refusalReasons.map(reason => `        case ${reason}`).join("\n")}
    }

    static func isBroadcastRequest(provider: String, method: String) -> Bool {
        ${broadcasts.map(([provider, method]) =>
            `(exactString(provider, ${swiftLiteral(provider)}) && exactString(method, ${swiftLiteral(method)}))`).join(" ||\n            ")}
    }

    private static func exactKeys(_ value: [String: Any], required: [String], optional: [String]) -> Bool {
        let keys = Set(value.keys.map { Data($0.utf8) })
        let requiredKeys = Set(required.map { Data($0.utf8) })
        let optionalKeys = Set(optional.map { Data($0.utf8) })
        return requiredKeys.isSubset(of: keys) && keys.isSubset(of: requiredKeys.union(optionalKeys))
    }

    private static func exactString(_ value: String, _ expected: String) -> Bool {
        value.utf8.elementsEqual(expected.utf8)
    }

    private static func number(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func boolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == value.startIndex..<value.endIndex
    }

    private static func formatprivateToken(_ value: String) -> Bool { matches(value, "^[0-9a-f]{32}$") }
    private static func formatuuid(_ value: String) -> Bool { matches(value, "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") }
    private static func formatauthorityContext(_ value: String) -> Bool { matches(value, "^[0-9a-f]{64}$") }
    private static func formatethereumTransactionHash(_ value: String) -> Bool { matches(value, "^0[xX][0-9a-fA-F]{64}$") }
    private static func formatethereumChain(_ value: String) -> Bool {
        guard matches(value, "^0x[1-9a-f][0-9a-f]*$") else { return false }
        let digits = String(value.dropFirst(2))
        return digits.count < ${policy.maximumNativeChainIdHex.length} || digits.count == ${policy.maximumNativeChainIdHex.length} && digits <= ${swiftLiteral(policy.maximumNativeChainIdHex)}
    }

    private static func formatsolanaPublicKey(_ value: String) -> Bool {
        guard (32...44).contains(value.utf8.count) else { return false }
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
        var bytes = [Int](repeating: 0, count: 1)
        for character in value.utf8 {
            guard let digit = alphabet.firstIndex(of: character) else { return false }
            var carry = digit
            for index in bytes.indices { carry += bytes[index] * 58; bytes[index] = carry & 255; carry >>= 8 }
            while carry > 0 { bytes.append(carry & 255); carry >>= 8 }
        }
        let zeros = value.utf8.prefix(while: { $0 == 49 }).count
        return zeros + (bytes.count == 1 && bytes[0] == 0 ? 0 : bytes.count) == 32
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    indirect enum JSONValue: Decodable, Sendable {
        case null, boolean(Bool), integer(Int64), unsignedInteger(UInt64), decimal(Decimal), number(Double), string(String)
        case array([JSONValue]), object([String: JSONValue])

        init?(_ value: Any, depth: Int = 0, maximumDepth: Int = WireProtocol.maximumJSONDepth) {
            if value is NSNull { self = .null }
            else if let boolean = WireProtocol.boolean(value) { self = .boolean(boolean) }
            else if let number = value as? NSNumber, WireProtocol.number(value) != nil {
                let kind = String(cString: number.objCType)
                if let decimal = number as? NSDecimalNumber { self = .decimal(decimal.decimalValue) }
                else if kind == "f" || kind == "d" { self = .number(number.doubleValue) }
                else if kind == "Q" { self = .unsignedInteger(number.uint64Value) }
                else { self = .integer(number.int64Value) }
            }
            else if let string = value as? String { self = .string(string) }
            else if let array = value as? [Any] {
                guard depth < maximumDepth else { return nil }
                var result = [JSONValue]()
                for item in array { guard let item = JSONValue(item, depth: depth + 1, maximumDepth: maximumDepth) else { return nil }; result.append(item) }
                self = .array(result)
            } else if let object = value as? NSDictionary {
                guard depth < maximumDepth,
                      let keys = object.allKeys as? [String],
                      Set(keys).count == object.count else { return nil }
                var result = [String: JSONValue]()
                for key in keys {
                    guard let raw = object.object(forKey: key),
                          let item = JSONValue(raw, depth: depth + 1, maximumDepth: maximumDepth) else { return nil }
                    result[key] = item
                }
                self = .object(result)
            } else { return nil }
        }

        var json: Any {
            switch self {
            case .null: return NSNull()
            case .boolean(let value): return value
            case .integer(let value): return NSNumber(value: value)
            case .unsignedInteger(let value): return NSNumber(value: value)
            case .decimal(let value): return NSDecimalNumber(decimal: value)
            case .number(let value): return NSNumber(value: value)
            case .string(let value): return value
            case .array(let value): return value.map(\.json)
            case .object(let value): return value.mapValues(\.json)
            }
        }

        init(from decoder: Decoder) throws {
            let scalar = try decoder.singleValueContainer()
            if scalar.decodeNil() { self = .null }
            else if let value = try? scalar.decode(Bool.self) { self = .boolean(value) }
            else if let value = try? scalar.decode(String.self) { self = .string(value) }
            else if let value = try? scalar.decode(Int64.self) { self = .integer(value) }
            else if let value = try? scalar.decode(UInt64.self) { self = .unsignedInteger(value) }
            else if let value = try? scalar.decode(Double.self), value.isFinite {
                if let decimal = try? scalar.decode(Decimal.self), !decimal.isNaN { self = .decimal(decimal) }
                else { self = .number(value) }
            }
            else if var array = try? decoder.unkeyedContainer() {
                guard decoder.codingPath.count < WireProtocol.maximumJSONDepth else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "JSON nesting limit exceeded"))
                }
                var value = [JSONValue]()
                while !array.isAtEnd {
                    value.append(try array.decode(JSONValue.self))
                }
                self = .array(value)
            } else {
                guard decoder.codingPath.count < WireProtocol.maximumJSONDepth else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "JSON nesting limit exceeded"))
                }
                let object = try decoder.container(keyedBy: Key.self)
                var value = [String: JSONValue]()
                for key in object.allKeys { value[key.stringValue] = try object.decode(JSONValue.self, forKey: key) }
                self = .object(value)
            }
        }

    }
`;

function swift() {
    const objectAdapter = String.raw`    struct JSONObject: Sendable {
        private let values: [String: JSONValue]

        init?(_ json: Any, maximumDepth: Int = WireProtocol.maximumJSONDepth) {
            guard case .object(let values) = JSONValue(json, maximumDepth: maximumDepth) else { return nil }
            self.values = values
        }

        private init(values: [String: JSONValue]) {
            self.values = values
        }

        public func removingValue(forKey key: String) -> JSONObject {
            var remaining = values
            remaining.removeValue(forKey: key)
            return JSONObject(values: remaining)
        }

        public func objectValue(forKey key: String) -> JSONObject? {
            guard let value = values[key], case .object(let child) = value else { return nil }
            return JSONObject(values: child)
        }

        fileprivate func isWithinDepth(_ maximum: Int) -> Bool {
            func valid(_ value: JSONValue, depth: Int) -> Bool {
                switch value {
                case .array(let items):
                    return depth < maximum && items.allSatisfy { valid($0, depth: depth + 1) }
                case .object(let items):
                    return depth < maximum && items.values.allSatisfy { valid($0, depth: depth + 1) }
                default:
                    return true
                }
            }
            return maximum > 0 && values.values.allSatisfy { valid($0, depth: 1) }
        }

        var json: [String: Any] { values.mapValues(\.json) }
        subscript(_ key: String) -> Any? { values[key]?.json }
    }

    struct ValidatedObject: Sendable {
        let contract: Message
        public let object: JSONObject
        var json: [String: Any] { object.json }

        fileprivate init(contract: Message, object: JSONObject) {
            self.contract = contract
            self.object = object
        }
    }

    static func object(_ contract: Message, value: Any) -> ValidatedObject? {
        guard let snapshot = JSONObject(value, maximumDepth: maximumJSONDepth(for: contract)),
              validShape(contract, value: snapshot.json) else { return nil }
        return ValidatedObject(contract: contract, object: snapshot)
    }

    static func object(_ contract: Message, snapshot: JSONObject) -> ValidatedObject? {
        guard snapshot.isWithinDepth(maximumJSONDepth(for: contract)),
              validShape(contract, value: snapshot.json) else { return nil }
        return ValidatedObject(contract: contract, object: snapshot)
    }

    static func decode(_ message: Message, from data: Data) -> Any? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return decode(message, value: value)
    }

    static func object(_ contract: Message, from data: Data) -> ValidatedObject? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return object(contract, value: value)
    }

    static func object(_ contract: Message, from decoder: Decoder) throws -> ValidatedObject {
        let value = try JSONValue(from: decoder).json
        guard let object = object(contract, value: value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid \(contract.rawValue)"))
        }
        return object
    }
`;
    const c = definition.constants;
    const approvalCases = Object.entries(policy.approvalFields).flatMap(([provider, methods]) =>
        Object.entries(methods).map(([method, rule]) => {
            const result = `[${(rule.fields ?? rule).map(swiftLiteral).join(", ")}]`;
            return `        case (${swiftLiteral(provider)}, ${swiftLiteral(method)}): return ${result}`;
        })
    );
    return `// Generated by Scripts/generate_wire_protocol.mjs.\n\nimport Foundation\nimport CoreFoundation\n\nenum WireProtocol {\n    static let workflowVersion = ${c.WORKFLOW_VERSION}\n    static let maximumPayloadBytes = ${c.MAX_PAYLOAD_BYTES}\n    static let maximumJSONDepth = ${c.MAX_JSON_DEPTH}\n    static let maximumPopupResponseBytes = ${c.MAX_POPUP_RESPONSE_BYTES}\n    static let maximumOrigins = ${c.WORKFLOW_POLICY.maximumOrigins}\n    static let maximumRequests = ${c.WORKFLOW_POLICY.maximumRequests}\n    static let maximumRequestsPerHost = ${c.WORKFLOW_POLICY.maximumRequestsPerHost}\n    static let maximumRetainedRequests = ${c.WORKFLOW_POLICY.maximumRetainedRequests}\n    static let requestTTLMilliseconds = ${c.WORKFLOW_POLICY.requestTTLMilliseconds}\n    static let responseExpiryMilliseconds = ${c.WORKFLOW_POLICY.responseExpiryMilliseconds}\n    static let nativeContextKey = ${swiftLiteral(c.NATIVE_CONTEXT_KEY)}\n${rpcPolicyNumbers.map(key => `    static let rpc${key[0].toUpperCase()}${key.slice(1)} = ${c.RPC_POLICY[key]}`).join("\n")}\n    static let transactionAccessListFields: Set<String> = [${policy.approvalFields.ethereum.signTransaction.accessListEntry.map(swiftLiteral).join(", ")}]\n    static let unsupportedTransactionFields: Set<String> = [${policy.approvalFields.ethereum.signTransaction.unsupported.map(swiftLiteral).join(", ")}]\n    static let nativeCurrencyFields: Set<String> = [${policy.approvalFields.ethereum.addEthereumChain.nativeCurrency.map(swiftLiteral).join(", ")}]\n    static func approvalFields(provider: String, method: String) -> Set<String> {\n        switch (provider, method) {\n${approvalCases.join("\n")}\n        default: return []\n        }\n    }\n\n    static let solanaSendOptionKeys: Set<String> = [\n${c.WORKFLOW_POLICY.solanaSendOptionKeys.map(key => `        ${swiftLiteral(key)},`).join("\n")}\n    ]\n    static let rpcKnownReadMethods: Set<String> = [\n${c.RPC_POLICY.knownReadMethods.map(method => `        ${swiftLiteral(method)},`).join("\n")}\n    ]\n\n    enum Message: String, CaseIterable, Sendable {\n${Object.keys(types).map(name => `        case ${lowerCamel(name)} = ${quote(name)}`).join("\n")}\n    }\n\n    static func maximumJSONDepth(for message: Message) -> Int {\n        switch message {\n${Object.entries(depthReservations).map(([name, reserved]) => `        case .${lowerCamel(name)}: return maximumJSONDepth - ${reserved}`).join("\n")}\n        default: return maximumJSONDepth\n        }\n    }\n\n    private static func validShape(_ message: Message, value: Any) -> Bool {\n        switch message {\n${Object.entries(types).map(([name, rule]) => `        case .${lowerCamel(name)}: return ${swiftCall(rule, "value")}`).join("\n")}\n        }\n    }\n\n    static func validate(_ message: Message, value: Any) -> Bool {\n        decode(message, value: value) != nil\n    }\n\n    static func decode(_ message: Message, value: Any) -> Any? {\n        guard let snapshot = JSONValue(value, maximumDepth: maximumJSONDepth(for: message))?.json, validShape(message, value: snapshot) else { return nil }\n        return snapshot\n    }\n\n${objectAdapter}\n${swiftRuntime}\n${nodes.map(swiftNode).join("\n\n")}\n}\n`;
}

const capitalized = value => value[0].toUpperCase() + value.slice(1);
function swiftIdentifier(value) {
    if (typeof value !== "string" || !/^[a-z][A-Za-z0-9_]*$/.test(value) ||
        swiftKeywords.has(value) || value === "rawValue") {
        throw new Error(`Invalid Swift identifier ${value}`);
    }
    return value;
}

function swiftNativeCommands() {
    const declarations = new Map();
    const names = new Set([...reservedNames, "Body", "NativeCommand"]);
    const maximumSubjectLength = 64;
    function projection(rule, name) {
        if (rule.ref) { return projection(types[rule.ref], rule.ref); }
        if (rule.type === "string" && rule.format === "uuid") {
            return {type: "UUID", read: value => `${value}.uuid()`};
        }
        const scalar = {integer: "Int", number: "Double", string: "String", boolean: "Bool"}[rule.type];
        if (scalar) { return {type: scalar, read: value => `${value}.scalar(${scalar}.self)`}; }
        if (rule.type === "array") {
            const item = projection(rule.items, name + "Item");
            return {type: `[${item.type}]`, read: value => `${value}.items().map { try ${item.read("$0")} }`};
        }
        if (!declarations.has(name)) {
            if (names.has(name) || Object.hasOwn(types, name) && types[name] !== rule) {
                throw new Error(`Conflicting Swift command type ${name}`);
            }
            names.add(name);
            const source = declaration(name, rule);
            declarations.set(name, {rule, source});
        } else if (declarations.get(name).rule !== rule) {
            throw new Error(`Conflicting Swift command type ${name}`);
        }
        return {type: name, read: value => rule.enum
            ? `${value}.choice(${name}.self)` : `${name}(fields: JSONObject(nested: ${value}))`};
    }

    function fields(rule, prefix, excluded = []) {
        return Object.entries({...rule.required, ...rule.optional}).filter(([key]) => !excluded.includes(key))
            .map(([key, child]) => {
                swiftIdentifier(key);
                const {type, read} = projection(child, prefix + capitalized(key));
                const optional = Object.hasOwn(rule.optional, key);
                const expression = optional
                    ? `fields.optional(${swiftLiteral(key)}).map { try ${read("$0")} }`
                    : read(`fields.required(${swiftLiteral(key)})`);
                return {key, type: type + (optional ? "?" : ""), expression: "try " + expression};
            });
    }

    function variants(rule, tag) {
        const cases = new Map();
        for (const branch of rule.oneOf) {
            const discriminator = branch.required?.[tag];
            const command = tag === "subject";
            if (branch.type !== "object" || !discriminator) { throw new Error(`Missing Swift command ${tag}`); }
            if (command && (branch.required.id?.ref !== "RequestID" || branch.required.workflowVersion?.ref !== "WorkflowVersion" ||
                typeof discriminator.const !== "string" || discriminator.const.length > maximumSubjectLength ||
                ["allCases", "maximumLength", "replyContract"].includes(discriminator.const))) {
                throw new Error("Invalid native command envelope or subject");
            }
            for (const value of discriminator.enum ?? [discriminator.const]) {
                swiftIdentifier(value);
                if (cases.has(value)) { throw new Error(`Duplicate Swift command ${tag} ${value}`); }
                cases.set(value, fields(branch, capitalized(value), command ? [tag, "id", "workflowVersion"] : [tag]));
            }
        }
        return cases;
    }

    function caseList(cases) {
        return Array.from(cases, ([name, values]) => {
            const parameters = values.map(({key, type}) => `${key}: ${type}`);
            return `            case ${name}` + (parameters.length ? `(${parameters.join(", ")})` : "");
        }).join("\n");
    }

    function assignments(cases, target) {
        return Array.from(cases, ([name, values]) => {
            const pattern = target === "body" ? "." + name : swiftLiteral(name);
            const args = values.map(({key, expression}) => `                    ${key}: ${expression}`);
            const call = args.length ? `(\n${args.join(",\n")}\n                )` : "";
            return `            case ${pattern}:\n                ${target} = .${name}${call}`;
        }).join("\n");
    }

    function declaration(name, rule) {
        if (rule.enum) {
            return `        enum ${name}: String, Sendable {
${rule.enum.map(value => `            case ${swiftIdentifier(value)}`).join("\n")}
        }`;
        }
        const initializer = types[name] === rule ? `
            init(wire: ValidatedObject) throws {
                try self.init(fields: wire.fields(for: .${lowerCamel(name)}))
            }
` : "";
        if (rule.type === "object") {
            const properties = fields(rule, name);
            return `        struct ${name}: Sendable {
${properties.map(({key, type}) => `            let ${key}: ${type}`).join("\n")}
${initializer}
            fileprivate init(fields: JSONObject) throws {
${properties.map(({key, expression}) => `                self.${key} = ${expression}`).join("\n")}
            }
        }`;
        }
        if (rule.oneOf) {
            const cases = variants(rule, "mode");
            return `        enum ${name}: Sendable {
${caseList(cases)}
${initializer}
            fileprivate init(fields: JSONObject) throws {
                switch try fields.required("mode").scalar(String.self) {
${assignments(cases, "self").replace(/^/gm, "    ")}
                default: throw invalidCommandField("mode")
                }
            }
        }`;
        }
        throw new Error(`Unsupported Swift command field ${name}`);
    }

    if (!types.NativeCommand?.oneOf || types.RequestID?.type !== "integer" ||
        types.WorkflowVersion?.constant !== "WORKFLOW_VERSION") { throw new Error("Invalid native command envelope"); }
    const commands = variants(types.NativeCommand, "subject");
    return String.raw`
extension WireProtocol {
    public enum NativeCommandSubject: String, CaseIterable, Sendable {
        public static let maximumLength = ${maximumSubjectLength}

${Array.from(commands.keys(), name => `        case ${name}`).join("\n")}

        public var replyContract: Message {
            switch self {
${Object.entries(nativeReplies).map(([subject, name]) => `            case .${subject}: .${lowerCamel(name)}`).join("\n")}
            }
        }
    }

    struct NativeCommand: Sendable {
        let replyContract: Message
        let id: Int
        let workflowVersion: Int
        let body: Body

        enum Body: Sendable {
${caseList(commands)}
        }

${Array.from(declarations.values(), value => value.source).join("\n\n")}

        init(wire: ValidatedObject) throws {
            let fields = try wire.fields(for: .nativeCommand)
            id = try fields.required("id").scalar(Int.self)
            workflowVersion = try fields.required("workflowVersion").scalar(Int.self)
            let subject = try fields.required("subject").choice(NativeCommandSubject.self)
            replyContract = subject.replyContract
            switch subject {
${assignments(commands, "body")}
            }
        }
    }
}

private func invalidCommandField(_ key: String) -> DecodingError {
    .dataCorrupted(.init(codingPath: [], debugDescription: "Invalid native command field: \(key)"))
}

private extension WireProtocol.ValidatedObject {
    func fields(for expected: WireProtocol.Message) throws -> WireProtocol.JSONObject {
        guard contract == expected else { throw invalidCommandField("contract") }
        return object
    }
}

private extension WireProtocol.JSONObject {
    init(nested value: WireProtocol.JSONValue) throws {
        guard case .object(let values) = value else { throw invalidCommandField("object") }
        self.init(values: values)
    }

    func required(_ key: String) throws -> WireProtocol.JSONValue {
        guard let value = values[key] else { throw invalidCommandField(key) }
        return value
    }

    func optional(_ key: String) -> WireProtocol.JSONValue? { values[key] }
}

private extension WireProtocol.JSONValue {
    func scalar<T>(_ type: T.Type) throws -> T {
        guard let value = json as? T else { throw invalidCommandField(String(describing: type)) }
        return value
    }

    func choice<T: RawRepresentable>(_ type: T.Type) throws -> T where T.RawValue == String {
        guard case .string(let raw) = self, let value = T(rawValue: raw) else {
            throw invalidCommandField(String(describing: type))
        }
        return value
    }

    func uuid() throws -> UUID {
        guard case .string(let raw) = self, let value = UUID(uuidString: raw) else { throw invalidCommandField("UUID") }
        return value
    }

    func items() throws -> [WireProtocol.JSONValue] {
        guard case .array(let items) = self else { throw invalidCommandField("array") }
        return items
    }
}
`;
}

function swiftReply(name) {
    const contract = lowerCamel(name);
    const declarations = new Map();
    const cases = new Map();

    function declare(type, source) {
        if (reservedNames.has(type) || type === name ||
            declarations.has(type) && declarations.get(type) !== source) {
            throw new Error(`Conflicting Swift reply type ${name}.${type}`);
        }
        declarations.set(type, source);
    }

    function field(rule, type) {
        if (rule.ref && types[rule.ref].type === "object") {
            return {type: "JSONObject", write: value => `${value}.json`};
        }
        if (rule.ref) { return field(types[rule.ref], rule.ref); }
        if (rule.oneOf) {
            const objects = objectBranches(rule).every(branch => branch.type === "object" || branch.type === "dictionary");
            return {type: objects ? "JSONObject" : "JSONValue", write: value => `${value}.json`};
        }
        if (rule.type === "string" && rule.format === "uuid") {
            return {type: "UUID", write: value => `${value}.uuidString.lowercased()`};
        }
        const scalar = {integer: "Int", number: "Double", string: "String", boolean: "Bool"}[rule.type];
        if (scalar) { return {type: scalar, write: value => value}; }
        if (rule.enum) {
            declare(type, `        public enum ${type}: String, Sendable { case ${rule.enum.map(swiftIdentifier).join(", ")} }`);
            return {type, write: value => `${value}.rawValue`};
        }
        if (rule.type === "array") {
            const item = field(rule.items, type + "Item");
            return {type: `[${item.type}]`, write: value => item.write("$0") === "$0"
                ? value : `${value}.map { ${item.write("$0")} }`};
        }
        if (rule.type === "object" && !Object.keys(rule.optional).length) {
            const fields = Object.entries(rule.required).map(([key, child]) =>
                ({key: swiftIdentifier(key), ...field(child, capitalized(key))}));
            const entries = fields.map(({key, write}) => `${swiftLiteral(key)}: ${write(key)}`);
            declare(type, `        public struct ${type}: Sendable {
${fields.map(({key, type}) => `            public let ${key}: ${type}`).join("\n")}

            public init(${fields.map(({key, type}) => `${key}: ${type}`).join(", ")}) {
${fields.map(({key}) => `                self.${key} = ${key}`).join("\n")}
            }

            fileprivate var _json: [String: Any] {
                ${entries.length ? `[${entries.join(", ")}]` : "[:]"}
            }
        }`);
            return {type, write: value => `${value}._json`};
        }
        throw new Error(`Unsupported Swift reply field ${name}.${type}`);
    }

    const branches = objectBranches(types[name]);
    for (const branch of branches) {
        const fields = [];
        const entries = ['"id": id'];
        const flags = [];
        let tag;
        for (const [key, rule] of Object.entries(branch.required)) {
            if (key === "id") { continue; }
            swiftIdentifier(key);
            if (rule.const === true) {
                tag = key;
                entries.push(`"${key}": true`);
            } else {
                const projected = field(rule, capitalized(key));
                fields.push({key, type: projected.type});
                entries.push(`"${key}": ${projected.write(key)}`);
            }
        }
        for (const [key, rule] of Object.entries(branch.optional)) {
            if (rule.const !== true) { throw new Error(`Unsupported optional Swift reply field ${name}.${key}`); }
            fields.push({key: swiftIdentifier(key), type: "Bool"});
            flags.push(`                if ${key} { _json["${key}"] = true }`);
        }
        const variant = tag ?? (branch === types.NativeDelivery ? "delivery" : fields.length === 1 ? fields[0].key : "value");
        if (cases.has(variant)) { throw new Error(`Conflicting Swift reply case ${name}.${variant}`); }
        const args = fields.map(({key, type}) => fields.length === 1 ? type : `${key}: ${type}`);
        const parameters = args.length ? `(${args.join(", ")})` : "";
        const pattern = fields.length ? `let .${variant}(${fields.map(value => value.key).join(", ")})` : `.${variant}`;
        cases.set(variant, {
            declaration: `        case ${variant}${parameters}`,
            body: [`            case ${pattern}:`, `                _json = [${entries.join(", ")}]`, ...flags].join("\n"),
        });
    }
    return `    public enum ${name}: Sendable {
${[...cases.values()].map(value => value.declaration).join("\n")}

${[...declarations.values()].map(source => source + "\n\n").join("")}        public func encode(id: Int) throws -> ValidatedObject {
            ${branches.some(branch => Object.keys(branch.optional).length) ? "var" : "let"} _json: [String: Any]
            switch self {
${[...cases.values()].map(value => value.body).join("\n")}
            }
            guard let object = WireProtocol.object(.${contract}, value: _json) else {
                throw EncodingError.invalidValue(id, .init(codingPath: [], debugDescription: "Invalid ${name}"))
            }
            return object
        }
    }`;
}

function swiftNativeReplies() {
    const contracts = new Set([...Object.values(nativeReplies), "NativeEnqueueAcknowledgement", "NativeDelivery"]);
    contracts.delete("RPCResponse");
    contracts.delete("PopupQueueReply");
    contracts.delete("PopupCommandResult");
    const replies = [...contracts].map(swiftReply).join("\n\n");
    return `
extension WireProtocol {
    public enum Replies {
${replies.replace(/^(?=.)/gm, "    ")}
    }
}
`;
}

function publicSwiftModule(source) {
    return source
        .replace(/^enum WireProtocol /m, "public enum WireProtocol ")
        .replace(/^    (static (?:let|func)|enum Message|enum AdmissionRefusalReason|struct JSONObject|struct ValidatedObject|indirect enum JSONValue)\b/gm, "    public $1")
        .replace(/^        (let contract:|var json:|subscript\(|init\?\(_ (?:json|value):|init\(from decoder:)/gm, "        public $1");
}

const outputs = [
    ["Safari Shared/Resources/protocol.generated.js", javascript()],
    ["Packages/WalletRuntime/Sources/WalletDomain/WireProtocol.generated.swift", publicSwiftModule(swift()) + swiftNativeCommands() + swiftNativeReplies()],
];
let stale = false;
for (const [relativePath, contents] of outputs) {
    const path = resolve(root, relativePath);
    let existing;
    try { existing = readFileSync(path, "utf8"); } catch (error) { if (error.code !== "ENOENT") { throw error; } }
    if (existing === contents) { continue; }
    if (mode === "--check") { console.error(`Stale generated protocol: ${relativePath}`); stale = true; }
    else { mkdirSync(dirname(path), {recursive: true}); writeFileSync(path, contents); console.log(`Generated ${relativePath}`); }
}
if (stale) {
    console.error("Regenerate with: node Scripts/generate_wire_protocol.mjs --write");
    process.exitCode = 1;
}

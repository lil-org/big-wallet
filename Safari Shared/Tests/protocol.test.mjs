import assert from "node:assert/strict";
import {execFile} from "node:child_process";
import {mkdtemp, mkdir, readFile, rm, stat, writeFile} from "node:fs/promises";
import {createRequire} from "node:module";
import {tmpdir} from "node:os";
import {dirname, join} from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {promisify} from "node:util";
import vm from "node:vm";
import {readWireProtocolFixtures} from "../../Scripts/wire_protocol_fixtures.mjs";

const require = createRequire(import.meta.url);
const protocol = require("../Resources/protocol.generated.js");
const execute = promisify(execFile);
const root = fileURLToPath(new URL("../../", import.meta.url));
const generator = join(root, "Scripts/generate_wire_protocol.mjs");
const definitionPath = "Safari Shared/Protocol/wire-protocol.json";
const artifacts = ["Safari Shared/Resources/protocol.generated.js", "Packages/WalletRuntime/Sources/WalletDomain/WireProtocol.generated.swift"];
const fixtures = await readWireProtocolFixtures();
const source = await readFile(join(root, artifacts[0]), "utf8");
const normalize = value => JSON.parse(JSON.stringify(value));

for (const fixture of fixtures) {
    test(`shared protocol ${fixture.name}`, () => {
        assert.equal(protocol.isValid(fixture.type, fixture.value), fixture.valid);
        const decoded = protocol.decode(fixture.type, fixture.value);
        if (fixture.valid) {
            assert.deepEqual(normalize(decoded), fixture.value);
            assert.deepEqual(normalize(protocol.build(fixture.type, fixture.value)), fixture.value);
        } else {
            assert.equal(decoded, null);
            assert.throws(() => protocol.build(fixture.type, fixture.value), TypeError);
        }
    });
}

test("protocol snapshots reject getters, cycles and inherited required fields", () => {
    let calls = 0;
    const request = {subject: "openApp", id: 1, workflowVersion: 5};
    Object.defineProperty(request, "id", {get() { calls += 1; return 1; }});
    assert.equal(protocol.decode("NativeCommand", request), null);
    assert.equal(calls, 0);
    assert.equal(protocol.decode("NativeCommand", Object.create({subject: "openApp", id: 1, workflowVersion: 5})), null);
    const response = {kind: "result", id: 1, name: null, provider: "ethereum", state: null, approvalCommitted: false, result: {}};
    response.result.self = response.result;
    assert.equal(protocol.decode("PageResponse", response), null);
    const throwing = new Proxy({}, {ownKeys() { throw new Error("untrusted trap"); }});
    assert.equal(protocol.decode("NativeCommand", throwing), null);
});

test("protocol snapshots bound container nesting consistently", () => {
    const limit = protocol.maximumJSONDepth("RPCResponse");
    assert.equal(protocol.constants.MAX_JSON_DEPTH, 64);
    assert.equal(limit, 63);
    for (const wrap of [value => ({value}), value => [value]]) {
        for (const depth of [limit - 1, limit, limit + 1, 301]) {
            let result = 1;
            for (let level = 1; level < depth; level += 1) { result = wrap(result); }
            const response = {id: 1, result};
            assert.equal(protocol.isValid("RPCResponse", response), depth <= limit);
            if (depth <= limit) {
                assert.deepEqual(normalize(protocol.decode("RPCResponse", response)), response);
            } else {
                assert.equal(protocol.decode("RPCResponse", response), null);
                assert.throws(() => protocol.build("RPCResponse", response), TypeError);
            }
        }
    }
});

test("protocol snapshots retain captured builtins and isolate nested source mutations", () => {
    const context = vm.createContext({});
    new vm.Script(source).runInContext(context);
    context.input = {kind: "result", id: 1, name: null, provider: "ethereum", state: null,
        approvalCommitted: false, result: {items: [1, {value: "original"}]}};
    const decoded = vm.runInContext(`
        const fail = () => { throw new Error("mutated builtin"); };
        Object.keys = Object.getOwnPropertyDescriptor = Object.create = Object.freeze = fail;
        Object.defineProperty = Reflect.ownKeys = Reflect.apply = fail;
        String.prototype.normalize = fail;
        Array.isArray = Number.isSafeInteger = Number.isFinite = String = fail;
        Array.prototype.map = Array.prototype[Symbol.iterator] = fail;
        RegExp.prototype.exec = RegExp.prototype.test = fail;
        BigWalletProtocol.decode("PageResponse", input);
    `, context);
    assert.deepEqual(normalize(decoded), context.input);
    assert.equal(Object.isFrozen(decoded), true);
    assert.equal(Object.isFrozen(decoded.result.items[1]), true);
    context.input.result.items[1].value = "changed";
    assert.equal(decoded.result.items[1].value, "original");
});

test("canonical identifiers reject trailing newlines and non-JSON numbers", () => {
    for (const [type, value] of [
        ["PrivateToken", "a".repeat(32)],
        ["RequestToken", "123e4567-e89b-12d3-a456-426614174000"],
        ["AuthorityContext", "a".repeat(64)],
        ["EthereumChainID", "0x1"],
    ]) {
        assert.equal(protocol.isValid(type, value), true);
        for (const suffix of ["\n", "\r\n", "\u2028"]) {
            assert.equal(protocol.isValid(type, value + suffix), false);
        }
    }
    for (const id of [true, 1.5, NaN, Infinity, -Infinity, 2 ** 53]) {
        assert.equal(protocol.isValid("RequestID", id), false);
    }
});

test("response polls exclude bare readiness without narrowing other native statuses", () => {
    const ready = {id: 91, ready: true};
    assert.equal(protocol.isValid("NativeStatus", ready), true);
    assert.equal(protocol.isValid("NativeOpenReply", ready), true);
    assert.equal(protocol.isValid("NativeResponsePollReply", ready), false);
    assert.equal(protocol.maximumJSONDepth("NativeResponsePollReply"), 64);
});

test("each native subject decodes its declared reply and checks the request ID", async () => {
    const {nativeReplies} = JSON.parse(await readFile(join(root, definitionPath), "utf8"));
    for (const [subject, contract] of Object.entries(nativeReplies)) {
        const replies = fixtures.filter(fixture => fixture.valid && fixture.type === contract);
        assert.ok(replies.length, subject);
        for (const {value} of replies) {
            const id = value.id ?? value.approval?.id ?? 1;
            assert.deepEqual(normalize(protocol.decodeNativeReply(subject, value, id)), value, subject);
            if (value.id !== undefined || value.approval) {
                assert.equal(protocol.decodeNativeReply(subject, value, id === 1 ? 2 : 1), null, subject);
            }
        }
    }
    const queue = {pendingCount: 0, currentReviewPending: false, completedResponses: []};
    const command = {status: "ok", approval: {id: 17, state: "working", actions: []}};
    assert.equal(protocol.decodeNativeReply("getPendingRequests", command, 17), null);
    assert.equal(protocol.decodeNativeReply("approveRequest", queue, 17), null);
    const ready = {id: 17, ready: true};
    for (const subject of ["pollResponse", "applyCompletedResponses", "constructor", "__proto__"]) {
        assert.equal(protocol.decodeNativeReply(subject, ready, 17), null);
    }
});

test("the queue, completion commands and results share the retained request limit", () => {
    const limit = protocol.constants.WORKFLOW_POLICY.maximumRetainedRequests;
    for (const count of [0, 1, limit, limit + 1]) {
        const items = Array.from({length: count}, (_, id) => ({
            id, configurationKey: "https://wallet.example", requestToken: `123e4567-e89b-12d3-a456-${String(id).padStart(12, "0")}`,
        }));
        const queue = {currentReviewPending: false, pendingCount: 0, completedResponses: items};
        const batch = {subject: "applyCompletedResponses", workflowVersion: protocol.constants.WORKFLOW_VERSION, id: 42, items};
        const results = items.map(({requestToken}) => ({requestToken, status: "applied"}));
        const permitted = count > 0 && count <= limit;
        assert.equal(protocol.isValid("PopupQueueReply", queue), count <= limit);
        assert.equal(protocol.isValid("NativeCommand", batch), permitted);
        assert.equal(protocol.isValid("RuntimeApplyCompletedResponses", {
            ...batch, __bwContext: {source: "popup", privateBrowsing: false},
        }), permitted);
        assert.equal(protocol.isValid("CompletionBatchReply", {id: batch.id, results}), permitted);
    }
});

test("worker response hints are site-scoped and distinct from configuration changes", () => {
    const hint = {subject: "responsesReady", workflowVersion: protocol.constants.WORKFLOW_VERSION,
        configurationKey: "https://wallet.example"};
    assert.equal(protocol.isValid("WorkerToContent", hint), true);
    assert.equal(protocol.isValid("ConfigurationInvalidated", hint), false);
    for (const extra of [{id: 1}, {responsesReady: true}, {requestToken: "123e4567-e89b-12d3-a456-000000000001"}]) {
        assert.equal(protocol.isValid("WorkerToContent", {...hint, ...extra}), false);
    }
});

test("a notification take requires a canonical recovery cycle token", () => {
    const command = {subject: "takeConfigurationNotifications", id: 1,
        workflowVersion: protocol.constants.WORKFLOW_VERSION, includeRetries: true};
    const token = "0123456789abcdef".repeat(2);
    assert.equal(protocol.isValid("NativeCommand", {...command, cycleToken: token}), true);
    assert.equal(protocol.isValid("NativeCommand", command), false);
    for (const cycleToken of [token.slice(1), token + "0", token.toUpperCase(), null, 1]) {
        assert.equal(protocol.isValid("NativeCommand", {...command, cycleToken}), false);
    }
});

test("configuration notifications and their acknowledgements share a bounded batch size", () => {
    const limit = protocol.constants.WORKFLOW_POLICY.maximumRetainedRequests;
    const command = {subject: "acknowledgeConfigurationNotifications", id: 1, workflowVersion: protocol.constants.WORKFLOW_VERSION};
    const token = "123e4567-e89b-12d3-a456-000000000001";
    assert.equal(protocol.isValid("NativeCommand", {...command, tokens: [token], includeRetries: true}), false);
    for (const count of [0, 1, limit, limit + 1]) {
        const notifications = Array.from({length: count}, (_, index) => ({
            configurationKey: `https://site-${index}.example`,
            token: `123e4567-e89b-12d3-a456-${String(index).padStart(12, "0")}`,
        }));
        const tokens = notifications.map(item => item.token);
        assert.equal(protocol.isValid("NativeConfigurationNotificationsReply", {id: 1, notifications}), count <= limit);
        assert.equal(protocol.isValid("NativeCommand", {...command, tokens}), count > 0 && count <= limit);
    }
});

test("broadcast classification uses the exact provider and method", () => {
    const {approvalFields} = protocol.constants.WORKFLOW_POLICY;
    const methods = new Set([...Object.keys(approvalFields.ethereum), ...Object.keys(approvalFields.solana),
        "switchAccount", "SignTransaction", "signTransaction ", "constructor"]);
    for (const provider of ["ethereum", "solana", "multiple", "unknown", "__proto__"]) {
        for (const method of methods) {
            const expected = (provider === "ethereum" && method === "signTransaction") ||
                (provider === "solana" && method === "signAndSendTransaction");
            assert.equal(protocol.isBroadcastRequest(provider, method), expected, `${provider}.${method}`);
        }
    }
});

test("generated RPC read policy preserves exact names and matches the definition", async () => {
    const definition = JSON.parse(await readFile(join(root, definitionPath), "utf8"));
    const methods = protocol.constants.RPC_POLICY.knownReadMethods;
    assert.deepEqual(normalize(methods), definition.constants.RPC_POLICY.knownReadMethods);
    assert.equal(Object.isFrozen(methods), true);
    for (const method of ["eth_call", "eth_getBalance", "eth_estimateUserOperationGas", "debug_traceTransaction"]) {
        assert.equal(methods.includes(method), true);
        assert.equal(methods.includes(method.toUpperCase()), false);
        assert.equal(methods.includes(` ${method} `), false);
    }
    for (const method of ["eth_sendPrivateTransaction", "eth_sendBundle", "vendor_futureMethod", "eth_getVendorMutation"]) {
        assert.equal(methods.includes(method), false);
    }
    assert.throws(() => methods.push("eth_sendPrivateTransaction"), TypeError);
});

test("a new native command generates its Swift command, typed reply and JavaScript decoder", async () => {
    const directory = await mkdtemp(join(tmpdir(), "big-wallet-commands-"));
    try {
        const definition = JSON.parse(await readFile(join(root, definitionPath), "utf8"));
        definition.types.NativeCommand.oneOf.push({
            type: "object",
            required: {
                id: {ref: "RequestID"}, workflowVersion: {ref: "WorkflowVersion"},
                subject: {const: "exampleCommand"}, enabled: {type: "boolean"},
            },
            optional: {count: {ref: "NonnegativeInteger"}},
        });
        definition.types.ExampleReply = {
            type: "object", required: {id: {ref: "RequestID"}, enabled: {type: "boolean"}}, optional: {},
        };
        definition.nativeReplies.exampleCommand = "ExampleReply";
        const path = join(directory, "definition.json");
        await writeFile(path, JSON.stringify(definition));
        await execute(process.execPath, [generator, "--write", "--root", directory, "--definition", path]);
        const swift = await readFile(join(directory, artifacts[1]), "utf8");
        assert.match(swift, /public enum NativeCommandSubject\b[^}]*\bcase exampleCommand\b/);
        assert.match(swift, /case exampleCommand\(enabled: Bool, count: Int\?\)/);
        assert.match(swift, /public enum ExampleReply\b[^}]*case enabled\(Bool\)/);
        assert.match(swift, /case \.exampleCommand: \.exampleReply/);
        const generated = require(join(directory, artifacts[0]));
        const reply = {id: 1, enabled: true};
        assert.deepEqual(normalize(generated.decodeNativeReply("exampleCommand", reply, 1)), reply);
        assert.equal(generated.decodeNativeReply("exampleCommand", {...reply, enabled: 1}, 1), null);
    } finally {
        await rm(directory, {recursive: true, force: true});
    }
});

test("Swift replies preserve unions, empty objects and fields named json alongside Core Foundation names", async () => {
    const directory = await mkdtemp(join(tmpdir(), "big-wallet-replies-"));
    try {
        const definition = JSON.parse(await readFile(join(root, definitionPath), "utf8"));
        definition.types.ExampleReply = {
            type: "object",
            required: {
                id: {ref: "RequestID"}, result: {ref: "NativeResult"}, object: {ref: "NativeOpenReply"},
                json: {type: "string"},
                nested: {
                    type: "object",
                    required: {json: {type: "boolean"}, empty: {type: "object", required: {}, optional: {}}},
                    optional: {},
                },
            },
            optional: {encode: {const: true}},
        };
        definition.nativeReplies.openApp = "ExampleReply";
        definition.types.CFGetTypeID = {ref: "NativeOpenReply"};
        definition.nativeReplies.showApproval = "CFGetTypeID";
        definition.types.CFBooleanGetTypeID = {ref: "NativeAcknowledgementReply"};
        definition.nativeReplies.acknowledgeResponse = "CFBooleanGetTypeID";
        const path = join(directory, "definition.json");
        await writeFile(path, JSON.stringify(definition));
        await execute(process.execPath, [generator, "--write", "--root", directory, "--definition", path]);
        const swift = await readFile(join(directory, artifacts[1]), "utf8");
        assert.match(swift, /case value\(result: JSONValue, object: JSONObject, json: String, nested: Nested, encode: Bool\)/);
        assert.match(swift, /public struct Nested\b[^}]*public let json: Bool/);
        assert.match(swift, /fileprivate var _json: \[String: Any\] \{\s*\[:\]\s*\}/);

        const generated = require(join(directory, artifacts[0]));
        const decode = reply => normalize(generated.decodeNativeReply("openApp", reply, 1));
        const fields = {id: 1, object: {id: 2, ready: true}, json: "text", nested: {json: false, empty: {}}, encode: true};
        const results = [null, "hex", ["account"], {publicKey: "key"}];
        const replies = {
            openApp: results.map(result => ({...fields, result})),
            showApproval: [{id: 1, opened: false}],
            acknowledgeResponse: [{id: 1, acknowledged: true}],
        };
        function assertReplies(encoded) {
            for (const [subject, expected] of Object.entries(replies)) {
                const decoded = encoded[subject].map(reply => generated.decodeNativeReply(subject, reply, 1));
                assert.deepEqual(normalize(decoded), expected, subject);
            }
        }
        assertReplies(replies);
        assert.equal(decode({...fields, result: false}), null);
        assert.equal(decode({...fields, result: null, object: "text"}), null);
        assert.equal(decode({...fields, result: null, nested: {json: false, empty: []}}), null);

        if (!process.env.BW_TEST_VM_RUN_ID) { return; }
        await execute("/bin/sh", ["-c", '. "$1"; test_vm_require_guest_session', "wire-reply-test",
            join(root, "Scripts/vm/guest_session.sh")], {cwd: root, timeout: 30000});
        const main = join(directory, "main.swift");
        const executable = join(directory, "wire-reply-test");
        await writeFile(main, `
            import Foundation

            func reply(_ result: WireProtocol.JSONValue) -> WireProtocol.Replies.ExampleReply {
                let object = WireProtocol.JSONObject(["id": 2, "ready": true] as [String: Any])!
                return .value(result: result, object: object, json: "text", nested: .init(json: false, empty: .init()), encode: true)
            }

            let input = Data(CommandLine.arguments[1].utf8)
            let results = try JSONDecoder().decode([WireProtocol.JSONValue].self, from: input)
            let replies = [
                "openApp": try results.map { try reply($0).encode(id: 1).json },
                "showApproval": [try WireProtocol.Replies.CFGetTypeID.opened(false).encode(id: 1).json],
                "acknowledgeResponse": [try WireProtocol.Replies.CFBooleanGetTypeID.acknowledged.encode(id: 1).json],
            ]
            precondition((try? reply(.boolean(false)).encode(id: 1)) == nil)
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: replies))
        `);
        await execute("xcrun", ["swiftc", "-swift-version", "6", join(directory, artifacts[1]), main, "-o", executable],
            {timeout: 120000});
        const {stdout} = await execute(executable, [JSON.stringify(results)], {timeout: 10000});
        assertReplies(JSON.parse(stdout));
    } finally {
        await rm(directory, {recursive: true, force: true});
    }
});

test("generator is deterministic, detects stale output without writes, and validates definitions first", async () => {
    const directory = await mkdtemp(join(tmpdir(), "big-wallet-protocol-"));
    try {
        const definition = await readFile(join(root, definitionPath), "utf8");
        await mkdir(dirname(join(directory, definitionPath)), {recursive: true});
        await writeFile(join(directory, definitionPath), definition);
        await execute(process.execPath, [generator, "--write", "--root", directory]);
        const originals = await Promise.all(artifacts.map(path => readFile(join(directory, path), "utf8")));
        for (const [index, path] of artifacts.entries()) {
            assert.equal(originals[index], await readFile(join(root, path), "utf8"));
            assert.equal(originals[index].includes(root), false);
        }
        const times = await Promise.all(artifacts.map(path => stat(join(directory, path)).then(value => value.mtimeMs)));
        await execute(process.execPath, [generator, "--write", "--root", directory]);
        assert.deepEqual(await Promise.all(artifacts.map(path => stat(join(directory, path)).then(value => value.mtimeMs))), times);
        await writeFile(join(directory, artifacts[0]), originals[0] + "\n");
        await assert.rejects(execute(process.execPath, [generator, "--check", "--root", directory]),
            error => error.code === 1 && /protocol\.generated\.js/.test(error.stderr) && /--write/.test(error.stderr));
        assert.equal(await readFile(join(directory, artifacts[0]), "utf8"), originals[0] + "\n");
        await execute(process.execPath, [generator, "--write", "--root", directory]);
        await execute(process.execPath, [generator, "--check", "--root", directory]);
        for (const mutate of [
            value => { value.extra = true; },
            value => { value.types.Broken = {type: "unsupported"}; },
            value => { value.types.Broken = {ref: "DoesNotExist"}; },
            value => { value.types.Broken = {ref: "Broken"}; },
            value => { value.types.Message = {type: "object", required: {}, optional: {}}; },
            value => { value.types.String = {type: "string"}; },
            value => { value.types.URL = {type: "string"}; value.types.Url = {type: "string"}; },
            value => {
                value.types.Type = {enum: ["fast", "slow"]};
                value.types.NativeCommand.oneOf[0].optional.speed = {ref: "Type"};
            },
            value => { value.types.NativeCommand.oneOf.push(value.types.NativeCommand.oneOf[0]); },
            value => { delete value.nativeReplies.pollResponse; },
            value => { value.nativeReplies.unknown = "NativeStatus"; },
            value => { value.nativeReplies.pollResponse = "MissingReply"; },
            value => { value.nativeReplies.pollResponse = "RequestID"; },
            ...["NativeCommandSubject", "ValidatedObject", "Replies", "Array", "NSDictionary"].map(name => value => {
                value.types[name] = value.types.NativeOpenReply;
                value.nativeReplies.openApp = name;
            }),
            value => { value.types.NativeDelivery.matchingResponseID = "state"; },
            value => { value.types.CompletionBatchReply.required.results.items.required.status.enum.push("throw"); },
            value => { delete value.types.NativeCommand.oneOf[0].required.subject; },
            value => { delete value.types.NativeCommand.oneOf[0].required.id; },
            value => { delete value.types.NativeCommand.oneOf[0].required.workflowVersion; },
            value => { value.types.NativeCommand.oneOf[0].required.subject.const = "switch"; },
            value => { value.types.NativeCommand.oneOf[0].required.subject.const = "allCases"; },
            value => { value.types.NativeCommand.oneOf[0].required.subject.const = "maximumLength"; },
            value => { value.types.NativeCommand.oneOf[0].required.subject.const = "a".repeat(65); },
            value => { value.types.NativeCommand.oneOf[0].optional.class = {type: "boolean"}; },
            value => { value.types.NativeCommand.oneOf[0].required.extra = {type: "json"}; },
            value => { value.types.TransactionSpeedPayload.required.interaction.enum.push("return"); },
            value => { value.types.TransactionEditsPayload.oneOf[0].required.mode.enum.push("custom"); },
            value => { value.constants.WORKFLOW_VERSION = "invalid"; },
            value => { value.constants.WORKFLOW_POLICY.maximumRequests = -1; },
            value => { value.constants.WORKFLOW_POLICY.maximumOrigins = 0; },
            value => { delete value.constants.WORKFLOW_POLICY.broadcastMethods.ethereum; },
            value => { value.constants.WORKFLOW_POLICY.broadcastMethods.ethereum = ["signAndSendTransaction"]; },
            value => { value.constants.WORKFLOW_POLICY.broadcastMethods.solana = ["signMessage", "signMessage"]; },
            value => { value.constants.WORKFLOW_POLICY.broadcastMethods.solana = ["constructor"]; },
            value => { value.types.AdmissionRefusalReason.cases.return = {requiresState: false}; },
            value => { value.types.AdmissionRefusalReason.cases.public = {requiresState: false}; },
            value => { value.types.AdmissionRefusalReason.cases["invalid-reason"] = {requiresState: false}; },
            value => { value.types.AdmissionRefusalReason.cases = {}; },
            value => { delete value.types.AdmissionRefusalReason.cases.expired.requiresState; },
            value => { value.types.AdmissionRefusalReason.cases.expired.requiresState = "false"; },
            value => { value.types.AdmissionRefusalReason.cases.staleNonceEpoch.provider = "unknown"; },
            value => { value.types.NativeAdmissionRefusal.broadcastRefusal = "page"; },
            value => { value.types.PageAdmissionRefusal.broadcastRefusal = "native"; },
            value => { value.types.NativeEnqueueAcknowledgement.matchingResponseID = true; },
            value => { delete value.constants.WORKFLOW_POLICY.approvalFields.solana.connect; },
            value => { value.constants.WORKFLOW_POLICY.approvalFields.ethereum.signTransaction = "all"; },
            value => { delete value.constants.WORKFLOW_POLICY.approvalFields.ethereum.signTransaction.accessListEntry; },
            value => { value.constants.WORKFLOW_POLICY.approvalFields.ethereum.signTransaction.unsupported.push("gas"); },
            value => { value.constants.WORKFLOW_POLICY.approvalFields.ethereum.addEthereumChain.nativeCurrency = []; },
            value => { value.constants.WORKFLOW_POLICY.approvalFields.ethereum.ecRecover = ["message", "message"]; },
            value => { value.constants.RPC_POLICY.maximumRequestBytes = -1; },
            value => { delete value.constants.RPC_POLICY.maximumLifetimeMilliseconds; },
            value => { delete value.constants.RPC_POLICY.knownReadMethods; },
            value => { value.constants.RPC_POLICY.knownReadMethods = []; },
            value => { value.constants.RPC_POLICY.knownReadMethods = "eth_call"; },
            value => { value.constants.RPC_POLICY.knownReadMethods = [42]; },
            value => { value.constants.RPC_POLICY.knownReadMethods = [""]; },
            value => { value.constants.RPC_POLICY.knownReadMethods = ["eth_call", "eth_call"]; },
            value => { value.constants.RPC_POLICY.knownReadMethods = [" eth_call "]; },
            value => { value.constants.RPC_POLICY.knownReadMethods = ["eth_call\n"]; },
            value => { value.constants.RPC_POLICY.unexpected = 1; },
            value => { value.constants.unexpected = true; },
            value => { value.depthReservations.UnknownMessage = 1; },
            value => { value.depthReservations.RPCResponse = value.constants.MAX_JSON_DEPTH; },
            value => { value.depthReservations.RPCResponse = -1; },
        ]) {
            const invalid = JSON.parse(definition);
            mutate(invalid);
            await writeFile(join(directory, definitionPath), JSON.stringify(invalid));
            await assert.rejects(execute(process.execPath, [generator, "--write", "--root", directory]));
            for (const [index, path] of artifacts.entries()) {
                assert.equal(await readFile(join(directory, path), "utf8"), originals[index]);
            }
        }
    } finally {
        await rm(directory, {recursive: true, force: true});
    }
});

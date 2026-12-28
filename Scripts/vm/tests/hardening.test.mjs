import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {mkdtemp, mkdir, realpath, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import test from "node:test";
import {BOOTSTRAP_TOOL_NAMES, commandForStage, createManifest, validateJob} from "../test_manifest.mjs";
import {auditResults} from "../result_audit.mjs";
import {requiredRunArtifacts} from "../test_discovery.mjs";
import {executeStages, HARDENING_TERMINATION_GRACE_MILLISECONDS, pendingStageResults} from "../guest.mjs";
import {atomicJSON, hashFile} from "../guest_bootstrap.mjs";

const job = ({profile = "all", ...payload} = {}) => ({
    version: 1, runId: "hardening-fixture", vmId: "fixture-vm", kind: "run", profile,
    payload: {stages: [], onlyTesting: [], ...payload},
    bootstrapTools: Object.fromEntries(BOOTSTRAP_TOOL_NAMES.map(name => [name, "a".repeat(64)])),
    source: {sha256: "b".repeat(64), commit: "c".repeat(40)},
});
const replay = {path: "/Volumes/BigWalletBuild/Exchange/inputs/parser-fuzz-replay.json", sha256: "d".repeat(64)};

test("native fuzz phases are sequential and audited under both acceptance profiles", () => {
    for (const profile of ["all", "extended"]) {
        const manifest = createManifest(job({profile, stages: ["fuzz"]}));
        const stages = manifest.filter(stage => stage.parserFuzzAudit);
        assert.deepEqual(stages.map(stage => stage.parserFuzzAudit.phase), ["build", "canaries", "parsers", "decrypt"]);
        for (const [index, stage] of stages.entries()) {
            assert.equal(stage.parserFuzzAudit.profile, profile);
            assert.equal(stage.parserFuzzAudit.sourceSHA256, job().source.sha256);
            assert.equal(stage.proofKey, undefined);
            assert.ok(stage.requirements.includes("macos"));
            if (index) { assert.ok(stage.dependencies.includes(stages[index - 1].id)); }
            const command = commandForStage(stage, {destinations: {}, artifacts: "/artifacts"});
            assert.ok(command.args.includes(`/artifacts/failures/${stage.id}/parser-fuzz-report.json`));
            assert.ok(command.args.includes(`/artifacts/failures/${stage.id}`));
            assert.ok(!command.args.some(argument => argument.includes("derivedDataPath")));
        }
        assert.ok(manifest.some(stage => stage.id === "fuzz.default"));
        assert.ok(!manifest.some(stage => stage.mutationAudit));
    }
});

test("native replay runs only native build and replay with a staged bounded artifact", () => {
    const manifest = createManifest(job({stages: ["fuzz"], parserFuzzReplay: replay}));
    const stages = manifest.filter(stage => stage.group === "fuzz");
    assert.deepEqual(stages.map(stage => stage.id), ["fuzz.native.build", "fuzz.native.replay"]);
    assert.ok(stages[1].args.includes(replay.path));
    assert.equal(stages[1].parserFuzzAudit.replaySHA256, replay.sha256);
    for (const payload of [
        {parserFuzzReplay: replay}, {stages: ["test"], parserFuzzReplay: replay},
        {stages: ["fuzz"], parserFuzzReplay: "/tmp/untrusted.json"},
        {stages: ["fuzz"], parserFuzzReplay: {...replay, sha256: "invalid"}},
        {stages: ["fuzz"], parserFuzzReplay: null},
        {stages: ["fuzz"], parserFuzzReplay: replay, onlyTesting: ["Tests macOS"]},
        {stages: ["fuzz", "mutation"], parserFuzzReplay: replay},
    ]) { assert.throws(() => validateJob(job(payload)), /Native parser replay/); }
});

test("wire replay runs only the staged protocol cases in either profile", () => {
    const wire = {path: "/Volumes/BigWalletBuild/Exchange/inputs/wire-fuzz-replay.json", sha256: "e".repeat(64)};
    for (const profile of ["all", "extended"]) {
        const manifest = createManifest(job({profile, stages: ["fuzz"], wireFuzzReplay: wire}));
        assert.deepEqual(manifest.map(stage => stage.id), ["protocol.check", "fuzz.replay"]);
        const stage = manifest[1];
        assert.equal(stage.env.BW_WIRE_FUZZ_REPLAY_SHA256, wire.sha256);
        assert.deepEqual(commandForStage(stage, {destinations: {}, artifacts: "/artifacts"}), {
            command: "node", args: ["Scripts/fuzz_wire_protocol.mjs", "--replay", wire.path,
                "--failure-dir", "/artifacts/failures/fuzz.replay"],
        });
    }
    for (const overrides of [
        {stages: []}, {stages: ["parser-fuzz"]}, {stages: ["fuzz", "approval"]},
        {onlyTesting: ["Tests macOS"]}, {parserFuzzReplay: replay}, {wireFuzzReplay: replay},
        {wireFuzzReplay: null}, {wireFuzzReplay: {...wire, sha256: "bad"}},
    ]) {
        assert.throws(() => validateJob(job({stages: ["fuzz"], wireFuzzReplay: wire, ...overrides})), /Wire protocol replay/);
    }
});

test("native parser selection omits the unchanged wire campaigns without changing its workload", () => {
    for (const profile of ["all", "extended"]) {
        const selected = createManifest(job({profile, stages: ["parser-fuzz"]}));
        const combined = createManifest(job({profile, stages: ["fuzz"]}));
        assert.deepEqual(selected.filter(stage => stage.parserFuzzAudit), combined.filter(stage => stage.parserFuzzAudit));
        assert.ok(selected.filter(stage => stage.group === "fuzz").every(stage => stage.parserFuzzAudit));
    }
    assert.throws(() => createManifest(job({stages: ["parser-fuzz"], onlyTesting: ["Tests macOS"]})), /declared case inventory/);
    assert.deepEqual(createManifest(job({stages: ["parser-fuzz"], parserFuzzReplay: replay})).filter(stage => stage.parserFuzzAudit).map(stage => stage.id),
        ["fuzz.native.build", "fuzz.native.replay"]);
});

test("mutation profiles retain declared witnesses and only request selected signing prerequisites", () => {
    for (const profile of ["all", "extended"]) for (const signing of ["local", "apple"]) {
        const manifest = createManifest(job({profile, stages: ["mutation"], signing}));
        const stages = manifest.filter(stage => stage.mutationAudit);
        assert.equal(stages.length, 1);
        const stage = stages[0];
        assert.deepEqual(stage.mutationAudit, {tier: profile === "all" ? "core" : "extended", signing, sourceSHA256: job().source.sha256});
        assert.equal(stage.requirements.includes("ios"), profile === "extended");
        assert.equal(stage.requirements.includes("signing"), signing === "apple");
        assert.equal(stage.requirements.includes("proofKey"), signing === "apple");
        assert.equal(stage.proofKey === true, signing === "apple");
        const command = commandForStage(stage, {destinations: {macos: "platform=macOS,arch=arm64", ios: "platform=iOS Simulator,id=fixture"},
            artifacts: "/artifacts", scratch: "/workspace-scratch/mutation"});
        assert.ok(command.args.includes("platform=macOS,arch=arm64"));
        assert.ok(command.args.includes("/workspace-scratch/mutation"));
        assert.ok(!command.args.some(argument => argument.includes("derivedDataPath")));
        assert.ok(!manifest.some(candidate => candidate.parserFuzzAudit));
    }
    assert.throws(() => createManifest(job({stages: ["mutation"], onlyTesting: ["WalletAuthenticationTests"]})), /declared witness inventory/);
    assert.ok(!createManifest(job({onlyTesting: ["Tests iOS"]})).some(stage => stage.mutationAudit));
});

test("pending and aggregate results require both new evidence audits", () => {
    const manifest = createManifest(job({stages: ["fuzz", "mutation"]})).filter(stage => stage.parserFuzzAudit || stage.mutationAudit);
    const pending = pendingStageResults(manifest);
    for (let index = 0; index < manifest.length; index++) {
        assert.deepEqual(pending[index].parserFuzzAudit, manifest[index].parserFuzzAudit);
        assert.deepEqual(pending[index].mutationAudit, manifest[index].mutationAudit);
        const passed = {...pending[index], status: "passed", audit: {ok: true}};
        assert.equal(auditResults([passed]).status, "passed");
        assert.equal(auditResults([{...passed, audit: undefined}]).status, "failed");
        assert.equal(auditResults([{...passed, audit: {ok: false}}]).status, "failed");
    }
});

test("a zero process exit cannot pass hardening stages without evidence", async () => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-audit-")));
    try {
        const artifacts = join(root, "artifacts");
        await mkdir(artifacts);
        const manifest = createManifest(job({stages: ["fuzz", "mutation"]})).filter(stage => stage.parserFuzzAudit || stage.mutationAudit)
            .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
        const results = await executeStages(manifest, {workspace: root, artifacts, preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
            execute: async (_command, _args, options) => {
                assert.equal(options.env.BW_TEST_VM_SOURCE_SHA256, job().source.sha256);
                assert.equal(options.terminationGraceMilliseconds, HARDENING_TERMINATION_GRACE_MILLISECONDS);
                assert.ok(options.terminationGraceMilliseconds > 5_000);
                return {code: 0, signal: null, output: "", timedOut: false, cancelled: false};
            }, runId: job().runId, exchange: "/Volumes/BigWalletBuild/Exchange", writeJSON: atomicJSON, hashFile});
        assert.ok(results.every(result => result.status === "failed"));
        assert.ok(results.every(result => result.incompleteArtifacts === true));
    } finally { await rm(root, {recursive: true, force: true}); }
});

test("hardening audits distinguish truncated and unfinished reports from completed failures", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-reports-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const manifest = createManifest(job({stages: ["parser-fuzz", "mutation"]}))
        .filter(stage => stage.parserFuzzAudit?.phase === "parsers" || stage.mutationAudit)
        .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
    for (const [code, body, incomplete] of [
        [0, "{", true], [1, "{", true],
        [1, JSON.stringify({version: 1, status: "running"}), true],
        [1, JSON.stringify({version: 1, status: "passed"}), true],
        [1, JSON.stringify({version: 1, status: "failed", finishedAt: new Date().toISOString()}), false],
        [0, "{}", false],
    ]) {
        const results = await executeStages(manifest, {workspace: root, artifacts: root, runId: job().runId,
            preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
            execute: async (_, args) => {
                const directory = args[args.indexOf("--failure-dir") + 1];
                await mkdir(directory, {recursive: true});
                await writeFile(join(directory, args.includes("--report") ? "parser-fuzz-report.json" : "mutation-report.json"), body);
                return {code, signal: null, timedOut: false, cancelled: false};
            }});
        assert.equal(results.length, 2);
        for (const result of results) {
            assert.equal(result.status, "failed");
            assert.deepEqual(result.reason, result.audit.issues);
            assert.equal(result.incompleteArtifacts, incomplete ? true : undefined);
            if (body === "{") { assert.match(result.artifactError, /-report\.json/); }
            else if (incomplete) { assert.match(result.reason[0], /without a finished report/); }
        }
    }
});

test("nonzero exits retain explicit evidence failures without requiring unproduced reports", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-failed-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const manifest = createManifest(job({stages: ["parser-fuzz", "mutation"]}))
        .filter(stage => stage.parserFuzzAudit?.phase === "parsers" || stage.mutationAudit)
        .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
    for (const incomplete of [true, false]) {
        const audit = async () => ({ok: false, issues: [incomplete ? "Missing referenced file" : "Command failed"],
            ...(incomplete ? {incompleteArtifacts: true} : {})});
        const results = await executeStages(manifest, {workspace: root, artifacts: root, preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
            execute: async () => ({code: 1, signal: null, timedOut: false, cancelled: false}),
            auditParserFuzz: audit, auditMutation: audit});
        assert.equal(results.length, 2);
        for (const result of results) {
            assert.equal(result.status, "failed");
            assert.equal(result.exitCode, 1);
            assert.equal(result.incompleteArtifacts, incomplete ? true : undefined);
            assert.deepEqual(result.reason, result.audit.issues);
        }
    }
});

for (const interruption of ["cancelled", "timedOut"]) {
    test(`a ${interruption} hardening stage checks published reports without changing its outcome`, async t => {
        const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-interrupted-")));
        t.after(() => rm(root, {recursive: true, force: true}));
        const manifest = createManifest(job({stages: ["parser-fuzz", "mutation"]}))
            .filter(stage => stage.parserFuzzAudit?.phase === "parsers" || stage.mutationAudit)
            .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
        for (const state of ["absent", "complete", "malformed", "missing", "short"]) {
            const artifacts = join(root, state);
            const results = await executeStages(manifest, {workspace: root, artifacts, runId: job().runId,
                preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
                execute: async (_, args) => {
                    const directory = args[args.indexOf("--failure-dir") + 1];
                    await mkdir(directory, {recursive: true});
                    if (state !== "absent") {
                        const file = {path: "partial.log", bytes: 3, sha256: createHash("sha256").update("log").digest("hex")};
                        const parser = args.includes("--report");
                        const report = {version: 1, status: "running", ...(parser ? {evidence: [file]} : {commands: [{log: file}]})};
                        const path = join(directory, parser ? "parser-fuzz-report.json" : "mutation-report.json");
                        await writeFile(path, state === "malformed" ? "{" : JSON.stringify(report));
                        if (state !== "missing") { await writeFile(join(directory, file.path), state === "short" ? "lo" : "log"); }
                    }
                    return {code: null, signal: "SIGTERM", [interruption]: true, outputDrainTimedOut: true};
                }});
            assert.equal(results.length, 2);
            for (const [index, result] of results.entries()) {
                assert.equal(result.status, interruption === "cancelled" ? "cancelled" : "failed");
                assert.equal(result.reason, interruption === "cancelled" ? undefined : `Timed out after ${manifest[index].timeoutSeconds}s`);
                assert.equal(result.audit, undefined);
                assert.equal(result.incompleteArtifacts, ["absent", "complete"].includes(state) ? undefined : true);
                if (state === "short" || state === "missing") { assert.match(result.artifactError, /partial\.log/); }
            }
        }
    });
}

test("passing parser and mutation stages bind every evidence file to the archived inventory", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-inventory-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const manifest = createManifest(job({stages: ["parser-fuzz", "mutation"]}))
        .filter(stage => stage.parserFuzzAudit?.phase === "parsers" || stage.mutationAudit)
        .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
    const stages = await executeStages(manifest, {workspace: root, artifacts: root, preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
        execute: async (_, args) => {
            const directory = args[args.indexOf("--failure-dir") + 1];
            await mkdir(join(directory, "originals"), {recursive: true});
            if (args.includes("--report")) {
                await writeFile(join(directory, "parser-fuzz-report.json"), "{}");
                await writeFile(join(directory, "cases.jsonl.gz"), "ledger");
            } else {
                await writeFile(join(directory, "mutation-report.json"), "{}");
                await writeFile(join(directory, "originals/fixture.swift"), "fixture");
            }
            return {code: 0, signal: null, timedOut: false, cancelled: false};
        }, auditParserFuzz: async () => ({ok: true}), auditMutation: async () => ({ok: true}),
        runId: job().runId, exchange: "/Volumes/BigWalletBuild/Exchange", writeJSON: atomicJSON, hashFile});
    assert.deepEqual(stages.map(stage => stage.status), ["passed", "passed"]);
    const digest = entries => createHash("sha256").update(entries.join("\0")).digest("hex");
    assert.deepEqual(requiredRunArtifacts(manifest, {stages}).directories, {
        "failures/fuzz.native.parsers": digest(["cases.jsonl.gz", "6", "parser-fuzz-report.json", "2", ""]),
        "failures/mutation.security": digest(["mutation-report.json", "2", "originals/fixture.swift", "7", ""]),
    });
});

test("passing evidence cannot override incomplete output drainage or process failure", async () => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-hardening-output-")));
    try {
        const artifacts = join(root, "artifacts");
        await mkdir(artifacts);
        const stages = createManifest(job({stages: ["fuzz", "mutation"]})).filter(stage => stage.parserFuzzAudit || stage.mutationAudit)
            .map(stage => ({...stage, dependencies: [], requirements: [], scratchDirectory: false}));
        for (const failure of [{outputDrainTimedOut: true}, {code: 1}, {timedOut: true}, {cancelled: true}]) {
            const results = await executeStages(stages, {workspace: root, artifacts, preflight: {checks: {}, destinations: {macos: "platform=macOS"}},
                execute: async () => ({code: 0, signal: null, output: "", timedOut: false, cancelled: false, ...failure}),
                auditParserFuzz: async () => ({ok: true, issues: []}), auditMutation: async () => ({ok: true, issues: []}),
                runId: job().runId, exchange: "/Volumes/BigWalletBuild/Exchange", writeJSON: atomicJSON, hashFile});
            assert.ok(results.every(result => result.status === (failure.cancelled ? "cancelled" : "failed")));
        }
    } finally { await rm(root, {recursive: true, force: true}); }
});

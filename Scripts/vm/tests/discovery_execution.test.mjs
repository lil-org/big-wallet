import assert from "node:assert/strict";
import {mkdtemp, realpath, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import test from "node:test";
import {atomicJSON, hashFile} from "../guest_bootstrap.mjs";
import {executeStages} from "../guest.mjs";
import {auditResults} from "../result_audit.mjs";
import {readTestEnumeration, runDiscoveryCommand} from "../test_discovery.mjs";
import {fixtureEvidence} from "./discovery_support.mjs";

const selected = "WalletAuthorityTests/RuntimeFixtureTests/testOrdinary";
const nativePolicy = {runtime: true, platform: "macos", configuration: "Debug", kind: "full", selectors: [selected], targets: ["WalletAuthorityTests"]};
const build = id => ({id: `build-${id}`, group: "build", command: "build-fixture", args: [], cwd: ".", dependencies: [], requirements: [], timeoutSeconds: 1});
const discovery = id => ({id: `discover.${id}`, group: "test", command: "xcodebuild", args: [], cwd: ".", dependencies: [`build-${id}`], requirements: [], timeoutSeconds: 1,
    nativeDiscovery: {...nativePolicy, executionID: id}});
const success = value => ({code: 0, signal: null, output: value ? JSON.stringify(value) : "", cancelled: false, timedOut: false});

async function temporary(run) {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-discovery-execution-")));
    try { await run(root); } finally { await rm(root, {recursive: true, force: true}); }
}

test("each variant executes its bound discovery before the next build can replace products", async () => temporary(async root => {
    const events = [];
    const manifest = [build("first"), discovery("first"), build("second"), discovery("second")];
    const results = await executeStages(manifest, {workspace: root, artifacts: root, writeJSON: atomicJSON, hashFile,
        preflight: {checks: {}, destinations: {macos: "platform=macOS,arch=arm64"}},
        discover: async ({stage, buildCommand, buildLog}) => {
            assert.deepEqual(buildCommand, ["build-fixture"]);
            assert.equal(buildLog, `${stage.dependencies[0]}.log`);
            events.push(stage.id);
            return fixtureEvidence(stage);
        },
        verifyProducts: async evidence => { events.push(`verify:${evidence.plan.path.split("/").at(-1)}`); },
        inspectResultBundle: async () => "a".repeat(64),
        execute: async (command, args, options) => {
            if (command === "xcrun") {
                return success(args.includes("summary") ? {totalTestCount: 1, passedTests: 1, failedTests: 0, skippedTests: 0} : {
                    testNodes: [{nodeType: "Unit test bundle", name: "WalletAuthorityTests", children: [
                        {nodeType: "Test Case", nodeIdentifier: selected, result: "Passed"},
                    ]}],
                });
            }
            events.push(options.logPath.split("/").at(-1));
            return success();
        }});
    assert.deepEqual(results.map(stage => stage.id), ["build-first", "discover.first", "first", "build-second", "discover.second", "second"]);
    assert.ok(results.every(stage => stage.status === "passed"));
    assert.deepEqual(events.filter(event => !event.startsWith("verify:")), ["build-first.log", "discover.first", "first.log", "build-second.log", "discover.second", "second.log"]);
    assert.equal(events.filter(event => event.startsWith("verify:")).length, 4);
    assert.equal(auditResults(results).status, "passed");
}));

test("discovery and simulator log errors reach the owning stage even during interruption", async () => temporary(async root => {
    for (const simulator of [false, true]) {
        const destinations = {macos: "platform=macOS,arch=arm64"};
        if (simulator) { destinations.ios = "platform=iOS Simulator,id=12345678-1234-1234-1234-123456789abc"; }
        const logError = "Stage log failed: ENOSPC";
        const [, result] = await executeStages([build("first"), discovery("first")], {
            workspace: root, artifacts: root, writeJSON: atomicJSON, hashFile, preflight: {checks: {}, destinations},
            discover: ({execute, stage}) => runDiscoveryCommand("xcodebuild", ["-enumerate-tests"], {
                execute, workspace: root, logPath: join(root, `${stage.id}.log`),
            }),
            execute: async command => command === "build-fixture" ? success() :
                {...success(), code: null, logError, cancelled: simulator, timedOut: !simulator},
        });
        assert.equal(result.status, simulator ? "cancelled" : "failed");
        assert.equal(result.incompleteArtifacts, true);
        assert.equal(result.artifactError, logError);
        assert.match(result.reason, simulator ? /Stop requested during simulator preparation/ : /timedOut=true/);
    }
}));

test("discovery hashes the original enumeration bytes before normalizing identifiers", async () => temporary(async root => {
    const path = join(root, "discover.first.discovery.json");
    const suite = {testPlan: "Fixture", enabledTests: [{identifier: `${selected}()`}], disabledTests: []};
    await atomicJSON(path, {errors: [], values: [suite]});
    assert.deepEqual(await readTestEnumeration(path, {...nativePolicy, testPlan: suite.testPlan}),
        {identifiers: [selected], sha256: await hashFile(path)});
}));

test("discovery distinguishes incomplete JSON from reported XCTest errors", async () => temporary(async root => {
    const reportedError = JSON.stringify({errors: ["Test host failed"], values: []});
    for (const [output, incomplete] of [["", true], ['{"values":[', true], [reportedError, false]]) {
        const results = await executeStages([build("first"), discovery("first")], {workspace: root, artifacts: root, writeJSON: atomicJSON, hashFile,
            preflight: {checks: {}, destinations: {macos: "platform=macOS,arch=arm64"}},
            discover: async ({stage}) => {
                const path = join(root, `${stage.id}.discovery.json`);
                await writeFile(path, output);
                return readTestEnumeration(path, stage.nativeDiscovery);
            },
            execute: async () => success()});
        const result = results.at(-1);
        assert.equal(result.id, "discover.first");
        assert.equal(result.status, "failed");
        assert.equal(result.incompleteArtifacts, incomplete ? true : undefined);
        assert.match(result.reason, incomplete ? /discover\.first\.discovery\.json/ : /reports errors/);
    }
}));

test("failed product verification after successful XCTest flags missing reports", async () => temporary(async root => {
    let verifications = 0;
    const results = await executeStages([build("first"), discovery("first")], {workspace: root, artifacts: root, writeJSON: atomicJSON, hashFile,
        preflight: {checks: {}, destinations: {macos: "platform=macOS,arch=arm64"}},
        discover: async ({stage}) => fixtureEvidence(stage),
        verifyProducts: async () => {
            if (++verifications === 2) { throw new Error("Bound XCTest product changed after enumeration"); }
        },
        inspectResultBundle: async () => "a".repeat(64),
        execute: async () => success()});
    const result = results.at(-1);
    assert.equal(result.exitCode, 0);
    assert.equal(result.status, "failed");
    assert.equal(result.reason, "Bound XCTest product changed after enumeration");
    assert.equal(result.resultBundle, "first.xcresult");
    assert.equal(result.incompleteArtifacts, true);
    assert.match(result.artifactError, /first\.summary\.json/);
}));

test("cancellation retains discovered execution and all later discovery obligations", async () => temporary(async root => {
    let stopped = false;
    const manifest = [build("first"), discovery("first"), build("second"), discovery("second")];
    const results = await executeStages(manifest, {workspace: root, artifacts: root, writeJSON: atomicJSON, hashFile,
        preflight: {checks: {}, destinations: {macos: "platform=macOS,arch=arm64"}}, stopRequested: async () => stopped,
        discover: async ({stage}) => { stopped = true; return fixtureEvidence(stage); },
        execute: async () => success()});
    assert.deepEqual(results.map(stage => [stage.id, stage.status]), [
        ["build-first", "passed"], ["discover.first", "passed"], ["first", "cancelled"], ["build-second", "cancelled"], ["discover.second", "cancelled"],
    ]);
    assert.equal(auditResults(results, {ok: false, issues: ["Unresolved selector"]}).status, "cancelled");
}));

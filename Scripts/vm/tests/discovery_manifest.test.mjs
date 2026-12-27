import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {appendFile, mkdtemp, rm, stat, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath} from "node:url";
import test from "node:test";
import {auditApprovalResult, auditNativeResult, auditResults} from "../result_audit.mjs";
import {BOOTSTRAP_TOOL_NAMES, createManifest, PLATFORMS, stagePlan, validateJob} from "../test_manifest.mjs";
import {captureRunArtifacts, executionStage} from "../test_discovery.mjs";
import {auditFixtureSelection, fixtureEvidence, resolvedFixtureManifest} from "./discovery_support.mjs";

const job = payload => ({version: 1, runId: "runtime-tests", vmId: "fixture-vm", kind: "run", profile: "all",
    payload: {stages: [], onlyTesting: [], ...payload}, bootstrapTools: Object.fromEntries(BOOTSTRAP_TOOL_NAMES.map(name => [name, "a".repeat(64)])),
    source: {sha256: "b".repeat(64), commit: "c".repeat(40)}});

test("host planning requires unfiltered build and discovery before any exact XCTest stage", () => {
    const selected = job({stages: ["test"], onlyTesting: ["WalletNetworkingTests/SafariRPCServiceTests"], configuration: "Release"});
    const manifest = createManifest(selected);
    for (const platform of PLATFORMS) {
        const build = manifest.find(stage => stage.id === `build-runtime-tests.${platform.id}.release`);
        const discovery = manifest.find(stage => stage.id === `discover.test-runtime.${platform.id}.release`);
        assert.ok(build.args.includes("ENABLE_TESTABILITY=YES"));
        assert.ok(!build.args.some(arg => arg.startsWith("-only-testing:")));
        assert.ok(discovery.nativeDiscovery);
        assert.ok(!manifest.some(stage => stage.id === `test-runtime.${platform.id}.release`));
        const execution = resolvedFixtureManifest(selected).find(stage => stage.id === `test-runtime.${platform.id}.release`);
        assert.ok(execution.nativeAudit.requiredTests.length);
        assert.ok(execution.nativeAudit.requiredTests.every(name => name.startsWith("WalletNetworkingTests/SafariRPCServiceTests/")));
    }
    const compilation = createManifest(job({stages: ["runtime"], onlyTesting: ["WalletNetworkingTests"], configuration: "Debug"}));
    assert.deepEqual(compilation.map(stage => stage.id), ["runtime.WalletNetworkingTests.debug"]);
    assert.ok(!compilation.some(stage => stage.nativeDiscovery || stage.nativeAudit));
});

test("focused package tests retain native checks without unrelated provider or standalone builds", () => {
    for (const profile of ["all", "extended"]) {
        const selected = {...job({stages: ["test"], onlyTesting: ["WalletNetworkingTests/SafariRPCServiceTests"],
            configuration: "Debug", runtimePlatforms: ["macos"]}), profile};
        const manifest = createManifest(selected);
        const ids = manifest.map(stage => stage.id);
        assert.deepEqual(ids, ["runtime.test-membership", "runtime.boundaries", "clean-test-runtime.macos.debug",
            "build-runtime-tests.macos.debug", "discover.test-runtime.macos.debug"]);
        const clean = manifest.find(stage => stage.id === "clean-test-runtime.macos.debug");
        assert.deepEqual(clean.dependencies, ["runtime.test-membership", "runtime.boundaries"]);
        const discovery = manifest.find(stage => stage.nativeDiscovery);
        assert.deepEqual([...discovery.nativeDiscovery.targets].sort(),
            ["WalletAuthorityTests", "WalletDomainTests", "WalletFlowsTests", "WalletNetworkingTests"]);
        assert.ok(discovery.releaseStages.every(stage => !stage.dependencies.some(id => id.startsWith("runtime.api."))));
    }
});

test("focused app tests retain provider build inputs but omit the provider test suite", () => {
    const manifest = createManifest(job({stages: ["test"], onlyTesting: ["Tests macOS/NativeMessageDispatcherTests"],
        configuration: "Debug"}));
    const ids = new Set(manifest.map(stage => stage.id));
    for (const id of ["provider.install", "protocol.check", "runtime.test-membership", "runtime.boundaries",
        "clean-test.macos.debug", "build-tests.macos.debug", "discover.test.macos.debug"]) {
        assert.ok(ids.has(id), id);
    }
    assert.ok(!ids.has("provider.test"));
    assert.ok(![...ids].some(id => id.startsWith("runtime.api.") || id.startsWith("runtime.Wallet")));
});

test("unfiltered and mixed stages preserve their broader verification work", () => {
    for (const payload of [
        {stages: [], onlyTesting: ["WalletNetworkingTests"]},
        {stages: ["test"], onlyTesting: []},
        {stages: ["test", "build"], onlyTesting: ["WalletNetworkingTests"]},
        {stages: ["runtime", "test"], onlyTesting: ["WalletNetworkingTests"]},
    ]) {
        const ids = new Set(createManifest(job({...payload, configuration: "Debug", runtimePlatforms: ["macos"]})).map(stage => stage.id));
        for (const id of ["provider.test", "runtime.api.debug", "runtime.WalletDomain.debug", "runtime.WalletNetworking.debug",
            "runtime.WalletAuthority.debug", "runtime.WalletFlows.debug"]) {
            assert.ok(ids.has(id), `${JSON.stringify(payload)}: ${id}`);
        }
    }
});

test("every native discovery requires a fresh build through the correct container clean", () => {
    const manifest = createManifest(job());
    for (const discovery of manifest.filter(stage => stage.nativeDiscovery)) {
        const build = manifest.find(stage => stage.id === discovery.dependencies[0]);
        const clean = manifest.find(stage => stage.id === build.dependencies[0]);
        assert.equal(clean.command, "xcodebuild");
        assert.equal(clean.args[0], "clean");
        assert.equal(clean.cwd, build.cwd);
        assert.equal(clean.args[clean.args.indexOf("-configuration") + 1], discovery.nativeDiscovery.configuration);
        assert.equal(clean.args[clean.args.indexOf("-destination") + 1], `$destination:${discovery.nativeDiscovery.platform}`);
        assert.ok(manifest.indexOf(clean) < manifest.indexOf(build));
        const platform = PLATFORMS.find(value => value.id === discovery.nativeDiscovery.platform);
        assert.equal(clean.args[clean.args.indexOf("-scheme") + 1], discovery.nativeDiscovery.runtime ? "WalletRuntime-Package" : platform.scheme);
        assert.ok(!clean.args.includes("-derivedDataPath"));
    }
});

test("orchestration fixtures can select mutation witnesses added after the captured enumeration", () => {
    const witness = "WalletAuthorityTests/NewMutationTests/testNewWitness";
    const stage = createManifest(job({stages: ["test"], onlyTesting: [witness], configuration: "Debug", runtimePlatforms: ["macos"]}))
        .find(value => value.id === "discover.test-runtime.macos.debug");
    const before = fixtureEvidence(stage);
    stage.nativeDiscovery.mutationWitnesses.push(witness);
    assert.throws(() => executionStage(stage, before.identifiers, before), /Missing runtime mutation witness/);
    const current = fixtureEvidence(stage);
    assert.deepEqual(executionStage(stage, current.identifiers, current).nativeAudit.requiredTests, [witness]);
});

test("each selector must match discovery within the requested scope even beside valid selectors", async () => {
    for (const selector of ["WalletNetworkingTests/MissingTests", "WalletNetworkingTests/SafariRPCServiceTests/testMissing()", "Tests iOS/OnboardingCancellationTests"]) {
        const selected = job({stages: ["test"], configuration: "Debug", onlyTesting: ["WalletNetworkingTests/SafariRPCServiceTests", selector]});
        assert.doesNotThrow(() => createManifest(selected));
        const audit = await auditFixtureSelection(selected);
        assert.equal(audit.ok, false);
        assert.ok(audit.unmatchedSelectors.includes(selector));
    }
});

test("stages which cannot resolve a method reject the selector before running", () => {
    const selector = "WalletAuthorityTests/NoSuchClass/testMissing";
    for (const stages of [["build"], ["performance"], ["build", "performance"], ["runtime"]]) {
        assert.throws(() => createManifest(job({stages, onlyTesting: [selector]})), /selector did not match a selected stage/);
    }
    for (const target of ["WalletNetworking", "WalletNetworkingTests", "ApprovalCrashWorker"]) {
        const stages = createManifest(job({stages: ["runtime"], onlyTesting: [target], configuration: "Debug"}));
        assert.ok(stages.some(stage => stage.id === `runtime.${target}.debug`));
        assert.ok(stages.every(stage => !stage.nativeDiscovery));
    }
    assert.ok(createManifest(job({stages: ["build"], onlyTesting: ["Tests macOS"]})).some(stage => stage.id === "build-tests.macos.debug"));
    assert.doesNotThrow(() => createManifest(job({stages: ["test", "performance"], onlyTesting: [selector]})));
});

test("mixed runtime and XCTest selectors bind to the requested builds and tests", async () => {
    const builds = ["WalletAuthority", "ApprovalCrashWorker"];
    const app = "Tests macOS/WalletAccessControllerTests";
    const selected = job({stages: ["runtime", "test"], onlyTesting: [...builds, app]});
    const manifest = createManifest(selected);
    const discoveries = manifest.filter(stage => stage.nativeDiscovery);
    assert.deepEqual(discoveries.map(stage => stage.id), ["discover.test.macos.debug", "discover.test.macos.release"]);
    assert.ok(discoveries.every(stage => stage.nativeDiscovery.selectors.length === 1 && stage.nativeDiscovery.selectors[0] === app));
    const audit = await auditFixtureSelection(selected);
    assert.equal(audit.ok, true);
    assert.deepEqual(audit.matchedSelectors, [...builds, app].sort());

    const partial = await auditFixtureSelection(selected, {changeRecords: records => {
        records.find(record => record.id === "runtime.WalletAuthority.release").status = "failed";
    }});
    assert.deepEqual(partial.unmatchedSelectors, ["WalletAuthority"]);
    const typo = await auditFixtureSelection(job({stages: ["runtime", "test"], onlyTesting: [...builds, app, "MissingSuite"]}));
    assert.deepEqual(typo.unmatchedSelectors, ["MissingSuite"]);
    assert.throws(() => createManifest(job({stages: ["test"], onlyTesting: builds})), /requires --stage runtime/);
});

test("compile-only selections never expand to an unfiltered native test run", async () => {
    const selected = job({stages: ["runtime", "test"], configuration: "Debug", onlyTesting: ["ApprovalCrashWorker"]});
    assert.ok(createManifest(selected).every(stage => !stage.nativeDiscovery));
    assert.equal((await auditFixtureSelection(selected)).ok, true);
    const both = job({stages: ["runtime", "test"], configuration: "Debug", runtimePlatforms: ["macos"],
        onlyTesting: ["WalletFlows", "WalletNetworkingTests"]});
    const manifest = resolvedFixtureManifest(both);
    assert.ok(manifest.some(stage => stage.id === "runtime.WalletNetworkingTests.debug"));
    assert.deepEqual(manifest.filter(stage => stage.nativeAudit).map(stage => stage.id), ["test-runtime.macos.debug"]);
    assert.ok(manifest.find(stage => stage.nativeAudit).nativeAudit.requiredTests.every(id => id.startsWith("WalletNetworkingTests/")));
    assert.equal((await auditFixtureSelection(both)).ok, true);
});

async function verifyReport(directory, submitted, report, planned = {
    origin: "host-plan", runId: submitted.runId, vmId: submitted.vmId, stages: stagePlan(createManifest(submitted)),
}, flags = []) {
    await writeFile(join(directory, "result.json"), JSON.stringify(report));
    await writeFile(join(directory, "planned-result.json"), JSON.stringify(planned));
    return spawnSync(process.execPath, [
        fileURLToPath(new URL("../verify_discovery.mjs", import.meta.url)),
        fileURLToPath(new URL("../test_manifest.mjs", import.meta.url)), directory, ...flags,
    ], {input: JSON.stringify(submitted), encoding: "utf8"});
}

test("the host accepts a 16 MiB resolved plan and rejects one extra byte", async t => {
    const submitted = job({stages: ["runtime"], onlyTesting: ["WalletDomain"], configuration: "Debug"});
    const plan = stagePlan(createManifest(submitted));
    const directory = await mkdtemp(join(tmpdir(), "wallet-resolved-plan-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {...submitted, finishedAt: "2026-11-09T00:00:00Z", status: "passed",
        stages: plan.map(stage => ({...stage, status: "passed", log: `${stage.id}.log`}))};
    const path = join(directory, "resolved-plan.json");
    await writeFile(path, JSON.stringify(plan).padEnd(16 * 1024 ** 2));
    for (const stage of report.stages) { await writeFile(join(directory, stage.log), ""); }
    Object.assign(report, await captureRunArtifacts(plan, report, directory));
    const accepted = await verifyReport(directory, submitted, report);
    assert.equal(accepted.status, 0, accepted.stderr);
    assert.deepEqual(JSON.parse(accepted.stdout), {stages: plan, artifacts: {
        files: {"planned-result.json": (await stat(join(directory, "planned-result.json"))).size, ...report.artifactFileSizes},
        directories: {},
    }});
    const incomplete = await verifyReport(directory, submitted, {...report, incompleteArtifacts: true});
    assert.equal(incomplete.status, 2);
    assert.match(incomplete.stderr, /Guest reported incomplete run artifacts/);
    await appendFile(path, " ");
    const rejected = await verifyReport(directory, submitted, report);
    assert.equal(rejected.status, 2);
    assert.match(rejected.stderr, /bounded regular file/);
});

test("partial verification checks passed stages without granting a pass or requiring a blocked discovery", async t => {
    const submitted = job({stages: ["test"], configuration: "Debug", onlyTesting: ["Tests macOS"]});
    const plan = stagePlan(createManifest(submitted));
    const directory = await mkdtemp(join(tmpdir(), "wallet-mixed-inventory-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const records = plan.map(stage => ({...stage, status: "blocked"}));
    const passed = records.find(stage => stage.id === "provider.install");
    passed.status = "passed";
    passed.log = `${passed.id}.log`;
    records.find(stage => stage.id === "protocol.check").status = "failed";
    assert.ok(records.some(stage => stage.nativeDiscovery && stage.status === "blocked"));
    await writeFile(join(directory, "resolved-plan.json"), JSON.stringify(plan));
    await writeFile(join(directory, passed.log), "ok");
    const report = {...submitted, finishedAt: "fixture", status: "failed", stages: records};
    await writeFile(join(directory, "protocol.check.log"), "failure details");
    Object.assign(report, await captureRunArtifacts([passed], report, directory));
    const partial = () => verifyReport(directory, submitted, report, undefined, ["--partial"]);
    const verified = await partial();
    assert.equal(verified.status, 0, verified.stderr);
    assert.deepEqual(JSON.parse(verified.stdout).stages.map(stage => stage.id), [passed.id]);
    assert.equal((await verifyReport(directory, submitted, report)).status, 1);
    await rm(join(directory, "protocol.check.log"));
    const dropped = await partial();
    assert.equal(dropped.status, 2);
    assert.match(dropped.stderr, /diagnostics/);
    await writeFile(join(directory, "protocol.check.log"), "failure details");
    delete report.artifactFileSizes[passed.log];
    assert.equal((await partial()).status, 2);
    report.status = "passed";
    assert.equal((await partial()).status, 1);
});

test("the host rejects a passing report with blocked discoveries, even if its resolved plan omits all executions", async t => {
    const submitted = job({stages: ["test"], configuration: "Debug"});
    const plan = stagePlan(createManifest(submitted));
    const directory = await mkdtemp(join(tmpdir(), "wallet-host-discovery-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {...submitted, finishedAt: "2026-11-09T00:00:00Z", status: "passed",
        stages: plan.map(stage => ({...stage, status: stage.nativeDiscovery ? "blocked" : "passed"}))};
    assert.ok(report.stages.some(stage => stage.status === "blocked"));
    await writeFile(join(directory, "resolved-plan.json"), JSON.stringify(plan));
    const blocked = await verifyReport(directory, submitted, report);
    assert.notEqual(blocked.status, 0);
    assert.match(blocked.stderr, /requires every stage to have passed/);
    const other = await verifyReport(directory, submitted, {...report, runId: "another-run"});
    assert.notEqual(other.status, 0);
    assert.match(other.stderr, /does not belong to the requested job/);
});

test("the shared verifier rejects an archived host plan with changed identity or stage policy", async t => {
    const submitted = job({stages: ["runtime"], onlyTesting: ["WalletDomain"], configuration: "Debug"});
    const stages = stagePlan(createManifest(submitted));
    const directory = await mkdtemp(join(tmpdir(), "wallet-host-plan-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {...submitted, finishedAt: "2026-11-09T00:00:00Z", status: "passed",
        stages: stages.map(stage => ({...stage, status: "passed", log: `${stage.id}.log`}))};
    await writeFile(join(directory, "resolved-plan.json"), JSON.stringify(stages));
    for (const change of [plan => { plan.runId = "another-run"; }, plan => { plan.origin = "guest"; },
        plan => { plan.stages[0].group = "test"; }, plan => { plan.stages = []; }]) {
        const planned = {origin: "host-plan", runId: submitted.runId, vmId: submitted.vmId, stages: structuredClone(stages)};
        change(planned);
        const result = await verifyReport(directory, submitted, report, planned);
        assert.equal(result.status, 1);
        assert.match(result.stderr, /Archived host plan/);
    }
});

test("unresolved discovery cannot disappear from a successful result", async () => {
    const selected = job({stages: ["test"], configuration: "Debug", runtimePlatforms: ["macos"], onlyTesting: ["WalletNetworkingTests"]});
    assert.equal((await auditFixtureSelection(selected)).ok, true);
    const missing = await auditFixtureSelection(selected, {changeRecords: records => {
        records.splice(records.findIndex(stage => stage.nativeDiscovery), 1);
    }});
    assert.equal(missing.ok, false);
    const noAudit = await auditFixtureSelection(selected, {changeRecords: records => {
        records.find(stage => stage.discoveryStage).productsVerified = false;
    }});
    assert.equal(noAudit.ok, false);
});

test("ordinary test matches cannot conceal an explicitly requested empty sanitizer selection", () => {
    for (const sanitizer of ["asan", "tsan"]) {
        const selected = job({stages: ["test", sanitizer], configuration: "Debug", onlyTesting: ["Tests macOS/WalletAccessControllerTests"]});
        assert.throws(() => createManifest(selected), new RegExp(`Explicit ${sanitizer} selection did not match any focused tests`));
    }
});

test("mixed sanitizer runs credit successful builds of explicitly selected test targets", async () => {
    for (const [group, target, failedBuild, sanitizer, focus] of [
        ["runtime", "WalletNetworkingTests", "runtime.WalletNetworkingTests.release", "asan", "WalletAuthorityTests/SecretBytesTests"],
        ["build", "WalletFlowsTests", "build-runtime-tests.macos.release", "tsan", "WalletNetworkingTests/SafariRPCServiceTests"],
        ["build", "Tests iOS", "build-tests.ios.release", "asan", "Tests macOS/SecretHandlingTests"],
    ]) {
        const onlyTesting = [target, focus];
        const selected = job({stages: [group, sanitizer], runtimePlatforms: ["macos"], onlyTesting});
        const audit = await auditFixtureSelection(selected);
        assert.equal(audit.ok, true, audit.issues.join("\n"));
        assert.deepEqual(audit.matchedSelectors, [...onlyTesting].sort());
        assert.deepEqual(audit.stages.filter(stage => stage.nativeAudit).map(stage => stage.nativeAudit.kind), [sanitizer]);

        const partial = await auditFixtureSelection(selected, {changeRecords: records => {
            records.find(record => record.id === failedBuild).status = "failed";
        }});
        assert.deepEqual(partial.unmatchedSelectors, [target]);
        const typo = `${target}/MissingTests`;
        const invalid = job({...selected.payload, onlyTesting: [...onlyTesting, typo]});
        assert.deepEqual((await auditFixtureSelection(invalid)).unmatchedSelectors, [typo]);
    }
});

test("test-target builds cannot replace requested discovery or an empty sanitizer selection", async () => {
    const target = "WalletFlowsTests";
    const sanitizerOnly = job({stages: ["asan"], onlyTesting: [target, "WalletAuthorityTests/SecretBytesTests"]});
    assert.deepEqual((await auditFixtureSelection(sanitizerOnly)).unmatchedSelectors, [target]);
    for (const stages of [[], ["build", "runtime", "test", "asan"]]) {
        const selected = job({stages, configuration: "Release", runtimePlatforms: ["macos"],
            onlyTesting: [target, "WalletAuthorityTests/SecretBytesTests"]});
        const audit = await auditFixtureSelection(selected, {changeRecords: records => {
            records.find(record => record.id === "discover.test-runtime.macos.release").status = "failed";
        }});
        assert.deepEqual(audit.unmatchedSelectors, [target]);
    }
    const missing = "WalletAuthorityTests/SecretBytesTests/testMissing";
    const empty = await auditFixtureSelection(job({stages: ["runtime", "asan"], onlyTesting: [target, missing]}));
    assert.deepEqual(empty.unmatchedSelectors, [missing]);
    assert.ok(empty.issues.includes("Explicit asan selection did not match any focused tests"));
});

test("sanitizer planning builds only the tiers and families whose focus intersects the selection", async () => {
    const selected = {...job({stages: ["tsan", "asan"], onlyTesting: ["WalletSigningSessionTests", "Tests macOS/PopupRequestSessionsTests"]}),
        profile: "extended"};
    const phases = createManifest(selected).filter(stage => ["asan", "tsan"].includes(stage.group)).map(stage => stage.id);
    assert.deepEqual(phases, ["tsan.focused.runtime", "tsan.extended", "asan.focused.runtime"]
        .flatMap(id => [`clean-${id}`, `build-${id}`, `discover.${id}`]));
    assert.equal((await auditFixtureSelection(selected)).ok, true);
    selected.payload.onlyTesting.push("UnrelatedMissingTests");
    assert.deepEqual((await auditFixtureSelection(selected)).unmatchedSelectors, ["UnrelatedMissingTests"]);
});

test("runtime audit rejects omitted, duplicate, extra, skipped, and zero tests", () => {
    const requiredTests = ["WalletDomainTests/DomainTests/testOne", "WalletDomainTests/DomainTests/testTwo"];
    const policy = {runtime: true, kind: "full", configuration: "Release", platform: "macos", requiredTests};
    const tree = names => ({testNodes: [{nodeType: "Unit test bundle", name: "WalletDomainTests", children: names.map(name => ({nodeType: "Test Case", nodeIdentifier: name, result: "Passed"}))}]});
    const summary = total => ({totalTestCount: total, passedTests: total, failedTests: 0, skippedTests: 0});
    const names = requiredTests.map(name => name.split("/").slice(1).join("/") + "()");
    assert.equal(auditNativeResult(summary(2), tree(names), policy).ok, true);
    for (const actual of [[], names.slice(0, 1), [names[0], names[0]], [...names, "DomainTests/testOther()"]]) {
        assert.equal(auditNativeResult(summary(actual.length), tree(actual), policy).ok, false);
    }
    const skipped = tree(names); skipped.testNodes[0].children[0].result = "Skipped";
    assert.equal(auditNativeResult({...summary(2), passedTests: 1, skippedTests: 1}, skipped, policy).ok, false);
    assert.equal(auditResults([{id: "runtime", status: "passed", nativeAudit: policy}]).status, "failed");
    const sameName = {testNodes: [{nodeType: "Unit test bundle", name: "WalletDomainTests", children: [
        {nodeType: "Test Case", nodeIdentifier: "WalletDomainTests/testOne()", result: "Passed"},
    ]}]};
    const sameNamePolicy = {...policy, requiredTests: ["WalletDomainTests/WalletDomainTests/testOne"]};
    assert.equal(auditNativeResult(summary(1), sameName, sameNamePolicy).ok, true);
    const wrongTarget = structuredClone(sameName); wrongTarget.testNodes[0].name = "WalletNetworkingTests";
    assert.equal(auditNativeResult(summary(1), wrongTarget, sameNamePolicy).ok, false);
});

test("systematic approval profile limits are explicit and incomplete evidence cannot pass", () => {
    assert.doesNotThrow(() => validateJob(job({approvalArgs: ["--systematic", "extended", "--systematic-only", "--trace-limit", "4096"]})));
    for (const args of [["--systematic", "all", "--trace-limit", "257"], ["--systematic", "off", "--trace-limit", "1"], ["--random-only", "--systematic-only"]]) {
        assert.throws(() => validateJob(job({approvalArgs: args})));
    }
    const baseline = createManifest(job({stages: ["approval"], configuration: "Debug"})).find(stage => stage.id === "approval.debug");
    assert.deepEqual(baseline.approvalAudit, {profile: "all", traceLimit: 256, modes: ["native", "popup"]});
    const extended = createManifest({...job({stages: ["approval"], configuration: "Release"}), profile: "extended"});
    assert.equal(extended.find(stage => stage.id === "approval.systematic-release").approvalAudit.traceLimit, 4096);
    const templates = ["authentication-cancellation", "signing-cancellation", "signing-revocation", "publication-cancellation",
        "checkpoint-cancellation", "dispatch-cancellation", "completion-cancellation", "delivery-cancellation"];
    const scenarios = ["native", "popup"].flatMap(mode => ["ethereum", "solana"].flatMap(provider => templates.map(template => ({
        scenario: `${mode}/systematic/${provider}/${template}`, profile: "all", completed: 1, pruned: 0, finished: 1, frontier: 0,
        requests: 2, faultsApplied: 1,
        bounds: {preemptions: 1, transitions: 64, traces: 256, faults: 1, actors: 2},
    }))));
    const sourceIdentity = {version: 1, source: {kind: "vm-snapshot", sha256: "a".repeat(64), commit: "b".repeat(40), fileCount: 7},
        worker: {sha256: "c".repeat(64), bytes: 123}};
    const evidence = {version: 1, sourceIdentity, status: "complete", profile: "all", traces: scenarios.length, frontier: 0, scenarios};
    assert.equal(auditApprovalResult(evidence, baseline.approvalAudit).ok, true);
    for (const changed of [{status: "incomplete"}, {frontier: 1}, {traces: 0}, {sourceIdentity: undefined},
        {sourceIdentity: {...sourceIdentity, worker: {...sourceIdentity.worker, sha256: "unverified"}}},
        {scenarios: scenarios.slice(1)}, {scenarios: [...scenarios, scenarios[0]]},
        {scenarios: scenarios.map(value => ({...value, requests: 1}))}, {scenarios: scenarios.map(value => ({...value, faultsApplied: 0}))}]) {
        assert.equal(auditApprovalResult({...evidence, ...changed}, baseline.approvalAudit).ok, false);
    }
});

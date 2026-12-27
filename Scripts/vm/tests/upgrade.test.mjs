import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {mkdtemp, mkdir, realpath, rm, writeFile} from "node:fs/promises";
import {spawnSync} from "node:child_process";
import {tmpdir} from "node:os";
import {join} from "node:path";
import test from "node:test";
import {auditConsumerReport, auditUpgradeEvidence, auditUpgradeResult, verifyUpgradeArtifacts} from "../../wallet_upgrade/audit.mjs";
import {ARCHIVE_SHA256, BASELINE, FAILURE_CASES, FIXTURE_ID, PHASES} from "../../wallet_upgrade/contract.mjs";
import {assertIsolatedProducerSymbols, parseOptions, publishUpgradeArtifact, recordUpgradeCommand} from "../../wallet_upgrade/run.mjs";
import {auditResults} from "../result_audit.mjs";
import {createManifest, BOOTSTRAP_TOOL_NAMES} from "../test_manifest.mjs";
import {executeStages, pendingStageResults} from "../guest.mjs";
import {atomicJSON, hashFile} from "../guest_bootstrap.mjs";

const hash = value => value.repeat(64);
const pair = (a, b) => ({keychainSHA256: hash(a), preferencesSHA256: hash(b)});
const empty = {keychainSHA256: null, preferencesSHA256: null};
const policy = {configuration: "Debug", baseline: BASELINE, sourceSHA256: hash("9")};
const context = {runId: "upgrade-fixture", sourceSHA256: hash("9")};
const commandOutput = index => index === 0 ? "" : `Command ${index} ✓\n`;

function reportFixture() {
    const original = pair("a", "b"), mutated = pair("c", "d"), restored = pair("e", "f");
    const snapshots = [[original, original], [original, mutated], [mutated, mutated], [empty, restored], [restored, restored], [empty, empty]];
    return {version: 1, status: "passed", runId: context.runId, configuration: "Debug", fixtureID: FIXTURE_ID, baseline: BASELINE,
        sourceIdentity: {version: 1, source: {kind: "vm-snapshot", sha256: context.sourceSHA256, commit: "c".repeat(40), fileCount: 100}, worker: {sha256: hash("1"), bytes: 1000}},
        provenance: {archiveSHA256: ARCHIVE_SHA256, manifestSHA256: hash("2"), driverSHA256: hash("3"), adaptersSHA256: hash("4"),
            producerBinary: {sha256: hash("5"), bytes: 1000}, archivedFileCount: 95, archivedSwiftCount: 30, archivedCUnitCount: 5,
            commitTreeProofVerified: true, producerExitCode: 0, producerProcessID: 100, undefinedSecurityStorageSymbols: [],
            undefinedSymbolsAuditExitCode: 0, undefinedSymbolsSHA256: hash("6"), swiftVersion: "Swift fixture", clangVersion: "Clang fixture",
            commands: Array.from({length: 8}, (_, index) => ({argv: ["fixture-command", String(index)], exitCode: 0, processID: index + 10,
                log: `0${index + 1}-fixture.log`, logBytes: Buffer.byteLength(commandOutput(index))}))},
        fixture: {...original, expectationsSHA256: hash("7"), walletCount: 3, accountCount: 4, networkCount: 1}, fixtureAfter: original,
        phases: PHASES.map((phase, index) => ({version: 1, status: "passed", mode: phase.mode, fixtureID: FIXTURE_ID, baseline: BASELINE,
            processID: 101 + index, checks: [...phase.checks], counts: {...phase.counts}, networkAttempts: 0,
            keychainWrites: phase.mode === "restore" ? 5 : phase.mode === "mutate-existing" ? 1 : 0,
            preferenceWrites: phase.mode === "mutate-existing" ? 1 : 0,
            storage: {before: snapshots[index][0], after: snapshots[index][1]},
            ...(phase.mode === "failures" ? {failureCases: FAILURE_CASES.map(name => ({name, rejected: true, before: original, after: original,
                keychainWrites: 0, preferenceWrites: 0}))} : {})})),
    };
}

test("complete historical-state, reopen, restore, and failure evidence passes", () => {
    const audit = auditUpgradeResult(reportFixture(), policy, context);
    assert.equal(audit.ok, true, audit.issues.join("\n"));
    assert.equal(audit.phaseCount, 6);
    assert.deepEqual(audit.counts, {total: 10, passed: 10, failed: 0, skipped: 0});
});

for (const [name, mutate] of [
    ["incomplete phases", value => value.phases.pop()],
    ["reordered phases", value => value.phases.reverse()],
    ["duplicate process", value => { value.phases[1].processID = value.phases[0].processID; }],
    ["producer process reused", value => { value.phases[0].processID = value.provenance.producerProcessID; }],
    ["missing check", value => value.phases[0].checks.pop()],
    ["duplicate check", value => { value.phases[0].checks[1] = value.phases[0].checks[0]; }],
    ["missing signature", value => { value.phases[0].counts.approvedSignatures = 3; }],
    ["network request", value => { value.phases[4].networkAttempts = 1; }],
    ["verification write", value => { value.phases[0].keychainWrites = 1; }],
    ["unbound source", value => { value.sourceIdentity.source.sha256 = hash("8"); }],
    ["different release", value => { value.baseline = {...BASELINE, buildVersion: "148"}; }],
    ["different archive", value => { value.provenance.archiveSHA256 = hash("8"); }],
    ["missing Git proof", value => { delete value.provenance.commitTreeProofVerified; }],
    ["live Keychain symbol", value => { value.provenance.undefinedSecurityStorageSymbols = ["_SecItemAdd"]; }],
    ["malformed symbol audit", value => { value.provenance.undefinedSecurityStorageSymbols = ""; }],
    ["failed symbol audit", value => { value.provenance.undefinedSymbolsAuditExitCode = 1; }],
    ["missing compiler provenance", value => { value.provenance.commands = []; }],
    ["invalid command log path", value => { value.provenance.commands[0].log = "../01-fixture.log"; }],
    ["missing command log size", value => { delete value.provenance.commands[0].logBytes; }],
    ["changed original fixture", value => { value.fixtureAfter = pair("1", "2"); }],
    ["rewritten initial state", value => { value.phases[0].storage = {before: pair("1", "2"), after: pair("1", "2")}; }],
    ["unpersisted mutation", value => { value.phases[1].keychainWrites = 0; }],
    ["different reopen state", value => { value.phases[2].storage = {before: pair("1", "2"), after: pair("1", "2")}; }],
    ["nonempty restore destination", value => { value.phases[3].storage.before = pair("1", "2"); }],
    ["missing negative case", value => value.phases[5].failureCases.pop()],
    ["negative case changed data", value => { value.phases[5].failureCases[0].after = pair("1", "2"); }],
    ["negative case succeeded", value => { value.phases[5].failureCases[0].rejected = false; }],
]) {
    test(`upgrade auditor rejects ${name}`, () => {
        const report = structuredClone(reportFixture()); mutate(report);
        assert.equal(auditUpgradeResult(report, policy, context).ok, false);
    });
}

test("missing, partial, and wrong-configuration reports cannot pass", () => {
    for (const value of [null, {}, {version: 1}, {...reportFixture(), status: "running"}]) {
        assert.equal(auditUpgradeResult(value, policy, context).ok, false);
    }
    assert.equal(auditUpgradeResult(reportFixture(), {...policy, configuration: "Release"}, context).ok, false);
    assert.equal(auditUpgradeResult(reportFixture(), policy, {...context, runId: "another-run"}).ok, false);
    assert.equal(auditConsumerReport(null, PHASES[0], pair("a", "b")).ok, false);
    assert.match(auditUpgradeResult({version: 1, status: "failed", error: "Historical compiler failed"}, policy, context).issues[0], /Historical compiler failed/);
    assert.equal(auditResults([{id: "upgrade.debug", status: "passed", upgradeAudit: policy}]).status, "failed");
});

test("producer symbol audit rejects all Security storage entry points", () => {
    assert.deepEqual(assertIsolatedProducerSymbols("_SecRandomCopyBytes\n_swift_release\n"), []);
    for (const symbol of ["_SecItemCopyMatching", "_SecItemAdd", "_SecItemUpdate", "_SecItemDelete", "SecItemCopyMatching", "__SecItemUnknown"]) {
        assert.throws(() => assertIsolatedProducerSymbols(`_swift_release\n ${symbol}\n`), /Keychain/);
    }
    assert.throws(() => assertIsolatedProducerSymbols(null));
});

test("upgrade arguments accept only bounded configuration and VM-owned paths", () => {
    const args = ["--configuration", "Release", "--failure-dir", "/fixture/results with spaces", "--scratch-dir", "/fixture/scratch"];
    assert.equal(parseOptions(args).configuration, "Release");
    for (const invalid of [[], [...args, "--configuration", "Debug"], [...args, "--worker", "/bin/sh"],
        ["--configuration", "Debug", "--failure-dir", "relative", "--scratch-dir", "/scratch"],
        ["--configuration", "Debug", "--failure-dir", "/same", "--scratch-dir", "/same"]]) { assert.throws(() => parseOptions(invalid)); }
});

const job = payload => ({version: 1, runId: context.runId, vmId: "fixture-vm", kind: "run", profile: "all",
    source: {sha256: context.sourceSHA256, commit: "c".repeat(40)},
    bootstrapTools: Object.fromEntries(BOOTSTRAP_TOOL_NAMES.map(name => [name, hash("1")])),
    payload: {stages: [], onlyTesting: [], ...payload}});

test("full and selected manifests require both upgrade audits without Safari or signing prerequisites", () => {
    for (const payload of [{}, {stages: ["upgrade"]}]) {
        const manifest = createManifest(job(payload));
        const phases = manifest.filter(stage => stage.group === "upgrade");
        assert.deepEqual(phases.map(stage => stage.id), ["upgrade.debug", "upgrade.release"]);
        for (const phase of phases) {
            assert.deepEqual(phase.upgradeAudit.baseline, BASELINE);
            assert.equal(phase.upgradeAudit.sourceSHA256, context.sourceSHA256);
            assert.ok(phase.failureDirectory && phase.scratchDirectory);
            assert.ok(!phase.requirements.includes("signing") && !phase.requirements.includes("proofKey") && !phase.requirements.includes("safariAutomation"));
        }
        assert.ok(pendingStageResults(manifest).filter(stage => stage.upgradeAudit).length === 2);
    }
    assert.deepEqual(createManifest(job({stages: ["upgrade"], configuration: "Release"})).filter(stage => stage.group === "upgrade").map(stage => stage.id), ["upgrade.release"]);
});

test("upgrade log failures retain the intended bytes and the original command failure", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-log-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const report = {status: "running", provenance: {commands: []}};
    const argv = ["fixture", "--build"];
    const output = "Compiler ✓\n";
    let checkpoint;
    await assert.rejects(recordUpgradeCommand(root, report, {
        argv, label: "Build fixture", result: {pid: 10, status: 0, stdout: output},
    }, async (path, contents) => {
        checkpoint = JSON.parse(readFileSync(join(root, "upgrade-report.json"), "utf8"));
        await writeFile(path, contents);
        throw new Error("EIO during close");
    }), /01-build-fixture\.log: EIO during close/);
    const entry = {argv, processID: 10, exitCode: 0, log: "01-build-fixture.log", logBytes: Buffer.byteLength(output)};
    assert.deepEqual(checkpoint.provenance.commands, [{...entry, logPending: true}]);
    await assert.rejects(verifyUpgradeArtifacts(root, checkpoint), /01-build-fixture\.log did not finish writing/);
    assert.deepEqual(report.provenance.commands[0], {...entry, logError: "EIO during close"});

    await assert.rejects(recordUpgradeCommand(root, report, {
        argv, label: "Fail fixture", result: {pid: 11, status: 65},
    }, async () => { throw new Error("ENOSPC"); }), /Fail fixture failed: 65/);
    assert.deepEqual(report.provenance.commands[1], {
        argv, processID: 11, exitCode: 65, log: "02-fail-fixture.log", logBytes: 0, logError: "ENOSPC",
    });
});

test("a completed upgrade log clears its pending checkpoint before the next command", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-completed-log-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const report = {status: "running", provenance: {commands: []}};
    await recordUpgradeCommand(root, report, {argv: ["fixture"], label: "Build", result: {pid: 10, status: 0, stdout: "✓"}});
    const checkpoint = JSON.parse(readFileSync(join(root, "upgrade-report.json"), "utf8"));
    assert.deepEqual(checkpoint, report);
    await verifyUpgradeArtifacts(root, checkpoint);
    const exited = await auditUpgradeEvidence(root, checkpoint, policy, context);
    assert.equal(exited.incompleteArtifacts, true);
    assert.match(exited.issues.at(-1), /without publishing its final report/);
});

test("an interrupted archive manifest write leaves an incomplete checkpoint until publication succeeds", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-archive-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const report = {status: "running", provenance: {commands: [], manifestSHA256: createHash("sha256").update("{}").digest("hex")}};
    const checkpoint = () => JSON.parse(readFileSync(join(root, "upgrade-report.json"), "utf8"));
    await publishUpgradeArtifact(root, report, "archive-manifest.json", async path => {
        await assert.rejects(verifyUpgradeArtifacts(root, checkpoint()), /archive-manifest\.json/);
        await writeFile(path, "{}");
    });
    assert.deepEqual(checkpoint(), report);
    await verifyUpgradeArtifacts(root, checkpoint());
    await rm(join(root, "archive-manifest.json"));
    await assert.rejects(verifyUpgradeArtifacts(root, checkpoint()), /archive-manifest\.json/);
});

test("failed provenance publication fails the report and preserves the original verification outcome", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-provenance-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    for (const primary of [undefined, "Historical compiler failed"]) {
        const report = reportFixture();
        if (primary) { report.status = "failed"; report.error = primary; }
        else { report.audit = auditUpgradeResult(report, policy, context); }
        await assert.rejects(publishUpgradeArtifact(root, report, "provenance.json",
            async () => { throw new Error("EIO during rename"); }), /EIO during rename/);
        const saved = JSON.parse(readFileSync(join(root, "upgrade-report.json"), "utf8"));
        assert.equal(saved.status, "failed");
        assert.equal(saved.error, primary);
        assert.equal(saved.incompleteArtifacts, true);
        await assert.rejects(verifyUpgradeArtifacts(root, saved), /provenance\.json.*EIO/);
        const audit = await auditUpgradeEvidence(root, saved, policy, context);
        assert.equal(audit.ok, false);
        assert.equal(audit.incompleteArtifacts, true);
        assert.match(audit.issues.at(-1), /provenance\.json.*EIO/);
        if (primary) { assert.match(audit.issues[0], /Historical compiler failed/); }
        else { assert.equal(audit.counts.passed, 10); }
    }
});

test("failure publishing the final upgrade report leaves an incomplete checkpoint", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-checkpoint-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const report = reportFixture();
    report.audit = auditUpgradeResult(report, policy, context);
    const publish = async (path, value) => {
        if (value.status === "passed") { throw new Error("ENOSPC"); }
        await atomicJSON(path, value);
    };
    await assert.rejects(publishUpgradeArtifact(root, report, "provenance.json", path => atomicJSON(path, report.provenance), publish), /ENOSPC/);
    const saved = JSON.parse(readFileSync(join(root, "upgrade-report.json"), "utf8"));
    assert.equal(saved.status, "failed");
    await assert.rejects(verifyUpgradeArtifacts(root, saved), /upgrade-report\.json did not finish/);
    const audit = await auditUpgradeEvidence(root, saved, policy, context);
    assert.equal(audit.ok, false);
    assert.equal(audit.incompleteArtifacts, true);
    assert.equal(audit.counts.passed, 10);
});

test("guest distinguishes missing and truncated upgrade evidence from complete command failures", async t => {
    const root = await realpath(await mkdtemp(join(tmpdir(), "wallet-upgrade-stage-")));
    t.after(() => rm(root, {recursive: true, force: true}));
    const stage = {id: "upgrade.debug", group: "upgrade", command: "fixture", args: [], cwd: ".", dependencies: [], requirements: [],
        upgradeAudit: policy, timeoutSeconds: 60};
    const directory = join(root, "failures", stage.id);
    await mkdir(directory, {recursive: true});
    const path = join(directory, "upgrade-report.json");
    const run = async (code = 0, interruption = {}) => {
        const [result] = await executeStages([stage], {workspace: root, artifacts: root, preflight: {checks: {}, destinations: {}},
            runId: context.runId, writeJSON: atomicJSON, hashFile,
            execute: async () => ({code, signal: null, timedOut: false, cancelled: false, output: "", ...interruption})});
        return result;
    };
    assert.equal((await run()).incompleteArtifacts, true);
    await writeFile(path, "{");
    const malformed = await run();
    assert.equal(malformed.incompleteArtifacts, true);
    assert.match(malformed.artifactError, /upgrade-report\.json/);

    const report = reportFixture();
    for (const [index, command] of report.provenance.commands.entries()) {
        await writeFile(join(directory, command.log), commandOutput(index));
    }
    const manifest = join(directory, "archive-manifest.json");
    await atomicJSON(manifest, {version: 1});
    report.provenance.manifestSHA256 = await hashFile(manifest);
    await publishUpgradeArtifact(directory, report, "provenance.json", output => atomicJSON(output, report.provenance));
    const passed = await run();
    assert.equal(passed.status, "passed");
    assert.equal(passed.audit.ok, true);
    assert.equal(passed.incompleteArtifacts, undefined);
    await assert.rejects(verifyUpgradeArtifacts(directory, {...report, provenanceSHA256: undefined}), /provenance\.json/);
    for (const name of ["archive-manifest.json", "provenance.json"]) {
        const file = join(directory, name);
        const bytes = readFileSync(file);
        await rm(file);
        const missing = await run();
        assert.equal(missing.status, "failed");
        assert.equal(missing.incompleteArtifacts, true);
        assert.deepEqual(missing.audit.counts, passed.audit.counts);
        assert.ok(missing.reason.some(issue => issue.includes(name)));
        await writeFile(file, Buffer.alloc(bytes.length));
        const changed = await run(null, {cancelled: true});
        assert.equal(changed.status, "cancelled");
        assert.equal(changed.incompleteArtifacts, true);
        assert.ok(changed.artifactError.includes(name));
        await writeFile(file, bytes);
    }
    report.provenance.commands[1].logError = "EIO during close";
    await atomicJSON(path, report);
    const closeFailure = await run();
    assert.equal(closeFailure.status, "failed");
    assert.equal(closeFailure.incompleteArtifacts, true);
    assert.deepEqual(closeFailure.audit.counts, passed.audit.counts);
    assert.ok(closeFailure.reason.some(issue => issue.includes("02-fixture.log: EIO during close")));
    await atomicJSON(path, {...report, status: "failed", error: "Compiler failed"});
    const bothFailed = await run(1);
    assert.equal(bothFailed.incompleteArtifacts, true);
    assert.match(bothFailed.reason[0], /Compiler failed/);
    assert.match(bothFailed.reason[1], /EIO during close/);
    const interrupted = await run(null, {cancelled: true});
    assert.equal(interrupted.status, "cancelled");
    assert.equal(interrupted.incompleteArtifacts, true);
    assert.match(interrupted.artifactError, /02-fixture\.log: EIO during close/);
    delete report.provenance.commands[1].logError;
    await atomicJSON(path, report);
    const log = join(directory, report.provenance.commands[1].log);
    await writeFile(log, commandOutput(1).trimEnd());
    const truncated = await run();
    assert.equal(truncated.status, "failed");
    assert.equal(truncated.incompleteArtifacts, true);
    assert.ok(truncated.reason.some(issue => issue.includes("02-fixture.log")));
    assert.deepEqual(truncated.audit.counts, passed.audit.counts);
    const timedOut = await run(null, {timedOut: true});
    assert.equal(timedOut.status, "failed");
    assert.equal(timedOut.reason, "Timed out after 60s");
    assert.equal(timedOut.incompleteArtifacts, true);
    assert.match(timedOut.artifactError, /02-fixture\.log/);

    await writeFile(log, commandOutput(1));
    const cancelled = await run(null, {cancelled: true});
    assert.equal(cancelled.status, "cancelled");
    assert.equal(cancelled.incompleteArtifacts, undefined);
    assert.equal(cancelled.audit, undefined);
    await atomicJSON(path, {...report, status: "failed", error: "Historical compiler failed"});
    const failed = await run(1);
    assert.equal(failed.status, "failed");
    assert.equal(failed.incompleteArtifacts, undefined);
    await rm(join(directory, report.provenance.commands[0].log));
    const missing = await run(1);
    assert.equal(missing.incompleteArtifacts, true);
    assert.match(missing.reason[0], /Historical compiler failed/);
    assert.ok(missing.reason.some(issue => issue.includes("01-fixture.log")));
});

function routingFixture(operation) {
    const root = mkdtempSync(join(tmpdir(), "wallet-upgrade-routing-"));
    try {
        const scripts = join(root, "Scripts");
        mkdirSync(join(scripts, "vm"), {recursive: true});
        const wrapper = join(scripts, "check_wallet_upgrade.sh");
        writeFileSync(wrapper, readFileSync(new URL("../../check_wallet_upgrade.sh", import.meta.url)));
        writeFileSync(join(scripts, "vm/guest_session.sh"), 'test_vm_is_virtual_mac() { [ "$FIXTURE_ROLE" = guest ]; }\ntest_vm_require_guest_session() { return 1; }\n');
        const runner = join(scripts, "test_vm.sh");
        writeFileSync(runner, '#!/bin/sh\nprintf "%s\\0" "$@"\nexit 27\n');
        chmodSync(runner, 0o755);
        operation((args = [], changes = {}) => spawnSync("/bin/sh", [wrapper, ...args], {encoding: "utf8", timeout: 10000,
            env: {PATH: "/usr/bin:/bin", FIXTURE_ROLE: "host", ...changes}}));
    } finally { rmSync(root, {recursive: true, force: true}); }
}

test("host wrapper routes to the VM and unverified guests cannot execute native work", () => routingFixture(run => {
    const result = run([], {UPGRADE_CONFIGURATION: "Release"});
    assert.equal(result.status, 27);
    assert.deepEqual(result.stdout.split("\0").filter(Boolean), ["run", "all", "--stage", "upgrade", "--configuration", "Release"]);
    assert.equal(run([], {FIXTURE_ROLE: "guest"}).status, 2);
    assert.equal(run(["--scratch-dir", "/tmp/override"]).status, 2);
}));

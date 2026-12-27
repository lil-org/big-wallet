import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {mkdir, mkdtemp, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import test from "node:test";
import {RunArtifactError, captureRunArtifacts, requiredRunArtifacts, verifiedRunArtifacts} from "../test_discovery.mjs";

function safariProducts(id, log) {
    return JSON.stringify({registration: {status: "collected", artifact: `${id}.safari-registration-registered.log`, bytes: Buffer.byteLength(log)}});
}

async function writeSafariFiles(directory, files, id, overrides = {}) {
    const contents = {[`${id}.safari-products.json`]: safariProducts(id, ""), ...overrides};
    const evidenceFiles = {};
    for (const kind of ["evidence", "native"]) {
        const name = `${id}.safari-${kind}.json`;
        contents[name] ??= "[]";
        evidenceFiles[kind] = {bytes: Buffer.byteLength(contents[name]), sha256: createHash("sha256").update(contents[name]).digest("hex")};
    }
    contents[`${id}.safari.json`] = JSON.stringify({evidenceFiles});
    const sizes = {};
    for (const name of files) {
        const data = contents[name] ?? (name.endsWith(".log") ? "" : "{}");
        await writeFile(join(directory, name), data);
        sizes[name] = Buffer.byteLength(data);
    }
    return sizes;
}

function nativeFixture(platform = "macos") {
    const stages = [
        {id: "build-fixture"},
        {id: "discover.fixture", dependencies: ["build-fixture"], nativeDiscovery: {executionID: "test.fixture"}},
        {id: "test.fixture", nativeAudit: {kind: "safari", platform, signing: "local"}, discoveryStage: "discover.fixture"},
    ];
    const report = {status: "passed", stages: stages.map(stage => ({...stage, status: "passed", log: `${stage.id}.log`}))};
    report.stages[1].discovery = {
        artifact: "discover.fixture.discovery.json", log: "discover.fixture.log",
        build: {artifact: "build-fixture.log"}, roots: {artifact: "discover.fixture.discovery.roots.json"},
        metadata: {artifact: "discover.fixture.discovery.products.json"},
        plan: {artifact: "discover.fixture.discovery.xctestrun", decodedArtifact: "discover.fixture.discovery.plan.json"},
    };
    for (const record of report.stages.slice(1)) {
        record.simulatorPreparation = {artifact: `${record.id}.simulators.json`, status: "passed",
            steps: [{log: `${record.id}.simulator-1-list.log`}]};
    }
    Object.assign(report.stages[2], {resultBundle: "test.fixture.xcresult", resultBundleInventorySHA256: "a".repeat(64),
        safariEvidence: "test.fixture.safari.json"});
    return {stages, report};
}

test("the shared inventory retains discovery identity, results, simulator logs and the audited bundle", () => {
    const {stages, report} = nativeFixture();
    assert.deepEqual(requiredRunArtifacts(stages, report), {
        files: ["resolved-plan.json", "build-fixture.log", "discover.fixture.log",
            "discover.fixture.discovery.json", "discover.fixture.discovery.roots.json", "discover.fixture.discovery.products.json",
            "discover.fixture.discovery.xctestrun", "discover.fixture.discovery.plan.json", "discover.fixture.simulators.json",
            "discover.fixture.simulator-1-list.log", "test.fixture.log", "test.fixture.summary.json", "test.fixture.tests.json",
            "test.fixture.safari.json", "test.fixture.safari-evidence.json", "test.fixture.safari-native.json",
            "test.fixture.safari-finalization.json", "test.fixture.safari-products.json", "test.fixture.safari-run.json",
            "test.fixture.safari-registration-registered.log", "test.fixture.safari-code-signing-before-tests.json",
            "test.fixture.simulators.json", "test.fixture.simulator-1-list.log"].sort(),
        directories: {"test.fixture.xcresult": "a".repeat(64)},
    });
});

test("iOS Safari and build-only stages do not require macOS diagnostics", () => {
    const {stages, report} = nativeFixture("ios");
    const {files} = requiredRunArtifacts(stages, report);
    assert.ok(files.includes("test.fixture.safari-native.json"));
    assert.ok(!files.some(name => /\.safari-(registration-|code-signing-|preparation-)/.test(name)));
    assert.deepEqual(files.filter(name => name.startsWith("build-fixture.")), ["build-fixture.log"]);
});

test("a failed stage retains the files it produced without requiring a complete bundle", async t => {
    const directory = await mkdtemp(join(tmpdir(), "wallet-failed-artifacts-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {status: "failed", stages: [{id: "test.fixture", status: "failed"}]};
    const partialBundle = join(directory, "test.fixture.xcresult", "Data");
    const replay = join(directory, "failures", "test.fixture", "replay.json");
    await mkdir(partialBundle, {recursive: true});
    await mkdir(join(directory, "failures", "test.fixture"), {recursive: true});
    await writeFile(join(directory, "resolved-plan.json"), "[]");
    await writeFile(join(directory, "test.fixture.log"), "");
    await writeFile(join(partialBundle, "data.fixture"), "partial");
    await writeFile(replay, "{}");
    Object.assign(report, await captureRunArtifacts([], report, directory));
    assert.deepEqual(report.artifactFileSizes, {"resolved-plan.json": 2});
    assert.match(report.diagnosticInventorySHA256, /^[a-f0-9]{64}$/);
    for (const name of ["result.json", "planned-result.json", "provisioning.log", "guest-result-after-stop.json"]) {
        await writeFile(join(directory, name), "{}");
    }
    const verify = () => verifiedRunArtifacts([], report, directory);
    await verify();
    await writeFile(join(partialBundle, "data.fixture"), "p");
    await assert.rejects(verify(), RunArtifactError);
    await writeFile(join(partialBundle, "data.fixture"), "partial");
    await verify();
    await rm(replay);
    await assert.rejects(verify(), RunArtifactError);
});

test("Safari registration must match the product report before inventory and after export", async t => {
    const {stages, report} = nativeFixture();
    const directory = await mkdtemp(join(tmpdir(), "wallet-safari-registration-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const {files} = requiredRunArtifacts(stages, report);
    await writeSafariFiles(directory, files, "test.fixture");
    const products = join(directory, "test.fixture.safari-products.json");
    const log = join(directory, "test.fixture.safari-registration-registered.log");
    const output = "Registered ✓\n";
    await writeFile(products, safariProducts("test.fixture", output));
    const capture = () => captureRunArtifacts(stages, report, directory);
    await assert.rejects(capture(), /size changed: test\.fixture\.safari-registration-registered\.log/);
    await writeFile(log, output);
    report.stages[2].audit = {safariLog: {ok: true, bytesScanned: 0}};
    Object.assign(report, await capture());
    await writeFile(join(directory, "planned-result.json"), "{}");
    await verifiedRunArtifacts(stages, report, directory);
    await writeFile(log, output.trimEnd());
    await assert.rejects(verifiedRunArtifacts(stages, report, directory), /Safari diagnostic size changed/);
    await writeFile(products, safariProducts("other.stage", output.trimEnd()));
    await assert.rejects(capture(), /Invalid Safari diagnostic reference/);
});

test("Safari evidence arrays must match the serialized JSON before inventory and after export", async t => {
    const {stages, report} = nativeFixture();
    const directory = await mkdtemp(join(tmpdir(), "wallet-safari-arrays-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const {files} = requiredRunArtifacts(stages, report);
    await writeSafariFiles(directory, files, "test.fixture");
    report.stages[2].audit = {safariLog: {ok: true, bytesScanned: 0}};
    Object.assign(report, await captureRunArtifacts(stages, report, directory));
    await writeFile(join(directory, "planned-result.json"), "{}");
    for (const kind of ["evidence", "native"]) {
        const name = `test.fixture.safari-${kind}.json`;
        const mismatch = error => error instanceof RunArtifactError && error.message.includes(name);
        for (const invalid of ["[", "[{"]) {
            await writeFile(join(directory, name), invalid);
            await assert.rejects(captureRunArtifacts(stages, report, directory), mismatch);
            await assert.rejects(verifiedRunArtifacts(stages, report, directory), mismatch);
        }
        await writeFile(join(directory, name), "[]");
    }
    await writeFile(join(directory, "test.fixture.safari-run.json"), "{");
    await assert.rejects(captureRunArtifacts(stages, report, directory), /safari-run\.json/);
    await writeFile(join(directory, "test.fixture.safari-run.json"), "{}");
    await writeFile(join(directory, "test.fixture.safari.json"), "{}");
    await assert.rejects(captureRunArtifacts(stages, report, directory), /browser ledger/);
    await writeSafariFiles(directory, files, "test.fixture", {
        "test.fixture.safari-native.json": JSON.stringify([{events: "x".repeat(16 * 1024 * 1024)}]),
    });
    Object.assign(report, await captureRunArtifacts(stages, report, directory));
    await verifiedRunArtifacts(stages, report, directory);
});

test("failed Safari stages require all declared finalization diagnostics even with no passing stages", async t => {
    const directory = await mkdtemp(join(tmpdir(), "wallet-safari-failure-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {status: "failed", stages: [{id: "safari.macos.debug", status: "failed", nativeAudit: {kind: "safari", platform: "macos"}}]};
    const prefix = "safari.macos.debug.safari-";
    const finalization = join(directory, prefix + "finalization.json");
    const capture = () => captureRunArtifacts([], report, directory);
    await writeFile(join(directory, "resolved-plan.json"), "[]");
    await capture();
    await writeFile(finalization, JSON.stringify({codeSigning: {status: "unavailable", reason: "No verified products"}}));
    await capture();
    const references = {
        diagnostics: {status: "incomplete", artifact: prefix + "diagnostics.log", bytes: 3},
        registration: {status: "collected", artifact: prefix + "registration-failure.log", bytes: 0},
        codeSigning: {status: "collected", artifact: prefix + "code-signing-failure.json", bytes: 2},
    };
    for (const [kind, reference] of Object.entries(references)) {
        await writeFile(finalization, JSON.stringify({[kind]: reference}));
        await assert.rejects(capture(), error => error instanceof RunArtifactError && error.message.includes(reference.artifact));
        await writeFile(join(directory, reference.artifact), kind === "codeSigning" ? "{}" : "x".repeat(reference.bytes));
    }
    await writeFile(finalization, JSON.stringify(references));
    await capture();
    await writeFile(join(directory, references.diagnostics.artifact), "xx");
    await assert.rejects(capture(), /Safari diagnostic size changed/);
    await writeFile(finalization, JSON.stringify({diagnostics: {...references.diagnostics, bytes: "2"}}));
    await assert.rejects(capture(), /Invalid Safari diagnostic reference/);
    await writeFile(finalization, "{");
    await assert.rejects(capture(), RunArtifactError);
});

test("Safari persistence failures require retention even without diagnostic references", async t => {
    const directory = await mkdtemp(join(tmpdir(), "wallet-safari-persistence-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const id = "safari.macos.debug";
    const report = {status: "failed", stages: [{id, status: "failed", nativeAudit: {kind: "safari", platform: "macos"}}]};
    const finalization = join(directory, `${id}.safari-finalization.json`);
    const capture = () => captureRunArtifacts([], report, directory);
    const verify = () => verifiedRunArtifacts([], report, directory);
    await writeFile(join(directory, "resolved-plan.json"), "[]");
    await writeFile(join(directory, "planned-result.json"), "{}");
    await writeFile(join(directory, `${id}.safari-diagnostics.log`), "partial");
    const save = operation => writeFile(finalization, JSON.stringify({status: "failed", failures: [{operation, error: "I/O error"}]}));
    await save("extension-deregistration");
    Object.assign(report, await capture());
    await verify();
    for (const operation of ["diagnostics", "registration-diagnostics", "code-signing-diagnostics",
        "descriptor", "partial-evidence", "partial-persistence", "cleanup-persistence",
        "products", "preparation-progress", "activation", "ledger", "evidence", "native"]) {
        await save(operation);
        const failed = error => error instanceof RunArtifactError && error.message.includes(id) && error.message.includes(operation);
        await assert.rejects(capture(), failed);
        await assert.rejects(verify(), failed);
    }
});

test("cancelled iOS Safari runs check emitted diagnostics without requiring macOS registration", async t => {
    const directory = await mkdtemp(join(tmpdir(), "wallet-safari-cancelled-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const report = {status: "cancelled", stages: [{id: "safari.ios.debug", status: "cancelled", nativeAudit: {kind: "safari", platform: "ios"}}]};
    await writeFile(join(directory, "resolved-plan.json"), "[]");
    await writeFile(join(directory, "safari.ios.debug.safari-products.json"), "{}");
    const artifact = "safari.ios.debug.safari-diagnostics.log";
    await writeFile(join(directory, "safari.ios.debug.safari-finalization.json"), JSON.stringify({diagnostics: {artifact, bytes: 0}}));
    await assert.rejects(captureRunArtifacts([], report, directory), /safari-diagnostics\.log/);
    await writeFile(join(directory, artifact), "");
    await captureRunArtifacts([], report, directory);
});

test("Safari preparation requires refresh and progress files even when the guest inventory omits them", async t => {
    const directory = await mkdtemp(join(tmpdir(), "wallet-preparation-artifacts-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const stages = [{id: "prepare", preparationResult: true}];
    const report = {status: "passed", stages: [{id: "prepare", log: "prepare.log", preparationResult: "prepare.safari-preparation.json",
        simulatorPreparation: {artifact: "prepare.simulators.json", status: "passed", steps: []}}]};
    const {files} = requiredRunArtifacts(stages, report);
    await writeSafariFiles(directory, files, "prepare");
    await writeFile(join(directory, "planned-result.json"), "{}");
    Object.assign(report, await captureRunArtifacts(stages, report, directory));
    await verifiedRunArtifacts(stages, report, directory);
    for (const name of ["prepare.safari-registration-refreshed.log", "prepare.safari-preparation-progress.json"]) {
        const changed = structuredClone(report);
        delete changed.artifactFileSizes[name];
        await assert.rejects(verifiedRunArtifacts(stages, changed, directory), RunArtifactError);
    }
});

test("the guest records exact byte counts for every required file and the host adds its own plan", async t => {
    const {stages, report} = nativeFixture();
    const directory = await mkdtemp(join(tmpdir(), "wallet-run-artifacts-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const {files, directories} = requiredRunArtifacts(stages, report);
    const sizes = await writeSafariFiles(directory, files, "test.fixture", {"test.fixture.log": "Passed ✓\n"});
    report.stages[2].audit = {safariLog: {ok: true, bytesScanned: sizes["test.fixture.log"]}};
    Object.assign(report, await captureRunArtifacts(stages, report, directory));
    assert.deepEqual(report.artifactFileSizes, sizes);
    await writeFile(join(directory, "planned-result.json"), "{}");
    assert.deepEqual(await verifiedRunArtifacts(stages, report, directory), {files: {"planned-result.json": 2, ...sizes}, directories});
    for (const change of [
        sizes => { delete sizes["test.fixture.safari.json"]; },
        sizes => { delete sizes["test.fixture.safari-native.json"]; },
        sizes => { delete sizes["test.fixture.safari-registration-registered.log"]; },
        sizes => { delete sizes["test.fixture.safari-code-signing-before-tests.json"]; },
        sizes => { sizes["test.fixture.safari-activation.json"] = 2; },
        sizes => { sizes["unexpected.log"] = 0; },
        sizes => { sizes["test.fixture.safari.json"] = 0; },
        sizes => { sizes["test.fixture.log"] = 0; },
        sizes => { sizes["build-fixture.log"] = -1; },
        sizes => { sizes["build-fixture.log"] = "0"; },
    ]) {
        const changed = structuredClone(report);
        change(changed.artifactFileSizes);
        await assert.rejects(verifiedRunArtifacts(stages, changed, directory), RunArtifactError);
    }

    stages[2].nativeAudit.activationMode = "interactive";
    const refresh = "test.fixture.safari-registration-refreshed.log";
    const activation = "test.fixture.safari-activation.json";
    await writeFile(join(directory, refresh), "");
    await writeFile(join(directory, activation), "{}");
    Object.assign(report, await captureRunArtifacts(stages, report, directory));
    const inventory = await verifiedRunArtifacts(stages, report, directory);
    assert.equal(inventory.files[refresh], 0);
    assert.equal(inventory.files[activation], 2);
});

test("missing discovery roots and product metadata cannot disappear from the inventory", () => {
    for (const key of ["roots", "metadata", "plan", "build"]) {
        const {stages, report} = nativeFixture();
        delete report.stages[1].discovery[key];
        assert.throws(() => requiredRunArtifacts(stages, report), /discovery evidence/);
    }
});

test("the inventory rejects substituted artifacts and incomplete simulator or bundle evidence", () => {
    for (const change of [
        record => { record.log = "another.log"; },
        record => { record.safariEvidence = "../safari.json"; },
        record => { record.resultBundle = "another.xcresult"; },
        record => { delete record.resultBundleInventorySHA256; },
        record => { record.simulatorPreparation.status = "failed"; },
        record => { record.simulatorPreparation.steps[0].log = "../simulator.log"; },
    ]) {
        const {stages, report} = nativeFixture();
        change(report.stages[2]);
        assert.throws(() => requiredRunArtifacts(stages, report), /artifact reference|result bundle|simulator/);
    }
});

test("specialized audits retain their complete evidence directories and preparation receipts", () => {
    const stages = [
        {id: "approval", approvalAudit: {}}, {id: "upgrade", upgradeAudit: {}},
        {id: "parser", parserFuzzAudit: {}}, {id: "mutation", mutationAudit: {}},
        {id: "prepare", preparationResult: true},
    ];
    const report = {stages: [
        {id: "approval", log: "approval.log", approvalEvidence: "failures/approval/systematic-coverage.json"},
        {id: "upgrade", log: "upgrade.log", upgradeEvidence: "failures/upgrade/upgrade-report.json"},
        {id: "parser", log: "parser.log", parserFuzzEvidence: "failures/parser/parser-fuzz-report.json"},
        {id: "mutation", log: "mutation.log", mutationEvidence: "failures/mutation/mutation-report.json"},
        {id: "prepare", log: "prepare.log", preparationResult: "prepare.safari-preparation.json",
            simulatorPreparation: {artifact: "prepare.simulators.json", status: "passed", steps: []}},
    ]};
    for (const [index, record] of report.stages.slice(0, 4).entries()) { record.evidenceInventorySHA256 = String(index).repeat(64); }
    const inventory = requiredRunArtifacts(stages, report);
    assert.deepEqual(inventory.directories, {
        "failures/approval": "0".repeat(64), "failures/upgrade": "1".repeat(64),
        "failures/parser": "2".repeat(64), "failures/mutation": "3".repeat(64),
    });
    for (const name of ["failures/approval/systematic-coverage.json", "failures/upgrade/upgrade-report.json",
        "failures/parser/parser-fuzz-report.json", "failures/mutation/mutation-report.json", "prepare.safari-preparation.json",
        "prepare.safari.json", "prepare.safari-evidence.json", "prepare.safari-native.json", "prepare.safari-finalization.json",
        "prepare.safari-products.json", "prepare.safari-run.json", "prepare.safari-registration-registered.log",
        "prepare.safari-code-signing-before-tests.json", "prepare.safari-registration-refreshed.log",
        "prepare.safari-preparation-progress.json"]) {
        assert.ok(inventory.files.includes(name), name);
    }
    for (const digest of [undefined, "invalid"]) {
        const changed = structuredClone(report);
        changed.stages[2].evidenceInventorySHA256 = digest;
        assert.throws(() => requiredRunArtifacts(stages, changed), /Missing evidence directory inventory/);
    }
    delete report.stages[3].mutationEvidence;
    assert.throws(() => requiredRunArtifacts(stages, report), /artifact reference/);
});

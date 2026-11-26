import assert from "node:assert/strict";
import test from "node:test";
import {requiredRunArtifacts} from "../test_discovery.mjs";

function nativeFixture() {
    const stages = [
        {id: "build-fixture"},
        {id: "discover.fixture", dependencies: ["build-fixture"], nativeDiscovery: {executionID: "test.fixture"}},
        {id: "test.fixture", nativeAudit: {kind: "safari"}, discoveryStage: "discover.fixture"},
    ];
    const report = {stages: stages.map(stage => ({...stage, status: "passed", log: `${stage.id}.log`}))};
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
        files: ["planned-result.json", "resolved-plan.json", "build-fixture.log", "discover.fixture.log",
            "discover.fixture.discovery.json", "discover.fixture.discovery.roots.json", "discover.fixture.discovery.products.json",
            "discover.fixture.discovery.xctestrun", "discover.fixture.discovery.plan.json", "discover.fixture.simulators.json",
            "discover.fixture.simulator-1-list.log", "test.fixture.log", "test.fixture.summary.json", "test.fixture.tests.json",
            "test.fixture.safari.json", "test.fixture.simulators.json", "test.fixture.simulator-1-list.log"].sort(),
        bundles: {"test.fixture.xcresult": "a".repeat(64)}, directories: [],
    });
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
    const inventory = requiredRunArtifacts(stages, report);
    assert.deepEqual(inventory.directories, ["failures/approval", "failures/mutation", "failures/parser", "failures/upgrade"]);
    for (const name of ["failures/approval/systematic-coverage.json", "failures/upgrade/upgrade-report.json",
        "failures/parser/parser-fuzz-report.json", "failures/mutation/mutation-report.json", "prepare.safari-preparation.json"]) {
        assert.ok(inventory.files.includes(name), name);
    }
    delete report.stages[3].mutationEvidence;
    assert.throws(() => requiredRunArtifacts(stages, report), /artifact reference/);
});

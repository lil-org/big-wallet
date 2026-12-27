import {readFileSync} from "node:fs";
import {dirname, isAbsolute, join} from "node:path";
import {pathToFileURL} from "node:url";
import {isDeepStrictEqual} from "node:util";

const [manifestPath, artifacts, mode, ...extra] = process.argv.slice(2);
const partial = mode === "--partial";
if (!isAbsolute(manifestPath ?? "") || !isAbsolute(artifacts ?? "") || (mode !== undefined && !partial) || extra.length) {
    throw new Error("Expected absolute manifest and artifact paths and an optional --partial flag");
}
const {createManifest, stagePlan} = await import(pathToFileURL(manifestPath).href);
const {RunArtifactError, auditDiscoveryStages, passedRunStages, readArchivedJSON, verifiedRunArtifacts, verifyArchivedTestRuns} =
    await import(pathToFileURL(join(dirname(manifestPath), "test_discovery.mjs")).href);
const job = JSON.parse(readFileSync(0, "utf8"));
const report = JSON.parse(readFileSync(join(artifacts, "result.json"), "utf8"));
if (job.kind !== "run" || report.kind !== job.kind || report.runId !== job.runId || report.vmId !== job.vmId ||
    report.profile !== job.profile || report.source?.sha256 !== job.source.sha256) {
    throw new Error("The XCTest report does not belong to the requested job and source");
}
if (!report.finishedAt || !Array.isArray(report.stages) || !report.stages.length) {
    throw new Error("Expected a finished XCTest report with stages");
}
if (partial) {
    if (!["failed", "cancelled", "blocked"].includes(report.status) ||
        !report.stages.every(stage => ["passed", "failed", "cancelled", "blocked"].includes(stage?.status))) {
        throw new Error("Partial archive verification requires a nonpassing run with terminal stages");
    }
} else if (report.status !== "passed" || !report.stages.every(stage => stage?.status === "passed")) {
    throw new Error("A passing XCTest report requires every stage to have passed");
}
const manifest = createManifest(job);
try {
    if (report.incompleteArtifacts === true) { throw new RunArtifactError("Guest reported incomplete run artifacts"); }
    const planned = await readArchivedJSON(join(artifacts, "planned-result.json"));
    if (planned.origin !== "host-plan" || planned.runId !== job.runId || planned.vmId !== job.vmId ||
        !isDeepStrictEqual(planned.stages, stagePlan(manifest))) {
        throw new Error("Archived host plan does not match the requested run");
    }
    const audit = await auditDiscoveryStages(manifest, report.stages, {job, artifacts, requireFullSelection: !partial});
    if (audit.incompleteArtifacts) { throw new RunArtifactError(audit.issues.join("\n")); }
    if (!audit.ok) { throw new Error(audit.issues.join("\n")); }
    const passed = passedRunStages(audit.stages, report.stages);
    await verifyArchivedTestRuns(passed, report, artifacts);
    const expected = stagePlan(audit.stages);
    const resolved = await readArchivedJSON(join(artifacts, "resolved-plan.json"));
    if (JSON.stringify(expected) !== JSON.stringify(resolved)) { throw new Error("Archived resolved plan does not match independently resolved XCTest discovery"); }
    const inventory = await verifiedRunArtifacts(passed, report, artifacts);
    process.stdout.write(JSON.stringify({stages: stagePlan(passed), artifacts: inventory}) + "\n");
} catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = error instanceof RunArtifactError ? 2 : 1;
}

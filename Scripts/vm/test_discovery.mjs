import {createHash} from "node:crypto";
import {execFileSync} from "node:child_process";
import {constants} from "node:fs";
import {lstat, open, readdir, realpath, writeFile} from "node:fs/promises";
import {homedir} from "node:os";
import {basename, dirname, isAbsolute, join, resolve} from "node:path";
import {isDeepStrictEqual} from "node:util";
import {bindTestPlan} from "../security_mutations/products.mjs";
import {buildWorkspaceIdentity, captureDerivedDataRoots, captureProductInventory, discoveryProductsDirectory, recordedProductInventory} from "./test_products.mjs";
import {BUILD_VOLUME, EXCHANGE_PATH} from "./guest_bootstrap.mjs";
import {auditSanitizerLog, sanitizerPolicies, auditNativeResult, directoryInventory, resultBundleInventory} from "./result_audit.mjs";
import {commandForStage} from "./test_manifest.mjs";
import {APP_TEST_CLASS_PLATFORMS, APP_TEST_TARGETS, RUNTIME_TEST_TARGETS, isCompileOnlyTarget, matchesTestSelector} from "./test_policy.mjs";

const maximumBytes = 16 * 1024 * 1024;
const digest = bytes => createHash("sha256").update(bytes).digest("hex");

export {buildWorkspaceIdentity, discoveryProductsDirectory} from "./test_products.mjs";

export class RunArtifactError extends Error {}

export async function readArtifact(path, read = readDiscoveryFile) {
    try { return await read(path); }
    catch (error) {
        if (error.cancelled) { throw error; }
        throw new RunArtifactError(`${path}: ${error.message}`, {cause: error});
    }
}

export function readArchivedJSON(path) {
    return readArtifact(path, async file => JSON.parse(await readDiscoveryFile(file)));
}

export async function readTestEnumeration(path, policy) {
    const {value, sha256} = await readArtifact(path, async file => {
        const raw = await readDiscoveryFile(file);
        return {value: JSON.parse(raw), sha256: digest(raw)};
    });
    return {identifiers: parseTestEnumeration(value, policy), sha256};
}

export function parseTestEnumeration(value, {targets, testPlan, platform, runtime}) {
    if (!value || typeof value !== "object" || !Array.isArray(value.errors) || value.errors.length ||
        !Array.isArray(value.values) || value.values.length !== 1) { throw new Error("XCTest enumeration is missing, ambiguous, or reports errors"); }
    const suite = value.values[0];
    if (!suite || suite.testPlan !== testPlan || !Array.isArray(suite.enabledTests) || !suite.enabledTests.length ||
        suite.enabledTests.length > 20_000 || !Array.isArray(suite.disabledTests) || suite.disabledTests.length) {
        throw new Error("XCTest enumeration must describe one nonempty test plan without disabled tests");
    }
    const identifiers = [];
    const seen = new Set();
    const emptySuites = new Set();
    for (const test of suite.enabledTests) {
        if (!test || typeof test.identifier !== "string" || test.identifier.length > 1024 || Object.keys(test).join(",") !== "identifier") {
            throw new Error("Invalid enumerated XCTest entry");
        }
        const identifier = test.identifier.replace(/\(\)$/, "");
        const parts = identifier.split("/");
        if (parts.length === 2 && identifier === test.identifier && targets.includes(parts[0]) && /^[A-Za-z_]\w*$/.test(parts[1])) {
            if (emptySuites.has(identifier)) { throw new Error(`Duplicate empty XCTest suite: ${identifier}`); }
            emptySuites.add(identifier);
            continue;
        }
        if (parts.length !== 3 || !targets.includes(parts[0]) ||
            !/^[A-Za-z_]\w*$/.test(parts[1]) || !/^test[A-Za-z0-9_]+$/.test(parts[2]) || seen.has(identifier)) {
            throw new Error(`Unexpected or duplicate enumerated XCTest identifier: ${identifier}`);
        }
        seen.add(identifier);
        identifiers.push(identifier);
    }
    if ([...emptySuites].some(suite => identifiers.some(identifier => identifier.startsWith(`${suite}/`)))) {
        throw new Error("XCTest suite is listed as both empty and executable");
    }
    for (const target of targets) {
        if (!identifiers.some(identifier => identifier.startsWith(`${target}/`))) { throw new Error(`XCTest enumeration omits target: ${target}`); }
    }
    if (!runtime) {
        for (const [name, platforms] of Object.entries(APP_TEST_CLASS_PLATFORMS)) {
            if (platforms.includes(platform) && !identifiers.some(identifier => identifier.startsWith(`${APP_TEST_TARGETS[platform]}/${name}/`))) {
                throw new Error(`XCTest enumeration omits critical app suite: ${name}`);
            }
        }
    }
    return identifiers.sort();
}

export function validateDiscoveryPlan(plan, policy) {
    if (!Array.isArray(plan?.TestConfigurations) || plan.TestConfigurations.length !== 1 ||
        plan.TestConfigurations[0].IsEnabled !== true || !Array.isArray(plan.TestConfigurations[0].TestTargets) ||
        typeof plan.TestPlan?.Name !== "string" || !plan.TestPlan.Name || plan.TestPlan.Name.length > 256 ||
        plan.ContainerInfo?.SchemeName !== policy.scheme) { throw new Error("Unexpected XCTest discovery plan"); }
    const targets = plan.TestConfigurations[0].TestTargets;
    if (targets.length !== policy.targets.length || targets.some(target => !policy.targets.includes(target.BlueprintName)) ||
        new Set(targets.map(target => target.BlueprintName)).size !== targets.length) {
        throw new Error("XCTest discovery plan does not contain exactly its required targets");
    }
    for (const target of targets) {
        if (target.IsEnabled === false || target.IsSkipped === true ||
            [target.OnlyTestIdentifiers, target.SkipTestIdentifiers].some(value => value !== undefined && (!Array.isArray(value) || value.length))) {
            throw new Error("XCTest discovery plan contains hidden selection or disabled tests");
        }
        const runtimes = String(target.TestingEnvironmentVariables?.DYLD_INSERT_LIBRARIES ?? "").split(":")
            .map(library => basename(library)).filter(name => /^libclang_rt\.(asan|tsan)_[a-z0-9]+_dynamic\.dylib$/.test(name));
        const suffix = {macos: "osx", ios: "iossim", visionos: "xrossim"}[policy.platform];
        const expected = ["asan", "tsan"].includes(policy.kind) ? [`libclang_rt.${policy.kind}_${suffix}_dynamic.dylib`] : [];
        if (!isDeepStrictEqual(runtimes, expected)) {
            throw new Error("XCTest plan instrumentation does not match its discovery obligation");
        }
    }
    return plan.TestPlan.Name;
}

export function resolveTestSelection(identifiers, policy) {
    for (const selector of policy.mutationWitnesses ?? []) {
        if (!identifiers.includes(selector)) { throw new Error(`Missing runtime mutation witness: ${selector}`); }
    }
    for (const selector of policy.focus ?? []) {
        if (!identifiers.some(identifier => matchesTestSelector(identifier, selector))) {
            throw new Error(`Required ${policy.kind} test policy has no match: ${selector}`);
        }
    }
    const available = identifiers.filter(identifier => !policy.focus?.length || policy.focus.some(selector => matchesTestSelector(identifier, selector)));
    const selected = available.filter(identifier => !policy.selectors.length || policy.selectors.some(selector => matchesTestSelector(identifier, selector)));
    const matchedSelectors = policy.selectors.filter(selector => selected.some(identifier => matchesTestSelector(identifier, selector)));
    return {selected, matchedSelectors};
}

export function executionStage(discoveryStage, identifiers, evidence) {
    const policy = discoveryStage.nativeDiscovery;
    const {selected} = resolveTestSelection(identifiers, policy);
    if (!selected.length) { return null; }
    const {nativeDiscovery, releaseStages, ...stage} = discoveryStage;
    const nativeAudit = {configuration: policy.configuration, platform: policy.platform, kind: policy.kind,
        filtered: selected.length !== identifiers.length, requiredTests: selected, ...(policy.runtime ? {runtime: true} : {})};
    return {...stage, id: policy.executionID, dependencies: [discoveryStage.id], nativeAudit, resultBundle: true,
        discoveryStage: discoveryStage.id,
        args: ["test-without-building", "-xctestrun", evidence.plan.path, "-destination", `$destination:${policy.platform}`,
            "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
            ...(selected.length === identifiers.length ? [] : selected.map(name => `-only-testing:${name}`))]};
}

function enumerationArguments(plan, destination, output) {
    return ["test-without-building", "-xctestrun", plan, "-destination", destination,
        "-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format", "json",
        "-test-enumeration-output-path", output];
}

export async function verifyArchivedTestRuns(stages, report, artifacts) {
    const records = new Map(report.stages.map(record => [record.id, record]));
    const guestArtifacts = join(EXCHANGE_PATH, "artifacts");
    for (const stage of stages) {
        if (!stage.nativeDiscovery && !stage.discoveryStage) { continue; }
        const record = records.get(stage.id);
        const platform = (stage.nativeDiscovery ?? stage.nativeAudit).platform;
        const udid = report.preflight?.simulators?.[platform]?.udid;
        const destination = platform === "macos" ? "platform=macOS,arch=arm64"
            : `platform=${platform === "ios" ? "iOS" : "visionOS"} Simulator,id=${udid}`;
        if ((platform !== "macos" && !/^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(udid ?? "")) ||
            report.preflight?.destinations?.[platform] !== destination) { throw new Error(`Missing or inconsistent XCTest destination: ${stage.id}`); }
        let command;
        if (stage.nativeDiscovery) {
            const build = stage.dependencies.map(id => records.get(id)).find(value => value?.id.startsWith("build-"));
            const username = report.identity?.consoleUser;
            const checkout = typeof username === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(username)
                ? join(BUILD_VOLUME, "Workspaces", username, "big-wallet") : null;
            const cwd = checkout && resolve(checkout, stage.cwd ?? ".");
            if (!build || build.exitCode !== 0 || build.signal !== null || !checkout ||
                !(cwd === checkout || cwd.startsWith(`${checkout}/`)) ||
                !isDeepStrictEqual(record.discovery.build?.command, build.command) || record.discovery.build.cwd !== cwd) {
                throw new Error(`Unexpected XCTest build command or source directory: ${stage.id}`);
            }
            buildWorkspaceIdentity(build.command, cwd);
            const output = join(guestArtifacts, `${stage.id}.discovery.json`);
            command = ["xcodebuild", ...enumerationArguments(record.discovery.plan.path, destination, output)];
            if (!isDeepStrictEqual(record.discovery.command, command)) { throw new Error(`Unexpected XCTest enumeration command: ${stage.id}`); }
        } else {
            const execution = commandForStage(stage, {artifacts: guestArtifacts, destinations: {[platform]: destination}});
            command = [execution.command, ...execution.args];
        }
        if (!isDeepStrictEqual(record.command, command)) { throw new Error(`Unexpected recorded XCTest command: ${stage.id}`); }
        if (record.exitCode !== 0 || !stage.nativeDiscovery && record.signal !== null) {
            throw new Error(`Archived XCTest execution did not exit cleanly: ${stage.id}`);
        }
        if (stage.nativeDiscovery) { continue; }
        const bundle = `${stage.id}.xcresult`;
        if (record.resultBundle !== bundle || await readArtifact(join(artifacts, bundle), resultBundleInventory) !== record.resultBundleInventorySHA256) {
            throw new RunArtifactError(`Unexpected archived XCTest bundle inventory: ${stage.id}`);
        }
        const summary = await readArchivedJSON(join(artifacts, `${stage.id}.summary.json`));
        const tree = await readArchivedJSON(join(artifacts, `${stage.id}.tests.json`));
        const audit = auditNativeResult(summary, tree, stage.nativeAudit);
        if (!audit.ok || Object.entries(audit).some(([key, value]) => !isDeepStrictEqual(value, record.audit?.[key]))) {
            throw new Error(`Archived XCTest results do not match the execution policy and audit: ${stage.id}`);
        }
        const {kind} = stage.nativeAudit;
        const sanitizer = sanitizerPolicies[kind];
        if (sanitizer) {
            const log = `${stage.id}.log`;
            const logAudit = record.audit[`${kind}Log`];
            if (record.log !== log || record.outputDrainTimedOut || logAudit?.ok !== true) {
                throw new RunArtifactError(`Missing or incomplete ${sanitizer.name} log audit: ${stage.id}`);
            }
            const scanned = await readArtifact(join(artifacts, log), path => auditSanitizerLog(path, kind));
            if (scanned.bytesScanned !== logAudit.bytesScanned) {
                throw new RunArtifactError(`Archived ${sanitizer.name} log size differs from its audit: ${stage.id}`);
            }
            if (!scanned.ok || !isDeepStrictEqual(scanned, logAudit)) {
                throw new Error(`Archived ${sanitizer.name} log does not match its passing audit: ${stage.id}`);
            }
        }
    }
}

function requiredDiscoveryArtifacts(stage, evidence) {
    const prefix = `${stage.id}.discovery`;
    const references = [
        [evidence?.artifact, `${prefix}.json`],
        [evidence?.log, `${stage.id}.log`],
        [evidence?.roots?.artifact, `${prefix}.roots.json`],
        [evidence?.metadata?.artifact, `${prefix}.products.json`],
        [evidence?.plan?.artifact, `${prefix}.xctestrun`],
        [evidence?.plan?.decodedArtifact, `${prefix}.plan.json`],
    ];
    const build = stage.dependencies?.find(id => id.startsWith("build-") && evidence?.build?.artifact === `${id}.log`);
    if (!build || references.some(([actual, expected]) => actual !== expected)) {
        throw new RunArtifactError(`Missing or malformed XCTest discovery evidence for ${stage.id}`);
    }
    return [...references.map(([, expected]) => expected), `${build}.log`];
}

function addSafariArtifacts(files, stage, guestFiles) {
    const prefix = `${stage.id}.safari-`;
    for (const name of ["evidence", "native", "finalization", "products", "run"]) {
        files.add(`${prefix}${name}.json`);
    }
    if (!stage.preparationResult && stage.nativeAudit.platform !== "macos") { return; }
    files.add(`${prefix}registration-registered.log`);
    files.add(`${prefix}code-signing-before-tests.json`);
    if (stage.preparationResult) {
        files.add(`${prefix}registration-refreshed.log`);
        files.add(`${prefix}preparation-progress.json`);
        return;
    }
    const refresh = `${prefix}registration-refreshed.log`;
    const activation = `${prefix}activation.json`;
    if (stage.nativeAudit.signing === "local" && guestFiles.has(refresh)) { files.add(refresh); }
    if (stage.nativeAudit.activationMode === "interactive" && guestFiles.has(activation)) { files.add(activation); }
}

export function passedRunStages(stages, records) {
    if (stages.length !== records.length || stages.some((stage, index) => stage.id !== records[index]?.id)) {
        throw new RunArtifactError("Cannot inventory stages that differ from the resolved plan");
    }
    return stages.filter((_, index) => records[index].status === "passed");
}

const evidenceReports = [
    ["approvalAudit", "approvalEvidence", "systematic-coverage.json"],
    ["approvalReplay", "approvalEvidence", "reproduction.json"],
    ["upgradeAudit", "upgradeEvidence", "upgrade-report.json"],
    ["parserFuzzAudit", "parserFuzzEvidence", "parser-fuzz-report.json"],
    ["mutationAudit", "mutationEvidence", "mutation-report.json"],
];

export function stageEvidenceReport(stage) {
    const entry = evidenceReports.find(([policy]) => stage[policy]);
    if (!entry) { return null; }
    const [, field, filename] = entry;
    return {field, path: `failures/${stage.id}/${filename}`};
}

export function requiredRunArtifacts(stages, report, guestFiles = new Set(Object.keys(report.artifactFileSizes ?? {}))) {
    const records = new Map(report.stages.map(record => [record.id, record]));
    const files = new Set(["resolved-plan.json"]);
    const directories = {};
    for (const stage of stages) {
        const record = records.get(stage.id);
        const requireReference = (actual, expected) => {
            if (actual !== expected) { throw new RunArtifactError(`Unexpected artifact reference for ${stage.id}: ${expected}`); }
            files.add(expected);
        };
        requireReference(record.log, `${stage.id}.log`);
        if (stage.nativeDiscovery) {
            for (const path of requiredDiscoveryArtifacts(stage, record.discovery)) { files.add(path); }
        }
        const evidence = stageEvidenceReport(stage);
        if (evidence) {
            requireReference(record[evidence.field], evidence.path);
            if (!/^[a-f0-9]{64}$/.test(record.evidenceInventorySHA256 ?? "")) {
                throw new RunArtifactError(`Missing evidence directory inventory for ${stage.id}`);
            }
            directories[dirname(evidence.path)] = record.evidenceInventorySHA256;
        }
        if (stage.nativeAudit) {
            const bundle = `${stage.id}.xcresult`;
            if (record.resultBundle !== bundle || !/^[a-f0-9]{64}$/.test(record.resultBundleInventorySHA256 ?? "")) {
                throw new RunArtifactError(`Missing audited result bundle for ${stage.id}`);
            }
            directories[bundle] = record.resultBundleInventorySHA256;
            files.add(`${stage.id}.summary.json`);
            files.add(`${stage.id}.tests.json`);
            if (stage.nativeAudit.kind === "safari") { requireReference(record.safariEvidence, `${stage.id}.safari.json`); }
        }
        if (stage.preparationResult) {
            requireReference(record.preparationResult, `${stage.id}.safari-preparation.json`);
            files.add(`${stage.id}.safari.json`);
        }
        if (stage.nativeAudit?.kind === "safari" || stage.preparationResult) {
            addSafariArtifacts(files, stage, guestFiles);
        }
        if (stage.nativeAudit || stage.nativeDiscovery || stage.preparationResult) {
            const simulator = record.simulatorPreparation;
            requireReference(simulator?.artifact, `${stage.id}.simulators.json`);
            if (simulator.status !== "passed" || !Array.isArray(simulator.steps)) {
                throw new RunArtifactError(`Missing simulator preparation for ${stage.id}`);
            }
            for (const step of simulator.steps) {
                const suffix = step.log?.startsWith(`${stage.id}.`) ? step.log.slice(stage.id.length + 1) : "";
                if (!/^simulator-[1-9][0-9]*-[a-z]+\.log$/.test(suffix)) {
                    throw new RunArtifactError(`Invalid simulator log reference for ${stage.id}`);
                }
                files.add(step.log);
            }
        }
    }
    return {files: [...files].sort(), directories};
}

async function runArtifactFileSize(artifacts, name) {
    const info = await readArtifact(join(artifacts, name), lstat);
    if (!info.isFile() || (!info.size && !name.endsWith(".log"))) {
        throw new RunArtifactError(`Missing or empty run artifact: ${name}`);
    }
    return info.size;
}

async function verifySafariEvidenceFiles(id, artifacts, available) {
    const ledger = `${id}.safari.json`;
    if (available.has(ledger)) {
        const report = await readArchivedJSON(join(artifacts, ledger));
        for (const kind of ["evidence", "native"]) {
            const name = `${id}.safari-${kind}.json`;
            const expected = report?.evidenceFiles?.[kind];
            const actual = await readArtifact(join(artifacts, name), hashRegularFile);
            if (!expected || actual.bytes !== expected.bytes || actual.sha256 !== expected.sha256) {
                throw new RunArtifactError(`Safari evidence differs from the browser ledger: ${name}`);
            }
        }
    }
    for (const kind of ["run", "activation", "preparation", "preparation-progress", "partial",
        "code-signing-before-tests", "code-signing-failure"]) {
        const name = `${id}.safari-${kind}.json`;
        if (available.has(name)) { await readArchivedJSON(join(artifacts, name)); }
    }
}

const safariArtifactOperations = new Set([
    "descriptor", "partial-evidence", "partial-persistence", "cleanup-persistence",
    "diagnostics", "registration-diagnostics", "code-signing-diagnostics",
    "products", "preparation-progress", "activation", "ledger", "evidence", "native",
]);

async function verifySafariDiagnostics(records, artifacts, available) {
    for (const record of records) {
        if (!record.preparationResult && record.nativeAudit?.kind !== "safari") { continue; }
        available ??= new Set(await readArtifact(artifacts, readdir));
        await verifySafariEvidenceFiles(record.id, artifacts, available);
        const prefix = `${record.id}.safari-`;
        const check = async (reference, suffix) => {
            const name = prefix + suffix;
            if (reference?.artifact !== name || !Number.isSafeInteger(reference.bytes) || reference.bytes < 0) {
                throw new RunArtifactError(`Invalid Safari diagnostic reference for ${name}`);
            }
            const size = await runArtifactFileSize(artifacts, name);
            if (size !== reference.bytes) {
                throw new RunArtifactError(`Safari diagnostic size changed: ${name} (expected ${reference.bytes} bytes, found ${size})`);
            }
        };
        for (const kind of ["products", "finalization"]) {
            const name = `${prefix}${kind}.json`;
            if (!available.has(name)) { continue; }
            const metadata = await readArchivedJSON(join(artifacts, name));
            if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
                throw new RunArtifactError(`Invalid Safari diagnostic report: ${name}`);
            }
            if (kind === "products") {
                if (record.preparationResult || record.nativeAudit.platform === "macos") {
                    await check(metadata.registration, "registration-registered.log");
                }
                continue;
            }
            if (metadata.failures !== undefined && !Array.isArray(metadata.failures)) {
                throw new RunArtifactError(`Invalid Safari finalization failures: ${name}`);
            }
            const failure = metadata.failures?.find(entry => safariArtifactOperations.has(entry?.operation));
            if (failure) {
                throw new RunArtifactError(`Safari artifact collection failed for ${record.id}: ${failure.operation}`);
            }
            if (metadata.diagnostics !== undefined) { await check(metadata.diagnostics, "diagnostics.log"); }
            if (metadata.registration !== undefined) { await check(metadata.registration, "registration-failure.log"); }
            const signing = metadata.codeSigning;
            if (signing !== undefined && !(signing?.status === "unavailable" && signing.artifact === undefined && signing.bytes === undefined)) {
                await check(signing, "code-signing-failure.json");
            }
        }
    }
}

function diagnosticInventory(artifacts, files, directories) {
    // The host adds its own records, and result.json contains this inventory.
    const exclude = new Set(["result.json", "planned-result.json", "provisioning.log",
        "guest-result-after-stop.json", "guest-result-interrupted.json", ...files, ...Object.keys(directories)]);
    return readArtifact(artifacts, root => directoryInventory(root, {exclude}));
}

export async function captureRunArtifacts(stages, report, artifacts) {
    const guestFiles = new Set(await readArtifact(artifacts, readdir));
    const {files, directories} = requiredRunArtifacts(stages, report, guestFiles);
    await verifySafariDiagnostics(report.stages, artifacts, guestFiles);
    for (const stage of stages) {
        if (stage.approvalReplay) { await readArchivedJSON(join(artifacts, "failures", stage.id, "reproduction.json")); }
    }
    const artifactFileSizes = {};
    for (const name of files) {
        artifactFileSizes[name] = await runArtifactFileSize(artifacts, name);
    }
    if (report.status === "passed") { return {artifactFileSizes}; }
    return {artifactFileSizes, diagnosticInventorySHA256: await diagnosticInventory(artifacts, files, directories)};
}

export async function verifiedRunArtifacts(stages, report, artifacts) {
    const {files, directories} = requiredRunArtifacts(stages, report);
    await verifySafariDiagnostics(report.stages, artifacts);
    const sizes = report.artifactFileSizes;
    if (!sizes || typeof sizes !== "object" || Array.isArray(sizes) || !isDeepStrictEqual(Object.keys(sizes).sort(), files)) {
        throw new RunArtifactError("Guest file sizes do not cover the required run artifacts");
    }
    for (const name of files) {
        if (!Number.isSafeInteger(sizes[name]) || sizes[name] < 0 || (!sizes[name] && !name.endsWith(".log"))) {
            throw new RunArtifactError(`Invalid guest artifact size: ${name}`);
        }
    }
    if (report.status !== "passed" && report.diagnosticInventorySHA256 !== await diagnosticInventory(artifacts, files, directories)) {
        throw new RunArtifactError("Exported diagnostics differ from the guest file names or sizes");
    }
    for (const record of report.stages) {
        if (record.status !== "passed") { continue; }
        const kind = record.nativeAudit?.kind;
        if (kind !== "safari" && !sanitizerPolicies[kind]) { continue; }
        const audit = record.audit?.[`${kind}Log`];
        if (audit?.ok !== true || audit.bytesScanned !== sizes[record.log]) {
            throw new RunArtifactError(`Guest log size differs from its audit: ${record.log}`);
        }
    }
    const planned = await readArtifact(join(artifacts, "planned-result.json"), lstat);
    return {files: {"planned-result.json": planned.size, ...sizes}, directories};
}

export function stagesAfterDiscovery(stage, identifiers, evidence, existingIDs) {
    const execution = executionStage(stage, identifiers, evidence);
    if (!execution) { return []; }
    const release = stage.releaseStages ?? [];
    const focus = release.find(value => value.nativeDiscovery)?.nativeDiscovery.focus ?? [];
    const tests = execution.nativeAudit.requiredTests ?? [];
    return [execution, ...(tests.some(identifier => focus.some(selector => matchesTestSelector(identifier, selector)))
        ? release.filter(value => !existingIDs.has(value.id)) : [])];
}

export async function readRecordedDiscovery(stage, record, artifacts) {
    const evidence = record.discovery;
    requiredDiscoveryArtifacts(stage, evidence);
    if (typeof evidence.plan.path !== "string" || !isAbsolute(evidence.plan.path) || resolve(evidence.plan.path) !== evidence.plan.path ||
        !evidence.plan.path.includes("/DerivedData/") || !evidence.plan.path.endsWith(".xctestrun") ||
        !Array.isArray(evidence.products) || !evidence.products.length) { throw new Error("Missing or malformed XCTest discovery evidence"); }
    const raw = await readArtifact(join(artifacts, evidence.artifact));
    const buildLog = await readArtifact(join(artifacts, evidence.build.artifact));
    const planBytes = await readArtifact(join(artifacts, evidence.plan.artifact));
    const rootsBytes = await readArtifact(join(artifacts, evidence.roots.artifact));
    const metadataBytes = await readArtifact(join(artifacts, evidence.metadata.artifact));
    if (digest(raw) !== evidence.sha256 || digest(buildLog) !== evidence.build.sha256 ||
        digest(planBytes) !== evidence.plan.sha256 || digest(rootsBytes) !== evidence.roots.sha256 ||
        digest(metadataBytes) !== evidence.metadata.sha256) { throw new RunArtifactError("XCTest discovery artifact identity changed"); }
    if (discoveryProductsDirectory(JSON.parse(rootsBytes), evidence.build) !== dirname(evidence.plan.path)) {
        throw new Error("Archived XCTest plan does not match its build workspace directory");
    }
    const decoded = JSON.parse(execFileSync("/usr/bin/plutil", ["-convert", "json", "-o", "-", join(artifacts, evidence.plan.artifact)],
        {encoding: "utf8", maxBuffer: maximumBytes, timeout: 30_000}));
    const recordedPlan = await readArchivedJSON(join(artifacts, evidence.plan.decodedArtifact));
    if (!isDeepStrictEqual(decoded, recordedPlan)) { throw new Error("Decoded XCTest plan does not match the built plan"); }
    const testPlan = validateDiscoveryPlan(decoded, stage.nativeDiscovery);
    const identifiers = parseTestEnumeration(JSON.parse(raw), {...stage.nativeDiscovery, testPlan});
    if (!isDeepStrictEqual(identifiers, evidence.identifiers) || testPlan !== evidence.testPlan ||
        !isDeepStrictEqual(stage.nativeDiscovery.targets, evidence.targets)) { throw new Error("Recorded discovery inventory does not match Xcode output"); }
    const products = dirname(evidence.plan.path);
    const policy = stage.nativeDiscovery;
    const bindings = bindTestPlan(decoded, {family: policy.runtime ? "runtime" : policy.platform === "macos" ? "macos-app" : "ios-app",
        selectors: policy.targets, products, configuration: policy.configuration, platform: policy.platform});
    if (!bindings) { throw new Error("Archived XCTest plan does not match its configuration and platform"); }
    const expected = new Map((await recordedProductInventory(products, bindings, policy, JSON.parse(metadataBytes)))
        .map(product => [product.path, product]));
    for (const binary of evidence.products) {
        const linked = expected.get(binary?.path);
        if (!linked || binary.role !== linked.role || binary.target !== linked.target ||
            !/^[a-f0-9]{64}$/.test(binary.sha256) || !Number.isSafeInteger(binary.bytes) || binary.bytes <= 0 || binary.bytes > 1024 * 1024 * 1024) {
            throw new Error("Invalid XCTest product binding");
        }
        expected.delete(binary.path);
    }
    if (expected.size) { throw new Error(`Missing bound XCTest product: ${expected.keys().next().value}`); }
    await readArtifact(join(artifacts, evidence.log));
    return {identifiers, evidence};
}

export async function auditDiscoveryStages(manifest, records, {job, artifacts, load = readRecordedDiscovery, requireFullSelection = true}) {
    const queue = [...manifest];
    const byID = new Map(records.map(record => [record.id, record]));
    const issues = [];
    let incompleteArtifacts = false;
    const matched = new Set();
    if (byID.size !== records.length) { issues.push("Repeated stage results"); }
    for (let index = 0; index < queue.length; index++) {
        const stage = queue[index];
        const record = byID.get(stage.id);
        if (!record) { issues.push(`Missing required stage: ${stage.id}`); continue; }
        if (!isDeepStrictEqual(stage.nativeDiscovery, record.nativeDiscovery) || !isDeepStrictEqual(stage.nativeAudit, record.nativeAudit) ||
            stage.group !== record.group || stage.discoveryStage !== record.discoveryStage) { issues.push(`Stage policy differs from its resolved plan: ${stage.id}`); }
        if (stage.discoveryStage && record.status === "passed" && record.productsVerified !== true) { issues.push(`Test products were not verified: ${stage.id}`); }
        if (stage.nativeAudit && record.status === "passed" && record.audit?.ok !== true) { issues.push(`Native results were not audited: ${stage.id}`); }
        if (!stage.nativeDiscovery || record.status !== "passed") { continue; }
        try {
            const {identifiers, evidence} = await load(stage, record, artifacts);
            for (const selector of resolveTestSelection(identifiers, stage.nativeDiscovery).matchedSelectors) { matched.add(selector); }
            queue.splice(index + 1, 0, ...stagesAfterDiscovery(stage, identifiers, evidence, new Set(queue.map(value => value.id))));
        } catch (error) {
            if (error instanceof RunArtifactError) { incompleteArtifacts = true; }
            issues.push(`${stage.id}: ${error.message}`);
        }
    }
    if (!isDeepStrictEqual(queue.map(stage => stage.id), records.map(stage => stage.id))) { issues.push("Result stages do not match resolved discovery obligations"); }
    const {stages, onlyTesting} = job.payload;
    const runsFullTests = !stages.length || stages.includes("test");
    for (const selector of onlyTesting) {
        const runtimeTarget = RUNTIME_TEST_TARGETS.includes(selector);
        const builds = [];
        if (isCompileOnlyTarget(selector) || !runsFullTests && stages.includes("runtime") && runtimeTarget) {
            builds.push(...manifest.filter(stage => stage.group === "runtime" && stage.id.startsWith(`runtime.${selector}.`)));
        }
        if (!runsFullTests && stages.includes("build")) {
            const platform = Object.keys(APP_TEST_TARGETS).find(id => APP_TEST_TARGETS[id] === selector);
            if (runtimeTarget || platform) {
                const prefix = runtimeTarget ? "build-runtime-tests." : `build-tests.${platform}.`;
                builds.push(...manifest.filter(stage => stage.group === "build" && stage.id.startsWith(prefix)));
            }
        }
        if (builds.length && builds.every(stage => byID.get(stage.id)?.status === "passed")) { matched.add(selector); }
    }
    const verifiesSelection = requireFullSelection && (runsFullTests || stages.includes("asan") || stages.includes("tsan"));
    const unmatched = verifiesSelection ? onlyTesting.filter(selector =>
        !selector.startsWith("Safari UI Tests ") && selector !== "SafariLifecycleTests" && !selector.startsWith("SafariLifecycleTests/") && !matched.has(selector)) : [];
    for (const selector of unmatched) { issues.push(`XCTest selector did not match selected test coverage: ${selector}`); }
    for (const kind of ["asan", "tsan"]) {
        if (requireFullSelection && stages.includes(kind) && !queue.some(stage => stage.nativeAudit?.kind === kind)) {
            issues.push(`Explicit ${kind} selection did not match any focused tests`);
        }
    }
    return {ok: issues.length === 0, issues, incompleteArtifacts, matchedSelectors: [...matched].sort(), unmatchedSelectors: unmatched, stages: queue};
}

async function hashRegularFile(path) {
    const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
        const before = await file.stat();
        if (!before.isFile() || before.size <= 0 || before.size > 1024 * 1024 * 1024) { throw new Error("Expected a nonempty, bounded regular file"); }
        const hash = createHash("sha256");
        const buffer = Buffer.alloc(64 * 1024);
        let size = 0;
        while (size < before.size) {
            const {bytesRead} = await file.read(buffer, 0, Math.min(buffer.length, before.size - size), size);
            if (!bytesRead) { throw new Error("File truncated while hashing"); }
            hash.update(buffer.subarray(0, bytesRead)); size += bytesRead;
        }
        const after = await file.stat();
        if (before.size !== after.size || before.mtimeMs !== after.mtimeMs || before.ctimeMs !== after.ctimeMs) { throw new Error("File changed while hashing"); }
        return {bytes: size, sha256: hash.digest("hex")};
    } finally { await file.close(); }
}

export async function verifyDiscoveryProducts(evidence) {
    if (digest(await readDiscoveryFile(evidence.plan.path)) !== evidence.plan.sha256) { throw new Error("Bound XCTest plan changed before execution"); }
    for (const product of evidence.products) {
        const current = await hashBoundProduct(product);
        if (current.bytes !== product.bytes || current.sha256 !== product.sha256) { throw new Error("Bound XCTest product changed after enumeration"); }
    }
}

async function hashBoundProduct({role, path}) {
    const resolved = await realpath(path);
    if (resolved !== path && !(role === "framework" && resolved.startsWith(dirname(path) + "/Versions/"))) {
        throw new Error("Bound XCTest product was redirected outside its bundle");
    }
    return hashRegularFile(resolved);
}

export async function readDiscoveryFile(path) {
    const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
        const before = await file.stat();
        if (!before.isFile() || before.size > maximumBytes) { throw new Error("Test discovery requires a bounded regular file"); }
        const bytes = Buffer.alloc(before.size + 1);
        let length = 0;
        while (length < bytes.length) {
            const {bytesRead} = await file.read(bytes, length, bytes.length - length, length);
            if (!bytesRead) { break; }
            length += bytesRead;
        }
        const after = await file.stat();
        if (length !== before.size || before.size !== after.size || before.mtimeMs !== after.mtimeMs || before.ctimeMs !== after.ctimeMs) {
            throw new Error("Test discovery file changed while reading");
        }
        return bytes.subarray(0, length);
    } finally { await file.close(); }
}

export async function runDiscoveryCommand(command, args, {execute, workspace, stopRequested, ...options}) {
    const result = await execute(command, args, {cwd: workspace, timeoutSeconds: 120, stopRequested, ...options});
    if (result.cancelled) { throw Object.assign(new Error("Test discovery cancelled"), {cancelled: true}); }
    if (result.code !== 0 || result.timedOut || result.error) {
        const diagnostic = value => String(value ?? "").replace(
            /\b((?:ALCHEMY|BW_TEST_VM)[A-Z0-9_]*(?:KEY|PASSWORD|SECRET|TOKEN)[A-Z0-9_]*)\s*=\s*[^\r\n]*/gi, "$1=[redacted]"
        ).slice(-2048).trim();
        const details = [
            `Test discovery command failed: ${basename(command)} ${args[0] ?? ""}`,
            `exit=${result.code ?? "null"} signal=${result.signal ?? "none"} timedOut=${result.timedOut === true}`,
            ...["error", "stderr", "stdout"].flatMap(key => {
                const value = diagnostic(result[key] ?? (key === "stdout" ? result.output : ""));
                return value ? [`${key}: ${value}`] : [];
            }),
        ];
        throw new Error(details.join("\n"));
    }
    return result;
}

export async function captureTestDiscovery({stage, buildCommand, buildLog, artifacts, workspace, destination, execute, stopRequested}) {
    const policy = stage.nativeDiscovery;
    const targets = policy.targets;
    const family = policy.runtime ? "runtime" : policy.platform === "macos" ? "macos-app" : "ios-app";
    const run = (command, args, options = {}) => runDiscoveryCommand(command, args, {execute, workspace, stopRequested, ...options});
    const workspaceIdentity = buildWorkspaceIdentity(buildCommand, workspace);
    if (await realpath(workspace) !== workspace || await realpath(workspaceIdentity) !== workspaceIdentity) {
        throw new Error("XCTest build source may not traverse symlinks");
    }
    const prefix = `${stage.id}.discovery`;
    const rawBuildLog = await readArtifact(join(artifacts, buildLog));
    const directory = join(homedir(), "Library/Developer/Xcode/DerivedData");
    const canonicalDirectory = await realpath(directory);
    const build = {artifact: buildLog, sha256: digest(rawBuildLog), directory, canonicalDirectory, command: buildCommand, cwd: workspace};
    const roots = await captureDerivedDataRoots(build, readDiscoveryFile);
    const rootsBytes = Buffer.from(JSON.stringify(roots, null, 2) + "\n");
    if (rootsBytes.length > maximumBytes) { throw new Error("DerivedData root metadata exceeds the artifact limit"); }
    await writeFile(join(artifacts, `${prefix}.roots.json`), rootsBytes, {flag: "wx", mode: 0o600});
    const products = discoveryProductsDirectory(roots, build);
    if (await realpath(products) !== products) { throw new Error("XCTest products may not be redirected outside default DerivedData"); }
    const names = (await readdir(products)).filter(name => name.endsWith(".xctestrun")).sort();
    if (names.length > 64) { throw new Error("Too many built XCTest plans"); }
    const matching = [];
    for (const name of names) {
        const path = join(products, name);
        if (await realpath(path) !== path) { throw new Error("XCTest plan may not be a symlink"); }
        const raw = await readDiscoveryFile(path);
        const converted = await run("/usr/bin/plutil", ["-convert", "json", "-o", "-", path]);
        const decoded = JSON.parse(converted.stdout ?? converted.output);
        if (decoded.ContainerInfo?.SchemeName !== policy.scheme) { continue; }
        const binding = bindTestPlan(decoded, {family, selectors: targets, products, configuration: policy.configuration, platform: policy.platform});
        if (binding) { matching.push({path, raw, decoded, binding}); }
    }
    if (matching.length !== 1) { throw new Error(`Expected exactly one built XCTest plan, found ${matching.length}`); }
    const plan = matching[0];
    const testPlan = validateDiscoveryPlan(plan.decoded, policy);
    await writeFile(join(artifacts, `${prefix}.xctestrun`), plan.raw, {flag: "wx", mode: 0o600});
    await writeFile(join(artifacts, `${prefix}.plan.json`), JSON.stringify(plan.decoded, null, 2) + "\n", {flag: "wx", mode: 0o600});
    const inventory = await captureProductInventory(products, plan.binding, policy, async path => {
        await readDiscoveryFile(path);
        const extracted = await run("/usr/bin/plutil", ["-extract", "CFBundleExecutable", "raw", "-expect", "string", "-n", "-o", "-", path]);
        return {CFBundleExecutable: extracted.stdout ?? extracted.output};
    });
    const metadataBytes = Buffer.from(JSON.stringify(inventory.metadata, null, 2) + "\n");
    if (metadataBytes.length > maximumBytes) { throw new Error("XCTest product metadata exceeds the artifact limit"); }
    await writeFile(join(artifacts, `${prefix}.products.json`), metadataBytes, {flag: "wx", mode: 0o600});
    const binaries = [];
    for (const binary of inventory.products) { binaries.push({...binary, ...await hashBoundProduct(binary)}); }
    const args = enumerationArguments(plan.path, destination, join(artifacts, `${prefix}.json`));
    await run("xcodebuild", args, {timeoutSeconds: 300, logPath: join(artifacts, `${stage.id}.log`)});
    const {identifiers, sha256} = await readTestEnumeration(join(artifacts, `${prefix}.json`), {...policy, testPlan});
    const evidence = {artifact: `${prefix}.json`, sha256, log: `${stage.id}.log`, command: ["xcodebuild", ...args], build,
        roots: {artifact: `${prefix}.roots.json`, sha256: digest(rootsBytes)},
        metadata: {artifact: `${prefix}.products.json`, sha256: digest(metadataBytes)},
        plan: {path: plan.path, artifact: `${prefix}.xctestrun`, decodedArtifact: `${prefix}.plan.json`, sha256: digest(plan.raw)},
        testPlan, targets, products: binaries, identifiers};
    await verifyDiscoveryProducts(evidence);
    return evidence;
}

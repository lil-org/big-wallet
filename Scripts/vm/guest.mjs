#!/usr/bin/env node

import {spawn} from "node:child_process";
import {observeProcess} from "../process_lifecycle.mjs";
import {createHash} from "node:crypto";
import {constants, createWriteStream} from "node:fs";
import {lstat, mkdir, open, realpath, writeFile} from "node:fs/promises";
import {availableParallelism, cpus, freemem, loadavg, totalmem, userInfo} from "node:os";
import {dirname, isAbsolute, join, resolve, sep} from "node:path";
import {StringDecoder} from "node:string_decoder";
import {pathToFileURL} from "node:url";
import {createManifest, validateJob, commandForStage, stagePlan} from "./test_manifest.mjs";
import {auditSanitizerLog, sanitizerPolicies, directoryInventory, resultBundleInventory, auditApprovalResult, auditNativeResult, auditResults, auditSafariPreparation, auditSafariResult} from "./result_audit.mjs";
import {auditUpgradeEvidence, verifyUpgradeArtifacts} from "../wallet_upgrade/audit.mjs";
import {SAFARI_ARTIFACT_ERROR_EXIT_CODE} from "../safari/scenarios.mjs";
import {auditParserFuzzEvidence, verifyParserFuzzArtifacts} from "../native_parser_fuzz/audit.mjs";
import {auditMutationEvidence, readEvidenceFile as readMutationFile, verifyMutationArtifacts} from "../security_mutations/audit.mjs";
import {RunArtifactError, auditDiscoveryStages, captureRunArtifacts, captureTestDiscovery, passedRunStages,
    readArchivedJSON, readArtifact, stageEvidenceReport, stagesAfterDiscovery, verifyDiscoveryProducts} from "./test_discovery.mjs";

const EXCHANGE_PATH = "/Volumes/BigWalletBuild/Exchange";
const MAX_JSON_BYTES = 16 * 1024 * 1024;
export const SAFARI_TERMINATION_GRACE_MILLISECONDS = 300_000;
export const HARDENING_TERMINATION_GRACE_MILLISECONDS = 60_000;
const timestamp = () => new Date().toISOString();
const sha256 = value => createHash("sha256").update(value).digest("hex");
const inside = (parent, child) => child === parent || child.startsWith(`${parent}${sep}`);

export function resourceSnapshot({now = timestamp, cpuCount = () => cpus().length, availableCPUs = availableParallelism,
    totalMemory = totalmem, freeMemory = freemem, loadAverage = loadavg} = {}) {
    const recordedAt = now();
    try {
        const logicalCPUCount = cpuCount();
        const availableCPUCount = availableCPUs();
        const totalMemoryBytes = totalMemory();
        const freeMemoryBytes = freeMemory();
        const load = loadAverage();
        if (![logicalCPUCount, availableCPUCount, totalMemoryBytes].every(value => Number.isSafeInteger(value) && value > 0) ||
            !Number.isSafeInteger(freeMemoryBytes) || freeMemoryBytes < 0 || freeMemoryBytes > totalMemoryBytes ||
            !Array.isArray(load) || load.length !== 3 || load.some(value => !Number.isFinite(value) || value < 0)) {
            throw new Error("Invalid resource measurements");
        }
        return {recordedAt, available: true, logicalCPUCount, availableCPUCount, totalMemoryBytes, freeMemoryBytes,
            loadAverage: {oneMinute: load[0], fiveMinutes: load[1], fifteenMinutes: load[2]}, oneMinuteLoadPerCPU: load[0] / logicalCPUCount};
    } catch { return {recordedAt, available: false}; }
}

export function cleanEnvironment(environment = process.env) {
    const allowed = ["PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "DEVELOPER_DIR"];
    return Object.fromEntries([
        ...allowed.flatMap(key => typeof environment[key] === "string" ? [[key, environment[key]]] : []),
        ["CI", "1"], ["CF_SEND_TELEMETRY", "false"], ["WRANGLER_SEND_METRICS", "false"], ["NO_COLOR", "1"],
    ]);
}

export async function runProcess(command, args, {cwd, env = cleanEnvironment(), logPath, timeoutSeconds = 60,
    terminationGraceMilliseconds = 5000, stopRequested = async () => false} = {}) {
    if (!Number.isSafeInteger(terminationGraceMilliseconds) || terminationGraceMilliseconds < 5000 ||
        terminationGraceMilliseconds > SAFARI_TERMINATION_GRACE_MILLISECONDS) { throw new Error("Invalid process termination grace"); }
    if (await stopRequested()) { return {code: null, signal: null, output: "", timedOut: false, cancelled: true}; }
    let output = "";
    let stdout = "";
    let stderr = "";
    let timedOut = false;
    let cancelled = false;
    let launchError;
    let logError;
    let interval;
    let deadline;
    let polling = false;
    const log = logPath ? createWriteStream(logPath, {flags: "wx", mode: 0o600}) : null;
    const logClosed = log && new Promise(resolve => log.once("close", resolve));
    const child = spawn(command, args, {cwd, env, shell: false, detached: true, stdio: ["ignore", "pipe", "pipe"]});
    const lifecycle = observeProcess(child, {
        policy: terminationGraceMilliseconds === 5000 ? "vm-command" : "vm-finalizer",
        terminationGraceMilliseconds,
        signalGroup: (pid, signal) => process.kill(-pid, signal),
        onStop: reason => {
            timedOut = reason === "timeout";
            cancelled = reason === "cancel";
        },
        onFailure: (kind, error) => {
            if (kind === "spawn") { launchError = error.message; }
            else { launchError ??= error.message; }
        },
        onExit: () => { clearTimeout(deadline); clearInterval(interval); },
    });
    const capture = (stream, append) => {
        const decoder = new StringDecoder("utf8");
        const captureText = text => {
            append(text);
            if (output.length < MAX_JSON_BYTES) { output += text.slice(0, MAX_JSON_BYTES - output.length); }
        };
        stream.on("data", data => { log?.write(data); captureText(decoder.write(data)); });
        const finish = () => captureText(decoder.end());
        stream.once("end", finish);
        return finish;
    };
    const finishStdout = capture(child.stdout, text => { stdout += text.slice(0, MAX_JSON_BYTES - stdout.length); });
    const finishStderr = capture(child.stderr, text => { stderr += text.slice(0, MAX_JSON_BYTES - stderr.length); });
    log?.on("error", error => {
        logError ??= `Stage log failed: ${error.message}`;
        lifecycle.stop("failure");
    });
    deadline = setTimeout(() => lifecycle.stop("timeout"), timeoutSeconds * 1000);
    interval = setInterval(async () => {
        if (polling) { return; }
        polling = true;
        try { if (await stopRequested()) { lifecycle.stop("cancel"); } }
        catch { lifecycle.stop("cancel"); }
        finally { polling = false; }
    }, 500);
    try {
        const outcome = await lifecycle.exit;
        const outputDrainTimedOut = await lifecycle.drainOutput(1000);
        finishStdout();
        finishStderr();
        await lifecycle.waitForEscalation();
        if (log) {
            if (!log.destroyed) { log.end(); }
            await logClosed;
        }
        const error = launchError ?? (cancelled || timedOut ? undefined : logError);
        return {...outcome, output, stdout, stderr, timedOut, cancelled, outputDrainTimedOut,
            ...(error ? {error} : {}), ...(logError ? {logError} : {})};
    } finally {
        clearTimeout(deadline);
        clearInterval(interval);
        lifecycle.dispose();
    }
}

export function chooseDestinations(simulators) {
    const destinations = {macos: "platform=macOS,arch=arm64"};
    const choices = {};
    for (const [platform, pattern, preferred] of [
        ["ios", /\.iOS-/, "iPhone 18 Pro"], ["visionos", /\.(?:xrOS|visionOS)-/, "Apple Vision Pro"],
    ]) {
        const candidates = Object.entries(simulators?.devices ?? {}).filter(([runtime]) => pattern.test(runtime))
            .flatMap(([runtime, devices]) => devices.filter(device => device.isAvailable && typeof device.udid === "string" &&
                (platform !== "ios" || device.name?.startsWith("iPhone"))).map(device => ({...device, runtime})))
            .sort((left, right) => Number(right.name === preferred) - Number(left.name === preferred) || right.runtime.localeCompare(left.runtime, undefined, {numeric: true}) || left.name.localeCompare(right.name));
        if (candidates[0]) {
            const device = candidates[0];
            choices[platform] = {name: device.name, udid: device.udid, runtime: device.runtime};
            destinations[platform] = `platform=${platform === "ios" ? "iOS" : "visionOS"} Simulator,id=${device.udid}`;
        }
    }
    return {destinations, choices};
}

export function pinnedEnvironmentEvidence(xcodeOutput, runtimeData, provisioning) {
    const expectedXcode = provisioning.xcode;
    const liveXcode = {version: xcodeOutput.match(/^Xcode ([^\r\n]+)/m)?.[1], buildVersion: xcodeOutput.match(/^Build version ([^\r\n]+)/m)?.[1]};
    const xcodeMatches = typeof expectedXcode?.version === "string" && typeof expectedXcode?.buildVersion === "string" &&
        liveXcode.version === expectedXcode.version && liveXcode.buildVersion === expectedXcode.buildVersion;
    const pins = provisioning.runtimes;
    const runtimes = {};
    for (const [id, platform, marker] of [["ios", "iOS", ".iOS-"], ["visionos", "visionOS", ".xrOS-"]]) {
        const wanted = Array.isArray(pins) ? pins.filter(runtime => runtime.platform === platform) : [];
        const expected = wanted.length === 1 ? wanted[0] : null;
        const installed = expected && typeof expected.version === "string" && typeof expected.buildVersion === "string" &&
            runtimeData?.runtimes?.find(runtime => runtime.isAvailable && runtime.identifier?.includes(marker) &&
                runtime.version === expected.version && runtime.buildversion === expected.buildVersion);
        runtimes[id] = {available: Boolean(installed), ...(expected ? {expected: {version: expected.version, buildVersion: expected.buildVersion}} : {}),
            ...(installed ? {identifier: installed.identifier} : {})};
    }
    return {xcode: {available: xcodeMatches, expected: {version: expectedXcode?.version, buildVersion: expectedXcode?.buildVersion}, actual: liveXcode}, runtimes};
}

export async function collectSimulatorRuntimeDiagnostics(runtimeResult, {execute = runProcess, stopRequested = async () => false} = {}) {
    const diagnostics = {runtimes: null, images: null, matches: null, issues: []};
    const retain = (name, result) => {
        try {
            if (result.code !== 0 || result.timedOut || result.cancelled || result.error) { throw new Error("command_failed"); }
            const output = result.stdout ?? result.output;
            if (typeof output !== "string" || Buffer.byteLength(output, "utf8") > 1024 * 1024) { throw new Error("output_exceeds_limit"); }
            let value;
            try { value = JSON.parse(output); } catch { throw new Error("invalid_json"); }
            if (!value || typeof value !== "object") { throw new Error("invalid_json_container"); }
            const pending = [[value, 0]];
            let nodes = 0;
            while (pending.length) {
                const [item, depth] = pending.pop();
                if (++nodes > 32768 || depth > 16) { throw new Error("json_structure_exceeds_limit"); }
                if (item && typeof item === "object") {
                    const children = Object.values(item);
                    if (nodes + pending.length + children.length > 32768) { throw new Error("json_structure_exceeds_limit"); }
                    for (const child of children) { pending.push([child, depth + 1]); }
                }
            }
            diagnostics[name] = value;
        } catch (error) { diagnostics.issues.push(`${name}: ${error.message}`); }
    };
    retain("runtimes", runtimeResult);
    for (const [name, args] of [["images", ["simctl", "runtime", "list", "-j"]],
        ["matches", ["simctl", "runtime", "match", "list", "-j"]]]) {
        try { retain(name, await execute("xcrun", args, {timeoutSeconds: 20, stopRequested})); }
        catch { diagnostics.issues.push(`${name}: probe_failed`); }
    }
    return diagnostics;
}

export async function preflight({workspace, identity, bootstrapEvidence, provision, readSnapshotFile, signing = "local", expectedMacOS,
    execute = runProcess, stopRequested = async () => false}) {
    if (!["local", "apple"].includes(signing)) { throw new Error("Invalid signing mode"); }
    const checks = {};
    const versions = {};
    checks.bootstrap = bootstrapEvidence.available;
    const query = async (name, command, args) => {
        const result = await execute(command, args, {timeoutSeconds: 120, stopRequested});
        versions[name] = result.output.trim().slice(0, 2000);
        return result;
    };
    let macos = {expected: expectedMacOS ?? null, actual: null, available: false};
    try {
        const version = await query("macosVersion", "/usr/bin/sw_vers", ["-productVersion"]);
        const build = await query("macosBuild", "/usr/bin/sw_vers", ["-buildVersion"]);
        const actual = {version: (version.stdout ?? version.output).trim(), buildVersion: (build.stdout ?? build.output).trim()};
        const available = [version, build].every(result => result.code === 0 && !result.timedOut && !result.cancelled && !result.error) &&
            /^[0-9]+(?:\.[0-9]+){1,2}$/.test(actual.version) && /^[0-9]+[A-Z][0-9]+[a-z]?$/.test(actual.buildVersion) &&
            (expectedMacOS === undefined || actual.version === expectedMacOS.version && actual.buildVersion === expectedMacOS.buildVersion);
        macos = {expected: expectedMacOS ?? null, actual, available};
    } catch {}
    const node = await query("node", "node", ["--version"]);
    const npm = await query("npm", "npm", ["--version"]);
    checks.node = node.code === 0 && node.output.trim() === "v24.22.0" && npm.code === 0 && npm.output.trim() === "11.16.0";
    const python = await query("python", "python3", ["--version"]);
    checks.python = python.code === 0 && /^Python 3\./.test(python.output.trim());
    const jq = await query("jq", "/usr/local/bin/jq", ["--version"]);
    checks.jq = jq.code === 0 && jq.output.trim() === "jq-1.8.1";
    const xcode = await query("xcode", "xcodebuild", ["-version"]);
    const swift = await query("swift", "xcrun", ["swift", "--version"]);
    let safariAutomationIssue;
    const automationPrerequisite = "Guest XCTest must be allowed to enable Automation Mode without user authentication. Run Scripts/test_vm.sh setup to refresh guest prerequisites; use setup --interactive if guest consent is requested.";
    try {
        const automation = await execute("/usr/bin/automationmodetool", [], {timeoutSeconds: 10, stopRequested});
        const status = automation.stdout ?? automation.output ?? "";
        versions.safariAutomation = String(automation.output ?? status).slice(0, 2000);
        checks.safariAutomation = automation.code === 0 && !automation.timedOut && !automation.cancelled && !automation.error &&
            /(?:^|\r?\n)This device DOES NOT REQUIRE user authentication to enable Automation Mode\.(?:\r?\n|$)/i.test(status);
        if (!checks.safariAutomation) { safariAutomationIssue = automationPrerequisite; }
    } catch (error) {
        checks.safariAutomation = false;
        versions.safariAutomation = "";
        safariAutomationIssue = `${automationPrerequisite} Status probe failed: ${String(error.message).slice(0, 256)}`;
    }
    const major = Number(xcode.output.match(/Xcode (\d+)/)?.[1]);
    const swiftVersion = swift.output.match(/Swift version (\d+)\.(\d+)/);
    checks.xcode = xcode.code === 0 && major >= 27 && swift.code === 0 && swiftVersion &&
        (Number(swiftVersion[1]) > 6 || Number(swiftVersion[1]) === 6 && Number(swiftVersion[2]) >= 4) ? true : false;
    const simulatorResult = await execute("xcrun", ["simctl", "list", "devices", "available", "-j"], {timeoutSeconds: 120, stopRequested});
    const runtimeResult = await execute("xcrun", ["simctl", "list", "runtimes", "-j"], {timeoutSeconds: 120, stopRequested});
    let simulatorData;
    let runtimeData;
    try { simulatorData = JSON.parse(simulatorResult.stdout ?? simulatorResult.output); } catch {}
    try { runtimeData = JSON.parse(runtimeResult.stdout ?? runtimeResult.output); } catch {}
    let {destinations, choices} = chooseDestinations(simulatorData);
    checks.macos = checks.xcode && identity.aqua && macos.available;
    checks.ios = simulatorResult.code === 0 && Boolean(destinations.ios);
    checks.visionos = simulatorResult.code === 0 && Boolean(destinations.visionos);
    let proofKey;
    let proofKeyIssue;
    let signingIssue;
    let unlockSigning;
    let pinnedEnvironment;
    let missingSigning;
    let provisioning;
    let provisioningIssue;
    const capabilities = {appleSigning: "not-requested", requestProofKey: "not-requested"};
    try {
        provisioning = {vmId: provision.vmId, consoleUser: provision.consoleUser, appliedRequestID: provision.appliedProvisioningRequestID ?? null};
        pinnedEnvironment = pinnedEnvironmentEvidence(xcode.output, runtimeData, provision);
        checks.xcode = checks.xcode && pinnedEnvironment.xcode.available;
        const runtimeIDs = new Set(Object.values(pinnedEnvironment.runtimes).filter(runtime => runtime.available).map(runtime => runtime.identifier));
        ({destinations, choices} = chooseDestinations({devices: Object.fromEntries(Object.entries(simulatorData?.devices ?? {}).filter(([runtime]) => runtimeIDs.has(runtime)))}));
        checks.macos = checks.xcode && identity.aqua && macos.available;
        checks.ios = simulatorResult.code === 0 && runtimeResult.code === 0 && Boolean(destinations.ios);
        checks.visionos = simulatorResult.code === 0 && runtimeResult.code === 0 && Boolean(destinations.visionos);
    } catch (error) {
        provisioningIssue = error.message;
        checks.xcode = checks.macos = checks.ios = checks.visionos = false;
    }
    if (signing === "apple") {
        checks.signing = false;
        if (Array.isArray(provision?.missingSigning)) {
            missingSigning = provision.missingSigning.filter(value => typeof value === "string").map(value => value.slice(0, 1024)).slice(0, 20);
        }
        try {
            if (typeof provision?.keychainPath === "string" && inside(join(userInfo().homedir, "Library/Keychains"), provision.keychainPath) &&
                typeof provision.keychainPassword === "string" && provision.keychainPassword.length > 0 && provision.keychainPassword.length <= 8192) {
                unlockSigning = async () => {
                    const unlocked = await execute("/usr/bin/security", ["unlock-keychain", "-p", provision.keychainPassword, provision.keychainPath], {timeoutSeconds: 30, stopRequested});
                    return unlocked.code === 0 && !unlocked.cancelled && !unlocked.timedOut;
                };
                if (await unlockSigning()) {
                    const identities = await execute("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning", provision.keychainPath], {timeoutSeconds: 30, stopRequested});
                    checks.signing = identities.code === 0 && /\b[1-9][0-9]* valid identities found\b/.test(identities.output);
                }
            }
            if (!checks.signing) { signingIssue = "The dedicated guest signing keychain could not be unlocked or contains no valid signing identity"; }
        } catch (error) { signingIssue = error.message; }
        try {
            if (typeof provision?.proofKey !== "string" || !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(provision.proofKey)) { throw new Error("Guest proof key is missing or malformed"); }
            const fingerprint = (await readSnapshotFile(join(workspace, "Scripts/alchemy_jwt_request_proof_key.sha256"), 100)).toString().trim();
            if (sha256(provision.proofKey) !== fingerprint) { throw new Error("Guest proof key does not match the source fingerprint"); }
            proofKey = provision.proofKey;
        } catch (error) { proofKeyIssue = error.message; }
        checks.proofKey = Boolean(proofKey);
        capabilities.appleSigning = checks.signing ? "available" : "unavailable";
        capabilities.requestProofKey = checks.proofKey ? "available" : "unavailable";
    }
    const simulatorRuntimeDiagnostics = await collectSimulatorRuntimeDiagnostics(runtimeResult, {execute, stopRequested});
    return {report: {checks, versions, macos, destinations, simulators: choices, simulatorRuntimeDiagnostics,
        bootstrap: bootstrapEvidence, pinnedEnvironment, provisioning,
        signingMode: signing, capabilities,
        ...(safariAutomationIssue ? {safariAutomationIssue} : {}),
        ...(provisioningIssue ? {provisioningIssue} : {}), ...(proofKeyIssue ? {proofKeyIssue} : {}),
        ...(signingIssue ? {signingIssue} : {}), ...(missingSigning ? {missingSigning} : {})}, proofKey, unlockSigning};
}

export function requiredPrerequisites(job) {
    if (job.kind === "doctor") {
        return ["bootstrap", "node", "python", "jq", "xcode", "macos", "ios", "visionos",
            ...((job.payload.signing ?? "local") === "apple" ? ["signing", "proofKey"] : [])];
    }
    return [...new Set(createManifest(job).flatMap(stage => stage.requirements))];
}

function credentialCoverage(job, stages, preflight) {
    const signingMode = job.payload.signing ?? "local";
    const manifest = job.kind === "run" ? createManifest(job) : [];
    const outcomes = new Map(stages.map(stage => [stage.id, stage.status]));
    const status = requirement => {
        if (signingMode === "local") { return "not-requested"; }
        const required = manifest.filter(stage => stage.requirements.includes(requirement));
        if (!required.length) { return "not-run"; }
        return preflight?.checks?.[requirement] === true && required.every(stage => outcomes.get(stage.id) === "passed")
            ? "passed" : "incomplete";
    };
    return {appleDevelopmentSigning: status("signing"), productionProofResource: status("proofKey"),
        productionDistributionSigning: "not-verified", osEntitlementIntegration: "not-verified"};
}

export function coverageReport(job, stages, preflight, manifest) {
    const options = job.payload;
    const selected = options.stages.length > 0 || options.onlyTesting.length > 0 || Boolean(options.configuration) ||
        Boolean(options.approvalArgs?.length) || Boolean(options.parserFuzzReplay) || Boolean(options.wireFuzzReplay) ||
        Boolean(options.runtimePlatforms?.length);
    const missingPrerequisites = requiredPrerequisites(job).filter(name => preflight?.checks?.[name] !== true);
    const signingMode = options.signing ?? "local";
    const credentials = credentialCoverage(job, stages, preflight);
    if (job.kind === "doctor") {
        return {scope: "prerequisites", status: preflight && !missingPrerequisites.length ? "complete" : "partial",
            missingPrerequisites, signingMode, credentialCoverage: credentials};
    }
    manifest ??= createManifest(job);
    const outcomes = new Map(stages.map(stage => [stage.id, stage.status]));
    const safariStages = manifest.filter(stage => stage.nativeAudit?.kind === "safari");
    const safari = {status: safariStages.length ? "incomplete" : "not-requested", signingMode,
        stages: safariStages.map(stage => {
            const result = stages.find(result => result.id === stage.id);
            return {id: stage.id, platform: stage.nativeAudit.platform, configuration: stage.nativeAudit.configuration,
                iterations: stage.nativeAudit.iterations, activationMode: stage.nativeAudit.activationMode, status: result?.status ?? "not-run",
                ...(stage.nativeAudit.preparation ? {preparation: stage.nativeAudit.preparation} : {}),
                audited: result?.audit?.ok === true && result.audit.safari?.ok === true};
        }), unattended: options.interactiveSafari ? "not-established" : "requested",
        physicalDevice: "not-verified", hardwareBiometrics: "not-verified", macOSScreenLock: "not-tested"};
    if (safari.stages.length && safari.stages.every(stage => stage.status === "passed" && stage.audited)) { safari.status = "passed"; }
    const incompleteStages = manifest.filter(stage => outcomes.get(stage.id) !== "passed").map(stage => ({id: stage.id, status: outcomes.get(stage.id) ?? "not-run"}));
    const fullSuiteVerified = !options.prepareSafari && !options.interactiveSafari && !selected &&
        stages.length === manifest.length && !incompleteStages.length && !missingPrerequisites.length &&
        safari.status !== "incomplete" && auditResults(stages).status === "passed";
    const preparation = options.prepareSafari ? stages.find(stage => stage.id === "prepare-safari.macos.debug") : undefined;
    return {scope: options.prepareSafari ? "safari-preparation" : selected ? "selected" : "full",
        status: fullSuiteVerified ? "complete" : "partial",
        executionMode: options.interactiveSafari ? "assisted" : options.prepareSafari ? "preparation" : "unattended",
        selectedStageGroups: options.stages.length ? [...options.stages] : ["all"], onlyTesting: [...options.onlyTesting],
        runtimePlatforms: options.runtimePlatforms?.length ? [...options.runtimePlatforms] : ["macos", "ios", "visionos"],
        missingPrerequisites, incompleteStages, fullSuiteVerified, signingMode, credentialCoverage: credentials, safari,
        ...(options.prepareSafari ? {safariPreparation: {status: preparation?.status === "passed" && preparation.audit?.ok === true ? "passed" : "incomplete",
            ...(preparation?.audit?.preparation ? {preparation: preparation.audit.preparation} : {})}} : {})};
}

export async function prepareStageScratch(workspace, runId, stageId) {
    if (!isAbsolute(workspace) || inside(EXCHANGE_PATH, workspace) || await realpath(workspace) !== workspace ||
        typeof runId !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(runId) || runId.includes("..") ||
        typeof stageId !== "string" || !/^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$/.test(stageId) || stageId.includes("..")) {
        throw new Error("Invalid guest-local scratch identity");
    }
    let directory = dirname(workspace);
    if (await realpath(directory) !== directory) { throw new Error("Scratch parent may not traverse symlinks"); }
    for (const component of [".big-wallet-vm-scratch", runId, stageId]) {
        directory = join(directory, component);
        try { await mkdir(directory, {mode: 0o700}); }
        catch (error) { if (error.code !== "EEXIST") { throw error; } }
        const metadata = await lstat(directory);
        if (!metadata.isDirectory() || metadata.isSymbolicLink() || metadata.uid !== process.getuid() ||
            (metadata.mode & 0o077) !== 0 || await realpath(directory) !== directory) {
            throw new Error("Guest scratch must remain private and may not traverse symlinks");
        }
    }
    return directory;
}

export async function readSafariEvidence(path) {
    const maximum = 4 * 1024 * 1024;
    const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
        const info = await file.stat();
        if (!info.isFile() || info.size > maximum) { throw new Error("Safari evidence must be a bounded regular file"); }
        const bytes = Buffer.alloc(maximum + 1);
        let length = 0;
        while (length < bytes.length) {
            const {bytesRead} = await file.read(bytes, length, bytes.length - length, length);
            if (!bytesRead) { break; }
            length += bytesRead;
        }
        if (length > maximum) { throw new Error("Safari evidence exceeded its size limit"); }
        return JSON.parse(bytes.subarray(0, length).toString("utf8"));
    } finally { await file.close(); }
}

export async function auditSafariLog(path, {stopRequested = async () => false} = {}) {
    const maximum = 256 * 1024 * 1024;
    const marker = "app animations complete notification not received";
    const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
        const info = await file.stat();
        if (!info.isFile() || info.size > maximum) { throw new Error("Safari log must be a bounded regular file"); }
        const bytes = Buffer.alloc(64 * 1024);
        let bytesScanned = 0;
        let animationIdleWarnings = 0;
        let carry = "";
        for (;;) {
            if (await stopRequested()) { throw Object.assign(new Error("Safari log auditing was cancelled"), {cancelled: true}); }
            const {bytesRead} = await file.read(bytes, 0, bytes.length, bytesScanned);
            if (!bytesRead) { break; }
            bytesScanned += bytesRead;
            if (bytesScanned > maximum) { throw new Error("Safari log exceeded its size limit"); }
            const chunk = carry + bytes.subarray(0, bytesRead).toString("latin1").toLowerCase();
            let offset = 0;
            for (;;) {
                const found = chunk.indexOf(marker, offset);
                if (found < 0) { break; }
                animationIdleWarnings += 1;
                offset = found + marker.length;
            }
            carry = chunk.slice(-(marker.length - 1));
        }
        const issues = animationIdleWarnings ? [`${animationIdleWarnings} Safari animation-idle warnings in the stage log`] : [];
        return {ok: !issues.length, issues, animationIdleWarnings, bytesScanned};
    } finally { await file.close(); }
}

export async function prepareNativeSimulators(platform, {destinations, artifacts, stageId, execute, writeJSON, stopRequested = async () => false}) {
    const preparation = {platform, status: "running", artifact: `${stageId}.simulators.json`, startedAt: timestamp(), steps: []};
    const invoke = async (args, timeoutSeconds) => {
        if (await stopRequested()) { preparation.status = "cancelled"; throw new Error("Stop requested during simulator preparation"); }
        const step = {command: ["xcrun", "simctl", ...args], log: `${stageId}.simulator-${preparation.steps.length + 1}-${args[0]}.log`, timeoutSeconds};
        preparation.steps.push(step);
        const outcome = await execute("xcrun", ["simctl", ...args], {timeoutSeconds, stopRequested, logPath: join(artifacts, step.log)});
        Object.assign(step, {exitCode: outcome.code, signal: outcome.signal, timedOut: outcome.timedOut, cancelled: outcome.cancelled,
            status: outcome.cancelled ? "cancelled" : outcome.timedOut || outcome.error || outcome.code !== 0 ? "failed" : "passed"});
        if (step.status !== "passed") {
            preparation.status = step.status;
            throw new Error(outcome.cancelled ? "Stop requested during simulator preparation" : outcome.timedOut ?
                `Simulator ${args[0]} timed out after ${timeoutSeconds}s` : outcome.error ?? `Simulator ${args[0]} failed with exit code ${outcome.code}`);
        }
        return outcome.stdout ?? outcome.output;
    };
    try {
        if (!["macos", "ios", "visionos"].includes(platform)) { throw new Error("Unknown native test platform"); }
        const selected = {};
        for (const [name, label] of [["ios", "iOS"], ["visionos", "visionOS"]]) {
            if (destinations[name] === undefined) { continue; }
            const match = new RegExp(`^platform=${label} Simulator,id=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$`, "i").exec(destinations[name]);
            if (!match) { throw new Error(`Invalid selected ${name} simulator destination`); }
            selected[name] = match[1].toUpperCase();
        }
        const target = platform === "macos" ? undefined : selected[platform];
        if (platform !== "macos" && !target) { throw new Error(`Missing selected ${platform} simulator`); }
        preparation.target = target ?? null;
        if (Object.keys(selected).length) {
            const inventory = JSON.parse(await invoke(["list", "devices", "--json"], 60));
            if (!inventory.devices || typeof inventory.devices !== "object" || Array.isArray(inventory.devices) ||
                Object.values(inventory.devices).some(devices => !Array.isArray(devices))) { throw new Error("Invalid simulator device inventory"); }
            const devices = new Map(Object.values(inventory.devices).flat().filter(device => typeof device?.udid === "string")
                .map(device => [device.udid.toUpperCase(), device]));
            for (const udid of new Set(Object.values(selected))) {
                const device = devices.get(udid);
                if (!device || !["Booted", "Booting", "Shutdown"].includes(device.state)) { throw new Error(`Selected simulator ${udid} has no stable boot state`); }
                if (udid !== target && device.state !== "Shutdown") { await invoke(["shutdown", udid], 120); }
            }
            if (target) {
                const device = devices.get(target);
                if (device.isAvailable === false) { throw new Error(`Selected simulator ${target} is unavailable`); }
                if (device.state === "Shutdown") { await invoke(["boot", target], 120); }
                await invoke(["bootstatus", target, "-b"], 300);
            }
        }
        preparation.status = "passed";
    } catch (error) {
        if (preparation.status !== "cancelled") { preparation.status = "failed"; }
        preparation.reason = error.message;
    }
    preparation.finishedAt = timestamp();
    await writeJSON(join(artifacts, preparation.artifact), preparation);
    return preparation;
}

export function pendingStageResults(manifest) {
    return stagePlan(manifest);
}

async function preserveGeneratedArtifact(workspace, artifacts, stageId, path, previousHash) {
    const components = typeof path === "string" ? path.split(sep) : [];
    if (!/^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$/.test(stageId) || stageId.includes("..") ||
        !components.length || components.some(component => !component || component === "." || component === "..")) {
        throw new Error("Invalid generated artifact path");
    }
    const source = join(workspace, path);
    if (await realpath(source) !== source || !(await lstat(source)).isFile()) {
        throw new Error("Generated artifact must be a regular file without symlinks");
    }
    const file = await open(source, constants.O_RDONLY | constants.O_NOFOLLOW);
    let contents;
    try {
        if (!(await file.stat()).isFile()) { throw new Error("Generated artifact must be a regular file"); }
        contents = await file.readFile();
    } finally { await file.close(); }
    const hash = sha256(contents);
    if (hash === previousHash) { return null; }
    if (await realpath(artifacts) !== artifacts) { throw new Error("Artifact directory may not traverse symlinks"); }
    let directory = artifacts;
    for (const component of ["generated", stageId, ...components.slice(0, -1)]) {
        directory = join(directory, component);
        try { await mkdir(directory, {mode: 0o700}); }
        catch (error) { if (error.code !== "EEXIST") { throw error; } }
        if (!(await lstat(directory)).isDirectory() || await realpath(directory) !== directory) {
            throw new Error("Generated artifact directory may not traverse symlinks");
        }
    }
    const artifact = join("generated", stageId, path);
    await writeFile(join(artifacts, artifact), contents, {flag: "wx", mode: 0o600});
    return {source: path, artifact, sha256: hash};
}

async function checkPartialStageArtifacts(stage, result, artifacts) {
    const evidence = stageEvidenceReport(stage);
    if (!evidence) { return; }
    const path = join(artifacts, evidence.path);
    try {
        await readArtifact(path, lstat);
    } catch (error) {
        if (["ENOENT", "ENOTDIR"].includes(error.cause?.code)) { return; }
        throw error;
    }
    result[evidence.field] = evidence.path;
    if (stage.parserFuzzAudit) { await readArtifact(path, verifyParserFuzzArtifacts); }
    else if (stage.mutationAudit) { await readArtifact(path, verifyMutationArtifacts); }
    else if (stage.upgradeAudit) {
        await readArtifact(path, async file => verifyUpgradeArtifacts(dirname(file), await readSafariEvidence(file)));
    } else { await readArchivedJSON(path); }
}

async function checkFailedAuditArtifacts(result, artifacts, commandPassed, inspectResultBundle) {
    const report = result.approvalEvidence ?? result.upgradeEvidence ?? result.parserFuzzEvidence ??
        result.mutationEvidence ?? result.safariEvidence ?? result.preparationResult;
    if (typeof report === "string") {
        try {
            const read = result.mutationEvidence ? async path => JSON.parse(await readMutationFile(path)) : readSafariEvidence;
            await readArtifact(join(artifacts, report), read);
        } catch (error) {
            if (commandPassed || !["ENOENT", "ENOTDIR"].includes(error.cause?.code)) { throw error; }
        }
    }
    if (commandPassed && result.resultBundle) {
        await readArtifact(join(artifacts, result.resultBundle), inspectResultBundle);
        await readArchivedJSON(join(artifacts, `${result.id}.summary.json`));
        await readArchivedJSON(join(artifacts, `${result.id}.tests.json`));
    }
}

export async function executeStages(manifest, {workspace, artifacts, preflight: checked, proofKey, execute: executeCommand = runProcess,
    stopRequested = async () => false, publish = async () => {}, runId, exchange, unlockSigning, writeJSON, hashFile, measureResources = resourceSnapshot,
    auditParserFuzz = auditParserFuzzEvidence, auditMutation = auditMutationEvidence, inspectResultBundle = resultBundleInventory,
    discover = captureTestDiscovery, verifyProducts = verifyDiscoveryProducts}) {
    const queue = [...manifest];
    const results = pendingStageResults(queue);
    const byID = new Map(results.map(result => [result.id, result]));
    await publish(results, queue);
    for (let index = 0; index < queue.length; index++) {
        const stage = queue[index];
        const result = byID.get(stage.id);
        result.resources = {started: measureResources()};
        if (await stopRequested()) {
            result.status = "cancelled";
            result.reason = "Stop requested";
            result.resources.finished = measureResources();
            await publish(results, queue);
            continue;
        }
        const dependencies = stage.dependencies.filter(id => byID.get(id)?.status !== "passed");
        const requirements = stage.requirements.filter(key => checked.checks[key] !== true);
        if (dependencies.length || requirements.length) {
            result.status = "blocked";
            result.reason = {dependencies, requirements};
            if (requirements.includes("safariAutomation")) {
                result.reason.prerequisite = checked.safariAutomationIssue ?? "Run Scripts/test_vm.sh setup to configure unattended guest UI automation.";
            }
            result.resources.finished = measureResources();
            await publish(results, queue);
            continue;
        }
        result.startedAt = timestamp();
        result.status = "running";
        await publish(results, queue);
        let commandPassed = false;
        let interrupted = false;
        const execute = async (command, args, options) => {
            const outcome = await executeCommand(command, args, options);
            if (outcome.logError) {
                result.incompleteArtifacts = true;
                result.artifactError = outcome.logError;
            }
            return outcome;
        };
        try {
            if (stage.requirements.includes("signing") && (!unlockSigning || !await unlockSigning())) { throw new Error("Guest signing keychain could not be unlocked"); }
            if (stage.nativeAudit || stage.nativeDiscovery || stage.preparationResult) {
                result.simulatorPreparation = await prepareNativeSimulators(stage.nativeAudit?.platform ?? stage.nativeDiscovery?.platform ?? "macos", {
                    destinations: checked.destinations, artifacts, stageId: stage.id, execute, writeJSON, stopRequested,
                });
                if (result.simulatorPreparation.status !== "passed") {
                    throw Object.assign(new Error(result.simulatorPreparation.reason), {cancelled: result.simulatorPreparation.status === "cancelled"});
                }
            }
            const scratch = stage.scratchDirectory ? await prepareStageScratch(workspace, runId, stage.id) : undefined;
            if (scratch) { result.scratchDirectory = scratch; }
            const {command, args} = commandForStage(stage, {destinations: checked.destinations, artifacts, scratch});
            if (command === "xcodebuild" && args.includes("BW_VM_VERIFICATION_BUILD=YES")) {
                if (typeof runId !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(runId) || runId.includes("..") || exchange !== EXCHANGE_PATH) {
                    throw new Error("Local verification builds require the active guest job identity");
                }
                args.push(`BW_TEST_VM_RUN_ID=${runId}`, `BW_TEST_VM_EXCHANGE=${exchange}`);
            }
            result.command = [command, ...args];
            result.log = `${stage.id}.log`;
            if (stage.nativeDiscovery) {
                const build = stage.dependencies.map(id => byID.get(id)).find(result => result?.id.startsWith("build-") && result.command);
                if (!build) { throw new Error("Test discovery requires the successful test build command"); }
                result.discovery = await discover({stage, buildCommand: build.command, buildLog: build.log, artifacts,
                    workspace: join(workspace, stage.cwd), destination: checked.destinations[stage.nativeDiscovery.platform], execute, stopRequested});
                result.command = result.discovery.command;
                result.exitCode = 0;
                result.status = "passed";
                const additions = stagesAfterDiscovery(stage, result.discovery.identifiers, result.discovery, new Set(queue.map(stage => stage.id)));
                queue.splice(index + 1, 0, ...additions);
                const pending = pendingStageResults(additions);
                results.splice(index + 1, 0, ...pending);
                for (const added of pending) { byID.set(added.id, added); }
                result.finishedAt = timestamp();
                result.resources.finished = measureResources();
                await publish(results, queue);
                continue;
            }
            const boundDiscovery = stage.discoveryStage ? byID.get(stage.discoveryStage)?.discovery : null;
            if (stage.discoveryStage) {
                if (!boundDiscovery) { throw new Error("Native execution has no bound discovery"); }
                await verifyProducts(boundDiscovery);
            }
            const before = Object.fromEntries(await Promise.all((stage.unchanged ?? []).map(async path => [path, await hashFile(join(workspace, path))])));
            const outcome = await execute(command, args, {
                cwd: join(workspace, stage.cwd), env: {...cleanEnvironment(), ...(stage.env ?? {}),
                    ...(runId && exchange ? {BW_TEST_VM_RUN_ID: runId, BW_TEST_VM_EXCHANGE: exchange} : {}),
                    ...(stage.parserFuzzAudit || stage.mutationAudit ? {
                        BW_TEST_VM_SOURCE_SHA256: (stage.parserFuzzAudit ?? stage.mutationAudit).sourceSHA256,
                    } : {}),
                    ...(stage.proofKey ? {ALCHEMY_JWT_REQUEST_PROOF_KEY: proofKey} : {})},
                logPath: join(artifacts, result.log), timeoutSeconds: stage.timeoutSeconds, stopRequested,
                ...(stage.nativeAudit?.kind === "safari" || stage.preparationResult
                    ? {terminationGraceMilliseconds: SAFARI_TERMINATION_GRACE_MILLISECONDS}
                    : stage.parserFuzzAudit || stage.mutationAudit ? {terminationGraceMilliseconds: HARDENING_TERMINATION_GRACE_MILLISECONDS} : {}),
            });
            result.exitCode = outcome.code;
            result.signal = outcome.signal;
            if ((stage.nativeAudit?.kind === "safari" || stage.preparationResult) && outcome.code === SAFARI_ARTIFACT_ERROR_EXIT_CODE) {
                result.incompleteArtifacts = true;
                result.artifactError ??= "Safari could not publish its finalization or preparation report";
            }
            if (outcome.outputDrainTimedOut) { result.outputDrainTimedOut = true; }
            result.status = outcome.cancelled ? "cancelled" : outcome.timedOut || outcome.error || outcome.code !== 0 ? "failed" : "passed";
            commandPassed = result.status === "passed";
            interrupted = outcome.cancelled || outcome.timedOut;
            if (stage.nativeAudit && !interrupted) {
                result.resultBundle = `${stage.id}.xcresult`;
            }
            if (boundDiscovery) {
                await verifyProducts(boundDiscovery);
                result.productsVerified = true;
            }
            if (!interrupted && (stage.parserFuzzAudit || stage.mutationAudit) && outcome.outputDrainTimedOut) {
                result.status = "failed";
                result.reason = "Hardening stage output did not finish draining";
            }
            if (stage.runtimeTestability && result.status === "passed") {
                result.testability = {modules: stage.runtimeTestability, evidence: "compiled-testable-imports"};
            }
            if (outcome.timedOut) { result.reason = `Timed out after ${stage.timeoutSeconds}s`; }
            if (outcome.error) { result.reason = outcome.error; }
            const evidence = stageEvidenceReport(stage);
            if (evidence && !interrupted && (!stage.approvalReplay || commandPassed)) {
                result[evidence.field] = evidence.path;
                const path = join(artifacts, evidence.path);
                if (stage.approvalAudit) {
                    result.audit = auditApprovalResult(await readSafariEvidence(path), stage.approvalAudit);
                } else if (stage.upgradeAudit) {
                    result.audit = await auditUpgradeEvidence(dirname(path), await readSafariEvidence(path), stage.upgradeAudit,
                        {runId, sourceSHA256: stage.upgradeAudit.sourceSHA256});
                } else if (stage.parserFuzzAudit) {
                    result.audit = await auditParserFuzz(path, {...stage.parserFuzzAudit, runId});
                } else if (stage.mutationAudit) {
                    result.audit = await auditMutation(path, {...stage.mutationAudit, runId});
                }
                if (!stage.approvalReplay && !result.audit.ok) { result.status = "failed"; result.reason = result.audit.issues; }
                if (result.status === "passed") {
                    result.evidenceInventorySHA256 = await readArtifact(dirname(path), directoryInventory);
                }
            }
            if (stage.preparationResult && !interrupted) {
                if (await stopRequested()) { throw Object.assign(new Error("Safari preparation auditing was cancelled"), {cancelled: true}); }
                result.preparationResult = `${stage.id}.safari-preparation.json`;
                const receiptPath = join(artifacts, result.preparationResult);
                result.audit = auditSafariPreparation(await readSafariEvidence(receiptPath), {runId});
                result.preparationSHA256 = await hashFile(receiptPath);
                if (!result.audit.ok) { result.status = "failed"; result.reason = result.audit.issues; }
            }
            if (result.resultBundle) {
                const bundle = join(artifacts, result.resultBundle);
                const {kind} = stage.nativeAudit;
                const sanitizer = sanitizerPolicies[kind];
                let sanitizerLog;
                if (sanitizer) {
                    try {
                        sanitizerLog = await auditSanitizerLog(join(artifacts, result.log), kind, {stopRequested});
                    } catch (error) {
                        if (error.cancelled) { throw error; }
                        if (commandPassed) { result.incompleteArtifacts = true; }
                        sanitizerLog = {ok: false, issues: [`${sanitizer.name} stage log could not be audited: ${String(error.message).slice(0, 2048)}`]};
                    }
                    if (outcome.outputDrainTimedOut) {
                        sanitizerLog.ok = false;
                        sanitizerLog.issues.push(`${sanitizer.name} stage output did not finish draining`);
                    }
                    result.audit = {ok: false, issues: [...sanitizerLog.issues], [`${kind}Log`]: sanitizerLog};
                }
                const auditQuery = async kind => {
                    const outcome = await execute("xcrun", ["xcresulttool", "get", "test-results", kind, "--path", bundle], {timeoutSeconds: 120, stopRequested});
                    if (outcome.cancelled || await stopRequested()) {
                        throw Object.assign(new Error("XCTest result auditing was cancelled"), {cancelled: true});
                    }
                    if (outcome.timedOut || outcome.error || outcome.code !== 0) {
                        throw new Error(`Could not audit XCTest result bundle: ${kind}${outcome.timedOut ? " timed out" : " failed"}`);
                    }
                    return outcome;
                };
                const summaryResult = await auditQuery("summary");
                const treeResult = await auditQuery("tests");
                const summary = JSON.parse(summaryResult.stdout ?? summaryResult.output);
                const tree = JSON.parse(treeResult.stdout ?? treeResult.output);
                await writeJSON(join(artifacts, `${stage.id}.summary.json`), summary);
                await writeJSON(join(artifacts, `${stage.id}.tests.json`), tree);
                result.audit = auditNativeResult(summary, tree, stage.nativeAudit);
                if (sanitizerLog) {
                    result.audit[`${kind}Log`] = sanitizerLog;
                    result.audit.issues.push(...sanitizerLog.issues);
                    result.audit.ok = result.audit.ok && sanitizerLog.ok;
                }
                if (stage.nativeAudit.kind === "safari") {
                    try {
                        result.audit.safariLog = await auditSafariLog(join(artifacts, result.log), {stopRequested});
                    } catch (error) {
                        if (error.cancelled) { throw error; }
                        if (commandPassed) { result.incompleteArtifacts = true; }
                        result.audit.safariLog = {ok: false, issues: [`Safari stage log could not be audited: ${String(error.message).slice(0, 2048)}`]};
                    }
                    result.safariEvidence = `${stage.id}.safari.json`;
                    try {
                        const evidence = await readSafariEvidence(join(artifacts, result.safariEvidence));
                        result.audit.safari = auditSafariResult(evidence, stage.nativeAudit, {runId, stageId: stage.id});
                    } catch (error) {
                        result.audit.safari = {ok: false, issues: [`Safari browser evidence is unavailable: ${String(error.message).slice(0, 2048)}`], scenarioCount: 0, cleanup: "missing"};
                    }
                    result.audit.issues.push(...result.audit.safari.issues);
                    result.audit.issues.push(...result.audit.safariLog.issues);
                    result.audit.ok = result.audit.ok && result.audit.safari.ok && result.audit.safariLog.ok;
                }
                if (!result.audit.ok) { result.status = "failed"; result.reason = result.audit.issues; }
                if (result.status === "passed") { result.resultBundleInventorySHA256 = await readArtifact(bundle, inspectResultBundle); }
            }
            for (const [path, hash] of Object.entries(before)) {
                const generated = await preserveGeneratedArtifact(workspace, artifacts, stage.id, path, hash);
                if (generated) {
                    result.status = "failed";
                    result.reason = `Generated artifact was not current: ${path}`;
                    (result.generatedArtifacts ??= []).push(generated);
                }
            }
        } catch (error) {
            result.status = error.cancelled ? "cancelled" : "failed";
            result.reason = error.message;
            if (error instanceof RunArtifactError) { result.incompleteArtifacts = true; }
        }
        if (result.audit?.incompleteArtifacts === true) { result.incompleteArtifacts = true; }
        const partial = interrupted || (stage.approvalReplay && result.status === "failed" && !commandPassed);
        if (partial || (result.status === "failed" && !result.incompleteArtifacts)) {
            try {
                if (partial) { await checkPartialStageArtifacts(stage, result, artifacts); }
                else { await checkFailedAuditArtifacts(result, artifacts, commandPassed, inspectResultBundle); }
            } catch (error) {
                if (!(error instanceof RunArtifactError)) { throw error; }
                result.incompleteArtifacts = true;
                result.artifactError = [result.artifactError, error.message].filter(Boolean).join("\n");
            }
        }
        result.finishedAt = timestamp();
        result.resources.finished = measureResources();
        await publish(results, queue);
    }
    return results;
}

export async function runJob({job: input, identity, provision, workspace, exchange, artifacts, source, buildVolume,
    bootstrapEvidence, stopRequested, writeJSON, readSnapshotFile, hashFile, inspectPreflight = preflight, runStages = executeStages}) {
    const job = validateJob(input);
    const manifest = job.kind === "run" ? createManifest(job) : [];
    let resolvedManifest = manifest;
    const reportPath = join(artifacts, "result.json");
    const report = {version: 1, runId: job.runId, vmId: job.vmId, kind: job.kind, profile: job.profile, signingMode: job.payload.signing ?? "local", status: "running", startedAt: timestamp(),
        resources: {started: resourceSnapshot()}, identity, source, buildVolume, stages: pendingStageResults(manifest)};
    try {
        await writeJSON(reportPath, report);
        if (job.kind === "run") { await writeJSON(join(artifacts, "resolved-plan.json"), stagePlan(manifest)); }
        if (await stopRequested()) { throw new Error("Run cancelled"); }
        const checked = await inspectPreflight({workspace, identity, provision, bootstrapEvidence, readSnapshotFile,
            signing: report.signingMode, expectedMacOS: job.payload.expectedMacOS, stopRequested});
        report.preflight = checked.report;
        await writeJSON(reportPath, report);
        if (!checked.report.macos.available) { throw new Error("Guest macOS does not match the required version/build or could not be verified"); }
        if (await stopRequested()) { throw new Error("Run cancelled"); }
        if (job.kind === "doctor") {
            const missing = requiredPrerequisites(job).filter(name => checked.report.checks[name] !== true);
            report.status = missing.length ? "failed" : "passed";
            report.summary = {issues: missing.map(key => `Unavailable prerequisite: ${key}`)};
        } else {
            report.stages = await runStages(manifest, {
                workspace, artifacts, preflight: checked.report, proofKey: checked.proofKey, unlockSigning: checked.unlockSigning, stopRequested, runId: job.runId, exchange,
                writeJSON, hashFile, publish: async (stages, queue) => {
                    resolvedManifest = queue;
                    report.stages = structuredClone(stages);
                    await writeJSON(join(artifacts, "resolved-plan.json"), stagePlan(queue));
                    await writeJSON(reportPath, report);
                },
            });
            const {stages: resolved, ...discoveryAudit} = await auditDiscoveryStages(manifest, report.stages, {job, artifacts});
            resolvedManifest = resolved;
            report.discoveryAudit = discoveryAudit;
            report.summary = auditResults(report.stages, discoveryAudit);
            report.status = report.summary.status;
        }
    } catch (error) {
        report.status = await stopRequested() ? "cancelled" : "failed";
        report.error = error.message;
        if (error instanceof RunArtifactError) { report.incompleteArtifacts = true; }
        for (const stage of report.stages) {
            if (!["pending", "running"].includes(stage.status)) { continue; }
            stage.status = report.status === "cancelled" ? "cancelled" : "blocked";
            stage.reason = error.message;
            stage.finishedAt = timestamp();
        }
        if (manifest.length) {
            report.summary = auditResults(report.stages);
            if (report.summary.status === "passed") {
                report.summary.status = report.status;
                report.summary.issues.push(error.message);
            }
        }
    } finally {
        if (report.discoveryAudit?.incompleteArtifacts || report.stages.some(stage => stage.incompleteArtifacts)) {
            report.incompleteArtifacts = true;
        }
        if (report.stages.some(stage => stage.startedAt || stage.status === "passed" || stage.status === "failed")) {
            try {
                const passed = passedRunStages(resolvedManifest, report.stages);
                Object.assign(report, await captureRunArtifacts(passed, report, artifacts));
            } catch (error) {
                if (!(error instanceof RunArtifactError)) { throw error; }
                report.incompleteArtifacts = true;
                report.error ??= error.message;
                report.summary.issues.push(error.message);
                if (report.status === "passed") {
                    report.status = await stopRequested() ? "cancelled" : "failed";
                    report.summary.status = report.status;
                }
            }
        }
        if (report.incompleteArtifacts && report.status === "failed") { report.reason = "guest_artifacts_incomplete"; }
        report.coverage = coverageReport(job, report.stages, report.preflight, resolvedManifest);
        if (job.kind === "run" && (report.status !== "passed" || report.discoveryAudit?.ok !== true)) {
            report.coverage.fullSuiteVerified = false;
            report.coverage.status = "partial";
        }
        report.finishedAt = timestamp();
        report.resources.finished = resourceSnapshot();
        await writeJSON(reportPath, report);
    }
    return report;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
    process.stderr.write("Submit guest jobs with Scripts/test_vm.sh; the installed bootstrap owns guest execution.\n");
    process.exitCode = 2;
}

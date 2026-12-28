import {execFileSync, spawnSync} from "node:child_process";
import {existsSync, readFileSync, readdirSync, realpathSync} from "node:fs";
import {dirname, isAbsolute, join, relative, resolve, sep} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";
import {inspectSwiftPackage, namedInventory} from "./harness_package.mjs";
import {runtimeLibraries as libraries, runtimeTargets as productionTargets, validateRuntimeProducts, validateRuntimeTarget, validateTargetSources} from "./runtime_policy.mjs";
import {configurationNames, filesInPhase, productType, readProject} from "./xcode_project.mjs";

const applicationRoots = ["App iOS", "App macOS", "App visionOS", "Big Wallet Ambient", "Safari Shared", "Safari macOS", "Safari iOS", "Safari visionOS", "Shared"];
const applicationOnlySources = new Set([
    "Shared/Services/ApplicationServices.swift", "Shared/Services/SafariVMApplicationServices.swift",
    "Shared/Wallets/AccountNames.swift", "Shared/Ethereum/Networks.swift", "Shared/Services/ReviewRequester.swift",
]);
export const vmFixtureSources = new Set([
    "Shared/Services/SafariVMFixtures.swift", "Shared/Services/SafariVMApplicationServices.swift",
    "Safari Shared/SafariVMExtensionServices.swift",
]);
const fixtureFileNames = [...vmFixtureSources].map(path => path.slice(path.lastIndexOf("/") + 1));
const fixtureTargetName = /Harness|CrashWorker|UpgradeConsumer|ShippedWalletProducer|TestSupport/;
const protectedSettings = new Set(["BW_VM_FIXTURE_EXCLUDED_SOURCES", "EXCLUDED_SOURCE_FILE_NAMES", "APPLICATION_EXTENSION_API_ONLY"]);

function maskNonCode(source, {strings = true} = {}) {
    let result = "", index = 0;
    const blank = value => value.replace(/[^\n]/g, " ");
    while (index < source.length) {
        if (source.startsWith("//", index)) {
            const end = source.indexOf("\n", index);
            const stop = end < 0 ? source.length : end;
            result += blank(source.slice(index, stop)); index = stop;
        } else if (source.startsWith("/*", index)) {
            const start = index; let depth = 1; index += 2;
            while (index < source.length && depth) {
                if (source.startsWith("/*", index)) { depth += 1; index += 2; }
                else if (source.startsWith("*/", index)) { depth -= 1; index += 2; }
                else { index += 1; }
            }
            if (depth) { throw new Error("Unterminated source comment"); }
            result += blank(source.slice(start, index));
        } else {
            const match = /^(#*)("""|")/.exec(source.slice(index));
            if (!match) { result += source[index++]; continue; }
            const start = index, delimiter = match[2] + match[1];
            index += match[0].length;
            while (index < source.length && !source.startsWith(delimiter, index)) {
                if (source[index] === "\\" && !match[1]) { index += 2; }
                else { index += 1; }
            }
            if (index >= source.length) { throw new Error("Unterminated source string"); }
            index += delimiter.length;
            const value = source.slice(start, index);
            result += strings ? blank(value) : value;
        }
    }
    return result;
}

export function validateRuntimeManifestSource(source) {
    const text = maskNonCode(source, {strings: false});
    if (/BW_SAFARI_VM_TESTING|enable-testing|-package-name|\bpackageAccess\s*:\s*false\b/.test(text)) {
        throw new Error("Runtime manifest contains a forbidden test or package-identity setting");
    }
}

export function validateRuntimePackage({manifest, description}, root) {
    const packageRoot = resolve(root, "Packages/WalletRuntime");
    if (description?.name !== "WalletRuntime" || description.path !== packageRoot ||
        !Array.isArray(description.dependencies) || description.dependencies.length ||
        !Array.isArray(manifest?.dependencies) || manifest.dependencies.length) {
        throw new Error("Runtime must be the expected local package without external dependencies");
    }
    for (const inventory of [manifest.products, description.products]) {
        validateRuntimeProducts(inventory);
    }
    const targets = namedInventory(manifest.targets, "runtime target");
    if (targets.get("WalletRuntimeTestSupport")?.type !== "regular") {
        throw new Error("WalletRuntimeTestSupport must be a regular target");
    }
    const descriptions = namedInventory(description.targets, "described runtime target");
    if (targets.size !== descriptions.size || [...targets.keys()].some(name => !descriptions.has(name))) {
        throw new Error("Runtime target descriptions do not match the evaluated manifest");
    }
    for (const [name, target] of targets) {
        if (!productionTargets.includes(name) && target.type !== "test" && name !== "WalletRuntimeTestSupport") {
            throw new Error(`Unexpected runtime target: ${name}`);
        }
        if (target.packageAccess === false || /-package-name/.test(JSON.stringify(target.settings ?? []))) {
            throw new Error("Runtime compiler package identity may not be overridden");
        }
    }
    for (const name of productionTargets) {
        const target = targets.get(name);
        const described = descriptions.get(name);
        validateRuntimeTarget(target, name);
        const directory = join(packageRoot, "Sources", name);
        if (typeof described?.path !== "string" || resolve(packageRoot, described.path) !== directory ||
            target.path != null && (typeof target.path !== "string" || resolve(packageRoot, target.path) !== directory)) {
            throw new Error(`Production target ${name} has unexpected source membership`);
        }
        validateTargetSources(target, described, packageRoot);
    }
    return true;
}

export function validateRuntimeSource(path, source, {module, application = false} = {}) {
    const code = maskNonCode(source);
    const fail = message => { throw new Error(`${path}: ${message}`); };
    const fixture = application && vmFixtureSources.has(path.split(sep).join("/"));
    if (!fixture && /@testable\b/.test(code)) { fail("Production code may not use @testable"); }
    const imports = [...code.matchAll(/\bimport\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?([A-Za-z_][A-Za-z0-9_]*)/g)].map(match => match[1]);
    if (imports.some(name => /(?:TestSupport|Harness|Tests)$|WalletUpgradeConsumer|ShippedWalletProducer/.test(name))) { fail("Production code imports test or harness support"); }
    const foreignSymbols = [...code.matchAll(/@_silgen_name\b/g)].map(match =>
        /^@_silgen_name\s*\(\s*"([^"\n]+)"\s*\)/.exec(source.slice(match.index))?.[1]);
    const permitsFileLockBinding = module === "WalletStorageSupport" || fixture;
    if (module !== "WalletAuthority" && (imports.includes("CWalletCrypto") || foreignSymbols.some(symbol => !permitsFileLockBinding || symbol !== "flock"))) { fail("Direct private crypto linkage belongs inside Authority"); }
    if (application && imports.includes("WalletStorageSupport")) { fail("Application code imports private storage implementation"); }
    if (module === "WalletDomain" && imports.some(name => !["Foundation", "CoreFoundation", "CryptoKit", "Synchronization"].includes(name))) {
        fail("Domain imports a service or UI module");
    }
    if (module === "WalletAuthority" && imports.some(name => ["WalletNetworking", "WalletFlows"].includes(name))) { fail("Authority imports networking or flows"); }
    if (module === "WalletFlows" && imports.some(name => ["Security", "LocalAuthentication", "WalletStorageSupport", "WalletNetworking"].includes(name))) {
        fail("Flows imports privileged implementation or networking");
    }
    if (module === "WalletNetworking" && imports.some(name => ["WalletAuthority", "WalletFlows", "LocalAuthentication"].includes(name))) {
        fail("Networking imports wallet or signing authority");
    }
    return true;
}

function validateSettingConditions(owner, configurations) {
    const settings = owner["build-settings"] ?? {};
    for (const key of Object.keys(settings)) {
        const name = key.split("[", 1)[0].trim();
        if (!protectedSettings.has(name) || key === name) { continue; }
        if (!configurations.some(configuration => key === `${name}[config=${configuration}]`)) {
            throw new Error(`${owner.name ?? "Project"} has an unsupported build setting condition: ${key}`);
        }
        if (Object.hasOwn(settings, name)) {
            throw new Error(`${owner.name ?? "Project"} mixes unconditional and configuration-specific values for ${name}`);
        }
    }
}

function effectiveSetting(project, target, configuration, name) {
    const key = `${name}[config=${configuration}]`;
    const value = settings => settings?.[key] ?? settings?.[name];
    const words = setting => (Array.isArray(setting) ? setting : [setting ?? ""]).flatMap(word => word.split(/\s+/)).filter(Boolean);
    const inherited = words(value(project["build-settings"]));
    const override = value(target["build-settings"]);
    return override === undefined ? inherited : words(override).flatMap(word => word === "$(inherited)" ? inherited : [word]);
}

function isTestTarget(target) {
    return /test/i.test(productType(target)) || /Tests/.test(target.name);
}

function validateTargetDependencies(project, target) {
    const {dependencies = []} = target;
    if (!Array.isArray(dependencies)) { throw new Error(`${target.name} has invalid target dependencies`); }
    for (const dependency of dependencies) {
        const name = typeof dependency === "string" ? dependency : dependency?.target;
        const platforms = dependency?.platforms;
        if (typeof name !== "string" || !name.trim() || (platforms !== undefined &&
            (!Array.isArray(platforms) || platforms.some(value => typeof value !== "string" || !value.trim())))) {
            throw new Error(`${target.name} has an invalid target dependency`);
        }
        const matches = project.targets.filter(candidate => candidate.name === name);
        if (matches.length !== 1) { throw new Error(`${target.name} cannot resolve target dependency: ${name}`); }
        if (isTestTarget(matches[0]) || fixtureTargetName.test(name)) {
            throw new Error(`${target.name} depends on a fixture/test target: ${name}`);
        }
    }
}

export function validateProjectMembership(project, {root, sourceExists = existsSync, validateSource = () => {}} = {}) {
    const configurations = configurationNames(project);
    validateSettingConditions(project, configurations);
    for (const target of project.targets) {
        const products = new Set();
        const isTest = isTestTarget(target);
        for (const member of target["package-product-members"] ?? []) {
            const name = member["product-name"];
            const key = `${member.package}/${name}`;
            if (products.has(key)) { throw new Error(`${target.name} links a duplicate package product: ${key}`); }
            products.add(key);
            if (!isTest && (!name || /Harness|UpgradeConsumer|ShippedWalletProducer|Tests|TestSupport|WalletStorageSupport|CWalletCrypto/.test(key))) {
                throw new Error(`${target.name} links a private/test product: ${key}`);
            }
        }
        if (isTest) { continue; }
        const nativeExtension = productType(target) === "app-extension";
        if (fixtureTargetName.test(target.name)) { throw new Error(`Xcode production graph contains fixture target ${target.name}`); }
        validateTargetDependencies(project, target);
        validateSettingConditions(target, configurations);
        for (const configuration of configurations) {
            const effective = name => effectiveSetting(project, target, configuration, name);
            if (fixtureFileNames.some(name => !effective("BW_VM_FIXTURE_EXCLUDED_SOURCES").includes(name)) ||
                !effective("EXCLUDED_SOURCE_FILE_NAMES").includes("$(BW_VM_FIXTURE_EXCLUDED_SOURCES)")) {
                throw new Error(`${target.name} must exclude VM fixture sources in ordinary builds`);
            }
            if (nativeExtension && effective("APPLICATION_EXTENSION_API_ONLY").join(" ") !== "YES") {
                throw new Error(`${target.name} must enforce application-extension API availability`);
            }
        }
        const settings = [project["build-settings"], target["build-settings"]];
        if (/CWalletCrypto|WalletStorageSupport|WalletRuntimeHarness|WalletUpgradeHarness|WalletUpgradeConsumer|ShippedWalletProducer|wallet_upgrade|ShippedMain|WalletRuntimeTestSupport/.test(JSON.stringify(settings))) {
            throw new Error(`${target.name} manually links private runtime/test implementation`);
        }
        for (const path of filesInPhase(project, root, target.name, "resources")) {
            if (/(?:^|\/)(?:ShippedMain|wallet_upgrade|WalletUpgradeHarness)(?:\/|$)/.test(path.split(sep).join("/"))) {
                throw new Error(`${target.name} packages an upgrade test artifact`);
            }
        }
        for (const path of filesInPhase(project, root, target.name, "compile-sources")) {
            if (!sourceExists(path)) { throw new Error(`${target.name} compiles a missing source: ${path}`); }
            const local = relative(root, path).split(sep).join("/");
            if (local === ".." || local.startsWith("../") || /^Packages\/WalletRuntime\/Sources\/|^Packages\/Wallet(?:Runtime|Upgrade)Harness\/|^Scripts\/wallet_upgrade\/|(?:^|\/)Tests\//.test(local) || /big_wallet_.*\.(c|h)$|secp256k1\//.test(local)) {
                throw new Error(`${target.name} directly compiles private runtime/test source: ${local}`);
            }
            if (nativeExtension && applicationOnlySources.has(local)) {
                throw new Error(`${target.name} compiles application or native-helper composition: ${local}`);
            }
            validateSource(path, {nativeExtension});
        }
    }
    return true;
}

function filesBelow(root, extension = ".swift") {
    if (!existsSync(root)) { return []; }
    return readdirSync(root, {withFileTypes: true}).flatMap(entry => {
        const path = join(root, entry.name);
        if (["node_modules", ".build", ".git"].includes(entry.name)) { return []; }
        if (entry.isSymbolicLink()) { throw new Error(`Unexpected source symlink: ${path}`); }
        return entry.isDirectory() ? filesBelow(path, extension) : path.endsWith(extension) ? [path] : [];
    });
}

export function checkRuntimeBoundaries(root) {
    const packageRoot = join(root, "Packages/WalletRuntime");
    validateRuntimeManifestSource(readFileSync(join(packageRoot, "Package.swift"), "utf8"));
    validateRuntimePackage(inspectSwiftPackage(root, packageRoot), root);
    for (const [source, fixture] of [
        ["Shared/Ethereum/NetworkCatalog.json", "NetworkCatalog.json"],
        ["Safari Shared/Tests/fixtures/wire_protocol_contract.json", "wire_protocol_contract.json"],
        ["Safari Shared/Tests/fixtures/native_response_contract.json", "native_response_contract.json"],
    ]) {
        if (!readFileSync(join(root, source)).equals(readFileSync(join(packageRoot, "Tests/Support/Fixtures", fixture)))) {
            throw new Error(`Runtime test resource differs from its source: ${fixture}`);
        }
    }
    let count = 0;
    for (const module of productionTargets.filter(name => name !== "CWalletCrypto")) {
        for (const path of filesBelow(join(packageRoot, "Sources", module))) {
            const source = readFileSync(path, "utf8");
            validateRuntimeSource(relative(root, path), source, {module});
            count += 1;
        }
    }
    for (const directory of applicationRoots) {
        for (const path of filesBelow(join(root, directory))) {
            if (relative(root, path).split(sep).includes("Tests")) { continue; }
            validateRuntimeSource(relative(root, path), readFileSync(path, "utf8"), {application: true});
            count += 1;
        }
    }
    validateProjectMembership(readProject(join(root, "Wallet.xcodeproj/project.xcproj")), {root,
        validateSource: (path, {nativeExtension}) => {
            const source = readFileSync(path, "utf8");
            if (path.endsWith(".swift")) { validateRuntimeSource(relative(root, path), source, {application: true}); }
            else if (/#\s*(?:import|include)[^\n]*(?:CWalletCrypto|big_wallet|secp256k1)/.test(source)) {
                throw new Error(`${path}: Application source imports private crypto headers`);
            }
        },
    });
    return count;
}

export function parseOptions(arguments_) {
    const options = {root: resolve(dirname(fileURLToPath(import.meta.url)), ".."), configuration: "debug", checkAPI: false, apiOnly: false};
    for (let index = 0; index < arguments_.length; index += 1) {
        const flag = arguments_[index];
        if (flag === "--check-api" || flag === "--api-only") {
            options.checkAPI = true;
            if (flag === "--api-only") { options.apiOnly = true; }
            continue;
        }
        const name = {"--root": "root", "--package-path": "packagePath", "--configuration": "configuration", "--modules-path": "modulesPath"}[flag];
        const value = arguments_[++index];
        if (!name || !value || value.startsWith("--")) { throw new Error(`Invalid boundary-check argument ${flag}`); }
        options[name] = value;
    }
    options.configuration = options.configuration.toLowerCase();
    if (!["debug", "release"].includes(options.configuration)) { throw new Error("Boundary checks require Debug or Release configuration"); }
    options.root = resolve(options.root);
    options.packagePath = resolve(options.root, options.packagePath ?? "Packages/WalletRuntime");
    return options;
}

function checkOrdinaryImportAPI(options) {
    const binPath = options.modulesPath ? dirname(resolve(options.modulesPath)) : execFileSync("swift", ["build", "--package-path", options.packagePath,
        "--configuration", options.configuration, "--show-bin-path"], {cwd: options.root, encoding: "utf8"}).trim();
    const modules = options.modulesPath ? resolve(options.modulesPath)
        : [join(binPath, "Modules"), binPath].find(path => libraries.every(library => existsSync(join(path, `${library}.swiftmodule`))));
    if (!modules) { throw new Error(`No complete runtime module output exists in ${binPath}`); }
    for (const library of libraries) {
        if (!existsSync(join(modules, `${library}.swiftmodule`))) { throw new Error(`Build ${library} for ${options.configuration} before checking its public boundary`); }
    }
    const fixtureRoot = realpathSync(join(options.packagePath, "BoundaryChecks"));
    const graph = JSON.parse(execFileSync("swift", ["package", "--package-path", options.packagePath,
        "show-dependencies", "--format", "json"], {cwd: options.root, encoding: "utf8"}));
    const packageIdentity = boundaryPackageIdentity(graph);
    const catalog = JSON.parse(readFileSync(join(fixtureRoot, "fixtures.json"), "utf8"));
    if (!Array.isArray(catalog) || !catalog.length || !catalog.some(value => value.succeeds === true) || !catalog.some(value => value.succeeds === false)) { throw new Error("Invalid API boundary fixture inventory"); }
    for (const fixture of catalog) {
        if (typeof fixture.path !== "string" || !/^(?:Positive|Negative)\/[A-Za-z0-9_]+\.swift$/.test(fixture.path) || typeof fixture.succeeds !== "boolean" ||
            fixture.applicationExtension !== undefined && typeof fixture.applicationExtension !== "boolean" ||
            !fixture.succeeds && (typeof fixture.diagnostic !== "string" || !fixture.diagnostic.length)) { throw new Error("Invalid boundary fixture"); }
        const path = join(fixtureRoot, fixture.path);
        const source = readFileSync(path, "utf8");
        if (/@testable|@_spi/.test(maskNonCode(source))) { throw new Error(`API fixture must use ordinary imports: ${fixture.path}`); }
        for (const [scope, flags] of boundaryConsumerContexts(packageIdentity)) {
            const result = spawnSync("swiftc", ["-typecheck", "-target", `${process.arch === "arm64" ? "arm64" : "x86_64"}-apple-macosx26.0`, "-swift-version", "6", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                "-enable-upcoming-feature", "InferIsolatedConformances", ...flags,
                ...boundaryApplicationExtensionFlags(fixture), "-I", modules, path], {cwd: options.root, encoding: "utf8", maxBuffer: 4 * 1024 * 1024});
            if (result.error || result.signal || result.status === null) { throw result.error ?? new Error(`Boundary compiler failed: ${fixture.path}`); }
            const diagnostic = (result.stdout ?? "") + (result.stderr ?? "");
            if (fixture.succeeds ? result.status !== 0 : result.status === 0 || !new RegExp(fixture.diagnostic, "i").test(diagnostic)) {
                throw new Error(`Unexpected ${scope} API boundary result for ${fixture.path}: exit ${result.status}\n${diagnostic}`);
            }
            process.stdout.write(`Runtime ${scope} API boundary ${fixture.succeeds ? "accepted" : "rejected"}: ${fixture.path}\n`);
        }
    }
    return catalog.length;
}

export function boundaryPackageIdentity(graph) {
    if (graph?.name !== "WalletRuntime" || !/^[A-Za-z_][A-Za-z_0-9]*$/.test(graph.identity ?? "") ||
        !Array.isArray(graph.dependencies) || graph.dependencies.length) {
        throw new Error("Resolved runtime package identity is missing or inconsistent");
    }
    return graph.identity;
}

export function boundaryApplicationExtensionFlags(fixture) {
    if (fixture.applicationExtension !== undefined && typeof fixture.applicationExtension !== "boolean") {
        throw new Error("Invalid application-extension fixture context");
    }
    return fixture.applicationExtension === true ? ["-application-extension"] : [];
}

export function boundaryConsumerContexts(packageIdentity) {
    if (!/^[A-Za-z_][A-Za-z_0-9]*$/.test(packageIdentity)) { throw new Error("Invalid compiler package identity"); }
    return [
        ["external", ["-module-name", "WalletExternalBoundaryConsumer"]],
        ["package", ["-module-name", "WalletPackageBoundaryConsumer", "-package-name", packageIdentity]],
    ];
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    const options = parseOptions(process.argv.slice(2));
    execFileSync("/bin/sh", ["-c", '. "$1"; test_vm_require_guest_session', "runtime-boundary-validation", join(options.root, "Scripts/vm/guest_session.sh")], {cwd: options.root, stdio: "inherit"});
    if (!options.apiOnly) {
        const count = checkRuntimeBoundaries(options.root);
        process.stdout.write(`Runtime source boundaries checked: ${count} Swift files.\n`);
    }
    if (options.checkAPI) { checkOrdinaryImportAPI(options); }
}

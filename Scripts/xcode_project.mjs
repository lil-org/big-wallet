import {execFileSync} from "node:child_process";
import {existsSync, readFileSync, realpathSync} from "node:fs";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";

function decodeJSON5(input) {
    return JSON.parse(execFileSync("/usr/bin/plutil", ["-convert", "json", "-o", "-", "--", "-"], {
        input, encoding: "utf8", maxBuffer: 16 * 1024 * 1024,
    }));
}

function projectKey(token) {
    if (token.includes("\\")) { return Object.keys(decodeJSON5("{" + token + ":0}"))[0]; }
    return token.startsWith('"') || token.startsWith("'") ? token.slice(1, -1) : token;
}

function rejectDuplicateKeys(source) {
    const dictionaries = [];
    const tokens = /\/\/[^\r\n\u2028\u2029]*|\/\*.*?\*\/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[{}:]|[^\s{}:,[\]"'/]+/gs;
    let previous;
    for (const [token] of source.matchAll(tokens)) {
        if (token.startsWith("/")) { continue; }
        if (token === "{") { dictionaries.push(new Set()); }
        if (token === "}") { dictionaries.pop(); }
        if (token === ":") {
            const key = projectKey(previous);
            const keys = dictionaries.at(-1);
            if (keys.has(key)) { throw new Error("Duplicate Xcode project key: " + key); }
            keys.add(key);
        }
        previous = token;
    }
}

export function readProject(path) {
    const source = readFileSync(path, "utf8");
    rejectDuplicateKeys(source);
    return decodeJSON5(source);
}

export function configurationNames(project) {
    if (!Array.isArray(project.configurations) || !project.configurations.length) {
        throw new Error("Missing Xcode build configurations");
    }
    const names = project.configurations.map(value => typeof value === "string" ? value : value?.name);
    if (names.some(name => typeof name !== "string" || !name.trim()) || new Set(names).size !== names.length) {
        throw new Error("Invalid or duplicate Xcode build configuration");
    }
    return names;
}

export function productType(target) {
    return target["product-type"] ?? target["full-product-type"]?.replace(/^com\.apple\.product-type\./, "");
}

export function phaseKind(phase) {
    return typeof phase === "string" ? phase : phase.kind;
}

function phaseReferences(project) {
    const references = new Map();
    for (const target of project.targets) {
        for (const phase of target["build-phases"] ?? []) {
            const kind = phaseKind(phase);
            const key = `${target.name}/${kind}`;
            const named = (kind === "copy" || kind === "script") && phase.name;
            const reference = named ? `${key}/${phase.name}` : key;
            references.set(reference, references.has(reference) ? null : key);
            if (phase.id !== undefined) {
                const id = `id:${phase.id}`;
                if (typeof phase.id !== "string" || !phase.id || references.has(id)) {
                    throw new Error(`Invalid or duplicate Xcode build phase ID: ${id}`);
                }
                references.set(id, key);
            }
        }
    }
    return references;
}

export function filesInPhase(project, root, targetName, phase, platform) {
    const targets = project.targets.filter(target => target.name === targetName);
    if (targets.length !== 1) { throw new Error(`Missing or duplicate Xcode target: ${targetName}`); }
    const phases = targets[0]["build-phases"].filter(value => phaseKind(value) === phase);
    if (phases.length !== 1) { throw new Error(`${targetName} must have exactly one ${phase} phase`); }

    const references = phaseReferences(project);
    const requested = `${targetName}/${phase}`;
    const platformID = platform === "visionos" ? "xros" : platform;
    const paths = [];
    const visit = (entries, parent) => {
        for (const entry of entries) {
            const path = entry.path ?? (entry.kind === "variant-group" ? entry.name : "");
            const absolute = path.startsWith("<PROJECT>/")
                ? resolve(root, path.slice("<PROJECT>/".length)) : resolve(parent, path);
            if (entry.kind === "folder") {
                throw new Error("Cannot audit implicit Xcode membership in synchronized folder: " + absolute);
            }
            for (const member of entry["target-membership"] ?? []) {
                const reference = typeof member === "string" ? member : member["build-phase"];
                const resolved = references.get(reference);
                if (!resolved) { throw new Error(`Unresolved Xcode build phase ${reference} for ${absolute}`); }
                if (resolved !== requested) { continue; }
                const {platforms = []} = member;
                if (!Array.isArray(platforms) || platforms.some(id => typeof id !== "string" || !id.trim())) {
                    throw new Error(`Invalid Xcode platform filter for ${absolute}`);
                }
                if (!platformID || !platforms.length || platforms.includes(platformID)) { paths.push(absolute); }
            }
            if (entry.children) { visit(entry.children, absolute); }
        }
    };
    visit(project.files, root);
    return paths;
}

if (process.argv[1] && existsSync(process.argv[1]) && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
    try {
        process.stdout.write(JSON.stringify(readProject(process.argv[2])) + "\n");
    } catch (error) {
        console.error(error.message);
        process.exitCode = 1;
    }
}

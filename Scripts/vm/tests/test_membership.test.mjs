import assert from "node:assert/strict";
import {mkdtemp, rm, writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {fileURLToPath} from "node:url";
import {join} from "node:path";
import test from "node:test";
import {configurationNames, filesInPhase, readProject} from "../../xcode_project.mjs";
import {validateAppTestMembership, validatePackageTestMembership} from "../test_membership.mjs";
import {APP_TEST_CLASS_PLATFORMS, APP_TEST_TARGETS, RUNTIME_TEST_TARGETS} from "../test_policy.mjs";

const root = "/fixture";
const targets = () => RUNTIME_TEST_TARGETS.map(name => ({name, type: "test", path: `Tests/${name}`,
    sources: ["Tests.swift", "TestabilityContract.swift"]}));
const options = {
    root,
    listSources: directory => ["Tests.swift", "TestabilityContract.swift"].map(name => join(directory, name)),
    readSource: path => `@testable import ${path.split("/").at(-2).slice(0, -5)}\n`,
};

test("evaluated package targets must include all regular test sources and testability contracts", () => {
    assert.doesNotThrow(() => validatePackageTestMembership({targets: targets()}, options));
    for (const change of [
        value => value.pop(),
        value => value.push(value[0]),
        value => { value[0].sources.pop(); },
        value => { value[0].sources.push("../Other/Injected.swift"); },
        value => { value[0].path = "Tests/Redirected"; },
        value => { value[0].type = "library"; },
    ]) {
        const value = targets();
        change(value);
        assert.throws(() => validatePackageTestMembership({targets: value}, options));
    }
    assert.throws(() => validatePackageTestMembership({targets: targets()}, {...options,
        readSource: () => "#if DEBUG\n@testable import WalletDomain\n#endif"}), /unconditional/);
});

test("critical app test source membership is checked independently of test enumeration", () => {
    const children = Object.entries(APP_TEST_CLASS_PLATFORMS).map(([suite, platforms]) => ({
        path: `${suite}.swift`,
        "target-membership": platforms.map(platform => `${APP_TEST_TARGETS[platform]}/compile-sources`),
    }));
    const project = {
        files: [{kind: "group", path: "Tests", children}],
        targets: Object.values(APP_TEST_TARGETS).map(name => ({name, "build-phases": ["compile-sources"]})),
    };
    assert.doesNotThrow(() => validateAppTestMembership(project, root));
    const suite = children.find(file => file.path === "WindowAuthenticationSessionTests.swift");
    const phase = "Tests macOS/compile-sources";
    suite["target-membership"] = [{"build-phase": phase, platforms: ["ios", "macos"]}];
    assert.doesNotThrow(() => validateAppTestMembership(project, root));
    for (const members of [[], [phase, phase], [{"build-phase": phase, platforms: ["ios"]}]]) {
        suite["target-membership"] = members;
        assert.throws(() => validateAppTestMembership(project, root), /Tests macOS must compile the critical suite WindowAuthenticationSessionTests/);
    }
});

test("configuration names must identify a single build configuration", () => {
    assert.deepEqual(configurationNames({configurations: ["Debug", {name: "Release", file: "Release.xcconfig"}]}), ["Debug", "Release"]);
    for (const configurations of [[], [null], [{}], [{name: ""}], ["Release", {name: "Release"}]]) {
        assert.throws(() => configurationNames({configurations}), /build configuration/);
    }
});

test("Xcode file membership resolves groups, project paths and per-file build options", () => {
    const project = {
        files: [{kind: "group", path: "Tests", children: [
            {kind: "group", name: "Shared", children: [
                {path: "Test.swift", "target-membership": ["Tests macOS/compile-sources"]},
                {path: "<PROJECT>/Shared/Helpers.swift", "target-membership": [{"build-phase": "Tests macOS/compile-sources"}]},
            ]},
            {path: "Excluded.swift", "target-membership": ["Tests iOS/compile-sources"]},
        ]}],
        targets: ["Tests macOS", "Tests iOS"].map(name => ({name, "build-phases": ["compile-sources"]})),
    };
    const sources = () => filesInPhase(project, root, "Tests macOS", "compile-sources");
    assert.deepEqual(sources(), ["/fixture/Tests/Test.swift", "/fixture/Shared/Helpers.swift"]);
    project.targets[0]["build-phases"] = [];
    assert.throws(sources, /exactly one compile-sources/);
    project.targets.push(project.targets[0]);
    assert.throws(sources, /duplicate Xcode target/);
});

test("phase IDs resolve across targets and resource membership honors platform filters", () => {
    const id = "ABCDEF001234567890ABCDEF";
    const reference = "id:" + id;
    const project = {
        targets: [
            {name: "Safari visionOS", "build-phases": [{kind: "resources", id}]},
            {name: "Safari macOS", "build-phases": ["resources"]},
        ],
        files: [
            {path: "manifest.json", "target-membership": [{"build-phase": reference, platforms: ["xros"]}]},
            {path: "other.json", "target-membership": [{"build-phase": "Safari visionOS/resources", platforms: ["ios"]}]},
            {path: "all.json", "target-membership": [reference, "Safari macOS/resources"]},
        ],
    };
    const resources = () => filesInPhase(project, root, "Safari visionOS", "resources", "visionos");
    assert.deepEqual(resources(), ["/fixture/manifest.json", "/fixture/all.json"]);
    assert.deepEqual(filesInPhase(project, root, "Safari macOS", "resources", "macos"), ["/fixture/all.json"]);
    assert.deepEqual(filesInPhase(project, root, "Safari visionOS", "resources"),
        ["/fixture/manifest.json", "/fixture/other.json", "/fixture/all.json"]);

    const file = project.files[0];
    for (const unsupported of ["id:unknown", "Safari visionOS/resources/Custom"]) {
        file["target-membership"] = [unsupported];
        assert.throws(resources, /Unresolved Xcode build phase/);
    }
    file["target-membership"] = [{"build-phase": reference, platforms: "xros"}];
    assert.throws(resources, /Invalid Xcode platform filter/);
    project.targets[1]["build-phases"] = [{kind: "resources", id}];
    assert.throws(resources, /duplicate Xcode build phase ID/);
});

test("membership validation stops on synchronized folders with implicit sources or resources", () => {
    const project = {
        files: [{kind: "group", path: "Shared", children: [
            {kind: "folder", path: "Services", "target-membership": ["Wallet"]},
        ]}],
        targets: [{name: "Wallet", "build-phases": ["compile-sources", "resources"]}],
    };
    for (const phase of project.targets[0]["build-phases"]) {
        assert.throws(() => filesInPhase(project, root, "Wallet", phase), /synchronized folder: .*Shared\/Services/);
    }
});

const macOS = {skip: process.platform !== "darwin"};

test("the Xcode project includes every required app test suite", macOS, () => {
    const root = fileURLToPath(new URL("../../../", import.meta.url));
    validateAppTestMembership(readProject(join(root, "Wallet.xcodeproj/project.xcproj")), root);
});

test("project decoding rejects duplicate keys in the same dictionary", macOS, async t => {
    const directory = await mkdtemp(join(tmpdir(), "xcproj-keys-"));
    t.after(() => rm(directory, {recursive: true, force: true}));
    const path = join(directory, "project.xcproj");
    await writeFile(path, '{"targets": [{"name": "A", "name": "B"}]}');
    assert.throws(() => readProject(path), /Duplicate Xcode project key: name/);
    await writeFile(path, '{"files": [], "files": [],}');
    assert.throws(() => readProject(path), /Duplicate Xcode project key: files/);
    for (const key of ['"path"', "'path'", "path", String.raw`"pa\u0074h"`, String.raw`'pa\x74h'`]) {
        await writeFile(path, `{"files": [{${key} /* } */ : "a", "path": "b"}]}`);
        assert.throws(() => readProject(path), /Duplicate Xcode project key: path/);
    }
    await writeFile(path, `{targets: [{name: 'ignore "name": 0, }'}, // "name": "{"
        {'name': 'second', /* name: "unused" */},],}`);
    assert.deepEqual(readProject(path).targets.map(target => target.name), ['ignore "name": 0, }', "second"]);
    await writeFile(path, String.raw`{"targets": [{"name": "text { \"name\": 3, }",}, {"name": "b"},],}`);
    assert.deepEqual(readProject(path).targets.map(target => target.name), ['text { "name": 3, }', "b"]);
});

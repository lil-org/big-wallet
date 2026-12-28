import assert from "node:assert/strict";
import {phaseKind, readProject} from "../xcode_project.mjs";

const project = readProject(process.argv[2] ?? new URL("../../Wallet.xcodeproj/project.xcproj", import.meta.url));
const production = new Set([
    "Big Wallet", "Big Wallet Ambient", "Big Wallet iOS", "Big Wallet visionOS",
    "Safari macOS", "Safari iOS", "Safari visionOS",
]);
const resources = "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)";
const required = [
    {
        name: "Remove Legacy Alchemy API Key",
        inputs: [
            "assert_no_bundled_alchemy_key.sh",
            "remove_legacy_alchemy_api_key.sh",
        ],
        output: resources + "/AlchemyAPIKey",
        lines: [
            '/bin/sh "$SRCROOT/Scripts/remove_legacy_alchemy_api_key.sh"',
            '/bin/sh "$SRCROOT/Scripts/assert_no_bundled_alchemy_key.sh" "$TARGET_BUILD_DIR/$FULL_PRODUCT_NAME"',
        ],
    },
    {
        name: "Bundle Alchemy JWT Request Proof Key",
        inputs: [
            "alchemy_jwt_request_proof_key.sha256",
            "alchemy_jwt_request_proof_key_common.sh",
            "alchemy_login_keychain_supervisor.pl",
            "bundle_alchemy_jwt_request_proof_key.sh",
            "validate_alchemy_jwt_request_proof_key.sh",
        ],
        output: resources + "/AlchemyJWTRequestProofKey",
        lines: ['/bin/sh "$SRCROOT/Scripts/bundle_alchemy_jwt_request_proof_key.sh"'],
    },
];
const requiredNames = required.map(phase => phase.name);
const reservedPaths = new Set(required.flatMap(phase => [
    ...phase.inputs.map(file => "$(SRCROOT)/Scripts/" + file), phase.output,
]));

function scriptText(phase) {
    return Array.isArray(phase.script) ? phase.script.join("\n") : phase.script;
}

assert.doesNotMatch(JSON.stringify(project), /Bundle Alchemy API Key|bundle_alchemy_api_key\.sh|ALCHEMY_JWT_REQUEST_PROOF_KEY_FILE/);

for (const target of project.targets) {
    const phases = target["build-phases"];
    const kinds = phases.map(phaseKind);
    const ownsKeys = production.delete(target.name);
    const scriptNames = phases.map((phase, index) => kinds[index] === "script" ? phase.name : undefined);
    for (const name of requiredNames) {
        assert.equal(scriptNames.filter(value => value === name).length, ownsKeys ? 1 : 0, target.name + " / " + name);
    }

    for (const phase of phases) {
        if (phaseKind(phase) !== "script" || requiredNames.includes(phase.name)) { continue; }
        const context = target.name + " / " + phase.name;
        const paths = [...(phase["input-paths"] ?? []), ...(phase["output-paths"] ?? [])];
        for (const path of paths) {
            assert.ok(!reservedPaths.has(path), `${context} reuses reserved Alchemy path ${path}`);
        }
        assert.doesNotMatch(scriptText(phase), /\b(?:remove_legacy_alchemy_api_key|assert_no_bundled_alchemy_key|bundle_alchemy_jwt_request_proof_key)\.sh\b/,
            `${context} duplicates an Alchemy packaging command`);
    }
    if (!ownsKeys) { continue; }

    const index = kinds.indexOf("resources");
    assert.equal(kinds.filter(kind => kind === "resources").length, 1, target.name);
    assert.deepEqual(scriptNames.slice(index + 1, index + 1 + required.length), requiredNames, target.name);
    for (const [offset, expected] of required.entries()) {
        const phase = phases[index + 1 + offset];
        const context = target.name + " / " + phase.name;
        assert.equal(phase.kind, "script", context);
        assert.equal(phase.shell, "/bin/sh", context);
        assert.equal(phase["run-on-every-build"], true, context);
        assert.equal(phase["log-environment-variables"] ?? false, false, context);
        assert.deepEqual(phase["input-paths"].toSorted(), expected.inputs.map(file => "$(SRCROOT)/Scripts/" + file), context);
        assert.deepEqual(phase["output-paths"], [expected.output], context);
        assert.equal(scriptText(phase), ["set -e", ...expected.lines, ""].join("\n"), context);
    }
}
assert.equal(production.size, 0, "Missing production targets: " + [...production].join(", "));

import assert from "node:assert/strict";
import test from "node:test";
import {auditNativeResult, auditResults, tsanDiagnostics} from "../result_audit.mjs";

const identifiers = ["AccountPreviewStateTests/testFirst", "AccountPreviewStateTests/testSecond"];
const policy = {kind: "tsan", platform: "macos", configuration: "Debug", filtered: true,
    requiredTests: identifiers.map(name => `Tests macOS/${name}`)};
const summary = passed => ({totalTestCount: passed, passedTests: passed, failedTests: 0, skippedTests: 0});
const tree = (names = identifiers, target = "Tests macOS") => ({testNodes: [{nodeType: "Unit test bundle", name: target,
    children: names.map(name => ({nodeType: "Test Case", nodeIdentifier: `${name}()`, result: "Passed"}))}]});

test("app TSan accepts every selected method exactly once with qualified or bundle-relative identifiers", () => {
    for (const names of [identifiers, policy.requiredTests]) {
        const audit = auditNativeResult(summary(names.length), tree(names), policy);
        assert.equal(audit.ok, true);
        assert.deepEqual(audit.issues, []);
    }
});

test("app TSan rejects missing, duplicate, and unexpected methods even when every reported test passes", () => {
    for (const names of [identifiers.slice(0, 1), [...identifiers, identifiers[0]],
        [...identifiers, "UnselectedTests/testUnexpected"]]) {
        const audit = auditNativeResult(summary(names.length), tree(names), policy);
        assert.equal(audit.ok, false, names.join(","));
        assert.ok(audit.issues.some(issue => /must execute exactly once|Unexpected threadsanitizer test/.test(issue)));
    }
});

test("app TSan requires a nonempty unique method inventory and matching bundle identity", () => {
    for (const requiredTests of [undefined, [], [policy.requiredTests[0], policy.requiredTests[0]],
        ["Tests macOS/AccountPreviewStateTests"], ["OtherTarget/AccountPreviewStateTests/testFirst"], [null]]) {
        const audit = auditNativeResult(summary(2), tree(), {...policy, requiredTests});
        assert.equal(audit.ok, false);
        assert.ok(audit.issues.includes("ThreadSanitizer audit requires a nonempty, unique expected-test inventory"));
    }
    for (const names of [identifiers, policy.requiredTests]) {
        const audit = auditNativeResult(summary(2), tree(names, "OtherTarget"), policy);
        assert.equal(audit.ok, false);
    }
    const mismatched = auditNativeResult(summary(2), tree(policy.requiredTests, "OtherTarget"), policy);
    assert.ok(mismatched.issues.some(issue => issue.startsWith("ThreadSanitizer test bundle does not match its identifier")));
});

test("TSan audits reject malformed warnings and sanitizer findings while retaining unrelated warnings", () => {
    const check = runtimeWarnings => auditNativeResult({...summary(2), runtimeWarnings}, tree(), policy);
    const qos = {issueType: "Runtime Warning", message: "Thread waiting on a lower QoS thread", sourceURL: "file:///ThreadSanitizer.swift"};
    assert.equal(check([qos]).ok, true);
    for (const runtimeWarnings of [null, {}, [null], [{message: ""}], [{message: "warning", issueType: 42}]]) {
        assert.equal(check(runtimeWarnings).ok, false);
    }
    for (const warning of [{issueType: "Thread Sanitizer", message: "Concurrent write"},
        {issueType: "ThreadSanitizer", warningText: "Data race"},
        {issueType: "Runtime Warning", message: "Data race in concurrent access"},
        {issueType: "Runtime Warning", message: "ThreadSanitizer: data race"},
        {warningText: "WARNING: ThreadSanitizer: Swift access race"}]) {
        assert.ok(check([qos, warning]).issues.includes("ThreadSanitizer diagnostic in XCTest runtime warnings"));
    }
});

test("TSan diagnostics distinguish warnings and runtime failures from normal instrumentation logs", () => {
    assert.deepEqual(tsanDiagnostics("xcodebuild -enableThreadSanitizer YES\nDYLD_INSERT_LIBRARIES=/fixture/libclang_rt.tsan_osx_dynamic.dylib"), []);
    for (const text of ["==1234==WARNING: ThreadSanitizer: data race", "SUMMARY: ThreadSanitizer: lock-order-inversion",
        "Thread Sanitizer: Swift access race", "ThreadSanitizer: reported 2 warnings", "ThreadSanitizer CHECK failed",
        "file.swift:41: runtime warning: Swift access race in worker",
        "FATAL: ThreadSanitizer: unexpected memory mapping", "ThreadSanitizer: failed to allocate",
        "dyld: Library not loaded: @rpath/libclang_rt.tsan_osx_dynamic.dylib"]) {
        assert.ok(tsanDiagnostics(text).length, text);
    }
});

test("aggregate TSan results require passing XCTest and diagnostic audits", () => {
    const stage = {id: "tsan.focused", status: "passed", nativeAudit: policy,
        audit: {...auditNativeResult(summary(2), tree(), policy), tsanLog: {ok: true}}};
    assert.equal(auditResults([stage]).status, "passed");
    for (const audit of [undefined, {...stage.audit, ok: false}, {ok: true}, {ok: true, tsanLog: {ok: false}}]) {
        const result = auditResults([{...stage, audit}]);
        assert.equal(result.status, "failed");
        assert.ok(result.issues.includes("tsan.focused has no passing ThreadSanitizer diagnostic audit"));
    }
});

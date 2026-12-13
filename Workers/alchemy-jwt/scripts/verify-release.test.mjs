import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { Readable } from "node:stream";
import { test } from "node:test";

import { PINNED_CF_PATH } from "./production-contract.mjs";
import {
  assertExpectedProductionDeployment,
  assertRemoteObservabilityPolicy,
  executeReleaseVerification,
  parseDeploymentStatus,
  parseReleaseVerificationArguments,
  releaseVerificationEnvironment,
  releaseVerificationMain,
  readRemoteScriptSettings,
  runPinnedDeploymentStatus,
  SafeReleaseVerificationError,
} from "./verify-release.mjs";

const VERSION = "db7cd8d3-4425-4fe7-8c81-01bf963b6067";
const OTHER_VERSION = "f1bc23fe-48a6-487b-b42f-f5f0fef1a1c9";
const ACCOUNT_ID = "e25f90fc073ea309b54b8b5144bf28e0";
const OPTIONS = {
  help: false,
  expectedKid: "expected-test-kid",
  expectedVersion: VERSION,
};
const WORKER_DIRECTORY = "/protected/release/worker";
const STATUS_ARGUMENTS = [
  PINNED_CF_PATH,
  "workers",
  "deployments",
  "list",
  "--page=1",
  "--per-page=1",
  "--worker=alchemy-jwt-proxy",
];

function deployment(versions = [{ version_id: VERSION, percentage: 100 }]) {
  return { id: "deployment-id", versions };
}

function statusBytes(versions) {
  return Buffer.from(JSON.stringify({ deployments: [deployment(versions)] }));
}

function settingsEnvelope(overrides = {}) {
  return {
    success: true,
    errors: [],
    result: {
      observability: {
        enabled: true,
        head_sampling_rate: 1,
        logs: {
          enabled: true,
          head_sampling_rate: 1,
          persist: true,
          invocation_logs: false,
        },
        traces: {
          enabled: false,
          persist: true,
          head_sampling_rate: 0.01,
        },
        ...overrides,
      },
    },
  };
}

function snapshot(onCleanup = () => undefined) {
  return {
    configPath: `${WORKER_DIRECTORY}/cloudflare.config.ts`,
    workerDirectory: WORKER_DIRECTORY,
    verify: async () => undefined,
    cleanup: async () => onCleanup(),
  };
}

test("release verifier accepts only the two fixed attestation options", () => {
  assert.deepEqual(
    parseReleaseVerificationArguments([
      "--expected-kid",
      OPTIONS.expectedKid,
      "--expected-version",
      VERSION,
    ]),
    OPTIONS,
  );
  for (const arguments_ of [
    [],
    ["--worker-name", "attacker"],
    ["--account-id", ACCOUNT_ID],
    ["--cloudflare-api-url", "https://attacker.invalid"],
    ["--catalog", "/tmp/catalog.json"],
    ["--version-override"],
    ["--expected-version", VERSION.toUpperCase()],
    ["--app-proof-key-file", "/legacy/key"],
  ]) {
    assert.throws(
      () => parseReleaseVerificationArguments(arguments_),
      SafeReleaseVerificationError,
    );
  }
});

test("release verifier requires exactly the pinned version at 100 percent", () => {
  const parsed = parseDeploymentStatus(statusBytes());
  assert.doesNotThrow(() =>
    assertExpectedProductionDeployment(parsed, VERSION),
  );

  for (const invalid of [
    deployment([]),
    deployment([{ version_id: VERSION, percentage: 0 }]),
    deployment([{ version_id: VERSION, percentage: "100" }]),
    deployment([{ version_id: OTHER_VERSION, percentage: 100 }]),
    deployment([
      { version_id: VERSION, percentage: 50 },
      { version_id: OTHER_VERSION, percentage: 50 },
    ]),
    { versions: null },
  ]) {
    assert.throws(
      () => assertExpectedProductionDeployment(invalid, VERSION),
      SafeReleaseVerificationError,
    );
  }
  for (const invalid of [
    Buffer.alloc(0),
    Buffer.from("[]"),
    Buffer.from("{"),
    Buffer.from(JSON.stringify({ deployments: [] })),
    Buffer.from(JSON.stringify({ deployments: [null] })),
    Buffer.from(JSON.stringify({ deployments: [deployment(), deployment()] })),
  ]) {
    assert.throws(
      () => parseDeploymentStatus(invalid),
      SafeReleaseVerificationError,
    );
  }
});

test("release verifier accepts only one Cloudflare API token auth mode", () => {
  const environment = releaseVerificationEnvironment({
    CLOUDFLARE_API_TOKEN: "scoped-token",
    CLOUDFLARE_ACCOUNT_ID: "overridden",
    PATH: "/usr/bin",
  }, ACCOUNT_ID);
  assert.equal(environment.CLOUDFLARE_ACCOUNT_ID, ACCOUNT_ID);
  assert.equal(environment.CLOUDFLARE_API_TOKEN, "scoped-token");
  assert.equal(environment.PATH, "/usr/bin");
  assert.equal(environment.CLOUDFLARE_API_KEY, undefined);
  assert.equal(environment.CLOUDFLARE_EMAIL, undefined);
  assert.equal(environment.CLOUDFLARE_API_USER_SERVICE_KEY, undefined);

  for (const parentEnvironment of [
    {},
    { CLOUDFLARE_API_TOKEN: "" },
    {
      CLOUDFLARE_API_TOKEN: "scoped-token",
      CLOUDFLARE_API_KEY: "legacy-key",
    },
    {
      CLOUDFLARE_API_TOKEN: "scoped-token",
      CLOUDFLARE_EMAIL: "owner@example.com",
    },
    {
      CLOUDFLARE_API_TOKEN: "scoped-token",
      CLOUDFLARE_API_USER_SERVICE_KEY: "legacy-service-key",
    },
  ]) {
    assert.throws(
      () => releaseVerificationEnvironment(parentEnvironment, ACCOUNT_ID),
      SafeReleaseVerificationError,
    );
  }
});

test("the pinned status reader runs only the first deployment query", async () => {
  let launches = 0;
  const request = {
    arguments_: STATUS_ARGUMENTS,
    accountId: ACCOUNT_ID,
    workingDirectory: WORKER_DIRECTORY,
    parentEnvironment: { CLOUDFLARE_API_TOKEN: "scoped-token" },
    spawnProcess: (executable, args, options) => {
      launches += 1;
      assert.equal(executable, process.execPath);
      assert.deepEqual(args, STATUS_ARGUMENTS);
      assert.equal(options.cwd, WORKER_DIRECTORY);
      assert.equal(options.env.CLOUDFLARE_ACCOUNT_ID, ACCOUNT_ID);
      assert.equal(options.shell, false);
      const child = new EventEmitter();
      child.stdout = Readable.from([statusBytes()]);
      child.stderr = Readable.from([Buffer.from("result_info: {}\n")]);
      queueMicrotask(() => child.emit("close", 0));
      return child;
    },
  };
  assert.deepEqual(await runPinnedDeploymentStatus(request), statusBytes());
  for (const overrides of [
    { arguments_: STATUS_ARGUMENTS.with(3, "create") },
    { arguments_: STATUS_ARGUMENTS.with(4, "--page=2") },
    { arguments_: STATUS_ARGUMENTS.with(6, "--profile=attacker") },
    { arguments_: [...STATUS_ARGUMENTS, "--local"] },
    { accountId: "invalid" },
  ]) {
    await assert.rejects(
      runPinnedDeploymentStatus({ ...request, ...overrides }),
      SafeReleaseVerificationError,
    );
  }
  assert.equal(launches, 1);
});

test("remote settings require disabled traces and the intended log policy", () => {
  assert.doesNotThrow(() =>
    assertRemoteObservabilityPolicy(settingsEnvelope()),
  );
  for (const invalid of [
    settingsEnvelope({ traces: { enabled: true } }),
    settingsEnvelope({ traces: undefined }),
    settingsEnvelope({ traces: null }),
    settingsEnvelope({ logs: { enabled: false } }),
    settingsEnvelope({
      logs: {
        enabled: true,
        head_sampling_rate: 0.5,
        invocation_logs: false,
      },
    }),
    settingsEnvelope({
      logs: {
        enabled: true,
        head_sampling_rate: 1,
        invocation_logs: true,
      },
    }),
    settingsEnvelope({ enabled: false }),
    { success: false, errors: [], result: {} },
  ]) {
    assert.throws(
      () => assertRemoteObservabilityPolicy(invalid),
      SafeReleaseVerificationError,
    );
  }
});

test("remote settings use only the fixed read-only Cloudflare API request", async () => {
  let observedURL;
  let observedInit;
  const result = await readRemoteScriptSettings({
    accountId: ACCOUNT_ID,
    workerName: "alchemy-jwt-proxy",
    apiToken: "scoped-token",
    fetchImplementation: async (url, init) => {
      observedURL = new URL(url);
      observedInit = init;
      return new Response(JSON.stringify(settingsEnvelope()), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    },
  });
  assert.equal(
    observedURL.href,
    `https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/workers/scripts/alchemy-jwt-proxy/script-settings`,
  );
  assert.equal(observedInit.method, "GET");
  assert.equal(observedInit.redirect, "error");
  assert.equal(observedInit.headers.Authorization, "Bearer scoped-token");
  assert.equal(result.result.observability.traces.enabled, false);

  await assert.rejects(
    readRemoteScriptSettings({
      accountId: ACCOUNT_ID,
      workerName: "alchemy-jwt-proxy",
      apiToken: "scoped-token",
      fetchImplementation: async () => new Response(null, { status: 403 }),
    }),
    (error) =>
      error instanceof SafeReleaseVerificationError &&
      error.message === "remote Worker settings request failed",
  );
});

test("release verification checks status and settings before live probes", async () => {
  const events = [];
  const parentEnvironment = {
    ALCHEMY_JWT_REQUEST_PROOF_KEY: "proof-key-sentinel",
    CLOUDFLARE_API_TOKEN: "scoped-token",
  };
  const result = await executeReleaseVerification(OPTIONS, {
    parentEnvironment,
    contractLoader: async () => ({
      workerName: "alchemy-jwt-proxy",
      accountId: ACCOUNT_ID,
    }),
    snapshotFactory: async () => snapshot(() => events.push("cleanup")),
    deploymentStatusRunner: async ({
      arguments_,
      accountId,
      workingDirectory,
      parentEnvironment,
    }) => {
      events.push("status");
      assert.deepEqual(arguments_, STATUS_ARGUMENTS);
      assert.equal(accountId, ACCOUNT_ID);
      assert.equal(workingDirectory, WORKER_DIRECTORY);
      assert.equal(parentEnvironment.CLOUDFLARE_API_TOKEN, "scoped-token");
      return statusBytes();
    },
    scriptSettingsReader: async ({ accountId, workerName, apiToken }) => {
      events.push("settings");
      assert.equal(accountId, ACCOUNT_ID);
      assert.equal(workerName, "alchemy-jwt-proxy");
      assert.equal(apiToken, "scoped-token");
      return settingsEnvelope();
    },
    proofKeyReader: async ({ environment }) => {
      assert.equal(environment, parentEnvironment);
      assert.equal(
        environment.ALCHEMY_JWT_REQUEST_PROOF_KEY,
        "proof-key-sentinel",
      );
      delete environment.ALCHEMY_JWT_REQUEST_PROOF_KEY;
      return Buffer.alloc(32, 0xa5);
    },
    liveVerifier: async (options, { readProofKey }) => {
      events.push("live");
      assert.deepEqual(options, OPTIONS);
      const proofKey = await readProofKey();
      assert.deepEqual(proofKey, Buffer.alloc(32, 0xa5));
      proofKey.fill(0);
      return { probeCount: 9, canary: { ok: true } };
    },
  });
  assert.deepEqual(events, ["status", "cleanup", "settings", "live"]);
  assert.equal(result.live.canary.ok, true);
  assert.equal(parentEnvironment.CLOUDFLARE_API_TOKEN, undefined);
  assert.equal(
    parentEnvironment.ALCHEMY_JWT_REQUEST_PROOF_KEY,
    undefined,
  );
});

test("deployment mismatch blocks public probes", async () => {
  let liveCalled = false;
  await assert.rejects(
    executeReleaseVerification(OPTIONS, {
      parentEnvironment: { CLOUDFLARE_API_TOKEN: "scoped-token" },
      contractLoader: async () => ({
        workerName: "alchemy-jwt-proxy",
        accountId: ACCOUNT_ID,
      }),
      snapshotFactory: async () => snapshot(),
      deploymentStatusRunner: async () =>
        statusBytes([
          { version_id: OTHER_VERSION, percentage: 100 },
        ]),
      scriptSettingsReader: async () => {
        assert.fail("deployment mismatch must block settings verification");
      },
      liveVerifier: async () => {
        liveCalled = true;
      },
    }),
    SafeReleaseVerificationError,
  );
  assert.equal(liveCalled, false);
});

test("remote settings API failure blocks public probes", async () => {
  let liveCalled = false;
  await assert.rejects(
    executeReleaseVerification(OPTIONS, {
      parentEnvironment: { CLOUDFLARE_API_TOKEN: "scoped-token" },
      contractLoader: async () => ({
        workerName: "alchemy-jwt-proxy",
        accountId: ACCOUNT_ID,
      }),
      snapshotFactory: async () => snapshot(),
      deploymentStatusRunner: async () => statusBytes(),
      scriptSettingsReader: async () => {
        throw new SafeReleaseVerificationError(
          "remote Worker settings request failed",
        );
      },
      liveVerifier: async () => {
        liveCalled = true;
      },
    }),
    SafeReleaseVerificationError,
  );
  assert.equal(liveCalled, false);
});

test("release verifier reports success without printing the kid", async () => {
  const output = [];
  assert.equal(
    await releaseVerificationMain([
      "--expected-kid",
      OPTIONS.expectedKid,
      "--expected-version",
      VERSION,
    ], {
      stdout: (message) => output.push(message),
      executor: async () => ({
        live: { probeCount: 9, canary: { ok: true } },
      }),
    }),
    0,
  );
  assert.match(
    output.join(""),
    /traffic=100 traces=disabled probes=9 eth-mainnet=ok/u,
  );
  assert.doesNotMatch(output.join(""), /expected-test-kid/u);
});

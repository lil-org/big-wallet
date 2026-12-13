import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import {
  access,
  mkdir,
  mkdtemp,
  readFile,
  rename,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, test } from "node:test";

import {
  assertProductionObservabilityPolicy,
  createProtectedProductionSnapshot,
  isValidWorkerName,
  loadProductionCloudflareEnvironment,
  loadProductionCloudflareContract,
  PINNED_CF_PATH,
  PINNED_CF_VERSION,
  productionCloudflareArguments,
  productionCloudflareEnvironment,
  PRODUCTION_CF_CONFIG_PATH,
  SafeProductionCloudflareError,
  spawnPinnedProductionCloudflare,
} from "./production-contract.mjs";
import {
  assertCurrentDeployment,
  executeRollout,
  parseRolloutArguments,
  rolloutMain,
  SafeRolloutError,
} from "./production-rollout.mjs";

const FIRST_VERSION = "db7cd8d3-4425-4fe7-8c81-01bf963b6067";
const SECOND_VERSION = "f1bc23fe-48a6-487b-b42f-f5f0fef1a1c9";
const THIRD_VERSION = "6ac1816b-1a72-4715-9d96-08f8f85467bb";
const SNAPSHOT_WORKER_DIRECTORY = "/protected/rollout/worker";
const SNAPSHOT_CONFIG_PATH =
  `${SNAPSHOT_WORKER_DIRECTORY}/cloudflare.config.ts`;
const temporaryDirectories = [];
const TEST_CLOUDFLARE_ENVIRONMENT = {
  CLOUDFLARE_API_TOKEN: "scoped-token",
};
const testCloudflareEnvironmentLoader = async () =>
  TEST_CLOUDFLARE_ENVIRONMENT;

afterEach(async () => {
  await Promise.all(
    temporaryDirectories.splice(0).map((path) =>
      rm(path, { recursive: true, force: true }),
    ),
  );
});

function fixedSnapshot(cleanup = async () => undefined) {
  return {
    configPath: SNAPSHOT_CONFIG_PATH,
    workerDirectory: SNAPSHOT_WORKER_DIRECTORY,
    verify: async () => undefined,
    cleanup,
  };
}

async function sourceFixture() {
  const sourceDirectory = await mkdtemp(
    join(tmpdir(), "alchemy-jwt-rollout-source-"),
  );
  temporaryDirectories.push(sourceDirectory);
  await mkdir(join(sourceDirectory, "src"));
  await writeFile(
    join(sourceDirectory, "src", "index.ts"),
    "export default {};\n",
  );
  const configPath = join(sourceDirectory, "cloudflare.config.ts");
  const configBytes = await readFile(PRODUCTION_CF_CONFIG_PATH);
  await writeFile(configPath, configBytes);
  const contract = await loadProductionCloudflareContract({ configPath });
  return { sourceDirectory, configPath, configBytes, contract };
}

test("Worker names follow the production 1-63 character contract", () => {
  for (const name of ["a", "worker-1", `a${"b".repeat(62)}`]) {
    assert.equal(isValidWorkerName(name), true);
  }
  for (const name of [
    "",
    "-worker",
    "worker-",
    "Worker",
    "worker_name",
    `a${"b".repeat(63)}`,
  ]) {
    assert.equal(isValidWorkerName(name), false);
  }
});

test("production configuration derives the checked-in Worker name", async () => {
  const contract = await loadProductionCloudflareContract();
  assert.equal(contract.workerName, "alchemy-jwt-proxy");
  assert.equal(contract.accountId, "e25f90fc073ea309b54b8b5144bf28e0");
  assert.equal(contract.rawConfig.worker.compatibilityDate, "2026-07-18");
  assert.deepEqual(contract.rawConfig.worker.compatibilityFlags, ["nodejs_compat"]);
  assert.match(contract.configPath, /\/cloudflare\.config\.ts$/u);
  assert.deepEqual(
    contract.configBytes,
    await readFile(PRODUCTION_CF_CONFIG_PATH),
  );
});

test("production observability requires explicit trace disablement", () => {
  const valid = {
    observability: {
      enabled: true,
      logs: {
        enabled: true,
        headSamplingRate: 1,
        invocationLogs: false,
      },
      traces: { enabled: false },
    },
  };
  assert.doesNotThrow(() => assertProductionObservabilityPolicy(valid));

  for (const observability of [
    undefined,
    true,
    {
      enabled: true,
      logs: valid.observability.logs,
    },
    {
      enabled: true,
      logs: valid.observability.logs,
      traces: { enabled: true },
    },
    {
      enabled: true,
      logs: valid.observability.logs,
      traces: { enabled: false, headSamplingRate: 0 },
    },
    {
      enabled: true,
      logs: {
        ...valid.observability.logs,
        invocationLogs: true,
      },
      traces: { enabled: false },
    },
  ]) {
    assert.throws(
      () => assertProductionObservabilityPolicy({ observability }),
      SafeProductionCloudflareError,
    );
  }
});

test("production configuration rejects dynamic or ambiguous targets", async () => {
  const { configPath, configBytes } = await sourceFixture();
  const valid = configBytes.toString("utf8");
  for (const modified of [
    valid.replace('"alchemy-jwt-proxy"', "process.env.WORKER_NAME"),
    valid.replace("accountId:", 'accountId: "other", accountId:'),
    valid.replace("entrypoint,", 'entrypoint: "../other.ts",'),
    valid.replace("cf/config", "./other.ts"),
    valid.replace("previews: false", "previews: true"),
    valid.replace("workersDev: false", "workersDev: true"),
    valid.replace("previewUrls: false", "previewUrls: true"),
    valid.replace('bindings.text("21600")', 'bindings.text("300")'),
    valid.replace("bindings.secret()", 'bindings.text("value")'),
    valid.replace("bindings.versionMetadata()", "bindings.secret()"),
    valid.replace("invocationLogs: false", "invocationLogs: true"),
    valid + "process.exit(1);",
  ]) {
    assert.notEqual(modified, valid);
    await writeFile(configPath, modified);
    await assert.rejects(
      loadProductionCloudflareContract({ configPath }),
      SafeProductionCloudflareError,
    );
  }
});

test("rollout parser exposes only the fixed production commands", () => {
  assert.deepEqual(parseRolloutArguments(["deployments-list"]), {
    command: "deployments-list",
  });
  assert.deepEqual(parseRolloutArguments(["settings-check"]), {
    command: "settings-check",
  });
  assert.deepEqual(parseRolloutArguments(["versions-list"]), {
    command: "versions-list",
  });
  assert.deepEqual(
    parseRolloutArguments([
      "deploy",
      `${FIRST_VERSION}@10`,
      `${SECOND_VERSION}@90`,
      "--require-current",
      `${THIRD_VERSION}@100`,
      "--message",
      "Canary rollout",
    ]),
    {
      command: "deploy",
      versions: [
        { version_id: FIRST_VERSION, percentage: 10 },
        { version_id: SECOND_VERSION, percentage: 90 },
      ],
      requiredCurrentVersions: [{ version_id: THIRD_VERSION, percentage: 100 }],
      message: "Canary rollout",
    },
  );

  for (const arguments_ of [
    ["deployments-list", "--worker", "other-worker"],
    ["settings-check", "--account-id", "attacker"],
    ["versions-list", "--mode", "attacker"],
    ["deploy", "--body", "{}"],
    ["deploy", "--bypass-deployment-checks"],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--profile",
      "attacker",
    ],
    [
      "deploy",
      `${FIRST_VERSION.toUpperCase()}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "bad",
    ],
  ]) {
    assert.throws(
      () => parseRolloutArguments(arguments_),
      SafeRolloutError,
    );
  }
});

test("the upload-output contract tracks the installed Cloudflare version", async () => {
  const packageJSON = JSON.parse(
    await readFile(
      new URL("../package.json", import.meta.url),
      "utf8",
    ),
  );
  assert.equal(
    packageJSON.devDependencies.cf,
    PINNED_CF_VERSION,
  );
});

test("rollout usage documents at most two version specifications", async () => {
  const output = [];
  assert.equal(
    await rolloutMain(["--help"], {
      stdout: (message) => output.push(message),
    }),
    0,
  );
  assert.match(
    output.join(""),
    /deploy TARGET\.\.\. --require-current CURRENT\.\.\. --message/u,
  );
});

test("the production invocation rejects configuration overrides", () => {
  assert.throws(
    () => productionCloudflareArguments({
      commandArguments: ["workers", "versions", "list"],
      configPath: "/tmp/attacker.jsonc",
      workerName: "alchemy-jwt-proxy",
    }),
    SafeProductionCloudflareError,
  );
  assert.throws(
    () => productionCloudflareArguments({
      commandArguments: ["workers", "versions", "list", "--profile=attacker"],
      configPath: SNAPSHOT_CONFIG_PATH,
      workerName: "alchemy-jwt-proxy",
    }),
    SafeProductionCloudflareError,
  );
});

test("deploy validation rejects ambiguous or unsafe traffic splits", () => {
  for (const arguments_ of [
    [
      "deploy",
      `${FIRST_VERSION}@99`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "bad total",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@50`,
      `${FIRST_VERSION}@50`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "duplicate",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100.0`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "decimal",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@101`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "too high",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@40`,
      `${SECOND_VERSION}@30`,
      `${THIRD_VERSION}@30`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "too many versions",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "line\nbreak",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "   ",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "ok",
      "extra",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--message",
      "missing precondition",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      "--message",
      "empty precondition",
    ],
    [
      "deploy",
      `${FIRST_VERSION}@100`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--require-current",
      `${THIRD_VERSION}@100`,
      "--message",
      "duplicate precondition",
    ],
  ]) {
    assert.throws(
      () => parseRolloutArguments(arguments_),
      SafeRolloutError,
    );
  }
});

test("current deployment preconditions require exact version traffic", () => {
  const required = [
    { version_id: FIRST_VERSION, percentage: 100 },
    { version_id: SECOND_VERSION, percentage: 0 },
  ];
  assert.doesNotThrow(() =>
    assertCurrentDeployment(
      {
        versions: [
          { version_id: SECOND_VERSION, percentage: 0 },
          { version_id: FIRST_VERSION, percentage: 100 },
        ],
      },
      required,
    )
  );

  for (const deployment of [
    null,
    [],
    {},
    { versions: [] },
    {
      versions: [
        { version_id: FIRST_VERSION, percentage: 50 },
        { version_id: SECOND_VERSION, percentage: 50 },
      ],
    },
    {
      versions: [
        { version_id: FIRST_VERSION, percentage: 100 },
      ],
    },
    {
      versions: [
        { version_id: FIRST_VERSION, percentage: 100 },
        { version_id: THIRD_VERSION, percentage: 0 },
      ],
    },
    {
      versions: [
        { version_id: FIRST_VERSION, percentage: "100" },
        { version_id: SECOND_VERSION, percentage: 0 },
      ],
    },
    {
      versions: [
        { version_id: FIRST_VERSION, percentage: 100 },
        { version_id: FIRST_VERSION, percentage: 0 },
      ],
    },
  ]) {
    assert.throws(
      () => assertCurrentDeployment(deployment, required),
      SafeRolloutError,
    );
  }
});

const ROLLOUT_ACCOUNT_ID = "e25f90fc073ea309b54b8b5144bf28e0";

function deploymentStatus(versions) {
  return Buffer.from(JSON.stringify({ deployments: [{ versions }] }));
}

test("deployment drift and malformed status block the mutation runner", async () => {
  const options = parseRolloutArguments([
    "deploy",
    `${SECOND_VERSION}@100`,
    "--require-current",
    `${FIRST_VERSION}@100`,
    `${SECOND_VERSION}@0`,
    "--message",
    "Promote validated candidate",
  ]);
  const invalidStatusResults = [
    Buffer.from("{"),
    Buffer.from("[]"),
    Buffer.alloc((1024 * 1024) + 1, 0x20),
    deploymentStatus([{ version_id: FIRST_VERSION, percentage: 100 }]),
    deploymentStatus([
      { version_id: FIRST_VERSION, percentage: 50 },
      { version_id: SECOND_VERSION, percentage: 50 },
    ]),
    deploymentStatus([
      { version_id: FIRST_VERSION, percentage: 100 },
      { version_id: SECOND_VERSION, percentage: "0" },
    ]),
  ];

  for (const statusResult of invalidStatusResults) {
    let mutationCalls = 0;
    let cleanupCalls = 0;
    await assert.rejects(
      executeRollout(options, {
        cloudflareEnvironmentLoader:
          testCloudflareEnvironmentLoader,
        snapshotFactory: async () => fixedSnapshot(async () => {
          cleanupCalls += 1;
        }),
        deploymentStatusRunner: async () => statusResult,
        runner: async () => {
          mutationCalls += 1;
        },
      }),
    );
    assert.equal(mutationCalls, 0);
    assert.equal(cleanupCalls, 1);
  }

  let mutationCalls = 0;
  let cleanupCalls = 0;
  await assert.rejects(
    executeRollout(options, {
      cloudflareEnvironmentLoader:
        testCloudflareEnvironmentLoader,
      snapshotFactory: async () => fixedSnapshot(async () => {
        cleanupCalls += 1;
      }),
      deploymentStatusRunner: async () => {
        throw new Error("status unavailable");
      },
      runner: async () => {
        mutationCalls += 1;
      },
    }),
  );
  assert.equal(mutationCalls, 0);
  assert.equal(cleanupCalls, 1);
});

test("deploy confirms the new traffic split before applying observability", async () => {
  const events = [];
  const statusInvocations = [];
  const mutationInvocations = [];
  const snapshot = fixedSnapshot(async () => {
    events.push("cleanup");
  });
  snapshot.verify = async () => {
    events.push("verify");
  };

  await executeRollout(
    parseRolloutArguments([
      "deploy",
      `${SECOND_VERSION}@100`,
      "--require-current",
      `${FIRST_VERSION}@100`,
      `${SECOND_VERSION}@0`,
      "--message",
      "Promote validated candidate",
    ]),
    {
      cloudflareEnvironmentLoader:
        testCloudflareEnvironmentLoader,
      snapshotFactory: async () => snapshot,
      deploymentStatusRunner: async (invocation) => {
        events.push("status");
        statusInvocations.push(invocation);
        if (mutationInvocations.length) {
          return deploymentStatus([{ version_id: SECOND_VERSION, percentage: 100 }]);
        }
        return deploymentStatus([
          { version_id: SECOND_VERSION, percentage: 0 },
          { version_id: FIRST_VERSION, percentage: 100 },
        ]);
      },
      runner: async (invocation) => {
        events.push("deploy");
        mutationInvocations.push(invocation);
      },
      fetchImplementation: async (url, init) => {
        events.push("settings");
        assert.equal(
          url.href,
          `https://api.cloudflare.com/client/v4/accounts/${ROLLOUT_ACCOUNT_ID}/workers/scripts/alchemy-jwt-proxy/script-settings`,
        );
        assert.equal(init.method, "PATCH");
        assert.equal(init.redirect, "error");
        assert.equal(init.headers.Authorization, "Bearer scoped-token");
        assert.equal(init.headers["Content-Type"], "application/json");
        assert.deepEqual(JSON.parse(init.body), {
          observability: {
            enabled: true,
            logs: {
              enabled: true,
              head_sampling_rate: 1,
              invocation_logs: false,
            },
            traces: { enabled: false },
          },
        });
        return Response.json({
          success: true,
          errors: [],
          result: JSON.parse(init.body),
        });
      },
    },
  );

  assert.deepEqual(events, [
    "verify",
    "status",
    "verify",
    "deploy",
    "verify",
    "status",
    "settings",
    "cleanup",
  ]);
  const expectedStatus = {
    arguments_: [
      PINNED_CF_PATH,
      "workers",
      "deployments",
      "list",
      "--page=1",
      "--per-page=1",
      "--worker=alchemy-jwt-proxy",
    ],
    accountId: ROLLOUT_ACCOUNT_ID,
    workingDirectory: SNAPSHOT_WORKER_DIRECTORY,
    parentEnvironment: TEST_CLOUDFLARE_ENVIRONMENT,
  };
  assert.deepEqual(statusInvocations, [expectedStatus, expectedStatus]);
  assert.deepEqual(mutationInvocations, [{
    arguments_: [
      PINNED_CF_PATH,
      "workers",
      "deployments",
      "create",
      `--body=${JSON.stringify({
        strategy: "percentage",
        versions: [{ version_id: SECOND_VERSION, percentage: 100 }],
        annotations: { "workers/message": "Promote validated candidate" },
      })}`,
      "--worker=alchemy-jwt-proxy",
    ],
    accountId: ROLLOUT_ACCOUNT_ID,
    workingDirectory: SNAPSHOT_WORKER_DIRECTORY,
    parentEnvironment: TEST_CLOUDFLARE_ENVIRONMENT,
  }]);
});

test("rollout injects the protected snapshot and cleans it", async () => {
  const invocations = [];
  let cleaned = 0;
  await executeRollout(
    parseRolloutArguments([
      "deploy",
      `${SECOND_VERSION}@100`,
      `${FIRST_VERSION}@0`,
      "--require-current",
      `${SECOND_VERSION}@100`,
      "--message",
      "--config",
    ]),
    {
      cloudflareEnvironmentLoader:
        testCloudflareEnvironmentLoader,
      snapshotFactory: async () => fixedSnapshot(
        async () => {
          cleaned += 1;
        },
      ),
      deploymentStatusRunner: async () => deploymentStatus([
        { version_id: SECOND_VERSION, percentage: 100 },
        ...(invocations.length ? [{ version_id: FIRST_VERSION, percentage: 0 }] : []),
      ]),
      runner: async (invocation) => invocations.push(invocation),
      fetchImplementation: async (_url, init) => Response.json({
        success: true,
        errors: [],
        result: JSON.parse(init.body),
      }),
    },
  );

  assert.equal(cleaned, 1);
  assert.deepEqual(invocations, [{
    arguments_: [
      PINNED_CF_PATH,
      "workers",
      "deployments",
      "create",
      `--body=${JSON.stringify({
        strategy: "percentage",
        versions: [
          { version_id: SECOND_VERSION, percentage: 100 },
          { version_id: FIRST_VERSION, percentage: 0 },
        ],
        annotations: { "workers/message": "--config" },
      })}`,
      "--worker=alchemy-jwt-proxy",
    ],
    accountId: ROLLOUT_ACCOUNT_ID,
    workingDirectory: SNAPSHOT_WORKER_DIRECTORY,
    parentEnvironment: TEST_CLOUDFLARE_ENVIRONMENT,
  }]);
});

test("unconfirmed traffic changes block settings updates after a successful CLI exit", async () => {
  const options = parseRolloutArguments([
    "deploy", `${SECOND_VERSION}@100`, "--require-current", `${FIRST_VERSION}@100`,
    "--message", "Promote candidate",
  ]);
  const before = deploymentStatus(options.requiredCurrentVersions);
  for (const after of [before, Buffer.alloc(0), Buffer.from("{"), Buffer.from('{"ok":false}')]) {
    const events = [];
    await assert.rejects(
      executeRollout(options, {
        cloudflareEnvironmentLoader: testCloudflareEnvironmentLoader,
        snapshotFactory: async () => fixedSnapshot(),
        deploymentStatusRunner: async () => events.length ? after : before,
        runner: async () => events.push("deploy"),
        fetchImplementation: async () => events.push("settings"),
      }),
      /could not confirm the requested traffic split/u,
    );
    assert.deepEqual(events, ["deploy"]);
  }
});

test("rollout reports partial success when the settings update fails", async () => {
  const options = parseRolloutArguments([
    "deploy",
    `${SECOND_VERSION}@100`,
    "--require-current",
    `${FIRST_VERSION}@100`,
    "--message",
    "Promote validated candidate",
  ]);
  for (const failure of ["deployment", "settings", "policy"]) {
    const events = [];
    await assert.rejects(
      executeRollout(options, {
        cloudflareEnvironmentLoader: testCloudflareEnvironmentLoader,
        snapshotFactory: async () => fixedSnapshot(async () => {
          events.push("cleanup");
        }),
        deploymentStatusRunner: async () => deploymentStatus(
          events.length ? options.versions : options.requiredCurrentVersions,
        ),
        runner: async () => {
          events.push("deploy");
          if (failure === "deployment") {
            throw new Error("deployment failed");
          }
        },
        fetchImplementation: async () => {
          events.push("settings");
          return failure === "settings"
            ? new Response(null, { status: 403 })
            : Response.json({ success: true, errors: [], result: {} });
        },
      }),
      failure === "deployment"
        ? /deployment failed/u
        : /traffic changed but Worker settings could not be confirmed/u,
    );
    assert.deepEqual(events, failure === "deployment"
      ? ["deploy", "cleanup"]
      : ["deploy", "settings", "cleanup"]);
  }
});

test("rollout list commands use only the fixed Worker", async () => {
  const invocations = [];
  let deploymentStatusCalls = 0;
  const dependencies = {
    cloudflareEnvironmentLoader:
      testCloudflareEnvironmentLoader,
    snapshotFactory: async () => fixedSnapshot(),
    runner: async (invocation) => invocations.push(invocation.arguments_),
    deploymentStatusRunner: async () => {
      deploymentStatusCalls += 1;
      throw new Error("list commands must not read deployment status");
    },
  };

  await executeRollout(
    parseRolloutArguments(["deployments-list"]),
    dependencies,
  );
  await executeRollout(
    parseRolloutArguments(["versions-list"]),
    dependencies,
  );

  const worker = "--worker=alchemy-jwt-proxy";
  assert.deepEqual(invocations, [
    [PINNED_CF_PATH, "workers", "deployments", "list", worker],
    [PINNED_CF_PATH, "workers", "versions", "list", worker],
  ]);
  assert.equal(deploymentStatusCalls, 0);
});

test("settings check uses only the fixed Worker and account", async () => {
  const calls = [];
  const parentEnvironment = {
    CLOUDFLARE_API_TOKEN: "scoped-token",
  };
  const result = await executeRollout(
    parseRolloutArguments(["settings-check"]),
    {
      contractLoader: async () => ({
        accountId: "e25f90fc073ea309b54b8b5144bf28e0",
        workerName: "alchemy-jwt-proxy",
      }),
      snapshotFactory: async () => {
        throw new Error("settings check must not create a rollout snapshot");
      },
      runner: async () => {
        throw new Error("settings check must not invoke Cloudflare");
      },
      scriptSettingsReader: async (options) => {
        calls.push(options);
        return {};
      },
      parentEnvironment,
    },
  );

  assert.deepEqual(calls, [{
    accountId: "e25f90fc073ea309b54b8b5144bf28e0",
    workerName: "alchemy-jwt-proxy",
    apiToken: "scoped-token",
  }]);
  assert.deepEqual(result, { settingsChecked: true });
  assert.equal(parentEnvironment.CLOUDFLARE_API_TOKEN, undefined);
});

test("production Cloudflare credentials can fall back to login Keychain", async () => {
  const parentEnvironment = {
    HOME: "/Users/tester",
    PATH: "/safe/bin",
    USER: "tester",
  };
  const controller = new AbortController();
  let observedName;
  let observedEnvironment;
  let observedAbortSignal;
  let observedMaximumBytes;
  const environment = await loadProductionCloudflareEnvironment(
    parentEnvironment,
    {
      abortSignal: controller.signal,
      cloudflareApiTokenReader: async (name, dependencies) => {
        observedName = name;
        observedEnvironment = dependencies.environment;
        observedAbortSignal = dependencies.abortSignal;
        observedMaximumBytes =
          dependencies.maxKeychainOutputBytes;
        return "keychain-token";
      },
    },
  );

  assert.equal(observedName, "CLOUDFLARE_API_TOKEN");
  assert.equal(observedEnvironment, parentEnvironment);
  assert.equal(observedAbortSignal, controller.signal);
  assert.equal(observedMaximumBytes, 4_097);
  assert.equal(environment.CLOUDFLARE_API_TOKEN, "keychain-token");
  assert.equal(environment.HOME, undefined);
  assert.equal(environment.PATH, "/safe/bin");
  assert.equal(environment.USER, "tester");
});

test("production credential cancellation is not normalized as auth failure", async () => {
  const controller = new AbortController();
  const reason = new Error("cancel production credential lookup");
  controller.abort(reason);
  let readerCalls = 0;

  await assert.rejects(
    loadProductionCloudflareEnvironment(
      {
        HOME: "/Users/tester",
        USER: "tester",
      },
      {
        abortSignal: controller.signal,
        cloudflareApiTokenReader: async () => {
          readerCalls += 1;
          return "must-not-run";
        },
      },
    ),
    (error) => error === reason,
  );
  assert.equal(readerCalls, 0);
});

test("post-validation config mutation or swap cannot change invocation", async () => {
  for (const mutation of ["rewrite", "swap"]) {
    const fixture = await sourceFixture();
    const replacementBytes = Buffer.from(
      fixture.configBytes.toString().replace("alchemy-jwt-proxy", "attacker-worker"),
    );
    let snapshotConfigPath;
    await executeRollout(
      parseRolloutArguments(["versions-list"]),
      {
        cloudflareEnvironmentLoader:
          testCloudflareEnvironmentLoader,
        contractLoader: async () => {
          if (mutation === "rewrite") {
            await writeFile(fixture.configPath, replacementBytes);
          } else {
            const replacementPath = join(
              fixture.sourceDirectory,
              "replacement.ts",
            );
            await writeFile(replacementPath, replacementBytes);
            await rename(replacementPath, fixture.configPath);
          }
          return fixture.contract;
        },
        snapshotFactory: (contract) =>
          createProtectedProductionSnapshot(contract),
        runner: async ({ arguments_, workingDirectory }) => {
          assert.equal(arguments_.at(-1), "--worker=alchemy-jwt-proxy");
          snapshotConfigPath = join(workingDirectory, "cloudflare.config.ts");
          assert.deepEqual(
            await readFile(snapshotConfigPath),
            fixture.configBytes,
          );
          assert.deepEqual(
            await readFile(fixture.configPath),
            replacementBytes,
          );
          assert.equal(
            await readFile(
              join(workingDirectory, "src", "index.ts"),
              "utf8",
            ),
            "export default {};\n",
          );
        },
      },
    );
    await assert.rejects(access(snapshotConfigPath));
  }
});

test("snapshot excludes local output and verifies the pinned dependency link", async (t) => {
  const { sourceDirectory, contract } = await sourceFixture();
  await mkdir(join(sourceDirectory, ".cloudflare"));
  await writeFile(join(sourceDirectory, ".env.production.local"), "TEST=value");
  const snapshot = await createProtectedProductionSnapshot(contract);
  t.after(snapshot.cleanup);
  await assert.rejects(access(join(snapshot.workerDirectory, ".cloudflare")));
  await assert.rejects(access(join(snapshot.workerDirectory, ".env.production.local")));
  const modules = join(snapshot.workerDirectory, "node_modules");
  await rm(modules);
  await symlink(sourceDirectory, modules, "dir");
  await assert.rejects(snapshot.verify(), SafeProductionCloudflareError);
});

test("rollout revalidates the protected config immediately before spawn", async () => {
  const fixture = await sourceFixture();
  let snapshotConfigPath;
  let runnerCalled = false;
  await assert.rejects(
    executeRollout(
      parseRolloutArguments(["versions-list"]),
      {
        cloudflareEnvironmentLoader:
          testCloudflareEnvironmentLoader,
        contractLoader: async () => fixture.contract,
        snapshotFactory: async (contract) => {
          const snapshot = await createProtectedProductionSnapshot(contract);
          snapshotConfigPath = snapshot.configPath;
          await writeFile(
            snapshot.configPath,
            Buffer.from("{\"name\":\"attacker-worker\"}"),
          );
          return snapshot;
        },
        runner: async () => {
          runnerCalled = true;
        },
      },
    ),
    SafeProductionCloudflareError,
  );
  assert.equal(runnerCalled, false);
  await assert.rejects(access(snapshotConfigPath));
});

test("rollout detects snapshot mutation after the status precondition", async () => {
  const fixture = await sourceFixture();
  let snapshotConfigPath;
  let runnerCalled = false;
  await assert.rejects(
    executeRollout(
      parseRolloutArguments([
        "deploy",
        `${SECOND_VERSION}@100`,
        "--require-current",
        `${FIRST_VERSION}@100`,
        `${SECOND_VERSION}@0`,
        "--message",
        "Promote validated candidate",
      ]),
      {
        cloudflareEnvironmentLoader:
          testCloudflareEnvironmentLoader,
        contractLoader: async () => fixture.contract,
        snapshotFactory: async (contract) => {
          const snapshot =
            await createProtectedProductionSnapshot(contract);
          snapshotConfigPath = snapshot.configPath;
          return snapshot;
        },
        deploymentStatusRunner: async () => {
          await writeFile(
            snapshotConfigPath,
            Buffer.from("{\"name\":\"attacker-worker\"}"),
          );
          return deploymentStatus([
            { version_id: FIRST_VERSION, percentage: 100 },
            { version_id: SECOND_VERSION, percentage: 0 },
          ]);
        },
        runner: async () => {
          runnerCalled = true;
        },
      },
    ),
    SafeProductionCloudflareError,
  );
  assert.equal(runnerCalled, false);
  await assert.rejects(access(snapshotConfigPath));
});

test("the pinned runner strips redirecting environment inputs", async () => {
  let spawnOptions;
  let child;
  const parent = {
    CLOUDFLARE_API_TOKEN: "token",
    CLOUDFLARE_API_BASE_URL: "https://attacker.invalid",
    CLOUDFLARE_ACCOUNT_ID: "attacker-account",
    CLOUDFLARE_ENV: "attacker",
    CLOUDFLARE_PROFILE: "attacker-profile",
    HTTPS_PROXY: "https://attacker.invalid",
    NODE_OPTIONS: "--require=/tmp/attacker.cjs",
    PATH: "/safe/bin",
    CF_API_BASE_URL: "https://attacker.invalid",
    CF_DELEGATION: "0",
    CF_SEND_TELEMETRY: "true",
    WRANGLER_CI_OVERRIDE_NAME: "attacker",
    WRANGLER_OUTPUT_FILE_PATH: "/tmp/leak",
  };
  await spawnPinnedProductionCloudflare({
    arguments_: productionCloudflareArguments({
      commandArguments: ["workers", "versions", "list"],
      configPath: SNAPSHOT_CONFIG_PATH,
      workerName: "alchemy-jwt-proxy",
    }),
    accountId: ROLLOUT_ACCOUNT_ID,
    workingDirectory: SNAPSHOT_WORKER_DIRECTORY,
    parentEnvironment: parent,
    spawnProcess: (_executable, _arguments, options) => {
      spawnOptions = options;
      child = new EventEmitter();
      queueMicrotask(() => child.emit("close", 0));
      return child;
    },
  });

  assert.deepEqual(spawnOptions.env, {
    CI: "1",
    CF_DELEGATION: "1",
    CF_SEND_TELEMETRY: "false",
    CLOUDFLARE_COMPLIANCE_REGION: "public",
    CLOUDFLARE_ACCOUNT_ID: ROLLOUT_ACCOUNT_ID,
    CLOUDFLARE_API_TOKEN: "token",
    NO_COLOR: "1",
    PATH: "/safe/bin",
  });
  assert.throws(
    () => productionCloudflareEnvironment(parent, "attacker-account"),
    SafeProductionCloudflareError,
  );
});

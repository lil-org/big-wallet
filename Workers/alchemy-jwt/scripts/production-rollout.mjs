#!/usr/bin/env node

import { resolve } from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

import {
  createProtectedProductionSnapshot,
  loadProductionCloudflareEnvironment,
  loadProductionCloudflareContract,
  productionCloudflareArguments,
  SafeProductionCloudflareError,
  spawnPinnedProductionCloudflare,
} from "./production-contract.mjs";
import {
  readCurrentDeployment,
  readRemoteScriptSettings,
  requestScriptSettings,
  SafeReleaseVerificationError,
} from "./verify-release.mjs";

const CANONICAL_UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const VERSION_SPECIFICATION =
  /^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})@(0|[1-9][0-9]?|100)$/u;
const PRINTABLE_MESSAGE =
  /^(?=.{1,512}$)(?=.*[\u0021-\u007e])[\u0020-\u007e]+$/u;

export class SafeRolloutError extends Error {
  constructor(message) {
    super(message);
    this.name = "SafeRolloutError";
  }
}

function fail(message) {
  return new SafeRolloutError(message);
}

function usage() {
  return [
    "Usage: npm run rollout -- <command>",
    "",
    "Commands:",
    "  deployments-list",
    "  settings-check",
    "  versions-list",
    "  deploy TARGET... --require-current CURRENT... --message \"Printable message\"",
    "",
    "CLOUDFLARE_API_TOKEN is read from the environment or login Keychain.",
  ].join("\n");
}

function parseVersionSpecifications(values) {
  if (values.length === 0) {
    throw fail("deploy requires at least one version specification");
  }
  if (values.length > 2) {
    throw fail("deploy supports at most two version specifications");
  }
  const versions = [];
  const seen = new Set();
  let totalPercentage = 0;
  for (const value of values) {
    const match = VERSION_SPECIFICATION.exec(value);
    if (match === null || !CANONICAL_UUID.test(match[1])) {
      throw fail("version specifications must use canonical UUID@percentage");
    }
    const version = match[1];
    if (seen.has(version)) {
      throw fail("version specifications must be unique");
    }
    seen.add(version);
    const percentage = Number(match[2]);
    totalPercentage += percentage;
    versions.push({ version_id: version, percentage });
  }
  if (totalPercentage !== 100) {
    throw fail("version percentages must total 100");
  }
  return versions;
}

export function parseRolloutArguments(arguments_) {
  if (arguments_.length === 1 && arguments_[0] === "--help") {
    return { command: "help" };
  }
  if (
    arguments_.length === 1 &&
    (arguments_[0] === "deployments-list" ||
      arguments_[0] === "settings-check" ||
      arguments_[0] === "versions-list")
  ) {
    return { command: arguments_[0] };
  }
  if (arguments_[0] !== "deploy") {
    throw fail("unknown rollout command");
  }

  const currentIndexes = arguments_
    .map((value, index) => value === "--require-current" ? index : -1)
    .filter((index) => index !== -1);
  const messageIndexes = arguments_
    .map((value, index) => value === "--message" ? index : -1)
    .filter((index) => index !== -1);
  if (
    currentIndexes.length !== 1 ||
    messageIndexes.length !== 1 ||
    messageIndexes[0] !== arguments_.length - 2 ||
    currentIndexes[0] <= 1 ||
    currentIndexes[0] >= messageIndexes[0] - 1
  ) {
    throw fail(
      "deploy requires target versions, current versions, and one final message",
    );
  }
  const currentIndex = currentIndexes[0];
  const messageIndex = messageIndexes[0];
  const message = arguments_[messageIndex + 1];
  if (message === undefined || !PRINTABLE_MESSAGE.test(message)) {
    throw fail("deployment message must be printable");
  }
  const versionValues = arguments_.slice(1, currentIndex);
  const currentVersionValues = arguments_.slice(
    currentIndex + 1,
    messageIndex,
  );
  if (
    versionValues.some((value) => value.startsWith("-")) ||
    currentVersionValues.some((value) => value.startsWith("-"))
  ) {
    throw fail("arbitrary rollout flags are not supported");
  }
  return {
    command: "deploy",
    message,
    versions: parseVersionSpecifications(versionValues),
    requiredCurrentVersions:
      parseVersionSpecifications(currentVersionValues),
  };
}

function isPlainObject(value) {
  return (
    typeof value === "object" &&
    value !== null &&
    !Array.isArray(value) &&
    Object.getPrototypeOf(value) === Object.prototype
  );
}

export function assertCurrentDeployment(
  deployment,
  requiredCurrentVersions,
) {
  if (
    !isPlainObject(deployment) ||
    !Array.isArray(deployment.versions) ||
    !Array.isArray(requiredCurrentVersions) ||
    requiredCurrentVersions.length === 0 ||
    deployment.versions.length !== requiredCurrentVersions.length
  ) {
    throw fail("current deployment does not match the required precondition");
  }
  const expected = new Map(
    requiredCurrentVersions.map((version) =>
      [version.version_id, version.percentage]
    ),
  );
  for (const version of deployment.versions) {
    if (
      !isPlainObject(version) ||
      typeof version.version_id !== "string" ||
      !CANONICAL_UUID.test(version.version_id) ||
      !Number.isInteger(version.percentage) ||
      version.percentage < 0 ||
      version.percentage > 100 ||
      !expected.has(version.version_id) ||
      expected.get(version.version_id) !== version.percentage
    ) {
      throw fail(
        "current deployment does not match the required precondition",
      );
    }
    expected.delete(version.version_id);
  }
}

function observabilitySettings({ enabled, logs, traces }) {
  return {
    observability: {
      enabled,
      logs: {
        enabled: logs.enabled,
        head_sampling_rate: logs.headSamplingRate,
        invocation_logs: logs.invocationLogs,
      },
      traces: { enabled: traces.enabled },
    },
  };
}

export async function executeRollout(
  options,
  {
    contractLoader = loadProductionCloudflareContract,
    snapshotFactory = createProtectedProductionSnapshot,
    runner = spawnPinnedProductionCloudflare,
    deploymentStatusRunner,
    scriptSettingsReader = readRemoteScriptSettings,
    fetchImplementation = fetch,
    parentEnvironment = process.env,
    cloudflareEnvironmentLoader =
      loadProductionCloudflareEnvironment,
  } = {},
) {
  if (options.command === "help") {
    return;
  }
  const environment = await cloudflareEnvironmentLoader(
    parentEnvironment,
  );
  const contract = await contractLoader();
  const settingsTarget = {
    accountId: contract.accountId,
    workerName: contract.workerName,
    apiToken: environment.CLOUDFLARE_API_TOKEN,
  };
  if (options.command === "settings-check") {
    await scriptSettingsReader(settingsTarget);
    return { settingsChecked: true };
  }
  const snapshot = await snapshotFactory(contract);
  try {
    const readDeployment = () => readCurrentDeployment({
      contract,
      snapshot,
      deploymentStatusRunner,
      parentEnvironment: environment,
    });
    let commandArguments;
    let settings;
    if (options.command === "deployments-list") {
      commandArguments = ["workers", "deployments", "list"];
    } else if (options.command === "versions-list") {
      commandArguments = ["workers", "versions", "list"];
    } else if (options.command === "deploy") {
      assertCurrentDeployment(
        await readDeployment(),
        options.requiredCurrentVersions,
      );
      settings = observabilitySettings(contract.rawConfig.worker.observability);
      const body = {
        strategy: "percentage",
        versions: options.versions,
        annotations: { "workers/message": options.message },
      };
      commandArguments = [
        "workers", "deployments", "create", `--body=${JSON.stringify(body)}`,
      ];
    } else {
      throw fail("unknown rollout command");
    }
    const arguments_ = productionCloudflareArguments({
      commandArguments,
      configPath: snapshot.configPath,
      workerName: contract.workerName,
    });
    await snapshot.verify();
    await runner({
      arguments_,
      accountId: contract.accountId,
      workingDirectory: snapshot.workerDirectory,
      parentEnvironment: environment,
    });
    if (settings !== undefined) {
      try {
        assertCurrentDeployment(await readDeployment(), options.versions);
      } catch {
        throw fail(
          "could not confirm the requested traffic split. Check deployment status before retrying",
        );
      }
      try {
        await requestScriptSettings(
          { ...settingsTarget, fetchImplementation },
          { method: "PATCH", body: JSON.stringify(settings) },
        );
      } catch {
        throw fail("traffic changed but Worker settings could not be confirmed");
      }
    }
  } finally {
    await snapshot.cleanup();
  }
}

export async function rolloutMain(
  arguments_,
  {
    stdout = (message) => process.stdout.write(message),
    stderr = (message) => process.stderr.write(message),
    executor = executeRollout,
  } = {},
) {
  try {
    const options = parseRolloutArguments(arguments_);
    if (options.command === "help") {
      stdout(`${usage()}\n`);
      return 0;
    }
    const result = await executor(options);
    if (result?.settingsChecked === true) {
      stdout(
        "production-settings: pass traces=disabled logs=redacted\n",
      );
    }
    return 0;
  } catch (error) {
    const message =
      error instanceof SafeRolloutError ||
      error instanceof SafeProductionCloudflareError ||
      error instanceof SafeReleaseVerificationError
        ? error.message
        : "production rollout failed";
    stderr(`${message}\n`);
    return 1;
  }
}

const isMain =
  process.argv[1] !== undefined &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  process.exitCode = await rolloutMain(process.argv.slice(2));
}

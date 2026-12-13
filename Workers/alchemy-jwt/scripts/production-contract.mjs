import { spawn } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";
import { constants } from "node:fs";
import {
  chmod,
  lstat,
  mkdir,
  mkdtemp,
  open,
  readdir,
  readlink,
  realpath,
  rm,
  symlink,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import {
  basename,
  dirname,
  join,
  relative,
  resolve,
  sep,
} from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";

import { bindings } from "cf/config";
import cliPackage from "cf/package.json" with { type: "json" };
import ts from "typescript";

import {
  readEnvironmentOrLoginKeychainSecret,
  rethrowLocalSecretCancellation,
  throwIfLocalSecretAborted,
} from "./local-secret.mjs";

export const PRODUCTION_CF_CONFIG_PATH = fileURLToPath(
  new URL("../cloudflare.config.ts", import.meta.url),
);
export const PINNED_CF_PATH = fileURLToPath(
  new URL("../node_modules/cf/bin/cf", import.meta.url),
);
export const PINNED_CF_VERSION = "1.1.0";
const DEPENDENCIES = fileURLToPath(new URL("../node_modules", import.meta.url));
export const CLOUDFLARE_API_TOKEN_NAME = "CLOUDFLARE_API_TOKEN";

const WORKER_NAME_PATTERN =
  /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
const CLOUDFLARE_ACCOUNT_ID_PATTERN = /^[0-9a-f]{32}$/u;
const MAX_CONFIGURATION_BYTES = 1_024 * 1_024;
const MAX_SNAPSHOT_FILE_BYTES = 8 * 1_024 * 1_024;
const PRINTABLE_API_TOKEN = /^[\u0021-\u007e]{1,4096}$/u;
const LEGACY_CLOUDFLARE_CREDENTIALS = new Set([
  "CF_API_KEY",
  "CF_API_TOKEN",
  "CF_EMAIL",
  "CLOUDFLARE_API_KEY",
  "CLOUDFLARE_API_USER_SERVICE_KEY",
  "CLOUDFLARE_EMAIL",
]);
const EXCLUDED_SNAPSHOT_ROOTS = new Set([
  ".git",
  ".cloudflare",
  ".wrangler",
  "coverage",
  "dist",
  "node_modules",
]);
const ENVIRONMENT_ALLOWLIST = new Set([
  "COMSPEC",
  "LANG",
  "LC_ALL",
  "LC_CTYPE",
  "LOGNAME",
  "PATH",
  "PATHEXT",
  "SHELL",
  "SYSTEMROOT",
  "TEMP",
  "TERM",
  "TMP",
  "TMPDIR",
  "USER",
  "WINDIR",
]);
const FORCED_ENVIRONMENT = {
  CI: "1",
  CLOUDFLARE_COMPLIANCE_REGION: "public",
  CF_DELEGATION: "1",
  CF_SEND_TELEMETRY: "false",
  NO_COLOR: "1",
};

export class SafeProductionCloudflareError extends Error {
  constructor(message) {
    super(message);
    this.name = "SafeProductionCloudflareError";
  }
}

function fail(message) {
  return new SafeProductionCloudflareError(message);
}

function isPlainObject(value) {
  return (
    typeof value === "object" &&
    value !== null &&
    !Array.isArray(value) &&
    Object.getPrototypeOf(value) === Object.prototype
  );
}

function hasExactKeys(value, expectedKeys) {
  if (!isPlainObject(value)) {
    return false;
  }
  const actualKeys = Object.keys(value).sort();
  const sortedExpectedKeys = [...expectedKeys].sort();
  return (
    actualKeys.length === sortedExpectedKeys.length &&
    actualKeys.every(
      (key, index) => key === sortedExpectedKeys[index],
    )
  );
}

export function assertProductionObservabilityPolicy(config) {
  if (!isDeepStrictEqual(config?.observability, {
    enabled: true,
    logs: { enabled: true, headSamplingRate: 1, invocationLogs: false },
    traces: { enabled: false },
  })) {
    throw fail("production Cloudflare observability policy is invalid");
  }
}

function sameFileIdentity(first, second) {
  return first.dev === second.dev && first.ino === second.ino;
}

function stableFileMetadata(first, second) {
  return (
    sameFileIdentity(first, second) &&
    first.mode === second.mode &&
    first.size === second.size &&
    first.mtimeMs === second.mtimeMs &&
    first.ctimeMs === second.ctimeMs
  );
}

function digest(bytes) {
  return createHash("sha256").update(bytes).digest();
}

async function readFileAtPosition(handle, size) {
  const bytes = Buffer.allocUnsafe(size);
  let offset = 0;
  while (offset < size) {
    const { bytesRead } = await handle.read(
      bytes,
      offset,
      size - offset,
      offset,
    );
    if (bytesRead <= 0) {
      throw fail("production file changed while it was validated");
    }
    offset += bytesRead;
  }
  return bytes;
}

async function readStableRegularFile(path, maximumBytes) {
  let handle;
  try {
    handle = await open(
      path,
      constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0),
    );
    const before = await handle.stat();
    const pathBefore = await lstat(path);
    if (
      !before.isFile() ||
      !pathBefore.isFile() ||
      !sameFileIdentity(before, pathBefore) ||
      before.size < 0 ||
      before.size > maximumBytes
    ) {
      throw fail("production file is invalid");
    }

    const firstRead = await readFileAtPosition(handle, before.size);
    const secondRead = await readFileAtPosition(handle, before.size);
    const after = await handle.stat();
    const pathAfter = await lstat(path);
    if (
      !stableFileMetadata(before, after) ||
      !sameFileIdentity(after, pathAfter) ||
      firstRead.byteLength !== secondRead.byteLength ||
      !timingSafeEqual(firstRead, secondRead)
    ) {
      throw fail("production file changed while it was validated");
    }
    return { bytes: firstRead, stats: before };
  } catch (error) {
    if (error instanceof SafeProductionCloudflareError) {
      throw error;
    }
    throw fail("production file could not be read safely");
  } finally {
    await handle?.close().catch(() => undefined);
  }
}

async function writeProtectedFile(directory, name, bytes, mode = 0o600) {
  const path = join(directory, name);
  const handle = await open(
    path,
    constants.O_WRONLY |
      constants.O_CREAT |
      constants.O_EXCL |
      (constants.O_NOFOLLOW ?? 0),
    mode,
  );
  try {
    await handle.writeFile(bytes);
    await handle.sync();
    const stats = await handle.stat();
    if (
      !stats.isFile() ||
      (stats.mode & 0o777) !== mode ||
      stats.size !== bytes.byteLength
    ) {
      throw fail("protected production snapshot could not be created");
    }
  } finally {
    await handle.close().catch(() => undefined);
  }
  return path;
}

function invalidConfig() {
  return fail("production Cloudflare configuration is invalid");
}

// Validate the static configuration without executing project code in the
// process that handles production credentials.
function readLiteral(node) {
  if (ts.isStringLiteral(node)) return node.text;
  if (ts.isNumericLiteral(node)) return Number(node.text);
  if (node.kind === ts.SyntaxKind.TrueKeyword) return true;
  if (node.kind === ts.SyntaxKind.FalseKeyword) return false;
  if (ts.isArrayLiteralExpression(node)) {
    return node.elements.map(readLiteral);
  }
  if (ts.isObjectLiteralExpression(node)) {
    const result = {};
    for (const property of node.properties) {
      const entrypoint = ts.isShorthandPropertyAssignment(property) &&
        property.getText() === "entrypoint";
      if (
        (!entrypoint && !ts.isPropertyAssignment(property)) ||
        !(ts.isIdentifier(property.name) || ts.isStringLiteral(property.name))
      ) {
        throw invalidConfig();
      }
      const key = property.name.text;
      if (key === "__proto__" || Object.hasOwn(result, key)) {
        throw fail("production Cloudflare configuration is ambiguous");
      }
      result[key] = entrypoint ? "src/index.ts" : readLiteral(property.initializer);
    }
    return result;
  }
  if (ts.isCallExpression(node) && !node.questionDotToken && !node.typeArguments) {
    const method = node.expression.getText();
    const args = node.arguments;
    if (
      method === "bindings.text" &&
      args.length === 1 &&
      ts.isStringLiteral(args[0])
    ) {
      return bindings.text(args[0].text);
    }
    if (method === "bindings.secret" && !args.length) return bindings.secret();
    if (method === "bindings.versionMetadata" && !args.length) {
      return bindings.versionMetadata();
    }
  }
  throw invalidConfig();
}

function validConfigImports(helpers, entrypoint) {
  if (!ts.isImportDeclaration(helpers) || !ts.isImportDeclaration(entrypoint)) {
    return false;
  }
  const named = helpers.importClause?.namedBindings;
  const module = entrypoint.importClause?.namedBindings;
  const attributes = entrypoint.attributes?.elements;
  return (
    helpers.moduleSpecifier.text === "cf/config" &&
    !helpers.attributes && !helpers.importClause?.isTypeOnly &&
    !helpers.importClause?.name && named && ts.isNamedImports(named) &&
    named.elements.length === 2 &&
    named.elements.every((spec) => !spec.propertyName && !spec.isTypeOnly) &&
    named.elements.some((spec) => spec.name.text === "bindings") &&
    named.elements.some((spec) => spec.name.text === "defineConfig") &&
    entrypoint.moduleSpecifier.text === "./src/index.ts" &&
    !entrypoint.importClause?.isTypeOnly && !entrypoint.importClause?.name &&
    module && ts.isNamespaceImport(module) && module.name.text === "entrypoint" &&
    attributes?.length === 1 &&
    attributes[0].name.text === "type" && attributes[0].value.text === "cf-worker"
  );
}

function parseExactConfiguration(bytes) {
  if (!bytes.byteLength || bytes.byteLength > MAX_CONFIGURATION_BYTES) {
    throw invalidConfig();
  }
  const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  const source = ts.createSourceFile(
    "cloudflare.config.ts", text, ts.ScriptTarget.Latest, true,
  );
  const [helpers, entrypoint, declaration] = source.statements;
  if (
    source.parseDiagnostics.length !== 0 ||
    source.statements.length !== 3 ||
    !validConfigImports(helpers, entrypoint) ||
    !ts.isExportAssignment(declaration) || declaration.isExportEquals ||
    !ts.isCallExpression(declaration.expression) ||
    declaration.expression.expression.getText() !== "defineConfig" ||
    declaration.expression.arguments.length !== 1 ||
    declaration.expression.typeArguments || declaration.expression.questionDotToken
  ) {
    throw invalidConfig();
  }
  const config = readLiteral(declaration.expression.arguments[0]);
  const worker = config?.worker;
  const keyId = worker?.env?.ALCHEMY_KEY_ID?.value;
  if (
    !hasExactKeys(config, ["accountId", "worker"]) ||
    typeof config.accountId !== "string" ||
    !CLOUDFLARE_ACCOUNT_ID_PATTERN.test(config.accountId) ||
    !hasExactKeys(worker, [
      "name", "entrypoint", "compatibilityDate", "compatibilityFlags",
      "workersDev", "previewUrls", "domains", "env", "observability",
    ]) ||
    !isValidWorkerName(worker.name) ||
    worker.entrypoint !== "src/index.ts" ||
    worker.workersDev !== false || worker.previewUrls !== false ||
    !isDeepStrictEqual(worker.domains, [
      { hostname: "api.lil.org", production: true, previews: false },
    ]) ||
    typeof keyId !== "string" || !/^[\u0021-\u007e]{1,256}$/u.test(keyId) ||
    !isDeepStrictEqual(worker.env, {
      ALCHEMY_KEY_ID: bindings.text(keyId),
      JWT_TTL_SECONDS: bindings.text("21600"),
      ALCHEMY_JWT_PRIVATE_KEY: bindings.secret(),
      ALCHEMY_JWT_REQUEST_PROOF_KEY: bindings.secret(),
      CF_VERSION_METADATA: bindings.versionMetadata(),
    })
  ) {
    throw invalidConfig();
  }
  assertProductionObservabilityPolicy(worker);
  return config;
}

export function isValidWorkerName(value) {
  return typeof value === "string" && WORKER_NAME_PATTERN.test(value);
}

function validatedEnvironment(parentEnvironment) {
  if (
    typeof parentEnvironment !== "object" ||
    parentEnvironment === null ||
    Array.isArray(parentEnvironment) ||
    typeof parentEnvironment.CLOUDFLARE_API_TOKEN !== "string" ||
    !PRINTABLE_API_TOKEN.test(
      parentEnvironment.CLOUDFLARE_API_TOKEN,
    )
  ) {
    throw fail(
      "CLOUDFLARE_API_TOKEN is required for production Cloudflare commands",
    );
  }
  const childEnvironment = {};
  for (const [name, value] of Object.entries(parentEnvironment)) {
    const canonicalName = name.toUpperCase();
    if (
      (
        LEGACY_CLOUDFLARE_CREDENTIALS.has(canonicalName) ||
        (
          canonicalName === "CLOUDFLARE_API_TOKEN" &&
          name !== canonicalName
        )
      ) &&
      typeof value === "string" &&
      value !== ""
    ) {
      throw fail(
        "legacy or ambiguous Cloudflare credentials are not supported",
      );
    }
    if (
      ENVIRONMENT_ALLOWLIST.has(canonicalName) &&
      typeof value === "string"
    ) {
      childEnvironment[canonicalName] = value;
    }
  }
  return {
    ...childEnvironment,
    CLOUDFLARE_API_TOKEN: parentEnvironment.CLOUDFLARE_API_TOKEN,
    ...FORCED_ENVIRONMENT,
  };
}

export async function loadProductionCloudflareEnvironment(
  parentEnvironment = process.env,
  {
    cloudflareApiTokenReader =
      readEnvironmentOrLoginKeychainSecret,
    abortSignal,
  } = {},
) {
  let apiToken;
  try {
    throwIfLocalSecretAborted(abortSignal);
    apiToken = await cloudflareApiTokenReader(
      CLOUDFLARE_API_TOKEN_NAME,
      {
        environment: parentEnvironment,
        maxKeychainOutputBytes: 4_097,
        abortSignal,
      },
    );
    throwIfLocalSecretAborted(abortSignal);
  } catch (error) {
    rethrowLocalSecretCancellation(error, abortSignal);
    throw fail(
      "CLOUDFLARE_API_TOKEN is unavailable in the environment and login Keychain",
    );
  }

  return validatedEnvironment({
    ...parentEnvironment,
    [CLOUDFLARE_API_TOKEN_NAME]: apiToken,
  });
}

export function productionCloudflareEnvironment(parentEnvironment, accountId) {
  if (typeof accountId !== "string" || !CLOUDFLARE_ACCOUNT_ID_PATTERN.test(accountId)) {
    throw fail("production Cloudflare account is invalid");
  }
  return {
    ...validatedEnvironment(parentEnvironment),
    CLOUDFLARE_ACCOUNT_ID: accountId,
  };
}

export async function loadProductionCloudflareContract({
  configPath = PRODUCTION_CF_CONFIG_PATH,
} = {}) {
  try {
    if (cliPackage.version !== PINNED_CF_VERSION) {
      throw fail("installed Cloudflare CLI does not match the pinned version");
    }
    if (
      resolve(configPath) !== configPath ||
      basename(configPath) !== "cloudflare.config.ts"
    ) {
      throw invalidConfig();
    }
    const { bytes } = await readStableRegularFile(configPath, MAX_CONFIGURATION_BYTES);
    const rawConfig = parseExactConfiguration(bytes);
    return {
      configPath,
      configBytes: bytes,
      workerName: rawConfig.worker.name,
      accountId: rawConfig.accountId,
      keyId: rawConfig.worker.env.ALCHEMY_KEY_ID.value,
      rawConfig,
    };
  } catch (error) {
    if (error instanceof SafeProductionCloudflareError) throw error;
    throw fail("production Cloudflare configuration could not be loaded safely");
  }
}

function isImplicitEnvironmentFile(name) {
  return (
    name === ".env" ||
    name.startsWith(".env.") ||
    name === ".dev.vars" ||
    name.startsWith(".dev.vars.")
  );
}

function isExcludedSnapshotPath(
  sourcePath,
  sourceRoot,
  configPath,
  temporaryDirectory,
  excludedPaths,
) {
  const exactPath = resolve(sourcePath);
  if (
    exactPath === resolve(configPath) ||
    exactPath === resolve(temporaryDirectory) ||
    exactPath.startsWith(`${resolve(temporaryDirectory)}${sep}`) ||
    excludedPaths.has(exactPath)
  ) {
    return true;
  }
  const relativePath = relative(sourceRoot, exactPath);
  const rootName = relativePath.split(sep, 1)[0];
  const name = basename(exactPath);
  return (
    EXCLUDED_SNAPSHOT_ROOTS.has(rootName) ||
    isImplicitEnvironmentFile(name) ||
    name.endsWith(".key") ||
    name.endsWith(".pem") ||
    name === "alchemy-jwt-secrets.json" ||
    name === "worker-startup.cpuprofile"
  );
}

async function copyProtectedDirectory({
  sourceDirectory,
  destinationDirectory,
  sourceRoot,
  configPath,
  temporaryDirectory,
  excludedPaths,
  sourceManifest,
}) {
  const before = await lstat(sourceDirectory);
  if (!before.isDirectory() || before.isSymbolicLink()) {
    throw fail("Worker source snapshot contains an unsupported entry");
  }
  await mkdir(destinationDirectory, { mode: 0o700 });
  await chmod(destinationDirectory, 0o700);
  const entries = await readdir(sourceDirectory, { withFileTypes: true });
  entries.sort((first, second) => first.name.localeCompare(second.name));
  for (const entry of entries) {
    const sourcePath = join(sourceDirectory, entry.name);
    if (
      isExcludedSnapshotPath(
        sourcePath,
        sourceRoot,
        configPath,
        temporaryDirectory,
        excludedPaths,
      )
    ) {
      continue;
    }
    const destinationPath = join(destinationDirectory, entry.name);
    const stats = await lstat(sourcePath);
    if (stats.isDirectory() && !stats.isSymbolicLink()) {
      await copyProtectedDirectory({
        sourceDirectory: sourcePath,
        destinationDirectory: destinationPath,
        sourceRoot,
        configPath,
        temporaryDirectory,
        excludedPaths,
        sourceManifest,
      });
      continue;
    }
    if (!stats.isFile() || stats.isSymbolicLink()) {
      throw fail("Worker source snapshot contains an unsupported entry");
    }
    const source = await readStableRegularFile(
      sourcePath,
      MAX_SNAPSHOT_FILE_BYTES,
    );
    await writeProtectedFile(
      destinationDirectory,
      entry.name,
      source.bytes,
      (source.stats.mode & 0o111) === 0 ? 0o600 : 0o700,
    );
    sourceManifest.set(relative(sourceRoot, sourcePath), {
      kind: "file",
      stats: source.stats,
      digest: digest(source.bytes),
    });
  }
  const after = await lstat(sourceDirectory);
  if (!stableFileMetadata(before, after)) {
    throw fail("Worker source changed while it was snapshotted");
  }
  sourceManifest.set(relative(sourceRoot, sourceDirectory), {
    kind: "directory",
    stats: after,
  });
}

function matchingDigest(first, second) {
  return (
    first.byteLength === second.byteLength &&
    timingSafeEqual(first, second)
  );
}

async function verifySourceDirectory({
  sourceDirectory,
  sourceRoot,
  configPath,
  temporaryDirectory,
  excludedPaths,
  sourceManifest,
  observedPaths,
}) {
  const before = await lstat(sourceDirectory);
  const directoryPath = relative(sourceRoot, sourceDirectory);
  const expectedDirectory = sourceManifest.get(directoryPath);
  if (
    !before.isDirectory() ||
    before.isSymbolicLink() ||
    expectedDirectory?.kind !== "directory" ||
    !stableFileMetadata(expectedDirectory.stats, before)
  ) {
    throw fail("Worker source changed while it was snapshotted");
  }
  observedPaths.add(directoryPath);

  const entries = await readdir(sourceDirectory, { withFileTypes: true });
  entries.sort((first, second) => first.name.localeCompare(second.name));
  for (const entry of entries) {
    const sourcePath = join(sourceDirectory, entry.name);
    if (
      isExcludedSnapshotPath(
        sourcePath,
        sourceRoot,
        configPath,
        temporaryDirectory,
        excludedPaths,
      )
    ) {
      continue;
    }
    const relativePath = relative(sourceRoot, sourcePath);
    const stats = await lstat(sourcePath);
    if (stats.isDirectory() && !stats.isSymbolicLink()) {
      await verifySourceDirectory({
        sourceDirectory: sourcePath,
        sourceRoot,
        configPath,
        temporaryDirectory,
        excludedPaths,
        sourceManifest,
        observedPaths,
      });
      continue;
    }
    if (!stats.isFile() || stats.isSymbolicLink()) {
      throw fail("Worker source changed while it was snapshotted");
    }
    const expectedFile = sourceManifest.get(relativePath);
    const source = await readStableRegularFile(
      sourcePath,
      MAX_SNAPSHOT_FILE_BYTES,
    );
    if (
      expectedFile?.kind !== "file" ||
      !stableFileMetadata(expectedFile.stats, source.stats) ||
      !matchingDigest(expectedFile.digest, digest(source.bytes))
    ) {
      throw fail("Worker source changed while it was snapshotted");
    }
    observedPaths.add(relativePath);
  }

  const after = await lstat(sourceDirectory);
  if (!stableFileMetadata(before, after)) {
    throw fail("Worker source changed while it was snapshotted");
  }
}

async function verifySourceTree({
  sourceRoot,
  configPath,
  temporaryDirectory,
  excludedPaths,
  sourceManifest,
}) {
  const observedPaths = new Set();
  await verifySourceDirectory({
    sourceDirectory: sourceRoot,
    sourceRoot,
    configPath,
    temporaryDirectory,
    excludedPaths,
    sourceManifest,
    observedPaths,
  });
  if (
    observedPaths.size !== sourceManifest.size ||
    [...sourceManifest.keys()].some((path) => !observedPaths.has(path))
  ) {
    throw fail("Worker source changed while it was snapshotted");
  }
}

async function captureProtectedTreeManifest(root) {
  const manifest = new Map();

  async function capture(directory) {
    const before = await lstat(directory);
    if (!before.isDirectory() || before.isSymbolicLink()) {
      throw fail("protected production snapshot contains an unsupported entry");
    }
    const directoryPath = relative(root, directory);
    const entries = await readdir(directory, { withFileTypes: true });
    entries.sort((first, second) => first.name.localeCompare(second.name));
    for (const entry of entries) {
      const path = join(directory, entry.name);
      const relativePath = relative(root, path);
      const stats = await lstat(path);
      if (relativePath === "node_modules") {
        if (!stats.isSymbolicLink() || await readlink(path) !== DEPENDENCIES) {
          throw fail("protected Cloudflare dependencies changed");
        }
        manifest.set(relativePath, { kind: "dependencies", stats });
        continue;
      }
      if (stats.isDirectory() && !stats.isSymbolicLink()) {
        await capture(path);
        continue;
      }
      if (!stats.isFile() || stats.isSymbolicLink()) {
        throw fail(
          "protected production snapshot contains an unsupported entry",
        );
      }
      const source = await readStableRegularFile(
        path,
        MAX_SNAPSHOT_FILE_BYTES,
      );
      manifest.set(relativePath, {
        kind: "file",
        stats: source.stats,
        digest: digest(source.bytes),
      });
    }
    const after = await lstat(directory);
    if (!stableFileMetadata(before, after)) {
      throw fail("protected production snapshot changed");
    }
    manifest.set(directoryPath, {
      kind: "directory",
      stats: after,
    });
  }

  await capture(root);
  return manifest;
}

async function verifyProtectedTreeManifest(root, manifest) {
  const current = await captureProtectedTreeManifest(root);
  if (current.size !== manifest.size) {
    throw fail("protected production snapshot changed");
  }
  for (const [path, expected] of manifest) {
    const actual = current.get(path);
    if (
      actual?.kind !== expected.kind ||
      !stableFileMetadata(expected.stats, actual.stats) ||
      (expected.kind === "file" && !matchingDigest(expected.digest, actual.digest))
    ) {
      throw fail("protected production snapshot changed");
    }
  }
}

async function verifyProductionSnapshot(snapshot, contract) {
  await verifyProtectedTreeManifest(
    snapshot.workerDirectory,
    snapshot.workerManifest,
  );
  const config = await readStableRegularFile(
    snapshot.configPath,
    MAX_CONFIGURATION_BYTES,
  );
  const expectedDigest = digest(contract.configBytes);
  const actualDigest = digest(config.bytes);
  if (
    expectedDigest.byteLength !== actualDigest.byteLength ||
    !timingSafeEqual(expectedDigest, actualDigest)
  ) {
    throw fail("protected Cloudflare configuration snapshot changed");
  }
  await readStableRegularFile(
    join(snapshot.workerDirectory, "src", "index.ts"),
    MAX_SNAPSHOT_FILE_BYTES,
  );
}

export async function createProtectedProductionSnapshot(
  contract,
  {
    temporaryRoot = tmpdir(),
    excludedPaths = [],
    snapshotHooks = {},
  } = {},
) {
  const sourceRoot = dirname(resolve(contract.configPath));
  const exactConfig = parseExactConfiguration(contract.configBytes);
  if (
    basename(contract.configPath) !== "cloudflare.config.ts" ||
    exactConfig.worker.name !== contract.workerName ||
    exactConfig.accountId !== contract.accountId ||
    exactConfig.worker.env.ALCHEMY_KEY_ID.value !== contract.keyId
  ) {
    throw fail("production Cloudflare contract is invalid");
  }
  if (
    !Array.isArray(excludedPaths) ||
    excludedPaths.some((path) =>
      typeof path !== "string" ||
      resolve(path) !== path
    )
  ) {
    throw fail("production snapshot exclusions are invalid");
  }
  if (
    !isPlainObject(snapshotHooks) ||
    (
      snapshotHooks.beforeSourceTreeVerification !== undefined &&
      typeof snapshotHooks.beforeSourceTreeVerification !== "function"
    ) ||
    Object.keys(snapshotHooks).some(
      (key) => key !== "beforeSourceTreeVerification",
    )
  ) {
    throw fail("production snapshot hooks are invalid");
  }
  const exactExcludedPaths = new Set(excludedPaths);

  const canonicalTemporaryRoot = await realpath(resolve(temporaryRoot));
  const temporaryDirectory = await mkdtemp(
    join(canonicalTemporaryRoot, "alchemy-jwt-rollout-"),
  );
  let snapshot;
  try {
    await chmod(temporaryDirectory, 0o700);
    const workerDirectory = join(temporaryDirectory, "worker");
    const sourceManifest = new Map();
    await copyProtectedDirectory({
      sourceDirectory: sourceRoot,
      destinationDirectory: workerDirectory,
      sourceRoot,
      configPath: contract.configPath,
      temporaryDirectory,
      excludedPaths: exactExcludedPaths,
      sourceManifest,
    });
    await snapshotHooks.beforeSourceTreeVerification?.({
      sourceRoot,
    });
    await verifySourceTree({
      sourceRoot,
      configPath: contract.configPath,
      temporaryDirectory,
      excludedPaths: exactExcludedPaths,
      sourceManifest,
    });
    const configPath = await writeProtectedFile(
      workerDirectory,
      "cloudflare.config.ts",
      contract.configBytes,
    );
    await symlink(DEPENDENCIES, join(workerDirectory, "node_modules"), "dir");
    const workerManifest =
      await captureProtectedTreeManifest(workerDirectory);
    snapshot = {
      configPath,
      workerDirectory,
      workerManifest,
      verify: () => verifyProductionSnapshot(snapshot, contract),
      cleanup: () => rm(temporaryDirectory, {
        recursive: true,
        force: true,
      }),
    };
    await snapshot.verify();
    return snapshot;
  } catch (error) {
    await rm(temporaryDirectory, {
      recursive: true,
      force: true,
    }).catch(() => undefined);
    if (error instanceof SafeProductionCloudflareError) {
      throw error;
    }
    throw fail("protected production snapshot could not be created");
  }
}

export function productionCloudflareArguments({
  commandArguments,
  configPath,
  workerName,
}) {
  if (!isValidWorkerName(workerName)) {
    throw fail("production Worker name is invalid");
  }
  if (
    typeof configPath !== "string" ||
    configPath !== resolve(configPath) ||
    basename(configPath) !== "cloudflare.config.ts"
  ) {
    throw fail("protected production snapshot path is invalid");
  }
  if (!Array.isArray(commandArguments) || commandArguments[0] !== "workers") {
    throw fail("production Cloudflare command is invalid");
  }
  const [, resource, action, option, limit] = commandArguments;
  const list = action === "list" &&
    (resource === "versions" || resource === "deployments") &&
    commandArguments.length === 3;
  const status = resource === "deployments" && action === "list" &&
    commandArguments.length === 5 &&
    option === "--page=1" && limit === "--per-page=1";
  const deploy = resource === "deployments" && action === "create" &&
    commandArguments.length === 4 &&
    typeof option === "string" && option.startsWith("--body={");
  if (!list && !status && !deploy) {
    throw fail("production Cloudflare command contains a forbidden override");
  }
  return [PINNED_CF_PATH, ...commandArguments, `--worker=${workerName}`];
}

export async function spawnPinnedProductionCloudflare({
  arguments_,
  accountId,
  workingDirectory,
  parentEnvironment = process.env,
  spawnProcess = spawn,
  stdio = "inherit",
}) {
  if (
    !Array.isArray(arguments_) ||
    arguments_[0] !== PINNED_CF_PATH ||
    typeof workingDirectory !== "string" ||
    resolve(workingDirectory) !== workingDirectory ||
    typeof arguments_.at(-1) !== "string" ||
    !arguments_.at(-1).startsWith("--worker=") ||
    !isValidWorkerName(arguments_.at(-1).slice("--worker=".length))
  ) {
    throw fail("pinned Cloudflare invocation is invalid");
  }
  const child = spawnProcess(process.execPath, arguments_, {
    cwd: workingDirectory,
    env: productionCloudflareEnvironment(parentEnvironment, accountId),
    shell: false,
    stdio,
  });
  const exitCode = await new Promise((resolveExit, rejectExit) => {
    child.once("error", rejectExit);
    child.once("close", resolveExit);
  }).catch(() => {
    throw fail("Cloudflare command could not be started");
  });
  if (exitCode !== 0) {
    throw fail("Cloudflare command failed");
  }
}

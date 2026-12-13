#!/usr/bin/env node

import {
  createHash,
  timingSafeEqual,
} from "node:crypto";
import { constants } from "node:fs";
import {
  chmod,
  mkdtemp,
  open,
  realpath,
  rm,
} from "node:fs/promises";
import {
  constants as osConstants,
  tmpdir,
} from "node:os";
import {
  basename,
  dirname,
  join,
  resolve,
  sep,
} from "node:path";
import process from "node:process";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { types as utilTypes } from "node:util";

import {
  disposeRequestProofKeyCredential,
  prepareValidatedKeypair,
  prepareRequestProofKeyCredential,
  readBoundedRegularFile,
  readValidatedRequestProofKey,
  SafePreflightError,
} from "./validate-keypair.mjs";
import {
  createProtectedProductionSnapshot,
  isValidWorkerName,
  loadProductionCloudflareContract,
  loadProductionCloudflareEnvironment,
  PINNED_CF_PATH,
  productionCloudflareEnvironment,
  PRODUCTION_CF_CONFIG_PATH,
  SafeProductionCloudflareError,
} from "./production-contract.mjs";

const MAX_SECRETS_FILE_BYTES = 32 * 1_024;
const MAX_UPLOAD_RESULT_BYTES = 64 * 1_024;
const MAX_CAPTURED_OUTPUT_BYTES = 2 * 1_024 * 1_024;
// cf needs five seconds to escalate shutdown of its detached Vite build.
const CHILD_TERMINATION_GRACE_MILLISECONDS = 7_000;
const PRINTABLE_KEY_ID = /^[\u0021-\u007e]{1,256}$/u;
const PRINTABLE_TAG = /^[\u0021-\u007e]{1,128}$/u;
const PRINTABLE_MESSAGE = /^[\u0020-\u007e]{1,512}$/u;
const CANONICAL_UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const HANDLED_SIGNALS = [
  "SIGHUP",
  "SIGINT",
  "SIGTERM",
];

export class SafeUploadError extends Error {
  constructor(message) {
    super(message);
    this.name = "SafeUploadError";
  }
}

export class UploadInterruptedError extends Error {
  constructor(signal) {
    super("validated Worker version upload interrupted");
    this.name = "UploadInterruptedError";
    this.signal = signal;
  }
}

function fail(message) {
  return new SafeUploadError(message);
}

function usage() {
  return [
    "Usage: node scripts/upload-validated-version.mjs [options]",
    "",
    "Required options:",
    "  --secrets-file PATH",
    "  --public-key-file PATH",
    "  --expected-kid KID",
    "  --tag TAG",
    "  --message MESSAGE",
    "",
    "The command validates and snapshots the signing bundle before invoking",
    "the pinned local cf workers versions create command.",
    "ALCHEMY_JWT_REQUEST_PROOF_KEY is read from the environment or login Keychain.",
    "CLOUDFLARE_API_TOKEN is read from the environment or login Keychain.",
  ].join("\n");
}

export function parseUploadArguments(arguments_) {
  if (arguments_.length === 1 && arguments_[0] === "--help") {
    return { help: true };
  }

  const parsed = {
    help: false,
    secretsFile: undefined,
    publicKeyFile: undefined,
    expectedKid: undefined,
    tag: undefined,
    message: undefined,
  };
  const fields = new Map([
    ["--secrets-file", "secretsFile"],
    ["--public-key-file", "publicKeyFile"],
    ["--expected-kid", "expectedKid"],
    ["--tag", "tag"],
    ["--message", "message"],
  ]);

  for (let index = 0; index < arguments_.length; index += 1) {
    const argument = arguments_[index];
    const field = fields.get(argument);
    if (field === undefined) {
      throw fail("unknown command-line option");
    }
    const value = arguments_[index + 1];
    if (value === undefined || value.startsWith("--")) {
      throw fail(`missing value for ${argument}`);
    }
    if (parsed[field] !== undefined) {
      throw fail(`duplicate option ${argument}`);
    }
    parsed[field] = value;
    index += 1;
  }

  if (
    parsed.secretsFile === undefined ||
    parsed.publicKeyFile === undefined ||
    parsed.expectedKid === undefined ||
    parsed.tag === undefined ||
    parsed.message === undefined
  ) {
    throw fail("all upload options are required");
  }
  if (
    !PRINTABLE_KEY_ID.test(parsed.expectedKid) ||
    !PRINTABLE_TAG.test(parsed.tag) ||
    !PRINTABLE_MESSAGE.test(parsed.message)
  ) {
    throw fail("upload metadata is invalid");
  }
  return parsed;
}

function digest(bytes) {
  return createHash("sha256").update(bytes).digest();
}

async function requireMatchingConfiguration(
  expectedKid,
  configPath,
  contractLoader,
) {
  let contract;
  try {
    contract = await contractLoader({ configPath });
  } catch {
    throw fail("Cloudflare configuration could not be validated");
  }
  if (contract.keyId !== expectedKid) {
    throw fail(
      "Cloudflare key ID configuration does not match expected metadata",
    );
  }
  return contract;
}

function interruptionFromAbortSignal(abortSignal) {
  if (!abortSignal?.aborted) {
    return undefined;
  }
  let reason;
  try {
    reason = abortSignal.reason;
  } catch {
    return new UploadInterruptedError("SIGTERM");
  }
  return (
    utilTypes.isNativeError(reason) &&
    reason instanceof UploadInterruptedError
  )
    ? reason
    : new UploadInterruptedError("SIGTERM");
}

function throwIfInterrupted(abortSignal) {
  const interruption = interruptionFromAbortSignal(abortSignal);
  if (interruption !== undefined) {
    throw interruption;
  }
}

function safelyDisposeCredentialResult(result, disposeResult) {
  if (typeof disposeResult !== "function") {
    return;
  }
  try {
    disposeResult(result);
  } catch {
  }
}

async function awaitCredentialLookup(
  operation,
  abortSignal,
  disposeResult,
) {
  throwIfInterrupted(abortSignal);
  let result;
  try {
    result = await operation();
  } catch (error) {
    throwIfInterrupted(abortSignal);
    throw error;
  }
  const interruption = interruptionFromAbortSignal(abortSignal);
  if (interruption !== undefined) {
    safelyDisposeCredentialResult(result, disposeResult);
    throw interruption;
  }
  return result;
}

async function writeProtectedFile(directory, name, bytes) {
  const path = join(directory, name);
  const noFollow = constants.O_NOFOLLOW ?? 0;
  const handle = await open(
    path,
    constants.O_WRONLY |
      constants.O_CREAT |
      constants.O_EXCL |
      noFollow,
    0o600,
  );
  try {
    await handle.writeFile(bytes);
    await handle.sync();
    const stats = await handle.stat();
    const effectiveUserID = process.geteuid?.() ?? process.getuid?.();
    if (
      !stats.isFile() ||
      stats.uid !== effectiveUserID ||
      (stats.mode & 0o777) !== 0o600 ||
      stats.size !== bytes.byteLength
    ) {
      throw fail("protected upload snapshot could not be created");
    }
  } finally {
    await handle.close().catch(() => undefined);
  }
  return path;
}

async function verifyProtectedSnapshot(path, expectedDigest) {
  const bytes = await readBoundedRegularFile(
    path,
    MAX_SECRETS_FILE_BYTES,
    { requirePrivatePermissions: true },
  );
  const actualDigest = digest(bytes);
  bytes.fill(0);
  if (
    actualDigest.byteLength !== expectedDigest.byteLength ||
    !timingSafeEqual(actualDigest, expectedDigest)
  ) {
    throw fail("protected upload snapshot changed before upload");
  }
}

export function parseVersionUploadOutput(bytes, expectedWorkerName) {
  const invalid = () => fail("Cloudflare version upload result is invalid");
  if (
    !(bytes instanceof Uint8Array) ||
    bytes.byteLength === 0 ||
    bytes.byteLength > MAX_UPLOAD_RESULT_BYTES ||
    !isValidWorkerName(expectedWorkerName)
  ) {
    throw invalid();
  }
  let text;
  let upload;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    upload = JSON.parse(text);
  } catch {
    throw invalid();
  }
  if (
    text !== `${JSON.stringify(upload)}\n` ||
    upload?.type !== "version-upload" ||
    upload.version !== 1 ||
    upload.worker_name !== expectedWorkerName ||
    upload.worker_name_overridden !== false ||
    upload.preview_url !== undefined ||
    upload.preview_alias_url !== undefined ||
    typeof upload.version_id !== "string" ||
    !CANONICAL_UUID.test(upload.version_id) ||
    typeof upload.timestamp !== "string" ||
    !Number.isFinite(Date.parse(upload.timestamp)) ||
    new Date(upload.timestamp).toISOString() !== upload.timestamp
  ) {
    throw invalid();
  }
  return upload.version_id;
}

async function readUploadedVersionID(outputFilePath, workerName) {
  let bytes;
  try {
    bytes = await readBoundedRegularFile(
      outputFilePath,
      MAX_UPLOAD_RESULT_BYTES,
      { requirePrivatePermissions: true },
    );
  } catch {
    throw fail("Cloudflare version upload result could not be read safely");
  }
  return parseVersionUploadOutput(bytes, workerName);
}

export async function runPinnedCloudflare({
  snapshotPath,
  outputFilePath,
  cloudflareConfigPath,
  workerName,
  accountId,
  tag,
  message,
  abortSignal,
  spawnProcess = spawn,
  childTerminationGraceMilliseconds =
    CHILD_TERMINATION_GRACE_MILLISECONDS,
  parentEnvironment = process.env,
  setTimeoutFunction = setTimeout,
  clearTimeoutFunction = clearTimeout,
}) {
  throwIfInterrupted(abortSignal);
  const workerDirectory = dirname(cloudflareConfigPath);
  if (
    resolve(cloudflareConfigPath) !== cloudflareConfigPath ||
    basename(cloudflareConfigPath) !== "cloudflare.config.ts" ||
    snapshotPath !== join(dirname(workerDirectory), "cloudflare-secrets.json") ||
    outputFilePath !== join(dirname(workerDirectory), "cf-output.ndjson") ||
    !isValidWorkerName(workerName)
  ) {
    throw fail("protected Cloudflare upload target is invalid");
  }
  const child = spawnProcess(
    process.execPath,
    [
      PINNED_CF_PATH,
      "workers",
      "versions",
      "create",
      "--worker",
      workerName,
      `--tag=${tag}`,
      `--message=${message}`,
      "--secrets-file",
      snapshotPath,
    ],
    {
      cwd: workerDirectory,
      env: {
        ...productionCloudflareEnvironment(parentEnvironment, accountId),
        // cf 1.1.0 uses this variable for its structured version upload result.
        WRANGLER_OUTPUT_FILE_PATH: outputFilePath,
      },
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
    },
  );

  const stderrChunks = [];
  let capturedBytes = 0;
  let childError;
  let childClosed = false;
  let forceKillTimer;
  let terminationRequested = false;

  function requestTermination(signal) {
    if (terminationRequested || childClosed) {
      return;
    }
    terminationRequested = true;
    try {
      child.kill(signal);
    } catch {
    }
    forceKillTimer = setTimeoutFunction(() => {
      if (!childClosed) {
        try {
          child.kill("SIGKILL");
        } catch {
        }
      }
    }, Math.max(0, childTerminationGraceMilliseconds));
    forceKillTimer.unref?.();
  }

  function capture(chunk, keep) {
    capturedBytes += Buffer.byteLength(chunk);
    if (capturedBytes > MAX_CAPTURED_OUTPUT_BYTES) {
      requestTermination("SIGTERM");
      return;
    }
    if (keep) {
      stderrChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
    }
  }
  child.stdout.on("data", (chunk) => capture(chunk, false));
  child.stderr.on("data", (chunk) => capture(chunk, true));
  child.stdout.on("error", (error) => {
    childError ??= error;
    requestTermination("SIGTERM");
  });
  child.stderr.on("error", (error) => {
    childError ??= error;
    requestTermination("SIGTERM");
  });

  const closePromise = new Promise((resolveExit) => {
    child.once("error", (error) => {
      childError = error;
    });
    child.once("close", (code) => {
      childClosed = true;
      resolveExit(code);
    });
  });

  const onAbort = () => {
    requestTermination("SIGTERM");
  };
  abortSignal?.addEventListener("abort", onAbort, { once: true });
  if (abortSignal?.aborted) {
    onAbort();
  }

  let exitCode;
  try {
    exitCode = await closePromise;
  } finally {
    abortSignal?.removeEventListener("abort", onAbort);
    if (forceKillTimer !== undefined) {
      clearTimeoutFunction(forceKillTimer);
    }
  }

  throwIfInterrupted(abortSignal);
  if (capturedBytes > MAX_CAPTURED_OUTPUT_BYTES || childError !== undefined) {
    throw fail("Cloudflare version upload failed");
  }
  if (exitCode !== 0) {
    const stderr = Buffer.concat(stderrChunks);
    if (stderr.includes("Aborting the upload operation because of conflicts")) {
      throw fail("reconcile conflicting remote changes before uploading");
    }
    throw fail("Cloudflare version upload failed");
  }
}

export async function safeUploadVersion(
  options,
  {
    temporaryRoot = tmpdir(),
    runner = runPinnedCloudflare,
    cloudflareConfigPath = PRODUCTION_CF_CONFIG_PATH,
    contractLoader = loadProductionCloudflareContract,
    beforeSnapshotVerification,
    removeTemporaryDirectory = (path) => rm(path, {
      recursive: true,
      force: true,
    }),
    stdout = (message) => process.stdout.write(message),
    productionSnapshotFactory = createProtectedProductionSnapshot,
    abortSignal,
    expectedRequestProofKeyFingerprint,
    requestProofKeyReader,
    keypairPreparer = prepareValidatedKeypair,
    parentEnvironment = process.env,
    cloudflareEnvironmentLoader = loadProductionCloudflareEnvironment,
  } = {},
) {
  let secretsBytes;
  let preparedRequestProofKeyCredential;
  try {
    const usesDefaultRequestProofKeyReader =
      requestProofKeyReader === undefined ||
      requestProofKeyReader === null;
    if (usesDefaultRequestProofKeyReader) {
      preparedRequestProofKeyCredential =
        prepareRequestProofKeyCredential(parentEnvironment);
    }
    throwIfInterrupted(abortSignal);
    const cloudflareEnvironment = await awaitCredentialLookup(
      () => cloudflareEnvironmentLoader(
        parentEnvironment,
        { abortSignal },
      ),
      abortSignal,
    );
    const selectedRequestProofKeyReader = usesDefaultRequestProofKeyReader
      ? readValidatedRequestProofKey
      : requestProofKeyReader;
    const effectiveRequestProofKeyReader = (dependencies = {}) =>
      awaitCredentialLookup(
        () => selectedRequestProofKeyReader({
          ...dependencies,
          ...(
            usesDefaultRequestProofKeyReader
              ? {
                preparedCredential:
                  preparedRequestProofKeyCredential,
              }
              : {}
          ),
          abortSignal,
        }),
        abortSignal,
        (proofKey) => proofKey?.fill(0),
      );
    throwIfInterrupted(abortSignal);
    const contract = await requireMatchingConfiguration(
      options.expectedKid,
      cloudflareConfigPath,
      contractLoader,
    );
    throwIfInterrupted(abortSignal);
    const preparedKeypair = await awaitCredentialLookup(
      () => keypairPreparer(options, {
        expectedRequestProofKeyFingerprint,
        requestProofKeyReader: effectiveRequestProofKeyReader,
        abortSignal,
      }),
      abortSignal,
      (result) => result?.secretsBytes?.fill(0),
    );
    ({ secretsBytes } = preparedKeypair);
    throwIfInterrupted(abortSignal);
    const expectedDigest = digest(secretsBytes);
    const canonicalTemporaryRoot = await realpath(
      resolve(temporaryRoot),
    );
    const temporaryDirectory = await mkdtemp(
      join(canonicalTemporaryRoot, "alchemy-jwt-upload-"),
    );

    let operationError;
    let uploadedVersionID;
    try {
      throwIfInterrupted(abortSignal);
      await chmod(temporaryDirectory, 0o700);
      const productionSnapshot = await productionSnapshotFactory(
        contract,
        {
          temporaryRoot: temporaryDirectory,
          excludedPaths: [
            options.secretsFile,
            options.publicKeyFile,
          ],
        },
      );
      const protectedDirectory = dirname(
        productionSnapshot.workerDirectory,
      );
      if (
        resolve(protectedDirectory) !== protectedDirectory ||
        !protectedDirectory.startsWith(`${temporaryDirectory}${sep}`) ||
        dirname(productionSnapshot.configPath) !==
          productionSnapshot.workerDirectory
      ) {
        throw fail("protected Worker snapshot paths are invalid");
      }
      const snapshotPath = await writeProtectedFile(
        protectedDirectory,
        "cloudflare-secrets.json",
        secretsBytes,
      );
      await beforeSnapshotVerification?.(snapshotPath);
      throwIfInterrupted(abortSignal);
      const current = await requireMatchingConfiguration(
        options.expectedKid,
        cloudflareConfigPath,
        contractLoader,
      );
      if (!current.configBytes.equals(contract.configBytes)) {
        throw fail("Worker source snapshot changed before upload");
      }
      const outputFilePath = await writeProtectedFile(
        protectedDirectory,
        "cf-output.ndjson",
        Buffer.alloc(0),
      );
      await productionSnapshot.verify();
      await verifyProtectedSnapshot(snapshotPath, expectedDigest);
      throwIfInterrupted(abortSignal);
      await runner({
        snapshotPath,
        outputFilePath,
        cloudflareConfigPath: productionSnapshot.configPath,
        workerName: contract.workerName,
        accountId: contract.accountId,
        tag: options.tag,
        message: options.message,
        abortSignal,
        parentEnvironment: cloudflareEnvironment,
      });
      throwIfInterrupted(abortSignal);
      uploadedVersionID = await readUploadedVersionID(
        outputFilePath,
        contract.workerName,
      );
    } catch (error) {
      operationError =
        error instanceof SafeUploadError ||
        error instanceof SafePreflightError ||
        error instanceof UploadInterruptedError
          ? error
          : fail("validated Worker version upload failed");
    }

    try {
      await removeTemporaryDirectory(temporaryDirectory);
    } catch {
      const prefix = operationError?.message;
      throw fail(
        prefix === undefined
          ? "protected upload snapshot cleanup failed"
          : `${prefix}; protected upload snapshot cleanup also failed`,
      );
    }

    if (operationError !== undefined) {
      throw operationError;
    }
    stdout(`validated-upload: pass version=${uploadedVersionID}\n`);
    return uploadedVersionID;
  } finally {
    secretsBytes?.fill(0);
    disposeRequestProofKeyCredential(
      preparedRequestProofKeyCredential,
    );
  }
}

function installSignalHandlers(signalEmitter, abortController) {
  let receivedSignal;
  const listeners = new Map();
  try {
    for (const signal of HANDLED_SIGNALS) {
      const listener = () => {
        if (receivedSignal === undefined) {
          receivedSignal = signal;
          abortController.abort(
            new UploadInterruptedError(signal),
          );
        }
      };
      listeners.set(signal, listener);
      signalEmitter.on(signal, listener);
    }
  } catch (error) {
    for (const [signal, listener] of listeners) {
      signalEmitter.removeListener(signal, listener);
    }
    throw error;
  }

  let disposed = false;
  return {
    receivedSignal: () => receivedSignal,
    dispose: () => {
      if (disposed) {
        return;
      }
      disposed = true;
      for (const [signal, listener] of listeners) {
        signalEmitter.removeListener(signal, listener);
      }
    },
  };
}

function signalExitCode(signal) {
  const number = osConstants.signals?.[signal];
  return Number.isInteger(number) ? 128 + number : 1;
}

export async function uploadMain(
  arguments_,
  {
    stdout = (message) => process.stdout.write(message),
    stderr = (message) => process.stderr.write(message),
    uploader = safeUploadVersion,
    signalEmitter = process,
    resignal = (signal) => process.kill(process.pid, signal),
  } = {},
) {
  const abortController = new AbortController();
  const signalHandlers = installSignalHandlers(
    signalEmitter,
    abortController,
  );
  let exitCode = 0;
  try {
    const options = parseUploadArguments(arguments_);
    if (options.help) {
      stdout(`${usage()}\n`);
    } else {
      await uploader(options, {
        stdout,
        abortSignal: abortController.signal,
      });
    }
  } catch (error) {
    if (
      !(error instanceof UploadInterruptedError) &&
      signalHandlers.receivedSignal() === undefined
    ) {
      const message =
        error instanceof SafeUploadError ||
        error instanceof SafePreflightError ||
        error instanceof SafeProductionCloudflareError
          ? error.message
          : "unexpected validated upload failure";
      stderr(`validated-upload: failed: ${message}\n`);
    }
    exitCode = 1;
  } finally {
    signalHandlers.dispose();
  }

  const receivedSignal = signalHandlers.receivedSignal();
  if (receivedSignal !== undefined) {
    const conventionalExitCode = signalExitCode(receivedSignal);
    try {
      resignal(receivedSignal);
    } catch {
    }
    return conventionalExitCode;
  }
  return exitCode;
}

const isDirectExecution =
  process.argv[1] !== undefined &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isDirectExecution) {
  process.exitCode = await uploadMain(process.argv.slice(2));
}

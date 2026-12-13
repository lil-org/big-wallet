import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import {
  createHash,
  generateKeyPairSync,
} from "node:crypto";
import { EventEmitter } from "node:events";
import {
  access,
  chmod,
  mkdir,
  mkdtemp,
  readFile,
  realpath,
  rename,
  rm,
  stat,
  symlink,
  unlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, before, test } from "node:test";

import {
  createProtectedProductionSnapshot,
  loadProductionCloudflareContract,
  PINNED_CF_PATH,
} from "./production-contract.mjs";
import {
  parseUploadArguments,
  parseVersionUploadOutput,
  runPinnedCloudflare,
  SafeUploadError,
  safeUploadVersion,
  UploadInterruptedError,
  uploadMain,
} from "./upload-validated-version.mjs";

const EXPECTED_KID = "upload-test-kid";
const EXPECTED_WORKER_NAME = "upload-test-worker";
const UPLOADED_VERSION = "db7cd8d3-4425-4fe7-8c81-01bf963b6067";
const EXPECTED_ACCOUNT_ID = "a".repeat(32);
const REQUEST_PROOF_KEY =
  "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const REQUEST_PROOF_KEY_FINGERPRINT = createHash("sha256")
  .update(REQUEST_PROOF_KEY, "ascii")
  .digest("hex");
const temporaryDirectories = [];
let privatePem;
let publicPem;
let production;

function uploadReceipt(overrides = {}) {
  const receipt = {
    type: "version-upload",
    version: 1,
    worker_name: EXPECTED_WORKER_NAME,
    worker_tag: "worker-tag",
    version_id: UPLOADED_VERSION,
    worker_name_overridden: false,
    bundle_size: { raw_bytes: 2048, gzip_bytes: 1024 },
    timestamp: "2026-12-10T00:00:00.000Z",
    ...overrides,
  };
  return Buffer.from(`${JSON.stringify(receipt)}\n`);
}

async function recordUpload({ outputFilePath, workerName }) {
  await writeFile(outputFilePath, uploadReceipt({ worker_name: workerName }));
}

before(async () => {
  production = await loadProductionCloudflareContract();
  const { privateKey, publicKey } = generateKeyPairSync("rsa", {
    modulusLength: 2_048,
    publicExponent: 65_537,
  });
  privatePem = privateKey
    .export({ format: "pem", type: "pkcs8" })
    .toString();
  publicPem = publicKey
    .export({ format: "pem", type: "spki" })
    .toString();
});

afterEach(async () => {
  await Promise.all(
    temporaryDirectories.splice(0).map((path) =>
      rm(path, { recursive: true, force: true }),
    ),
  );
});

async function uploadOptions({
  configuredKid = EXPECTED_KID,
  changeConfig = (config) => config,
} = {}) {
  const directory = await realpath(
    await mkdtemp(
      join(tmpdir(), "alchemy-jwt-upload-test-"),
    ),
  );
  temporaryDirectories.push(directory);
  await chmod(directory, 0o700);
  const secretsFile = join(directory, "secrets.json");
  const publicKeyFile = join(directory, "public.pem");
  const secretsBytes = Buffer.from(JSON.stringify({
    ALCHEMY_JWT_PRIVATE_KEY: privatePem,
    ALCHEMY_JWT_REQUEST_PROOF_KEY: REQUEST_PROOF_KEY,
  }));
  await writeFile(secretsFile, secretsBytes, { mode: 0o600 });
  await writeFile(publicKeyFile, publicPem, { mode: 0o644 });
  const cloudflareConfigPath = join(directory, "cloudflare.config.ts");
  const configBytes = Buffer.from(changeConfig(
    production.configBytes.toString("utf8")
      .replace(production.keyId, configuredKid),
  ));
  await writeFile(
    cloudflareConfigPath,
    configBytes,
    { mode: 0o600 },
  );
  const sourceDirectory = join(directory, "src");
  const sourcePath = join(sourceDirectory, "index.ts");
  const sourceBytes = Buffer.from("export default {};\n");
  await mkdir(sourceDirectory);
  await writeFile(sourcePath, sourceBytes, { mode: 0o600 });
  return {
    secretsFile,
    publicKeyFile,
    expectedKid: EXPECTED_KID,
    tag: "validated-upload-test",
    message: "Validated upload test",
    secretsBytes,
    configBytes,
    cloudflareConfigPath,
    sourceBytes,
    sourcePath,
  };
}

function uploadDependencies(options, overrides = {}) {
  return {
    cloudflareConfigPath: options.cloudflareConfigPath,
    expectedRequestProofKeyFingerprint:
      REQUEST_PROOF_KEY_FINGERPRINT,
    requestProofKeyReader: async () =>
      Buffer.from(REQUEST_PROOF_KEY, "base64url"),
    cloudflareEnvironmentLoader: async () => ({
      CLOUDFLARE_API_TOKEN: "test-auth-token",
    }),
    runner: async () => assert.fail("unexpected upload"),
    stdout: () => undefined,
    ...overrides,
  };
}

test("parses only the fixed validated-upload interface", () => {
  assert.deepEqual(
    parseUploadArguments([
      "--secrets-file", "/protected/secrets.json",
      "--public-key-file", "/protected/public.pem",
      "--expected-kid", EXPECTED_KID,
      "--tag", "release-tag",
      "--message", "Release message",
    ]),
    {
      help: false,
      secretsFile: "/protected/secrets.json",
      publicKeyFile: "/protected/public.pem",
      expectedKid: EXPECTED_KID,
      tag: "release-tag",
      message: "Release message",
    },
  );
  assert.throws(
    () => parseUploadArguments([
      "--secrets-file", "/protected/secrets.json",
      "--public-key-file", "/protected/public.pem",
      "--expected-kid", EXPECTED_KID,
      "--tag", "release-tag",
      "--message", "Release message",
      "--keep-vars", "true",
    ]),
    /unknown command-line option/u,
  );
});

test("parses one version receipt from the pinned cf upload", () => {
  const valid = uploadReceipt();
  const text = valid.toString("utf8");
  assert.equal(
    parseVersionUploadOutput(valid, EXPECTED_WORKER_NAME),
    UPLOADED_VERSION,
  );
  for (const bytes of [
    Buffer.alloc(0),
    Buffer.alloc(64 * 1024 + 1),
    Buffer.concat([Buffer.from([0xff]), valid]),
    valid.subarray(0, -1),
    Buffer.from("Version upload complete\n"),
    Buffer.from("null\n"),
    Buffer.from(text.replace('{"type":', '{"type":"deploy","type":')),
    Buffer.concat([valid, valid]),
    uploadReceipt({ type: "deploy" }),
    uploadReceipt({ version: 2 }),
    uploadReceipt({ worker_name: "another-worker" }),
    uploadReceipt({ worker_name_overridden: true }),
    uploadReceipt({ preview_url: "https://example.invalid/" }),
    uploadReceipt({ preview_alias_url: "https://example.invalid/" }),
    uploadReceipt({ timestamp: "2026-12-10" }),
    uploadReceipt({ version_id: null }),
    uploadReceipt({ version_id: UPLOADED_VERSION.toUpperCase() }),
    uploadReceipt({ version_id: `${UPLOADED_VERSION} extra` }),
  ]) {
    assert.throws(
      () => parseVersionUploadOutput(bytes, EXPECTED_WORKER_NAME),
      SafeUploadError,
    );
  }
});

test("uploads an immutable protected snapshot and cleans it up", async () => {
  const options = await uploadOptions();
  let snapshotPath;
  let stagedConfigPath;
  let outputFilePath;

  await safeUploadVersion(options, uploadDependencies(options, {
    runner: async (invocation) => {
      snapshotPath = invocation.snapshotPath;
      outputFilePath = invocation.outputFilePath;
      stagedConfigPath = invocation.cloudflareConfigPath;
      assert.notEqual(snapshotPath, options.secretsFile);
      assert.notEqual(stagedConfigPath, options.cloudflareConfigPath);
      const fileStats = await stat(snapshotPath);
      const directoryStats = await stat(dirname(snapshotPath));
      assert.equal(fileStats.mode & 0o777, 0o600);
      assert.equal(directoryStats.mode & 0o777, 0o700);
      assert.equal(dirname(snapshotPath), dirname(dirname(stagedConfigPath)));
      assert.equal(dirname(outputFilePath), dirname(snapshotPath));
      assert.equal((await stat(outputFilePath)).mode & 0o777, 0o600);
      assert.deepEqual(await readFile(outputFilePath), Buffer.alloc(0));
      await writeFile(
        options.secretsFile,
        Buffer.alloc(options.secretsBytes.byteLength, 0x78),
      );
      await writeFile(
        options.cloudflareConfigPath,
        Buffer.from("{}"),
      );
      await writeFile(
        options.sourcePath,
        Buffer.from("throw new Error();\n"),
      );
      assert.deepEqual(
        await readFile(snapshotPath),
        options.secretsBytes,
      );
      assert.deepEqual(
        await readFile(stagedConfigPath),
        options.configBytes,
      );
      assert.deepEqual(
        await readFile(
          join(dirname(stagedConfigPath), "src", "index.ts"),
        ),
        options.sourceBytes,
      );
      assert.equal(invocation.tag, options.tag);
      assert.equal(invocation.message, options.message);
      assert.equal(invocation.workerName, production.workerName);
      assert.equal(invocation.accountId, production.accountId);
      assert.deepEqual(invocation.parentEnvironment, {
        CLOUDFLARE_API_TOKEN: "test-auth-token",
      });
      await recordUpload(invocation);
    },
  }));

  await assert.rejects(access(snapshotPath));
  await assert.rejects(access(stagedConfigPath));
  await assert.rejects(access(outputFilePath));
});

test("validated upload emits only the parsed uploaded version after cleanup", async () => {
  const options = await uploadOptions();
  const output = [];
  let snapshotPath;
  let cleaned = false;
  const version = await safeUploadVersion(
    options,
    uploadDependencies(options, {
      stdout: (message) => {
        assert.equal(cleaned, true);
        output.push(message);
      },
      runner: async (invocation) => {
        snapshotPath = invocation.snapshotPath;
        return runPinnedCloudflare({
          ...invocation,
          spawnProcess: () => {
            const child = fakeChild(() => true);
            recordUpload(invocation).then(
              () => child.emit("close", 0),
              () => child.emit("close", 1),
            );
            return child;
          },
        });
      },
      removeTemporaryDirectory: async (path) => {
        await rm(path, { recursive: true, force: true });
        cleaned = true;
      },
    }),
  );
  assert.equal(version, UPLOADED_VERSION);
  assert.deepEqual(output, [
    `validated-upload: pass version=${UPLOADED_VERSION}\n`,
  ]);
  await assert.rejects(access(snapshotPath));
});

test("validated upload clears retained signing-bundle bytes", async () => {
  for (const failRunner of [false, true]) {
    const options = await uploadOptions();
    const retainedSecrets = Buffer.from("sensitive signing bundle");
    const operation = safeUploadVersion(
      options,
      uploadDependencies(options, {
        keypairPreparer: async () => ({
          secretsBytes: retainedSecrets,
        }),
        runner: async (invocation) => {
          if (failRunner) {
            throw new SafeUploadError("test runner failure");
          }
          await recordUpload(invocation);
        },
      }),
    );
    if (failRunner) {
      await assert.rejects(operation, /test runner failure/u);
    } else {
      assert.equal(await operation, UPLOADED_VERSION);
    }
    assert.deepEqual(
      retainedSecrets,
      Buffer.alloc(retainedSecrets.byteLength),
    );
  }
});

test("proof credential cancellation clears a successfully returned key", async () => {
  const options = await uploadOptions();
  const controller = new AbortController();
  const interruption = new UploadInterruptedError("SIGINT");
  const retainedProofKey = Buffer.from(
    REQUEST_PROOF_KEY,
    "base64url",
  );
  let keypairPreparations = 0;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      abortSignal: controller.signal,
      requestProofKeyReader: async () => {
        queueMicrotask(() => controller.abort(interruption));
        return retainedProofKey;
      },
      keypairPreparer: async (_options, dependencies) => {
        keypairPreparations += 1;
        await dependencies.requestProofKeyReader({
          expectedFingerprint: REQUEST_PROOF_KEY_FINGERPRINT,
        });
        assert.fail("cancelled proof lookup must not return");
      },
    })),
    (error) => error === interruption,
  );

  assert.equal(keypairPreparations, 1);
  assert.deepEqual(
    retainedProofKey,
    Buffer.alloc(retainedProofKey.byteLength),
  );
});

test("keypair cancellation clears a successfully returned signing bundle", async () => {
  const options = await uploadOptions();
  const controller = new AbortController();
  const interruption = new UploadInterruptedError("SIGTERM");
  const retainedSecrets = Buffer.from("sensitive signing bundle");

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      abortSignal: controller.signal,
      keypairPreparer: async () => {
        queueMicrotask(() => controller.abort(interruption));
        return { secretsBytes: retainedSecrets };
      },
    })),
    (error) => error === interruption,
  );

  assert.deepEqual(
    retainedSecrets,
    Buffer.alloc(retainedSecrets.byteLength),
  );
});

test("validated upload captures and disposes the proof environment before config validation", async () => {
  const options = await uploadOptions();
  const parentEnvironment = {
    ALCHEMY_JWT_REQUEST_PROOF_KEY: REQUEST_PROOF_KEY,
    CLOUDFLARE_API_TOKEN: "test-auth-token",
  };
  let configReads = 0;
  let keypairPreparations = 0;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      parentEnvironment,
      requestProofKeyReader: undefined,
      cloudflareEnvironmentLoader: undefined,
      contractLoader: async () => {
        configReads += 1;
        assert.equal(
          Object.hasOwn(
            parentEnvironment,
            "ALCHEMY_JWT_REQUEST_PROOF_KEY",
          ),
          false,
        );
        parentEnvironment.ALCHEMY_JWT_REQUEST_PROOF_KEY =
          "reintroduced-proof-secret";
        throw new Error("injected config validation failure");
      },
      keypairPreparer: async () => {
        keypairPreparations += 1;
      },
    })),
    /Cloudflare configuration could not be validated/u,
  );

  assert.equal(configReads, 1);
  assert.equal(keypairPreparations, 0);
  assert.equal(
    Object.hasOwn(
      parentEnvironment,
      "ALCHEMY_JWT_REQUEST_PROOF_KEY",
    ),
    false,
  );
});

test("validated upload resolves both secrets from its supplied environment", async () => {
  const options = await uploadOptions();
  const parentEnvironment = {
    ALCHEMY_JWT_REQUEST_PROOF_KEY: REQUEST_PROOF_KEY,
    CLOUDFLARE_API_TOKEN: "test-auth-token",
  };
  let runnerEnvironment;
  await safeUploadVersion(
    options,
    uploadDependencies(options, {
      requestProofKeyReader: undefined,
      parentEnvironment,
      cloudflareEnvironmentLoader: undefined,
      keypairPreparer: async (_options, dependencies) => {
        const proofKey = await dependencies.requestProofKeyReader({
          expectedFingerprint: REQUEST_PROOF_KEY_FINGERPRINT,
        });
        assert.deepEqual(
          proofKey,
          Buffer.from(REQUEST_PROOF_KEY, "base64url"),
        );
        proofKey.fill(0);
        return {
          secretsBytes: Buffer.from("sensitive signing bundle"),
        };
      },
      runner: async (invocation) => {
        runnerEnvironment = invocation.parentEnvironment;
        await recordUpload(invocation);
      },
    }),
  );
  assert.equal(
    runnerEnvironment.CLOUDFLARE_API_TOKEN,
    "test-auth-token",
  );
  assert.equal(
    Object.hasOwn(parentEnvironment, "CLOUDFLARE_API_TOKEN"),
    false,
  );
  assert.equal(
    Object.hasOwn(
      parentEnvironment,
      "ALCHEMY_JWT_REQUEST_PROOF_KEY",
    ),
    false,
  );
});

test("Cloudflare credential interruption keeps signal identity and stops later work", async () => {
  const options = await uploadOptions();
  const controller = new AbortController();
  const interruption = new UploadInterruptedError("SIGINT");
  let configReads = 0;
  let keypairPreparations = 0;
  let snapshotCreations = 0;
  let runnerCalls = 0;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      abortSignal: controller.signal,
      cloudflareEnvironmentLoader: async (
        _environment,
        dependencies,
      ) => {
        assert.equal(
          dependencies.abortSignal,
          controller.signal,
        );
        controller.abort(interruption);
        return {
          CLOUDFLARE_API_TOKEN: "injected-token-after-interruption",
        };
      },
      contractLoader: async () => {
        configReads += 1;
      },
      keypairPreparer: async () => {
        keypairPreparations += 1;
      },
      productionSnapshotFactory: async () => {
        snapshotCreations += 1;
      },
      runner: async () => {
        runnerCalls += 1;
      },
    })),
    (error) => error === interruption,
  );

  assert.equal(configReads, 0);
  assert.equal(keypairPreparations, 0);
  assert.equal(snapshotCreations, 0);
  assert.equal(runnerCalls, 0);
});

test("proof credential interruption keeps signal identity and stops later work", async () => {
  const options = await uploadOptions();
  const controller = new AbortController();
  const interruption = new UploadInterruptedError("SIGTERM");
  let configReads = 0;
  let snapshotCreations = 0;
  let runnerCalls = 0;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      abortSignal: controller.signal,
      contractLoader: async (input) => {
        configReads += 1;
        return loadProductionCloudflareContract(input);
      },
      requestProofKeyReader: async (dependencies) => {
        assert.equal(
          dependencies.abortSignal,
          controller.signal,
        );
        controller.abort(interruption);
        throw new Error("injected proof credential failure");
      },
      productionSnapshotFactory: async () => {
        snapshotCreations += 1;
      },
      runner: async () => {
        runnerCalls += 1;
      },
    })),
    (error) => error === interruption,
  );

  assert.equal(configReads, 1);
  assert.equal(snapshotCreations, 0);
  assert.equal(runnerCalls, 0);
});

test("missing cf upload output fails closed and is cleaned", async () => {
  const options = await uploadOptions();
  let snapshotPath;
  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      runner: async (invocation) => {
        snapshotPath = invocation.snapshotPath;
      },
    })),
    /upload result could not be read safely/u,
  );
  await assert.rejects(access(snapshotPath));
});

test("detects snapshot mutation before invoking Cloudflare", async () => {
  const options = await uploadOptions();
  let runnerCalled = false;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      beforeSnapshotVerification: async (snapshotPath) => {
        await writeFile(
          snapshotPath,
          Buffer.alloc(options.secretsBytes.byteLength, 0x78),
        );
      },
      runner: async () => {
        runnerCalled = true;
      },
    })),
    /snapshot changed before upload/u,
  );
  assert.equal(runnerCalled, false);
});

test("concurrent Worker source changes block upload and clean snapshots", async () => {
  const mutations = {
    rewrite: async (options) => {
      await writeFile(options.sourcePath, "export default { changed: true };\n");
    },
    swap: async (options) => {
      const replacement = join(dirname(options.sourcePath), "replacement.ts");
      await writeFile(replacement, "export default { swapped: true };\n");
      await rename(replacement, options.sourcePath);
    },
    add: async (options) => {
      await writeFile(
        join(dirname(options.sourcePath), "added.ts"),
        "export const added = true;\n",
      );
    },
    remove: async (options) => {
      await unlink(options.sourcePath);
    },
    symlink: async (options) => {
      await unlink(options.sourcePath);
      await symlink(options.cloudflareConfigPath, options.sourcePath);
    },
  };

  for (const mutate of Object.values(mutations)) {
    const options = await uploadOptions();
    let runnerCalled = false;
    let removedTemporaryDirectory;
    await assert.rejects(
      safeUploadVersion(options, uploadDependencies(options, {
        productionSnapshotFactory: (contract, snapshotOptions) =>
          createProtectedProductionSnapshot(contract, {
            ...snapshotOptions,
            snapshotHooks: {
              beforeSourceTreeVerification: () => mutate(options),
            },
          }),
        removeTemporaryDirectory: async (path) => {
          removedTemporaryDirectory = path;
          await rm(path, { recursive: true, force: true });
        },
        runner: async () => {
          runnerCalled = true;
        },
      })),
      SafeUploadError,
    );
    assert.equal(runnerCalled, false);
    await assert.rejects(access(removedTemporaryDirectory));
  }
});

test("cleans the protected snapshot after runner failure", async () => {
  const options = await uploadOptions();
  let snapshotPath;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      runner: async (invocation) => {
        snapshotPath = invocation.snapshotPath;
        throw new Error("runner sentinel");
      },
    })),
    (error) =>
      error instanceof SafeUploadError &&
      error.message === "validated Worker version upload failed" &&
      !error.message.includes(options.secretsFile) &&
      !error.message.includes("runner sentinel"),
  );
  await assert.rejects(access(snapshotPath));
});

test("fails closed and redacts a protected snapshot cleanup failure", async () => {
  const options = await uploadOptions();

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      runner: recordUpload,
      removeTemporaryDirectory: async (path) => {
        temporaryDirectories.push(path);
        throw new Error(`cleanup sentinel: ${options.secretsFile}`);
      },
    })),
    (error) =>
      error instanceof SafeUploadError &&
      error.message === "protected upload snapshot cleanup failed" &&
      !error.message.includes(options.secretsFile) &&
      !error.message.includes("cleanup sentinel"),
  );
});

test("reports cleanup failure without hiding the primary upload failure", async () => {
  const options = await uploadOptions();

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      runner: async () => {
        throw new SafeUploadError("Cloudflare version upload failed");
      },
      removeTemporaryDirectory: async (path) => {
        temporaryDirectories.push(path);
        throw new Error("cleanup sentinel");
      },
    })),
    (error) =>
      error instanceof SafeUploadError &&
      error.message ===
        "Cloudflare version upload failed; protected upload snapshot cleanup also failed" &&
      !error.message.includes(options.secretsFile) &&
      !error.message.includes("cleanup sentinel"),
  );
});

test("rejects a mismatched configured kid before snapshot or upload", async () => {
  const configuredKid = "different-configured-kid";
  const options = await uploadOptions({ configuredKid });
  let snapshotCreated = false;
  let runnerCalled = false;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      beforeSnapshotVerification: async () => {
        snapshotCreated = true;
      },
      runner: async () => {
        runnerCalled = true;
      },
    })),
    (error) =>
      error instanceof SafeUploadError &&
      error.message ===
        "Cloudflare key ID configuration does not match expected metadata" &&
      !error.message.includes(configuredKid) &&
      !error.message.includes(EXPECTED_KID) &&
      !error.message.includes(options.cloudflareConfigPath),
  );
  assert.equal(snapshotCreated, false);
  assert.equal(runnerCalled, false);
});

test("rejects unsafe Cloudflare configuration before reading the bundle", async () => {
  for (const changeConfig of [
    (config) => config.replace("observability:", "unexpected:"),
    (config) => config.replace(
      /invocationLogs:\s*false/u,
      "invocationLogs: true",
    ),
    (config) => config.replace(
      "ALCHEMY_KEY_ID:",
      'ALCHEMY_KEY_ID: bindings.text("other"), ALCHEMY_KEY_ID:',
    ),
    (config) => config.replace(
      "bindings.text(",
      "process.env.ALCHEMY_KEY_ID ?? bindings.text(",
    ),
    (config) => config.slice(0, -10),
  ]) {
    const options = await uploadOptions({ changeConfig });
    let prepared = false;
    let runnerCalled = false;
    await assert.rejects(
      safeUploadVersion(options, uploadDependencies(options, {
        keypairPreparer: async () => {
          prepared = true;
        },
        runner: async () => {
          runnerCalled = true;
        },
      })),
      (error) =>
        error instanceof SafeUploadError &&
        error.message === "Cloudflare configuration could not be validated" &&
        !error.message.includes(EXPECTED_KID) &&
        !error.message.includes(options.cloudflareConfigPath),
    );
    assert.equal(prepared, false);
    assert.equal(runnerCalled, false);
  }
});

test("rejects source or staged config changes before starting cf", async () => {
  for (const staged of [false, true]) {
    const options = await uploadOptions();
    let stagedConfigPath;
    let runnerCalled = false;
    await assert.rejects(
      safeUploadVersion(options, uploadDependencies(options, {
        productionSnapshotFactory: async (...args) => {
          const snapshot = await createProtectedProductionSnapshot(...args);
          stagedConfigPath = snapshot.configPath;
          return snapshot;
        },
        beforeSnapshotVerification: async () => {
          await writeFile(
            staged ? stagedConfigPath : options.cloudflareConfigPath,
            Buffer.concat([options.configBytes, Buffer.from("\n")]),
          );
        },
        runner: async () => {
          runnerCalled = true;
        },
      })),
      SafeUploadError,
    );
    assert.equal(runnerCalled, false);
    await assert.rejects(access(stagedConfigPath));
  }
});

function fakeChild(onKill) {
  const child = new EventEmitter();
  child.stdout = new EventEmitter();
  child.stderr = new EventEmitter();
  child.kill = onKill;
  return child;
}

function pinnedRunnerOptions(overrides = {}) {
  return {
    snapshotPath: "/protected/cloudflare-secrets.json",
    outputFilePath: "/protected/cf-output.ndjson",
    cloudflareConfigPath: "/protected/worker/cloudflare.config.ts",
    workerName: EXPECTED_WORKER_NAME,
    accountId: EXPECTED_ACCOUNT_ID,
    tag: "test-tag",
    message: "Test upload",
    parentEnvironment: {
      CLOUDFLARE_API_TOKEN: "test-auth-token",
    },
    ...overrides,
  };
}

test("interrupting Cloudflare terminates and settles the child", async () => {
  const controller = new AbortController();
  const killSignals = [];
  let spawnArguments;
  let child;

  const run = runPinnedCloudflare(pinnedRunnerOptions({
    abortSignal: controller.signal,
    childTerminationGraceMilliseconds: 50,
    spawnProcess: (...arguments_) => {
      spawnArguments = arguments_;
      child = fakeChild((signal) => {
        killSignals.push(signal);
        queueMicrotask(() => child.emit("close", null, signal));
        return true;
      });
      return child;
    },
  }));
  controller.abort(new UploadInterruptedError("SIGTERM"));

  await assert.rejects(
    run,
    (error) =>
      error instanceof UploadInterruptedError &&
      error.signal === "SIGTERM",
  );
  assert.deepEqual(killSignals, ["SIGTERM"]);
  assert.equal(spawnArguments[0], process.execPath);
  assert.deepEqual(spawnArguments[1], [
    PINNED_CF_PATH,
    "workers",
    "versions",
    "create",
    "--worker",
    EXPECTED_WORKER_NAME,
    "--tag=test-tag",
    "--message=Test upload",
    "--secrets-file",
    "/protected/cloudflare-secrets.json",
  ]);
  assert.equal(spawnArguments[2].cwd, "/protected/worker");
  assert.equal(spawnArguments[2].shell, false);
});

test("a hostile non-Error upload abort reason normalizes before spawn", async () => {
  const controller = new AbortController();
  const revocable = Proxy.revocable({}, {});
  revocable.revoke();
  controller.abort(revocable.proxy);
  let spawnCalls = 0;

  await assert.rejects(
    runPinnedCloudflare(pinnedRunnerOptions({
      abortSignal: controller.signal,
      spawnProcess: () => {
        spawnCalls += 1;
        return fakeChild(() => true);
      },
    })),
    (error) =>
      error instanceof UploadInterruptedError &&
      error.signal === "SIGTERM",
  );
  assert.equal(spawnCalls, 0);
});

test("Cloudflare spawn cannot inherit a named Worker environment", async () => {
  const parentEnvironment = {
    CLOUDFLARE_API_TOKEN: "test-auth-token",
    CLOUDFLARE_API_BASE_URL: "https://attacker.invalid",
    CLOUDFLARE_ENV: "unvalidated-environment",
    CF_API_BASE_URL: "https://attacker.invalid",
    cloudflare_api_base_url: "https://lowercase-attacker.invalid",
    HOME: "/test/home",
    https_proxy: "http://attacker.invalid",
    NODE_OPTIONS: "--require=/tmp/attacker.cjs",
    PATH: "/test/bin",
    CLOUDFLARE_ACCOUNT_ID: "b".repeat(32),
    CLOUDFLARE_API_HEADERS: "{}",
    CLOUDFLARE_AUTH_PROFILE: "inherited",
    CF_DELEGATION: "0",
    DEBUG: "1",
    CLOUDFLARE_CI_OVERRIDE_WORKER_NAME: "wrong-worker",
    CLOUDFLARE_CI_MATCH_WORKER_TAG: "wrong-tag",
    WRANGLER_OUTPUT_FILE_PATH: "/tmp/alternate-result",
  };
  let spawnOptions;
  let spawnArguments;
  let child;

  await runPinnedCloudflare(pinnedRunnerOptions({
    parentEnvironment,
    spawnProcess: (...arguments_) => {
      spawnArguments = arguments_;
      spawnOptions = arguments_[2];
      child = fakeChild(() => true);
      queueMicrotask(() => child.emit("close", 0));
      return child;
    },
  }));

  assert.ok(spawnArguments[1].includes("--worker"));
  assert.equal(spawnArguments[1].includes("--mode"), false);
  assert.notEqual(spawnOptions.env, parentEnvironment);
  assert.deepEqual(spawnOptions.env, {
    CI: "1",
    CF_DELEGATION: "1",
    CF_SEND_TELEMETRY: "false",
    NO_COLOR: "1",
    CLOUDFLARE_COMPLIANCE_REGION: "public",
    CLOUDFLARE_ACCOUNT_ID: EXPECTED_ACCOUNT_ID,
    CLOUDFLARE_API_TOKEN: "test-auth-token",
    PATH: "/test/bin",
    WRANGLER_OUTPUT_FILE_PATH: "/protected/cf-output.ndjson",
  });
  assert.equal(
    parentEnvironment.CLOUDFLARE_ENV,
    "unvalidated-environment",
  );
});

test("Cloudflare upload requires one API token and rejects legacy auth", async () => {
  for (const parentEnvironment of [
    {},
    { CLOUDFLARE_API_TOKEN: "" },
    {
      CLOUDFLARE_API_TOKEN: "test-auth-token",
      CLOUDFLARE_API_KEY: "legacy-key",
      CLOUDFLARE_EMAIL: "legacy@example.com",
    },
    {
      CLOUDFLARE_API_TOKEN: "test-auth-token",
      cloudflare_api_token: "ambiguous-token",
    },
  ]) {
    let spawned = false;
    await assert.rejects(
      runPinnedCloudflare(pinnedRunnerOptions({
        parentEnvironment,
        spawnProcess: () => {
          spawned = true;
          throw new Error("must not spawn");
        },
      })),
      /required|not supported/u,
    );
    assert.equal(spawned, false);
  }
});

test("upload metadata cannot be reinterpreted as Cloudflare flags", async () => {
  let spawnArguments;
  let child;
  await runPinnedCloudflare(pinnedRunnerOptions({
    tag: "--worker=other-worker",
    message: "--profile",
    spawnProcess: (...arguments_) => {
      spawnArguments = arguments_[1];
      child = fakeChild(() => true);
      queueMicrotask(() => child.emit("close", 0));
      return child;
    },
  }));

  assert.ok(spawnArguments.includes("--tag=--worker=other-worker"));
  assert.ok(spawnArguments.includes("--message=--profile"));
  assert.equal(spawnArguments.includes("--worker=other-worker"), false);
  assert.equal(spawnArguments.includes("--profile"), false);
});

test("interruption lets cf reap its detached build before escalation", async () => {
  const controller = new AbortController();
  const scale = 0.2;
  const cli = `
    const { spawn } = require("node:child_process");
    const build = spawn(process.execPath, ["-e", "setTimeout(() => {}, 3000)"], {
      detached: true, stdio: ["ignore", "ignore", "inherit"],
    });
    process.on("SIGTERM", () => setTimeout(() => build.kill("SIGKILL"), ${5_000 * scale}));
    build.once("exit", (_, signal) => process.exit(signal === "SIGKILL" ? 0 : 1));
    process.stdout.write("ready");
  `;
  let child;
  const run = runPinnedCloudflare(pinnedRunnerOptions({
    abortSignal: controller.signal,
    setTimeoutFunction: (fn, ms) => setTimeout(fn, ms * scale),
    spawnProcess: () => {
      child = spawn(process.execPath, ["-e", cli], { env: {} });
      child.stdout.once("data", () => controller.abort());
      return child;
    },
  }));
  await assert.rejects(run, UploadInterruptedError);
  assert.equal(child.exitCode, 0);
});

test("an interrupted child that does not settle is escalated to SIGKILL", async () => {
  const controller = new AbortController();
  const killSignals = [];
  let child;

  const run = runPinnedCloudflare(pinnedRunnerOptions({
    abortSignal: controller.signal,
    childTerminationGraceMilliseconds: 0,
    spawnProcess: () => {
      child = fakeChild((signal) => {
        killSignals.push(signal);
        if (signal === "SIGKILL") {
          queueMicrotask(() =>
            child.emit("close", null, "SIGKILL"),
          );
        }
        return true;
      });
      return child;
    },
  }));
  controller.abort(new UploadInterruptedError("SIGINT"));

  await assert.rejects(run, UploadInterruptedError);
  assert.deepEqual(killSignals, ["SIGTERM", "SIGKILL"]);
});

test("cf never relays raw child output on failure", async () => {
  for (const [diagnostic, expected] of [
    ["private failure detail", "Cloudflare version upload failed"],
    [
      "Aborting the upload operation because of conflicts. private detail",
      "reconcile conflicting remote changes before uploading",
    ],
  ]) {
    await assert.rejects(
      runPinnedCloudflare(pinnedRunnerOptions({
        spawnProcess: () => {
          const child = fakeChild(() => true);
          queueMicrotask(() => {
            child.stdout.emit("data", uploadReceipt());
            child.stderr.emit("data", Buffer.from(diagnostic));
            child.emit("close", 1);
          });
          return child;
        },
      })),
      (error) =>
        error instanceof SafeUploadError &&
        error.message === expected,
    );
  }
});

test("excessive cf output terminates the child", async () => {
  const signals = [];
  await assert.rejects(
    runPinnedCloudflare(pinnedRunnerOptions({
      spawnProcess: () => {
        const child = fakeChild((signal) => {
          signals.push(signal);
          queueMicrotask(() => child.emit("close", 0));
        });
        queueMicrotask(() => {
          child.stderr.emit("data", uploadReceipt());
          child.stdout.emit("data", Buffer.alloc(2 * 1024 * 1024));
        });
        return child;
      },
    })),
    SafeUploadError,
  );
  assert.deepEqual(signals, ["SIGTERM"]);
});

test("interruption cleans the protected snapshot after runner settlement", async () => {
  const options = await uploadOptions();
  const controller = new AbortController();
  let snapshotPath;
  let runnerSettled = false;

  await assert.rejects(
    safeUploadVersion(options, uploadDependencies(options, {
      abortSignal: controller.signal,
      runner: async (invocation) => {
        snapshotPath = invocation.snapshotPath;
        controller.abort(new UploadInterruptedError("SIGHUP"));
        await Promise.resolve();
        runnerSettled = true;
        throw controller.signal.reason;
      },
      removeTemporaryDirectory: async (path) => {
        assert.equal(runnerSettled, true);
        await rm(path, { recursive: true, force: true });
      },
    })),
    (error) =>
      error instanceof UploadInterruptedError &&
      error.signal === "SIGHUP",
  );
  await assert.rejects(access(snapshotPath));
});

test("uploadMain re-signals only after interruption and removes listeners", async () => {
  const signalEmitter = new EventEmitter();
  const output = [];
  const errors = [];
  const resignals = [];

  const result = await uploadMain([
    "--secrets-file", "/protected/secrets.json",
    "--public-key-file", "/protected/public.pem",
    "--expected-kid", EXPECTED_KID,
    "--tag", "release-tag",
    "--message", "Release message",
  ], {
    stdout: (message) => output.push(message),
    stderr: (message) => errors.push(message),
    signalEmitter,
    resignal: (signal) => resignals.push(signal),
    uploader: async (_options, dependencies) => {
      dependencies.stdout("cf output\n");
      queueMicrotask(() => signalEmitter.emit("SIGINT"));
      await new Promise((resolve, reject) => {
        const onAbort = () => reject(
          dependencies.abortSignal.reason,
        );
        dependencies.abortSignal.addEventListener(
          "abort",
          onAbort,
          { once: true },
        );
      });
    },
  });

  assert.equal(result, 130);
  assert.deepEqual(output, ["cf output\n"]);
  assert.deepEqual(errors, []);
  assert.deepEqual(resignals, ["SIGINT"]);
  for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"]) {
    assert.equal(signalEmitter.listenerCount(signal), 0);
  }
});

test("uploadMain uses injected output for help and removes listeners", async () => {
  const signalEmitter = new EventEmitter();
  const output = [];
  const errors = [];

  const result = await uploadMain(["--help"], {
    stdout: (message) => output.push(message),
    stderr: (message) => errors.push(message),
    signalEmitter,
    resignal: () => assert.fail("help must not re-signal"),
  });

  assert.equal(result, 0);
  assert.equal(output.length, 1);
  assert.match(output[0], /^Usage:/u);
  assert.match(output[0], /\n$/u);
  assert.deepEqual(errors, []);
  for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"]) {
    assert.equal(signalEmitter.listenerCount(signal), 0);
  }
});

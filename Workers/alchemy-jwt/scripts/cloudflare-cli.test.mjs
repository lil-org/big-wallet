import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";

import {
  createProtectedProductionSnapshot,
  loadProductionCloudflareContract,
  PINNED_CF_PATH,
} from "./production-contract.mjs";
import { parseVersionUploadOutput } from "./upload-validated-version.mjs";

test("cf can build and validate a version in a protected snapshot", async (t) => {
  const contract = await loadProductionCloudflareContract();
  const snapshot = await createProtectedProductionSnapshot(contract);
  t.after(snapshot.cleanup);
  const directory = dirname(snapshot.workerDirectory);
  const output = join(directory, "cf-output.ndjson");
  const secrets = join(directory, "cloudflare-secrets.json");
  await writeFile(secrets, JSON.stringify({
    ALCHEMY_JWT_PRIVATE_KEY: "test-only-unused",
    ALCHEMY_JWT_REQUEST_PROOF_KEY: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  }), { mode: 0o600 });
  await snapshot.verify();
  await promisify(execFile)(process.execPath, [
    PINNED_CF_PATH,
    "workers", "versions", "create", "--dry-run",
    "--worker", contract.workerName,
    "--tag=validation", "--message=Validate the staged Worker",
    "--secrets-file", secrets,
  ], {
    cwd: snapshot.workerDirectory,
    env: {
      PATH: process.env.PATH,
      HOME: directory,
      CI: "1",
      CF_DELEGATION: "1",
      CF_SEND_TELEMETRY: "false",
      NO_COLOR: "1",
      CLOUDFLARE_ACCOUNT_ID: contract.accountId,
      WRANGLER_OUTPUT_FILE_PATH: output,
    },
    timeout: 60_000,
  });
  const build = join(snapshot.workerDirectory, ".cloudflare", "output", "v1");
  const root = JSON.parse(await readFile(join(build, "config.json"), "utf8"));
  assert.equal(root.settings.accountId, contract.accountId);
  assert.equal(root.buildContext.isPreview, false);
  const worker = JSON.parse(await readFile(
    join(build, "workers", "default", "worker.config.json"),
    "utf8",
  ));
  for (const [name, value] of Object.entries(contract.rawConfig.worker)) {
    if (name !== "entrypoint") assert.deepEqual(worker[name], value, name);
  }

  const raw = await readFile(output, "utf8");
  const receipt = JSON.parse(raw);
  assert.equal(receipt.type, "version-upload");
  assert.equal(receipt.version, 1);
  assert.equal(receipt.worker_name, contract.workerName);
  assert.equal(receipt.worker_name_overridden, false);
  assert.equal(receipt.version_id, null);
  assert.ok(receipt.bundle_size.raw_bytes > 0);
  const version = "f1bc23fe-48a6-487b-b42f-f5f0fef1a1c9";
  const uploaded = raw.replace('"version_id":null', `"version_id":"${version}"`);
  assert.equal(
    parseVersionUploadOutput(Buffer.from(uploaded), contract.workerName),
    version,
  );
});

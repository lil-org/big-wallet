# Alchemy JWT issuer

This Cloudflare Worker issues RS256 JWTs for direct Alchemy JSON-RPC requests.
It is not an RPC proxy: wallet clients contact the Worker only to acquire a
JWT, then call keyless `https://<network>.g.alchemy.com/v2` endpoints directly
with `Authorization: Bearer <JWT>`.

The production endpoint is exactly:

```text
https://api.lil.org/v1/alchemy/jwt
```

Requests for another host, port, path, query, or URL containing user
credentials are rejected. A direct cleartext request that reaches the Worker
is rejected before request parsing or authentication. The account-level HTTPS
redirect described below should normally handle cleartext traffic first.

## HTTP contract

The only accepted request is:

```http
POST /v1/alchemy/jwt
Content-Type: application/json
X-Lil-Alchemy-Proof: <unpadded-base64url HMAC-SHA256>

{"timestamp":1784558400,"nonce":"AAECAwQFBgcICQoLDA0ODw"}
```

The complete request body is capped at 1 KiB and must contain exactly the
`timestamp` and `nonce` properties; their JSON order is irrelevant. `timestamp`
is a nonnegative integer Unix second no more than 300 seconds behind or ahead
of the Worker clock. `nonce` is the canonical unpadded base64url encoding of
exactly 16 random bytes.

The proof is the canonical unpadded base64url encoding of the 32-byte
HMAC-SHA256 output over this exact byte sequence:

```text
LIL-ALCHEMY-JWT-PROOF-V1\nPOST\nhttps://api.lil.org/v1/alchemy/jwt\n<exact raw request body bytes>
```

The three displayed `\n` sequences represent single ASCII LF bytes. There is
no separator or trailing byte between the final prefix LF and the raw body.
Clients must sign the exact bytes they send, not a parsed or re-encoded JSON
object. Missing, malformed, stale, or incorrect request proofs receive the same
generic `401`.

This shared proof key is deliberately state-free and adds no network
dependency to issuance. Because the same key is shipped in supported apps, it
can eventually be extracted and must not be described as device, account, or
app attestation. The timestamp bounds replay of a captured request, but exact
replays inside the five-minute window remain valid because the Worker stores no
nonce state.

Successful responses retain the original contract:

```json
{
  "token": "<jwt>",
  "issuedAt": 1800000000,
  "expiresAt": 1800021600
}
```

Production uses a six-hour (`21600` second) lifetime. The Worker accepts only
canonical configured lifetimes from one hour (`3600`) through six hours
(`21600`), inclusive. The JWT header contains only `alg`, `typ`, and Alchemy's
`kid`; its payload contains only `iat` and `exp`. The live validator requires
the production six-hour lifetime.

Every JSON response uses:

- `Cache-Control: no-store`
- `Content-Type: application/json; charset=utf-8`
- `Strict-Transport-Security: max-age=31536000`
- `X-Content-Type-Options: nosniff`
- `X-Alchemy-JWT-Worker-Version: <Cloudflare version UUID>`

The Worker intentionally emits no CORS headers. Version metadata is validated
before issuance or authentication. Missing or malformed metadata fails closed
with a generic `500` and omits the untrustworthy version header.

The Worker has no per-client counter or durable identity state. The request
proof is an admission check, not an accounting or quota boundary.

## Availability and monitoring policy

The Alchemy app intentionally has no hard throughput limit, spend limit, or
automatic shutoff. Alchemy auto-scaling therefore has no configured ceiling.
This preserves wallet RPC availability during legitimate bursts, but it also
means the request proof is not a spend-control mechanism.

The Alchemy alert policy must send every alert to all active owners/admins and
include:

- an error-rate alert at `2%` over a `10m` window; and
- compute-unit usage alerts whose thresholds are the absolute CU values
  calculated from `50%`, `75%`, and `90%` of the current monthly paid-plan CU
  allocation. Enter those resulting absolute CU values, not percentages.

These alerts notify operators only. They must not automatically throttle
traffic, change keys, disable the Worker, or mutate deployment state. An
operator reviews the aggregate signal and makes any incident change explicitly.

Automatic tracing and Cloudflare invocation logs are explicitly disabled. The
Worker emits only its redacted internal-failure category; successful issuance
and expected client failures are not logged. Do not add request bodies, nonces,
proofs, JWTs, IP addresses, devices, or key identifiers. There is no documented
or enforced downstream Alchemy quota per device or per JWT; all issued JWTs
retain the configured Alchemy app's downstream access.

## Pinned local toolchain

The Worker uses Node `24.22.0`, npm `11.16.0`, and the project-local
Cloudflare CLI (`cf`) pinned in `package.json`. Release preflight checks
Node and npm. From this directory, install npm in the selected nvm environment.

```sh
nvm install
nvm use
npm install --global npm@11.16.0
node --version
npm --version
npm ci
```

Run the Worker suite from the repository root in the test VM.

```sh
Scripts/test_vm.sh run all --stage worker
```

The VM installs the locked dependencies and runs type checks, Worker and
tool tests, validator self-checks, a deployment dry run, and a startup
profile. Tests use ephemeral keys, test bindings, and local HTTP fixtures.
The suite needs no production credentials and changes no Cloudflare resources.

The Worker uses `cloudflare.config.ts` for its entrypoint, bindings, custom
domain, and observability settings. The Vite plugin handles bundling.
`npm run types` runs `cf workers types` to generate the editor declarations
in `.cloudflare/types/index.d.ts`. The VM's `npm run check` regenerates them
before checking the Worker, tests, and tooling.
`npm run deploy:dry-run` runs `cf build` and checks that same artifact with
`cf deploy --prebuilt --dry-run`. `npm run startup` runs `cf workers check`.
Keep generated types, local state, and Build Output under `.cloudflare/`
out of version control.

### Fee-market catalog probe

`npm run probe:fee-markets -- [options]` prints current fee-market observations
without editing `Shared/Ethereum/NetworkCatalog.json`. To materialize the
results, pass `--output PATH` after supplying any required Alchemy
authorization options. `--expected-kid` enables Alchemy authorization and the
proof key is loaded as described below. The output must not already exist and
must differ from the source catalog.

Candidates replace a network's `feeMarketHint` only when the endpoint returned
conclusive evidence. Authentication rejection, network or timeout failure,
non-success HTTP status, malformed JSON or JSON-RPC envelope, and JSON-RPC
errors other than `eth_feeHistory` method-not-found preserve the complete
previous hint, including its original timestamp. Successful RPC `result`
values that are malformed, refer to another chain, or contradict each other
are conclusive `unknown` observations and do replace the hint. A mixed run
writes a complete candidate containing updated conclusive records and
preserved inconclusive ones; a wholly inconclusive run creates no candidate.

Review and diff the candidate against `Shared/Ethereum/NetworkCatalog.json`.
Apply it explicitly only after verifying the complete change. The probe never
replaces the source catalog.

The JSON report always describes the current probe attempt. It intentionally
does not expose the internal persistence decision, so an inconclusive
`unknown` report can accompany a preserved catalog hint.

## Existing signing-key bundle and preflight

This remediation rollout does **not** rotate the Alchemy signing key. Reuse the
existing unencrypted RSA-2048 PKCS8 private key, its matching registered SPKI
public key, and the existing `ALCHEMY_KEY_ID` in `cloudflare.config.ts`. Do not
generate or register a replacement key for this deployment.

Create a temporary Cloudflare secrets bundle outside this repository with
the existing private key and the app request-proof key. The containing directory
must deny group and world access, and the JSON file mode must be exactly
`0600`; the JSON shape is exactly:

```json
{
  "ALCHEMY_JWT_PRIVATE_KEY": "<complete PKCS8 PEM, JSON-escaped>",
  "ALCHEMY_JWT_REQUEST_PROOF_KEY": "<canonical 32-byte unpadded base64url>"
}
```

Supply the same canonical proof key through
`ALCHEMY_JWT_REQUEST_PROOF_KEY`. Supply the scoped Cloudflare API token through
`CLOUDFLARE_API_TOKEN`. When either variable is absent or empty, local Xcode,
ASC, and Worker tooling read the generic-password item whose account is the
process's effective user and whose service is the variable name from that
account's login Keychain. Ambient `USER` and `HOME` values are not used to
select the account or Keychain. For an effective account named `ACCOUNT` whose
system account record has home directory `ACCOUNT_HOME`, the lookup is
equivalent to:

```sh
/usr/bin/security find-generic-password \
  -a ACCOUNT \
  -s VARIABLE_NAME \
  -w "ACCOUNT_HOME/Library/Keychains/login.keychain-db"
```

The proof-key value must be exactly the 43 canonical base64url characters.
The Cloudflare token must be one printable, whitespace-free value. Keychain
passwords must not contain a trailing newline; tooling removes exactly the
single presentation newline emitted by `security -w` and validates all
remaining bytes. The proof key is necessarily present in the shipped app, but
its environment/Keychain source, the Cloudflare token, and the secrets bundle
must remain out of version control and logs.

Node-based Worker tooling and the POSIX shell helper used by Xcode and ASC
apply a fixed 30-second deadline to the `security` process used for each
login-Keychain lookup. At the deadline they terminate and reap that child,
escalating from `SIGTERM` to `SIGKILL` after a 2-second grace period if
necessary. Validated upload also wires process-signal interruption into its
credential lookups, so an interrupted upload cancels and reaps an in-flight
`security` child with the same escalation. The shell helper separately applies
the same bound to each effective-account query before it starts `security`, so
a stalled system account lookup also fails closed.

The tracked
`Scripts/alchemy_jwt_request_proof_key.sha256` file contains the lowercase
SHA-256 digest of the canonical 43 ASCII key characters, excluding the
optional source LF. The digest is safe to commit because the key has 256 bits
of random entropy. Worker preflights, live validation, Xcode resource
bundling, and archive/export checks load this fixed fingerprint
automatically; there is no command-line or environment override. Do not edit
the fingerprint for an ordinary release. Changing it is an explicit emergency
proof-key replacement that intentionally invalidates every older app build.

Before any upload, prove that the protected private key matches the supplied
SPKI public key, and that the independently supplied app proof key exactly
matches the Worker secret:

```sh
npm run validate:keypair -- \
  --secrets-file /absolute/protected/path/alchemy-jwt-secrets.json \
  --public-key-file /absolute/protected/path/alchemy-jwt-public.pem \
  --expected-kid "$ALCHEMY_KEY_ID"
```

The preflight rejects final-component symlinks, non-regular inputs, unsafe
canonical ancestor chains, non-owner-only secret directories, unsafe
secrets-file permissions, inputs that change while being read, malformed
bundles, PKCS1 or encrypted private keys, non-SPKI public keys, concatenated
PEM envelopes, non-RSA-2048 keys, non-65537 exponents, mismatched keys, and a
failed in-memory sign/verify check. It also requires a canonical 32-byte proof
key and compares the decoded Worker/app key bytes in constant time. It never
prints a key, fingerprint, `kid`, JWT, proof, or signature. The app key
must also match the fixed tracked fingerprint before either input is accepted.

This local check cannot attest which public key is registered in the Alchemy
dashboard or prove that `ALCHEMY_KEY_ID` belongs to the supplied public key.
Confirm those values in the intended Alchemy app's Security settings. The
strict live validation below is the end-to-end proof that Alchemy accepts
the deployed private-key/`kid` combination.

Use `npm run upload:validated` for production. It runs the pinned
`cf workers versions create` command to upload an inactive version. Before
reading the signing bundle, the wrapper checks the static configuration in
`cloudflare.config.ts`. It rejects dynamic expressions, duplicate properties,
and unexpected imports and requires `worker.env.ALCHEMY_KEY_ID` to match
`--expected-kid`. Keep the production configuration declarative.

The wrapper validates the signing inputs once and retains their exact bytes
in an owner-only file. It snapshots the reviewed Worker project, checks the
source tree again, and revalidates the staged files before starting `cf`.
The build uses the staged source and Vite configuration with the project's
installed dependencies. Review these inputs and use `npm ci` before release.
The snapshot excludes local state, prior builds, dotenv files, and local keys.

The wrapper sets the Worker name and account ID from the validated configuration.
It resolves `CLOUDFLARE_API_TOKEN` from the environment or login Keychain,
rejects legacy and ambiguously cased credentials, and passes the scoped token
and a limited set of process variables to the CLI. It fixes the public API
region and disables CLI delegation and telemetry. It discards inherited
account overrides, profiles, proxies, alternate API targets, Node injection
options, and output paths. The wrapper suppresses raw child output and reads
the structured upload receipt from a private file.

The wrapper removes the signing bundle copy, receipt, and staged project
after the CLI has fully closed on success, failure, `SIGHUP`, `SIGINT`, or
`SIGTERM`. On interruption it asks the CLI to terminate with `SIGTERM`,
escalates to `SIGKILL` after a bounded grace period if necessary, waits for
child settlement, cleans up, and then re-raises the original signal for
conventional parent-process exit behavior. No process can clean up after it
receives `SIGKILL`, loses power, or is terminated by the host, so the source
bundle and temporary filesystem must retain their owner-only protections.

For a first deployment or a separately approved future signing-key rotation,
generate an RSA-2048 keypair with public exponent `65537`, keep the private key
as unencrypted PKCS8 PEM, register only the SPKI public key with Alchemy, and
record the assigned non-secret `kid`. That is not part of this rollout.

## Account-level HTTP to HTTPS redirect

The zone's Single Redirect ruleset is full. Do not add or replace a Single
Redirect. Configure a host-scoped **account-level Bulk Redirect** instead:

| Bulk Redirect field | Required value |
| --- | --- |
| Source URL | `http://api.lil.org/` |
| Target URL | `https://api.lil.org/` |
| Status | `308` |
| Subpath matching | enabled |
| Preserve path suffix | enabled |
| Preserve query string | enabled |
| Include subdomains | disabled |

Put this entry in an account-level Bulk Redirect List and enable that list with
an account-level Bulk Redirect Rule. Keeping the `http` scheme in the source
and subdomains disabled prevents the rule from affecting HTTPS traffic or
other `lil.org` hosts. The `308` preserves the HTTP method and request body.

The live validator requires this redirect to produce the exact HTTPS
`Location` and verifies that the redirect response did not reach the Worker.
Cloudflare configuration is an external rollout step; repository validation
does not create or modify the rule.

## First HMAC production rollout

Version 1 has not shipped, so the HMAC request-proof contract is the first
production client contract. There is no unsigned compatibility path for an
earlier request contract. Before the first HMAC client ships, the currently
active pre-HMAC version may be retained only as the temporary prelaunch
recovery anchor described below. After launch, do not preserve or restore it:
it is neither a valid client fallback nor an acceptable post-launch rollback
target.

Do not change the Alchemy signing private key, registered public key, or `kid`
during this rollout. The request-proof flow also has exactly one shared key:
there is no proof-key ID, previous-key slot, dual-key acceptance window, or
scheduled rotation. Changing that key would immediately break every shipped
build and is outside this procedure.

Do not bypass the validated uploader with a separate secret update or
`cf deploy`. Either can immediately activate a mismatched combination of
code, configuration, and secrets.

Run these commands from this directory after `npm ci`. Use `npm run rollout`
for every traffic change. The wrapper verifies a protected snapshot of
the Worker project before each CLI command, fixes the Worker name and
account, and accepts no arbitrary flags. Before shifting traffic, it reads
the active deployment with `cf workers deployments list --page=1 --per-page=1`
and requires an exact match for the UUIDs and percentages supplied with
`--require-current`.

1. Inspect the current deployment for audit context. Record the pre-HMAC
   version only as the temporary prelaunch recovery anchor; never treat it as a
   post-launch rollback baseline:

   ```sh
   npm run rollout -- deployments-list
   npm run rollout -- versions-list
   ```

2. Run the Worker suite in the VM and complete the keypair preflight.
   Upload the code, `kid`, TTL, and validated signing and proof secrets
   together as one inactive version.

   ```sh
   npm run upload:validated -- \
     --secrets-file /absolute/protected/path/alchemy-jwt-secrets.json \
     --public-key-file /absolute/protected/path/alchemy-jwt-public.pem \
     --expected-kid "$ALCHEMY_KEY_ID" \
     --tag "alchemy-jwt-hmac-v1-YYYYMMDD" \
     --message "Establish HMAC-gated Alchemy JWT issuance"
   ```

   The wrapper prints one non-secret success result with the uploaded UUID.
   Record it as `HMAC_INITIAL_VERSION_ID` and confirm it with
   `npm run rollout -- versions-list`. If the CLI reports remote changes,
   stop and reconcile them before uploading again.

3. Require the currently active prelaunch version to remain the sole version
   at 100% traffic and record its UUID as `PRELAUNCH_ANCHOR_VERSION_ID`. The
   currently observed anchor is
   `c5c74433-eb49-4998-979b-e78d17da74f8`; stop if the live deployment has
   drifted. Add the HMAC candidate at 0% while retaining that anchor at 100%:

   ```sh
   npm run rollout -- deploy \
     "$PRELAUNCH_ANCHOR_VERSION_ID@100" \
     "$HMAC_INITIAL_VERSION_ID@0" \
     --require-current "$PRELAUNCH_ANCHOR_VERSION_ID@100" \
     --message "Validate initial HMAC Alchemy JWT candidate"
   ```

   This deployment also applies the checked-in non-versioned Worker settings,
   including disabled automatic tracing. Do not use the prelaunch anchor as a
   post-launch compatibility or rollback version.

   After `cf workers deployments create`, the wrapper reads the active
   deployment again. It updates observability settings only if the Worker
   versions and percentages match the requested split. A failure can leave
   traffic changed. After every attempt, immediately inspect both remote states.

   ```sh
   npm run rollout -- deployments-list
   npm run rollout -- settings-check
   ```

   Require the exact anchor-at-100%/candidate-at-0% deployment and a passing
   `traces=disabled` settings result before override validation. Never retry,
   promote, or restore based only on the previous command's exit code.

4. Validate the 0%-traffic candidate through Cloudflare's supported version
   override:

   ```sh
   npm run validate:live -- \
     --expected-kid "$ALCHEMY_KEY_ID" \
     --expected-version "$HMAC_INITIAL_VERSION_ID" \
     --version-override
   ```

   The validator verifies the redirect, response policy, route and
   request-proof contract—including signed stale, future, and malformed-nonce
   rejection—exact JWT `kid`, six-hour TTL, Worker version, and the complete
   configured Alchemy endpoint matrix. It probes `eth-mainnet` before starting
   the catalog; a failed canary skips the matrix. RPC retries are bounded to
   three attempts by default (maximum five) and apply only to network failures,
   timeouts, HTTP `408`, `425`, `429`, and `5xx`.

5. Promote only the validated candidate, then repeat the complete live
   validation through the ordinary public route:

   ```sh
   npm run rollout -- deploy \
     "$HMAC_INITIAL_VERSION_ID@100" \
     --require-current "$PRELAUNCH_ANCHOR_VERSION_ID@100" \
     "$HMAC_INITIAL_VERSION_ID@0" \
     --message "Activate validated initial HMAC Alchemy JWT contract"

   npm run validate:live -- \
     --expected-kid "$ALCHEMY_KEY_ID" \
     --expected-version "$HMAC_INITIAL_VERSION_ID"

   npm run rollout -- deployments-list
   npm run rollout -- settings-check
   ```

   Require the candidate to be the sole 100% version and the settings check to
   pass before release verification.

6. Run the narrow release verifier with one API-token auth mode:

   ```sh
   npm run verify:release -- \
     --expected-kid "$ALCHEMY_KEY_ID" \
     --expected-version "$HMAC_INITIAL_VERSION_ID"
   ```

   The scoped token must be available through `CLOUDFLARE_API_TOKEN` or its
   login-Keychain item. Legacy API-key, account-email, and service-key auth
   variables are rejected. The verifier reads the active deployment using
   `cf workers deployments list --page=1 --per-page=1`, checks the Worker
   settings with a read-only API request, and validates the public issuer
   and `eth-mainnet` canary. It requires the expected UUID to be
   the only version at 100%, automatic traces to be disabled remotely, and the
   intended logs policy. It exposes no upload, deploy, secret, rollback,
   routing override, Worker-name, account, or catalog option.

7. Record `HMAC_INITIAL_VERSION_ID` as `HMAC_BASELINE_VERSION_ID`. Only after
   steps 1–6 pass, archive and export all production app products
   with the same environment/Keychain proof key. Run the
   archive/export artifact validation before publishing. Do not archive,
   publish, or submit any app if Worker validation or artifact validation
   fails.

If candidate validation fails before promotion, first inspect both deployment
status and script settings, then keep or restore the prelaunch anchor at 100%
from the observed state, correct the candidate, and retry. If promotion or
post-promotion validation fails while apps remain unreleased, inspect both
remote states before deciding whether restoration is needed; restore the
prelaunch anchor when necessary and keep release verification blocked. After
every restoration attempt, inspect both states again. Once any HMAC client
ships, the pre-HMAC anchor must never be restored; failures are then fix-forward
or roll back only to a previously validated HMAC-compatible baseline. Delete
the temporary Cloudflare secrets bundle only after Worker and artifact validation
complete; retain the separately protected source keys and the recorded HMAC
baseline.

## Future HMAC-compatible Worker updates

Future updates may use a 0%-traffic candidate only after the recorded baseline
is active. Upload the candidate with the same request-proof key bytes and
contract, then create a deployment containing the baseline at 100% and the
candidate at 0%:

```sh
npm run rollout -- deploy \
  "$HMAC_BASELINE_VERSION_ID@100" \
  "$HMAC_CANDIDATE_VERSION_ID@0" \
  --require-current "$HMAC_BASELINE_VERSION_ID@100" \
  --message "Smoke test HMAC-compatible Alchemy JWT candidate"
```

Validate the candidate with `--version-override`, its exact version UUID, and
the environment/Keychain proof key before promotion. Cloudflare applies an
override only when the requested version is in the current deployment; see
[Cloudflare's version override documentation](https://developers.cloudflare.com/workers/versions-and-deployments/version-overrides/).

```sh
npm run validate:live -- \
  --expected-kid "$ALCHEMY_KEY_ID" \
  --expected-version "$HMAC_CANDIDATE_VERSION_ID" \
  --version-override
```

If validation passes, promote the candidate and validate the exact public
version again without an override:

```sh
npm run rollout -- deploy \
  "$HMAC_CANDIDATE_VERSION_ID@100" \
  --require-current "$HMAC_BASELINE_VERSION_ID@100" \
  "$HMAC_CANDIDATE_VERSION_ID@0" \
  --message "Promote validated HMAC-compatible Alchemy JWT version"

npm run validate:live -- \
  --expected-kid "$ALCHEMY_KEY_ID" \
  --expected-version "$HMAC_CANDIDATE_VERSION_ID"
```

If pre-promotion validation fails, leave the baseline at 100% and fix the
candidate. If a post-promotion check fails, rollback is allowed only to a
previously live-validated HMAC-compatible version that uses the same proof-key
contract and key bytes:

```sh
npm run rollout -- deploy \
  "$HMAC_BASELINE_VERSION_ID@100" \
  --require-current "$HMAC_CANDIDATE_VERSION_ID@100" \
  --message "Restore validated HMAC-compatible Alchemy JWT baseline"
```

Re-run strict live validation against the restored version. Never waive the
version header, request-proof, TTL, or endpoint-matrix checks for a rollback.
After a future candidate has passed an observation period, it may become the
recorded baseline for the next update.

This rollout does not add or retire any Alchemy public signing key. For a
separately approved future RSA signing-key rotation, keep the previous public
key registered because existing JWTs remain valid for the full six-hour
lifetime. Wait at least `21600 + 300` seconds after the last possible issuance
from the previous signing version before removing that public key, and retain a
validated HMAC-compatible Worker version for rollback through that window and
the operational observation period.

Repository rollout commands do not revoke, delete, or replace external Alchemy
credentials or dashboard configuration. Any such action requires a separate,
explicitly approved manual procedure; do not automate it as part of Worker or
app publication.

## Logging and incident behavior

The Worker never logs request bodies, request-proof or authorization headers,
JWTs, signing material, or the Alchemy `kid`. Expected client errors are not
logged. Internal failures emit only a stable structured category and fail
closed with a generic response. Cloudflare invocation logs and automatic
traces are disabled; observability retains only the Worker's explicitly
emitted redacted logs.

# Headless VM testing

`Scripts/test_vm.sh run all` builds and tests in an isolated copy of the existing
VirtualBuddy macOS installation. Default runs never open a host VM viewer, wallet,
simulator, password prompt, or result viewer. The original VM is preserved.

The guest has a virtual audio output with a
[nil sink](https://developer.apple.com/documentation/virtualization/vzvirtiosounddeviceoutputstreamconfiguration/sink),
which discards sound on the host. This gives simulator spatial-audio services an output device without
host playback. There is no microphone or other audio input stream.

```sh
Scripts/test_vm.sh doctor
Scripts/test_vm.sh setup
Scripts/test_vm.sh setup --interactive --safari-activation
Scripts/test_vm.sh upgrade-xcode --check
Scripts/test_vm.sh upgrade-xcode
Scripts/test_vm.sh run all
Scripts/test_vm.sh run extended
Scripts/test_vm.sh run all --signing apple
Scripts/test_vm.sh run all --stage provider-bundle
Scripts/test_vm.sh run all --stage safari
Scripts/test_vm.sh run all --stage upgrade
Scripts/test_vm.sh run all --stage asan
Scripts/test_vm.sh run all --stage asan --only-testing WalletAuthorityTests/SecretBytesTests
Scripts/test_vm.sh run all --stage fuzz
Scripts/test_vm.sh run all --stage fuzz --wire-fuzz-replay /absolute/path/to/replay.json
Scripts/test_vm.sh run all --stage parser-fuzz
Scripts/test_vm.sh run extended --stage mutation
Scripts/test_vm.sh run all --stage fuzz --parser-fuzz-replay /absolute/path/to/reproducer.json
Scripts/test_vm.sh run all --stage safari --configuration Debug --interactive-safari \
  --only-testing 'Safari UI Tests macOS/SafariLifecycleTests/testInstallAndNativeRoundtrip'
Scripts/test_vm.sh run extended --stage safari --configuration Release
Scripts/test_vm.sh run all --stage safari --only-testing 'Safari UI Tests iOS'
Scripts/test_vm.sh run all --stage test --configuration Debug \
  --only-testing 'Tests macOS/WindowAuthenticationSessionTests'
Scripts/test_vm.sh run all --stage test --only-testing 'Tests visionOS'
Scripts/test_vm.sh run all --stage test --runtime-platform macos \
  --only-testing 'WalletNetworkingTests'
Scripts/test_vm.sh run all --stage runtime --configuration Debug \
  --only-testing WalletNetworkingTests
Scripts/test_vm.sh run all --stage runtime --configuration Debug \
  --only-testing ApprovalCrashWorker
Scripts/test_vm.sh status
Scripts/test_vm.sh stop
```

The default signing mode is `local`. All automated development suites run without
an Apple signing identity, provisioning profiles, or the production RPC proof key.
Runnable macOS and simulator test hosts use ad-hoc signatures. Generic iOS and
visionOS device builds compile without signing. The VM applies these settings
per build invocation; the project's normal Debug and Release settings stay intact.

The `test` stage includes the `WalletRuntime-Package` XCTest scheme in Debug and
Release on macOS, iOS Simulator, and visionOS Simulator. Package selectors use
`WalletDomainTests`, `WalletAuthorityTests`, `WalletFlowsTests`, or `WalletNetworkingTests`, optionally
followed by a class and method. `--runtime-platform` limits only this package
XCTest matrix and may be repeated; omitted platforms remain unverified in a
filtered report. App and Safari selectors keep their platform-specific targets.

An invocation selecting exactly `--stage test` with one or more `--only-testing`
filters runs the selected native tests and their build prerequisites. It omits
the unrelated JavaScript provider test suite and standalone production-module/API
compiler checks. Static runtime boundaries, test membership, and complete test-target
builds remain required. App builds retain their provider installation and protocol
checks. Unfiltered tests, full suites, and mixed stage selections keep their broader
verification work; request `--stage build` as well when API compiler fixtures are
needed. Filtering does not change the default platform or configuration matrix.

Package test builds explicitly enable testability. Each test target must compile
its unconditional `TestabilityContract.swift` import; production module builds
and ordinary-import API contracts remain separate. Evaluated SwiftPM source lists
must include every test source, and critical app suites must belong to their
required Xcode targets.

The host plans required build and discovery stages without parsing Swift test
declarations. Inside the VM, each variant builds its complete test targets, then
enumerates the exact `.xctestrun` with Xcode's JSON test-discovery output. The
runner resolves selectors against that inventory and executes the same bound
products before building another instrumentation variant. Every test variant is
cleaned before its test build under default DerivedData. App tests clean through
their containing app scheme to prevent inherited standalone modules from shadowing
current package frameworks. Discovery matches the successful build's exact project
or package directory to `WorkspacePath` in the DerivedData root's `info.plist`,
then requires exactly one matching `.xctestrun`. Executable paths come from that
plan and bundle metadata. It does not infer roots from directory names or parse
linker commands or build-description paths. The pinned Xcode's build-settings
query returns no Swift package targets, so it is not used for discovery. Each job
still starts in a disposable VM; filtered runs do not reuse a previous job's build cache.

Every selected method must appear exactly once in the result bundle. Empty,
omitted, duplicated, disabled, unexpected, or skipped tests fail; the existing
Debug performance skips still require passing Release gates. The raw discovery,
built test plan, build log, raw DerivedData root plists, bounded product metadata,
product hashes, and resolved stage plan are retained. The hashes cover test and
host executables, adjacent debug dylibs, and built and embedded frameworks.
The host independently checks the root's workspace identity and reconstructs the
complete product inventory from the archived metadata. macOS Debug package discovery also checks every runtime
mutation witness against its full target, class, and method identifier. The host
independently resolves the archived discovery, checks each recorded enumeration
and execution command, and audits the guest-exported XCTest summary and test
tree against the selected methods before accepting a passing report.
There is no checked-in method inventory to regenerate. Fine-grained selector
errors are detected in the VM and can be reported after earlier matching stages
have run. Every requested selector must match before the run can pass.

`--stage runtime --only-testing WalletNetworkingTests` compiles one package test
target without running it or requiring unrelated package targets to compile.
The four production module names are also accepted. `ApprovalCrashWorker`
validates the closed package dependency graph and builds the standalone harness.
These focused compilation runs do not establish runtime test coverage.
With `--stage runtime --stage test`, module and harness selectors request
compilation, while XCTest selectors choose which tests to run.
When combining a sanitizer with explicit `runtime` or `build` stages and no
`test` stage, a successful build can satisfy a whole-target selector. Each
requested sanitizer still requires matching tests.

The `provider-bundle` stage installs provider dependencies, checks the wire
protocol and rebuilds the Safari provider without running tests. If the
bundle changed, follow the [provider rebuild steps](../../Safari%20Shared/Protocol/README.md).

Use `--stage test` to select an individual native test class or method. An
unqualified selector runs wherever Xcode discovers a match among the selected
platforms and configurations. Use a test target prefix to limit its scope.
Build-only runs accept test target names and the existing Safari scenario
selectors. A performance-only run always executes the full set of Release
performance gates and rejects `--only-testing`.

### Address Sanitizer

Both `all` and `extended` include the same focused Address Sanitizer suite:
`asan.focused.runtime` runs the package tests and `asan.focused` runs the macOS
app tests. These stages build and test with Address Sanitizer enabled and Thread
Sanitizer disabled, using serial XCTest execution and the default DerivedData
location. They always use macOS Debug, independently of `--configuration` and
`--runtime-platform`, and use the run's existing signing mode.

The selection covers secret buffers, Scrypt, private keys, HD derivation, stored
keys, signing lifetime, private-key imports, and app secret presentation. The
functional Scrypt vector test is included; timed performance gates are excluded.
The static focus policy is checked against the instrumented products' own Xcode
discovery. Newly added methods in a selected class are included automatically.

Use `--stage asan` to run only these checks and their prerequisites.
`--only-testing` narrows the focused selection by target, class, or method.
The planner skips sanitizer builds whose focus cannot match any selector. Xcode
checks individual methods within a selected class during discovery. An explicit
ASan selection that matches no focused tests cannot pass. Mobile-only vault and UIKit paths are
outside this coverage. Sanitizer instrumentation adds build time, execution time,
and memory use to normal acceptance runs.

Each stage retains its full build/test log, XCTest bundle, summary, and test
inventory. Every expected test must run exactly once and pass without skipping.
The runner checks both XCTest runtime warnings and the complete bounded log for
Address Sanitizer diagnostics and initialization failures; a zero exit status
alone cannot establish a pass. Missing or unreadable audit evidence fails the
stage. Unrelated runtime warnings remain recorded without becoming ASan failures.

The [approval lifecycle guide](#approval-lifecycle-and-crash-tests) describes the
isolated crash worker and its fixture boundaries.

The `upgrade` stage verifies storage and backup compatibility with the confirmed
shipped release **1.0.98 (147)** at
`03b1eb841180081063c6a64e5afe58c76d7f3732`. It runs in both Debug and Release by
default. The self-contained archive in `Tests/Fixtures/ShippedMain/1.0.98-147`
contains 95 unmodified source/license files, including the historical crypto
implementation. Its verifier checks the pinned commit, Git tree/blob proofs,
per-file hashes, and a bounded regular-file inventory before extraction.

The guest compiles those historical sources with thin file-backed storage
adapters, then refuses execution if the binary has an unresolved `SecItem*`
storage call. The old writer produces real wallet JSON, Keychain attributes,
preference values, exported backup text, and signing identities. After that
process exits, the separate `WalletUpgradeHarness` package loads the original
bytes through current storage readers and performs password-authenticated exports
and native approval signing without networking. Subsequent processes reopen a
current mutation, restore the old backups under a different password, and reopen
that restoration. Wrong passwords, unavailable storage, failed writes, and invalid
imports must preserve the original storage bytes.

For the accountless mnemonic case, the producer removes the accounts directly
from a stored key and serializes it with the archived 1.0.98 writer. This
reconstructs the empty account list that the 1.0.87 editor could save. The
consumer verifies authenticated repair and backup after reopening.

Plaintext backups restore wallet identities and explicitly re-enabled HD paths;
they do not contain wallet names or custom network settings. Existing-state
upgrade checks cover those preferences separately. App Store entitlement
transitions and physical-device Keychain migration remain outside this harness.
Each stage retains `upgrade-report.json`, individual phase reports, the original
fixture files, the verified archive manifest, compiler command logs, and
`provenance.json` with historical and current source/binary hashes. Missing phases,
checks, fresh-process identities, or unchanged-storage evidence fail the stage.
`python3 Scripts/wallet_upgrade/archive.py --verify` checks the archived proof
without Git; `--check` additionally reproduces it from the pinned Git objects.

Submit stages through `Scripts/test_vm.sh`. The `check_approval_lifecycle.sh`
and `check_wallet_upgrade.sh` stage entry points also route host invocations here.
The guest executes the shared stage manifest and requires virtual hardware, a
root-owned provisioning identity, the selected console user's graphical session,
and a matching job identity. Missing prerequisites never trigger a host fallback.

The explicit `setup --interactive` option opens one owned window titled
`Big Wallet Test VM — Setup` for one-time guest consent. Default setup and default
`run` commands remain headless. Closing that setup window requests VM shutdown.
Interactive setup uses a small cached `.app` wrapper so macOS can identify its
window; it does not replace or modify the normal command-line launcher.

When automatic login is disabled and the selected guest account has no unlocked
session, interactive setup waits up to five minutes for you to sign in inside
that window before configuring automatic login with the existing password.
Setup still requests a restart when the session was initially unavailable.
This wait applies only to the current `--interactive` invocation; retained
provisioning inputs cannot enable it for a later headless run. A successful
interactive setup must still be followed by normal headless tests to verify
automatic login in a cold disposable clone.

`setup --interactive --safari-activation` prepares Safari consent in a candidate
cloned from a current verified baseline. It requires that baseline's pinned
environment, guest account, and bootstrap tools; finish ordinary setup first if
those prerequisites changed. This focused command accepts no provisioning inputs
and does not stage an installer or regenerate the Xcode archive. It runs the
selected macOS authentication and storage smoke tests, stops that test session,
then builds and installs the local Debug Safari fixture for genuine user activation
without XCTest running. Enable Wallet in Safari Settings > Extensions in the
owned Setup window when prompted.

Preparation records a fresh enabled-state observation from the containing app's
public Safari API, its nonce and process identity, verified product signatures,
and successful process cleanup. The guest and host audit the receipt, and the
host verifies its hashes before promoting the candidate. The previous baseline
remains unchanged if preparation fails. Retry with
`setup --interactive --safari-activation` to start again from the baseline.
The runner copies the VM in the private setup directory and records the clone's
identity before moving it to `candidate.vbvm`. Recovery removes unfinished
copies from the interrupted setup directory.

If setup stops before guest launch or the host cannot start the VMHost process,
the runner records the failure and allows a retry. If the guest may have
started, replacement requires a verified export. Recovery preserves accepted
reports and finishes any pending host review of the guest identity or Safari
receipt. Cancellation after export uses the same recovery mechanism to keep
the report digest consistent with the candidate and active operation records.
An interrupted validation alone never promotes a Safari candidate.

If the bootstrap inputs have changed, run ordinary `setup` first. Ordinary
setup and Xcode upgrades verify the failed candidate against its original
baseline, preserve the VM and its record as `retained-safari-<id>.vbvm` and
`retained-safari-<id>.json` in the state directory, then use the baseline for
setup. The Xcode upgrade preview only checks eligibility. Uncollected or
unverifiable diagnostics block replacement and leave the candidate in place.

After promotion, normal local macOS Safari runtime jobs automatically bind to
the baseline's preparation receipt and run headlessly using the stable prepared
installation. Every run still builds the current source and uses its own fixture
descriptor and data. Its evidence records `activationMode: prepared` and the
preparation receipt identity. The base VM must already have Wallet enabled.
A changed or disabled grant is a failed prerequisite; startup and restart checks
only observe the Wallet checkbox. The suite does not disable or re-enable the
extension and does not claim coverage of that transition. Preparation itself
establishes no lifecycle coverage, and persistence across a cold clone and
subsequent builds must still pass the selected browser tests. It cannot be
combined with `run --interactive-safari`.

The separate `run --interactive-safari` option opens an owned window titled
`Big Wallet Test VM — Safari Activation` for the same disposable clone running
the selected macOS Safari tests. It is accepted only when macOS Safari runtime
tests are selected. At an activation checkpoint, select the Wallet extension's
checkbox in Safari Settings > Extensions inside that window. XCTest observes
the checkbox for up to two minutes without synthesizing the activation click,
then continues the normal provider, native-message, and lifecycle assertions.
This separate assisted workflow can establish initial activation when preparing
an unprepared installation; normal prepared runs require the existing enabled
grant. Keep the window available for activation checkpoints, including browser
restart. Closing it requests normal run cancellation and artifact collection.
The host's Safari and wallet are not involved.

## First setup

The default source is `~/Library/Application Support/VirtualBuddy/tests machine.vbvm`.
Shut down that VM before cloning. `setup` clones it into
`~/Library/Application Support/Big Wallet Test VM/candidate.vbvm`, adds a managed
96 GiB sparse build disk, stages the installer, and attempts a headless boot.
It does not reinstall macOS or reset an existing account. Global `--vm`,
`--state-dir`, and `--xcode` options appear before the command; state location can
also be set with `BW_TEST_VM_STATE_DIR`.

A state directory inside the repository is excluded from source snapshots,
including its VM images and results. Source symlinks into that directory are
rejected. The state directory cannot be the repository itself or an ancestor
of it.

The host also needs Node.js 18 or newer, checked by `doctor`, solely to generate
the planned stage inventory from the source snapshot. Test commands execute in
the guest. The host plan remains separate from guest execution results and
identifies every requested stage if the guest cannot start.

`doctor` checks both VM bundles, including their CPU and memory settings.
The source VM can have just its boot disk. Prepared VMs require a registered
`BuildData.img` of the pinned size and one network device with a fixed
unicast MAC address. The same checks apply before setup reuses a baseline
and before a run clones a VM. `doctor` also checks the recorded console
user, guest access ID and verification metadata without reading credentials.

A candidate still awaiting verification leaves the existing verified
baseline available. If a swap was interrupted, `doctor` reports which
operation owns it. Rerun `setup` for an ordinary promotion.
For a macOS upgrade, use `upgrade-macos --resume <upgrade-id>` with the
original VM settings, even if the candidate record has already been removed.

An ordinary promotion stores `promotionPending` in `candidate.json`.
If that field appears in `baseline.json`, preserve the state directory.
Restore the verified bundle and its matching record together or run
`setup` with a fresh `--state-dir`.

Setup checks recorded VM IDs before creating or rebuilding a candidate.
After resuming any interrupted promotion, setup requires `baseline.vbvm`
and `baseline.json` together. A fresh setup clones the original source VM
when both are absent. Before recording the source in `candidate.json`,
setup checks the VM hardware, requires one network device, verifies the
registration and size of any existing build disk, and reads
`.vbdata/Metadata.plist` as a dictionary. If validation fails before the
first copy, you can restore a valid backup and retry.

Setup records the destination directory's file identity before copying any
VM data into it. After an interruption, setup repeats the source checks and
verifies both directory identities and, for a baseline, the hash of
`baseline.json` before removing the partial copy. Restore the recorded
source if it changed. If the partial copy has been replaced or its identity
cannot be verified, preserve it and use a fresh `--state-dir`.

Upgrade previews check the VM and guest account identities before proceeding.
Before changing repository pins, the Xcode upgrade validates the recorded
macOS version and build for each VM that setup will reuse. It also checks
the candidate's identity and hardware and reads the clone source metadata
when setup may need to copy a VM. Setup can create a missing
build disk and assign a MAC address to an existing network device. An
existing build disk must be registered and match the pinned size. Pending
provisioning may refresh access for the verified baseline's console user.
The preview rejects a different account before changing pins. If provisioning
names a password file, the preview checks that it is a regular file of 1 to
4096 bytes without reading its contents. During a pending promotion, the
build disk must match both the recorded candidate size and the target size,
even if the candidate has already replaced the baseline. If both bundles
are still in place, the upgrade also requires the previous baseline's metadata.
Once setup records a backup, the preview checks the previous bundle's file
identity and the digest of its metadata before changing any pins. The preview
leaves the backup and the promotion record unchanged.

If an existing record has a missing or invalid VM ID, preserve that state
directory and use a separate `--state-dir` for a fresh setup.

The host keeps a 10 GB (10,000,000,000 bytes; about 9.31 GiB) available-capacity
reserve, defined by `HOST_RESERVE_BYTES` in `host.py`. On macOS this includes
purgeable storage that the system can reclaim for user-requested work, matching
the available-space concept in Storage settings. `doctor` reports both that
estimate and currently free bytes. If the macOS estimate is unavailable, the
runner falls back to currently free bytes. Capacity is checked again during runs.
The `minimumHostFreeBytes` field in the pinned environment remains part of the
verified baseline identity but does not control host capacity; all host reserve
checks use the host policy.

The pinned environment is in `environment.json`, including exact Xcode, Node,
npm, jq, iOS Simulator, and visionOS Simulator versions and build identities.
Xcode is archived into the private host cache, keyed by its pinned version,
build and CodeResources seal. The runner stages an APFS clone of the tar and
its SHA-256; the guest verifies and extracts it, preserving framework symlinks.
Xcode initialization, simulator installation, signing, builds, and tests happen
inside the guest. Keep the default guest DerivedData location. The original 64 GiB disk has Recovery after
its root filesystem, so growing that filesystem would require moving Recovery.
The separate `BigWalletBuild` volume preserves that layout and holds Xcode,
per-user simulator data, runtime downloads, the guest checkout, and the default
DerivedData directory. Installed runtimes still use the system volume; setup
checks its available space before runtime downloads and imports. Existing guest
development directories are preserved when relocated.

Setup installs and updates the guest tools over SSH without opening a viewer.
For an existing account, supply its existing guest password once through
`autologin.passwordFile` in the private input file below. The runner retains a
private copy for later setup updates and test transfers. This is the guest
account password, not an Apple signing credential. SSH uses pinned guest host
keys and never reads the host SSH configuration, SSH agent, or Keychain.
New guest credentials are retained per provisioning request, so failed
candidate updates preserve access to the existing baseline.

Before connecting, setup enables Remote Login only in the idle, runner-owned
candidate and reads its public SSH host keys from that disk. Host SSH settings
and Keychains are unchanged. It also clears the selected automatic-login
account's remembered lock flag so a previous locked shutdown does not relock
the next boot; the account and password are preserved. If the guest has no host keys yet, setup performs
an extra headless boot to generate them, shuts it down, and reads the public
keys before sending any password. Provisioning inputs are transferred into local guest storage over SSH, so the
SSH session does not need access to network volumes. Matching Xcode and runtimes
are reused; large installers are transferred only when needed. Setup can restart
the guest once to apply automatic login. The installer must finish successfully
before readiness checks or tests can start.

For a guest still eligible for Apple's first-boot provisioning, use
`setup --provision-new-account` to create `wallet-test` with a private generated
password and automatic login. This never resets an existing account. An
already configured account needs its existing password. Do not combine new-account
provisioning with `autologin.passwordFile`; that input is for existing accounts.
Encrypted or unsupported guest disks fail with a prerequisite message. Before
attachment, setup reads
the raw image's GPT and APFS metadata and requires every volume to be
unencrypted; unknown or damaged layouts are rejected without exposing the disk
to host mount services. `setup --stage-only` prepares inputs without mounting or
booting the candidate.

Jobs and results live at `/Volumes/BigWalletBuild/Exchange` inside the guest.
Before uploading, the pinned SSH connection waits up to two minutes for the
existing local APFS build volume, matching protected VM identity, and private
Exchange directory. This check is read-only; invalid identities or permissions
fail immediately, and cancellation does not wait for storage to appear.
The host transfers the source snapshot over pinned SSH, publishes the job only
after the transfer completes, and retrieves progress and artifacts through the
same connection. No host directory is mounted in the guest, so rebuilding the
agent does not require renewed network-volume permission. After atomic upload, SSH explicitly starts the registered Aqua LaunchAgent
with `launchctl kickstart -p`, without restarting an existing process. The agent
runs one job and exits; booting the guest or installing the agent does not launch
a leftover job. Per-run claims survive uploads and prevent duplicate execution.
SSH polls atomic supervisor receipts and test results. An uncertain launch reply
is observed without repeating launch. The host accepts a completed result only
after its artifacts have been retrieved.
After a valid receipt or report establishes execution, a report connection that
returns only the known SSH banner-timeout diagnostic may be retried twice, after
5 and 10 seconds, within 60 seconds of the original attempt. Other failures remain
immediate, and retries do not extend run or cancellation deadlines. The host keeps
retry totals and the latest 16 outage records in `guest-transport.json`, including
recovered outages, separately from the guest's test results.

Setup verifies the guest tools and runs its native smoke tests in `local` mode,
then promotes the candidate to a baseline. Missing Apple signing credentials or
the production RPC proof key do not block this verification. An explicitly
requested credential import must still succeed before its provisioning request
is acknowledged.

Once setup records a pending promotion, cancelling setup or losing the host
process preserves its accepted validation report. Rerunning setup checks the run
ID, both reported VM IDs and the guest account before finishing promotion.
An interrupted upgrade records cancellation separately from the guest result.
If `stop` arrives during promotion, the runner keeps the verified baseline and
stops the upgrade before it launches the next VM.

If setup's native validation has not passed, a base-verified candidate can run
with `--candidate`. It never substitutes for the baseline automatically. Selected
or failed suites remain incomplete; the runner does not waive their checks.

Unattended runs require automatic login to the guest test account and an
unlocked graphical session. This is guest-only setup; no host login, screen
locking, permissions, or Keychain settings are changed.

## Upgrading macOS

Choose the exact release and build. Use the same global `--vm`, `--state-dir`, and
`--xcode` options before each command if you override the defaults.

```sh
Scripts/test_vm.sh upgrade-macos --version 27.2 --build 26B123 --check
Scripts/test_vm.sh upgrade-macos --version 27.2 --build 26B123
```

The read-only preview checks host prerequisites. The upgrade clones the verified
baseline, checks Apple's exact offer in the guest, and uses the guest volume-owner
account for installation. If the system volume needs room, add `--system-disk-gib 96`
to both commands for a new upgrade. The copy-on-write clone keeps the pinned toolchain.

Promotion requires the guest to attest the target OS, pass fresh setup, complete
macOS/iOS Safari roundtrips, and pass an unfiltered local `run all`. The default
runner then boots the promoted VM and verifies its OS. Find `result.json` and
`supervisor.log` under `<state-dir>/upgrades/<upgrade-id>/`.

The shared run verifier supplies the required artifact inventory when the upgrade
accepts its full-suite result. Promotion and resume reuse that inventory and check
the archive for missing, replaced, or modified files without rebuilding test policy.

If a stop arrives as staged setup or Safari preparation finishes promotion, the
runner verifies and records the new staged baseline. Once the VMs are idle,
ordinary runs can use the unchanged parent baseline without resuming the upgrade.
An incomplete swap still requires resume to finish recovery. Before moving
either VM, resume checks the staged baseline's file identity and the digest of
`baseline.json` against the upgrade record. If the backup identity was already
recorded, resume uses it to verify the original baseline even after it moved.

Ctrl-C detaches the client. Set `upgrade_id` to the printed ID to resume. Add
`--interactive` for guest login or consent. If setup already started headlessly,
stop that setup and resume with `--interactive`.

```sh
Scripts/test_vm.sh status
Scripts/test_vm.sh status --diagnose
Scripts/test_vm.sh stop
Scripts/test_vm.sh upgrade-macos --resume "$upgrade_id"
```

A committed installation can reboot before cancellation completes. If you
cancelled during an interactive resize or while awaiting manual authorization,
inspect the saved state first because resuming can continue the upgrade. A
failure before guest startup can also leave the runner busy. Preserve the state
and inspect the report before starting another operation. For a confirmed
installer storage rejection, `upgrade-macos --resume "$upgrade_id" --abandon`
can preserve and shut down the guest before a new upgrade with a larger disk.

**Rollback.** Stop all jobs and confirm the VMs are off. Under execution locks
for both state directories, verify the saved `previous-baseline-<id>.vbvm` and
matching `.json` against the promotion record. Clone the bundle as `baseline.vbvm`
in a separate private state directory. Copy the record's guest-access scope and
Safari preparation evidence using `copy_access` and `copy_safari_evidence` in
`macos_upgrade.py`, and save the returned record as `baseline.json`. Release the
locks, run fresh validation with the original source VM and Xcode, and switch
`BW_TEST_VM_STATE_DIR` to the recovered state only after both commands pass.

```sh
Scripts/test_vm.sh --state-dir "$recovered_state" setup --interactive
Scripts/test_vm.sh --state-dir "$recovered_state" run all
```

## Upgrading the pinned Xcode

After installing the intended Xcode on the host, use the upgrade command to
adopt it for VM testing:

```sh
Scripts/test_vm.sh upgrade-xcode --check
Scripts/test_vm.sh upgrade-xcode
```

The existing global `--xcode` option selects the installed bundle and defaults
to `/Applications/Xcode.app`. Put it before the command when using another
location:

```sh
Scripts/test_vm.sh --xcode /Applications/Next/Xcode.app upgrade-xcode --check
Scripts/test_vm.sh --xcode /Applications/Next/Xcode.app upgrade-xcode
```

`--check` inspects the selected Xcode and the proposed upgrade without changing
files, creating caches, or starting a VM. It reports the installed toolchain
identity and the XCUIAutomation image identity required by the iOS Safari
synchronization hook. Inspection alone does not establish that the new image
supports the hook or that the test suites pass.

An upgrade updates the checked-in Xcode version/build and the hook's matching
XCUIAutomation identity. It preserves the pinned simulator runtimes, Node,
npm, jq, and other environment settings. The old baseline VM and its matching
`baseline.json` record are retained together before replacing that baseline.
Keep this pair together when investigating a failure; a VM bundle without its
matching environment and verification record is not a usable verified baseline.
The original VirtualBuddy VM remains unchanged.

Verification runs through the normal VM runner in this order:

1. Setup provisions the selected Xcode and runs the native setup smoke tests.
2. The focused iOS Safari synchronization-hook tests verify the new framework
   identity and method behavior.
3. The macOS and iOS Safari installation/native-message roundtrips exercise the
   browser and extension with the new toolchain.
4. `run all` completes the full matrix with local signing.

A passing setup smoke test makes the new baseline available for further
verification. It does not make the complete Xcode upgrade verified. Changed
pins, a prepared candidate, or successful focused tests also leave the upgrade
incomplete until every required stage, including the full local matrix, passes.
Reports identify the source snapshots actually tested.

Repeating `upgrade-xcode` reuses safe setup progress and matching cached inputs,
then verifies the current source again. A previous passing report does not waive
verification of subsequent source changes. Failures preserve diagnostics and
the old baseline pair; the command does not roll back files or VMs automatically
and does not create a commit. Inspect the reported setup or test result and its
logs to distinguish provisioning, hook compatibility, browser prerequisites,
test failures, and incomplete artifact collection before retrying.

Safari activation is an independent prerequisite. If a live Wallet extension
grant is unavailable after the toolchain change, the upgrade stops with that
prerequisite. A baseline without Safari preparation can first complete the
native Xcode upgrade, then stops for activation before browser verification.
Complete the existing explicit guest interaction workflow, then
repeat the upgrade:

```sh
Scripts/test_vm.sh setup --interactive --safari-activation
Scripts/test_vm.sh upgrade-xcode
```

Use the same global `--vm`, `--state-dir`, and `--xcode` values for recovery as
for the upgrade. Enable Wallet in the owned guest Setup window when prompted;
the upgrade does not synthesize consent or turn an assisted run into a headless
verification result.

Allow space for the new uncompressed Xcode archive, its guest staging copy,
the extracted new Xcode, and the previous guest Xcode retained by provisioning.
The old baseline and diagnostic clones also retain disk blocks. APFS clones
share existing blocks initially, but installing Xcode and running the full
matrix allocate additional blocks; adding the sizes printed by `du` for cloned
VM bundles overstates their unique host usage. The host's 10 GB capacity reserve
still applies, and passing that check does not prove that the guest's 96 GiB
build volume has enough free space for extraction and builds. Capacity failures
require diagnosis before retrying; the upgrade does not discard baseline
backups or diagnostic clones to make room.

## Existing signing input

Apple signing is optional. `run all --signing apple` uses the project's normal
entitlements and signing settings and requires an existing Apple Development
identity, matching profiles, and the production RPC proof key in the guest.
Missing credentials block that mode; it never falls back to local signing.

Setup does not create signing keys, CSRs, or certificates and does not export
anything from the host Keychain. Supply only existing signing inputs when you
want this additional coverage. Normal release packaging and credential checks
remain intact.

Keep input outside the checkout. For example, a private `provision-input.json`:

```json
{
  "consoleUser": "wallet-test",
  "autologin": {"passwordFile": "guest-account-password.txt"},
  "signing": {
    "p12Path": "development.p12",
    "p12PasswordFile": "p12-password.txt",
    "keychainPasswordFile": "guest-signing-keychain-password.txt",
    "proofKeyFile": "AlchemyJWTRequestProofKey",
    "profiles": ["app.provisionprofile", "extension.provisionprofile", "helper.provisionprofile"]
  }
}
```

The `signing` section is optional. Paths are relative to the input directory or absolute. Setup copies
only the specified files into private provisioning staging. Values are never
printed. The guest creates a dedicated signing keychain; do not supply your
whole host Keychain or wallet containers. `autologin.passwordFile` enables login
using the existing guest password and never resets it.

Provisioning exchanges live under the private `setup` state directory, separate
from archived test `results`. Keep them private while bootstrap is incomplete.
Successful baseline promotion removes applied staging packages; original
credential input files remain where you supplied them.

Explicit provisioning inputs are staged as a pending package with an ID and
selected guest account. The guest installer records that ID only after the
requested inputs are applied. Setup checks the applied receipt and account
before verification or promotion; a healthy older installation cannot satisfy
a new request. Missing signing inputs remain an unavailable capability and do
not prevent an otherwise completed package from being acknowledged.

Running setup again without new inputs reuses the pending package, including
its staged input files and selected account. It does not replace the package
with defaults. Pending first-boot account creation also retains its intent and
existing private password; retries do not generate a replacement password or
reset an existing account. Resume an unfinished candidate with its recorded runtime pins.
Use a separate state directory to start with different runtime pins. When restaging
a pending package, setup keeps a runtime installer only if its platform, version
and build still match. Explicit new inputs supersede the pending
request; unapplied packages remain available. Promotion removes only packages
whose ID was confirmed as applied.

Without a pending request or new inputs, setup validates the current guest and
does not require another installation. The selected account defaults to the
recorded account, or `wallet-test` for a new candidate. `--guest-user` and an
explicit `consoleUser` in the input file must agree. Both setup validation and
baseline reuse require that account; setup never silently switches accounts.

```sh
Scripts/test_vm.sh setup --provision-config /private/path/provision-input.json
```

Alternatively, `--proof-key-bundle '/path/to/Big Wallet.app'` imports just the
already-bundled request-proof resource after validating its checked-in SHA-256.
It does not query the host Keychain. Exact simulator installer DMGs can be
supplied with `runtimes` entries containing `platform` and `dmgPath`; otherwise
the guest downloads the pinned versions from Apple and checks their build IDs.

To upgrade simulators, find the released arm64 runtime for each pinned Xcode SDK
in [Apple's simulator catalog](https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex).
Use the matching `simulatorBuildUpdate` (prefer the `preferred` entry when present)
for `buildVersion` in the two `runtimes` entries in `Scripts/vm/environment.json`,
and update their versions. Run `Scripts/test_vm.sh setup` to replace the old pins'
devices and runtimes in a candidate. Setup retains the previous baseline and its
metadata. Run `Scripts/test_vm.sh run all` and require `fullSuiteVerified: true`.

Setup imports Xcode's complete runtime export and runs `simctl runtime verify --strict`.
It accepts a verified signature or a personalized cryptex, checks the exact
mounted profile and sealed read-only filesystem, then prepares the shared cache.
Failed or inconclusive verification stops setup. The provisioning log records
the native result. See
[Apple's import guidance](https://developer.apple.com/documentation/Xcode-Release-Notes/xcode-26_4-release-notes)
and [cache guidance](https://developer.apple.com/documentation/xcode-release-notes/xcode-26_1-release-notes).

## Approval lifecycle and crash tests

Run from the repository root on the host:

```sh
Scripts/test_vm.sh run all --stage approval
Scripts/test_vm.sh run all --stage approval --configuration Release
Scripts/test_vm.sh run all --stage approval --configuration Debug --approval-arg=--soak --approval-arg=--seed --approval-arg=42
Scripts/test_vm.sh run all --stage approval --configuration Debug --approval-arg=--replay --approval-arg=/path/to/replay.json
```

The default run checks mandatory scenarios and process-crash boundaries, explores
bounded deterministic races, and runs 32 seeded sequences of 64 actions,
alternating native and popup approval. `--soak` defaults to 1,000 sequences of
200 actions; `--seed`, `--sequences`, and `--steps` select a bounded random run
through `--approval-arg`. If you select specific stages and supply approval
arguments, include `--stage approval`. The VM retains failure artifacts in the
printed results directory. When the host collects an approval failure, it prints
a replay command using the exported `replay.json` path and the failing stage's
Debug or Release configuration. The command preserves the last `--timeout-ms`
value and includes `--no-minimize` if specified. Run the printed command from
the repository root.

The host requires UTF-8 JSON without a byte order mark or nonstandard numeric
constants such as `NaN` and `Infinity`. Printing and staging use the same
16 MiB limit. The host warns about unreadable, malformed or oversized files
and continues printing commands for valid replays. Artifact recovery uses the
original host plan's source VM, Xcode path and candidate or baseline selection,
even if collection uses different settings.

When the staged macOS upgrade suite fails, the foreground `upgrade-macos`
command shows available approval replays for the current attempt. This also
works when attached with `--resume`. Replays use the staged VM and exclude
the entire outer VM state directory from the source snapshot when the staging
path matches the VM record's upgrade ID.

The mandatory corpus also runs twelve combined persistence-recovery cases across
native/popup approval and Ethereum/Solana: a 17-byte partial write followed by
`ENOSPC`, an `EIO` after broadcast-checkpoint rename, and an `EIO` before completion
publication after RPC acceptance. Each case proves the exact request, process,
operation, and injected errno before restarting or disconnecting. Recovery and
stale approval replay cannot sign or dispatch again. A pre-checkpoint popup retry
requires fresh consent within the original deadline; native interruption requires
a new browser request. At Ethereum signer entry, the harness verifies the
claim's nonce reservation. It checks an automatic nonce against the pending RPC
read for that approval and a manual nonce against an applied user edit. Popup
authorization must match the claim published for the exact approval click. A
rebuilt popup review must match the choice retained by that claim or cancellation.
The harness checks the signed nonce against the reservation and requires a verified checkpoint before
dispatch. A rollback scenario restores the pre-admission profile and verifies
that the original owner's release permits one fresh admission before broadcast.
Terminal replays of the older handle leave the replacement's RPC receipt attached
to the browser operation.
Ethereum recovery verifies the nonce checkpoint to distinguish
a send failure before dispatch, a saved RPC acceptance, and an uncertain submission.
Repeated delivery preserves the recovered outcome after permissions are revoked.
These errors are injected through the worker's file-operation hooks; the tests do
not fill the guest disk. Failed-result gates run after the store releases its lock.
Inspection retains the current wallet snapshot while a wallet mutation is active,
so diagnostic reloads cannot invalidate that mutation's readiness token.

Every default approval run includes bounded systematic exploration with at most
256 traces, one preemption, one fault, two overlapping requests, and 64 transitions. Extended
runs add a dedicated 4096-trace pass with two preemptions, two faults, three
overlapping requests, and 128 transitions. Each request is parked at an acknowledged
native task boundary before exploration starts. A second approved request runs
in another Safari profile; the extended pass also holds a third admission from
another origin. Recovery cannot grant fresh consent to that queued request.
The report records observed request overlap and applied faults for each scenario,
and the auditor rejects missing evidence. The existing random soak remains separate.
`--approval-arg=--systematic`, followed by `--approval-arg=all`, `extended`, or
`off`, selects a diagnostic profile; `--systematic-only` and `--trace-limit` are
also forwarded through `--approval-arg`. An unfinished frontier or missing
mode/provider/template evidence fails the run and retains
`systematic-coverage.json` beside its replay artifacts.

The crash worker lives in the separate `Packages/WalletRuntimeHarness` package
and runs without launching the wallet app or Safari extension.
Its guest build enables testability only for that invocation; app products never
depend on this package or its fixture code. The prebuild validator rejects app or
extension entry points, copied resources, plugins, production proof material,
entitlements, and production dependencies on test support. Fixtures use real
module authorization with fake credentials and protected-key storage in their
disposable directory.

The worker's two process roles share only a disposable test directory. Wallet
records, metadata, networks, authentication outcomes, and RPC responses are
explicit fixtures. Production routing, scoped authentication, approval, signing,
and durable persistence execute against those dependencies.

The Node parent runs the actual provider, content script, service worker, and popup scripts in separate VM contexts. It controls message delivery and test clocks, records signing and simulated RPC effects outside the native processes, and kills only its own children at acknowledged checkpoints. Restarts retain the same test files and receive new process identities. A failure retains its attempted action prefix, seed, event ledger, browser trace, and storage snapshot; reduction attempts preserve the failing invariant and are capped at 200. Replay executes the production scenario again. Systematic replay requires the exact enabled and selected actions, and a minimized witness must reproduce twice before it is marked stable. Random replay consumes exactly the recorded scheduling decisions and transport fault targets; a fresh seeded run explores subsequent actions after a fix.

Failure artifacts also record captured source snapshot and worker binary hashes,
the original witness, durable observations, and external effects. Replay against
newer source records that source separately without replacing the original identity.

Random permanent message drops apply to extension/native transport boundaries. Same-document DOM events can be delayed, duplicated, or reordered; document loss is modeled by navigation or replacement. Arbitrary permanent DOM-event loss is outside the progress guarantee and may leave a provider promise pending before the extension receives it. Replay retains explicit scheduling and fault choices; automatic polling can vary with process scheduling, so its full trace is diagnostic rather than a byte-for-byte replay requirement. A failure that does not reproduce is reported as such.

The harness checks the [runtime execution and recovery guarantees](../../Packages/WalletRuntime/README.md#execution-and-recovery).
Unexpected exits, missing checkpoints, malformed replies, and watchdog timeouts
fail the harness.

Process kills do not simulate power loss; the persistence disk-model tests cover synchronization ordering separately. Browser APIs and authentication are simulated here. Actual Safari suspension, sender metadata, rendering, biometrics, and protected vault keys still require device testing.

## Suites and reports

### Safari wire protocol fuzzing

The `fuzz` group compares the JavaScript and Swift wire codecs inside the VM.
For each mismatch, `failure.json` holds the full diagnostics and `replay.json`
holds just the failing case. The host prints a command using the exported
`replay.json` path and the original VM settings. Run it from the repository
root. The same command is available after artifact recovery.

Use `--wire-fuzz-replay` with only `--stage fuzz` for a saved failure or a
nonempty array of [wire cases](../../Safari%20Shared/Protocol/README.md#differential-fuzzing).
The host copies up to 16 MiB of UTF-8 JSON from a regular file into the guest.
This limit applies to the selected input file. A larger diagnostic report can
still be replayed using its companion `replay.json`. The guest checks the file
digest and runs just the protocol check and replay.

### Native parser fuzzing

The `fuzz` group retains the JavaScript/Swift wire-codec checks and adds an isolated
`WalletParserFuzzHarness` package. Its optimized macOS worker uses Address Sanitizer
and validation-only testability without changing the runtime's public products.
It calls native keystore, EIP-712, and Solana parser entry points without creating
wallet repositories, live Keychain access, network clients, or authentication UI.
This is deterministic, structure-aware input fuzzing, not coverage-guided fuzzing.
Use `--stage parser-fuzz` to select only the native build, canary, parser, and
decryption phases and their prerequisites; it retains the same profile workload.

`all` runs the mandatory corpus, 2,000 generated inputs per parser with seed
`0xc0ffee`, and 24 bounded fixture-decryption cases. `extended` runs 20,000 inputs
per parser for seeds `0xc0ffee`, `42`, `20261013`, and `3735928559`, plus 96 bounded
decryption cases. Ethereum checks use existing known-answer vectors and explicit
properties. Canonical valid Solana messages are compared with the existing pinned
SDK; its acceptance of malformed input is not a substitute for wallet policy.

Arbitrary KDF mutations are admission-tested without deriving keys. Decryption
uses synthetic fixtures with fixed, allowlisted computational parameters. Native
parser operations have a five-second watchdog; decryption has thirty seconds.
The supervisor monitors a 1 GiB resident-memory ceiling. This monitoring does not
establish OS process containment. Aggregate execution budgets exclude compilation
and are ten minutes for `all` and sixty minutes for `extended`.

The build, canary, parser, and decryption stages retain separate audited reports.
Missing cases, worker crashes, malformed replies, memory or time budget failures,
and sanitizer diagnostics fail the stage. Reports retain source and binary
identities, corpus hashes, seeds, case counts, oracle results, and resource data.
Failures preserve the original input and a bounded minimization attempt; only
reviewed synthetic regressions belong in the committed corpus.

Use `--parser-fuzz-replay` with only `--stage fuzz` or `--stage parser-fuzz` to stage one JSON reproducer
into the guest. A replay runs the native build and replay stages and establishes
only selected coverage. The runner rejects oversized, malformed, or symlinked
replay inputs before execution. It never interprets replay paths as shell code.
Saved failure artifacts include a host replay command pointing at their exported
run directory. That command uses the default VM state directory or
`BW_TEST_VM_STATE_DIR`; set the variable if the original run used `--state-dir`.

### Security mutation checks

The `mutation` group runs six declared security mutants in `all` and nineteen in
`extended`. It first runs an unmodified baseline, applies one source mutation at
a time to a dedicated guest working copy, rebuilds incrementally, and executes
the declared witness tests. It restores and verifies original source bytes after
every mutation and finishes with a restored baseline. Xcode uses its default
DerivedData location. No production bypass flags or weakened release settings
are introduced. An explicit `--stage mutation` does not accept `--only-testing`;
the mutation manifest owns its complete witness inventory.

A mutant is detected only when it builds successfully, the selected tests execute
exactly once, and a designated semantic assertion fails. Compilation failures,
crashes, timeouts, skipped or missing tests, unrelated assertion failures, and
missing audit evidence are inconclusive and cannot establish a passing stage.
Every selected mutant must be detected and both pristine baselines must pass.
Reports retain source/test/binary identities, exact patches, commands, logs,
result bundles, assertion evidence, and verified restoration.

Core mutation execution uses macOS Debug. The extended tier also tests one
retired-form mutation on iOS Simulator and browser sender-policy mutations in
Node. This evidence is separate from the normal cross-platform Debug/Release
matrix. Local and Apple signing modes retain the same mutation workload; Apple
app builds additionally require the provisioned signing and proof-resource inputs.

### Acceptance matrix

Native builds use Xcode's default DerivedData inside the guest and disable coverage
collection. Simulator destinations come from the pinned guest runtimes. Validating
the oldest supported OS versions requires those runtimes or devices separately.

`all` covers Debug/Release builds and full tests on all three platforms, Safari
JavaScript and real Safari UI lifecycle tests on macOS and iOS Simulator, generated protocol/bundle checks, all script regressions, the
runner's own tests, Worker tests/type checks/offline validation, Release crypto
performance gates, focused TSan and ASan, wire and native parser fuzzing, six
security mutation checks, and Debug/Release approval lifecycle runs. `extended`
adds broader TSan, the deeper native parser and nineteen-mutant tiers, three fixed 20,000-case wire fuzz seeds,
Debug/Release lifecycle soaks of 1,000 sequences × 200 actions, and ten iterations
of every selected Safari lifecycle scenario in Release on both browser platforms.

`--only-testing` narrows TSan to matching tests in the selected profile. The
planner skips disjoint tiers and test targets. An explicit `--stage tsan` selection
must match a focused test in the selected profile.
App methods must exist in the instrumented macOS Debug inventory, and every
selected test must run exactly once. The guest checks XCTest runtime warnings
and the complete stage log for ThreadSanitizer findings and initialization
failures. Missing or incomplete logs fail the stage. The host repeats these
checks against the archived evidence.

Ordinary app XCTest runs require the exact discovered method inventory, including
classes outside the critical-suite policy. Critical suites such as wallet access,
onboarding, mobile access, and window authentication must enumerate nonempty tests
on their promised platforms. Missing, duplicated, skipped, wrong-bundle, or
unexpected tests cannot establish a passing run. Mixed selections may include
unregistered classes; each requested selector must match and no test may execute
outside the resolved selection. Interrupted discovery remains incomplete coverage.

Both signing modes run the same selected tests, performance thresholds, crash
scenarios, and result audits. Local native unit-test verification removes production
entitlements, App Sandbox, and Hardened Runtime settings from its ad-hoc products.
Safari UI builds use their dedicated fixture settings for browser extension loading. The
native tests exercise injected storage, authentication, and RPC dependencies;
source and packaging contract tests continue checking the production entitlement
files. Actual OS authorization of shared Keychain or app-group access is outside
that fixture coverage.

Local builds remove any stale `AlchemyJWTRequestProofKey` resource and omit it.
They never read a production proof key or bundle a substitute. The omission is
allowed only for a verified VM build session with the local build settings;
archive and deployment actions are rejected. Production bundling still requires
the pinned key, and release artifact validation rejects these keyless products.

Reports record the signing mode and credential coverage separately from suite
results. A complete `local` run establishes the full automated development matrix;
it does not establish Apple signing, production proof-resource packaging, or
distribution readiness. `apple` mode adds builds using the provisioned credentials.
The Safari stages additionally require the real browser to load the extension,
complete provider and native-message handshakes, and pass every selected lifecycle
scenario. They use isolated test wallet, authentication, and RPC fixtures where
required for deterministic credential-free execution. Browser results are reported
separately from Apple signing and production entitlement coverage. Neither signing
mode establishes physical biometric, Secure Enclave, or release-distribution behavior.

macOS Safari builds use Xcode's default DerivedData location. Each browser stage
copies its complete signed app into the guest's private
`~/Applications/BigWalletSafariVM/<run-id>/<stage-id>/` directory, verifies the
copy, and launches the wallet and helper by their exact installed URLs. Cleanup
records removal of both the installed and build-product extension registrations.
After native cleanup succeeds, it removes the installation only while its ownership
marker still matches. Failed or unconfirmed cleanup retains the installation and
records its path and reason in the finalization report.
For [Apple's macOS 27 issue 183044008](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes), local tests keep Safari running after
enabling unsigned extensions, rebuild the containing app in default DerivedData,
then verify and replace the owned installation before enabling the extension.
Successful intermediate soak iterations reuse Safari after closing fixture pages
and approvals; wallet and helper authentication still starts fresh. Profile tests,
failed iterations, and each method's final iteration fully terminate the browser.
XCTest's default and maximum allowances are ten minutes per scenario iteration,
so a ten-iteration method has a 100-minute allowance. A normal browser run has
a two-hour limit. The ten-iteration soak has six hours on macOS and twelve on
the slower iOS simulator. The runner reserves another ten minutes for finalization.

On iOS 27.0 (24A434), XCTest could keep waiting for Safari's animation-idle
callback after the app's event loop became idle. The iOS Safari
UI-test target uses a private XCTest hook restricted to the pinned XCUIAutomation
image and method ABI. For `com.apple.mobilesafari` only, it calls the original
quiescence implementation with animation waiting disabled; the event-loop wait,
timeouts, and other applications' synchronization remain unchanged. An unsupported
framework or replaced hook fails setup instead of falling back.

Reports identify this as `safari-event-loop-only` synchronization, with per-scenario
before/after receipts proving Safari pre/post interception and unchanged forwarding
for other applications. macOS reports `xctest-default`. Safari controls must expose
stable geometry and the expected UI state before interaction. These results do not
establish that Safari's own animation-idle notification works. The hook is linked
only into iOS test bundles, never the wallet or extension. Normal runner audits
reject animation-idle log warnings, XCTest runtime warnings, missing hook proof,
or failed cleanup, including during the ten-iteration soak.

On macOS 27.0.1 (26A434), Safari rejected XCTest's extension-activation click with
its security alert about an app or service interfering with clicking. The test
retains the screenshot and accessibility evidence and fails with an explicit
interactive-guest prerequisite; it does not skip the case or bypass the control.
See [Apple's supported troubleshooting steps](https://support.apple.com/en-us/108379).
`run --interactive-safari` provides genuine user activation checkpoints in the
active test guest. Its evidence records `activationMode: interactive`, including
each checkpoint's scenario, iteration, requested state, and observed-state times.
The audit rejects missing or mismatched modes and incomplete checkpoints. A
passing assisted run does not establish unattended coverage, and activation
alone does not establish browser-restart coverage.

Plain `setup --interactive` does not prepare Safari activation; use the explicit
`--safari-activation` workflow above. Safari's unsigned-extension permission is
separate from the Wallet checkbox, and
[Apple resets unsigned-extension support when Safari quits](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension).
The assisted run keeps the same clone and product active while the user performs
each required click. If Safari rejects the genuine click while XCTest is
observing, that remains a failed prerequisite; no private preference or API
overrides Safari's control. Prepared clones have passed selected headless Debug
install/native-roundtrip and browser-restart checks. The base VM's enabled grant
is a test prerequisite. Extension disable/re-enable testing is outside the suite;
all remaining scenarios retain their normal provider, native-message, and
lifecycle assertions.

Apple-signed macOS Safari products preserve their original app-group and Keychain
entitlements and signing identities. The wrapper adds a temporary sandbox file
exception for the exact per-run test-control directory, then re-signs the embedded
helper, extension, and containing app using their existing identities. Reports
identify this additional test-only file access explicitly; these results establish
coverage of modified Apple-signed test products, with distribution validation kept separate.

The supported `--stage` selectors are `build`, `test`, `performance`, `tsan`, `asan`,
`fuzz`, `parser-fuzz`, `mutation`, `approval`, `upgrade`, `safari`, `repository`,
`provider-bundle`, `worker`, and `runtime`. Repeat `--stage` to select multiple
stages. The runner includes dependencies automatically.

Repeat `--only-testing` to select XCTest classes, methods, or entire test targets.
App and Safari targets are platform-specific. In the `test` stage, package
targets run on all supported platforms by default. Use `--runtime-platform`
to limit package tests to one platform, or repeat it to select several.

Provider test files and native suites run serially to bound guest
resource usage. Before each native suite, the runner
shuts down the other selected simulator and waits for the requested simulator
to finish booting. A filtered run is reported as filtered coverage.

Safari tests use the `Safari UI Tests macOS` and `Safari UI Tests iOS` targets.
Target, class, and method selectors work with `--only-testing`; the runner derives
the required browser scenario inventory from that selection. Safari builds use
`build-safari.<platform>.<configuration>` stages, followed by
`safari.<platform>.<configuration>`. The extended Release stages are
`safari.soak-macos.release` and `safari.soak-ios.release`. A repeated scenario must
pass every iteration; repetitions do not retry or conceal failures.

iOS Safari scenarios enable Reduce Motion and Prefer Cross-Fade Transitions and
select the Top tab layout through Settings. They verify both motion preferences
through public UIAccessibility APIs and the upper address bar before exercising
the fixture. These runs cover the expanded Top layout; Compact layout is outside
this test configuration.

Website origin reservations are stored privately per run and platform.
Apple-signed builds share reservations across configurations because they share
permission storage; local builds keep reservations per configuration. Later stages
reject previously used origins, keeping the normal Release run and soak isolated
while preserving wallet and grant storage for restart scenarios. Control and RPC
endpoints use a separate transport.
If XCTest aborts before a scenario can finish, the controller preserves that
scenario as failed and requires cleanup of its verified native processes before
admitting the next scenario. Later successes cannot erase the aborted case.

The native handshake requires Safari website ingress for the exact scenario origin,
including tab, frame, document, privacy, and profile metadata. Installation and
Ethereum-message scenarios also prove shared-path lock exclusion: the extension
holds a dedicated probe lock using the production `CrossProcessFileLock`, the
foreground app observes contention, and the app acquires it after the extension
releases it. The controller requires ordered acknowledgments from distinct native
processes. This probe does not hold the wallet's request-store or vault locks.

UI automation runs in the guest's unlocked graphical session. The verified guest
installer uses Apple's `automationmodetool enable-automationmode-without-authentication`
to configure the dedicated VM for unattended UI testing. It then runs the tool
without arguments as the selected console user and requires the status to say
authentication is not required. Automation Mode itself may be disabled until
XCTest starts; that is distinct from requiring an administrator password. This
does not change TCC databases, Accessibility grants, or host security settings.
Any remaining one-time guest consent must be completed through `setup --interactive`;
a headless run cannot substitute for missing consent. Browser setup, extension activation,
and missing UI elements fail the stage instead of skipping coverage. Whole-guest
macOS screen lock/unlock is not covered because the unattended runner cannot
unlock the guest. Simulator results do not establish physical iPhone lock behavior.

Wallet access expires after 15 minutes without interaction. Automated access tests
use a monotonic test clock and injected lifecycle notifications; the iOS Safari
background/foreground scenario also verifies that the containing app stays locked
while the extension completes its independently authenticated request.

Before accepting a release with access-lifecycle changes, manually check screen
lock/unlock inside a disposable interactive VM: unlock the wallet, leave an
unapproved request open, lock the guest, and unlock the guest. The wallet must
show its Unlock screen, the unapproved request must be rejected, and no old
password, import draft, or secret presentation may return. Repeat with an already
accepted transaction and verify that recovery settles it without another send.
Ordinary macOS application switching must preserve access until its idle deadline.
Record the tested macOS version and result separately from automated evidence;
supported protected-data, sleep, and session-switch notifications do not establish
coverage of every graphical screen-lock configuration.

Secret-lifetime regressions exercise real AppKit field editors and UIKit text
input, including retained undo managers, prompt confirmation/cancellation, normal
navigation, and lock teardown. Import undo/redo must still work before teardown;
unrelated controls must retain their history afterward. Preview tests cover
explicit invalidation, cancellation during derivation, and late session creation.
Invalidation drops the session's retained HD wallet and rejects late results;
an in-progress derivation may finish using its local reference. These checks
establish reference lifetime and UI cleanup, not guaranteed erasure of every
temporary Swift or framework memory copy.

Local macOS Safari can require the dedicated guest account password when enabling
unsigned extensions. For runs whose captured plan includes that browser suite, the
existing pinned SSH transport stages the already-retained guest password in a
run-specific private file after verifying the guest session. The Safari test
runner accepts up to 4096 UTF-8 bytes of password data. The private JSON file
has a separate limit of 24,832 bytes for the escaped password and the run and
account identifiers. The authenticated test controller uses it only for Safari's
guest authentication sheet and scoped guest clipboard input. The runner excludes
it from source snapshots, job JSON, command arguments, logs, and exported
artifacts and removes it on cancellation or final artifact collection.
Apple-signed runs and iOS-only selections do not receive this
UI credential. This uses the VM account password already required for SSH setup;
it does not require Apple signing credentials or change host authentication.

Approval `--replay` files are copied into the guest exchange automatically.
Worker executables, failure directories, and scratch directories are owned by
the guest runner; host overrides for those paths are rejected.

Each run snapshots tracked changes and nonignored source, excluding credentials,
dependencies, and build outputs. Its manifest hash identifies the bytes tested.
Guest checkout changes cannot write back to your repository. Each job uses a
disposable VM clone; Xcode and installed runtimes come from the verified baseline,
or from the base-verified candidate when explicitly selected with `--candidate`.

The printed results directory retains `artifacts/result.json`, individual logs,
`.xcresult` bundles, test and skip counts, resource measurements, protocol seeds,
and lifecycle replay files. Safari stages also retain a `<stage>.safari.json`
browser evidence ledger bound to the run, stage, platform, configuration, and
signing mode. Each expected XCTest case and each scenario iteration must be present
exactly once and pass, and the ledger must record successful final cleanup. Partial
ledgers written before cleanup, missing ledgers, failed handshakes, duplicate entries,
and unexpected tests cannot pass. Unrelated stages continue after failure; dependent
stages become blocked. Timeouts, missing results, unexpected skips, and empty
native suites cannot pass. Debug crypto skips require corresponding successful
Release gates. Thresholds are not relaxed for virtualization.

Native test commands disable Xcode's verbose system diagnostics with
`-collect-test-diagnostics never`. Xcode's failure-time simulator diagnostic
collector can remain blocked after XCTest has finished inside the headless VM.
Test logs and `.xcresult` bundles are still retained and audited; failures,
unexpected skips, missing results, and performance requirements remain enforced.

Stale generated bundles remain failed checks, with their rebuilt files exported
under `artifacts/generated/<stage-id>/` and their paths and SHA-256 recorded in the stage's `generatedArtifacts` result.

The guest inventories the required files of every stage that passed, even when
another stage failed, was blocked or was cancelled. The host checks these files
against the resolved plan before releasing the clone. It compares each file's
size with the byte count recorded in the guest. An empty log is valid only if it
was empty in the guest. A failure opening, writing or closing a stage log
triggers retention even if a partial file remains. This includes simulator
preparation, test discovery, mutation commands and parser workers. The
parser runner also records logging errors during builds, canaries and
failure reproduction. Checking completed stages cannot turn a failed or
cancelled run into a pass.

For a failed or cancelled run, the guest also records a digest of the relative
paths and byte counts of the remaining files in the artifacts directory. This
includes logs, replay files and partial result bundles even if no stage passed.
The host compares that digest after export. Failed stages need only the files
they produced. If XCTest exited successfully, the guest requires both
`.summary.json` and `.tests.json` even when the result bundle is intact.

Safari test and preparation stages require the scenario evidence, native events,
finalization report, product metadata and run descriptor alongside the browser
ledger. The fixture server records byte counts and SHA-256 hashes for the
two serialized JSON arrays in the ledger. The guest and host stream both files
to verify them, including during large soak runs.
On macOS the host also checks the initial registration log and the
code-signing report. Preparation requires the refreshed registration log and
progress report. During Safari tests, the host checks the refreshed registration
log and interactive activation report whenever the guest produced them.
The guest and host check the filenames and byte counts of diagnostics listed
in Safari product and finalization reports, including those from failed or
cancelled stages. Safari records failed diagnostic writes, including product
metadata, activation and preparation progress, in its finalization report.
If the finalization report or preparation receipt cannot be saved, the Safari
runner exits with code 74 so the guest retains the clone without relying on
the missing file.
A failed diagnostic command can still produce a valid partial log. A stage
that stops early can omit reports it never wrote.
Successful approval replays require `failures/<stage>/reproduction.json`.
If an unsuccessful replay wrote that file, the guest still checks that it
contains valid JSON.
The host also compares every file name and size in each `.xcresult` bundle and
each evidence directory with the inventory recorded in the guest.

After cancellation or timeout, the guest checks files referenced by any
parser, mutation or upgrade reports written during shutdown. These checks
preserve the original stage outcome. After a normal exit, an unfinished
parser or mutation report triggers retention. The mutation runner publishes
a passing result only after source restoration and the evidence audit finish.
If the mutation watchdog expires, the guest still checks the files declared
by the campaign, including source restoration records.
For each completed native mutation test, the runner collects the XCTest
summary, test tree and bundle inventory even if a post-test product check
fails. The execution record preserves the verification error. The auditor
checks the core bundle files and compares the file names and byte counts
with that inventory.
Parser failure replays must pass the same version and case validation as
replay inputs.

If the guest cannot inventory required files, discovery evidence, result bundles
or evidence directories, it sets `incompleteArtifacts` in the run report.
This includes a missing report after a successful command or a report that
cannot be parsed as JSON. The guest checks command logs listed in upgrade
and mutation reports against their recorded byte counts. The upgrade runner
records the expected log size before writing and marks the write complete
only after it succeeds. Pending or failed writes trigger retention even
when the file size matches. The upgrade report also stays marked incomplete
while the runner saves the archive manifest or provenance. The guest verifies
the SHA-256 of both files before accepting a pass. For a partial run, it
checks each published file with a recorded digest. If publication fails,
the stage fails and test counts still describe the checks that ran.
The full mutation audit also checks log hashes.
If a report names evidence that is missing or shorter
than declared, the guest flags it even when the command exited with an error.
A failed assertion with complete evidence does not trigger retention.
An otherwise passing run with incomplete evidence fails with
`guest_artifacts_incomplete`. A discovery mismatch detected by the host blocks
the run with `guest_discovery_does_not_match_test_plan`. For runs that already
failed, the host records archive errors alongside the original failure.
In each case the runner keeps the stopped VM clone and records its path in
`retained-vm.json` in the results directory. This includes guest inventory
failures even when the transfer succeeds. If a passing guest report arrives
during cancellation or timeout, the host verifies its archive before releasing
the clone. The original cancellation or timeout outcome stays in effect even
if verification fails. Later runs preserve the clone for diagnostic recovery.
Clones with fully collected artifacts are removed even when their tests fail.

For test jobs, `stop` sends a cancellation request over the pinned connection,
permits diagnostic collection, and stops only the runner-owned VM process.
Collection waits are bounded by phase: 20 seconds before a guest job is observed,
10 minutes for a running job to finalize, 30 minutes for export, and 15 minutes
for extraction, with a 55-minute overall collection limit. Failed transports and
disk-capacity failures stop collection immediately. A second `stop` or interrupt
requests prompt shutdown instead of waiting for collection. Cancelled or timed-out
runs retain that outcome even when their artifacts finish exporting.
Safari runtime wrappers have up to five minutes after a termination signal to
finish cleanup and diagnostics; exiting sooner cancels that allowance. Other
stages retain their five-second termination grace.
The baseline and original VM remain intact.
Preparing runs are visible to `status` and accept `stop`; source snapshot and
plan creation finish for reporting, and cancellation is checked before cloning
and VM launch. A clone already being copied finishes before safe cleanup.
Do not open a runner-owned VM in VirtualBuddy while a headless run owns it.
The next setup attempt rebuilds an interrupted copy only from its recorded
source. Prepared candidates and interrupted test logs are retained.
An older baseline remains available after successful replacement.

The installed bootstrap consists of `VMGuestAgent`, `guest_runner`, and
`guest_bootstrap.mjs`. It verifies the guest session, storage, and complete source
snapshot before importing `guest.mjs` from the materialized checkout. The test
manifest, stage execution, and result auditor run from that same captured source.
Job identity, source and bootstrap hashes, execution kind, and the profile label
remain in the outer job envelope. Stage selectors, XCTest filters, configuration,
and approval arguments live in `payload`. The bootstrap checks only that the
profile is a nonempty bounded label and the payload is an object; the captured
harness validates supported profiles and payload options. Adding a harness option
or profile therefore does not change the installed bootstrap or report format.
Editing those harness files or their tests does not require baseline provisioning;
the reported source hash identifies their tested bytes. Direct `guest.mjs`
invocations are rejected; submit jobs through `Scripts/test_vm.sh`.

Changes to the installed bootstrap, its installer, or environment pins require
setup again. Setup applies the update headlessly using the retained guest account
access, then checks installed bootstrap hashes before tests and baseline promotion.
The installer includes `provision_guest.sh`, `provision_guest.mjs`, and
`runtime_verification.mjs`. All three travel in each provisioning upload and
participate in setup source identity. The guest agent runs independently of them.
The shell checks the VM and installs the tools. The JavaScript modules perform
no I/O on import, so orchestration tests can supply a fixture filesystem and
process runner.
Producers and consumers use the current job format together without accepting
earlier development formats. Interrupted promotion resumes from its recorded
state on the next setup attempt.

Production publishing/deployment and live paid RPC probes are outside this
runner's suite. Simulator and fixture results do not
establish physical Touch ID/Face ID, Secure Enclave, or real-device behavior.

## Recovering retained diagnostics

After freeing enough host space, collect artifacts from a stopped run that has a
`retained-vm.json` receipt:

```sh
Scripts/test_vm.sh recover-artifacts RUN_ID
```

Recovery starts only that retained VM, using the credential scope and exact SSH
pin file recorded before the original launch in `guest-access.json`.
Later baseline or candidate setup does not change this binding.
It checks the original job and source identity,
rejects any still-live recorded runner, and reads the existing artifact directory.
It does not mount the guest disk on the host, provision the VM, upload source,
launch a test job, or change the original job's stop records. Missing credentials
or a missing access receipt or pin file block recovery instead of guessing an
account or establishing new trust.

The command prints a separate `recovery-*` results directory. Its
`recovered/artifacts/` directory contains the collected logs, `.xcresult` bundles,
and raw guest `result.json`; `artifacts/result.json` reports collection status.
The original run's result, source manifest, job, and retention receipt stay
unchanged. An unfinished guest report is retained as partial diagnostic evidence.
Successful collection never changes the original test outcome or establishes
passing suite coverage. The stopped VM remains retained after collection.

Admission requires actual free space for both the downloaded archive and extracted
files, in addition to the configured host reserve. `collection-capacity.json`
records the host available-capacity API's estimate and actual free bytes; purgeable
space alone does not admit an artifact transfer. Recovery validates bounded
archive contents before publishing them. The default total timeout is one hour;
`--timeout SECONDS` selects another bound. `status` shows recovery progress, and
`stop` cancels the collector and shuts down only its owned VM process. These
operations use the recovery attempt's own stop and status files.
A retry reconciles a stopped, interrupted recovery attempt before collecting;
it reclaims abandoned scratch archives and partial extractions before checking
capacity. Workers retain a scratch lock through stderr, so live writers block
cleanup. Reports, published `recovered/` output, and the retained VM stay intact.

## Testing the runner itself

These checks are safe on the host: they exercise fixtures and subprocess
plumbing without launching wallet apps, simulators, or Keychain operations.

```sh
python3 -m unittest discover -s Scripts/vm/tests -p 'test_*.py'
node --test Scripts/vm/tests/*.test.mjs
```

The headless launcher and guest agent are compiled separately with `swiftc`
and ad-hoc signed. No wallet Xcode target or host signing identity is used for
that bootstrap. They use public Virtualization APIs, not VirtualBuddy's viewer
automation. Pinned SSH carries job control and results; the guest LaunchAgent
preserves the graphical session required for native tests. There is no separate
socket control channel. Missing launch receipts and supervisor exits without
results have a 30-second observation grace; receipts alone cannot establish success.

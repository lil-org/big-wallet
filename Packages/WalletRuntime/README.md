# Wallet runtime

The application, native approval helper, and Safari extensions compose four
libraries. This is an API boundary enforced by Swift modules; all code still runs
inside the existing processes and uses the existing entitlements.

| Module | Source ownership | Dependencies |
| --- | --- | --- |
| `WalletDomain` | Immutable wallet/account values, requests, wire codec, transaction and fee values, endpoint identities, nonsecret encoders, service contracts | Foundation and pure system utilities |
| `WalletAuthority` | Wallet storage and credentials, vault, request storage and revocation, bound reviews, authentication/consent, signing and durable execution | Domain, private storage support, private C crypto |
| `WalletFlows` | Browser/native dispatch, popup presentation, native observation/retry, helper launch orchestration and application composition | Domain and Authority |
| `WalletNetworking` | Ethereum and Solana RPC, request admission and streaming, preparation, fees, broadcast and confirmation, Alchemy credentials | Domain, private storage support |

`WalletStorageSupport` owns cross-process file locks, anchored directory access
and bounded file reads. It has no library product. Only Authority can reach
`CWalletCrypto`. Authority and Networking cannot import one another. Flows
cannot import Networking, private storage support, Security, LocalAuthentication
or private crypto.
`ApplicationServices` privately owns `AuthorityRuntime` and constructs native
approval coordinators from its authority services. `SafariExtensionServices` constructs
the extension's narrower runtime directly. App-owned extensions format values for UI.

| Composition | Consumers | Constructed authority services |
| --- | --- | --- |
| `AuthorityRuntime` | Containing apps and the existing macOS helper | Wallet management, credentials, metadata and revocation; macOS native approval/signing or mobile vault publication/reconciliation |
| `NativeTransportRuntime` | macOS Safari extension | Request storage, network resolution, request processing and admission without wallet catalog access |
| `PopupAuthorityRuntime` | iOS and visionOS Safari extensions | Request transport, shared vault reader/unlocker, read-only metadata, popup preparation and execution |

Extension compositions never construct the application runtime. The macOS
extension also omits transaction preparation, broadcasting, inspection and price
services. The existing helper retains wallet management because it presents the
wallet and onboarding UI. These construction and API boundaries do not introduce
additional OS process isolation. Ordinary-import fixtures and Xcode membership
checks prevent extension composition from reaching the application facade.
Native approval construction requires its preparation, catalog, and finalization
operations explicitly. Inert defaults belong to test fixtures, not production
authority construction.

Wallet-owned errors and popup feedback carry message keys until response encoding
or presentation supplies a catalog. Upstream error text remains literal. Persisted
responses retain the writer's concrete text when another runtime replays them;
storage locks and detached execution do not carry localization context.

## Concurrency

Default actor isolation is `nonisolated`, with `NonisolatedNonsendingByDefault` and `InferIsolatedConformances` enabled. UI and wallet presentation state belong to `MainActor`; shared storage and service state use actors or `Synchronization.Mutex`. Unannotated async functions stay on their caller's actor, and CPU-intensive work uses `@concurrent`. Values crossing actors must be `Sendable`. Synchronous cancellation, secret invalidation, and lease release use synchronized ownership. File locks continue to coordinate the app, Safari extensions, and approval helper across processes. Never suspend while holding an in-process mutex.

## Approval and secret access

`NativeIngressGate` validates the caller and request limits before dispatch.
For `personal_ecRecover`, `EthereumAddressRecovery` checks the document, privacy
mode, deadlines and current profile context. It returns a direct reply without
storing the message, signature or result. Reading the profile can still
initialize or repair its permissions.

Authority owns approvals from admission through durable completion. UI adapters
receive review values and opaque reference handles. Authentication challenges are
bound to the authority instance and a specific purpose. Only credential
verification can issue a grant. Copies share consumption and invalidation state;
review changes, cancellation, expiry, and credential changes invalidate the
corresponding authority. Access/export challenges and initial-backup authorization
expire after 150 continuous-clock seconds, including device sleep. Backup grant
issuance preserves its original deadline. Native authentication starts with
the time remaining when the app first observes the pending request. Later
observations, retries and replacement challenges can shorten that deadline
but cannot extend it. Site requests carry their remaining approval time
from the document. At admission the store records the cutoff and the time
since boot, including sleep. A shorter retry window survives reopening and
returning a claim to review. The original deadline still identifies the
request for recovery. Approvals and uncommitted claims expire at the earlier of
the wall-clock deadline and the remaining elapsed lifetime. A backward clock
correction can adjust the displayed creation time without restarting that
lifetime. A lower reading of time since boot expires pending work. Each native or popup claim
also has a continuous-clock deadline set before publication. The entire
execution, including retries, shares the shorter of the remaining request
lifetime and 150 seconds. Deduplication and recovery of committed broadcasts
retain their original timestamps.

A wallet access session permits loading and reviewing wallet metadata. Signing
requires a grant bound to the current message or transaction review. Secret
export requires its own source-bound challenge and grant. Initial backup uses a
short-lived, one-use authorization issued when a wallet is created. Ordinary
review, preparation, and signing results contain no mnemonic or private key.

[`ApprovalReviewPreparation`](Sources/WalletAuthority/ApprovalReviewPreparation.swift)
prepares both native and popup reviews. It resolves a requested catalog once
and rechecks the request binding and delivery ownership before returning.
The native helper rechecks ownership after reloading wallets and reads the
published catalog synchronously after each ownership check. The popup finishes
its asynchronous vault reads before the final request check. Cached popup
reviews require the same catalog identity and ordered available accounts.
Full catalog comparisons also include known accounts that are unavailable.

Ethereum typed data is validated off the main actor before signing authentication.
Catalog resolution reuses the prepared content. A prepared value
retains the original JSON and its digest through review, consent, and execution;
signing does not parse or hash typed data while holding the authority store lock.
Construction accepts only validated JSON, never a caller-supplied digest.

Typed-data preparation permits at most 256 KiB of UTF-8 input, 64 JSON nesting
levels, 65,536 JSON tokens, 256 types, 128 fields per type, and 4,096 declared
fields. Dependency, value, and array-type nesting is limited to 32, with 4,096
elements per array. Repeated traversal and encoding share budgets of 65,536 work
steps and 8 MiB of processed bytes. Invalid or over-budget data follows the normal
request failure path without opening a signing prompt. Existing supported values
within the limits retain their signing semantics.

Ethereum admission keeps the fields defined for each method in the shared wire
contract. It checks nested access lists, rejects unsupported instructions such
as blob and authorization fields, and stores equivalent `input` and `data` as
one normalized `data` value. Conflicting values fail validation. The wallet
selects the initial nonce and ignores the site's suggested nonce.

`EthereumFeePolicy` evaluates one network estimate without making RPC calls.
Preparation follows the requested fee model and refreshes wallet-managed
values. Preflight keeps a safe reviewed fee even if the recommendation
changed. When repricing is necessary, it keeps the reviewed fee model.
Both paths preserve manual and dapp values per field. A slider keeps its
chosen priority when the base fee changes. For a legacy slider, the policy
recovers that priority from the previous gas price and base fee when possible.

Ethereum preparation and edits operate on a `TransactionDraft`. Preparation
updates the nonce, gas, fees, estimate and interpretation. Once the draft is
ready, only late interpretation updates are accepted. Reserving approval
captures a `ReviewedTransaction` with the account, network, payload, nonce,
gas limit and fees. The reservation belongs to that coordinator and attempt.

Preflight rechecks fees and any wallet-selected nonce. A safe result produces
a `PreflightedTransaction` with the frozen review, refreshed base fee context
and a monotonic deadline. Both native and popup approvals require this value
for execution. Authority checks freshness when reserving the nonce and again
at signing. Observations must be less than 30 seconds old.

Preparation and preflight cancel outstanding fee and nonce lookups
when their 30-second budgets expire. Both passes of a gas estimate and their
sender nonce checks share one 30-second budget. The review offers Retry without waiting
for further RPC attempts. A safe preflight must supply an observed gas price
or base fee for the reviewed fee type and network. The check is bound to the signing fields and
RPC network. A changed nonce and any updated wallet-managed fees appear together
for fresh approval.
Wallet-estimated gas is recalculated with those values and the original gas cap.
Preparation adapters must preserve an explicit nonce and stay within that cap.
Ethereum transaction nonces must be below `2^64 − 1` (EIP-2681).
Retry after a failed gas estimate fetches a fresh automatic nonce. Both approval
summaries show the current manual nonce. Reset nonce fetches the pending nonce
and returns to automatic selection. Reset fees preserves the selected nonce.
In the popup, a typed nonce stays in the editor until Apply. Releasing the fee
slider at its starting position preserves the reviewed fees and their sources,
including a manual or dapp-supplied cap.
Gas estimation includes the reviewed nonce. For deployments and manual replacements
with pending successors, the wallet verifies the sender nonce at the selected
confirmed height before and after estimation. An unconfirmed predecessor prevents
that estimate. If an endpoint requires latest state, the wallet checks the latest
sender nonce before and after estimation.

### Ethereum nonce journal

[`EthereumNonceJournal`](Sources/WalletAuthority/EthereumNonceJournal.swift)
owns reservations, broadcast checkpoints, settlement and retention across
Safari profiles. Its [evidence types](Sources/WalletAuthority/EthereumNonceJournal+Evidence.swift)
define conflict and settlement rules. [Storage](Sources/WalletAuthority/EthereumNonceJournal+Storage.swift)
publishes the index, checksum and witness. [Recovery](Sources/WalletAuthority/EthereumNonceJournal+Recovery.swift)
reconciles them with profile records. The request store holds the shared
lock across journal and profile operations and publishes the resulting profile.
The crash harness observes the journal without completing interrupted writes.

Before signing, Authority reserves the sender, chain ID, and nonce under the
shared request-store lock. Before a broadcast checkpoint, the reservation
requires the original claim ID and its live operation lock, including across
Safari profiles. The journal records the lock's file identity and keeps a
second link to it so losing the primary lock path preserves owner checks.
If both paths disappear, recovery waits for evidence that the owner process exited.
A fresh claim clears its predecessor’s pre-broadcast
reservation after acquiring that handle’s lock. A pre-broadcast retry can choose
another nonce. The journal binds each Ethereum transfer attempt in a profile to
its request fingerprint and a single reservation owner. If rollback creates two handles, a
checkpoint under either one closes the attempt. Only the originating handle
can deliver its RPC result. If the profile loses the admission record, the
original document can poll its acknowledged handle for the journal outcome.
The original document receives its verified broadcast receipt immediately. Safari
marks the completed request as seen in the background and retries a failed write
once. Until cleanup or expiry, recovery can notify the document again. A journal
receipt can also be delivered without a configuration snapshot when the profile
rolls back to an earlier stage. If the owner exits between writing
the profile checkpoint and marking the journal for dispatch, polling records a
send failure and releases the nonce. A completed profile
supplies its original unknown-submission response when its bytes match the
journal digest, including after late settlement. If the diagnostics cannot be
verified, a retained journal checkpoint can supply a hash-only unknown status.
When recovery creates a new authority context, or a fresh configuration read
confirms conflicting values for the same revision, Safari clears the previous
accounts and gives acknowledged Ethereum and Solana broadcasts up to one poll
timeout to settle before replacing the page provider. A transfer still unresolved at
that point reports unknown submission status.
If an acknowledgement was lost, replaying the same request can return a hashless
submission status. A context change during retry backoff reports that uncertainty
immediately. Native admission identifies retries refused for expiry, authorization,
or a stale Ethereum nonce epoch. Safari reports unknown submission status for
those retries and delivers verified transaction results directly. Local
timeouts report the same uncertainty once Safari has sent the broadcast request.
If provider installation fails, Safari keeps old requests blocked and retries twice.
Refocusing the page can retry installation.
Polling and maintenance use the same journal evidence to decide whether a
broadcast is still running, has a receipt, or has expired. A settled receipt
expires after both the wall-clock deadline and minimum uptime have elapsed.
A restored pruned receipt keeps its
original recovery deadline. If the clock returns to a pruned
response window, new admissions require a fresh issuance stamp.
A restored request from the affected generation gets an unknown submission status
inside that window. After a journal rebuild, the original document can also recover
an unknown status for an older request once its owner exits. A saved broadcast
checkpoint supplies the transaction hash in both cases.
The store verifies broadcast evidence before review, rejection, or expiry.
A live owner can publish its RPC result to a verified journal checkpoint while
the profile directory is inaccessible. If the index is quarantined, a matching
profile can retain the settlement until the journal recovers.
The popup keeps applied edits for a deferred request while other approvals continue.
After owner exit, a verified pre-dispatch reservation yields a send failure,
recorded acceptance yields the transaction hash, and a possible submission yields
an unknown outcome with that hash. If recording the owner's exit fails, the
original document can still receive the verified hash while the nonce stays reserved.
Recovery waits when the nonce evidence is
unreadable. A live operation keeps the nonce reserved across clock changes.
Before dispatch, the wallet persists the broadcast checkpoint and marks the
reservation as possibly submitted. A reservation includes enough journal space
for its checkpoint and largest recovery error. A checkpointed Ethereum broadcast
holds a shared lock on the container directory through dispatch. Rebuilding the
nonce journal waits for these locks even if the per-request lock files disappear.
If the checkpoint write fails, the store records a verified pre-broadcast rejection
before reporting a send failure.
A successful or uncertain result renews that marker
for the request admission and execution horizon, measured in system uptime. If the
owner exits before recording the result, the full horizon starts when the store
observes the released operation lock. During an index write, the checksum file
records the verified previous digest and the proposed digest. After a process
exit, recovery seals the digest that matches the index on disk. A completed
write retains only the new digest, so a later index rollback is detected.
An independent digest witnesses each published index. An older index and matching
checksum trigger quarantine if they disagree with the surviving witness.
Configuration reads can start quarantine and supply its new stamp even when no
transaction is pending. An unverifiable index waits a full horizon
from first observation or from the observed release of prior owners. Creating or
rebuilding the index starts a fresh recovery epoch. Safari waits for a verified
origin and profile stamp before sending a transaction. A rejected stamp triggers
a new configuration read for subsequent transfers. If a fresh configuration
omits the stamp, new transfers wait for one. The first send and its retries use
the same stamp, request identity, and original deadline. Older unfinished
requests with lost evidence return an unknown submission status. A stored
broadcast checkpoint still supplies its transaction hash. Once the nonce hold
expires, other requests can reuse the nonce. Maintenance keeps verified broadcast
evidence through the response-recovery window and synchronizes the matching
terminal profile before pruning it.
A definitive rejection frees the nonce for reuse. If the journal write fails,
the profile protects the settlement from eviction until the journal confirms it.
After a journal rebuild, the profile keeps an unpublished settlement until both
its recovery deadline and minimum retention uptime have elapsed. When cancellation
stops an Ethereum send before dispatch, the wallet releases the nonce. If the
page times out after dispatch, it can receive an unknown outcome while the wallet
waits up to 30 more seconds for a definitive RPC result to settle the nonce.
During normal delivery the profile keeps the full bounded RPC response. Journal recovery keeps
errors up to 4 KiB intact. For larger rejections it stores a compact error and a
SHA-256 digest to verify the full profile response. When neither the nonce index
nor the request profile can save the RPC result, the live broadcaster retries publication within its completion
window without resubmitting the transfer, including while the store directory is
temporarily missing. After a broadcast timeout, a late definitive RPC result settles
the matching nonce reservation. The website keeps its original timeout reply.
A pre-broadcast abandonment releases the operation lock and allows another automatic submission.

### Execution and recovery

[`ExtensionRequestProfile.Record`](Sources/WalletAuthority/ExtensionRequestProfile+Record.swift)
owns transitions between pending, claimed, broadcast-prepared and completed
requests. A claim keeps the nonce bound to the original review separate from
the replacement selected for a retry. Only a completed record can retain an
unpublished settlement or a recovered receipt. The
[record codec](Sources/WalletAuthority/ExtensionRequestProfile+RecordCoding.swift)
checks the stored fields against the phase before constructing the record.

Claiming a request reserves ownership. Privileged work requires consent bound to
the current review, stored request and authority revisions. The store issues a
one-use execution permit for account grants, signing and network additions.
It issues a separate dispatch permit only after a durable broadcast checkpoint.
Stored responses and receipts cannot recreate either permit. Ordinary completion
covers failures, existing connections and known-chain selection.

A shared execution lifecycle owns the request lock and tracks preparation, authorization, execution, signing use, and broadcast dispatch. Claims capture the stored request binding and authorize directly; there is no intermediate reservation. Copied capabilities share consumption state, and cleanup from an old claim cannot release an approved execution. Consent consumption remains independent so a new claim cannot reuse an earlier acceptance.

Request preparation produces one immutable approval intent from a store-issued request binding. Review and execution use that same payload; execution refreshes account availability, network identity, and authority without rebuilding the approved request. The shared executor owns each acquired claim through authentication, preflight, authorization, completion, and cleanup.

Abandoning an execution releases its local ownership and uses the same recovery rules as a stopped process. After a broadcast checkpoint, completion retries a busy store lock even if the caller cancels. An uncertain write goes through recovery without repeating signing or broadcast. A nonce conflict offers Retry. The fresh review keeps an explicitly chosen replacement nonce for the same request, account, and network, including after restart. It refreshes fee and gas information and requires new consent. Preflight warnings retain their correction controls.

Canceling popup authentication returns directly to review after the claim is released and current authority is verified. When the request, account catalog, and network are unchanged, the open review keeps its nonce and fee edits, estimates, and notices. After an extension restart, a fresh review restores any previously confirmed replacement nonce. The review receives a new token. Another Approve requires a new claim, fresh authentication, and fresh consent. Changed authority rebuilds the review or resolves the request through its normal checks. Task cancellation, expired deadlines, unavailable authority, and uncertain claim release retain their interruption or recovery behavior.

Native consent receives one finalization attempt. Subsequent polling only observes the existing execution. Before execution is authorized, unavailable wallet or network data returns the request to explicit Retry on both native and popup approvals. Retry rebuilds the review and requires new consent without extending the request's original deadline. Confirmed account or network changes instead complete the request with the same provider error on both surfaces. Unexpected interruption and durable broadcast recovery retain their existing behavior; observation cannot reuse old consent or repeat dispatch.

Canceling native signing authentication returns to the same current, unexpired
review and preserves its selected Solana cluster. Failed or unavailable
authentication shows “Failed to verify” with a Try Again action. Each attempt
creates a new challenge and requires fresh authentication and consent. Closing, locking,
replacing, rejecting, or expiring the review never restores its controls. The
original absolute and monotonic deadlines are not extended by cancellation.

The approval surface owns authentication. The transaction engine reserves a frozen review while authentication runs, then performs a fresh fee preflight. Updated fees and recoverable preparation failures appear inline, with Approve, Retry, or Edit Fees as the primary action. Updated fees require another explicit approval and authentication; transaction Retry only refreshes preparation and never signs or extends the request deadline.

Actual task cancellation stops uncommitted work on both native and popup approvals, including authentication, fee preflight, signing, and commit-lease acquisition. Late results are discarded and late leases are released. Retrying abandoned work requires fresh consent; closing a tab or popup does not itself introduce a new task-cancellation signal.

The final cancellation check precedes synchronous durable publication. Once a checkpoint or terminal write starts, its outcome wins: a successful broadcast checkpoint may dispatch once even if cancellation arrives during the write. An uncertain checkpoint never dispatches from that attempt and is resolved through durable observation or recovery. Confirmed checkpoints and completed results survive caller cancellation; recovery cannot repeat signing, restore consumed consent, or send the transaction again.

Unlocking produces a request-scoped signing preparation that cannot sign or acquire a commit lease. After authorization, the executor consumes that preparation once to create a session bound to the approved operation. Failed consumption retires the source; validation failures do not consume the permit's signing slot. After transfer, the session owns the source, and invalidating the old preparation has no effect on it. Retiring a vault source's key leaves its captured identity available for result publication; invalidating the source prevents further use. A commit lease arriving after cancellation is released instead of transferred.

The execution lifecycle alone admits and consumes signing attempts; the session
owns key retirement and commit-lease cleanup. Signing produces execution-bound
completions or prepared broadcasts directly. Copies of a prepared broadcast share
its identity and still require the same one-use durable dispatch permit.

Fresh user consent may authorize another signing attempt after an ordinary request is abandoned before broadcast commitment. Old consent, polling, delivery retries, and process recovery cannot do so. Once a broadcast checkpoint is committed, recovery preserves its transaction identity without another signing or dispatch, including when the process died before sending.

### Mobile approval vault

On iOS and visionOS, the approval vault encrypts each enabled account's private key in a separate record bound to its identity, catalog, and publication generation. Each record uses an independent random encryption key protected by Keychain user presence. An approval reads only the selected account's encryption key and decrypts only its record. The vault payload excludes passwords, mnemonics, and stored-wallet JSON. A disclosed encryption key decrypts only its matching record, though the shared Keychain access group and authentication context do not isolate accounts from compromised extension code.

Publication feeds CryptoKit HMAC-SHA256 a fixed domain, canonical catalog,
borrowed password bytes, wallet count and ordered pairs of wallet IDs and stored
key bytes. Each field length and the count use eight bytes in big-endian order.
Sizing counts the same bytes against the 8 MiB source limit. Neither operation
builds a combined credential buffer. A rebuild reuses the catalog and source
authentication code for the same immutable input. Retirement verifies its own
current source independently.

The vault publishes a generation only after every account key is stored. If an account key later disappears, its account is hidden while the other accounts remain available; the app rebuilds the full generation during reconciliation. Metadata checks do not read protected key values or prompt for authentication. Generation changes and changes to the published envelope invalidate existing signing sessions.

The mobile app and Safari share ownership checks for each stored wallet and
credential. Address actions require a successful derivation of the saved
addresses. An unreadable wallet or an ownership mismatch excludes all of that
wallet's keys from Safari, including any keys staged during the failed check.
Its accounts remain in the catalog to preserve site permissions. Restoring a
readable source can restore those accounts. Importing another copy creates a
new wallet ID and requires a new site connection.

Reconciliation obtains a complete inventory through the repository. It updates
a ready native app even if Safari's account limit prevents publication. After a
failed native load, it can remove contradicted recovery records, but a native
retry is required to return to ready. A rejected scan carries forward wallet
changes confirmed by previews, even when a later read fails or the background
task expires. If the retry cannot read the password, the app offers a fresh
load instead of keeping the rejected catalog ready.

The host processes pending key retirement before asking for background time to
publish. Retirement can continue under a fresh coordination lease while an
expired source read remains suspended. A busy lease defers cleanup. A cleanup
failure receives one delayed retry, independently of the publication retry.
Keychain I/O and publication failures also receive one delayed retry. If both
publication and cleanup fail temporarily after a credential change, the retry
finishes cleanup before publishing the readable replacement. Further
recovery waits for a successful native reload or protected data becoming
available. If no wallets are readable, Safari offers setup guidance and the app
offers backup import without deleting wallet records.

Before acting on an old observation, retirement compares current records and
credentials with the source authentication code and envelope digest in publication
metadata. It preserves a newer matching publication only when its exclusions
satisfy current ownership checks. Credential reports identify the publication
seen when storage changed. A wallet-only report leaves that evidence intact.
Missing or conflicting credential evidence requires cleanup.
Recovery from corruption also needs a successful
inventory read after that failure. A comparison can discover additional affected
wallets. Those observations join the pending cleanup and invalidate stale native
actions immediately. The native manager uses its shared reload to refresh a
ready list, so comparison never waits for native UI publication under the lease.

Safari vault envelopes and empty invalidation markers use the same durable replacement
helper as request storage: full file synchronization, atomic replacement, directory
synchronization, and a final file barrier. Publication succeeds only after those
barriers and readback verification. Catalog, unlock, and signing-current reads
also synchronize the exact open envelope file and its directory before accepting
the snapshot, rejecting replacement or modification during synchronization.
Failed publication remains failed; a later successful reader barrier can establish
durability independently. Admission, popup, and signing validation perform these
durable reads off the main actor and recheck cancellation and current ownership
after awaiting them. Host publication metadata remains advisory.

## Safari request storage

Each Safari profile has one atomic file for permissions, requests and change
notifications. A separate Ethereum journal coordinates nonces across profiles
and preserves broadcast evidence if a profile rolls back. The queue survives
worker and popup restarts. Consent stays with the execution that obtained it.

Each `ExtensionRequestFileStore` provides three components. They share its
profile cache, cross-process lock, clocks, and nonce journal.

- [Admission](Sources/WalletAuthority/ExtensionRequestAdmission.swift) checks
  replay, authority, deadlines, and queue capacity. A same-chain network
  lookup runs outside the lock. Admission repeats its checks before publication.
- [Execution](Sources/WalletAuthority/ExtensionRequestExecution.swift) owns
  claims, approval and dispatch permits, and completion. Prepared admissions
  and completions can only be committed by the store that prepared them.
- [Response delivery](Sources/WalletAuthority/ExtensionResponseDelivery.swift)
  checks ownership, polls for replies, and handles acknowledgement, release,
  and recovery of Ethereum receipts.

After admission, the document uses the request ID and private token to poll or
expire its request. Native code binds them to the Safari profile and verifies
the site and a digest of the original response owner. A new document at the same
URL cannot collect the reply. An expiry request completes pending work or
shortens a live claim's deadline. It leaves committed broadcasts and completed
replies intact.

| Stage | What the store retains |
| --- | --- |
| Pending or claimed | Normalized input, bound account, request identity, site, owner digest, revisions and deadlines |
| Broadcast prepared | The active binding and evidence needed to finish or reconcile the operation |
| Completed | Bounded response and delivery metadata, without the active account descriptor or body |
| Released ordinary response | A short-lived marker to prevent readmission and recognize duplicate receipts |

The marker keeps the attempt, ID, token, original wall and elapsed times and digests
for the owner and origin. It rejects reuse of the attempt even if the caller
changes the request. It counts against the storage budget. Both wall time
and elapsed time must pass the 16-minute admission retry window before
cleanup or storage pressure can discard the marker or the original completion.
Once the one-hour response lifetime and the original wall-clock admission
window both end, ordinary replies disappear from the popup and worker
queues and cannot be delivered, even if a reboot delays record cleanup.
Expired account switches no longer occupy queue slots or
absorb new switch requests. A wall-clock correction back into the delivery
window can still recover the original reply.
Broadcasts keep their settlement and journal evidence. Queue acknowledgement
alone never retires the reply. Once an Ethereum profile reply expires, the
original document can still poll for a live journal receipt. A rejection
before broadcast has no such receipt. After a reboot, the admission can
still prevent replay after both delivery windows close. The popup and
worker omit expired replies from completion listings while the admission
remains protected.

A permission change and its notification commit together. The queue retains
a site key, change token, creation date and the recovery cycles that attempted
delivery. Each site key has at most one outstanding change. A new change replaces
the token. Acknowledging or releasing a response leaves this queue intact.

A worker takes up to 16 notifications per call and drains up to 512 in
one recovery pass. Each change has three attempts across worker restarts.
The store records up to two distinct cycle tokens and removes the entry
on its third reservation. Repeated calls in a cycle skip the same change,
even when other workers interleave. A crash after the store reserves an
attempt consumes that attempt. Attempted notifications rotate behind
other sites. Entries expire after an hour. Above 512 sites or 1 MiB of UTF-8
origin keys, the queue evicts the oldest previously attempted entry
first. If all entries are new, the oldest goes first. These limits are
separate from the permission and response limits. Damaged advisory entries
are discarded without resetting permissions or request history.

The popup receives the pending count and confirmation that its current review
is still pending, or the next request to show. It receives completion references
separately. `ExtensionResponseDelivery.applyCompletedResponses` checks a batch
of up to 16 references in one locked profile recovery. It returns an ordered
status per reference after durably acknowledging the ready items. Deferred
Ethereum receipts remain unavailable and expired items appear missing.
Only the original document can collect and release a response.
Helper routing checks the phase, site, delivery nonce and receipt.
Loading a request for review or execution constructs its binding.

`ExtensionResponseDelivery.pollResponse` checks ownership and prepares an
ordinary reply from one locked profile read. It samples both clocks before
reading so a clock correction during the read cannot extend an approval.
Polling checks cancellation after the read, before starting maintenance,
and again after reconciliation, before explicit expiry or delivery.
Passive polls of ordinary pending requests leave storage untouched. Ready
replies require durable publication.
An interactive Mac poll checks access before reconciling with the helper and
checks again before delivery. Missing or uncertain results and pending Ethereum
transfers can require a separate journal lookup. Ordinary replies omit the nonce
epoch. Configuration reads supply it for new Ethereum transfers.

Each store caches one decoded profile and the SHA-256 digest of the file.
Reuse requires the same profile identifier and a matching digest from a fresh
file read. The first cached read schedules eviction after 15 seconds. Further
reads do not postpone it. Publication invalidates the cache even when the write
outcome is uncertain.

When the last request and disconnect receipt expire, maintenance can remove a
disconnected default origin whose revisions match those of an absent site.
It preserves connected accounts, custom network choices and distinct
revisions during routine cleanup. Storage pressure has its own eviction rules.

## Site permissions and revocation

Native storage partitions connected accounts, selected chains and permission
revisions by Safari profile and origin. Permission changes and request results
commit together.

HTTP and HTTPS sites use their browser origin. Local file permissions and
disconnect receipts use a digest of the profile's authority epoch and the full
file URL without query or fragment. The same path in that profile retains its
connection even if the file is replaced. The request record still carries the
URL for review and delivery until release or cleanup. A single `local-files`
notification tells eligible file tabs to refresh their own configuration.

Switch Account advances a provider's revision only when its selected account
changes or, for Ethereum, its chain changes. Account identity includes the
wallet ID and derivation path. Pending approvals for unchanged providers stay valid.
Switching a visible account or network preserves hidden connections. Explicit
Disconnect clears all connections for that site.

Account grants and catalog-dependent switches for a connected Ethereum account
recheck the selected accounts immediately before committing permission changes.
Connected switches use the store-bound account even when the page omits its address.
The mobile source resolves selected key identities under a vault coordination
lease off the shared bridge actor before taking the request-store lock. Preparation
and commit avoid the vault's catalog-reader lock; coordination excludes writers.
The lease remains held through commit, which checks only the selected keys without
loading protected key values. Native approvals instead validate the selected wallet
records while holding the request-store lock. Unavailable accounts produce an
uncommitted failure and leave the existing permission unchanged. Recovery requires
a new request; disconnects and wallet-independent chain operations remain available.
Vault lock contention keeps approved grants in bounded asynchronous retry with the
same consent, including request-store lock contention after the vault becomes
available. Only failure to acquire the store lock is retried; persistence failures
inside completion remain terminal. Immediate switches remain pending and return a
retryable result. Successful custom-network insertion finishes recording its result
even if cancellation or expiry occurs during the insertion.

A new network proposal keeps the first valid HTTPS endpoint, falling back to
the first valid HTTP endpoint. Approval, retry, replay and storage use this
one endpoint. Existing networks keep their saved routes and overrides.
A concurrent addition must match the endpoint, symbol and decimals.
Transaction reviews include the chain ID alongside the sanitized network name.
Account selection binds the displayed chain ID, RPC endpoint, authorization
policy and native currency scale to the decision. The popup renews the review
token when its network catalog changes. Each attempt to commit a custom network
grant rereads that route under the network storage lock and holds the lock
through publication. A competing network writer delays the attempt. A
replacement route requires fresh consent.

Repair Custom Networks checks that the damaged archive and overrides still
match the reviewed snapshot. It verifies the backup by reading it back before
reset. Two slots hold the last successful backup and at most one pending copy.
A matching snapshot reuses its slot. If cleanup was interrupted, a new repair
protects the valid pending backup even if the retained marker is missing or
stale. After synchronizing the reset, repair verifies that the archive is
empty and the pending slot still holds the reviewed snapshot. A mismatch
triggers rollback of the archive and pending marker. A verified reset
invalidates cached routes even if cleanup fails. Later network reads and
insertions retry pending cleanup once per access. Cleanup verifies the
retained backup and removes unchanged
overrides with valid chain IDs only while the archive remains empty or missing.
A repopulated archive keeps its overrides.

Under the request-store lock, repair records the previous and proposed reset
IDs before clearing the archive. If interrupted, the next profile access checks
the synchronized archive under that same lock, even when an approval already
holds the network lock. An empty replacement or a missing archive confirms the
reset. Backup cleanup takes the network lock separately and waits for a later
access if it is busy. Both reset paths invalidate cached routes and notify other
processes before recording completion. If the reset record itself is malformed,
the store creates one fresh reset ID and keeps the network archive. Temporary
read errors leave the record untouched for retry.

Each Safari profile applies a confirmed reset on its next read or recovery
pass, even if the wallet revocation ledger has since been rebuilt. The wallet
rejects unfinished switches and additions targeting custom chains. For sites
using a custom chain it selects Ethereum mainnet, advances the Ethereum revision
and notifies open tabs. Repair preserves account connections, Solana state,
bundled network selections and completed replies.

Request preparation and final approval network refreshes wait asynchronously for
competing cache readers within a bounded deadline. Admission acknowledges queued
Ethereum account requests and manual switches before review loads the wallet
catalog and resolves the saved network. Existing Ethereum grants still answer
account requests immediately. A manual switch with no
available or connected Ethereum account skips Ethereum network resolution.
A temporary storage failure while reading the site's selected Ethereum network
keeps the account request pending for retry. If the saved network is missing,
unusable or requires repair, both pickers require an explicit network choice
before approving an Ethereum account. The macOS network picker loads custom networks off the main
thread and keeps bundled networks available while a custom read is pending.
An older cached route never substitutes for a fresh approval read.

Within a supported native profile, any corruption in the site-permission map disconnects every site in that Safari profile and resets selected Ethereum chains to mainnet. Sites can then reconnect. Recovery advances permission revisions, invalidates pending approvals that depend on those permissions, and preserves request identities, completed results, broadcast recovery records, and valid disconnect receipts. It requires valid profile identity, revision metadata, and transaction records, and a successful durable write. Wallets, custom-network definitions, and other Safari profiles remain unchanged.

Disconnect revokes uncommitted requests immediately. Explicitly approved work can finish after its tab closes, and a transaction already committed for broadcast can finish after disconnect. Response retries never restore a revoked grant or repeat its mutation.

Removing a wallet or account durably records its revocation before changing the wallet. Each Safari profile applies outstanding revocations before its next authoritative operation, so an unrelated damaged profile does not block removal. Reimporting or re-enabling the account requires reconnecting. Committed transaction results remain available for recovery until their normal expiry.

Revocation history stores digests scoped to its generation. A wallet removal
covers all its accounts. An account removal binds the wallet, coin, normalized
address and derivation path. Each profile applies outstanding removals as one
batch. For both removals and network resets, the profile checks uncommitted
requests against the affected sites in one pass, using the validated permission
context for each local file. The ledger coalesces repeated removals and is bounded to 8 MiB and 65,536
combined wallet and account entries.

If a removal would exceed either limit, a new generation records the whole
batch. Each profile disconnects sites and invalidates dependent approvals on
next access. Selected chains, completed responses and committed transaction
recovery records survive. A batch too large for an empty ledger fails before
the wallet or vault changes. A later wallet mutation failure leaves the
published revocation in effect.

Lost or structurally corrupted history retains its existing generation-reset recovery. Already oversized history, unsafe files, and unreadable storage prevent removal without replacing the stored history. Failed durable publication also prevents removal, but a replacement may already be visible if rename succeeded before synchronization failed; the replacement is not rolled back.

Shared profile, revocation, and approval-vault reads use bounded regular-file snapshots: size checks and reads use the same descriptor, reject changes during the read, and never follow symlinks below the trusted container boundary. Durable writes and lock acquisition use the same anchored directory traversal. Locks validate that the acquired descriptor still names the requested file; this does not protect against arbitrary interference by another process with write access after acquisition.

The [Safari protocol guide](../../Safari%20Shared/Protocol/README.md#caller-context) describes caller-context trust, document snapshots, and response delivery.

## Secret ownership and management access

`SecretBytes` owns private allocations inside Authority. Its synchronous borrows do
not hold the lifetime mutex during cryptographic work. Invalidation refuses new
borrows immediately; the final active borrow wipes and releases the allocation.
Passwords, seeds, private keys, vault keys and sensitive intermediate buffers use
this owner. Framework-managed strings, Keychain results and CryptoKit internals
can still contain copies outside this allocation's control.

Password decoding preserves released BOM and Unicode equality semantics, stored
bytes, and KDF inputs. Authorized exports return
an opaque `WalletExportedSecret`; presentation owns its lifetime and creates text
only for display or clipboard operations.

Wallet creation, import, account changes, deletion and preview require a current
`WalletAccessSession` inside Authority, including validation at the source commit
boundary. Preview lifetime binds to access and encrypted secret identity while
allowing names and enabled-account metadata to refresh. Initial password setup
remains an atomic preauthentication operation.

App-level unlocks share one `@MainActor` authentication-attempt owner. Each attempt
owns at most one replaceable operation and its challenge and task. Retiring an
attempt invalidates its challenge before cancelling work and notifying its UI;
successful completion detaches work without cancelling the completing task.
Retained attempts and operations reject late grants and sessions after replacement,
lock, or owner deallocation. Presentation ownership remains separate so an old
screen transition cannot install content or retire a newer screen. Credential and
grant validation stays inside Authority; the app ownership layer does not issue
authorization or unify unlock grants with signing or export grants.

Presentation matching only compares generation and locked state. Actions,
activation, asynchronous results, and secret publication explicitly validate the
access lease; only user interaction renews it. Credential validation remains at
privileged operation boundaries. Lock publishes its state before synchronously
invalidating sessions, authentication, and presented secrets. Timer registration
cannot call back synchronously; delivered callbacks still check their generation.

Protected macOS controllers receive their captured access at construction. The
window controller retires outgoing content before replacement and protected content
on close. Recovery explicitly reopens a closed window before installing its current
presentation; callbacks during close cannot reopen it. Onboarding forms use their
flow's action validation without an unlocked wallet access requirement.

Quitting the containing macOS app locks its embedded Safari helper. The helper
matches the bundle identifier and installation path so quitting another copy
leaves this session alone. Committed broadcasts can finish after the lock.

Root and window replacements drain synchronously through one pending destination.
Requests during teardown replace that destination instead of installing recursively.
Lock still hides and clears sensitive content immediately. Installation callbacks
run only for the current, installed destination.

### Account editing

The UIKit and AppKit controllers use shared main-actor models in
[`Shared/Wallets`](../../Shared/Wallets). `WalletsManager.listSnapshot` samples
store validity once and combines it with the published inventory. The
[snapshot](Sources/WalletAuthority/WalletListSnapshot.swift) carries the
displayed wallets and their verification results. A later reload leaves
that snapshot unchanged. Commands check the current store again before use.

`WalletListModel` observes load and wallet changes and handles retry. A mobile
retry also waits for Safari vault reconciliation. Each account list owns
creation, removal and custom network recovery state. `WalletListEdits` tracks
pending renames and removals. On macOS the window owns those edits across
screen replacements. On mobile the account controller owns them and can
finish a rename while another screen covers the list. The import screen owns
validation, password prompt replies and retries through `WalletImportState`.
Native controllers present the prompts and handle window and scene changes.

Closing the initial backup while the save is pending keeps wallet actions
busy until creation finishes. The wallet can still be saved, and a late
backup authorization is discarded. A removal warning or network reset
confirmation applies only to the operation that displayed it.

`WalletStoreValidity` owns the inventory, ownership checks, load outcome and
operation tokens. The repository submits complete reads through `accept`, failed
reads through `fail`, and successful writes through `recordMutation`. The manager
publishes the accepted snapshot and renders its load state. Both native and Safari
reads use these transitions.

A read records concurrent confirmations until it finishes. A Safari comparison
keeps the enumerated IDs and each record it checked, even if a later record
is unreadable. An older load retries when a concurrent check contradicts a
record or the password used for verification, including during recovery. Duplicate
IDs invalidate the entire enumeration and withdraw existing recovery records.
A corrupt record still permits recovery of independently confirmed wallets.
No failed result revives an earlier token. Repeated observations of the same
failed inventory do not repeatedly restart the load.

The manager shares one reload among callers. A cancelled caller discards its
result while the reload still publishes the current state or failure. Healthy
refreshes preserve operations bound to unchanged records. External store
notifications withhold the approval catalog until a read covers them. On macOS,
they also clear displayed secrets pending validation. Storage observations do not
depend on an editor or reveal remaining open.

Creation, import, account edits and deletion share `WalletRepository.commit`.
Under the store lock, each operation prepares its records and identifies any
permissions to revoke. The repository checks access before invalidating the
mobile vault. The store publishes any revocations, then the repository checks
cancellation and access again before writing to Keychain. Cancellation at
this point leaves published revocations in place.

Successful writes publish the full inventory read under the mutation lock, with
the committed change applied. This captures concurrent external changes even if
notifications were missed. Overlapping completions publish the latest committed
inventory. A later read failure can disable editing without restoring a deleted
wallet. After the lock is released, the repository rechecks mobile wallet
readability and revalidates open previews. On mobile, foreground callers share
the resulting Safari reconciliation request, including recovery after an earlier
failed read.

After creation or import, metadata orders wallets by creation date and ID, with
missing dates last. If the ordering read fails or disagrees with the committed
IDs, the new wallet stays last until a successful refresh.

When an enumerated wallet record is corrupt, the native account list offers
authenticated backup of the other independently readable records. Each backup
is bound to the exact record and current credential, and verifies the derived
account address before releasing a private key or a recovery phrase. Signing
and key/account mutations require a healthy catalog. Unavailable storage or ambiguous
wallet identifiers disable backup as well. Recovery permits backup, renaming,
and public address actions for the readable wallets, but not key or account edits.
When the catalog is healthy, users can unlock a mnemonic wallet saved with no
enabled accounts and re-enable a derived account in Edit Accounts to restore
backup and signing. If another record is corrupt, Show Secret Words can recover
the accountless wallet after authentication. It validates the mnemonic checksum,
derives the first Ethereum address from the extended public key, and checks it
against the corresponding private key before revealing the phrase. The recovery
leaves the stored wallets untouched.

A confirmed wallet deletion queues asynchronous cleanup of that wallet's names.
The name service records pending IDs in shared preferences. A writable refresh
retries once if cleanup fails or the first read fails before it can load
pending IDs after a restart.
Later refreshes pick up remaining work. Cleanup waits for legacy name
import and keeps labels for disabled accounts and unreadable
wallets. The popup only reads names. A process exit before the pending write
can leave unused labels.

On its first access to shared names, the main app also removes the shipped
Safari request ID array and old replies whose method, fields and integer ID
match the mailbox format and key. Unrecognized entries stay in place.

Renaming validates current access and its target wallet immediately before the
write, and updates only the selected label. Changes to other enabled accounts in
the same wallet, unrelated catalog failures, and external wallet changes do not
cancel a queued rename. A removed or changed selected account, a removed or
unreadable wallet, a different wallet source, revoked access, and cancelled tasks
still prevent the write. Replacing a wallet invalidates pending edits even when
its ID and visible accounts stay the same.
The last saved name wins when multiple windows edit the same label. A pending
rename does not disable unrelated wallet actions. On macOS, the unlocked
window owns confirmed renames and removals. Opening Import or Edit Accounts
keeps the work running and the current screen reports any failure. Closing
the window or locking the wallet cancels work that has yet to commit.
The main app migrates names from older releases once; the macOS helper asks
users to open and unlock the app before editing names until that migration finishes.

The account editor merges external account changes into its open draft. Local additions and removals are reapplied to the latest wallet; untouched accounts follow that wallet's current state. An edit already satisfied externally becomes clean, so later external changes apply normally. Existing preview pages remain available, and only removal or replacement of the wallet closes the editor. Saving still merges against current storage and cannot remove the final account.

The editor checks the wallet's encrypted key material before opening a
preview, including its first page. A preview can stay open across account
edits while its record checks keep the inventory and exports current.
An unavailable preview source disables
saving. Retry matches cached accounts by coin, derivation path and normalized
address, even if additional accounts appear between them. A partial result
keeps the draft available for retry. A conflicting address closes the editor
before a pending removal can apply to the replacement. A concurrent addition
at the same path must match the coin and normalized address. Detecting a
missing or replaced wallet while opening, paging or saving refreshes the
catalog and closes the stale editor. A confirmed change disables cached
address actions until the refresh succeeds.

Wallet reads distinguish missing, corrupt and temporarily unavailable records.
Enumeration records removals, including records that disappear before their data
is read. Duplicate IDs invalidate the catalog. Confirmed changes block outdated
address actions and identify the Safari keys that need retirement, even when a
later read fails. A temporary credential read error cannot establish a change
to the last confirmed credential identity.

A delayed Safari comparison can update ownership checks only for the inventory
and password it started with. A failed enumeration leaves those checks in
place. Direct wallet reads track the selected record independently of password
changes, so an unrelated backup closing cannot hide a confirmed removal.
If an open editor finds newer accounts while a sibling wallet is corrupt,
the manager repeats the scan to offer the updated wallet for recovery.
An unchanged recovery entry keeps its identity across retries. A wallet that
leaves recovery and later returns gets a new identity even if its bytes match.
Late observations from its earlier appearance cannot affect a later scan.

If a write fails or is cancelled, changes to stored bytes observed before the
write still end backups of the replaced records. The app rechecks active
previews and notifies all affected editors. Confirmed
changes retain their wallet IDs through recovery so Safari can retire those
accounts even if another wallet prevents a complete inventory read. Each
editor can retry a temporary failure without losing its draft.
Before an edit adds accounts, Authority derives each new address from the
wallet's mnemonic outside the storage lock. The transaction rechecks the
encrypted material, credential and exact proposed additions before revoking
permissions or writing account data. Repair of a wallet without enabled
accounts also requires an unchanged source record. Both direct removal and
account editing check the address at each selected derivation path before
removing it, so an older draft cannot remove a replacement account.

The shared preview state coalesces paging requests and waits for layout before
asking the controller whether the viewport needs more accounts. It owns paging
cancellation and throttling; controllers report demand and render changes.
It also owns save and store-retry work and their control states. Save lifetime is
independent of preview refreshes, so its own wallet notification cannot cancel it.
Controllers retain platform presentation, access checks, and retirement.

Removing the final account uses one confirmation containing both the last-account
warning and the irreversible-removal warning, followed by fresh authentication.
The deletion transaction checks that the confirmed account is still the wallet's
only account before revoking authority or removing the wallet.

Whole-wallet removal requires a snapshot from the wallet repository. Before
deletion, the wallet must retain its kind and encrypted key material. An
account enabled or replaced after confirmation requires a new review.
Disabling an account or editing a display name leaves the confirmation valid.

On iOS and visionOS, creation, import, and account edits check the entire proposed
catalog against the approval vault's 8 MiB source and envelope limits before
revoking authority, clearing the vault, or writing wallet storage. The envelope
estimate includes encrypted-field encoding overhead. An already oversized catalog
can still lose accounts when neither serialized size grows; whole-wallet deletion
remains available.

### Password setup and secret exports

Backup confirmation follows the selected wallet's encrypted key material,
including an accountless mnemonic offered during recovery. Replacing that material
requires a new selection and confirmation even when the ID and addresses match.
Display name changes leave the selection intact.

Creation and import bind the current password before preparing the wallet.
On iOS and visionOS, replacing a known password triggers a fresh ownership
check for existing wallets. An empty store can use the new password immediately,
including when Safari publication is unavailable. The password prompt after
biometrics appears only while the request is still pending.

The backup challenge, grant and exported secret share a token for the same
`WalletRecordVersion`, including for a newly created wallet. Reloads and saves
that leave the bytes unchanged reuse the version. A direct read or Safari
comparison can retire only the version it started against. Restoring old data
cannot revive a pending challenge, grant or export. If the selected
wallet still matches but its stored bytes changed before backup, the manager
refreshes the inventory and retries the challenge once against the new version.
A confirmed credential change or load failure also invalidates earlier
authorizations. Opening a new backup and rechecking an existing one both
dismiss older backups when the password changes or disappears. A temporary read error
does not invalidate unrelated backups. Recovery exports retain the verified
record digest and recovery token. Checks compare the current record and
credential before returning secret text.

Display and Copy use the same validator. A missing password invalidates the
export and reports the backup failure. A removed or replaced wallet ends the
reveal and refreshes the inventory when the change is not already reflected in
the published state. Wallet decoding errors trigger recovery. If an independent
read still matches the exact recovery record, the current selection remains
available for failure feedback. A delayed failure from an earlier backup
is checked against the current recovery entry before it can affect a newer
presentation. An unsuccessful operation cannot return or copy a secret.

The first Copy request captures the clipboard change count and owns the validation
completion. It waits for an automatic check already in progress, then requires a
fresh successful check before writing. Repeated Copy requests cannot replace that
completion. A confirmed rejection is terminal for the reveal. Temporary read
failures may be retried after a newer source notification. Locking, leaving the
screen, or replacing the presentation cancels pending feedback.

Creating the first wallet records the password used for creation before issuing
the operation token, so initial backup is independent of Safari background work.
Initial backup checks the new record and the original access session separately.
A changed record is reconciled before the app offers retry help. A changed or
missing credential ends the session even when a concurrent reload or Safari
read discovers the change first. A temporary credential read failure permits a
later explicit retry.

On macOS, the wallet list pauses account editing, renaming, removal, and other
exports while creating a wallet and presenting its first backup. Public address
actions remain available. For both new and existing wallets, errors from earlier
renames or removals wait until the backup ends or the user cancels the warning.
Locking or closing the wallet discards those pending messages.

New wallet imports accept at most 1 MiB of UTF-8 input. Imported PBKDF2 keystores
must fit a budget of 2,000,000 iterations across all SHA-256 output blocks
(`iterations * ceil(derivedKeyBytes / 32)`). Existing scrypt limits still apply.
Automatic checks also skip stored keys above the PBKDF2 budget. Skipped keys
and temporary credential read failures leave authenticated backup available.
On iOS and visionOS, select a marked account for backup instructions.
When the store is ready, mnemonic wallets recommend **Show Secret Words**
for backup and reimport. A private key from a mnemonic wallet restores only
the selected account. Private-key wallets recommend **Show Private Key**.
During read-only recovery, the app suggests backing up the wallets shown.
Retry remains available for a separate load or verification failure.

Initial password setup only inserts a missing credential; it never replaces an existing password. Unreadable or malformed credentials, and wallet records without their password, stop setup and offer Retry. Competing setup sessions must authenticate with the credential that was actually stored.

During macOS startup or onboarding, a credential-storage failure cancels the current step, clears password drafts, and shows Retry in the same window. Only explicit Retry restarts the flow from current storage state; an existing password requires fresh authentication. Closing the flow cancels its pending wallet-open and pre-authentication approval requests.

When a macOS approval needs access, the helper shares the startup prompt
across waiting approvals and explicit requests to open the wallet. If the
last waiting approval expires and nobody asked to open the wallet, the
helper dismisses the password or retry window, cancels biometric
authentication and discards late results. Closing the prompt cancels the
waiting approvals.

While waiting for authentication or a review retry, the helper checks for
earlier deadlines and completed requests in storage. Expiry closes a
background prompt without activating another window or retrying a decision. The account
picker exposes the approved accounts as checkboxes independently of row
focus. Ending a review disables the picker, including keyboard and
accessibility actions.

On macOS, password prompts for wallet actions and approvals use a sheet attached to the requesting window. Each window authenticates independently. Closing that window or retiring its approval cancels the prompt; an authentication result is never shared with another action.

Seed phrases and private keys disappear when their scene or window becomes inactive or closes. Returning requires a fresh reveal and authentication. Secret clipboard copies stay on the current device and expire after 30 seconds. iOS and visionOS enforce expiration through the system; macOS uses elapsed time while the app is running, checks ownership before clearing, and clears its own copy on normal termination. Forced termination can prevent macOS cleanup. These controls do not guarantee erasure of Swift string storage or copies already obtained by another application.

Copy reports a failure if the pasteboard changes during validation or the
write fails. A newer pasteboard entry stays intact. On iOS and visionOS, the
account list pauses competing wallet actions from the start of backup
authentication until the reveal and any pending copy validation finish.

## Network handoff

Domain defines `TransactionPreparing`, `SignedTransactionBroadcasting`,
`BroadcastRequest`, and `BroadcastResult`. The executor signs internally, persists
the transaction identity and broadcast checkpoint, consumes the dispatch permit,
and then releases signed bytes to the injected broadcaster. The broadcaster never
receives consent, a signing source, or a dispatch permit.

Ethereum preparation uses `EthereumReadRPCClient`. Its implementation,
`EthereumRPC`, retries only a fixed set of read methods. The broadcaster
uses `EthereumSubmissionRPCClient`. Its implementation, `EthereumSubmissionRPC`,
starts at most one transfer per call. A 401 invalidates the credential without
requesting a replacement or replaying the signed bytes. Cancellation before
dispatch means nothing was submitted. After dispatch, cancellation allows
up to 30 seconds for a receipt to settle the nonce. Both clients use the same
HTTP session, request routing and response validation.

Results distinguish acceptance, rejection, definite non-submission, uncertain
submission, and confirmation failure. Recovery uses the durable transaction
identity without signing or submitting again. Ethereum submits once. Solana may
retry identical signed bytes once after an HTTP 401 with a valid RPC error reply.
Native RPC replies must carry version 2.0, the matching numeric request ID, and
exactly one valid result or error. Malformed submission replies remain uncertain
and cannot authorize another submission. Public RPC admission and
response budgets are independent of approval execution. Alchemy RPC requests
use a valid credential from memory or Keychain and fetch one on demand if
necessary. Starting the app or extension does not schedule token refreshes.

Native Ethereum and Solana RPC reject redirects and limit each response to 16 MiB,
64 JSON nesting levels, and 65,536 JSON tokens. Byte limits apply while streaming
and after UTF-8 normalization. A limit violation discards the response and stops
the operation without retry or authorization replacement; an observed HTTP 401
still invalidates its credential. Native RPC lookups check their original
monotonic deadline before acquiring or replacing a credential and before
each network dispatch. An expired lookup still invalidates a credential
rejected by a 401, even when the body never arrives. That cleanup does
not retry the request or delay the timeout.
Submission remains uncertain, and a Solana confirmation failure retains the
already accepted signature. If the encoded confirmation error exceeds the
256 KiB storage limit, the wallet replaces the diagnostic text with a localized
confirmation failure message and keeps the error code and signature.

Solana broadcast reviews offer only clusters with a configured endpoint at
preparation time. If the site's suggested cluster is unavailable, the user
must explicitly choose an available cluster.

Solana confirmation uses one 45-second monotonic deadline across status reads
and polling delays. If that deadline expires, the wallet returns the last
RPC error unless a subsequent status response cleared it. Otherwise it reports
a confirmation timeout. Once confirmation starts, expiration of the overall broadcast timer
also returns a confirmation timeout with the expected signature.
Solana confirmation requires a single status with an explicit null `err` for
success and a matching or stronger commitment. Older responses can supply a
valid `confirmations` count or null instead of `confirmationStatus`. Missing
evidence keeps the poll pending, including after `AlreadyProcessed`. A
transaction error takes precedence over an unrecognized confirmation status.

Eligible transaction reviews share one in-flight CoinGecko price request per
`PriceService`. Each finite, positive quote stays available for five minutes.
A missing or invalid quote leaves the other quotes and their deadlines intact.
A later review can request a missing price.
An open macOS review redraws at the displayed quote's original deadline
to hide expired estimates without fetching again. There is no periodic price
request. The fetch rejects redirects and limits responses
to 64 KiB, 10 seconds, 16 JSON nesting levels and 4,096 tokens. The byte limit
also applies after UTF-8 normalization.

The Mac and Safari approval screens show the full signing address for messages
and transactions. They display native balances, transfers and fees using each
network's currency decimals, without rounding. The gas price and fee editor
use gwei. Fiat estimates are approximate, with positive amounts below one
cent shown as less than $0.01.

Both review surfaces use `TransactionInspector` locally. It matches the
four-byte selector and exact argument length against a bundled set of common
fixed signatures. It sends no selector lookup to an external service. A match
is a possible interpretation and cannot change the signed bytes. Contract
creation, unknown selectors and decoding failures keep the raw data visible.

ABI interpretation also limits decoded expansion. Each call shares budgets of
16,384 decoded values, 65,536 work steps, 1 MiB of decoded string data, and 1 MiB
of JSON output. Fixed and dynamic arrays consume the same budget, including
zero-size tuples and repeated offsets. Schema parsing is limited to 1,024 nodes
and 32 nesting levels, with at most 256 KiB of ABI JSON and 1 MiB of calldata.
Decoding and serialization check cancellation. Exceeding a limit discards the
interpretation; transaction presentation retains its raw-data fallback.

Compatibility is required for released-main wallet storage and external protocol
standards. Intermediate development formats do not require fallback readers or
migrations.

## HTTP sessions

Production clients use `URLSession` directly. `WalletHTTPSession.make()` creates
ephemeral sessions with cookies, shared credential storage and response caching
disabled. Clients retain their existing redirect delegates, streaming limits,
cancellation and application retry policies. Foundation handles TLS and HTTP
authentication. These settings do not promise a single wire request or
operation-scoped Basic/Digest authentication.

## Validation ownership

Package XCTest targets own internal runtime tests on macOS, iOS, and visionOS.
Application test targets retain UI and composition coverage. `Tests/Support`
contains fixture utilities and resources; no production target depends on it.
The macOS crash worker is a separate `../WalletRuntimeHarness` package, with
explicit validation-only testability. Safari VM composition uses app-owned
fixture adapters behind `BW_SAFARI_VM_TESTING`. Ordinary Xcode builds exclude the
three fixture source files through `BW_VM_FIXTURE_EXCLUDED_SOURCES`; Safari VM
builds clear that setting. Runtime source has no fixture conditional or implicit
fixture singleton.

`Scripts/check_runtime_boundaries.mjs` checks dependencies, source ownership,
restricted imports and compiler attributes, and Xcode compilation membership. Its compiler
fixtures use ordinary imports: positive fixtures must compile and negative
fixtures must fail for the expected access-control reason. Extension-context
fixtures also verify that Safari cannot construct `AuthorityRuntime`; Safari
targets enforce application-extension API availability. Import checks inspect
all conditional branches without interpreting Swift conditions. Domain purity
and signer implementation conventions are reviewed in code, rather than inferred
from identifier or string matches. VM discovery binds the
expected test inventory to the built products and rejects missing, duplicate,
skipped, unexpected, and zero-test results.

Run native validation only through `Scripts/test_vm.sh`; see
[`Scripts/vm/README.md`](../../Scripts/vm/README.md). Focused package compilation is
available through `--stage runtime`; executing XCTest requires `--stage test`.
An explicitly filtered test-only run retains static boundaries and membership
checks but omits standalone module and ordinary-import API compilation. Add
`--stage build` when compiler-boundary verification is required.
The complete acceptance run includes builds, tests, thread and address sanitizers, lifecycle
exploration, wire fuzzing, and Safari integration in the VM.

The separate `WalletParserFuzzHarness` package exercises native keystore, EIP-712,
and Solana parsing with seeded inputs and Address Sanitizer. It has no shipping
product membership and uses only validation-time access to internal parsers.
Keystore decryption is restricted to bounded synthetic fixtures. Independent
known-answer vectors and the existing Solana SDK supplement parser invariants;
this harness does not claim coverage-guided fuzzing or an independent Ethereum
implementation.

The VM `mutation` stage verifies selected security assertions by temporarily
introducing one declared regression in a disposable guest source copy. A build
failure, crash, skipped test, or unrelated assertion is inconclusive. The auditor
requires the designated invariant to fail, complete test inventories, and passing
baselines before mutation and after verified source restoration. No mutation
switches are compiled into production. See the VM guide for tiers and replay.

## Deterministic race coverage

Small module fixtures enumerate every legal merge of two actors with at most
three steps each, up to 20 schedules. They exercise the production authentication,
signing, preparation, and RPC gates. The lifecycle worker extends the existing
production harness with tracked operations, cancellation, acknowledged gates,
and processed-event fences. Synchronous publication and mutex regions remain
synchronous.

Cross-process exploration, captured source and binary identities, replay, and
minimization are documented in the [VM lifecycle guide](../../Scripts/vm/README.md#approval-lifecycle-and-crash-tests).
These bounds establish reproducible coverage of the declared dependency races.
They do not enumerate every possible Swift executor ordering or provide
process-level containment.

API boundary fixtures compile twice: as an external consumer and as a distinct
module using the production package identity. Both must reject raw secrets,
capability construction and management calls without access. Existing core test
fixtures remain test-only; Flow tests use ordinary Authority imports.

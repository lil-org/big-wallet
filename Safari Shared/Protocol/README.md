# Safari wire protocol

`wire-protocol.json` defines the messages owned by Big Wallet, their shared constants, and browser routing subjects. The dependency-free Node generator emits the browser codec in `Resources/protocol.generated.js` and the native codec in `Packages/WalletRuntime/Sources/WalletDomain/WireProtocol.generated.swift`.

Regenerate the codecs with `node Scripts/generate_wire_protocol.mjs --write`.
Run `Scripts/test_vm.sh run all --stage provider-bundle` to rebuild the provider inside
the VM. If the bundle changed, the runner saves it as
`artifacts/generated/provider.bundle/Safari Shared/Resources/inpage.js` in the
reported results directory. Copy that file into `Safari Shared/Resources` and
run the checks again.

Edit the definition, regenerate both codecs, and rebuild the inpage provider. Commit the definition and generated files together. `--write` updates only changed files; `--check` checks without writing. `--root` selects an output repository root and `--definition` selects an alternative definition, for isolated generation tests.

`Scripts/check_wire_protocol.sh` checks that the generated files are current without modifying them. Xcode builds, npm build/test commands, version bumps, and release preflight run this check. The generator uses Node.js built-ins and adds no package dependencies. `BUILD_VERSION` remains release metadata in `bridge_wire.js` and is updated by the existing version-bump script.

The definition uses references, scalar constant references, exact object fields, dictionaries, arrays, unions, enums, and constrained primitives. An optional field may be absent; it accepts null only when its rule explicitly includes null. String lengths use UTF-16 code units in both generated codecs. Unknown vocabulary, invalid references, recursive definitions, and generated-name collisions fail before outputs are written.

Known field names and string constants compare exactly. Objects containing distinct keys that are canonically equivalent Unicode strings are rejected before snapshotting; a single non-NFC key is preserved without normalization. This prevents Swift dictionary conversion from silently merging content that JavaScript keeps distinct.

`MAX_JSON_DEPTH` limits nesting to 64 object/array containers, including the message envelope, in both codecs. `depthReservations` gives terminal responses a 63-container budget so their delivery wrappers fit within that limit. Native snapshots retain Foundation decimal values without converting them to binary floating point.

JavaScript exposes `BigWalletProtocol.constants`, `decode(name, value)`, `isValid(name, value)`, and `build(name, value)`. Decoding returns a fresh, deeply frozen snapshot with null-prototype objects. It reads own data properties, rejects accessors and cycles, and does not call payload serializers. `decode` returns null on invalid input, so use `isValid` for a contract that itself permits null. `build` throws for invalid input.

Swift exposes `WireProtocol.Message`, `validate(_:value:)`, and `decode(_:value:)`. `object(_:value:)` produces a detached `ValidatedObject` containing its contract and `json` dictionary. The raw `Data` overloads `decode(_:from:)` and `object(_:from:)` check the original Foundation object tree before bridging dictionaries. Application models map these values to their domain types; consumers accepting a validated object check its contract. Safari ingress snapshots the original message before dictionary conversion and maps internal commands directly from validated objects. The generic `Decoder` overload supports already-decoded domain/storage values; it cannot recover keys already merged by a decoder, so raw untrusted JSON must use the `Data` or original-Foundation-value entry points.

## Native commands and replies

Each `NativeCommand` branch declares a unique constant `subject`, an `id`
and a `workflowVersion`. Subjects must be Swift identifiers of at most 64
UTF-16 units. The generator emits `WireProtocol.NativeCommandSubject`
for the initial bounded inspection and a `WireProtocol.NativeCommand.Body`
case with labeled, typed values for each branch. The Swift projection reads
the validated snapshot directly. It preserves absent fields, converts UUID
strings to `UUID` and models transaction edit modes as separate cases.

`nativeReplies` maps every command subject to its reply contract. The generator
rejects missing or unknown subjects and emits `NativeCommandSubject.replyContract`
and `BigWalletProtocol.decodeNativeReply(subject, value, expectedID)`. Swift
reply enums live under `WireProtocol.Replies` so their names cannot shadow
functions used by the outer codec. They supply the wire keys and constant
flags through `encode(id:)`.
The dispatcher checks the result against the admitted command. RPC and popup
replies use their existing typed models with the same contract check. Popup
queue replies carry no command ID. Approval replies correlate the nested
approval ID when present. Admission rejections are checked separately.

Swift reply fields use `JSONObject` for unions made entirely of objects and
`JSONValue` for mixed unions such as `NativeResult`. Encoding still checks
the selected contract. The VM provider suite compiles an example reply with
top-level and nested `json` fields and decodes its Swift output in JavaScript.

`NativeResponsePollReply` covers a delivery with configuration, a journal
receipt, or a pending, missing or unavailable status. The outer ID must match
the ID inside `response` or `journalReceipt`. The latter contains only an
Ethereum transaction result, a committed rejection or an unknown submission
without a hash. It carries no configuration and reserves one level of nesting
for the poll envelope.

When adding a command, declare its reply in `nativeReplies`, regenerate the codecs and handle the new case in
[`InternalSafariRequest`](../../Packages/WalletRuntime/Sources/WalletDomain/InternalSafariRequest.swift)
and [`NativeIngressGate`](../../Packages/WalletRuntime/Sources/WalletFlows/NativeIngressGate.swift).
Keep routing, page defaults and checks such as notification token uniqueness
in Swift. Add a valid example to the
[wire protocol fixtures](../../Packages/WalletRuntime/Tests/Support/Fixtures/wire_protocol_contract.json).
JavaScript and Swift tests share that file and the
[native response fixtures](../../Packages/WalletRuntime/Tests/Support/Fixtures/native_response_contract.json).
The wire fuzzer also reads the wire protocol fixtures.

## Native ingress admission

One process-wide gate admits Safari native messages before application snapshotting
or asynchronous dispatch. It examines the original Foundation containers without
serializing them, allocating key lists, or bridging whole dictionaries. This bounds
application work after Safari delivers a message; it does not control Safari's own
IPC deserialization. Existing Unicode-key validation remains authoritative.

Admission retains the parsed command or opaque Authority ingress together with
its original transport context. The dispatcher accepts only that admitted value;
it does not reconstruct or reauthorize the same immutable message. Full encoded
wire-size limits remain separate from Authority's canonical persistence and
correlation-fingerprint projections. Wallet and request state are still checked
at the point of privileged execution.

Non-RPC payloads retain the 256 KiB encoded limit, with a separate 16 KiB transport
context allowance and a preflight limit of 262,656 values plus keys. RPC bodies stay
opaque at this boundary and retain their 4 MiB limit; remaining metadata is limited
to 16 KiB and 512 nodes. Both paths retain the 64-container nesting limit. Output
contracts and the 16 MiB RPC response limit are unchanged.

Inspection has four ordinary slots and two reserved slots. Retained-input
accounting is capped at 16 MiB ordinary and 512 KiB reserved, charging UTF-8 text
bytes plus 64 bytes per node; this is conservative resource accounting, not an
exact heap measurement. Non-RPC dispatch allows eight ordinary operations per
process, four per Safari profile, and two per document/origin or popup/worker role.
Site configuration reads can occupy at most three of a profile's four ordinary
slots. This limit applies across worker restarts until native work finishes.
Separate capacity reserves one rejection, one revocation, and four completion
operations, with completion limited to two per profile and scope. Ordinary work
cannot borrow these reserves. Active scope/profile records are bounded and removed
when idle.

Reserved completion covers passive polling, completion checks, receipts and bounded
queue/recovery listing. These paths and rejection replies cannot prepare reviews,
authenticate, refresh fees, or launch helpers. RPC transfers its input reservation
to its existing admission service before releasing inspection capacity; its queue
never occupies the non-RPC lanes. Leases release once when work actually exits,
including terminal response submission, not merely when its caller times out or cancels.

The gate does not queue overload. `NativeAdmissionRejection` carries the correlated
request ID, workflow version, code `-32005`, a rejection reason, and
`dispatched: false`; busy includes a 500 ms retry hint. That flag describes only
the rejected transport invocation. After a lost admission acknowledgement, the
document retains its original enqueue attempt and bounded recovery because an
earlier invocation may already be committed. A first definite rejection becomes
a provider resource-limit error. Popup decisions require observation and another
explicit action; overload never means missing, completed, acknowledged, or empty.

The [request recovery state machine](../Resources/request_recovery.js) owns
each document request from admission through delivery. It takes clock readings,
visibility and the current configuration as inputs. The
[content script](../Resources/content.js) runs the resulting operations and
returns timer and transport events with the operation that started them.
The model ignores callbacks for superseded operations and coalesces notifications
that arrive during a poll.

An acknowledgement publishes its configuration before the first poll.
That publication can trigger provider replacement. Only broadcasts already
sent to the wallet may keep polling during replacement, and an uncertain
enqueue cannot start another attempt. The old provider receives its outstanding
transfer results before the replacement marker.

The document tracks both wall time and elapsed time from the initial request.
Every site request carries an `approvalWindow` with the projected Unix
deadline and the remaining elapsed time, both in milliseconds. The worker
forwards both limits. Native admission uses the earliest of these limits and
the original `admissionDeadline`, accounting for time spent in transit and
preparation. A retry can shorten the stored wall and elapsed deadlines
until the request completes or a broadcast is committed. The changing
window is excluded from the canonical payload and request fingerprint.
Toolbar account switches start in the worker and keep their own deadline.

Before the first acknowledgement the document keeps the projected body
and original attempt so a lost reply can be retried. Once either deadline
passes, only a `replayOnly` lookup of that attempt is allowed. It cannot
create another approval. The worker includes the boolean on the initial
native message too, keeping recovery within the same size limit.

After acknowledgement the document discards the body and attempt. It keeps
the private request token, routing data and original deadlines. If either
deadline passes during admission or a poll that returns pending, the document
immediately requests expiry by handle. A clock correction cannot undo that
decision. Later retries use the normal polling interval.

The worker maps `expireResponse` to an owner-checked poll with
`maintenance: "expire"`. It expires an unsent approval, shortens a live
claim or retrieves an already committed result. If ordinary capacity is
busy, the worker tries one passive poll using reserved completion capacity.
That poll can deliver a receipt without opening an approval. A pending
reply leaves expiry due for the next attempt.

Pending replies use a one-second polling interval in visible tabs and five
seconds in hidden tabs. A native `unavailable` reply adds 250 ms to the
next interval so repeated polls can move past the native claim observer's
one-second storage checks. The request handle and approval deadlines stay
unchanged.

If a Safari profile cannot retain another origin without evicting a protected site, the request ends immediately with error `-32005`, `data.reason` set to `origin_capacity`, and `data.dispatched` set to `false`. This terminal reply releases the document's request slot.

`WORKFLOW_POLICY.broadcastMethods` defines which provider methods submit a
transaction. The generated Swift and JavaScript classifiers share this list
across native storage, admission, receipt handling and document recovery.

`AdmissionRefusalReason.cases` declares whether each refusal needs a
configuration snapshot and whether it applies to a single provider. The
generator combines these rules with `broadcastMethods` to produce the
`native` and `page` variants of `broadcastRefusal`. Both require an error for
a broadcast method. Native errors must have `approvalCommitted` and
`authorizationFailure` set to `false`.

An expired `NativeAdmissionRefusal` carries the error directly. An authority
refusal or stale Ethereum nonce epoch wraps it in a delivery with a fresh
snapshot and matching delivery and response IDs. The worker converts the
reply to `PageAdmissionRefusal`, where `state` is null only for expiry. The
worker and isolated content script each check the ID, provider and method
against the original request. A stale epoch triggers a fresh configuration read.

The website receives only the provider response. The first attempt returns
the native error. If an earlier attempt lost its acknowledgement, a refusal
applies only to the retry and the page receives an unknown submission status.
Stored transaction results retain their original outcome.

## Caller context

The codecs check structure. Browser ingress constructs one immutable transport context from extension sender metadata before asynchronous work. Content-to-worker requests do not supply host, origin, or privacy assertions. Native messages carry a flat `__bwContext` with a source (`site`, `popup`, or `worker`), explicit privacy, and site/document metadata for site requests. The flat metadata does not add nesting around the existing domain payload. Each content script creates a random `documentSession` in its isolated world and includes it in content-to-worker messages. It survives same-document reinjection, provider resets, SPA navigation, and BFCache restoration, but never appears in page messages or browser storage. Native admission stores a digest binding the site, that session, browser-supplied tab and frame IDs, and the optional `documentId`. The raw document identity stays in the transport context. Polling, acknowledgement, admission replay, and approval focusing require the original document owner; missing browser document IDs are supported only when consistently absent. Permissions remain origin-scoped. Native ingress snapshots the original Foundation tree, extracts and validates context once, and adds the OS-provided Safari profile identifier. Source/command restrictions and site/payload consistency are checked before dispatch; native authority revisions, response correlation, ownership, deadlines, account selection, and transaction validity retain their existing checks. Unknown or malformed privacy metadata blocks wallet operations without lookup fallbacks; explicit private evidence takes precedence. The authenticated popup may assert its browser-derived privacy in popup-only runtime messages. Popup-selected tabs and retained requests are operation targets, not caller identities, and worker recovery does not depend on an active tab. Native code trusts these validated extension assertions about sites; the context is not independent OS attestation of webpage origins and does not protect against a compromised extension.

External RPC data, transaction parameters, and typed-data contents retain their own validators. Native-only approval mutations, approved account descriptors, profile identities, and execution permits are not wire fields.

## Message boundaries

| Recipient | Data |
| --- | --- |
| Inpage provider | Public addresses, Ethereum chain, revisions and the result or error for the requested operation |
| Isolated content script | Internal configuration including authority context and nonce epoch, plus the original document session |
| Popup queue | Pending count, current review status, at most one pending reference and separate completion references |
| Popup review | Current page of display data and account indices tied to a specific review token |
| Worker recovery | Active, deferred and notification flags, completed origins and manual switch references |
| Native authority | Validated method inputs, permission bindings, execution state and recovery evidence |

The content script builds `PublicConfiguration` from an explicit field list for
both normal replies and provider replacement. The worker answers idle popup
queries with addresses or an error. It keeps the handle it needs to present a
macOS toolbar approval and sends only acceptance or an error to mobile callers.

For a pending Mac toolbar switch the worker sends `showApproval` only while
the clicked tab is still current. Native admission leaves presentation to
that command. A later click can refocus the same request. Completed switches
keep their separate completion and focus handling.

A popup can send the current ID and token to `getPendingRequests`. If it
still owns a pending review, the reply sets `currentReviewPending` and omits
`currentRequest`. Otherwise the first pending item, if any, supplies the site
identity for the next review. Only `selectedAccounts` carries account selections.
Network and cluster selection flags are independent.

While showing an account, message or network-addition review, the popup checks
the current ID and token against the queue every 15 seconds and when a new
request arrives. Notifications received during a review read or page change
trigger one immediate check when the review resumes. Transaction reviews
check the queue on notifications and after 15 seconds at the next state
refresh. Queue checks preserve the next transaction refresh deadline. If
that deadline passes during a check, the popup refreshes the transaction
before handling further queue notifications. A pending reply updates the
queue count without replacing the review or its selections. An inconclusive
reply leaves them unchanged. When the request leaves the queue, the popup
collects completed responses and advances to the next request.

The generator checks that `WORKFLOW_POLICY.approvalFields` covers every
provider method. The isolated script and native code use that same field
list before transport and fingerprinting. `solanaSendOptionKeys` limits
nested send options to the settings consumed by the native parser.

For Ethereum transactions both sides select supported fields and nested
access list values. Equivalent `input` and `data` values become one byte
sequence. Conflicting values and unsupported instructions fail before
storage. The wallet selects the nonce unless the user edits it. A chain
proposal retains the reviewed currency and first usable HTTPS endpoint,
falling back to the first usable HTTP endpoint. An existing saved network
keeps its override. Reviewers decode common contract calls locally and show
raw data for unfamiliar calls. No selector lookup leaves the device.

`personal_ecRecover` uses the native admission limits and sender checks but
returns the recovered address or an error directly. Its message and signature
never enter the approval profile. This operation requires neither signing
access nor an approval token.

Solana connect keeps the validated trust flag. Message signing
captures the message bytes and encoding before invoking a caller's
`toJSON`. The provider reads the display preference from the returned
options, including a serializer that updates its own options and returns
`this`. Nested display serializers receive the key `display`. The provider
does not enumerate unrelated signing options. The outer request owns the ID and
method. Manual switches use an empty body. RPC, transaction, chain definition
and typed data values keep their own validation rules.

## Provider installation

Safari runs the packaged `inpage.js` in the page's `MAIN` world at
`document_start`. The isolated content script keeps extension access and the
private document session. Neither script inserts a script element into the page.

Either script can start first. The isolated script sends `big-wallet:query-provider`
at startup. The page announces `big-wallet:provider-ready` when its listener
starts and whenever it receives a query. The announcement carries the last
installed public serial, starting at zero. A new isolated script on an open
page uses a higher serial and a fresh random token for its first installation.
The page continues to reject reused and older serials. The cancelable
`big-wallet:install-provider` event carries only the public provider generation.
The page listener calls `preventDefault()` after installing both providers so
the isolated script can start configuration delivery. Replacements use the
same listener with a fresh generation. Page scripts can observe and send these
events, so they confer no authority to use a wallet.

## Provider objects

Inpage providers support ordinary SDK objects, inherited getters and serializers, listener reentry, and request snapshots that remain stable after caller mutation. Admission snapshots preserve native JSON semantics and call caller serializers only during normalization. Detached snapshots shadow inherited `toJSON` methods so later changes to prototype `toJSON` methods cannot rewrite already-normalized payloads.

Solana connect preserves a boolean `onlyIfTrusted` supplied by a class getter,
a non-enumerable option or a custom prototype with a null parent. It ignores
defaults on `Object.prototype` and identifies data properties using only
the descriptor's own fields. The provider reads and validates the raw
option before serialization and reuses that value when JSON enumerates the
getter. Only booleans and `undefined` are accepted. Invalid or conflicting
options are rejected before dispatch so a silent reconnect cannot turn into
an interactive approval.

For each Wallet Standard `signAndSendTransaction` input, the provider reads
and validates the chain once and copies the transaction bytes before
serializing the send options. The serialized options must be an object.
The validated chain supplies the suggested cluster.

Solana object APIs support ordinary web3.js-compatible legacy and versioned transactions, including versioned transactions containing legacy messages and the SDK's built-in getters. Signing captures the message bytes and resulting signature array before waiting for approval, compares each current message once when a response arrives, and validates the complete batch before applying any returned wallet signature. A changed message, replaced signature array, invalid signature, unavailable signer, read-only signature slot, or overlapping batch output rejects the operation. Successful calls return the original transaction objects and preserve their captured signature arrays and unrelated cosignatures. For `signAndSendTransaction`, `transaction` accepts a legacy or versioned SDK transaction object, serialized transaction bytes, or their Base58 encoding. SDK transactions are serialized once; a serializer error or invalid result rejects the request without retrying or falling back to message-only broadcasting. Supply `message` as serialized message bytes (such as `tx.message.serialize()` for a versioned transaction) or their Base58 encoding. If both are supplied, the message bytes must match the transaction's message. Message-only broadcasts require the wallet to be the sole signer. For transactions requiring multiple signatures, supply a serialized transaction with the other signers' signatures. Signing and broadcasting enforce the 1,232-byte wire limit including all required signatures. The provider rejects encoded inputs longer than 1,683 characters before decoding. Custom Proxies, reentrant serializers, and signature getters or setters are outside this contract; descriptor reconstruction and recovery from side effects during signature writes are not guaranteed. Native authorization and committed-result handling remain authoritative.

Wire boundaries reject malformed data, accessors, cycles, and failing proxy traps before passing detached records to internal handlers. Private runtime collections and generated payload containers use ordinary JavaScript operations. Arbitrary replacement of global constructors, collection methods, array-index accessors, or reflection functions is outside the supported behavior; the provider does not guarantee recovery from that interference. Inexpensive captured JSON and reflection functions, null-prototype data records, and the snapshot `toJSON` protection remain useful safeguards, not a security boundary within the page's JavaScript realm. Native authorization, origin checks, and approval validation remain authoritative.

Internal transport currentness checks only read installation state; they do not invoke callbacks, mutate provider state, or throw. Transport replies arrive asynchronously through the browser message bridge. Tests for these internal hooks preserve that contract; reentry coverage belongs at caller-controlled inputs and public event listeners.

## RPC forwarding

The worker takes one immutable snapshot of each native RPC reply. It reuses
the result or error data when building the page reply, checks the error code
against `ErrorCode`, and freezes the new envelope. Both contracts give the
payload the same nesting budget.

Legacy Ethereum `send(method, params)` returns a promise and snapshots its
parameters just like `request({method, params})`. With a callback as the
second argument, `send` uses the `sendAsync` response format.

`RPC_POLICY.knownReadMethods` is the shared exact-name list for native unauthorized-response replay and browser bootstrap chain handling. Forwarded calls preserve an observed native chain. Before the first native configuration, only listed reads may adopt that configuration's chain when the provider copied an unconfigured predecessor; all other forwarded methods retain the copied chain and reject a mismatch. A fresh installation with no copied chain adopts its first native chain for every method. Unknown vendor names remain forwardable after configuration and are never classified by a name prefix.

Ethereum `eth_sign` is unsupported and returns error `4200` without opening an approval. Use `personal_sign` or typed-data signing; there is no raw-signing opt-in or automatic conversion.

For `personal_sign` the optional second parameter selects the signer. Typed-data signing takes the signer first. The provider checks the supplied address against the selected account after loading the native configuration. A malformed address returns `-32602` and an unauthorized account returns `4100` before opening an approval.

Public Ethereum RPC forwarding validates and reconstructs each request in native code. Unknown vendor methods, simulations, traces, raw transaction broadcasts, and user operations remain available. The forwarding path rejects wallet-owned methods and known node administration, account management, development-node control, and debug mutation/file operations. Normal provider methods still use their existing local or approval paths. Legacy `sendAsync` batches dispatch individual calls and return results and errors in caller order. Each explicit JSON-RPC 2.0 batch item must supply an array or object if it includes `params`. Explicit JSON-RPC 2.0 notifications (valid requests with an omitted or `undefined` JavaScript `id`) are dispatched and omitted from the response. A batch containing only notifications completes the callback with no response payload. A capacity error and its dispatch status apply only to the item carrying that error. Forwarding permission does not grant retry permission: unknown methods and submissions are never automatically replayed.

Exceptions while reading caller-owned batch request fields become invalid-request errors; exceptions while reading or serializing parameters become invalid-params errors. Decoded RPC failures retain their code, message, and data. Ethereum callers receive mutable copies of decoded error data. Locally generated queue errors reach callers without invoking page serializers.

RPC forwarding has separate capacity from approvals and transaction execution. Limits are 4 MiB per request, 16 MiB per response, 65,536 JSON tokens (values and object keys) per request or response checked before parsing, four active calls per Safari profile/origin and eight per native extension process, and 64/128 outstanding calls respectively. The 16 MiB retained-request budget counts input bodies plus canonical output capacity reserved before allocation; buffered response bodies are capped at 32 MiB per process. Queued requests wait at most 30 seconds; the full native operation has a 170-second monotonic deadline, including authorization recovery. Responses stream under the byte budget. Cancellation stops network work, and timed-out work keeps its slot until it actually exits. Limits return `-32005`; transport/deadline failures return `-32603`, with `error.data.reason` and `error.data.dispatched`. A failure after dispatch does not establish that a submission was rejected by the endpoint.

## Account snapshots and response delivery

Each popup review has its own [state machine](../Resources/popup_review.js).
`transition` takes the current model, an event, the monotonic time and the
queue revision. The model holds one current operation. Timers and replies
carry the operation that started them, so replacing it makes late events
inert. [The popup controller](../Resources/popup.js) runs the operation when
its identity changes and renders the resulting review. The queue controller
retires the review before displaying another request. See the
[event sequence tests](../Tests/popup_review.test.mjs) for examples.

The same decision controls the primary button and whether the state machine
can send `approveRequest`. The state machine builds the payload from the
current account, network and cluster choices.

If the popup times out waiting for `approveRequest`, it reads
`getApprovalState` with the same request ID and token. A pending approval
resumes polling. The popup never resends the decision automatically.

When a transaction edit is stale or invalid, the popup keeps the user's
edits and refreshes each untouched fee or nonce field from the latest
review. The user must press Apply again. A change of fee model or loss of
editing access discards the draft.

If the request, review token, action, or approval choices change while a user
holds a decision button, the popup ignores the release and waits for a new
press. This includes switching accounts, disconnecting, and choosing an
Ethereum network or Solana cluster, even if the original choice is restored.
The popup tracks incomplete choices too, so changing accounts before picking
a network cancels a held rejection.
Balance and name updates that preserve the decision allow the press to finish.
Each pointer and the keyboard have independent presses. The popup checks the
release coordinates even when pointer capture directs the event to the pressed
button. Canceling a touch or releasing outside a button leaves other presses
intact. The popup matches signed pointer IDs exactly, even when Safari labels
a touch click as a mouse click. If the ID is missing or `-1`, a physical
click must land on the button and match exactly one release, taking the
pointer type into account when available.
Releasing Space requires a matching press with uninterrupted focus
on that button. Enter and direct accessibility clicks can activate the current
decision independently of a held Space or an unfinished pointer press.

Catalog-backed review reads await the metadata service's background name refresh before returning the review. Concurrent requests share the pending read; wallet changes and name notifications arriving during that read queue one more pass. A failed read preserves cached names and can be retried by the next request. Ordinary name reads do not scan Keychain or clean up deleted-wallet names. Account selection and message reviews need no extra name-refresh request. Transaction reviews use their existing refresh loop.

The popup pages accounts and networks independently, with at most 32 accounts and 64 networks per response. The account picker, message review and transaction review show the full address on a line that wraps. When the label matches the full address, the popup displays and announces it once. Network labels are limited to 256 Unicode scalars for display. Stored names remain unchanged. The popup preserves account and network choices while paging within the same review. A network-catalog revision invalidates off-page choices when the catalog changes. A replacement review token clears account choices and requires a new account selection. When an empty selection is allowed, the primary button explicitly offers Disconnect, including when no accounts remain available.

Each document loads a native snapshot before exposing accounts, then serves account and chain reads from memory. Explicit connection and signing requests still consult native authority. Cross-tab notifications contain only invalidation hints, and receiving documents fetch their own snapshots. Old browser connection storage is ignored; upgrading requires sites to reconnect but does not remove wallets or custom networks.

The worker maintains a fixed one-minute recovery alarm in normal browsing, including when the queue is empty. Recovery refreshes the advisory badge from the native queue and terminal poll results. Popup badge messages request an authoritative refresh; overlapping refreshes coalesce. Unavailable or malformed discovery preserves the previous badge. The badge can lag queue changes until the next successful recovery pass, including after a timeout or worker restart. This keeps polling independent of badge freshness and trades more idle polling for a single recovery cadence.

The worker calls `getRecoveryRequests` once per pass. If requests are active,
`maintainProfile` performs housekeeping once for the profile using ordinary
capacity. On macOS it checks ownership of executing requests without opening
the helper. A failed maintenance call leaves the previous discovery usable.
The worker acknowledges completed manual switches independently of
configuration notifications. Notification delivery and response delivery
can finish in either order.

A configuration change and its notification are written to the same native
profile in one transaction. Changes for a site coalesce under a new UUID.
When discovery reports `hasNotifications`, the worker calls
`takeConfigurationNotifications` in batches of 16 up to the 512-site
queue limit. Each call carries the same random `cycleToken` for that
recovery. The store records an attempt before returning a change and
skips changes already attempted in that cycle. Worker startup covers
an alarm already due when the worker started. Other alarms join any
ongoing recovery and wait for its follow-up work. Startup and alarms
include retries. Other refreshes take only new changes.

Local file grants are keyed by a profile-specific identifier derived from
the exact file URL without its query or fragment. They survive reloads at
the same path. The outbox coalesces these changes under `local-files`, a
refresh hint only. Each normal file tab reads its own configuration and the
worker acknowledges the hint after every matching tab has refreshed. A
reply still belongs exclusively to the document that made the request.

One tab query covers all batches and any completed sites with waiting
documents. The worker skips noncanonical keys in discovery and notification
replies without redirecting them or losing valid neighbors. A
`responsesReady` message only wakes pending polls. A
`configurationInvalidated` message refreshes the site's snapshot and
can carry the same wakeup in one call. Uncollected responses cannot
extend the configuration retry budget.

The worker sends hints to all matching normal tabs immediately. Tabs share
one second to confirm with `true` after applying a fresh native read. If a
read was already underway, the tab waits for the follow-up read. A failed
tab query leaves the changes unconfirmed. A missing or failed confirmation
leaves only that site's change unconfirmed. With no matching tabs, the next
document boot reads the latest configuration directly.

The worker dispatches up to three site configuration reads at once. Up to
512 reads can wait for a slot. Waiting and reading share the document's
five-second deadline. Expired queued reads never dispatch. After dispatch,
the worker holds the slot until the native reply arrives or ten seconds
elapse, so a lost reply cannot block the queue indefinitely. Late replies
cannot change the result sent to the document. Popup and toolbar actions
bypass this queue.
The worker reports successful tokens in groups of up to 16 with
`acknowledgeConfigurationNotifications`.
It retries an ambiguous acknowledgement once without sending to tabs again.
Two acknowledgement timeouts across the entire pass stop further batches
until a later recovery.
Late acknowledgements cannot clear a newer change. Browser storage holds
neither site notifications nor retry counters.

Only a site request bound to the original document can use `pollResponse`.
A passive poll for an ordinary pending request reads one profile snapshot
without writing or synchronizing it. For a pending Ethereum transfer, the
poller also checks the nonce journal. Recovery can reread the profile and
persist the submission outcome.
Ready replies use the same locked snapshot to check the owner, reconcile
permissions and package the response. Native code checks again following
asynchronous Mac helper work. Explicit configuration reads supply the
Ethereum nonce epoch. An ordinary reply can update permissions without
issuing a new stamp.
The worker relays the reply to that document. Manual switch handling uses
`confirmResponse` to check readiness and `acknowledgeResponse` to mark it seen.

The normal popup sends `applyCompletedResponses` through the worker with one
to 16 distinct request tokens, each paired with its request ID and configuration
key. Native code recovers the OS-selected profile once under the store lock,
checks each identity and receipt expiry, and publishes new acknowledgements
together. A replay with only previously acknowledged results synchronizes the
profile without rewriting it. A failed publication or synchronization fails
the batch. The reply contains the batch ID and an ordered list of tokens with
`applied`, `missing`, `pending` or `unavailable` status. It contains no signatures,
terminal errors or account snapshots.

Both browser hops check the reply ID, count and token order. For applied items
the worker queries tabs once and sends one `responsesReady` hint per matching
normal tab. This also wakes a document waiting for a signature that changed
no configuration. Popup progress does not wait for tab discovery or delivery.

The popup handles each completion token at most once per refresh. When
acknowledgement is busy, it can present a pending review from a fresh
queue read. With only unresolved completions, the popup retries twice
before offering manual refresh. A tab failure cannot block queue progress.

`acknowledgeResponse` marks a queue item as seen. The original document can
still retry a lost reply. After posting a validated ordinary reply, its
isolated script sends `releaseResponse` in the background. The worker retries
a lost release reply once with the same token. A short-lived marker allows
duplicate receipts without reviving the response. A new document cannot collect an old result, even at the same URL.
Manual switch handling and transaction broadcast recovery have separate
retention rules.

Native authority owns permission changes, revocation, approval, and durable completion;
see the [runtime guide](../../Packages/WalletRuntime/README.md#site-permissions-and-revocation).

## Differential fuzzing

Run these commands from the host repository root. The extended profile adds
three fixed 20,000-case seeds. For each exported wire failure the host prints
a replay command with the host path to `replay.json` and the original VM settings.

```sh
Scripts/test_vm.sh run all --stage fuzz
Scripts/test_vm.sh run extended --stage fuzz
Scripts/test_vm.sh run all --stage fuzz --wire-fuzz-replay /path/to/replay.json
```

The low-level runner requires a verified guest session before compiling or
running the Swift oracle. Inside that session it accepts these options.

```sh
node Scripts/fuzz_wire_protocol.mjs
node Scripts/fuzz_wire_protocol.mjs --seed 42 --iterations 20000
node Scripts/fuzz_wire_protocol.mjs --iterations 0
node Scripts/fuzz_wire_protocol.mjs --replay /path/to/replay.json
```

Inside the guest, `npm run test:protocol-fuzz` in
`Safari Shared/Inpage Provider` runs the same
bounded check. The VM's `all` profile includes it. Ordinary `npm test` runs the
corpus and harness tests without requiring Swift.

The runner compiles the actual generated Swift codec with `Scripts/ProtocolFuzzOracle.swift` into a temporary standalone executable. It does not build or launch the wallet, access wallet data, or change DerivedData. Both codecs receive the same serialized candidate. It compares acceptance and decoded snapshots across native value and raw-data entry points, and checks JavaScript `decode`, `build`, and snapshot revalidation. Contract inventories and independently labeled positive/negative fixtures prevent an all-reject or all-accept implementation from appearing correct.

Snapshot comparisons treat signed zero consistently across serializers while retaining other numeric differences. Parser differences are diagnostic when both codecs reject; they do not cause a failure on their own.

Every run includes all independent contract fixtures and boundary mutations, followed by 5,000 random cases by default. `--iterations` controls only the random cases and is capped at 100,000 to bound corpus memory; zero retains the fixtures and boundaries. The unsigned 32-bit `--seed` defaults to `12648430`. Mutations cover missing/null/extra fields, prototype-named keys, numeric limits, token formats, UTF-16 string lengths, array limits, and nested container budgets. Random cases combine schema-generated values with mutations of valid fixtures. Generated candidates use finite JSON numbers and well-formed Unicode; replay accepts verbatim JSON text for additional parser cases. This tests codec behavior, not browser sender authorization or approval state transitions.

On the first discrepancy the command exits nonzero after attempting up to 200 reductions. It rechecks the reduction, falls back to the original case if the reduction fails or no longer reproduces, and records whether the discrepancy reproduced. `--no-minimize` disables reduction. The runner writes the original input, reduced input, seed and both outcomes to `failure.json`. A separate `replay.json` contains the failing case as a one-element array, keeping the diagnostics outside the host's 16 MiB replay limit. Use `--failure-dir /path/to/artifacts` to retain artifacts outside the default temporary directory.

Replay accepts either a full report within the limit or an array of cases such as `[{ "type": "RPCResponse", "json": "...", "expectedValid": true }]`. It runs only the supplied cases. Oracle crashes, invalid replies and timeouts fail the run. `--timeout-ms` bounds each oracle exchange and shutdown (default 10 seconds).

### Unicode-key regression

The initial default-seed run exposed distinct keys such as `é` and `e\u0301` being preserved by JavaScript but merged by Swift dictionary conversion. Both validators accepted the original input, so acceptance-only testing missed the content change. Both codecs now reject these ambiguous objects; ordinary non-NFC keys remain supported. The captured, minimized Solana request is retained as an expected-rejection regression and replayed in every generated run. Shared fixtures also cover NFC/NFD, Hangul, and Kelvin-sign collisions and exact field names.

Replay the retained Unicode-key, numeric comparison, and deep-input regressions from the host.

```sh
Scripts/test_vm.sh run all --stage fuzz --wire-fuzz-replay 'Safari Shared/Tests/fixtures/protocol_fuzz_regressions.json'
```

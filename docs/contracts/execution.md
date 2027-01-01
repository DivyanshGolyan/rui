# Tools, execution, and recovery

Code and tests own tools, execution and recovery; this file keeps only decisions, platform facts and rules no check enforces yet.

### Model output, tools and permission

#### Accepting an answer or tool calls

The `partial_answer` item shape follows a [pinned first-party Codex SSE fixture](https://github.com/openai/codex/blob/970111f6cb62cc02fe36a82ea7d71b37a2889c97/codex-rs/codex-api/src/sse/responses.rs#L759-L798), a synthetic fixture and not a live capture.
An empty answer without Tool Calls completes the Turn only when no queued input remains.
Actions have no Step or group entity.

**Background.** Background receipts say polling is pointless because models polled a running Action in 71% of 1,132 `read_action` calls on 2026-11-24 (Divyansh, 2026-11-25).
No model intent or per-tool option selects backgrounding.
MCP calls are unordered against each other, limited by shared Active Capacity credits; a model that needs order makes the second call after the first returns (Divyansh, 2026-11-19, #1913).

**Published values.** Ordinary stdout and stderr are not publications.
A recurring timer is a live Host Action, not a durable schedule. No timer is automatically re-armed after restart.

**Stopping one Action.** Selection acknowledges durable intent, not runner cleanup.

**Labels.** Function tools say `"strict": false` explicitly because an omitted field lets the provider make the schema strict.
The provider does not check a call against its schema; Rui does.

#### Authorizing exact actions

The **Tool Catalog** holds definitions, schemas and result contracts, never execution authority.
A model known not to accept images omits `read_image` from a fresh Session.
`read_image` requires an absolute Host path of at most 4096 UTF-8 bytes. Rui rejects relative paths before requesting permission or opening a file.
The Host never supplies a tools list (D104), and existing Sessions keep their saved sets.
The agent's Bash starts from the caller's client environment, installed as the task commits.
`search_sessions` searches public Activity in the current Store. An agent can pass a hit’s Session ID, position and ordinal to `read_transcript` for the full entry. See [Search Session history](inspection.md#search-session-history).

`watch_github` accepts either a local `describe` query or a subscription with a GitHub.com URL.
Each Action owns its observations and retry schedule. Independent Actions can observe the same resource.
A matching event signals a change. Query GitHub to check current state or merge readiness.
A pattern matches when all its fields match. A list of scalar alternatives accepts any listed value.
Delivery filters apply before text truncation. The final resolution identifies natural termination or an `until` match.
A missing item in an account-visible list can reflect a change in visibility. A failed request alone cannot prove deletion.
PR watches follow the latest head and report only workflow runs Rui can attribute to that PR.

Retiring a built-in tool does not grant another tool to existing Sessions. Past calls keep their original names and arguments.
Unstarted Actions for a retired tool settle with `This tool was removed.` without running, including those awaiting approval.
The Host does not repeat interrupted watches. Recovery marks their outcome indeterminate.
Existing Sessions need an explicit grant for `watch_github` if their saved set only included `watch_github_pr`.

Permission Mode persists per Session across client disconnect, Host restart and reuse until explicitly changed.
Server access never implies bypass.

In `ask` mode the Host admits Actions in the order the source Session saved their proposals, including background work.
All viewers share that order.
Only the first Action still awaiting admission can take a decision, and only if it needs one.
A forwarded request names the same Action in the source Session.
Rui checks for replay of the original key before evaluating a fresh decision.
A fresh decision for a later or resolved Action returns `action_not_pending`.

Deny settles just that Action.
Allow once permits preparation.
Reserving a worker or recording an Attempt does not count as handoff.
Later decisions and automatic calls wait until the tool accepts the invocation or the Action settles.
For example, an app accepts a call when its claim commits.
Opening an MCP connection alone does not deliver a call.
An independent call can then finish first.
A call that needs a result must wait for it.
If delivery is uncertain, Rui resolves custody before advancing and never repeats an unsafe effect on that evidence.
Reoffering an explicitly replay-safe app call does not reopen its permission decision.

During this wait a direct edit to allowed tools, loaded tools, app tools or permission mode returns HTTP 503 with `tool_configuration_busy`.
Rui neither applies the edit nor queues it.
Stop and interruption remain available, and other Sessions can proceed.

An authorized Bash command runs as the user with the user's files, network and credentials; the authorization protocol is not a sandbox.

#### Exact Edit

Edit is unimplemented and absent from the Tool Catalog and configuration; the contract below is for a future tool.

`edit` takes one existing-file path and a nonempty list of whole-line replacements (one-based, start-inclusive, end-exclusive, with expected text), all against the same input state.
Overlapping ranges are rejected; adjacent ones are allowed.
There is no search, fuzzy match, replace-all, multi-file batch, create, delete, rename, mode change or whole-file freshness guard, so an insertion checks position only; include adjacent context to demand freshness.
Replacement bytes are literal: CR stays exact and nothing is normalized.

The proposal is saved and shown after shape validation without reading the target, so the preview is proposed text; authorization binds exact path, ranges and text.
Reads and file creation belong to Bash, and there are no Git, repository or Workspace containment rules.

After Attempt admission, Edit opens the target without create or truncate, checks every expected slice while streaming the output into charged unlinked scratch, then copies it through the same handle and sets the final length.
Any failure before the copy leaves the target untouched; Edit never pretruncates or rename-replaces the inode.
A failed write, truncate or flush may have changed bytes, so Edit reports evidence or uncertainty, never rollback or false success.
A buffer still used by I/O is never released on cancellation.
Edit has no SQLite, credentials or retry policy, keeps no snapshot or backup, and leaves concurrent writers to the caller.
After custody loss it discards scratch and returns indeterminate without inspection, replay or repair.
Edit execution returns checked copyback, failure before mutation, or failure or uncertainty after mutation may have begun.

### Admitting an attempt

An **Attempt** is one admitted physical try of an Operation, identified by that Operation and a fresh ordinal; its admission records that execution may happen, not that it did.
**Execution Evidence** is what the local owner reports at terminal delivery: transient, not a saved Resolution, with no durable per-try history.
A ready call whose arguments a database team deleted (#2371) is never attempted, whatever its runner: it settles before launch as `spawn_failed` with a fixed text saying its arguments are gone, so the model reads why next to the `{}` it is shown, and no tool runs on arguments that were not the call's or that a person did not approve.
A private arguments row is damage, not a deletion, and fences when the runner reads it.

### Launching once and retaining cleanup ownership

There is no generic late-result arbiter.
Host infrastructure suppression may discard unlaunched work and keep cleanup custody, but creates no stop, interruption or Resolution.
Every later control or settlement rechecks its own canonical authority.

An MCP server that answers a call with a task takes custody of it: one commit records the task handle and backgrounds the Action, and the Host's custody ends there.
A server-held Action survives Host death, recovery skips it, and whichever Host runs polls it until its result, its time to live, a stop, a question or its server leaving the configuration settles it once; a stop or question settles first and then sends one best-effort cancel.

New task handles record a fingerprint of the server name and target. An HTTP target uses the URL, so renewing its credentials preserves the binding. A stdio target uses the command, arguments, working directory and configured environment.
On restart, a missing or changed target leaves the outcome indeterminate. The Host sends no poll or cancellation to a different target. Older handles identify the server by name alone.

### Effect interfaces and evidence

Effect modules own handles, bounded windows and charged scratch, never SQLite, permission or Attempt retry policy.
After commit, adapters materialize requests into unlinked scratch, and no transaction spans request construction, provider or process execution, target mutation or delivery.
Core reaches effects through private closed inputs and evidence; no public provider module or generic dispatch registry exists.
A codec is pinned per Session behind one value contract with no Host callbacks, file access or unstored state, so it can later run outside the Host's address space.
MCP image results follow the [MCP result contract](model-io.md#operations-and-frozen-requests).
The shell keeps every rule across items and events; the codec answers each event with one value and keeps a small stream state the shell stores.
Transport and tools cannot resend or relaunch an Operation behind core's retry accounting.
An `app` call waits in its Action's `app_wait_*` columns, holding no custody and no Active Capacity credit.
Its frozen record's `wait_ms` starts when the call becomes eligible for a claim, after authorization and any earlier required handoff.
An app claims the oldest ready call in its lane whose frozen record digest it serves; the first claim wins and writes the call's Attempt with the claimant's handle as its sender, so only that claimant's answer settles it.
A handle is the Host instance, the claimant line and the claim, so a closed line's claims, or every claim a Host start finds from another instance, end `indeterminate` as one range.
At its limit an unclaimed call settles `failed` and a claimed one `indeterminate`, each with text naming the stage and the limit; the Host rereads the next limit only after a transaction changes a wait.
A cut-off claim of a `safe` tool (replay defaults to `unsafe`) is instead offered again under the same call id, its wait started over, up to the tool's `restart_limit` restarts; one more cut-off settles it `failed`, and a stopped call is never offered again.
A claim that reaches its wait stays final whatever the replay.

### Validating and importing output

Sealing fixes extent and integrity, establishing stability, not protocol validity or publication authority.
One shared serial workspace parses sealed output, with no validation worker selected without measured need.
Items are ranges into the sealed source plus one sequential metadata file, never resident collections or per-item files.
There is no public content-publication operation or staged Content Reference; Content References exist only at commit.
Captures waiting for the workspace keep their custody without another payload queue, and interruption or rejection fences publication before cleanup.

### Commit boundaries and crash recovery

Only the committing owner publishes semantic consequences; Attempt admission hands one-shot launch authority, not canonical-state ownership, to the execution owner.
These rules cover process crashes; [Store durability](store.md#store-durability) states OS-crash and power-loss behavior, and a completed sync call promises nothing about storage hardware.
A policy-authorized replacement of an uncertain model Attempt may duplicate cost.
Stop completion follows its semantic obligations, not provider or billing termination.
Uncertainty alone requires neither User intervention nor Turn termination, and SQLite cannot transact external effects.

### Retries and timeouts

A string `error.code` wins over `error.type`, even an unrecognized one; a non-string code counts as absent.
A Turn saved before refusal and sign-in codes became neutral keeps its old code, which reads as an unknown failure with no trouble band or reset time, and the Store does not fence it.
Classification, retries and continuation never read the failure report.
Local admission and preparation time is not provider inactivity, but waiting for a connection or the peer's stream limit consumes it.
Provider timeout ends local waiting, not remote processing, and Host policies load at startup with no live reload.

### Bash lifecycle and capture

#### Preparing a command

A command is at most 122,880 bytes (120 KiB); a longer one settles before launch as `spawn_failed` and is never truncated or put in a file.
The bound stays under Linux's 128 KiB per-argument limit (NUL included) and leaves 8 KiB for path, environment and pointers.
Whether Bash execs the final command in place depends on the installed Bash and is never required.
Permission and capacity waits consume no Bash execution time.
`stdin` is ordinary private Action content, not a credential transport, and never reaches diagnostics.
The `timed_out` guidance changes neither deadline policy nor automatic-replay rules.

##### Bash environment

A creation with `parent`, like `start_agent`, snapshots the parent's Host-memory environment and installs it only after the real creation COMMIT and before the Store releases its lock (D169, D176, D178); replays and refusals install nothing.
The environment never enters the Store, logs or diagnostics.
The Store calls the intake back after a fresh Message commits and before it releases its lock, so the later admission wins and replays install nothing.
A `message_agent` delivery carries no environment, never displaces one and fills none.
Lock order is the Store lock, then the register's leaf mutex; execution takes only the register's, and the register neither allocates nor frees under it.
Failure to allocate the launch copy of the environment settles `spawn_failed` before launch.

#### Facts tracked independently

The anchored original process group is the cancellation scope; descendants that make another group or session are outside it.

#### Retiring the original process group

A group listing that misses a forking member only shortens the grace, and a failed listing keeps it ([#2085](https://github.com/DivyanshGolyan/rui/issues/2085)).

#### Finishing output capture

The finite tail stops an escaped productive writer from consuming scratch forever, but capture cutoff is not proof of retirement, and the original group remains the portable containment boundary.

Timeout and retry values live in the [resource table](resources.md#resources-storage-and-diagnostics).

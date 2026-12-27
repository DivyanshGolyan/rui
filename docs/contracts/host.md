# Host ownership and lifetime

Code and tests own the Host's behaviour; this file keeps only decisions, platform facts and rules no check enforces yet.

## Platforms and server lifetime

#### Platform capabilities

Support Linux x86-64, Linux ARM64 and macOS Apple Silicon through capabilities, not distribution allowlists.
Minimum OS, kernel and libc follow build and API requirements; an incompatible system is refused.
Platform-sensitive changes require the affected native checks on both supported systems before merge.
Optional cross-compilation of Linux ARM64 and Intel macOS is experimental and does not extend support.

Trust roots are read only when a peer's chain names one: a damaged root fails the first connection that needs it as `untrusted_peer`, while a missing store still fails startup (Divyansh, 2026-11-12).
A provider-free Host with an unusable proxy only disables models.dev discovery.
Stores live on local filesystems only: network or shared-mounted Stores are unsupported, and nothing detects them.
macOS enables fullfsync.
Credentials live in one Rui-owned file with no fallback to Codex CLI state or another backend.
That file is readable by same-user programs, including authorized Bash; credentials never enter semantic data, logs or child environments.
Known memory-backed scratch is incompatible with disk-first guarantees; unknown backing is a deployment assumption.
The C shim only observes children; lifecycle policy stays in Zig.
Process-group cleanup promises neither detached-descendant containment nor rollback.

#### Exclusive Store ownership

On SQLite, `rui host serve` takes the exclusive Store lock before recovery, stale-endpoint reclamation or dispatch.
On both engines, startup waits up to 2 s for a held Store lock before refusing with `store_locked`, because a Host that just died keeps it for a moment.
No Linux abstract sockets.
Clients never auto-start a Host or touch SQLite.
For this release the residual race is a previous-release Host that creates `rui.lock` after the ownership check, since it does not take the directory's lock; so a previous-release Host must not share a MySQL Store with a current Host.
Interface directories rely on OS temp cleaners deleting only regular files and old empty directories (macOS clean-tmps and tmp_cleaner; systemd-tmpfiles spares live sockets and, from v242, locked directories); a Host stalled between claim and bind for a cleaner's whole age fails with `EndpointLost`.

The `store` row owns a MySQL Store: open raises its `epoch`. Each Store lane (one connection) counts its own commits in its `store_lane` row, and every write transaction's one ownership check, sent right before its COMMIT, advances its lane's `commit_seq` only where that count and the `epoch`, read under a shared lock, match what this Host last saw, and otherwise stops the transaction before its COMMIT, also when the row is gone, so a Host that lost the Store saves nothing more. The shared lock makes a Host's open wait for every ownership check in flight while lanes never wait for each other. The same statement raises the lane's identity marks to what the transaction took; open reloads identities from the highest mark of any lane.
`GET_LOCK` only refuses a second Host on the same database early. Each lane holds its own lock, so a lane's reconnect proves that lane's earlier session ended before it reads the lane's count.
One MySQL server must be the one writer: multi-primary topologies, where `GET_LOCK` is local to a member, are unsupported.
Every message sets its own session settings and relies on none left by an earlier one.
Row counts are checked as results are read, and the server runs no check of its own besides the fence. A write whose wrong count is a refusal its caller handles never shares its message with COMMIT, so the refusal saves nothing. A write whose wrong count means a corrupt Store may share it; if COMMIT already ran, the Store fences and the save stands.
A failed post-commit survey read fences, and the commit stands. With more than one lane, a connection lost after the COMMIT answer instead reconnects when the lane's commit count proves the save, the rest of that message is dropped, and only that lane re-reads.
While the execution loop holds more than one Session's work, its Accesses can share a transaction across passes that keep finding work.
A group has 16 places. Saving a model response or a credential refresh claim uses one place. A pass that saves neither uses one place so other work cannot delay a commit indefinitely.
Each independent MySQL lane retains its own ordered inputs and answers until it proves the save. Action results and client writes can join without spending a response place. An observer waits for preceding writes to commit.
A lost transaction therefore loses at most 16 model responses. A launch's durability ticket waits for that transaction's COMMIT. No model request, tool launch or client reply happens before the facts it depends on commit.
While the execution loop runs, a lane that loses its connection reconnects and, when the owner row is unchanged, reads from its commit count whether its last COMMIT was saved. Saved work is answered; unsaved work is written again by that lane alone, and other lanes keep running. An owner row that moved fences. Outside the loop, such as while a Host opens, any lost connection fences and the next Host recovers from the Store.
MySQL DDL, backup and forward migration stay operator-owned.
The Store id survives a restore to a differently named database; restoring under another name means updating the saved selector.

Host information comes from Host memory and never touches SQLite; Current's `execution.custody_occupied` is the same count.
`started_at` is read once before execution starts and, like every Host time, orders nothing across clock changes.
A Host on another wire is never decoded by ordinary status: no per-wire decoder exists.
Lease and socket observations may race replacement, so they are not an ownership certificate and must not authorize effects.

#### Detached launch admission

Save Store or interface placement with `rui host set`, and pause the Host before changing it.
A foreground `host serve` reports no settings digest, and a same-build restart leaves it running as current.
The settings frame is checked against its composed size bound before directory creation or child launch.
A later upgrade deliberately makes a new admission from the then-current sources; a target without the private settings version leaves the old Host running, with no mutable-source fallback.
No launch record, registry, Host-info, Store or wire change carries the frame.
When `host start` meets a ready Host and settings were given, stderr says the running Host keeps its old settings.
A launcher still without readiness reports `host_starting`, a wait, never an internal fault; the migration wait has no deadline because the backup takes time proportional to Store size.
Diagnostics never authorize recovery, and a failed write disables further writes without affecting service.
Direct `host serve` with a closed stdout records failed startup rather than claiming ready.
The Host instance identity grants no PID or recovery authority.
No parallel shutdown registry exists: the intake and execution owners are the release proof.

#### Infrastructure shutdown

Infrastructure shutdown is a dispatch fence followed by cleanup, not a promise to let admitted model work finish, and it invents no user stops.
No second scheduler, shutdown registry or generic effect interface owns these transitions.
If the OS cannot establish effect retirement or reclamation, shutdown has no completion deadline: the Host stays in a low-frequency blocked drain with lease, storage and custody intact.
Forced termination loses custody without confirming cleanup; restart relies on committed uncertainty and owned-leftover cleanup, and remote effects and duplicate model cost remain possible.
Orphan tools may keep a bounded unlinked stdin file until exit; replacement Hosts cannot reclaim it, and no aggregate scratch bound spans dead-Host generations.

`rui host pause` affects all work in the Store and records no Session stop; its acknowledgement means a fence was requested, not that effects retired.
Pause adds no PID signal, force escalation, Session stop or separate shutdown authority.
The drain deadline counts awake time, so after a system sleep the CLI's wall-clock wait can end first and report `unconfirmed`.

Peer collaboration has no Rui-owned group lifecycle: operators compose ordinary Session stops or stop the entire Host.
Iterating Session stops is not an atomic group fence, and a stopped Session's address stays reusable.
Host shutdown preserves saved Sessions, history and pending input.
No fleet registry, paused-Session phase, mandatory Host per collaboration or cross-Host containment is added.

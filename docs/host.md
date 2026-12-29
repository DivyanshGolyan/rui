# Running the Host

The **Host** is the background process that runs work.
The **Store** is its private directory of saved state.

Commands pick a Store in this order: `--store`, your saved default, then `$HOME/.local/share/rui/store`.
`rui defaults configure --store PATH` saves that default for every directory and names it on stderr.
In scripts, pass `--store` so the destination never depends on saved defaults.

## Start and check the Host

```sh
rui host status
rui host start
```

Rui installs no OS service.
`rui` starts a Host when it needs one.
`host start` starts one explicitly, or connects to a running Host without changing its settings.
If an older managed Host owns the Store, the selected installed client can replace it and resume saved work after checking its identity and settings.
It prints where the diagnostic log is.

If startup times out, run `host status` and read the diagnostic log.
A timeout does not prove that the Host stopped.

### If the Host crashes

Each running terminal can make one automatic restart attempt.
It tries only when its check detects a new stop and confirms that no stop record exists.
A recorded stop request or an unreadable record prevents the attempt.
The terminal must still be watching the Session list or an open chat when the check returns.
A manual start or retry must be available.
The terminal skips the attempt while another start is queued or running, or while Upgrade controls the Host.

Requesting the start uses the one attempt even if no replacement becomes ready.
If startup fails or the Host crashes again, the terminal leaves recovery to you.
While [Upgrade](#upgrade-and-activation) controls the Host, follow its recovery instructions.
Otherwise, choose **start** or **retry** on the Host line when offered, or run `rui host start` for the same Store.

## Upgrade and activation

Run `rui --version` to see the selected build.
`rui upgrade --check` inspects the latest published stable release without installing it or starting a Host.
`rui upgrade` updates an eligible released managed installation under `~/.local` to that release.
It uses the same restart-all core as `rui host restart --all`: every running same-user Host it can safely activate is restarted, one at a time. The read-only check names the discovered Stores and Host count, including unsupported Hosts and their reasons.
`--store` selects the client context, not the restart scope. With an eligible installation and no running Hosts, Upgrade only installs; it starts no absent Store. Discovery runs again after publication to include Hosts started during preparation.
The Version row in the terminal's app settings starts the same run from the overview or with a conversation open, on the status row: it installs a found release at once, and Esc cancels until publishing starts.
After installing, it redraws in the new Rui and returns to the same place with unsent drafts intact.
Restart keeps the current Store even if saved defaults changed, and restores existing work without requiring fresh-session preferences or local sign-in.
That also resolves the old client's protocol/restart hold; a failed or unconfirmed Host activation still needs its recovery instructions.
The window stays on the old Rui only when its own Host was not updated or one of its requests is unfinished or unconfirmed, and says which; see the [Upgrade contract](contracts/store.md#store-format-and-upgrades).

A selected source build or managed build with unknown release identity is refused before installation.
The standalone release installer can deliberately convert it to a release.
An unmanaged, custom, or packaged destination belongs to its application or package manager.
Source and release installers run `rui host restart --all` after publishing.
You can run it again yourself:

```sh
rui host restart --all
```

`--all` is required; this command does not accept `--store` yet.
It discovers this user's running Hosts through private runtime sockets and same-user process hints, authenticates each resolved socket peer, and restarts eligible Hosts one at a time on the selected installed build, preserving saved work. Process hints are not stop authority; saved DIR placement finds nested MySQL and moved interfaces without a registry. Discovery can also identify older Hosts at the legacy flat socket and hand them over through the same authenticated activation path.
Each line names the Host directory (independently of its Store identity) and reports restarted, already current, left running with a reason, or failure with recovery instructions; a target build that cannot be resolved or checked fails before any stop, and the Host keeps running; a total follows.
Socket discovery retries transient connection refusal for up to 200 ms inside its observation deadline.
A standard SQLite Host serves from its private interface directory `/tmp/rui-<uid>/<hash>/`, which holds `rui.sock`; it holds an exclusive lock on that directory for its whole life, and no routing hint file exists.
For an unreachable socket, discovery drops it silently only when a fresh look finds its interface directory's lock free, and removes that dead endpoint.
A busy directory lock, a socket node Rui did not make, or a connected unreadable peer is reported as unconfirmed and counted as failed, with the socket path and recovery advice. The directory lock is liveness state, not activation authority.
It reclaims a current endpoint only when its interface directory's lock is free, and never infers absence from failed transport. Legacy flat sockets are read only and are never reclaimed by the new build.
No running Hosts prints `No running Hosts.` and starts nothing.
A newer Host is not downgraded; unsupported, application-owned and unconfirmed-ownership launches are left running with a reason.
Success requires readiness on DIR's socket, a different instance from the stopped Host, and the answering managed executable's target release version. A concurrent starter of that version may win; it need not be our child or the selected executable path. If only the target client can read the new wire, its public status is bracketed by authenticated peer generations and the result advises using that client; incompatible transport alone is never success.
A failed or unconfirmed restart returns an operational caller error; installer activation failures print a note without failing the completed install.
The selected build must report a verified release version; an unversioned source target cannot be activated by the existing lifecycle and is reported without stopping Hosts.

The Upgrade restart may interrupt work in all Sessions across every affected Store, not only the client's selected Store.
Installation and activation are reported separately.
Unsupported or application-owned Hosts remain running with an explained successful skip; when a check refused, the skip names that check and its cause. A failed or unconfirmed Host restart returns `host_restart_failed` (exit 6) after the installation receipt; the binary upgrade is not rolled back.
Automatic activation supports released and source managed `host serve` launches whose public settings can be preserved and whose executable reports a verified numeric version.
Unknown managed builds, foreign executables and hidden-option launches are not paused. For admission, capability and source replay before retirement, see the [detached launch contract](contracts/host.md#detached-launch-admission). Stdin documents/lifetime, relative paths and refused documents leave the Host running and count as failed (exit 6), rather than an unsupported successful skip.
This does not make a selected source installation eligible for `rui upgrade`; Upgrade still requires a selected managed release.
When that selection is released but its running Host came from a managed source build, the usual version comparison applies: a newer Host stays running without a downgrade; an equal or older Host can restart on the pinned release.
Check, start and status receive the same captured Host environment with cwd `/` and null stdin. Snapshots, normalized source buffers, environment copies and subprocess captures are kept only in memory and wiped after the operation.
Saved moved SQLite storage, explicit interfaces and MySQL use the shared starter. DIR is retained separately from wire Store identity; unsaved nondefault placement remains subject to the ordinary detached starter's discoverability rule.
After exact-instance stop, upgrade waits for the old process generation to retire (an unreaped zombie is retired) and its runtime/Store lease to retire before starting. A concurrent new owner is never stopped. Targets without `settings --check` also leave the old Host running.

A replacement Host calculates its [execution capacity](#capacity-and-file-limits) from its open-file limit. The capacity can change after a restart.
When restarting an older Host, the selected client drops `--set execution.activeCapacity=N`.
The private restart check also ignores a valid `activeCapacity` inside a `--set execution` object and keeps the other fields, including `paused`.
`host start`, `host serve`, `host set`, `host settings --check`, `host.json` and `--settings` documents still reject the retired field.

If an older `rui upgrade` installs the new build but the restart check refuses a fixed `execution.activeCapacity`, the old Host stays running.
When the refusal directs you to the selected client, run `~/.local/bin/rui host restart --all`.
This can interrupt work on every eligible Host.

Updates keep saved work and sign-in.
Retained earlier builds are not an unconditional rollback after a Store migration.
The target build's schema determines compatibility, not version punctuation.
At Host startup, Rui backs up and migrates supported SQLite formats.
MySQL schema changes are operator-owned.
The MySQL URL setting description is part of `openapi.json`. Its update changes the wire version for all Stores. Upgrade the Host and clients together and run `rui host restart --all` if your installer does not restart Hosts.
Per-connection model details change the wire version. Upgrade clients and Hosts together. Store format 179 keeps the old catalog rows, but cannot recover providers that the old format discarded. Until the next complete download, Rui uses the saved OpenAI entries and bundled models for other providers. A saved empty catalog stays empty. To go back to an older Store format you need a compatible backup, not just the old executable.
If target compatibility facts are unavailable, compatibility is unknown until startup validates it.
See [Store format and upgrades](contracts/store.md#store-format-and-upgrades) for the contract.

### Capacity and file limits

A Host runs as many executions at once as its open-file limit leaves room for, beside a fixed reserve for the Store, the listener, clients at full intake, and lines.
Executions past that count wait in the Store. The Host raises its soft open-file limit as far as the hard limit allows at start, so `ulimit -Hn` sets the ceiling.
If you pass `--set` or `--settings` while a Host is running, or another start wins the race to launch one, `host start` connects to that Host unchanged and says so on stderr.

A Host holds 32 live lines open at once by default.
`rui host start --set interface.lineCapacity=N` sets the count from 1 to 4096 and is kept the same way.
A background line (`X-Rui-Line-Use: background`) is refused with `line_capacity_exhausted` (HTTP 503) once the free slots are down to a quarter of the count, so the last quarter stays open for interactive lines.

`host status` reports the ceiling as `active_capacity`, the most executions the Host runs at once, the slots in use as `custody_occupied` (running work and cleanup that still holds a slot), and the Unix second the Host started as `started_at`.

The Host keeps room for clients even when all execution slots are busy. If the hard limit cannot also accommodate one execution, startup fails and names the limit to raise.
Adding or replacing an MCP server can lower `active_capacity`. The Host only gives up free slots. A replacement keeps the old server's resources until its last call finishes and the old connection closes. If there is not enough room, the Host refuses the edit rather than interrupting a call.

### Recover a stalled update

If an older Rui cannot download its update because DNS resolution stalls, it needs an initial installer download to receive the fix.
This recovery path requires a published installer with IPv4 fallback for its archive download.
Run this command as the same user who installed Rui.
The installer preserves Stores, credentials and earlier builds, and attempts to restart all running Hosts belonging to that user on the selected version.
Save or finish work before proceeding.

```sh
(
  set -eu
  installer=$(mktemp)
  trap 'rm -f "$installer"' EXIT
  curl --disable --ipv4 -fsSL --connect-timeout 10 --max-time 300 https://ruicode.com/install -o "$installer"
  sh "$installer"
)
```

This recovery command downloads the current installer over IPv4 without changing your curl configuration or system DNS.
The installer verifies the archive's SHA-256 digest and version before publishing it.

## Recover a fenced Host

When `rui host status` reports `fenced`, the Host still owns the Store and blocks new work.
The `phase` and `detail` fields identify the first retained cleanup failure, even if the diagnostic log could not be written.
For `Disk full (ENOSPC)`, free space on the volume that holds the Store. Leave Rui's scratch files in place.
An `ftruncate` error names the original scratch path of an already unlinked input file.

The Host retries cleanup but stays fenced because another failure may also require recovery.
Run `rui host pause` for that Store. Wait for `retirement` to say `confirmed` or `rui host status` to report `unavailable` before running `rui host start`.
If retirement is unconfirmed, the Host may still be waiting for cleanup. Retry a pause only with the original `--instance` printed by the command.
Inspect saved requests before resubmitting work.

## Pause the Host

`host pause` shuts the Host down and interrupts all work in the selected Store:

```sh
rui host pause
```

Paused work is not cancelled.
When a Host starts again, including the one the next `rui` starts, each Session picks up where its saved work left off.
A Bash command cut off by the pause is never run again automatically.
To end work for good, stop its Session with `rui session stop --session ID` or Ctrl-X in the overview.
To stop every Session that Ctrl-X could stop, run `rui session stop --all`.
It needs a running Host, so to cancel the work of a paused Host, start it with `rui host start` and run `rui session stop --all` right away; work resumes in between.
Each stop is its own saved request with its own reply line, so a lost reply is recovered with `rui request recover`, as for a single stop.

To let running work finish first, add `--drain`:

```sh
rui host pause --drain
```

The Host holds every new turn and stops once the work it can carry on by itself has ended: running model calls, tools and background actions.
Work that waits on you, such as an approval, does not keep it running.
It stops after 300 seconds at the latest, or after `--drain-seconds N` (1 to 86400).
The result line adds `"drain"`: `finished` when the work ended, `deadline` when the bound cut it off, `superseded` when a plain pause came first, or `unconfirmed`.
Asking again can only bring the stop earlier.

An acknowledgment means Rui accepted the shutdown request.
Cleanup can still be running.
If the reply is lost, run the retry command that Rui printed.
It targets the same Host, so it cannot stop a replacement.

## Save Host settings

```sh
rui host set --store PATH execution.backgroundAfterMs 8000
rui host settings --store PATH
rui host unset --store PATH execution.backgroundAfterMs
rui host settings --paths
rui host settings --store PATH --check
rui host settings --store PATH --edit
```

Settings are saved sparsely in `PATH/host.json`, privately and atomically.
`--edit` opens a private copy in `$VISUAL`, `$EDITOR` or `vi`, in that order. Use a command that waits, such as `code --wait`. Rui saves valid changes only if the original file is unchanged.
The settings document sets a new Host: `host_start` reads and composes its sources for bare `rui`, `rui host start` and `rui host serve`. Every client can inspect available leaves with `rui host settings --paths`, save them with `rui host set`, and check admission with `rui host settings --check`.
The order is defaults, saved settings, `--settings FILE|-`, then repeatable `--set PATH=VALUE` assignments in order.
For `rui host serve`, `--paused true` holds new Turns from launch. `--paused false` allows them to start.
This choice overrides saved and supplied settings for this launch. A conflicting `--set` assignment makes startup fail, even if it sets the value inside an object or reads it from a file.
Omit `--paused` to use the normal settings order.
Use `rui host set --store PATH SETTING @FILE` to read a JSON value from a file.
`settings` fills in defaults and shows secret sources, not secret bytes; saved literal secrets are refused.
`unset` removes the saved assignment, restoring its default when no later source overrides it.
`rui host set providers.NAME...`, or `unset providers.NAME` of a provider it serves automatically, on a Host with no saved `providers` first saves the providers it would serve automatically now, so it changes only that provider; the saved set is then exact, and a later sign-in or key is not added automatically. `--set` on `host start` still names the exact set for that start.

Credential-location defaults for client and Host share `src/credential_location.zig`: `RUI_OPENAI_KEY_FILE`, `RUI_CODEX_CREDENTIAL_FILE` and `RUI_CHATGPT_CREDENTIAL_FILE` select absolute paths, and a named connection's `RUI_<NAME>_KEY_FILE` or `RUI_<NAME>_CREDENTIAL_FILE` selects its own; a provider credential leaf overrides its default. Without a variable, the default is under `~/.config/rui/`.

Fixture identity derives from the loopback endpoint and transport trust. The `providers.chatgpt.tokenEndpoint` leaf supplies the loopback token URL required for an authenticated ChatGPT fixture.

On stderr, typed start, save and check refusal sentences respectively begin `rui: the Host did not start`, `rui: the setting was not saved`, and `rui: these settings would not start a Host`. For their `rui_start_error` stdout receipt and detached refusal presentation, see tests `CLI-26` and `CLI-18`.
`settings --check` checks a detached start without opening or locking a Store: it reads and applies every source, refuses stdin lifetime and unrooted paths, checks saved placement, resolves non-command credentials, anchors and seals. It validates command-key settings without running the command. Pass absolute `--settings FILE`, `@FILE` and path/secret sources; unlike a newly typed `host start`, this check does not rebase argv. It does not prove database availability or lock acquisition.
Changes apply to the next Host; they do not reconfigure a running one.
`rui host start` takes `--settings FILE` but not `-`, because a started Host has no stdin; pass a document on stdin with `rui host serve --settings -`.
Clients given `--store PATH` read that directory's saved placement, including MySQL, a moved `interface.dir`, or a different `store.sqlite.dir`.
Pause the Host before changing placement: directory-based clients immediately use the saved location, while a running Host keeps its original settings.
Directory-based lookup checks an existing explicit interface directory with the same private-directory admission as legacy MySQL lookup before connecting; missing saved interface directories remain startable.
Save Store and interface placement with `rui host set`; a differing placement supplied only through `host start --settings` or `--set` is refused because a later client cannot see it.
Other one-off settings still apply to a new Host. Foreground `host serve` permits unsaved placement, but directory-based clients need the same placement saved.
Generated and explicit request captures retain the selected Host directory in a private `.routing` companion, separately from the immutable request's Store identity. HANDLE-based recover, inspect, wait and read-result rediscover that directory's current saved placement and refuse if it identifies a different Store. Legacy opaque MySQL selection retains its runtime hint. Keep the companion with the request; a record without one is refused.
A started Host runs in `/` without stdin. Relative paths you type on the command line (`--settings FILE`, `@FILE`, and `--set` paths or `file:` sources) are taken from the directory you run the command in.
For saved-path admission, see test `SH-47`. A relative path already saved in `host.json` or written inside a document has no such directory, so bare `rui` and `rui host start` refuse it, as they refuse `interface.lifetime` `stdin`; give an absolute path.
Run such a Host with `rui host serve --store PATH`.

## MySQL

After an operator creates the database and applies `rui store schema --engine mysql`, save a login source and open the TUI:

```sh
export DATABASE_URL='mysql://USER:PASSWORD@HOST:3306/DATABASE'
rui host set --store /absolute/host-dir store.mysql.url env:DATABASE_URL
rui --store /absolute/host-dir
```

A Host keeps four connections open. After losing one, it can open the replacement while the server still counts the old one. Allow eight for each Host in the server's `max_connections`, and in the login's `MAX_USER_CONNECTIONS` if you set it. `MAX_CONNECTIONS_PER_HOUR` on the login counts every start and reconnect.
If the server can't spare them, a source build with `zig build -Dstore-lanes=1` uses one connection on the same database.

MySQL TCP connections require TLS and verify the certificate chain and host by default. Append `?ssl-ca=/absolute/path/to/ca.pem` to trust only that PEM bundle. The path may be percent-encoded.

If a managed cluster cannot present a matching certificate, `?ssl-mode=encrypted-only` still requires TLS but skips both certificate chain and host verification. An active attacker can impersonate the database and read credentials and Store data. Use this mode only if you trust the network path. Rui never retries in plaintext. Choose at most one query option. Unix socket URLs accept neither.

The Host resolves `DATABASE_URL`; clients do not read the login bytes.
`rui host start --store /absolute/host-dir` starts it without opening the TUI; Session, request and Host commands use the same `--store /absolute/host-dir`.
Without an explicit interface, MySQL uses a short private per-user directory derived from the canonical Host directory; SQLite keeps its existing short hashed default socket.
Long Host directory names therefore do not hit the explicit interface directory's 94-byte limit.
To choose another interface, save `rui host set --store /absolute/host-dir interface.dir /absolute/private-interface` before starting.
Upgrade stops the exact observed MySQL Host and waits for its process and runtime retirement, then invokes the target starter. Runtime retirement does not prove `GET_LOCK` release: replacement readiness proves its own Store lock acquisition. Database lock/start failures retain their typed start report; other Hosts in the batch are still processed.

The existing foreground and opaque-id form remains supported: start `rui host serve --store /absolute/host-dir` with its settings, then use `RUI_RUNTIME_DIR=/absolute/interface rui --store STOREID`, where `STOREID` comes from Host readiness and the interface is the Host's actual interface directory.
Do not put the login URL in argv. Literal secrets are accepted only in a foreground stdin document.

## Run in the foreground

```sh
rui host serve --store PATH --set 'providers.codex={}'
rui host serve --store PATH --set 'providers.codex={}' --set 'providers.openai={}'
rui host serve --store PATH --set execution.backgroundAfterMs=8000 --set 'providers.codex={}'
```

An explicit `providers` setting lists exactly which built-in providers to serve: each `providers.LABEL` assignment adds that provider, while `providers=` with an object replaces the whole set.
Each is served at its own endpoint with its own credential: `codex` is ChatGPT by device code (`rui auth login chatgpt --device-code`), `chatgpt` is ChatGPT in a browser (`rui auth login chatgpt`), and `openai` is an OpenAI API key (`rui auth login openai`, which reads the key from stdin).
A Host reads the key once when it starts and refuses to start `openai` without one, so after saving a key, pause a running Host and start it again to add it.
An auto-started Host serves `openai` whenever a key is saved.
To use an OpenAI-compatible server that speaks the Responses API, such as Azure OpenAI or a company proxy, set `providers.openai.endpoint` to its `https://` Responses URL (for example `https://example.openai.azure.com/openai/v1/responses`) with `rui host set --store DIR providers.openai.endpoint URL`; the key is then sent only to that endpoint and its sibling `/models`.
A Host with a key reads the key's model list from `/models` as it starts and again each time the model picker asks. A custom `providers.openai.endpoint` outside the official API origin still accepts the same key and model IDs, but no longer inherits OpenAI's catalog or pricing rules. To give a gateway a catalog, use a named connection with `models.catalog_provider` below.
A Host serving a ChatGPT plan sign-in (`chatgpt`) reads that plan's list the same way, from `https://api.openai.com/v1/models`; without a usable sign-in it does not ask, and the picker shows the models Rui knows.
The endpoint comes from the [Host settings](#save-host-settings); a running Host keeps the URL it started with.
An invalid one stops a Host explicitly configured to serve `openai`; with automatic provider selection, the Host reports it and starts serving its ChatGPT sign-ins only.
Sessions of a provider the Host does not serve wait until a Host that serves it starts.
Without a `providers` setting, every start path uses automatic provider selection: device-code sign-in is served even while signed out, browser sign-in when its credential is usable, and OpenAI when its key is usable. To serve no model providers, pass `--set 'providers={}'`.

## Key connections

A settings document may name key connections in a `connections` list. Each entry is served under its own `name` (lowercase letters, digits and `-`, at most 16 bytes) at its own `base_url`, with the key its `credential` source names: a private `file`, an `env` variable, a Bash `command`, or the connection's saved key file (`RUI_<NAME>_KEY_FILE`, else `HOME/.config/rui/<name>.key`). The Host reads each key once at start, as it does for `providers`; the key bytes never enter the settings document. A gateway that adds its own credentials may use `"credential": {"kind": "none"}` with a loopback `base_url`; Rui sends no credential.

A command source runs once in the serving Host as `/bin/bash -c` with working directory `/`, null stdin, a fixed `PATH` of `/usr/local/bin:/usr/bin:/bin`, and `HOME` if available; other environment variables are not inherited. Its stdout must contain one valid key, optionally followed by one newline. All command sources share a five-second startup deadline. Keep secrets out of the command text, which can appear in process arguments.

A connection may instead be a ChatGPT sign-in: an `oauth` credential speaking `openai-responses/3` (the browser sign-in) or an `openai-device` credential speaking `openai-responses/2` (the device-code sign-in). Its credential record is its own file, `RUI_<NAME>_CREDENTIAL_FILE`, else `HOME/.config/rui/<name>.json`, so two names are two accounts and signing one out never reaches the other; it is ready when that record is usable, as for the built-in sign-ins. The Host signs in to the ChatGPT issuer and sends the token only to the Adapter's own endpoint, so a sign-in connection is served only at that endpoint (`https://chatgpt.com/backend-api/codex` for `openai-device`, also a loopback fixture; `https://api.openai.com/v1` for `oauth`), with an issuer token URL and the listing of its sign-in (`catalog` for `openai-device`, `chatgpt_plan` for `oauth`); anything else is refused by name at start.

A key connection sends `Authorization: Bearer` or, with `"placement": "x-api-key"`, `x-api-key`. Only a Responses format can enable `web_search`. All formats share the same model list. For example, `"models": {"list": "anthropic"}` asks `<base>/models?limit=1000` with Anthropic's version header. A connection may also name `refusals`, each `{"status": 403, "body_contains": "budget", "means": "key_rejected"}`: when a request is answered with that status and the response body contains that text, the failure is saved as what `means` says, before the provider's own codes are read, and the first matching rule wins. `key_rejected` is the API-key failure, `sign_in_required` the sign-in failure and `refused_for_access` a permanent model-unavailable refusal that the model picker remembers; a rule never retries. A connection may also send up to four extra `headers`, each `{"name": "x-team", "from": {"kind": "literal", "value": "payments"}}` with a lowercase name, on every request to that connection (model calls and model lists), after the credential's own headers. A name the Host itself sends (`authorization`, `content-type`, `user-agent`, `accept`, `session-id`, `originator`, `anthropic-version`, `anthropic-beta` and the transport headers) is refused, as is a repeated name; a `claim` header, which takes its value from a sign-in, is refused at start. Keep secrets in the credential: header values are saved in settings as written. Other shapes are refused by name at start.

A Responses format's `dialect` names the exact request shape. `open-responses/1` is the [Open Responses](https://www.openresponses.org/specification) shape: top-level `instructions` and `tools`, and no provider compaction, plus OpenAI's `prompt_cache_key: "rui"`, which routes requests to a shared prefix cache on servers such as Meta's. Rui writes its Sessions' summaries itself, with the Session's compaction instructions (`rui session configure --compaction-instructions`) or, without them, its own. An `anthropic-messages/1` Session compacts the same way. `openai-chat-completions/1` (family `chat_completions`, default path `/chat/completions`) follows OpenAI's [Chat Completions reference](https://platform.openai.com/docs/api-reference/chat) only, and its Sessions compact the same way. The `openai-responses/N` dialects add OpenAI's own input items (`compaction_trigger`, and from `/2` `additional_tools`), which other servers refuse; use them only with OpenAI's API and the ChatGPT sign-ins. Each Session revision records its dialect. [Changing the model or connection](contracts/admission.md#naming-and-configuring-a-session) can select a different dialect.

Chat Completions can stream arguments for several tool calls at once. Start calls in increasing index order and identify each with its ID and function name. Within a group, later chunks can add arguments to an earlier index. Text, refusal or finish closes the group. A return to a closed index, a previously unseen lower index or a conflicting identity during reconstruction rejects the response before any tool runs.

Rui reconstructs up to 64 distinct overlapping calls **across the entire response**. A return to an earlier call counts that call and all calls started after it in the group, counting each only once. Two groups of 32 fit. Groups of 32 and 33 together exceed the limit and the response is rejected. Sequential calls outside these spans and additional argument fragments do not count toward the limit.

First-run **Custom connection** uses OpenAI Responses (`openai-responses/2`). In **Settings**, the custom connection editor offers four request formats: Open Responses (`open-responses/1`, where a new endpoint starts), OpenAI Responses (`openai-responses/2`), Anthropic Messages (`anthropic-messages/1`; choosing it for a new connection also selects the `anthropic` model list) and OpenAI Chat Completions (`openai-chat-completions/1`, default path `/chat/completions`). When you edit a connection, the form shows any `openai-responses/N` as OpenAI Responses and keeps the saved version. To use several formats, choose **Request format › By model**. Add, edit or remove rules with exact model IDs or `*` patterns. The first matching rule wins. **Other models** sets the fallback. Choosing a single format clears the rules in the draft. **Test** and **Find formats** count a format as accepted once the server answers with a success status. They do not read the reply, so an error sent inside it shows up in the chat instead. Saving keeps the address of a format that no rule chooses any more, for chats that already use it. Each family uses one dialect, so changing the Responses dialect changes it for every Responses rule.

### Choosing a model catalog

Set **Model catalog** in a custom connection or add `catalog_provider` to its `models` object. For example, `"models": {"list": "openai", "catalog_provider": "azure"}` asks the gateway for an OpenAI-format list and uses Azure's model details. Use the exact, case-sensitive provider ID from models.dev. This setting does not change the endpoint, send credentials to models.dev, or grant access to a model.

Rui matches a model ID **within** that provider. Two connections can offer the same ID with different context limits and effort choices. An explicit mapping wins. Without one, Rui recognizes its built-in adapters and the official OpenAI and Anthropic origins. A gateway named `openai` does not become OpenAI. A catalog mapping alone does not apply direct OpenAI pricing or image costs to a gateway.

The Host checks one shared models.dev catalog at startup and on manual refresh. After a successful check it waits until the catalog is used at least 24 hours later before checking automatically again. Failed checks leave the last good catalog in place. If the catalog is missing or stale, the next use can retry after a minute. You can refresh immediately. A new connection takes effect on restart. An unknown provider does not cause repeated downloads of a fresh catalog.

Opening the picker never waits for the catalog download. A manual refresh reports the status of live discovery for that connection, not the shared download. A connection without a live list reports `unlisted` even while the catalog is updating.

A successful live list wins, even when empty. A failed request leaves the last successful live list in place. Until the first success, the picker uses the saved catalog, or the bundled one if none was saved. Without a mapping you can use live discovery or put exact IDs in `models.allow`. Patterns containing `*` filter IDs but do not add them. Existing saved selections and explicit limits remain in place.

**Test connection** lists models and samples the first allowed ID from each of up to six name groups, in list order. A group shares the prefix through the first `-`, `:` or `/`, including that separator. For example, `a-x` and `a/other` belong to different groups. An ID without a separator forms its own group. Without a usable list, Rui can try the first exact ID in `models.allow`. The form shows the format and result for each sample, including the HTTP status and provider error when available.

Each model request may incur a charge. With rules, **Test connection** tries only the assigned format, up to six requests. If a sample fails, choose **Find formats** to try alternatives. Without rules, **Test connection** already searches for formats. Each search can send **up to 18 model requests**, one per family for each of six samples. Open Responses and OpenAI Responses share a family. The model list request is separate.

With no rules, the most frequently accepted format becomes the fallback and other groups get rules. With rules, Rui updates a rule or the fallback when its accepted samples agree. For mixed results, Rui adds exact exceptions before the matching rule or group patterns after all rules for fallback models. Failed samples alone never change a rule. Review the draft before saving. You can save without waiting for a test or after a refusal.

A `base_url` is an absolute `https://` URL with no query, user name or fragment. A connection that sends a credential must use `https://`; only a `"kind": "none"` connection may use plain `http://`, and only to this machine (`localhost`, `127.0.0.1` or `[::1]`). A refused entry names its field and says what to write instead, for example `connections[0].base_url: needs https:// because a credential is sent there; http:// to this machine is only for "kind": "none"`. Every field is required: `name`, `label`, `base_url`, `credential`, `headers`, `refusals`, `formats`, `assign` and `models`, with `[]` for a list that is empty.

For a key or keyless connection, list one or more `formats`, at most one per family. Each `assign` rule names a listed family and matches model IDs (`*` matches any sequence of characters). The first matching rule wins. If none matches, Rui uses the first format. This local gateway handles `claude-*` with Messages and everything else with Responses.

```json
{"connections": [{
  "name": "openai", "label": "Local gateway", "base_url": "http://localhost:42069/v1",
  "credential": {"kind": "none"}, "headers": [], "refusals": [],
  "formats": [
    {"family": "responses", "dialect": "open-responses/1", "web_search": false},
    {"family": "messages", "dialect": "anthropic-messages/1", "web_search": false}
  ],
  "assign": [{"models": ["claude-*"], "family": "messages"}],
  "models": {"list": "openai"}
}]}
```

Rui saves the dialect when you start a chat or change its model or connection. Editing rules or restarting the Host leaves that choice intact. If you remove a family, chats using it cannot send another request until you restore it or select a compatible model or connection.

`openapi.json` describes this entry as the `Connection` schema, including every `dialect` this Rui version knows, so the TypeScript client's `HostSettings` type checks a program's connections as it is written. The Host still checks what a schema cannot, such as URLs, a dialect's family and an audience matching `base_url`.

A document with no `connections` list adds no connection: OpenAI is served, or not, by the `providers` selection above.

`rui auth login openai` saves the default API key. Guided **OpenAI API key** setup can reuse it or save a new key in a private file beside the selected Host document. A new key updates the credential of a standard OpenAI Responses connection named `openai`. Otherwise Rui adds a connection under `openai` or a free name such as `openai-2` if that name is taken or retired. A connection named `openai` takes the place of the built-in `openai` provider, with its own base URL, formats and tools.

Saving a replacement `connections` list or unsetting it reserves removed names in `retiredConnections`. A retired built-in name stays unavailable on subsequent Host starts, even when a default credential still exists. The reservation list holds up to 256 names. To restore the same connection deliberately, set `retiredConnections` to the list with only that name removed, then restore the connection's settings. Removal keeps private key files and sign-in records.
The [Host reference](contracts/host.md#platforms-and-server-lifetime) states the startup and shutdown guarantees.

## Inspect a failure

With a compatible Host serving the Store, start with the Session's recorded failures. You do not need access to files on the Host.

```sh
rui diagnostics list --store "$STORE" --session SESSION_REF
```

Use the identifiers from the list to inspect one model attempt or one Action. For an Action, use the edge shown in the list in place of `attempted` if it differs.

```sh
rui diagnostics show --store "$STORE" --session SESSION_REF --operation 7 --attempt 1
rui diagnostics show --store "$STORE" --session SESSION_REF --action 9 --occurrence 1 --edge attempted
```

Add `--json` to either command for structured output. If `list` returns a continuation, repeat it with `--cursor TOKEN` on the same Store and Session. An empty page can still have a continuation.

When Rui cannot decode an HTTP 200 reply, the conversation, copied details and diagnostics show the recorded decoder reason, such as `IncompleteProviderOutput`. The JSON field `decoder_reason` is `null` when Rui cannot verify the reason for that attempt. The reason remains available after response capture expires.

Adding `decoder_reason` changes the wire version. Upgrade clients and Hosts together. If the installer does not restart Hosts, run `rui host restart --all`. Rolling back also requires matching clients and Hosts. This field requires no Store migration.

These details exclude response bodies, credential values and tool output. Older failures may have no recorded details. A retry time describes a past decision. Check the current Session before repeating work.

## Export a failed model response

When a model request fails after the provider sent bytes, the Host keeps those bytes in the Store's private `diagnostics/failed-responses/` directory.
It never uploads them.
They can contain private conversation content.

Each response keeps at most 16 MiB, and each Store keeps at most 64 MiB, deleting the oldest first.
A metadata file records the failure reason, length, SHA-256 and whether the copy is `complete`, `partial` or `omitted`.

For a recorded model failure, use the Operation and attempt shown by `rui diagnostics list`. A diagnostic does not guarantee the response is still available.
Then, with a compatible Host serving the Store, export the metadata and the body separately:

```sh
umask 077
rui session inspect --store "$STORE" --session SESSION_REF \
	--operation OPERATION_ID --attempt ATTEMPT_NUMBER --failed-response metadata > response.json
rui session inspect --store "$STORE" --session SESSION_REF \
	--operation OPERATION_ID --attempt ATTEMPT_NUMBER --failed-response body > response.body
```

Each command writes the exact stored bytes to stdout.
Always redirect the body to a file, because it can contain binary bytes and terminal controls.

Before you use a file, check its command's exit status.
A failed command writes its error to stderr and can leave a partial file.

- A `partial` body exports only the kept prefix.
- An `omitted` body fails, but its metadata still exports.
- A Session, Operation or Attempt that was evicted, never kept, or does not match fails with no payload.
- The two reads are independent, so eviction between them can make the second one fail.

Inspection never starts a Host, contacts a provider, changes saved work or refreshes retention.

# Using Rui from scripts and agents

Scripts and agents use one-shot commands grouped by resource: `session`, `request`, `action`, `host`, `defaults` and `auth`.
`rui RESOURCE --help` and `rui RESOURCE COMMAND --help` describe the installed version's exact options.
Help needs no Host or credentials.

Output follows three rules:

- Mutation receipts and metadata are JSON on stdout.
- `.context.session` is the Session ID and `.context.key` is the request handle in mutation receipts.
- Recovery notices and diagnostics go to stderr.

## Upgrade the standalone client

Update the CLI, Host and SDK together when the wire version changes, including the addition of `work.replay_status`.
Before sending a mutation, run `rui host status --store PATH` with the same CLI and check for `ready`. If it reports `incompatible`, align the client and Host versions first.
A wire mismatch prevents admission and leaves no accepted receipt. A recorded command can still report `reply_unconfirmed`, which alone does not establish whether the Host accepted it.
Resolve uncertain requests with the matching build before upgrading. Keep the original record and key if recovery reports a wire mismatch.
Once the CLI and Host match, check `rui request inspect --store PATH --key KEY` against the original Store. If accepted, use the saved result. If absent, use `rui request recover` with the original record and a client and Host matching its wire version. Do not replace an uncertain request with a new key or resend queued Messages.

`rui upgrade --check` inspects the latest published stable release without installing or starting a Host.
`rui upgrade` installs it and conditionally restarts an already-running supported Host for the selected Store, interrupting work across that Store's Sessions.
If no Host is running it only installs; installation and activation have separate outcomes, and unsupported or application-owned launches are not blindly stopped.
The installer's defaults-selected Store probe is not necessarily the explicitly selected active Store.
Manual source and release installers remain install-only.

## Start a Session

One-shot commands never start a Host or sign in.
Start the Host first:

```sh
STORE="$HOME/.local/share/rui/store"
rui host start --store "$STORE"
RECEIPT=$(printf '%s' 'Investigate the failing test' | rui session start --store "$STORE" \
	--workspace "$PWD" --connection chatgpt --model gpt-6-luna --permission-mode ask)
SESSION=$(printf '%s' "$RECEIPT" | jq -r .context.session)
HANDLE=$(printf '%s' "$RECEIPT" | jq -r .context.key)
```

`session start` creates the Session and admits its first Message in one transaction.
The JSON receipt confirms admission, not a finished answer.
Its start-only `configuration` member reports the resolved provider, model and effective reasoning effort.
`configuration.effort_source` is `flag` when `--reasoning-effort` was given, `saved` when a compatible saved override was selected, or `model_default` otherwise.
Without a compatible saved override, the client prefers its product effort, then the model's lowest catalog effort, or null when the listed model has no efforts.
An unlisted model keeps a saved effort or the product effort; any explicit effort word is passed through for the provider to accept or refuse.
`persistent` is the exception: it lets one turn reason for up to 24 hours, and Rui accepts it only for the models it has reviewed for persistent reasoning (gpt-6.3-astra) on an `openai` or `codex` connection, refusing it elsewhere with `unsupported_reasoning_effort`.
An ID is exactly six random lowercase Crockford base32 characters (`0123456789abcdefghjkmnpqrstvwxyz`), such as `k7m2qx`.
For an ordinary new Session, omitted creation settings come from the current directory and your saved defaults.

### Create an attached Session

Use `--parent ID` with `session start` or with `session configure` without `--session`:

```sh
printf '%s' 'Investigate the error path' | rui session start --store "$STORE" --parent "$SESSION" --tools bash --permission-mode ask
```

The child inherits the parent's provider, Workspace and saved Bash environment. Do not pass `--connection` or `--workspace`, even with the parent's values. The child's tools must be within the parent's configured allowed tools, and an asking parent cannot have a bypass child. Other omitted settings use CLI creation defaults. If the ordinary default provider differs from the parent, set `--compaction-trigger` explicitly to choose the desired threshold.

`session start` still admits the first Message in the same transaction. Its receipt reports `configuration.provider` as null and includes `configuration.parent`, because the provider comes from the parent. `session configure --parent` creates the child without a Message. A parent cannot be added to an existing Session. Recovering a captured request keeps the original child and does not replace its inherited environment.

### Change settings on an existing Session

When you change the connection, model or reasoning effort with `session configure`, Rui can reject the change if it affects persistent reasoning on `codex`.
Both rejections leave the settings and queued Messages unchanged. Reusing the same command key returns the saved rejection.

- `selection_busy` means provider compaction is in progress. Wait for it to finish, then retry with a new command key.
- `incompatible_history` means the requested settings cannot replay this Session's history. Keep the current settings or start a new Session with the requested settings.

## Send Messages and read results

```sh
printf '%s' 'Also check the error path' | rui session send --store "$STORE" --session "$SESSION"
rui request inspect SAVED_HANDLE
rui request read-result SAVED_HANDLE
```

`session start` and `session send` return the handle in `.context.key` and announce it on stderr.
Use it in place of `SAVED_HANDLE`.
Both commands return once Rui admits the Message, not when the work finishes.

- `request inspect` reports the Message's current state once.
  To wait, run it again later.
- `request read-result` prints the saved answer only after the work completes, even if the Session has done newer work since.
- `request list` lists saved handles.

If you lose the output of `session start`, recover its original handle to get the allocated ID.
Do not start again with a new key.

The conversation shows commentary and the final answer as separate assistant messages, in the provider's stream order around tool calls.
For a completed Message, `request read-result` returns only the final answer; a skill refusal or catalog reload instead returns its saved diagnostic or acknowledgement.
For responses whose messages have no phase, it returns the last assistant message.

### Addressing

`--session` takes the bare ID, without JSON or a prefix.
A person or script can pass `--store`, or omit it to use the saved default Store.
A peer Session always sends within its own Store, even when `HOME` points elsewhere, and rejects a different `--store`.
An unknown ID fails with `no session k7m2qx in this Store` and creates no work.
Random IDs are not authorization.

### Message text and instructions

Message text comes only from stdin.
Rui keeps the exact UTF-8 bytes, including NULs and trailing newlines.
To send a file, redirect it.
There is no `--text` option, inline text operand or file-valued instructions option.

Set instructions separately:

```sh
rui session configure --store "$STORE" --session "$SESSION" --instructions - < instructions.txt
```

An empty instruction stream clears the instructions.
An empty Message stream sends nothing.
Without `--session`, `session configure` creates a Session with no Message.
With `--session`, it updates only that Session and keeps the settings you omit.

Use `session configure --preset NAME` to create from a named Host Settings preset.
The preset supplies the complete initial configuration; explicitly supplied options override it, while omitted options retain the preset values.
For preset creation, `default` sends null: it clears the output reservation, clears effort only where the model permits, and is refused for the compaction trigger. Empty instructions, `--tools none`, `--loaded-tools none`, `--label ""` and `--text-output` are explicit overrides.
Preset creation is not available on `session start`.

## Approve Actions

If a request needs approval, inspect the reported Action first:

```sh
rui action inspect --store "$STORE" --session "$SESSION" --action ACTION_ID
```

After you review the command, allow it once:

```sh
rui action allow --store "$STORE" --session "$SESSION" --action ACTION_ID
```

To reject it, run `rui action deny` with the same options.

## Read an Action

Use the Action ID from the receipt to inspect its state, published values, and saved final result.
Set `ACTION` to that ID and use the owning Session and Store.

```sh
rui action read --store "$STORE" --session "$SESSION" --action "$ACTION"
```

When `final.window.more` is true, repeat the command with `--offset` set to `final.window.next` to read the next window of saved text.
When `values.more` is true, use `--after` with `values.next` to read the next page of values.
These cursors are independent.
A final result or value whose content a database team deleted reads as `"content":{"type":"unavailable"}`: the final has no window, and the value keeps its place in the page with `"text":null`.
The command returns the data available at the time of the read and leaves it available for later reads.
Rui delivers background results to the Session automatically, so the agent can wait for new input without polling.

## Recover from a lost reply

If a command loses its reply or exits nonzero, Rui may still have accepted the work.
To check, run `rui request inspect HANDLE`.
To resend the same saved request, run `rui request recover HANDLE`.
Do not submit a new Message to find out whether the first one arrived.

## Agents calling Rui

Agents use the same commands from their Bash tool.
Bash runs in the environment of the terminal that last sent the Session a Message, so a tool you install or a venv you activate is found by the agent's next command after your next Message.
The `rui` installation that runs the Host comes first on `PATH`.
A Message another agent sends with `message_agent` never replaces your environment. One it sends from its Bash with `rui session send` comes from a plain caller, so it replaces the environment like any other send.
Rui keeps the environment only in the Host's memory, never in the Store or request records, and never passes on variables whose names start with `RUI_`.
An ordinary recovered request carries the environment of the terminal that recovers it; an attached creation inherits its parent's saved environment when it is first admitted.

An environment over 64 KiB is refused before anything is sent, naming its largest variables; recover the request from a shell with a smaller one.
After a Host restart, or when the Host has dropped a long-unused Session's environment, Bash gets the system's own command directories (on macOS, those listed in `/etc/paths` and `/etc/paths.d`, such as Homebrew's) and the Host's `HOME` until a Message arrives.
Bash never gets the Host's own environment, such as credentials.

Each model request tells the agent its own bare ID.
Bash receives that ID as `RUI_ADDRESS`, its Store as `RUI_STORE`, and private authority for `rui action publish`.
To get an answer from another Session, an agent puts its own ID in the Message.
The other Session replies with `message_agent`.

An agent can label its own Session: `rui session configure --store "$RUI_STORE" --session "$RUI_ADDRESS" --label "Fix the flaky resize test"`.
`--label ""` clears it.
A Label is display text: it never addresses a Session or reaches the model.

### Publish progress from Bash

A script running inside the Bash tool can send progress to its Session by piping UTF-8 text into `rui action publish`.
The command takes up to 16 KiB of text per value and uses the Action's sender credentials from the Bash environment.

```sh
printf '%s' 'Waiting for a build slot' | rui action publish --key waiting
```

Give each new update a distinct key, such as `running` after the script acquires the slot.
Retry a publication with the same key and text to avoid sending it twice.
For a background Action, Rui delivers these values to the agent as new input.
Use `rui action read` to inspect the saved values.
Ordinary Bash stdout and stderr are captured for the final result.

## Watch Sessions

`rui session list` reports each unarchived Session's Label, archive state, work state and when that began, who sent its first Message, and when a person or script last wrote to it.
Use `--archived` for archived Sessions or `--include-archived` for both.
`--all` still selects every Workspace.

To find Sessions created by the current Session, including standalone Sessions and archived Sessions:

```sh
rui session list --store "$RUI_STORE" --all --include-archived |
  jq --arg creator "$RUI_ADDRESS" '.sessions[] | select(.creator == $creator) | {reference, creator, parent, archive_state, work}'
```

`rui session list` collects all pages before printing its JSON value.
`creator` records which Session created the listed Session; `parent` identifies lifecycle attachment and is null for a standalone Session.
Check the returned work and archive state before acting on a Session.

To watch many Sessions:

1. List once and keep the reply's `since`.
2. List again with `--since` that value.
   `delta` says `not_modified` (keep your rows), `changed` (replace the rows returned and remove any whose `archive_state` no longer matches your filter) or `full` (a complete listing).
   Every reply carries the next `since`.

Keep the same Workspace and archive filters when you reuse the token.
When you change either filter, discard the old rows and token and start a fresh listing.
The token is opaque and does not survive a Host restart.
A retry falling due changes no row, so compare `due_at_ms` with the clock yourself.
To watch one Session, use `rui session inspect --session ID` rather than a listing.

## Check why a reply is waiting

Run `rui session inspect --session ID` and read `work.replay_status` together with `pending_messages`, `work.turn` and `work.operation`. A null status means the Host reports no replay issue. It does not promise immediate admission.

| `work.replay_status` | What to do |
| --- | --- |
| `incompatible_history` | The requested reply cannot use this history. Start a new Session for other work. |
| `unverified_history` | Retained evidence may be unavailable. Start a new Session for other work. Do not resend queued messages. |
| `context_exhausted` | Review the output reservation and available context before trying to continue. |
| `compaction_unavailable` | Automatic compaction is unavailable for this history. Replies may continue while there is room. |
| `overflow` | An already submitted request exceeded capacity and recovery is blocked. Check the active operation before repeating any work. |

A replay hold can apply to fresh input after the last reported Operation finished. Changing Session settings cannot retarget an automatic retry.

Queued messages remain in order and may run when the issue clears. Stop excludes queued messages. Starting another Session with selected context leaves the original queue intact, so check for duplicate work if it resumes.

## Archive a Session

```sh
rui session archive --session ID
rui session unarchive --session ID
```

Archive saves a stop-and-archive intent.
Its accepted reply reports `completion.status` as `pending` or `completed`.
The Session remains unarchived until its selected work has stopped.
Inspect the original request to follow completion, or recover its captured command after a lost reply.
Recovery uses kind `session-archive` for archive and unarchive.

Unarchive restores visibility without starting work.
A new Message to an archived Session also restores it in the admission transaction.
Messages during archive settlement reject as `session_archiving`.
Exact Session reads remain available in every archive state.

## Invoke and reload skills

```sh
printf 'Use /NAME on the failing test\n' | rui session send --store "$STORE" --session "$SESSION"
rui session configure --store "$STORE" --session "$SESSION" --reload-skills
```

Each `/NAME` word in a Message's text that names a skill in the receiving Session's catalog invokes it, once, in the order the text names them; other `/words` stay text.
The Message keeps its text as sent, and the model reads each skill's complete current UTF-8 `SKILL.md` plus its absolute path, read at send, as its own input right after it.
Reload is an idle-safe mutation: it rescans repository and Host-home `.agents/skills`, appends only catalog changes and returns `answer.skills` as `reloaded` or `unchanged` without scheduling model work.
Do not mix reload with configuration settings or a preset.
Both operations use normal capture keys and `request recover`; replay preserves the original captured result even after files change or disappear.
`request read-result` reads the saved reload acknowledgement or typed skill refusal diagnostic, and never reopens the skill file.
Catalog metadata tracks name, description and winning path only; body-only edits are read by the next fresh invocation without a catalog change.
Explicit `--tools` restrictions remain authoritative; skills grant no tools or permissions and run no scripts on load.

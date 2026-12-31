# Using Rui from scripts and agents

Scripts and agents use one-shot commands grouped by resource: `session`, `request`, `action`, `host`, `defaults` and `auth`.
`rui RESOURCE --help` and `rui RESOURCE COMMAND --help` describe the installed version's exact options.
Help needs no Host or credentials.

Output follows three rules:

- Mutation receipts and metadata are JSON on stdout.
- `.context.session` is the Session ID and `.context.key` is the request handle in mutation receipts.
- Recovery notices and diagnostics go to stderr.

## Upgrade the standalone client

`rui upgrade --check` inspects the latest published stable release without installing or starting a Host.
`rui upgrade` installs it and conditionally restarts an already-running supported Host for the selected Store, interrupting work across that Store's Sessions.
If no Host is running it only installs; installation and activation have separate outcomes, and unsupported or application-owned launches are not blindly stopped.
The installer's defaults-selected Store probe is not necessarily the explicitly selected active Store.
Manual source and release installers remain install-only.

## Start a Session

One-shot commands never start a Host or sign in.
Use a connection you have already signed in to and a model it serves.
The following example uses ChatGPT and `jq`.
Start the Host for your Store, then ask a question without tools.

```sh
STORE="$HOME/.local/share/rui/store"
rui host start --store "$STORE"
RECEIPT=$(printf '%s' 'What can cause a test to time out?' | rui session start --store "$STORE" \
	--connection chatgpt --model gpt-6-luna --tools none --permission-mode ask)
SESSION=$(printf '%s' "$RECEIPT" | jq -r .context.session)
HANDLE=$(printf '%s' "$RECEIPT" | jq -r .context.key)
```

`session start` creates the Session and admits its first Message in one transaction.
The JSON receipt confirms admission, not a finished answer.
Its start-only `configuration` member reports the resolved connection, model and effective reasoning effort.
`configuration.effort_source` is `flag` when `--reasoning-effort` was given, `saved` when a compatible saved override was selected, or `model_default` otherwise.
Without a compatible saved override, the client prefers its product effort, then the model's lowest catalog effort, or null when the listed model has no efforts.
An unlisted model keeps a saved effort or the product effort; any explicit effort word is passed through for the provider to accept or refuse.
Rui offers `persistent` for `gpt-6.3-astra` on `openai`, `codex`, and `chatgpt`. Other models return `unsupported_reasoning_effort`.
New Persistent Sessions require a local clock.
Each Turn has a 24-hour reasoning budget.
Compaction and retries keep the same deadline.
Select `persistent` when creating the Session. Switching to or from it returns `effort_requires_new_session`, even before the first Message. Other efforts remain adjustable.
An ID is exactly six random lowercase Crockford base32 characters (`0123456789abcdefghjkmnpqrstvwxyz`), such as `k7m2qx`.
Omit `--tools` for the available defaults, or name the tools the Session can use.
`--tools none` keeps that choice empty across refreshes and Host restarts.
The Session has no working directory and receives none of the caller's environment.

### Create an attached Session

Use `--parent ID` with `session start` or with `session configure` without `--session`:

```sh
printf '%s' 'Suggest three explanations for a timeout' | rui session start --store "$STORE" \
	--parent "$SESSION" --connection chatgpt --model gpt-6-luna --tools none --permission-mode ask
```

Choose the child's model and connection or use the usual creation defaults.
The parent limits what the child can use at creation.
For example, the Session above cannot give a child `shell` or allow it to bypass approval.
The child can later narrow or restore its tools and permission mode within its initial grant.
Changing the parent does not change that limit.

`session start` admits the first Message in the same transaction.
Its receipt includes both `configuration.connection` and `configuration.parent`.
`session configure --parent` creates the child without a Message.
You cannot add a parent to an existing Session.

## Send Messages and read results

Check the first request with the `HANDLE` saved at startup.
Once the work completes, read the answer and send a follow-up.

```sh
rui request inspect "$HANDLE"
rui request read-result "$HANDLE"
printf '%s' 'How can I tell those causes apart?' | rui session send --store "$STORE" --session "$SESSION"
```

`session start` and `session send` return the handle in `.context.key` and announce it on stderr.
Both commands return once Rui admits the Message, not when the work finishes.

- `request inspect` reports the Message's current state once.
  To wait, run it again later.
- `request read-result` prints the saved answer only after the work completes, even if the Session has done newer work since.
- `request list` lists saved handles.

If you lose the output of `session start`, recover its original handle to get the allocated ID.
Do not start again with a new key.

The conversation shows commentary and the final answer as separate assistant messages, in the provider's stream order around tool calls.
For a completed Message, `request read-result` returns only the final answer.
For responses whose messages have no phase, it returns the last assistant message.

### Addressing

`--session` takes the bare ID, without JSON or a prefix.
A person or script can pass `--store`, or omit it to use the saved default Store.
A peer Session always sends within its own Store, even when `HOME` points elsewhere, and rejects a different `--store`.
An unknown ID fails with `no session k7m2qx in this Store` and creates no work.
Random IDs are not authorization.

### Message text and instructions

By default, `session start` and `session send` read the Message from stdin.
Rui keeps the exact UTF-8 bytes, including NULs and trailing newlines.
To send a file, redirect it or pass `--text-file FILE`.
See `rui session send --help` for combining `--text`, `--text-file` and `--image` in order.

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

To try a shell command, start a separate Session with `shell` enabled.
Set `PROJECT` to an absolute path on the Host and use a connection and model you have configured.

```sh
PROJECT=/work/api
RECEIPT=$(printf 'Open a shell in %s, then run pwd in that shell.' "$PROJECT" | \
	rui session start --store "$STORE" --connection chatgpt --model gpt-6-luna \
	--tools shell --permission-mode ask)
SESSION=$(printf '%s' "$RECEIPT" | jq -r .context.session)
rui session inspect --store "$STORE" --session "$SESSION"
```

The model must first request `open` and wait for its result.
The later `run` must name the returned shell ID.
Each request needs a separate decision.
Use `.actionable_permissions[0].action` in place of `ACTION_ID`.
If the list is empty, there is no decision to make yet.
Inspect the Action before deciding.

```sh
rui action inspect --store "$STORE" --session "$SESSION" --action ACTION_ID
```

After you review the arguments, use this command to allow the Action once.

```sh
rui action allow --store "$STORE" --session "$SESSION" --action ACTION_ID
```

To reject it, run `rui action deny` with the same options.
A decision on a later Action returns `action_not_pending`, even if you can see its proposal.
After an approval, the next decision waits for [handoff or settlement](contracts/execution.md#authorizing-exact-actions).
Inspect the Session again for the next Action ID.
If a tool or permission edit returns `tool_configuration_busy`, check the Session again before retrying.
Rui did not queue the edit.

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
Use `rui request recover HANDLE` only to recover the same compatible request with its original key.
After a wire change, `request inspect` can still check the original key, but Rui refuses to submit an incompatible capture.
An unknown outcome does not mean the request failed.
Do not submit a new Message to find out whether the first one arrived.

## Agents calling Rui

An agent can use these commands when its Session allows the Host's `shell` tool.
Ask it to [open a shell](using-rui.md#open-a-shell) in an explicit directory first.
Each `run` uses a fresh Bash process with a Host-supplied search path.
Sending another Message or changing terminals leaves the shell settings alone.
To use a virtual environment, invoke its executable by path or activate it in the same command.

Each model request tells the agent its own bare ID.
Bash receives that ID as `RUI_ADDRESS`, its Store as `RUI_STORE`, and private authority for `rui action publish`.
To get an answer from another Session, an agent puts its own ID in the Message.
The other Session replies with `message_agent`.

An agent can label its own Session: `rui session configure --store "$RUI_STORE" --session "$RUI_ADDRESS" --label "Fix the flaky resize test"`.
`--label ""` clears it.
A Label is display text: it never addresses a Session or reaches the model.

### Publish progress from Bash

A script running under `shell` can send progress to its Session by piping UTF-8 text into `rui action publish`.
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
The listing covers the selected Store regardless of where you run the command.

To find Sessions created by the current Session, including standalone Sessions and archived Sessions:

```sh
rui session list --store "$RUI_STORE" --include-archived |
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

Keep the same Store and archive filter when you reuse the token.
If you change either, discard the old rows and token and start a fresh listing.
The token is opaque and does not survive a Host restart.
A retry falling due changes no row, so compare `due_at_ms` with the clock yourself.
To watch one Session, use `rui session inspect --session ID` rather than a listing.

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

## Update older scripts

Remove `--workspace` from creation commands and `--all` from `rui session list`.
The `--all` option still applies to `rui session stop` and `rui host restart`.
Remove `--reload-skills` and send any instructions explicitly.
A `/NAME` in Message text stays text.
You can still inspect the original outcomes of older skill requests.

If a script selected `bash`, check that the Host offers `shell` and grant it explicitly.
The model must open a shell before it can run commands.

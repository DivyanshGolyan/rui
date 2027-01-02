# Using the terminal conversation

This page covers the interactive `rui` client: its commands, input, screen, Sessions, models and context compaction.
For a first conversation, see Start a conversation.

## Sign in

On first run, choose **ChatGPT**, **OpenAI API key**, **Anthropic API key** or **Custom connection** on the **Welcome to Rui** screen. This sets your initial connection for new chats. OpenAI and custom setup select a model for new chats in this terminal and keep your global defaults unchanged.

Choose **Anthropic API key**, paste your API key in the masked field and select **Connect**. Rui lists models at `api.anthropic.com` and uses the first available model for new chats. Choose another model in the model picker. If listing fails, Rui leaves the key unsaved.

Choose **OpenAI API key** for the standard OpenAI endpoint. Paste your key in the masked field or leave it blank to reuse a working saved key. Enter a **Model ID** or keep the recommended model, then select **Connect**.

For a server that supports OpenAI Responses (`openai-responses/2`), choose **Custom connection**. Enter the HTTPS **Base URL**, paste the server's key, and enter its **Model ID**. Select **Connect**. Rui adds a new connection named `custom`, `custom-2`, or the next available name. It never reuses your OpenAI key for this server.

Guided API key setup restarts a running Host when its settings have changed, interrupting work in that Store.

For ChatGPT, choose browser or device-code sign-in, then press Enter.
Browser sign-in shows a link and an explicit Open browser action; if the browser cannot reach back, paste the address it ends on or change to the device-code method.
The separate `rui auth login chatgpt` command still opens a browser automatically; add `--device-code` to that command to sign in with a code instead.
A code sign-in needs Codex device code authorization turned on in ChatGPT security settings first, or your workspace admin to allow it; keep the code private.
The [Host guide](host.md#run-in-the-foreground) covers signing in from scripts.

## Connections and usage

Open **Settings › Connections › Add connection** to choose a provider. Signing in with ChatGPT replaces the shared login for that sign-in method.

Rui saves a new OpenAI key under `openai` when that name is available. If `openai` already uses Responses at the standard OpenAI endpoint, Rui updates only its credential. If a gateway or another format uses that name, Rui leaves it unchanged and picks a free name such as `openai-2`.

Choose **Anthropic API key**, paste the key and select **Save connection**. Restart the Host when prompted to activate the connection. Existing chats keep their original connection and model.

Choose **Custom connection** to name and configure an endpoint. Under **Request format › By model**, add, edit or remove model patterns. Rui uses the first match and sends unmatched models to **Other models**. **Add connection** and **Sign in again** both preserve your existing defaults.

**Test connection** samples up to six groups of models. Each model request may incur a charge. Testing existing rules or an Anthropic key sends up to six requests. If a rule fails, **Find formats** can try other formats. Testing a custom connection without rules does this automatically. Either search can send up to **18 model requests** (six groups × three format families). Review the suggested rules before saving.

Open **Settings › Connections** to check usage and reset times.
Open a ChatGPT connection to choose **Check**, **Sign in again** or **Sign out**. `codex` is the device-code sign-in and `chatgpt` is the browser sign-in. Each local sign-in is shared by the Hosts that use its credential file.
Device-code usage appears after the connection answers a turn. Browser sign-ins report usage when a limit is hit.
Use the chat’s **Account** row to switch connections.

## Keys

Open **Settings › Keys** for the shortcut reference. Press End then Enter from the overview to open Settings.

The page lists every shortcut, with the shortcuts that work on one screen under that screen's heading: **Connections**, **Sign-in**, and **Chat with Host stopped**. Each letter there is the key that acts on that screen, for example `c` checks a connection and `r` starts the Host on a stopped chat.

## Commands

At the chat prompt, type `/` to see available commands and skills.
Use `/requests` and the failed-send details to recover a submission.

Click a tool heading to see its saved output, including any exit code.

Ctrl+C closes the client without stopping background work; unsent draft text is lost. Ctrl+D also leaves where the current input accepts it.

Select **Settings › Version** to check for and install a stable release.

Upgrade installs the latest published stable release and uses the same restart-all owner as `rui host restart --all` for every eligible running same-user Host.
Restart may interrupt Sessions across all eligible same-user Hosts, even when you set `--store`. With no running Hosts, Rui only installs the release.

## Read the sidebar memory figure

**Rui footprint** adds this terminal’s memory to its Host’s memory when the Host can be read. A narrow sidebar shortens the label to **Footprint** or shows just the size. **Settings › Memory** shows tool processes separately when available.

On Linux, Rui adds anonymous resident pages, resident shared memory and swap. The RSS column in `ps` includes file-backed pages such as executable code and excludes swap, so the figures can differ in either direction. On macOS, Rui uses the system’s physical footprint.

## Record slowdowns

Open **Settings › Profiling** and choose **Timings** to record timings in this terminal or **Timings + memory** to include memory samples. Or run `rui profile enable` before starting the terminal client. Profiling is off by default. The choice persists across launches under the same home directory until you turn it off. Reopen Settings to refresh the saved mode, timing storage usage and Host status.

Rui records timings locally in `~/.rui-profile/profile.bin`. It requests Host timings only for the participating client’s own requests. The recording excludes chat content, keystrokes, paths, credentials and real identifiers. Rui uploads nothing. Automatic hang reports work independently.

```sh
rui profile status
rui profile read --last 200
```

Read while recording. `status` reports the location, bytes used, limit, record count, oldest and newest timestamps in Unix milliseconds, and gaps. `enabled` is the saved preference. A separate CLI process cannot verify a running terminal’s writer, so `local_writer` is `unknown` there. Check Settings in the affected terminal. A recording failure shows as incomplete and Rui warns if losses cannot be saved at shutdown. The on-disk counts exclude unflushed measurements and losses until the writer recovers. `evicted` counts records replaced as the file filled. `dropped` counts missed measurements. `read` prints a JSON status line followed by up to the requested number of timing records (default 100, maximum 100000). Durations are in nanoseconds.

`host` reports coverage since enabling or clearing. `pending` means no results yet, `partial` means only client timings have arrived, `observed` means Host timings arrived for all measured attempts, and `mixed` means some attempts lack Host timings. Line connections record client dial and retry activity only. HTTP requests can return Host timings when the Host verifies the same local user. Missing, unmatched or unsupported replies produce `host_unavailable`.

Group HTTP records by `participant` and `attempt`. These random numbers carry no Session or Store identity. For native HTTP attempts, `request` names the operation, such as `inspect_session` or `activity_page`, even when Host timings are missing. Older recordings, SDK timings and unknown operations omit `request`. `host_queue` measures the wait from parsed ingress to handler preparation. `host_handler` includes `host_store`, which measures synchronous Store queue calls, including waiting and batching. A long client wait alone cannot identify the cause. Use `start_ns` only within a participant. Host durations have no client start timestamp.

`task_wait` runs through worker completion, `task_receipt` measures the delay to join and `task_apply` covers applying a result. `input_to_write` starts at the first coalesced input that requests a redraw and ends at the first successful write of that frame. `skills_to_write` starts at the skills request and ends at the first successful write of the result frame. A redraw that produces no output records neither timing. Later terminal commands do not count. The terminal may display those bytes later. The last in-memory batch can be lost on abrupt exit.

When switching chats, the first write may show “Input ignored while opening chat.” Look for these timings within the same participant:

- `departure_settle` measures the old chat finishing outstanding work before returning control to the app.
- `switch_published` runs from the start of a pending switch until Rui commits a frame for the selected destination. `switch_cancelled` means Rui dropped the pending switch without committing that frame. Changing destinations while waiting keeps the same timer.
- The suffix `_input_rejected` on either switch phase means Rui rejected input at least once during that interval. It does not tell you which input or whether the notice reached the screen.

Compare `start_ns` and `duration_ns` to see which intervals overlap. A switch can start after the old chat settles. Neither timing measures the entire delay from a keypress to seeing the new chat.

The default limit is 256 MiB across participants. Oldest records go first. To choose another limit on empty history, run `rui profile enable --limit-mib 512` (1 to 4096 MiB). To keep existing history, choose **Off** or run `rui profile disable`. To erase history, disable recording and then run `rui profile clear`.

### Record memory during terminal activity

Choose **Settings › Profiling › Timings + memory** or run `rui profile enable --memory` before starting the terminal. This enables timings and adds a **separate 1 MiB limit** for memory history in `~/.rui-profile/memory.bin`, shared by participating terminals. The timing limit stays unchanged. Switch to **Timings** to stop memory sampling while keeping timings active. Choose **Off** to stop both. Both choices keep existing history. When recording is off, `rui profile enable` starts timings alone. The SDK recorder only records timings.

```sh
rui profile enable --memory
rui profile status
rui profile memory --last 100
rui profile disable
```

`status` includes `memory_profile`. `profile memory` prints a `memory_status` line followed by memory records, newest batch last. `profile read` still prints only timings. `disable` stops both recordings and keeps their histories. `clear` clears both and preserves enabled modes.

Reading a previous memory history leaves the file unchanged. The first new memory sample upgrades the file, keeps the newest samples that fit in 1 MiB and counts discarded samples in `evicted`. The extra fields mean fewer samples fit. Older samples show `null` for the new fields. Use the newer client to record, inspect, disable or clear profiling after the upgrade. An older client can mistake the new format for damage and suggest clearing history. Check with the newer client before clearing anything. Clearing removes both histories. Clients that predate memory profiling can invalidate the history when disabling or clearing timings. In that case, use the newer client’s `clear` command to remove the inaccessible history.

Each memory row represents one active terminal writer batch. `trigger` names a timing in that batch, with priority for input and chat switches. `timing_records` counts the grouped timings. Use `participant` and `trigger_ns` to find the interaction in the timing history. An `attempt` links the Host reading to its own request, which may differ from the trigger. A random `host.lifetime` changes when the Host restarts. These labels contain no process or Session IDs.

- On Linux, `linux_display_bytes` includes anonymous resident memory, resident shared memory and swap. `linux_swap_bytes` is already included. `linux_private_dirty_bytes` is a separate resident-page measure. On macOS, use `macos_phys_footprint_bytes`. An unavailable measurement is `null`.
- `roster.count` counts chats in the active list. `roster.capacity` counts hash table slots, including empty slots. Compare `roster.rows` and `roster.row_capacity` to see how many rows the terminal holds and how many fit in its current row buffer. The active list can include more chats than fit on screen. If the writer is busy when a frame reports the list, `roster` is `null` until a later frame supplies a complete reading.
- `allocator_in_use_bytes` and `allocator_reserved_bytes` describe the C allocator under `terminal` and `host.memory`. They come from glibc on supported Linux systems or the malloc zones on macOS. Reserved space includes space in use. Zig page allocations, including the terminal’s screen buffers, fall outside these figures.
- `host.sqlite_cache_bytes` measures the primary SQLite connection’s page cache. It is `null` on MySQL. This cache can overlap allocator usage. Compare how these numbers change over time instead of adding them together.
- `host.held_mcp_tasks` counts remote tasks that Rui still tracks, even when `occupied` is zero. `occupied`, `listing`, `indexing` and the cumulative `heap_release_attempts` describe the last published execution wait boundary. Each attempt counts one glibc trim call regardless of how many pages it returned.

The terminal samples itself on the existing writer after activity. The Host samples itself on intake workers for verified local requests, skipping discovery and protected controls. A fresh reading delays that reply. The Host can reuse a sample for 250 ms across clients. The dispatcher reports the cache and task count separately. Check `host.work_sampled_ns` for their age. These values may be unavailable on the first request or when the Host runs an older version.

Check `sampled_ns` and `sample_cost_ns` for time skew and sampling cost. The two processes are sampled separately. A brief peak can fall between readings, and an idle interval may have no samples. A missing `attempt` means no Host sample was requested in that batch. An attempt with `host` set to `null` means a request lacked a usable sample. Check `dropped` and `evicted` for additional gaps.

## Chat info

Click a conversation’s Session footer line to open the info panel above the input.
Use `rui session inspect` or TypeScript Session status to read allowed and loaded names; `rui session inspect --profile full` also reports each model operation’s frozen `offered_tools`.
Use `rui session configure --session ID --connection NAME` to move a chat to another connection, even one that uses a different API format. A Session with a client clock for persistent reasoning needs a connection that supports the same clock.
While an original submission is held unresolved or rejected, the footer’s **details** control opens its separate repair and identity page, not chat info.
An environment-too-large notice also has clickable **details**.

## Approve Bash commands

By default, Bash runs without asking (`bypass`).
To review each command first, click the Session footer line to open chat info, select **Permissions**, press Enter and choose **ask first** before your first request in each new Session.

Review the proposed action and choose **Allow once** or **Deny**.
If you were drafting when the request arrived, press Esc to show the choice.
Your draft stays intact and typing does not authorize the action.

All viewers see the same next decision for a Session.
After you allow a call, the next decision waits until the tool takes the call or the Action ends.
The first call can still be running when the next one starts.
Deny affects only the selected Action.

## Long-running Bash commands

Rui can move a running Bash command to the background after `execution.backgroundAfterMs` milliseconds (30 seconds by default).
The original tool call returns a receipt with the Action ID, and the same command keeps running.
Rui delivers the final result to the agent as new input and can wake an idle Session.
The agent can end its turn while the command runs and receive the result later.

Bash has a separate execution deadline, set by `tools.bash.timeoutMs` (five minutes by default).
For a command that needs longer, ask the agent to set `timeout_ms` on the Bash call.
The budget starts when the process starts and includes time the command spends waiting inside the shell.
Output and backgrounding leave the original deadline in effect.
At expiry, Rui terminates the process group.
For CLI inspection and progress updates, see [Read an Action](scripting.md#read-an-action) and [Publish progress from Bash](scripting.md#publish-progress-from-bash).

## Input

You can edit and paste multiline text at the prompt.
Press Ctrl+_ or Ctrl+Z to undo the last Ctrl+U, Ctrl+K, Ctrl+W or text paste and restore the caret. A multiline paste counts as one edit.
Moving the caret keeps undo available. Typing, sending, recalling a message or switching chats clears it.

On an empty prompt, ↑ brings back the last message you sent, for editing, and ↑ again goes further back; ↓ goes forward, and past your newest message the prompt is empty again.
In a multiline prompt, ↑ and ↓ move the caret between lines; on the first or last drawn row they bring back an earlier or later message instead, even when the prompt holds typed text.
Typed text is set aside while you browse and comes back when ↓ passes your newest message.
When the draft's images show as thumbnails above it, ↑ on its first row selects them first (see Images below).
Sending a message discards the set-aside text.
Arrow keys never scroll the chat; use PgUp, PgDn or Shift+↑/↓ for that.
Ctrl-N starts a new chat from the overview or from an open chat.
Messages from other Sessions never come back this way.
When a command or skill row is highlighted above a nonempty draft, Tab accepts that drawn row through the same path as Enter.
A complete command can run immediately; a command that needs an argument fills its name and a space.
Otherwise Tab moves focus through the footer.
For input longer than 64 KiB, redirect a file into `rui session send --session ID < FILE`.
When a failed reply offers retry, press Ctrl-R or click the hint. Rui tries the saved conversation again with the current Session settings and keeps your draft. If a submission is uncertain, Ctrl-R first recovers that submission with its original key.

## Screen and scrolling

The conversation uses the full terminal screen.
When you exit, your shell's screen returns as it was, and conversation text does not stay in your terminal's scrollback.

Scroll with PgUp, PgDn, Shift+↑/↓ or the mouse wheel.
Keep scrolling up to read older conversation in the same feed.
Rui loads rows needed for the visible feed and your scroll before fetching an optional title from the first message; it loads extra rows around the feed afterward.
While you are scrolled up, `↓ N new` counts arriving rows; click it to return to the end.
At the latest messages with text in the prompt, Esc shows "esc again to clear"; a second Esc in a row clears the prompt, and any other key cancels that.
Otherwise Esc returns to the latest messages, and from an empty prompt there to the overview.
← with the caret at the very start of the prompt also returns to the overview, and keeps what you typed as the chat's draft.
Ctrl-End, or End on an empty draft, returns to the latest messages and stays in the conversation.

Normal exit, Ctrl-C and SIGTERM restore the previous screen.
SIGKILL and native crashes cannot run cleanup.
If that happens, run your terminal's reset command.

### Diagnose a frozen terminal

After a freeze, even after restarting Rui, check the latest local records from a shell.

```sh
tail -n 10 "$HOME/.rui-tui-stalls/records.jsonl"
```

Rui samples progress every quarter second. If the interface makes no observed progress for two seconds of awake time, Rui tries to save a record while the window is still stuck.
The normal idle loop keeps ticking. A slow reply in a responsive window produces no record.
A pause of the whole process can stop the observer too. A missing file can also mean Rui exited too quickly or could not write privately.

`unix_ms` is the observation time in Unix milliseconds. `awake_ms` estimates how long progress has stopped.
`recovered` is false at detection. A later true record means the observer saw progress resume.
`phase` gives the last observed operation, a clue to where to investigate. `input` means routing events, `dispatch` includes periodic work, `render` means drawing, `write` means waiting on terminal output and `host` means joining a client task.

All Rui terminals for the same home directory share the file. Rui keeps the newest complete records that fit in 16 KiB, with one temporary file of the same limit during replacement.
Rui never sends these records or writes them to the Store. They contain no keys, conversation text, identifiers or stack traces.

## Sessions

Rui calls a saved conversation a **Session**.
Select **+ New Session** to start one, or select **Archived** on that row to find archived Sessions.
Click and release on a Session name to open it. Click the arrow or count next to a parent Session to show or hide its descendants.
With the parent Session highlighted, press Alt-Left to collapse it or Alt-Right to expand it.
Leaving an empty chat hides it from the list, but it remains available through CLI list, inspect and resume.

If a Stop fails before upload or is still queued when you leave, the overview reports that it was not sent.
If the Host may have received the Stop but Rui has no reply, the overview marks it unconfirmed.

When Rui prints a saved request handle on exit, use `rui request inspect HANDLE` to check the request.
If the Host accepted a Session Stop and completion is pending, check again later.
For a tool Stop, [read the Action](scripting.md#read-an-action) to see its final result.
Use `rui request recover HANDLE` only to resend the saved request.
If the Host never received a Session Stop or archive request, resending it can stop newer work.

To stop every Session that Ctrl-X could stop at once, run `rui session stop --all`.
Sessions the stopped Session messaged keep running.

If the title looks misaligned, try IBM Plex Mono. Set `NO_COLOR` to keep your terminal’s background.

```sh
rui session resume SESSION_REF     # an exact Session
rui session list                   # active Sessions in this Store, as JSON
```

Existing Sessions keep their saved settings, including approval mode and model.

### Select several chats

In **Chats**, press Space to select or deselect the highlighted row. Move with ↑ or ↓ and press Space again to add another row. Hold Shift with ↑ or ↓ to extend a range. Esc clears the selection. Opening a chat also clears it.

Ctrl-click toggles a row. Shift-click selects a range. These gestures depend on which modifiers your terminal forwards. On macOS, Command-click works if the terminal sends it as Ctrl-click.

Press a key or click an action above **Settings** to apply it immediately.

| Key | Action | Scope |
| --- | --- | --- |
| A | Archive | Selected rows and the chats inside selected collapsed groups |
| X | Stop | Same as Archive |
| P | Pin | Selected rows only. If all are pinned, unpin them instead. |

Expand a group before pressing A or X to act on the parent alone. Collapsing a group clears individual selections inside it. Scrolling keeps your selection.
If an action fails for some chats, Rui reports the error and keeps the failed selection for retry.

### Pin Sessions

Enter `/pin` or `/unpin` in a chat, or right-click or Option/Alt-click its Session row to toggle the pin.
Pins persist across Host restarts. Archiving clears the pin.

From a script, use these commands.

```sh
rui session pin --session SESSION_REF
rui session unpin --session SESSION_REF
```

### Archive Sessions

Drag a chat row to **Archived**. The destination tab lights up and shows `>` when you start dragging. Dragging a selected row archives the selection. Dragging an unselected row leaves other selections alone. Both include the chats inside collapsed groups, just like **A**. Expand a group first to archive only its parent. Separately pinned branches stay separate.

Press Esc to cancel a drag and keep your selection. If the group changes during the drag, check its contents and drag again. To archive just the open chat, use `/archive` or **Archive** in Chat info.

Select **Archived** on the **+ New Session** row to find archived Sessions. Highlight one and press **R**, click **R Restore**, or drag it to **Chats**. Each restores only that chat.

Archive keeps history, saved results, settings, and files.
Opening an archived Session does not restore it.
Sending a new Message restores it, but a Message sent while it is still archiving is rejected.
A child’s result waits for the parent to finish archiving or importing, then restores the parent if archived and wakes it.
A child’s confirmation of its parent’s Stop appears in Activity without waking the parent.

From a script, use these commands.

```sh
rui session archive --session SESSION_REF
rui session list --archived
rui session list --include-archived
rui session unarchive --session SESSION_REF
```

`rui session list` shows Sessions from every project in the selected Store. Changing folders does not filter the list. If you used `session list --all`, drop `--all`.

## Paste an image into chat

Copy an image and use your terminal's usual paste shortcut, such as Cmd+V on macOS. Rui detects support for terminal clipboard paste events automatically. If no image appears, press Ctrl+V in the composer, or Alt+V where the terminal keeps Ctrl+V for its own paste, as Windows Terminal does. The fallback uses the macOS clipboard, `wl-paste` or `xclip` on a local Linux desktop, or the Windows clipboard through `powershell.exe` under WSL, where a copied image file also works.

Each pasted image appears above the draft as a thumbnail or a label such as `[Image 1]`. Press Enter in the draft to send the images with any text you typed.

Click a thumbnail to open the viewer. When the composer shows thumbnails, press Up from the first line of the draft to select the last visible attachment. Use Left and Right to choose an attachment, then press Enter to open it. An attachment without a preview shows its label and has no zoom controls.

- At Fit, use Left and Right to browse draft images.
- When the terminal displays the image, press `+` or `-` to zoom around the center. Scroll over a detail to zoom around the pointer.
- While zoomed in, drag the image or press the arrow keys to pan. Press Esc to fit the whole image again.
- At Fit, press Esc to close the viewer. You can also click the controls at the bottom of the viewer.

To remove an attachment, close the viewer and click the ✕ beside the image in the composer. With an attachment selected, press Backspace or Delete to remove it, or Down or Esc to return to the draft. Backspace at the start of the draft removes the last attachment even when only labels appear.

Rui accepts still PNG, JPEG, GIF and WebP images, up to 1,499 images and 384 MB in one message. GIF and WebP attachments show a label in the terminal, like JPEG. Animated images are refused. While you write, Rui keeps pasted images in a private folder in your home directory and deletes them once no draft holds them.

## Models

Run `rui session configure --help` to see the bundled list for Rui’s default connection without a Host or credentials.
Open the model picker to see what your connection offers. A gateway can use a [different catalog](host.md#choosing-a-model-catalog) even if it speaks the same API.

Pick the default model from **Settings › Model**. An unlisted model uses fallback limits.

To switch an existing Session within its provider, select **Model** in chat info, or run `rui session configure --session SESSION --model ID`.
The next model request replays visible conversation without the old model’s private reasoning or compacted state.
This preserves the Session and its attached agents, but costs one cache miss.

To change the saved default from the shell, run `rui defaults configure --model ID`.
To remove it, run `rui defaults configure --clear-model`.

## Defaults for future Sessions

App settings changes saved defaults without changing existing Sessions.
From the shell, see `rui defaults configure --help`. In a chat, use `/setup`.
`rui defaults inspect` reads the saved defaults.

Signing in with `rui auth login PROVIDER` saves that provider as the default when none is saved.
With `rui auth login chatgpt`, either sign-in method also replaces a saved default of the other and keeps the model saved with it, since both sign in to the same ChatGPT account: new Sessions use the one logged in last, and Sessions already open keep theirs.

To keep several ChatGPT accounts at once, add `--connection NAME` to the login (`rui auth login chatgpt --connection work`, with `--device-code` for a code). The sign-in lives in its own file (`~/.config/rui/NAME.json`, or `RUI_NAME_CREDENTIAL_FILE`), leaves the default sign-ins and the default for new Sessions alone, and is served once a connection of that name with an `oauth` (browser) or `openai-device` credential is in the Host settings ([Connections](host.md)). `rui auth logout chatgpt --connection NAME` ends that one account only. NAME starts with a lowercase letter, then lowercase letters, digits and `-`, and is not `codex` or `chatgpt`.
Any other saved provider stays; the sign-in says so and names the command that changes it, such as `rui defaults configure --connection chatgpt`.
Existing Sessions keep their provider.

## Notifications

When the terminal running Rui is out of focus, the overview or an open conversation sends a desktop notification when a Session finishes, fails or needs approval. iTerm2, kitty, WezTerm and Ghostty show it as a desktop notification and foot through its notify command.
Other terminals, and tmux, get a bell.
Rui learns about focus only from the terminal's focus reports, so a terminal or multiplexer that sends none gets no notifications.
In tmux, set `focus-events on` to get them.
To turn them off, run `rui defaults configure --notifications off`, or enter `/setup --notifications off`.

## Context compaction

When model context grows too large, Rui compacts it.
Compaction never deletes saved conversation history.
Use `rui session inspect --session SESSION` to see the effective threshold.
A context-overflow error from the provider can still start compaction.

To change the threshold for the current Session, use the shell:

```sh
rui session configure --session SESSION --compaction-trigger 200000 --output-reservation 8000
rui session inspect --session SESSION
```

The trigger is an estimate, not a limit on message size.
The output reservation adds headroom to that estimate.
It does not guarantee an output budget.
Rui never truncates messages to fit.

To return to the provider and model defaults:

```sh
rui session configure --session SESSION --compaction-trigger default --output-reservation default
```

Omitting either flag keeps its current setting.
Changes apply to new model requests, not to requests already admitted.
Scripts use the same flags with `rui session configure`, and `rui session inspect` reports the effective values and overrides.

If the retained input still cannot fit after compaction, the request fails with an error.
Rui does not compact unchanged input again.

### Recurring reminders

Ask Rui to remind the Session at a regular interval, for example every 10 minutes to check a running job.
The model can call `timer` with `interval_minutes` from 1 to 720 and a nonempty `message` of up to 4,096 UTF-8 bytes.
The first tick is due after a full interval. Once the Action is in the background, later ticks deliver the message as new Session input.
The timer runs for up to 24 hours on the current Host. Missed ticks may be skipped.
Use the usual Action stop control to end it early.
The timer holds one Active Capacity credit while it runs. If all credits are occupied, a reminder can queue until a credit frees up for the model.

### Watch GitHub activity

Use `watch_github` with a GitHub.com URL to follow a pull request, issue, Discussion, comment, workflow, run, job, check, commit, branch or repository.
For example, to follow CI on the latest head of a pull request, pass this tool input.

```json
{"url":"https://github.com/owner/repo/pull/42","only":["ci"]}
```

For a standalone Discussion, use `{"url":"https://github.com/owner/repo/discussions/434"}`.
The default watch reports changes to the Discussion, including its answer, category and lock, and new, edited or deleted comments and replies. Closing the Discussion ends the watch.
Use `"only":["discussion_comment"]` to follow just the conversation. `comment.parent_id` is null for a top-level comment and the parent comment’s ID for a reply.

The first observation establishes a baseline. An execution that has already completed returns its outcome immediately.
In the foreground the first matching change ends the call. In the background changes arrive as Session input.
You can stop the Action at any time. Stopping the Host leaves the watch indeterminate. Start a new watch to resume observation.

Use `{"describe":{}}` to list targets without contacting GitHub.
Use `{"describe":{"target":"pull_request"}}` for defaults and `{"describe":{"event":"check_run"}}` for filter fields.
`only` replaces the defaults, `include` adds selectors and `exclude` removes matches last.
Use `until` for future events that end the watch even when excluded from normal delivery.
A natural terminal event always ends the watch. Set `timeout_ms` to limit the duration.

This example adds skipped checks to the default pull request events.

```json
{
  "url": "https://github.com/owner/repo/pull/42",
  "include": [{"event":"check_run","match":{"check_run":{"conclusion":"skipped"}}}]
}
```

The watch uses the selected GitHub CLI account. Supply `account` when several are available.
GitHub activity that starts and disappears between observations can go undetected.
`watch.degraded` identifies a source Rui cannot observe. `watch.recovered` reports when observation resumes.

### Loading tools on demand

The built-in catalog, in name order, is `bash`, `configure_mcp_server`, `find_tools`, `list_mcp_servers`, `list_models`, `message_agent`, `read_image`, `read_transcript`, `search_sessions`, `skill`, `start_agent`, `stop_action`, `timer`, `watch_github`, `web_search`.
Fresh CLI and TUI Sessions allow and load every built-in tool, except `read_image` when images are unsupported and `web_search` when the connection cannot run it.

When you omit `--tools` on a new Session, future model requests follow additions and removals in Rui’s default tools. A child stays within the tools its parent allowed at creation. Older Sessions keep their saved lists. Retrying an existing request keeps its original tools.

Set `--tools` to the tools a Session may use, and `--loaded-tools` to offer its model a smaller
initial subset.
A strict subset must include `find_tools`, so the model can discover the remaining tools.
For example:

```sh
rui session configure --store "$RUI_STORE" --session "$RUI_ADDRESS" \
  --tools bash,find_tools,message_agent,read_transcript,skill,start_agent,stop_action,web_search \
  --loaded-tools bash,find_tools
```

The model calls `find_tools({"words":"transcript message"})` to load up to eight
available tools whose saved names or descriptions contain either search word,
ignoring ASCII case.
Words are split on ASCII spaces; supply one to eight, at most 64 bytes each.
The result lists loaded names and description previews.
They become callable on the next request.
Searches that find nothing report how many tools remain unloaded.

### Managing MCP servers

Open **Settings → MCP servers** or type `/mcp` in a Session. Choose **Add server** and paste a URL or startup command. Press Enter to review the suggested name and connection details. Choose **Advanced** for credentials, a working directory or environment variables. Rui only starts a local command when you choose **Save and run**. Select a server to inspect its tools, edit it, sign in, reload, disable or remove it. **Refresh** reads the current status. **Reload** asks the server for a fresh tool list.

These changes apply across the Host without restarting it. Disabling a server keeps its configuration and sign-in. A server that cannot connect stays in the list. When you replace a working server, Rui keeps the previous connection available until the replacement lists its tools. Calls already in progress can finish on their original connection.

```sh
rui mcp add docs https://docs.example.org/mcp
rui mcp get docs
rui mcp update docs --config-file docs.json
rui mcp disable docs
rui mcp enable docs
rui mcp remove docs
```

The file contains one server object, such as `{"stdio":{"command":"docs-server","args":["--stdio"]}}`. `rui host start` saves changes in the Host settings. A foreground Host started with `rui host serve`, including one started by the TypeScript SDK, keeps live changes until that Host exits.

In a new Session with the default tools, `find_tools` can search servers added while the Session is open. The model receives matching tool schemas on the next request. Explicit tool lists, including those on restricted child Sessions, continue to limit discovery. Sessions created before this feature keep their saved tool lists.

`list_mcp_servers({})` shows the servers on this Host. Pass `name` to check one server’s connection, sign-in and tools.
`configure_mcp_server` changes a server for every Session on the Host. In `ask` mode, Rui asks for approval before making the change. In `bypass` mode, it proceeds immediately.

Give `operation` and `name`. For `add` or `update`, include the complete `config` object as it would appear under `tools.mcp.NAME`. Use environment variable or file references for secrets.
`update` replaces the configuration and preserves the enabled state. Other operations are `enable`, `disable`, `remove`, `reload`, `sign_in` and `sign_out`.
Omit `name` with `reload` to reload all servers. For `sign_in`, open the returned link and check progress with `list_mcp_servers`.

### Discovering models and presets

`list_models({})` lists models for the calling connection and names the Host's configured connections and presets.
Pass `connection` to inspect a named connection, or `model` to check a model ID across active connections.
To request new listings, set `refresh` to `true`. Repeat the query with `refresh` omitted to check the result.
A model match is confirmed after a successful live listing if Rui has no recorded refusal for it.

For an attached or standalone agent, give `start_agent` a `spec.model` or a `preset` that supplies a model.
`spec.connection` overrides the preset's connection.
Without either connection, Rui checks the saved choice for that model or looks for a single match.
If several connections match, choose one explicitly.
Rui never substitutes the parent's connection for a missing or unavailable choice.
Before creating the Session, Rui checks that the Host serves the selected route. An explicit name that is missing from the Host and a configured connection that the Host cannot currently serve produce distinct launch errors.
The first model request uses the selected connection. The provider's response determines whether it accepts the request.

To add `list_models` to a saved Session, read both tool lists with `rui session inspect`.
Append `list_models` to `.session.tools` and `.session.loaded_tools` if it is absent.
Pass the two full comma-separated lists back to the same Session with `rui session configure`.
For example, if both saved lists contain `find_tools` and `start_agent`, run this command.

```sh
rui session configure --store "$RUI_STORE" --session "$RUI_ADDRESS" \
	--tools find_tools,start_agent,list_models \
	--loaded-tools find_tools,start_agent,list_models
```

## Skills

Rui advertises valid skills from your repository's `.agents/skills` and the Host user's `~/.agents/skills` when a Session is created.
A repository skill wins a same-name home skill; other roots, including `.claude`, are not scanned.
Each skill directory contains a `SKILL.md` with required YAML `name` and `description`.
Optional metadata cannot grant permissions or tools; `disable-model-invocation` is ignored.

Write `/NAME` anywhere in a Message to invoke that skill: the model reads its full current `SKILL.md` and absolute path right after your text, which stays as you typed it. A `/word` that names no skill, such as a path, stays text; see [scripting](scripting.md#invoke-and-reload-skills).
The model can invoke the `skill` tool when your chosen tool set includes it.
Skills run nothing on load and do not bypass approvals.
Use `/reload-skills` in chat or [the CLI reload option](scripting.md#invoke-and-reload-skills) to refresh this Session's advertised names, descriptions and paths without starting a model turn.
Only changes append a new catalog instruction; editing only a body needs no reload before the next invocation.
Earlier catalog instructions and invocation results stay unchanged, and skills receive no special retention during compaction.

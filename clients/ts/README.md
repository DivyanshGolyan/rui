# ruicode (TypeScript client for Rui)

Run 4,500 durable agents at once from your app in 30 MB.
[What that number measures](https://github.com/DivyanshGolyan/rui/blob/main/docs/memory.md).

`ruicode` starts a Rui Host as a child of your process and talks to it over its local socket.

```ts
import { Rui } from "ruicode";

const rui = await Rui.connect({
	store: { sqlite: { dir: "/var/lib/myapp/rui-store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: process.env.OPENAI_API_KEY! } },
	tools: {
		bash: { timeoutMs: 60000 },
		mcp: { drift: { url: "http://127.0.0.1:3000/mcp", bearerToken: process.env.MCP_TOKEN!, callTimeoutMs: 30000 } },
	},
}, { binary: "/path/to/rui" });
rui.on("exit", ({ code, signal, restarting }) => console.warn("rui exited", { code, signal, restarting }));
// ...
await rui.close();
```

## Install

Run `npm install ruicode`.
The `ruicode` package carries the client.
The `rui` executable comes from the platform package beside it
(`ruicode-linux-x64`, `ruicode-linux-arm64` or `ruicode-darwin-arm64`, installed as optional dependencies).
npm refuses to install `ruicode` on Windows; on other systems without a platform package, `Rui.connect` refuses with `RuiUnavailableError` and names the supported platforms.
Pass `binary` in the second argument to `Rui.connect` to name one yourself.

Bundled and custom binaries and their child Host launch are application-owned.
Standalone client Upgrade does not mutate npm packages or blindly stop an application-owned Host, and reports installation separately from activation.
There is no HTTP installer endpoint or background update polling; update the application's dependencies and lifecycle explicitly.

## Host settings and migration

Start a Host with `Rui.connect(settings: HostSettings, options?: ClientOptions)`.
Remove `workspace` from Session settings, presets, Pi import plans, and list options. Remove `env` from `session.send` options.
JavaScript callers that still pass these fields get a `TypeError` before the SDK sends a request.
Host launch settings and named MCP server settings remain independent of Session messages.
`HostSettings` is derived recursively from the generated settings schema, not a second list of supported Host options.
Configure providers, network access, execution, tools, and the Store here. `tools.bash` sets the bundled shell interpreter and timeout. It does not grant a Session the `shell` tool.
For example, `providers: { codex: {} }` uses the Codex Adapter's saved sign-in.
Likewise, `providers: { chatgpt: {} }` uses the ChatGPT Adapter's saved sign-in (not an API key).
To select another private saved sign-in file, use `providers: { chatgpt: { credentialFile: "/private/chatgpt.json" } }`.
For example, a sign-in provider, MySQL, MCP and a preset can share one start:

```ts
const rui = await Rui.connect({
	store: { mysql: { url: { env: "MYSQL_URL" } } },
	providers: { chatgpt: {} }, // Or { credentialFile: "/private/chatgpt.json" }.
	tools: { mcp: { drift: { url: "http://127.0.0.1:3000/mcp" } } },
	presets: { drift: {
		connection: "chatgpt", model: "gpt-6.1-sol", effort: "low", compactAt: 100000,
		tools: ["drift_tool"], permissionMode: "bypass",
	} },
});
const session = await rui.sessions.create({ preset: "drift" }, { idempotencyKey: "drift:1" });
```

The client defaults omitted or null `interface.dir` to its private temporary directory and omitted `interface.lifetime` to `"stdin"`; an explicit non-null directory or `"stdin"`/`"detached"` lifetime wins.
It sends the document to `rui host serve --settings -` using a four-byte big-endian byte length followed by UTF-8 JSON, not argv or environment flags.

Client options such as the binary path and lock wait go in a separate second argument:

```ts
await Rui.connect({
	store: { sqlite: { dir: "/data/store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: "secret" } },
	network: { caFile: "/trust.pem" },
	tools: { mcp: { drift: { url: "http://127.0.0.1:3000/mcp", bearerToken: "token", callTimeoutMs: 30000 } } },
	execution: { paused: true }, presets: {},
}, { binary: "/path/to/rui", lockWaitMs: 5000 });
```

`options.lockWaitMs` defaults to 120000 ms.

To profile a client, run `rui profile enable`, then pass `{ profile: true }` to `Rui.connect`.
The SDK starts a local `rui profile record` helper using the same binary as the Host.
It records HTTP attempt times, retry delays and available Host queue, handler and Store times
in the shared local recording. A `host_unavailable` record marks missing Host timings.
SDK client and retry `start_ns` values use Node’s `process.hrtime.bigint()` clock, whose origin is arbitrary.
Compare them only within one participant. Concurrent requests can finish and reach disk out of start order.
Startup probes and persistent Line traffic are outside this coverage.
Use `rui profile status` to see disk usage and `rui profile read` to inspect recent records.
Call `await rui.close()` to flush pending timings. `rui profile disable` stops recording across clients.
Reconnect after clearing history or enabling again. If recording is disabled or the helper is unavailable,
the SDK emits a warning and requests continue without profiling. A failed final flush also warns that timings may be missing.

Secret strings are a TypeScript input convenience: the pipe serializer wraps each as `{ value: "secret" }`.
Explicit `{ value: "secret" }`, `{ file: "/private/key" }`, `{ env: "NAME" }`, and the generated owner/default forms are also accepted where the schema allows them.
Literal values are permitted only for pipe-origin documents, never settings files.
The child inherits `PATH`, `HOME`, `TMPDIR`, the proxy variables (`https_proxy`, `HTTPS_PROXY`, `no_proxy`, `NO_PROXY`) and the trust variables (`SSL_CERT_FILE`, `SSL_CERT_DIR`) its transport reads (`TRANSPORT_ENVIRONMENT`, generated from the Host), plus only the environment variables explicitly named by secret `{ env: ... }` sources in the document.
So a Host started behind the application's proxy or private CA reaches its provider and models.dev; a proxy URL that is not `http://` refuses the start with `proxy_unusable`.
Other application and provider-override environment variables are not inherited.
Node can pass environment names only as Unicode strings: a non-UTF-8 byte name is refused with `settings_invalid` and its leaf path rather than silently selecting another key; use a file source instead.
Literal keys, tokens and MySQL URLs travel only in stdin, never argv, environment or disk; an explicitly selected environment source is inherited instead.
The client erases its mutable serialized buffers after writes and on close or failed connect; JavaScript strings, including caller-owned inputs and temporary JSON strings, cannot be reliably erased.
Do not log settings or enable process dumps around secrets.

OS-byte paths and secret-source environment names accept `string`, `Uint8Array` (including Node `Buffer`), or the generated closed `{ hex: "2fff" }` form.
Strings keep their UTF-8 encoding; byte arrays become lowercase hexadecimal objects without lossy decoding.
The client uses a private symlink alias for socket transport when a caller chooses an interface directory, so non-UTF-8 interface bytes do not pass through Node's string-only socket path API.
The Host still applies each Adapter's path restrictions: byte-capable transport does not make a non-UTF-8 SQLite canonical Store identity valid.

`network.caFile` names a PEM file to trust exclusively instead of system CAs, on macOS as on Linux.
Omit it or use `null` for system trust; an empty string is not a reset and is refused by provider transport validation.
Relative paths use the Host's working directory, and a file that cannot be loaded or a peer that cannot be verified fails without falling back to system trust.
MySQL URLs have the form `mysql://USER:PASSWORD@HOST[:PORT]/DATABASE`.
For a Unix socket, use its percent-encoded absolute path in place of HOST.
MySQL TCP connections require TLS and verify the certificate chain and host by default. Append `?ssl-ca=/absolute/path/to/ca.pem` to trust only that PEM bundle. The path may be percent-encoded.

If a managed cluster cannot present a matching certificate, `?ssl-mode=encrypted-only` still requires TLS but skips both certificate chain and host verification. An active attacker can impersonate the database and read credentials and Store data. Use this mode only if you trust the network path. Rui never retries in plaintext. Choose at most one query option. Unix socket URLs accept neither.
The MySQL database must already contain the DDL from `rui store schema --engine mysql`.

The client waits for both the settings write and its own child's readiness receipt. It checks the exact instance and wire version over the socket before adopting a Host.
An existing Host in a caller-supplied interface directory is never substituted.
Only a missing socket (`ENOENT`) makes the client poll again. An inaccessible path fails startup immediately.
If the Host drops or refuses the readiness connection, the client waits up to 15 s for the child to exit and report a refusal.
If the child exits during this wait, the startup attempt fails with `RuiUnavailableError` and keeps the socket error as its `cause`.
If this was a replacement, waiting calls fail and the client schedules another restart.
If the child stays alive, the client sends `SIGKILL`, reports the socket error, and stops restarting.
A failed settings write gives the child up to 1 s to exit before `SIGKILL`. The attempt's `RuiUnavailableError` retains the write error as its `cause`.
In each case the client drains stdout after exit. A structured Host refusal takes precedence.
Readiness discovers the Host's canonical Store identity, which the client uses on subsequent requests; MySQL uses its stable opaque id, never the URL.
MySQL readiness also reports `innodb_doublewrite`, including `OFF`.
Shell commands the agent runs execute as your user; Rui is not a sandbox.

With the default `interface.lifetime: "stdin"`, the Host starts shutdown when your process ends. A `"detached"` Host keeps running.
`rui.close()` closes stdin and also sends `SIGTERM` to a detached Host.
If the child still runs after 15 s, the client sends `SIGKILL` and waits for exit. Forced termination leaves Host cleanup unconfirmed.
`close()` has no completion deadline. Repeated calls share one promise that resolves after the exit event and client cleanup.
The client removes only its own temporary directory and leaves a caller-supplied interface directory intact.

After each child exits, the client waits up to 1 s for stdout to drain so it can check for a final Store fence.
This includes replacements that exit before readiness. Calling `close()` during that wait keeps the original deadline.
The client emits `exit` once per child. The `restarting` flag reports its plan at that point. An exit listener can still cancel the restart with `rui.close()`.
If the Host exits on its own, the client restarts it, waiting 0.5 s and doubling up to 30 s.
On automatic restart, the client passes `--paused true` for `rui.pause()` or `--paused false` for `rui.resume()` to `rui host serve`. The last request wins even if its reply was lost.
A request made during the restart delay also sets how the replacement starts. After launch, a new request reaches that Host when it is ready.
A fresh `Rui.connect()` uses the supplied and saved settings again.
The client retries other interrupted calls once the new Host is ready. It never retries MCP operations that change Host state.
If `rui.importHistory` loses an item reply, it asks the Host for the next ordinal before reading another item. It resends the item once if the Host still expects its ordinal. Otherwise it continues at the ordinal the Host returns.
Automatic restarts retry `store_locked` and `mysql_unreachable`.
If the Store fails, the client remembers the first fence even during close. See `RuiStoreFailedError` below.
For other failed attempts, waiting calls receive `RuiUnavailableError` with the startup error as its cause, even if an exit listener closes the client.
Initial connect still rejects `mysql_unreachable` immediately.

Errors:

- `RuiStartError { code, message }`: Rui refused to open, for example `store_locked` once `lockWaitMs` (default 120 s) has passed.
- `RuiRequestError { code, missing }`: Rui rejected one request. Its `message` is the Host's detail when it sent one, else the plain sentence the `rui` CLI prints for that `code`.
- `RuiUnavailableError`: the child is gone.
- A connection error from a Host that is still running surfaces after up to about 16 s: the client waits `CLOSE_GRACE_MS` (15 s) for the Host to exit, then up to 1 s for its stdout to drain. The wait exists so a late `store_fenced` line is never missed, so it is deliberate and not a hang.
- `RuiStoreFailedError` (`code` `store_failed`): the Store was fenced under this client, from a `canonical_store_failure` reply or a MySQL Host's `store_fenced` line before it exits. The client latches it once: every pending and later call rejects with this same error and the Host is not restarted. Close the client and connect again.

For `sessions.create` and `session.update`, `mcp_server_unavailable` means a requested tool is unknown and at least one configured MCP server has no tools, including no saved copies.
The error's `message` names the unavailable server(s) that may provide the name; it does not assert ownership.
If every configured server has tools, an unknown name gets `unknown_tool` instead.
Saved tool copies remain usable in specs even when their server is unreachable; calling such a tool can still fail with `mcp_server_unavailable` as a tool result.
A creating Message uses the same request rule, and `start_agent` reports it as a tool error naming `spec.tools` rather than starting an agent.

## Manage live MCP servers

Use `rui.mcp` to change the running Host's servers across Sessions. The Host that `Rui.connect` starts keeps these changes in memory.
After a restart, the Host starts with the original `tools.mcp` settings. Keep your app's settings up to date if edits should survive a restart.

```ts
const docs = await rui.mcp.add("docs", { url: "https://docs.example.org/mcp" });
if (docs.status === "authentication_required") {
	const { authorizationUrl } = await rui.mcp.signIn("docs");
	if (authorizationUrl) await openInBrowser(authorizationUrl);
}
```

Supply your app's `openInBrowser` function. Keep the authorization URL private.
`signIn` starts OAuth and returns `{ server, authorizationUrl? }` before the user finishes.
Check `await rui.mcp.get("docs")` for `auth` and `status`. While sign-in is in progress, `auth` is `"pending"`.
Use `signOut(name)` to sign out.

- `list()` returns `McpServer[]`, including disabled servers. `get(name)` returns one `McpServer` with redacted configuration.
- `add(name, config)` and `update(name, config)` take a complete `McpServerConfig` and return the server. For stdio, pass `{ stdio: { command: "docs-server", args: ["--stdio"] } }`. Use explicit secret sources such as `bearerToken: { file: "/private/token" }`.
- `update` replaces the configuration and keeps the enabled state. `disable(name)` keeps the configuration. `enable(name)` reconnects. Both return the server.
- `reload(name?)` requests a refresh and returns an array of server snapshots. Omit the name for all servers. Use `rui.reloadTools(name?)` to wait for tool listing outcomes.
- `remove(name)` removes the entry and resolves without a value.

Check the returned server's `status` and optional `error` for connection problems. A configured server can be disconnected.
If the Host refuses an operation, the promise rejects with `RuiMcpError`. Transport refusals still raise `RuiRequestError`.
Only `list` and `get` retry after a Host restart. If an edit loses its reply, inspect the current state before trying again.

## Search Sessions

`rui.sessions.search` reads one page of public Activity across active and archived Sessions, newest first. Start with the words to find. Use `kinds` (`user`, `assistant`, or `call`), `archive` (`active`, `archived`, or `all`), and `limit` to narrow results.

```ts
const page = await rui.sessions.search({ query: "parser regression", kinds: ["user"], limit: 8 });
if (page.status === "ready") {
    for (const hit of page.hits) {
        console.log(hit.sessionId, `${hit.position}.${hit.ordinal}`, hit.snippet);
    }
    if (page.next !== null) await rui.sessions.search({ cursor: page.next });
}
```

An empty page can still carry a continuation. `catchingUp` means the Host is indexing newer Activity. When the status is `building`, retry the initial request later. `restart` asks you to repeat the original search. `unsupported` means this Store cannot search across Sessions. Pass `{ signal }` as the second argument to cancel an in-flight call.

Each witness identifies the matching field and optional Text part. Its `byteOffset` gives the start of the snippet as a decimal string. Highlight ranges count UTF-8 bytes within that snippet. For an ordinary text hit, `rui.getSession(hit.sessionId).readContent(hit)` reads the whole entry. For a multipart entry, use the feed entry and witness part ordinal with `session.readPart`. The search excerpt for a tool call can quote its description. Opening the call reads its saved arguments.

## Session diagnostics

Use `session.diagnostics()` to inspect recorded failures through the Host. No access to the Host filesystem is needed. The result excludes response bodies, credential values and tool output.

```ts
let page = await session.diagnostics();
for (;;) {
    for (const row of page.rows) {
        console.log(row.owner, row.id, row.occurrence, row.evidence?.primary);
    }
    if (page.next === null) break;
    page = await session.diagnostics({ kind: "list", cursor: page.next });
}
```

Keep the cursor with the same Store and Session. An empty page can still have a continuation. To look up one model attempt, pass `{ kind: "model", operation: "7", attempt: "1" }`. For an Action, use its recorded identity, for example `{ kind: "action", action: "9", occurrence: "1", edge: "attempted" }`. Identifiers are decimal strings.

An exact lookup returns an empty `rows` array when no record matches. A row with `evidence: null` has no usable details. For a model failure, `primary` describes the model request and `renewal` describes the separate credential exchange. A recorded retry deadline describes a past decision. Check the current Session before repeating work.

## Session feed

`session.listActivity()` reads to the current end. `session.watch({ after })` follows new entries; `listActivity({ follow: true })` is the same iterator.
Feed entries are a discriminated union: `switch (entry.kind)` narrows to that wire row's fields.
A `model_call` entry is one resolved model Operation at its admission position: `model`, nullable `servedModel`, nullable `inputTokens`, `outputTokens`, `cachedTokens`, `latencyMs`, `firstEventMs`, plus `status` and `attempts`.
Counts and durations remain decimal strings (or null); both timings describe the **final attempt**, and `firstEventMs` measures the first HTTP response event, not the first token.
The requested model comes from the immutable admitted revision; served model uses stored body evidence before header evidence, never the requested model as fallback.
A late resolution can reveal this row inside a previously captured end (D219); following from a later cursor does not replay it, so reread that range to observe it.
Only top-level field names become camelCase (for example `callOrdinal`); nested objects keep their wire spelling (for example `presentation.publication_position`).
Each entry's `position` and `ordinal` identify its Activity row. On a `skill` entry, `skillOrdinal` gives the skill's index within the admission.
Text-bearing kinds add `text`, or `truncated: true` when the text exceeds 16 KiB; `contentBytes` gives its byte length.
Use `session.readContent(entry)` or `readContentBytes(entry)` for the whole text.
A Message, a Turn answer on an `assistant` or `turn_ended` row, a `tool_result`, or an `instruction`, `skill` or `agents_md` row whose content a database team deleted keeps its row with `content: { type: "unavailable" }` and no `text`, `parts` or `contentBytes`.

A parts value has `entry.parts`, the certified ordered list, and no `entry.text`. Any entry that carries content can carry parts. Text parts have `text` inline, in order, while the entry's inline total stays within 16 KiB; a part past that has `truncated: true`. Image parts include their MIME type as the Host reports it, dimensions and optional name. `contentBytes` is the manifest length, not the sum of the parts. Read any part's exact bytes with `session.readPart(entry, part.ordinal)`. `readContent` and `readContentBytes` reject with `ContentIsPartsError` for a parts value, as the Host refuses it on its text route.

```ts
for await (const entry of session.listActivity()) {
    if ("parts" in entry && entry.parts) {
        for (const part of entry.parts) {
            if (part.type === "text") console.log(part.text ?? `(use readPart for ${part.bytes} bytes)`);
            else await writeFile(`image-${part.ordinal}.${part.mime.split("/")[1]}`, await session.readPart(entry, part.ordinal));
        }
    } else if ("text" in entry) console.log(entry.text);
}
```

The example uses `writeFile` from `node:fs/promises`.

Following holds one line to the Host per Rui instance, shared by every watcher. The Host nudges the client when a watched Session commits, and each nudge reads that watcher's feed from its own cursor, so each row arrives once and in order.
An idle Session makes no requests; there is no polling timer.
A reconnect or a Host restart re-reads every watched cursor, so nothing is lost while the line was down.
Commits the Host makes, from this instance or any other client, reach every watcher of the Session the same way.
A Store failure ends every watcher with `RuiStoreFailedError`, as it ends every call. A refused line that answers `503 line_capacity_exhausted` ends its watchers with `RuiRequestError` (code `line_capacity_exhausted`); the client does not retry it.
Pass an AbortSignal as `signal` to end the iterator immediately, even while it waits.

## Import pi-durable conversations

`ruicode/pi-durable` reads the chats of a [pi-durable](https://www.npmjs.com/package/@earendil-works/pi-durable) app through that library's own `Storage` methods and lands each one in a Rui Session of its own, so a storage backend of your own works unchanged. It runs no pi-durable code: pass your already-open `Storage` and the `Context` your pi-durable gives it.

Within a namespace, each conversation has its own Session. With the same pi-durable release and translation version, an unfinished import resumes where it stopped. Import a conversation once nothing adds to it: a reply or tool result added between two runs can join an item that already landed, and is then left out. A sealed import sends nothing. Two things outlive a later pi-durable reset, as they do in any Session: instructions, until new ones replace them, and the first user message, which is the summary when one opens the conversation.

```ts
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { Rui } from "ruicode";
import { importAll } from "ruicode/pi-durable";

const storage = await openYourPiDurableStorage(); // whatever `Harness.open` was given
const rui = await Rui.connect({ store: { sqlite: { dir: "/tmp/app" } }, providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: process.env.OPENAI_API_KEY! } } });
const run = await importAll(rui, storage, {
	namespace: "maps",
	context: BACKGROUND_CONTEXT,
	session: { connection: "openai", model: "gpt-5.1", tools: [] },
});
run.conversations; // each conversation's Session, what landed, and what it left behind
run.failed; // conversations that failed and their errors
```

Keep the same `session` spec when you retry an import. A changed spec fails with `idempotency_key_conflict`.
If the old plan used `workspace`, resume a previously created Session with `session: "existing"`. This looks up the original creation key without submitting a changed spec.
Older Hosts recorded `appTools`, `compactionInstructions` and `metadata` without distinct field labels. After a Host upgrade, even the original spec can conflict if it included one or two of those settings.

If the original spec conflicts after an upgrade, keep the same Store, namespace, conversation ID and source snapshot. Pass `session: "existing"` in place of the spec to resume with the saved Session and its settings. Use the `conversationId` from the affected entry in `run.failed`.

```ts
import { importConversation } from "ruicode/pi-durable";

const resumed = await importConversation(rui, storage, conversationId, {
	namespace: "maps",
	context: BACKGROUND_CONTEXT,
	session: "existing",
});
```

The importer looks up the accepted Session creation by key. It never submits a spec or creates a Session in this mode. `importAll` and CLI plans also accept `session: "existing"`. Conversations without a saved creation appear in `failed`. Import those individually with a spec.

If the pi-durable release or translation version changes, the Host reports `source_format_changed` before the importer sends any items. A sealed import from an older translation stays sealed and unchanged. To restart an unfinished import, pass its conversation ID, a new `namespace` and a Session spec to `importConversation` from `ruicode/pi-durable`. This creates a new Session for that conversation. Running `importAll` with the new namespace would also copy the completed conversations.

For each completed scan the importer checks this balance before requesting a seal. A mismatch fails the conversation.

```ts
scan.scanned === scan.consumed + skipped.customKind + skipped.displayOnly
    + skipped.emptyItem + skipped.unmatchedResult
```

Compare `scan.scanned` with an independent count of entries visible to that conversation in the same source snapshot. A fork includes its inherited prefix. A resume scans the whole view again. A sealed import with the same versions returns `scan: null`, while a completed empty scan reports two zeros. `readConversation` reports `null` until its items are exhausted.

Each folded tool result counts as a consumed entry. Check `skipped.reasoning`, `call`, `foreignImage` and `contextEdits` separately for missing parts or edits.

For both `rui.importHistory` and pi-durable imports, `sent` counts each ordinal sent this run once, even after a resend. `landed` counts items across runs. `droppedReasoning` counts only reasoning bags the Host reported dropping in item replies received this run. When the Host confirms a commit by ordinal after a lost reply, its drop count for that item stays unknown. A zero does not rule out drops in those items.

Check `failed` and `sealed` as well. The balance cannot detect omissions by storage or changed content at previously landed ordinals. A seal checks item count. Neither check establishes lossless transfer or justifies deleting the source.

The same run from a shell is `npx ruicode-pi-durable-import --plan ./import-plan.mjs`, whose plan module default-exports the `storage`, `context`, `settings`, `session` and `namespace` above, or a function returning them. Run it with `--help` for the rest.

## Test with a scripted model

`ruicode/testing` starts a local provider that answers each model request with the reply your test queued, over the same Responses wire as a real provider. It needs no network, key or certificate.

```ts
import { Rui } from "ruicode";
import { SCRIPTED_MODEL, ScriptedProvider } from "ruicode/testing";

const provider = await ScriptedProvider.start();
provider.queue({ text: "done" });
const rui = await Rui.connect({ store: { sqlite: { dir: "/tmp/app-test" } }, ...provider.settings });
try {
	const session = await rui.sessions.create({
		connection: "openai", model: SCRIPTED_MODEL, tools: [],
	}, { idempotencyKey: crypto.randomUUID() });
	await session.send("hello", { idempotencyKey: crypto.randomUUID() });
	for await (const entry of session.watch()) {
		if (entry.kind === "assistant") console.log(entry.text);
		if (entry.kind === "turn_ended") break;
	}
} finally {
	await rui.close();
	await provider.close();
}
```

A reply is `{ text }`, `{ toolCalls }`, `{ failure: { status, body? } }` or `{ contextOverflow: true }`. A request with no reply queued gets an HTTP 500.

## Development

`src/wire.ts` and the runtime input-codec descriptor `src/settings-kinds.ts` are generated from the repository's `openapi.json`, which the Host build emits from its types.

```sh
npm ci
npm run generate   # after openapi.json changes
npm run check      # both generated files are fresh, and the package type-checks
RUI_BINARY=../../zig-out/bin/rui npm test
```

`node scripts/pack.mjs <version> <outdir> <platform>=<executable> ...` builds the release tarballs (the compiled client and one package per platform).
Pass `bin/rui` from each unpacked release so its platform package includes the matching `THIRD_PARTY_NOTICES.md` from the release root.
It publishes nothing. The `npm_publish` job downloads the public release tarballs and runs `node scripts/publish.mjs <dir> <version> <digests-json>`.
Both verification and publication use the workflow commit so a reused qualification cannot select an older publisher. If its package set differs from the workflow’s inventory, publication stops.
The publisher checks every package name and version and compares the tarballs with the filename-to-SHA256 map from release verification. It publishes dependencies first and skips versions npm already has.

The repository's `zig build ts-client` runs the tests against the Rui it builds.
The real-Host feed and settings tests use local HTTPS providers and `openssl` for temporary certificates; no live provider credentials are needed.
The importer conformance suite writes its pi-durable histories with the releases `npm ci` installs, the package itself and one npm alias per older release, so a change in pi-durable's own format fails the suite.
The settings process test also runs on MySQL when `RUI_TEST_MYSQL_SOCKET`, `RUI_TEST_MYSQL_ROOT_PASSWORD` and `RUI_TEST_MYSQL_ADMIN` are supplied by the existing live-engine suite.

## Session settings

Creation requires a `model`, supplied directly or by a named preset.
The Host fills omitted `effort`, `compactAt`, `tools`, `loadedTools`, and `permissionMode` settings.
An explicit `tools: []` selects no Host tools. App tools are declared separately.
You can omit `connection` when the Host serves one connection.
Set `parent` to create an attached child. Choose its connection directly, through a preset, or through the Host default.
The child must stay within the parent's tool and permission limits.
`effort: null` and `compactAt: null` request the Host defaults for the selected model.
Updates preserve omitted settings. A model or connection change takes effect on the next model request.
A request already sent finishes in its original API format.
If tools are still running when you switch formats, the request that sends their results uses the new format, even within the same reply.
The destination must support the Session's tools and any client clock used for persistent reasoning.
The SDK rejects `parent`, `preferences`, and `preset` on an update before sending the request. A local rejection leaves the key unused by that attempt.

```ts
const session = await rui.sessions.create({
	model: "gpt-6.1-sol",
	effort: "high",
	compactAt: 244800,
	tools: ["shell"],
	permissionMode: "ask",
}, { idempotencyKey: "project:1" });
await session.update({ compactAt: 200000 });
await session.update({ model: "gpt-5.5" });
```

On a Host with the shell installed, the model opens a shell with an explicit absolute directory.
It waits for the returned ID before it can run a command in that shell. Opening a shell can return directory guidance as tool output.
A new Session starts without a shell. After a Host restart the model must open a new one.

`await session.status()` reads the Current report: work `state` and `since`, `turn`, `operation`, `pendingMessages`, `parent`, `label`, `model`, `effort`, `tools`, `appTools`, `permissionMode`, `latestOutcome` and `archiveState`.
Counts, times and Turn/Operation IDs stay decimal strings; absent targets, parents and outcomes are `null`.
A separate ending is not in the report, so status does not invent one.
`interruptTarget` is the Host-served target from that snapshot. Pass it explicitly with a key to interrupt that observed call in one request, and reuse the same key to recover its answer:

```ts
const { interruptTarget } = await session.status();
if (interruptTarget) await session.interrupt(interruptTarget, { key: "interrupt:1" });
```

`key` is also accepted by other writes using `WriteOptions`; it takes precedence if `idempotencyKey` is also supplied. `operation_resolved` and `target_mismatch` resolve without effect; other rejections throw. The convenience `interrupt({ key: "interrupt:1" })` uses the last target observed by this handle through `status()` or a feed page. It sends nothing if the handle has observed no target, or its last observation had a null target. Neither form reads first.

Presets supply a model and may omit the other agent settings; they are passed at connect and kept only in Host memory.
Creation copies the preset, with every supplied field (including `null`) overriding it, then the Host resolves omitted settings.

```ts
const rui = await Rui.connect({
	store: { sqlite: { dir: "/var/lib/myapp/rui-store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: process.env.OPENAI_API_KEY! } },
	presets: {
		review: { model: "gpt-6.1-sol", instructions: "Review patches", tools: [], permissionMode: "ask" },
	},
});
const review = await rui.sessions.create({ preset: "review", instructions: "Review this patch" }, { idempotencyKey: "review:1" });
await rui.close();
```

## App tools

Use one `AppTool[]` for the agent and the server. The Host receives the declarations.
The client calls your `run` function and sends its return value to the model.
With a connected `rui`, create a fresh root Session and serve its whole tree by passing the root's ID.

```ts
import { appTool } from "ruicode";

const appTools = [appTool({
	name: "lookup",
	description: "Find a record by ID.",
	inputSchema: { type: "object", properties: { id: { type: "string" } }, required: ["id"] },
	replay: "safe",
	run(input) {
		if (input && typeof input === "object" && "id" in input && input.id === "42") return "Blue notebook";
		return { text: "Record not found", failed: true };
	},
})];
const session = await rui.sessions.create({
	connection: "openai", model: "gpt-6.1-sol",
	tools: [], permissionMode: "bypass", appTools,
}, { idempotencyKey: crypto.randomUUID() });
const server = rui.tools.serve(session.id, appTools);
const watch = new AbortController();
server.done.catch((error) => watch.abort(error));
try {
	await session.send("Use lookup to find record 42.", { idempotencyKey: crypto.randomUUID() });
	for await (const entry of session.watch({ signal: watch.signal })) {
		if (entry.kind === "tool_result") console.log(await session.readContent(entry));
		if (entry.kind === "turn_ended") break;
	}
} finally {
	server.close();
	await server.done;
}
```

Watch `server.done` as soon as you start serving. A permanent claim refusal, such as an invalid tool name,
rejects `done` with the Host error. The client retries lost replies and transient refusals with the same claim number.
If a waiting call has the same name but a different definition,
`done` rejects with the tool name and that server stops. This aborts its other running calls.
The mismatched call stays available to a matching server until `waitMs` expires.
Object key order in `inputSchema` does not matter. Array order, the description and the effective policy must match.

`replay` defaults to `"unsafe"`. Use `"safe"` only when repeating a call is safe.
`restartLimit` allows 0 to 16 repeats of a safe call and defaults to 3.
`waitMs` ranges from 1000 to 3600000 and defaults to 900000 (15 minutes).

Replace the list with `session.update({ appTools })` or clear it with `session.update({ appTools: [] })`.
If a Session saved an older, order-sensitive schema, update its list before the next Turn.
The Host validates the whole list before saving it. A child Session refuses `appTools` with `app_tools_on_child`.
Connect-time presets do not take `appTools`.

## Archive and restore

Archive metadata is independent of work state. `archiveState` is `active`, `archiving` or `archived` in Session summaries and status.

```ts
const result = await session.archive({ idempotencyKey: "archive:1" });
// result: { archived: true, completion: "pending" | "completed" }
await session.unarchive({ idempotencyKey: "restore:1" });

await rui.sessions.list();                       // active, including archiving
await rui.sessions.list({ archive: "archived" }); // archived only
await rui.sessions.list({ archive: "all" });      // all Sessions
```

`archive()` submits one durable intent that stops running and queued work, then archives after real settlement.
An accepted intent can return `completion: "pending"`; acceptance does not mean stopped processes have retired.
New Messages are rejected with `session_archiving` during settlement, and `unarchive()` is rejected with `archive_pending`.
A later Message to an archived Session restores it transactionally before admitting new work.
`unarchive()` restores only organization and never resumes stopped work.
Replaying an archive request with its original key does not archive again after a later restore.
Both methods submit no Message and start no work; a watcher sees the change only through the Host's nudge.

## Stop one Action

`session.stopAction(action, { idempotencyKey })` selects one Action in that Session for stop.
It returns the existing Resolution position when the Action has already ended, or `null` when stop selection precedes completion.
Use `session.readAction(action)` to read completion, saved output, and published values. To continue a value page, pass its `values.next` as the third argument: `session.readAction(action, "0", values.next)`. The second argument is the independent final-output byte offset.
A final output or published value whose content a database team deleted reads as `content: { type: "unavailable" }`: the final has `window: null`, and the value keeps its place in the page with `text: null`.
Retain the key and exact inputs before sending. Retry them unchanged to recover a lost reply.
A stop selection suppresses that Action's final Session input and preserves its sole Resolution.
Other Actions continue.

# Run your first Session from an application

Create a Session, send a request, and read its answer with the TypeScript client.
This example enables no tools, so the model can answer but cannot inspect your files or execute commands.
Provider usage may incur charges.

## Install the client

Use Node.js 22.6 or newer on a supported platform.
In your application project:

```sh
npm install ruicode
```

The `ruicode` package installs the matching `rui` executable for your platform as an optional dependency (`ruicode-linux-x64`, `ruicode-darwin-arm64`, or `ruicode-linux-arm64` with experimental platform support).
Each [GitHub release](https://github.com/DivyanshGolyan/rui/releases) also attaches the same packages as `rui-VERSION.tgz` and `rui-PLATFORM-VERSION.tgz` tarballs for offline installs.

Without a platform package (another platform, or `--omit=optional`), `Rui.connect` refuses with `RuiUnavailableError` and names the supported platforms.
Pass `binary` in the second argument to `Rui.connect(settings, options)` to use a standalone `rui` instead.
Keep the client and binary versions matched.
See [client installation](../clients/ts/README.md#install) for application-owned updates and custom binary options.

## Configure the provider

Host settings select the provider Adapters, including OpenAI-compatible keys, Codex and ChatGPT sign-ins.
This example selects the OpenAI-compatible key provider, not a saved sign-in from `rui auth login chatgpt`.
Set `OPENAI_API_KEY` and `RUI_MODEL` in your application's environment.
Choose a model your provider offers that accepts `low` reasoning effort for this example.
Change `effort` if your selected model needs a different supported value.

The example uses OpenAI's Responses API URL.
For another compatible provider, change `providers.openai.endpoint` to that provider's full HTTPS Responses endpoint and supply its key.
Set `compactAt` below the selected model's context window with room for the response.
It is a compaction trigger, not a guarantee that every input fits.

On Codex and ChatGPT plans, `gpt-6.1-sol`, `gpt-6.1-terra` and `gpt-6.2-sol` default to automatic compaction at 450,000 tokens (90% of 500,000).
`gpt-6-sol` and the Astra models through `gpt-6.3-astra` keep their 244,800-token default.
A smaller catalog window lowers the trigger to at most 90% of that window.
New sessions use the selected model’s default when you omit `compactAt`.
Switching to or from one of the three 500,000-token models on these plans recalculates a default-derived trigger.
An explicit trigger stays fixed even if it equals the previous default. Use `--compaction-trigger default` to resume automatic selection.
Opening an existing session leaves its saved trigger unchanged.

## Send work and wait for an answer

Save this example as `example.mts` in your application project:

```ts
import { randomUUID } from "node:crypto";
import { Rui } from "ruicode";

function required(name: string): string {
	const value = process.env[name];
	if (!value) throw new Error(`Set ${name} before running this example`);
	return value;
}

const model = required("RUI_MODEL");
const key = required("OPENAI_API_KEY");
const rui = await Rui.connect({
	store: { sqlite: { dir: "./app-rui-store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: { value: key } } },
});

try {
	const session = await rui.sessions.create({
		workspace: process.cwd(),
		model,
		effort: "low",
		compactAt: 100000,
		tools: [],
		permissionMode: "ask",
	}, { idempotencyKey: randomUUID() });

	await session.send("Suggest a checklist for a read-only repository review.", {
		idempotencyKey: randomUUID(),
	});
	for await (const entry of session.listActivity({ follow: true })) {
		if (entry.kind === "assistant") console.log(await session.readContent(entry));
		if (entry.kind === "turn_ended" && entry.sessionId === session.id) {
			if (entry.ending !== "done") throw new Error(`The turn ended ${entry.ending}: ${entry.code} ${entry.text ?? ""}`);
			break;
		}
	}
} finally {
	await rui.close();
}
```

Run the example with Node's TypeScript stripping enabled:

```sh
node --experimental-strip-types example.mts
```

You should see the assistant's checklist before the program closes the Host.
`send` resolves after admission, not after the model answers.
The example keeps the Host alive until its Session's `turn_ended` entry and reports non-success endings as errors.
The feed yields saved activity entries, not token-by-token text.
Its `model_call` entries summarize resolved model Operations at admission positions, with nullable usage and final-attempt timings (first HTTP response event, not first token).
A late resolution can reveal such a row within an earlier captured end (D219); a follower already past it must reread that range to see it.
Its `instruction` entries carry the instruction text a Turn was given (`turn` and `revision`, both null for the Skill catalog's), which `readContent` opens like assistant text.
Each `skill` entry carries the complete `SKILL.md` a Message bound for its Turn, along with `admission`, `turn`, `skillOrdinal` and `name`.
Use `skillOrdinal` for the skill’s index within the admission.
The entry’s `position` and `ordinal` identify the Activity row that `readContent` opens.
`readContent` retrieves the whole entry rather than only its inline excerpt.

The random keys create a fresh Session and Message each time this example runs.
For an application retrying the same logical write, retain and reuse that write's idempotency key instead.

Older Hosts recorded `appTools`, `compactionInstructions` and `metadata` in order without distinct field labels.
If a saved configuration included just one or two of them, even a retry with the same values or clears can return `idempotency_key_conflict` after an upgrade.
The old record cannot reliably identify which fields were present. Configurations with all three or none keep their original identities.
This also applies to initial Messages and preset requests. Check the original key with `POST /v1/observe-command` before issuing new work.
For a Session creation, `await rui.sessions.createdBy(key)` returns the Session for an accepted creation and `undefined` for other commands or an absent key.
For [pi-durable imports](../clients/ts/README.md#import-pi-durable-conversations), pass `session: "existing"` to resume with the saved Session.

## Connect your application's tools and storage

Supply a SQLite directory as `store.sqlite.dir`, as above, or a MySQL URL source as `store.mysql.url` with the [required schema](../clients/ts/README.md#install).
For example, `{ store: { mysql: { url: { value: mysqlUrl } } } }` sends a literal login only through the pipe.
MySQL TCP connections require TLS and verify the certificate chain and host by default. Append `?ssl-ca=/absolute/path/to/ca.pem` to trust only that PEM bundle. The path may be percent-encoded.

If a managed cluster cannot present a matching certificate, `?ssl-mode=encrypted-only` still requires TLS but skips both certificate chain and host verification. An active attacker can impersonate the database and read credentials and Store data. Use this mode only if you trust the network path. Rui never retries in plaintext. Choose at most one query option. Unix socket URLs accept neither.
`Rui.connect` starts an application-owned child Host and communicates over its local socket.
The client defaults `interface.lifetime` to `stdin`: the child lives while the application keeps that pipe open unless you explicitly choose `detached`.
Calling `rui.close()` shuts it down, so do not close immediately after admitting work that you still want to run.

Supply the model and, when the Host serves several connections, select the connection for each new Session.
A preset can supply these settings.
A new Session also needs a `workspace`, which a preset or parent can supply.
Bash runs in that `workspace`.
Bash runs with your user's full privileges, not in a sandbox.
Approval settings are per Session.
An `ask` Session needs your application to review `approval_requested` entries and call `session.decide` before the command can run.

Use `settings.tools.mcp` to register named MCP servers at startup. Use `rui.mcp` to manage them while the Host is running. Default Sessions can discover tools through `find_tools` as servers come online. Pass `tools` to restrict a Session to a specific list.
A Host can run local stdio servers alongside HTTP servers (HTTPS, or plain HTTP on loopback). Each name selects one transport.

```ts
const tools = {
  mcp: {
    local: {
      stdio: {
        command: "/opt/example/bin/mcp-server",
        args: ["--stdio"],
        cwd: "/srv/my-application",
        env: { SERVICE_TOKEN: { env: "MY_SERVICE_TOKEN" } },
      },
    },
    web: {
      url: "http://127.0.0.1:8765/mcp",
      bearerToken: { env: "MY_MCP_TOKEN" },
    },
  },
};
```

The Host passes each argument directly to the executable. Without `cwd`, it uses the Host directory for every call.
The child receives a fixed system `PATH` and the configured environment entries. Set `stdio.env.PATH` to use another search path.
Environment values use the existing secret sources and accept 1 to 1024 visible ASCII bytes. The TypeScript SDK can pass a literal as `{ value: "…" }` through its settings pipe.
From the CLI, `rui mcp add local /opt/example/bin/mcp-server --arg --stdio` saves a local server and `rui mcp add web https://mcp.example.com/mcp` saves an HTTP one; `rui mcp remove NAME` deletes it. Supply the complete server object with `rui mcp add NAME --config-file FILE` or `rui mcp update NAME --config-file FILE` to set `cwd`, `env`, `bearerToken` and other fields. See [Managing MCP servers](using-rui.md#managing-mcp-servers) for live edits and persistence.

An HTTP server that signs in with OAuth needs no `bearerToken`: run `rui mcp sign-in web` once, open the link it prints, and the Host uses that sign-in, renewing it as it expires. `rui mcp sign-out web` ends it, and `rui mcp list` shows each saved server and whether it is signed in. The sign-in is kept beside the Host in `~/.config/rui/mcp` (or `RUI_MCP_SIGN_IN_DIR`), not in the Store. When the server refuses a call for lack of permission, the result names the command that asks for it, such as `rui mcp sign-in web --scope files:write`; other calls keep working.
Rui registers itself with the server's sign-in service. If that service only accepts a client you registered yourself, set the server's `oauthClient.id`, and `oauthClient.secret` (an `env` or `file` source) if it gave you a secret.

A stdio server must support `server/discover` for MCP `2026-07-28` over newline-delimited stdio. The Host shares one child per name across Sessions, starts a replacement when that child exits, and refreshes its tools after reconnecting. An interrupted call that might have reached the server can have an unknown outcome and is never replayed.
The API also accepts Session output schemas and connect-time presets.
See the [client guide](../clients/ts/README.md), [Host settings and client options](../clients/ts/src/client.ts), [Session API](../clients/ts/src/sessions.ts), and [activity feed](../clients/ts/src/feed.ts) for those interfaces.

For a terminal conversation, return to Start a conversation.
For agent coordination through the CLI, see [Using Rui from scripts and agents](scripting.md).

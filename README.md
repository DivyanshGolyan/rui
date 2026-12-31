# Rui

Rui is an agent harness.
Run 4,500 durable agents at once from your app in 30 MB.

[What that number measures](docs/memory.md).

## Beside other harnesses

Private memory in MB with 100 agents, each holding a model call open, on one 4-core Linux machine on 3 December 2026.

| Harness | Memory |
| --- | ---: |
| Rui | 5.2 |
| pi SDK, all agents in one Node process | 111.7 |
| Codex app-server | 164.5 |
| OpenCode | 1,300.2 |

[How this was measured](docs/memory.md#comparison-on-linux).

## Start an agent from TypeScript

Install with `npm install ruicode` on Node.js 22.6+.
It brings the matching `rui` executable and starts it for you.
Set `OPENAI_API_KEY` and `RUI_MODEL` for a model your account can use.
Save the example as `example.mts` and run `node --experimental-strip-types example.mts`.
The agent answers without tools or a project directory.

```ts
import { randomUUID } from "node:crypto";
import { Rui } from "ruicode";

const rui = await Rui.connect({
	store: { sqlite: { dir: "./app-rui-store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: { env: "OPENAI_API_KEY" } } },
});
const agent = await rui.sessions.create(
	{ model: process.env.RUI_MODEL!, tools: [] },
	{ idempotencyKey: randomUUID() },
);
await agent.send("Suggest three ways to make a test repeatable.", { idempotencyKey: randomUUID() });
for await (const entry of agent.listActivity({ follow: true })) {
	if (entry.kind === "assistant") console.log(await agent.readContent(entry));
	if (entry.kind === "turn_ended" && entry.sessionId === agent.id) {
		if (entry.ending !== "done") {
			console.error(`The turn ended ${entry.ending}: ${entry.code}`, entry.text ?? "");
			process.exitCode = 1;
		}
		break;
	}
}
await rui.close();
```

The [TypeScript guide](docs/integrating-rui.md) covers tools, MCP servers and MySQL.

## How it works

Rui has a server and clients.
The Host is the server.
The clients are a TypeScript library, a CLI and a terminal UI.
The database is MySQL or SQLite.

Agents are data.
The Host runs one event loop that handles events from every agent.
An agent uses memory only while a model call or a tool is running.
In memory Rui keeps which agent it is, what it is waiting for and where its answer should go.
That is under 4 KB.
Everything else sits on disk until the answer arrives.
Everything that can stream straight to disk does.
I wrote my own HTTP/2 library for that.

## Try it in your terminal

<a id="install"></a>

```sh
curl -fsSL https://ruicode.com/install | sh
```

Supports Apple Silicon macOS 15+, and x86-64 and ARM64 Linux with glibc 2.34+.
The installer adds `~/.local/bin` to your `PATH` unless you set `RUI_NO_MODIFY_PATH=1`.

<a id="start-a-conversation"></a>

Run `rui` and [choose your first connection](docs/using-rui.md#sign-in).
You can use ChatGPT, an OpenAI or Anthropic API key, or a custom Responses API endpoint.

For work on files, tell the agent which absolute directory to open with the `shell` tool.
Shell commands run with your privileges and, by default, without asking.
[Set up approvals](docs/using-rui.md#approve-bash-commands) before you send the request.

## Learn more

<a id="status"></a>
Rui is in development.
Report bugs and ask questions in [Issues](https://github.com/DivyanshGolyan/rui/issues).

- [Terminal guide](docs/using-rui.md), [scripting guide](docs/scripting.md) and [Host guide](docs/host.md).
- Architecture, [development](docs/development.md) and [contributing rules](AGENTS.md).

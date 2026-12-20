# Rui

Run 1,000 agents from your app in 13 MB.
Work picks up where it left off when Rui restarts after a crash.

[What that number measures](docs/memory.md).

## Start an agent from TypeScript

Install with `npm install ruicode` on Node.js 22.6+.
It brings the matching `rui` executable and starts it for you.

```ts
import { randomUUID } from "node:crypto";
import { Rui } from "ruicode";

const rui = await Rui.connect({
	store: { sqlite: { dir: "./app-rui-store" } },
	providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: { env: "OPENAI_API_KEY" } } },
});
const agent = await rui.sessions.create(
	{ workspace: process.cwd(), model: process.env.RUI_MODEL!, tools: ["bash"] },
	{ idempotencyKey: randomUUID() },
);
await agent.send("Summarize what this repository does.", { idempotencyKey: randomUUID() });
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

## How Rui differs

pi, the Codex SDK and the Claude Agent SDK run each agent inside your application or start a process per agent.
Rui runs every agent in one shared process and saves each step, so each agent costs a few kilobytes and a crash loses no work.
One process on SQLite kept 2,000 agents on schedule in 16 MB; [the memory page](docs/memory.md#past-1000-agents) has the run, and the same one on MySQL.
If Rui stops in the middle of a command, it reports that the command may have run and never runs it again by itself.

## Use it in your terminal

<a id="install"></a>

```sh
curl -fsSL https://ruicode.com/install | sh
```

Supports Apple Silicon macOS 15+, and x86-64 and ARM64 Linux with glibc 2.34+.
The installer adds `~/.local/bin` to your `PATH` unless you set `RUI_NO_MODIFY_PATH=1`.

<a id="start-a-conversation"></a>

Run `rui` in your project directory and [choose your first connection](docs/using-rui.md#sign-in). You can use ChatGPT, an OpenAI or Anthropic API key, or a custom Responses API endpoint.
Bash runs with your full privileges and, by default, without asking; see [approval settings](docs/using-rui.md#approve-bash-commands).

## Learn more

<a id="status"></a>
Rui is in development.
Report bugs and ask questions in [Issues](https://github.com/DivyanshGolyan/rui/issues).

- [Terminal guide](docs/using-rui.md), [scripting guide](docs/scripting.md) and [Host guide](docs/host.md).
- Architecture, [development](docs/development.md) and [contributing rules](AGENTS.md).

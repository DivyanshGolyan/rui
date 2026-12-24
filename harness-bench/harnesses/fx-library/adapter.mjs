import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { readFile, writeFile } from "node:fs/promises";
import net from "node:net";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import tls from "node:tls";
import { parseArgs } from "node:util";
import { createFxAgent } from "libfx";
import { local } from "libfx/durable-local";

const { values: flags } = parseArgs({ options: { config: { type: "string" }, version: { type: "boolean" } } });

if (flags.version) {
	const manifest = new URL("./node_modules/libfx/package.json", import.meta.url);
	console.log(`libfx ${JSON.parse(readFileSync(manifest, "utf8")).version} (node ${process.version})`);
	process.exit(0);
}

const config = JSON.parse(readFileSync(flags.config, "utf8"));
if (config.ca_file) {
	tls.setDefaultCACertificates([...tls.getCACertificates("default"), readFileSync(config.ca_file, "utf8")]);
}

const MAX_OUTPUT_BYTES = 30_000;

function shell({ command }, { context, signal }) {
	return new Promise((done, reject) => {
		const child = spawn("/bin/bash", ["-c", command], {
			cwd: context.cwd,
			detached: true,
			stdio: ["ignore", "pipe", "pipe"],
		});
		let output = Buffer.alloc(0);
		const collect = (chunk) => {
			output = Buffer.concat([output, chunk]).subarray(-MAX_OUTPUT_BYTES);
		};
		const kill = () => {
			try {
				process.kill(-child.pid, "SIGKILL");
			} catch (error) {
				if (error.code !== "ESRCH") reject(error);
			}
		};
		child.stdout.on("data", collect);
		child.stderr.on("data", collect);
		signal.addEventListener("abort", kill, { once: true });
		child.on("error", reject);
		child.on("close", (code, killedBy) => {
			signal.removeEventListener("abort", kill);
			done({ exit_code: code ?? killedBy, output: output.toString("utf8") });
		});
		if (signal.aborted) kill();
	});
}

const text = { type: "string" };
const parameters = (...names) => ({
	type: "object",
	properties: Object.fromEntries(names.map((name) => [name, text])),
	required: names,
	additionalProperties: false,
});

const tools = [
	{
		name: "shell",
		description: "Run a bash command in the working directory.",
		inputSchema: parameters("command"),
		idempotent: false,
		writes: true,
		execute: shell,
	},
	{
		name: "read_file",
		description: "Read a text file.",
		inputSchema: parameters("path"),
		idempotent: true,
		execute: ({ path }, { context, signal }) => readFile(resolve(context.cwd, path), { encoding: "utf8", signal }),
	},
	{
		name: "edit_file",
		description: "Replace old_string, which must occur exactly once in the file, with new_string.",
		inputSchema: parameters("path", "old_string", "new_string"),
		idempotent: false,
		writes: true,
		async execute({ path, old_string, new_string }, { context, signal }) {
			const file = resolve(context.cwd, path);
			const parts = (await readFile(file, { encoding: "utf8", signal })).split(old_string);
			if (parts.length !== 2) throw new Error(`old_string occurs ${parts.length - 1} times in ${path}`);
			await writeFile(file, parts.join(new_string), { signal });
			return `edited ${path}`;
		},
	},
];

const sessions = new Map();
let connection;
let closed = 0;
let turns = 0;
let finishing = false;

function fail(error) {
	console.error(`fx-library-adapter: ${error?.stack ?? error}`);
	process.exit(1);
}

function send(message) {
	connection.write(`${JSON.stringify(message)}\n`);
}

const fatalEvents = new Set([
	"transport.retry",
	"transport.error",
	"session.error",
	"session.fenced",
	"session.refused",
	"ui.error",
	"journal.error",
	"checkpoint.error",
]);

const agent = createFxAgent({
	provider: {
		name: "benchmark",
		baseUrl: config.model_url.replace(/\/chat\/completions$/, ""),
		models: { [config.model]: { contextWindow: 1_000_000, supportsToolUse: true } },
	},
	model: config.model,
	backend: "native",
	durability: local({ dir: join(config.state_dir, "sessions") }),
	tools,
	onEvent(event) {
		if (fatalEvents.has(event.type) || (event.type === "transport.response" && event.status !== 200)) fail(new Error(JSON.stringify(event)));
	},
});

async function open(index) {
	const id = await agent.newSessionId();
	sessions.set(index, agent.session(id, { context: { cwd: resolve(config.work_dir, `agent-${index}`) } }));
	send({ type: "opened", agent: index });
}

async function submit({ agent: index, turn, text }) {
	let prompted;
	try {
		prompted = sessions.get(index).prompt(text);
		await prompted.accepted;
	} catch (error) {
		send({ type: "error", agent: index, turn, reason: String(error?.message ?? error) });
		return;
	}
	send({ type: "accepted", agent: index, turn });
	let reason;
	try {
		const { stopReason, error } = await prompted.result;
		if (stopReason !== "end_turn") reason = [stopReason, error?.message].filter(Boolean).join(": ");
	} catch (error) {
		reason = String(error?.message ?? error);
	}
	turns++;
	send({ type: "settled", agent: index, turn, ...(reason ? { status: "failed", reason } : { status: "done" }) });
}

async function finish() {
	if (finishing) return;
	finishing = true;
	await agent.close();
	const { user, system } = process.cpuUsage();
	console.error(
		`fx-library-adapter: agents=${sessions.size} turns=${turns} cpu_us=${user + system} rss=${process.memoryUsage.rss()}`,
	);
	connection.end(() => process.exit(0));
}

function receive(line) {
	const message = JSON.parse(line);
	if (message.type === "open") open(message.agent).catch(fail);
	else if (message.type === "submit") submit(message).catch(fail);
	else if (message.type === "close") {
		if (++closed === config.agents) finish().catch(fail);
	} else fail(new Error(`unknown line type ${message.type}`));
}

const server = net.createServer((socket) => {
	server.close();
	connection = socket;
	createInterface({ input: socket, crlfDelay: Infinity }).on("line", receive);
	socket.on("error", fail);
	socket.on("end", () => {
		if (closed > 0 && closed === sessions.size) finish().catch(fail);
		else fail(new Error("generator closed the socket before the last close"));
	});
});
server.on("error", fail);
server.listen(config.socket, () => console.log(JSON.stringify({ type: "ready" })));

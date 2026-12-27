import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { open, readFile, writeFile } from "node:fs/promises";
import net from "node:net";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import tls from "node:tls";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { createFxEngine, FxFencedError } from "libfx";

const { values: flags } = parseArgs({
	options: {
		config: { type: "string" },
		version: { type: "boolean" },
		"agents-per-process": { type: "string", default: "64" },
		worker: { type: "string" },
	},
});

if (flags.version) {
	const manifest = new URL("./node_modules/libfx/package.json", import.meta.url);
	console.log(`libfx ${JSON.parse(readFileSync(manifest, "utf8")).version} (node ${process.version})`);
	process.exit(0);
}

const config = JSON.parse(readFileSync(flags.config, "utf8"));

function fail(error) {
	console.error(`fx-adapter: ${error?.stack ?? error}`);
	process.exit(1);
}

const lines = (input, receive) => createInterface({ input, crlfDelay: Infinity }).on("line", receive);

const MAX_OUTPUT_BYTES = 30_000;
const MAX_ENGINES = 64;

function shell(cwd, command, signal) {
	return new Promise((done, reject) => {
		const child = spawn("/bin/bash", ["-c", command], {
			cwd,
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

const toolsIn = (cwd) => [
	{
		name: "shell",
		description: "Run a bash command in the working directory.",
		inputSchema: parameters("command"),
		idempotent: false,
		writes: true,
		execute: ({ command }, { signal }) => shell(cwd, command, signal),
	},
	{
		name: "read_file",
		description: "Read a text file.",
		inputSchema: parameters("path"),
		idempotent: true,
		execute: ({ path }, { signal }) => readFile(resolve(cwd, path), { encoding: "utf8", signal }),
	},
	{
		name: "edit_file",
		description: "Replace old_string, which must occur exactly once in the file, with new_string.",
		inputSchema: parameters("path", "old_string", "new_string"),
		idempotent: false,
		writes: true,
		async execute({ path, old_string, new_string }, { signal }) {
			const file = resolve(cwd, path);
			const parts = (await readFile(file, { encoding: "utf8", signal })).split(old_string);
			if (parts.length !== 2) throw new Error(`old_string occurs ${parts.length - 1} times in ${path}`);
			await writeFile(file, parts.join(new_string), { signal });
			return `edited ${path}`;
		},
	},
];

async function fileStore(path) {
	const file = await open(path, "ax");
	let head = null;
	let records = 0;
	return {
		load: async () => ({}),
		async append({ expected, data }) {
			if (expected !== head) throw new FxFencedError(`expected ${expected}, head ${head}`);
			const length = Buffer.alloc(4);
			length.writeUInt32LE(data.length);
			await file.appendFile(Buffer.concat([length, data])).catch((error) => fail(new Error(`${path}: ${error.message}`)));
			head = String(++records);
			return { cursor: head };
		},
		close: () => file.close(),
	};
}

function work(name) {
	if (config.ca_file) {
		tls.setDefaultCACertificates([...tls.getCACertificates("default"), readFileSync(config.ca_file, "utf8")]);
	}
	const conversations = new Map();
	let turns = 0;
	const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
	const fatalEvents = new Set(["transport.retry", "transport.error", "journal.error"]);

	async function openAgent(index) {
		const store = await fileStore(join(config.state_dir, `agent-${index}.records`));
		const engine = await createFxEngine({
			provider: {
				name: "benchmark",
				baseUrl: config.model_url.replace(/\/chat\/completions$/, ""),
				models: { [config.model]: { contextWindow: 1_000_000, supportsToolUse: true } },
			},
			model: config.model,
			backend: "native",
			persistence: store,
			tools: toolsIn(resolve(config.work_dir, `agent-${index}`)),
			onEvent(event) {
				if (fatalEvents.has(event.type) || (event.type === "transport.response" && event.status !== 200)) {
					fail(new Error(JSON.stringify(event)));
				}
			},
		});
		conversations.set(index, { engine, store });
		send({ type: "opened", agent: index });
	}

	function diagnostic(error) {
		const detail = error?.message ?? error;
		return typeof detail === "string" && detail.trim() ? detail : "fx failed without a message";
	}

	async function run(queued) {
		try {
			const turn = await queued;
			for await (const _ of turn);
			const { stopReason } = await turn.result;
			if (stopReason === "end_turn") return { status: "done" };
			return { status: "failed", reason: diagnostic(stopReason) };
		} catch (error) {
			return { status: "failed", reason: diagnostic(error) };
		}
	}

	async function submit({ agent: index, turn, text }) {
		let result;
		try {
			const queued = conversations.get(index).engine.followUp(text);
			result = run(queued);
			await queued.accepted;
		} catch (error) {
			send({ type: "error", agent: index, turn, reason: diagnostic(error) });
			return;
		}
		send({ type: "accepted", agent: index, turn });
		const outcome = await result;
		turns++;
		send({ type: "settled", agent: index, turn, ...outcome });
	}

	async function finish() {
		await Promise.all(
			[...conversations.values()].map(async ({ engine, store }) => {
				await engine.close();
				await store.close();
			}),
		);
		const { user, system } = process.cpuUsage();
		const stats = { type: "stats", agents: conversations.size, turns, cpu_us: user + system, rss: process.memoryUsage.rss() };
		process.stdout.write(`${JSON.stringify(stats)}\n`, () => process.exit(0));
	}

	let finishing = false;
	lines(process.stdin, (line) => {
		const message = JSON.parse(line);
		if (message.type === "open") openAgent(message.agent).catch(fail);
		else if (message.type === "submit") submit(message).catch(fail);
		else if (message.type === "finish") {
			finishing = true;
			finish().catch(fail);
		} else fail(new Error(`unknown line type ${message.type}`));
	});
	process.stdin.on("end", () => {
		if (!finishing) fail(new Error("the router went away"));
	});
}

function route() {
	const perProcess = Number(flags["agents-per-process"]);
	if (!Number.isInteger(perProcess) || perProcess < 1 || perProcess > MAX_ENGINES) {
		fail(new Error(`--agents-per-process must be 1 to ${MAX_ENGINES}`));
	}
	const workers = new Map();
	const total = { agents: 0, turns: 0, cpu_us: 0, rss: 0 };
	let connection;
	let opened = 0;
	let closed = 0;
	let finishing = false;
	let running = 0;

	function start(index) {
		const child = spawn(
			process.execPath,
			[...process.execArgv, fileURLToPath(import.meta.url), "--config", flags.config, "--worker", String(index)],
			{ stdio: ["pipe", "pipe", "inherit"] },
		);
		let partial = "";
		let reported = false;
		child.stdout.setEncoding("utf8").on("data", (chunk) => {
			const end = chunk.lastIndexOf("\n") + 1;
			if (end === 0) {
				partial += chunk;
				return;
			}
			let complete = partial + chunk.slice(0, end);
			partial = chunk.slice(end);
			if (finishing) {
				const at = complete.indexOf('{"type":"stats"');
				if (at >= 0) {
					const stats = JSON.parse(complete.slice(at));
					for (const key in total) total[key] += stats[key];
					reported = true;
					complete = complete.slice(0, at);
				}
			}
			if (complete) connection.write(complete);
		});
		child.on("error", fail);
		child.stdin.on("error", fail);
		child.on("close", (code, signal) => {
			if (!reported || code !== 0) fail(new Error(`worker ${index} exited: ${signal ?? code}`));
			if (--running === 0) summarize();
		});
		running++;
		workers.set(index, child);
		return child;
	}

	function summarize() {
		const { user, system } = process.cpuUsage();
		console.error(
			`fx-adapter: processes=${workers.size} agents=${total.agents} turns=${total.turns} ` +
				`cpu_us=${total.cpu_us + user + system} rss=${total.rss + process.memoryUsage.rss()}`,
		);
		connection.end(() => process.exit(0));
	}

	function finish() {
		if (finishing) return;
		finishing = true;
		for (const child of workers.values()) child.stdin.end(`{"type":"finish"}\n`);
		if (running === 0) summarize();
	}

	function receive(line) {
		const message = JSON.parse(line);
		if (message.type === "close") {
			if (++closed === config.agents) finish();
			return;
		}
		if (message.type !== "open" && message.type !== "submit") fail(new Error(`unknown line type ${message.type}`));
		const index = Math.floor(message.agent / perProcess);
		if (message.type === "open") opened++;
		const child = workers.get(index) ?? start(index);
		child.stdin.write(`${line}\n`);
	}

	const server = net.createServer((socket) => {
		server.close();
		connection = socket;
		lines(socket, receive);
		socket.on("error", fail);
		socket.on("end", () => {
			if (closed > 0 && closed === opened) finish();
			else fail(new Error("generator closed the socket before the last close"));
		});
	});
	server.on("error", fail);
	server.listen(config.socket, () => console.log(JSON.stringify({ type: "ready" })));
}

if (flags.worker === undefined) route();
else work(flags.worker);

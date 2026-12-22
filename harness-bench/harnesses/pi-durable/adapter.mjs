import { readFileSync } from "node:fs";
import net from "node:net";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import tls from "node:tls";
import { parseArgs } from "node:util";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { openAIResponsesApi } from "@earendil-works/pi-ai/api/openai-responses.lazy";
import { createModels, createProvider } from "@earendil-works/pi-ai/models";
import { openaiProvider } from "@earendil-works/pi-ai/providers/openai";
import { createRegistry, Harness } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";

const { values: flags } = parseArgs({
	options: {
		config: { type: "string" },
		"sessions-per-harness": { type: "string", default: "0" },
		version: { type: "boolean" },
	},
});

if (flags.version) {
	const manifest = new URL("./node_modules/@earendil-works/pi-durable/package.json", import.meta.url);
	console.log(`pi-durable ${JSON.parse(readFileSync(manifest, "utf8")).version} (node ${process.version})`);
	process.exit(0);
}

const sessionsPerHarness = Number(flags["sessions-per-harness"]);
if (!Number.isSafeInteger(sessionsPerHarness) || sessionsPerHarness < 0) {
	throw new Error("--sessions-per-harness must be 0 or a positive integer");
}
const config = JSON.parse(readFileSync(flags.config, "utf8"));
if (config.ca_file) {
	tls.setDefaultCACertificates([...tls.getCACertificates("default"), readFileSync(config.ca_file, "utf8")]);
}

const baseUrl = config.model_url.replace(/\/responses$/, "");
const template = openaiProvider()
	.getModels()
	.find((model) => model.id === "gpt-5.5");
const models = createModels();
models.setProvider(
	createProvider({
		id: "openai",
		name: "OpenAI",
		baseUrl,
		auth: { apiKey: { name: "benchmark", resolve: async () => ({ auth: { apiKey: "sk-benchmark" } }) } },
		models: [{ ...template, id: config.model, baseUrl }],
		api: openAIResponsesApi(),
	}),
);

const registry = createRegistry();
registry.install(CodingTools);

const harnesses = new Map();
const agents = new Map();
let connection;
let closed = 0;
let turns = 0;
let finishing = false;

function fail(error) {
	console.error(`pi-durable-adapter: ${error?.stack ?? error}`);
	process.exit(1);
}

function send(message) {
	connection.write(`${JSON.stringify(message)}\n`);
}

function openHarness(index) {
	let harness = harnesses.get(index);
	if (harness === undefined) {
		harness = openNodeSqliteStorage(join(config.state_dir, `session-${index}.sqlite`)).then(async (storage) => {
			const opened = await Harness.open(
				storage,
				{
					models,
					registry,
					env: ({ cwd }) => new NodeExecutionEnv({ cwd }),
					settings: { retry: { enabled: false } },
					onReport: (report) => console.error(`pi-durable-adapter: ${report.kind}: ${report.error?.stack ?? report.error}`),
				},
				context,
			);
			opened.closed.then((end) => end.kind === "failed" && fail(end.error));
			return opened;
		});
		harnesses.set(index, harness);
	}
	return harness;
}

async function open(agent) {
	const harness = await openHarness(sessionsPerHarness === 0 ? 0 : Math.floor(agent / sessionsPerHarness));
	const conversation = await harness.createConversation(
		{
			ownership: { kind: "ownerless" },
			agent: {
				model: { provider: "openai", modelId: config.model },
				cwd: resolve(config.work_dir, `agent-${agent}`),
			},
		},
		context,
	);
	agents.set(agent, conversation);
	send({ type: "opened", agent });
}

async function submit({ agent, turn, text }) {
	let submission;
	try {
		submission = await agents
			.get(agent)
			.submit({ type: "input", content: text, requestId: `${agent}-${turn}` }, context);
	} catch (error) {
		send({ type: "error", agent, turn, reason: String(error?.message ?? error) });
		return;
	}
	send({ type: "accepted", agent, turn });
	const settled = await submission.wait(context);
	turns++;
	if (settled.status === "done") {
		send({ type: "settled", agent, turn, status: "done" });
	} else {
		const reason = [settled.reason, settled.detail].filter(Boolean).join(": ") || settled.status;
		send({ type: "settled", agent, turn, status: "failed", reason });
	}
}

async function finish() {
	if (finishing) return;
	finishing = true;
	for (const harness of harnesses.values()) await (await harness).close(context);
	const { user, system } = process.cpuUsage();
	console.error(
		`pi-durable-adapter: agents=${agents.size} harnesses=${harnesses.size} turns=${turns} cpu_us=${user + system} ` +
			`rss=${process.memoryUsage.rss()}`,
	);
	connection.end();
	process.exit(0);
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
		if (closed > 0 && closed === agents.size) finish().catch(fail);
		else fail(new Error("generator closed the socket before the last close"));
	});
});
server.on("error", fail);
server.listen(config.socket, () => console.log(JSON.stringify({ type: "ready" })));

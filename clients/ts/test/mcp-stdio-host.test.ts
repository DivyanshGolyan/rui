import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { execFileSync } from "node:child_process";
import { EventEmitter, once } from "node:events";
import { mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer as httpServer } from "node:http";
import { createSecureServer } from "node:http2";
import { createServer as netServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";

import { Rui, type Session } from "../src/index.ts";
import { readToolsStatus } from "../src/sessions.ts";

const binary = process.env.RUI_BINARY;
const version = "2026-07-28";
const subscriptionKey = "io.modelcontextprotocol/subscriptionId";
const fixture = `
import { connect } from "node:net";
import { createInterface } from "node:readline";
const socket = connect(Number(process.argv[2]), "127.0.0.1", () => {
    socket.write(JSON.stringify({method:"fixture/start",params:{pid:process.pid,cwd:process.cwd(),token:process.env.CHILD_TOKEN,ambient:process.env.RUI_TEST_HTTP_MCP_TOKEN,argv:process.argv.slice(3)}}) + "\\n");
});
createInterface({ input: process.stdin }).on("line", line => socket.write(line + "\\n")).on("close", () => socket.end());
createInterface({ input: socket }).on("line", line => {
    const message = JSON.parse(line);
    if (message.method === "fixture/crash") {
        process.stdout.write(message.prefix, () => process.exit(17));
        return;
    }
    process.stdout.write(line + "\\n");
});
`;

interface Request {
	method: string;
	id?: number;
	params?: {
		pid?: number;
		cwd?: string;
		token?: string;
		ambient?: string;
		argv?: string[];
		requestId?: number;
		arguments?: { marker?: string };
		_meta?: Record<string, string>;
	};
}
interface Observation { request: Request; socket: Socket }

function tool(name: string) {
	return { name, description: name, inputSchema: { type: "object", properties: { marker: { type: "string" } } } };
}

function jsonLine(socket: Socket, message: object) {
	socket.write(JSON.stringify(message) + "\n");
}

function sendResult({ request, socket }: Observation, result: object) {
	jsonLine(socket, { jsonrpc: "2.0", id: request.id, result });
}

function sendToolResult(ask: Observation, marker: string) {
	sendResult(ask, { content: [{ type: "text", text: marker }] });
}

async function results(session: Session, signal: AbortSignal): Promise<string[]> {
	const found: string[] = [];
	for await (const event of session.listActivity({ follow: true, signal })) {
		if (event.kind === "tool_result") found.push(event.text ?? await session.readContent(event));
		if (event.kind === "turn_ended") return found;
	}
	throw new Error("The Session did not end");
}

function modelResponse(input: { input: { role?: string; type?: string; content?: { text?: string }[]; tools?: { name?: string }[] }[]; tools?: { name?: string }[] }) {
	const user = input.input.findLastIndex((item) => item.role === "user");
	const prompt = input.input[user]?.content?.find((item) => item.text)?.text;
	assert.ok(prompt);
	const [name, marker] = prompt.split(" ");
	const finished = input.input.slice(user + 1).some((item) => item.type === "function_call_output");
	const offered = [...input.tools ?? [], ...input.input.flatMap((item) => item.tools ?? [])];
	if (!finished) assert.ok(offered.some((entry) => entry.name === name), `the frozen offer includes ${name}`);
	const item = finished
		? { type: "message", id: `message-${marker}`, status: "completed", role: "assistant", phase: "final_answer", content: [{ type: "output_text", text: "finished", annotations: [] }] }
		: { type: "function_call", id: `item-${marker}`, call_id: `call-${marker}`, name, arguments: JSON.stringify({ marker }) };
	return [
		{ type: "response.output_item.added", output_index: 0, item: { type: item.type, id: item.id } },
		{ type: "response.output_item.done", output_index: 0, item },
		{ type: "response.completed", response: { id: `reply-${marker}-${finished}`, status: "completed", model: "gpt-6.1-sol", output: [item], usage: { input_tokens: 7, output_tokens: 11, total_tokens: 18 } } },
	].map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n";
}

test("the native Host shares one modern stdio connection across lists, subscriptions and Actions", {
	skip: !binary ? "set RUI_BINARY to a built rui" : false,
	timeout: 30_000,
}, async (t) => {
	assert.ok(binary);
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-mcp-stdio-")));
	const cert = join(root, "cert.pem");
	const key = join(root, "key.pem");
	const child = join(root, "fixture.mjs");
	const envName = "RUI_TEST_HTTP_MCP_TOKEN";
	const priorToken = process.env[envName];
	process.env[envName] = "http-fixture-token";
	writeFileSync(child, fixture);
	execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1", "-days", "1"], { stdio: "pipe" });
	const provider = createSecureServer({ key: readFileSync(key), cert: readFileSync(cert) });
	provider.on("stream", (stream, headers) => {
		stream.setEncoding("utf8");
		let body = "";
		stream.on("data", (part: string) => { body += part; });
		stream.on("end", () => {
			if (headers[":path"] === "/catalog") {
				stream.respond({ ":status": 200, "content-type": "application/json" });
				stream.end("{}");
			} else if (headers[":path"] === "/v1/models") {
				stream.respond({ ":status": 200, "content-type": "application/json" });
				stream.end(JSON.stringify({ object: "list", data: [] }));
			} else {
				assert.equal(headers[":path"], "/v1/responses");
				stream.respond({ ":status": 200, "content-type": "text/event-stream" });
				stream.end(modelResponse(JSON.parse(body)));
			}
		});
	});
	const http = httpServer((request, response) => {
		assert.equal(request.headers.authorization, "Bearer http-fixture-token");
		request.setEncoding("utf8");
		let body = "";
		request.on("data", (part: string) => { body += part; });
		request.on("end", () => {
			const rpc: Request = JSON.parse(body);
			const result = rpc.method === "tools/list" ? { tools: [tool("http_echo")] } : { content: [{ type: "text", text: "http-result" }] };
			response.writeHead(200, { "content-type": "application/json", connection: "close" });
			response.end(JSON.stringify(rpc.method === "subscriptions/listen"
				? { jsonrpc: "2.0", id: rpc.id, error: { code: -32601, message: "unsupported" } }
				: { jsonrpc: "2.0", id: rpc.id, result }));
		});
	});
	let catalog = ["stdio_echo"];
	const events: Observation[] = [];
	const changed = new EventEmitter();
	const clients = new Set<Socket>();
	const control = netServer((socket) => {
		clients.add(socket);
		socket.once("close", () => clients.delete(socket));
		createInterface({ input: socket }).on("line", (line) => {
			const request: Request = JSON.parse(line);
			const event = { request, socket };
			events.push(event);
			changed.emit("request");
			switch (request.method) {
				case "server/discover":
					sendResult(event, { resultType: "complete", supportedVersions: [version], capabilities: {}, ttlMs: 0, cacheScope: "private" });
					break;
				case "tools/list":
					sendResult(event, { tools: catalog.map(tool) });
					break;
				case "subscriptions/listen":
					jsonLine(socket, { jsonrpc: "2.0", method: "notifications/subscriptions/acknowledged", params: { _meta: { [subscriptionKey]: request.id }, notifications: { toolsListChanged: true } } });
					break;
			}
		});
	});
	const signal = AbortSignal.any([t.signal, AbortSignal.timeout(25_000)]);
	async function observed(method: string, matches: (event: Observation) => boolean = () => true, since = 0) {
		for (;;) {
			const found = events.slice(since).find((entry) => entry.request.method === method && matches(entry));
			if (found) return found;
			await once(changed, "request", { signal });
		}
	}
	function call(marker: string) {
		return observed("tools/call", ({ request }) => request.params?.arguments?.marker === marker);
	}
	let rui: Rui | undefined;
	try {
		for (const server of [provider, http, control]) await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
		const providerAddress = provider.address();
		const httpAddress = http.address();
		const controlAddress = control.address();
		assert.ok(providerAddress && typeof providerAddress !== "string");
		assert.ok(httpAddress && typeof httpAddress !== "string");
		assert.ok(controlAddress && typeof controlAddress !== "string");
		rui = await Rui.connect({
			store: { sqlite: { dir: join(root, "store") } },
			providers: { codex: { endpoint: `https://127.0.0.1:${providerAddress.port}/v1/responses`, unauthenticated: true } },
			models: { catalogUrl: `https://127.0.0.1:${providerAddress.port}/catalog` },
			network: { caFile: cert },
			tools: { mcp: {
				local: { stdio: { command: process.execPath, args: [child, String(controlAddress.port), "one argument", ""], cwd: root, env: { CHILD_TOKEN: { value: "stdio-fixture-token" } } } },
				web: { url: `http://127.0.0.1:${httpAddress.port}/mcp`, bearerToken: { env: envName } },
			} },
		}, { binary });
		const host = rui;
		const startup = await readToolsStatus(host);
		assert.deepEqual(startup?.servers.map(({ server, last, tools }) => [server, last, Number(tools)]), [
			["local", "listed", 1], ["web", "listed", 1],
		]);
		async function catalogPublished(count: number) {
			for (;;) {
				signal.throwIfAborted();
				const status = await readToolsStatus(host);
				const local = status?.servers.find(({ server }) => server === "local");
				if (local?.last === "listed" && Number(local.tools) === count) return;
				await delay(20, undefined, { signal });
			}
		}
		const started = await observed("fixture/start");
		const firstPid = started.request.params?.pid;
		assert.ok(firstPid);
		assert.deepEqual(started.request.params, { pid: firstPid, cwd: root, token: "stdio-fixture-token", argv: ["one argument", ""] });
		assert.equal((await observed("tools/list")).socket, started.socket);
		const listen = await observed("subscriptions/listen");
		async function begin(name: string, marker: string) {
			const session = await host.sessions.create({ connection: "codex", model: "gpt-6.1-sol", effort: "low", compactAt: 100_000, workspace: root, tools: [name], permissionMode: "bypass" }, { idempotencyKey: randomUUID() });
			await session.send(`${name} ${marker}`, { idempotencyKey: randomUUID() });
			return session;
		}
		assert.deepEqual(await results(await begin("http_echo", "web"), signal), ["http-result"]);
		const first = await begin("stdio_echo", "first");
		const second = await begin("stdio_echo", "second");
		const [a, b] = await Promise.all([call("first"), call("second")]);
		assert.equal(a.socket, started.socket);
		assert.equal(b.socket, started.socket);
		assert.notEqual(a.request.id, b.request.id);
		assert.equal(a.request.params?._meta?.["dev.rui/sessionId"], first.id);
		assert.equal(b.request.params?._meta?.["dev.rui/sessionId"], second.id);
		sendToolResult(b, "second-reply");
		assert.deepEqual(await results(second, signal), ["second-reply"]);
		sendToolResult(a, "first-reply");
		assert.deepEqual(await results(first, signal), ["first-reply"]);

		const stopping = await begin("stdio_echo", "stopping");
		const surviving = await begin("stdio_echo", "surviving");
		const [stoppedCall, survivor] = await Promise.all([call("stopping"), call("surviving")]);
		const reloaded = await host.reloadTools("local");
		assert.equal(reloaded[0]?.outcome, "listed");
		await stopping.stop();
		const cancellation = await observed("notifications/cancelled", ({ request }) => request.params?.requestId === stoppedCall.request.id);
		assert.equal(cancellation.socket, started.socket);
		assert.match((await results(stopping, signal)).join("\n"), /Outcome unknown/i);
		sendToolResult(survivor, "sibling-reply");
		assert.deepEqual(await results(surviving, signal), ["sibling-reply"]);

		catalog = ["stdio_echo", "stdio_updated"];
		const beforeNotice = events.length;
		jsonLine(started.socket, { jsonrpc: "2.0", method: "notifications/tools/list_changed", params: { _meta: { [subscriptionKey]: listen.request.id } } });
		await observed("tools/list", (event) => event.socket === started.socket, beforeNotice);
		await catalogPublished(2);
		const doomed = await begin("stdio_updated", "lost");
		const lost = await call("lost");
		catalog = ["stdio_restarted"];
		const prefix = `{"jsonrpc":"2.0","id":${lost.request.id},"result":{"content":[`;
		jsonLine(started.socket, { method: "fixture/crash", prefix });
		const outcome = (await results(doomed, signal)).join("\n");
		assert.match(outcome, /Outcome unknown: .*connection closed before the answer was complete/i);
		assert.ok(outcome.includes(prefix));
		assert.doesNotMatch(outcome, /larger than/);
		const replacement = await observed("fixture/start", ({ socket }) => socket !== started.socket);
		const secondPid = replacement.request.params?.pid;
		assert.ok(secondPid);
		assert.notEqual(secondPid, firstPid);
		await observed("subscriptions/listen", ({ socket }) => socket === replacement.socket);
		await observed("tools/list", ({ socket }) => socket === replacement.socket);
		await catalogPublished(1);
		const recovered = await begin("stdio_restarted", "recovered");
		const after = await call("recovered");
		assert.equal(after.socket, replacement.socket);
		sendToolResult(after, "after-restart");
		assert.deepEqual(await results(recovered, signal), ["after-restart"]);
		assert.equal(events.filter(({ request }) => request.params?.arguments?.marker === "lost").length, 1);
		assert.equal(events.filter(({ request }) => request.method === "server/discover").length, 2);
		assert.equal(events.some(({ request }) => request.method === "initialize"), false);
		await host.close();
		rui = undefined;
		for (const pid of [firstPid, secondPid]) assert.throws(() => process.kill(pid, 0), { code: "ESRCH" });
	} finally {
		try {
			await rui?.close();
		} finally {
			for (const client of clients) client.destroy();
			control.close();
			http.closeAllConnections();
			http.close();
			provider.close();
			if (priorToken === undefined) delete process.env[envName]; else process.env[envName] = priorToken;
			rmSync(root, { recursive: true, force: true });
		}
	}
});

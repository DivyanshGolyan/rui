import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Http2ServerResponse, type ServerHttp2Session } from "node:http2";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";

import { Rui, RuiRequestError, type AgentSpec, type HostSettings } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

async function connect(settings: Partial<HostSettings> = {}): Promise<Rui> {
	const store = settings.store ?? { sqlite: { dir: join(realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-"))), "store") } };
	return Rui.connect({
		store,
		providers: { openai: { endpoint: "https://api.openai.com/v1/responses", key: "sk-ts-client-test" } },
		...settings,
	}, { binary: binary ?? "rui" });
}

const spec = { workspace: tmpdir(), connection: "openai", model: "gpt-6.1-sol", effort: "low", compactAt: 100000, tools: ["bash" as const], permissionMode: "ask" as const, label: "first" } satisfies AgentSpec;

test("create, list, send, update, interrupt and stop a Session", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:1" });
		assert.match(session.id, /^[0-9a-z]{6}$/);

		assert.equal((await rui.sessions.create(spec, { idempotencyKey: "chat:1" })).id, session.id);
		await assert.rejects(
			rui.sessions.create({ ...spec, label: "other" }, { idempotencyKey: "chat:1" }),
			(error: unknown) => error instanceof RuiRequestError && error.code === "idempotency_key_conflict",
		);

		const listed = await rui.sessions.list();
		assert.deepEqual(listed.map((each) => [each.id, each.label, each.parent]), [[session.id, "first", null]]);

		const receipt = await session.send("hello", { idempotencyKey: "msg:1", env: { PATH: "/usr/bin" } });
		assert.match(receipt.messageId, /^[0-9]+$/);
		assert.equal((await session.send("hello", { idempotencyKey: "msg:1" })).messageId, receipt.messageId);

		await session.update({ label: "renamed" });
		assert.equal((await rui.sessions.list())[0]?.label, "renamed");
		await session.update({ label: null });
		assert.equal((await rui.sessions.list())[0]?.label, null);

		await session.interrupt();
		await session.stop();

		await assert.rejects(
			rui.getSession("zzzzzz").update({ label: "x" }),
			(error: unknown) => error instanceof RuiRequestError && error.code === "unknown_session",
		);
	} finally {
		await rui.close();
	}
});

test("list returns newest first across page boundaries", { skip }, async () => {
	const rui = await connect();
	try {
		const ids = [];
		for (let index = 0; index < 11; index++) ids.push((await rui.sessions.create(spec, { idempotencyKey: `chat:order-${index}` })).id);
		assert.deepEqual((await rui.sessions.list()).map((each) => each.id), ids.reverse());
	} finally {
		await rui.close();
	}
});

test("models lists each provider's models", { skip }, async () => {
	const rui = await connect();
	try {
		const models = await rui.models();
		assert.ok(models.some((model) => model.connection === "openai" && model.id === "gpt-6.1-sol" && model.known), JSON.stringify(models));
	} finally {
		await rui.close();
	}
});

test("status reflects an idle Session and paused queued work", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:status" });
		const idle = await session.status();
		assert.deepEqual(idle, {
			archiveState: "active", state: "idle", since: idle.since, turn: null, operation: null, interruptTarget: null, retryOffer: null, pendingMessages: "0",
			canStop: false, decide: null,
			parent: null, label: "first", model: spec.model, effort: "low", tools: ["bash"], loadedTools: ["bash"], appTools: [], permissionMode: "ask", latestOutcome: null,
		});
		assert.match(idle.since, /^[1-9][0-9]*$/);
		await session.send("queued", { idempotencyKey: "status:message" });
		await session.update({ label: "Queued work", effort: "high" });
		const queued = await session.status();
		assert.deepEqual(queued, {
			...idle, state: "pending", since: queued.since, pendingMessages: "1", label: "Queued work", effort: "high",
			canStop: true, decide: null,
		});
		assert.match(queued.since, /^[1-9][0-9]*$/);
		await session.interrupt();
		assert.equal((await session.status()).pendingMessages, "1");
	} finally {
		await rui.close();
	}
});

test("status agrees with native and CLI inspection for configured and loaded tool intent", { skip }, async (t) => {
	assert.ok(binary);
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-tool-intent-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const storeDirectory = join(root, "store");
	const interfaceSettings = { dir: join(root, "interface") };
	mkdirSync(storeDirectory, { mode: 0o700 });
	writeFileSync(join(storeDirectory, "host.json"), JSON.stringify({ interface: interfaceSettings }), { mode: 0o600 });
	const rui = await connect({ store: { sqlite: { dir: storeDirectory } }, interface: interfaceSettings, execution: { paused: true } });
	try {
		const configurations = [
			{ tools: ["bash", "find_tools"], loadedTools: ["find_tools"] },
			{ tools: ["bash"], loadedTools: ["bash"] },
			{ tools: [], loadedTools: [] },
		];
		const session = await rui.sessions.create({ ...spec, ...configurations[0] }, { idempotencyKey: "chat:tool-intent" });
		const store = rui.hostInfo?.store;
		assert.ok(store);
		for (const [index, configuration] of configurations.entries()) {
			if (index > 0) await session.update(configuration);
			const status = await session.status();
			const native = JSON.parse((await rui.exchange("/v1/inspect-session", (canonicalStore) => JSON.stringify({
				version: WIRE_VERSION, kind: "inspect_session", store: canonicalStore, session: session.id,
			}))).toString("utf8")) as components["schemas"]["InspectSessionReply"];
			assert.equal(native.profile, "current");
			assert.ok(native.session);
			assert.deepEqual(status.tools, configuration.tools);
			assert.deepEqual(status.loadedTools, configuration.loadedTools);
			assert.deepEqual(native.session.tools, configuration.tools);
			assert.deepEqual(native.session.loaded_tools, configuration.loadedTools);
			for (const profile of ["current", "full"]) {
				const cli = JSON.parse(execFileSync(binary, [
					"session", "inspect", "--store", store, "--session", session.id, "--profile", profile,
				], { encoding: "utf8", env: { PATH: process.env.PATH, HOME: process.env.HOME, TMPDIR: process.env.TMPDIR } })) as components["schemas"]["InspectSessionReply"];
				assert.equal(cli.profile, profile);
				assert.deepEqual(cli.session, native.session);
			}
		}
	} finally {
		await rui.close();
	}
});

test("the feed lists entries, continues after a cursor, and reads long text", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:feed" });
		const long = "é".repeat(20_000);
		await session.send("first", { idempotencyKey: "msg:a" });
		await session.send(long, { idempotencyKey: "msg:b" });

		const all = [];
		for await (const entry of session.listActivity({ kinds: ["admission"] })) {
			assert.equal(entry.kind, "admission");
			if (entry.kind === "admission") all.push(entry);
		}
		assert.equal(all.length, 2);
		assert.equal(all[0]?.kind, "admission");
		assert.equal(all[0]?.text, "first");
		assert.equal(all[0]?.key, "msg:a");
		assert.equal(all[1]?.truncated, true);
		assert.equal(all[1]?.text, undefined);
		assert.equal(await session.readContent(all[1] as never), long);
		assert.deepEqual(await session.readContentBytes(all[1] as never), Buffer.from(long));

		const rest = [];
		for await (const entry of session.listActivity({ kinds: ["admission"], after: all[0]?.cursor as string })) rest.push(entry);
		assert.deepEqual(rest.map((entry) => entry.cursor), [all[1]?.cursor]);

		const followed = session.listActivity({ kinds: ["admission"], after: all[1]?.cursor as string, follow: true });
		const next = followed.next();
		await session.send("third", { idempotencyKey: "msg:c" });
		const third = (await next).value;
		assert.ok(third && third.kind === "admission");
		assert.equal(third.text, "third");
		await followed.return(undefined);
	} finally {
		await rui.close();
	}
});

test("an idle following feed ends when its signal aborts", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:abort" });
		const controller = new AbortController();
		const followed = session.listActivity({ follow: true, signal: controller.signal });
		const pending = followed.next();
		setTimeout(() => controller.abort(), 300);
		const result = await Promise.race([pending, new Promise((resolve) => setTimeout(() => resolve("hung"), 5_000))]);
		assert.deepEqual(result, { value: undefined, done: true });
	} finally {
		await rui.close();
	}
});

test("inline text keeps its last character and kind filters may come in any order", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:tail" });
		const texts = ["tail é", "tail €", "tail 😀"];
		for (const [index, text] of texts.entries()) await session.send(text, { idempotencyKey: `msg:${index}` });
		const seen = [];
		for await (const entry of session.listActivity({ kinds: ["stop", "admission", "admission"] })) {
			if (entry.kind === "admission") seen.push(entry.text);
		}
		assert.deepEqual(seen, texts);
	} finally {
		await rui.close();
	}
});

test("archive lists, explicit restore, replay and new Message restoration preserve work", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const session = await rui.sessions.create(spec, { idempotencyKey: "chat:archive" });
		assert.deepEqual(await session.archive({ idempotencyKey: "archive:idle" }), { archived: true, completion: "completed" });
		assert.equal((await session.status()).archiveState, "archived");
		assert.deepEqual(await rui.sessions.list(), []);
		assert.deepEqual((await rui.sessions.list({ archive: "archived" })).map((row) => [row.id, row.archiveState, row.state]), [[session.id, "archived", "idle"]]);
		assert.equal((await rui.sessions.list({ archive: "all" })).length, 1);

		assert.deepEqual(await session.unarchive({ idempotencyKey: "restore:idle" }), { archived: false, completion: "completed" });
		assert.equal((await session.status()).state, "idle");
		await session.archive({ idempotencyKey: "archive:idle" });
		assert.equal((await session.status()).archiveState, "active", "replay must not reapply archive intent after restore");
		assert.deepEqual(await rui.sessions.list({ archive: "archived" }), []);

		await session.archive({ idempotencyKey: "archive:again" });
		await session.send("fresh work restores", { idempotencyKey: "message:restore" });
		const restored = await session.status();
		assert.equal(restored.archiveState, "active");
		assert.equal(restored.state, "pending");
		assert.equal(restored.pendingMessages, "1");
		assert.equal((await rui.sessions.list())[0]?.id, session.id);
	} finally {
		await rui.close();
	}
});

test("an attached child accepts an explicit connection and refuses wider authority", { skip }, async () => {
	const rui = await connect();
	try {
		await rui.pause();
		const parent = await rui.sessions.create(spec, { idempotencyKey: "parent:root" });
		const childSpec = { parent: parent.id, connection: spec.connection, model: spec.model, effort: spec.effort, compactAt: spec.compactAt, tools: ["bash"], permissionMode: "ask" as const };
		const child = await rui.sessions.create(childSpec, { idempotencyKey: "parent:child" });
		assert.equal((await child.status()).parent, parent.id);
		assert.equal((await child.status()).pendingMessages, "0");
		assert.ok((await rui.sessions.list()).some((session) => session.id === child.id && session.parent === parent.id));
		assert.equal((await rui.sessions.create(childSpec, { idempotencyKey: "parent:child" })).id, child.id);
		for (const [overrides, code] of [
			[{ tools: ["web_search"] }, "tools_not_in_parent"],
			[{ permissionMode: "bypass" as const }, "permission_mode_wider_than_parent"],
			[{ workspace: tmpdir() }, "parent_workspace_forbidden"],
			[{ parent: "zzzzzz" }, "unknown_session"],
		] as const) {
			const grant = code === "tools_not_in_parent" || code === "permission_mode_wider_than_parent";
			await assert.rejects(rui.sessions.create({ ...childSpec, ...overrides } as never, { idempotencyKey: `parent:${code}` }),
				(error: unknown) => error instanceof RuiRequestError && error.code === code && (!grant || /parent.*Nothing was created/.test(error.message)));
		}
		await parent.update({ tools: ["bash", "web_search"], permissionMode: "bypass" });
		for (const [fields, code] of [
			[{ tools: ["web_search"] }, "tools_not_in_parent"],
			[{ permissionMode: "bypass" }, "permission_mode_wider_than_parent"],
		] as const) {
			for (const phase of ["fresh", "replay"]) {
				await assert.rejects(child.update(fields, { idempotencyKey: `edit:${code}` }),
					(error: unknown) => error instanceof RuiRequestError && error.code === code && /initial.*Nothing was changed/.test(error.message), phase);
			}
		}
	} finally {
		await rui.close();
	}
});

test("replaying an interruption cannot cut a later model call", { skip, timeout: 30_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-interrupt-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const connections = new Set<ServerHttp2Session>();
	const responses: Http2ServerResponse[] = [];
	const provider = createServer((request, response) => {
		request.resume();
		request.on("end", () => {
			if (request.url !== "/responses") { response.writeHead(200); response.end('{"data":[]}'); return; }
			responses.push(response);
			response.writeHead(200, { "content-type": "text/event-stream" });
		});
	});
	provider.on("session", (connection) => { connections.add(connection); connection.on("close", () => connections.delete(connection)); });
	provider.listen(0, "127.0.0.1");
	await once(provider, "listening");
	const address = provider.address();
	assert.ok(address && typeof address !== "string");
	let rui: Rui | undefined;
	const until = async (condition: () => Promise<boolean>) => {
		const deadline = Date.now() + 15_000;
		while (!(await condition())) { if (Date.now() >= deadline) throw new Error("timed out waiting for model call"); await sleep(50); }
	};
	try {
		rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } },
			providers: { codex: { endpoint: `http://127.0.0.1:${address.port}/responses`, unauthenticated: true } },
		}, { binary: binary ?? "rui" });
		const session = await rui.sessions.create({ connection: "codex", model: "gpt-6-sol", effort: "low", compactAt: 100000,
			workspace: root, tools: [], permissionMode: "ask" }, { idempotencyKey: "session" });
		await session.send("first", { idempotencyKey: "first" });
		await until(async () => responses.length >= 1 && (await session.status()).interruptTarget !== null);
		const first = (await session.status()).interruptTarget;
		assert.ok(first);
		await session.interrupt(first, { key: "interrupt" });
		await session.send("second", { idempotencyKey: "second" });
		await until(async () => { const current = (await session.status()).interruptTarget; return responses.length >= 2 && current !== null && current.operation !== first.operation; });
		await session.interrupt(first, { key: "interrupt" });
		const item = { type: "message", id: "done", status: "completed", role: "assistant", phase: "final_answer", content: [{ type: "output_text", text: "second completed", annotations: [] }] };
		const events = [ { type: "response.output_item.added", output_index: 0, item: { type: "message", id: item.id } },
			{ type: "response.output_item.done", output_index: 0, item },
			{ type: "response.completed", response: { id: "done-response", status: "completed", output: [item] } } ];
		responses[1]!.end(events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n");
		let completed = false;
		await until(async () => { for await (const entry of session.listActivity()) if (entry.kind === "assistant" && entry.text === "second completed") completed = true; return completed; });
		assert.equal(responses.length, 2);
	} finally {
		try { await rui?.close(); } finally { for (const connection of connections) connection.destroy(); await new Promise<void>((resolve) => provider.close(() => resolve())); }
	}
});

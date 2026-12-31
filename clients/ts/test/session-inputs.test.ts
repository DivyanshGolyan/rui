import { configured, queued } from "./mutation-reply.ts";
import assert from "node:assert/strict";
import { test } from "node:test";
import { launchFor } from "../src/client.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { openScripted, STORE } from "./scripted-host.ts";
import { Session, Sessions, type Link } from "../src/sessions.ts";

for (const delayed of [false, true]) {
	test(`Session writes keep their own keys and configuration with a ${delayed ? "delayed" : "ready"} Host`, async () => {
		const requests: unknown[] = [];
		const link: Link = { async exchange(_path, build) {
			if (delayed) await Promise.resolve();
			const { store, version, ...request } = JSON.parse(build("/ready"));
			assert.equal(store, "/ready");
			requests.push(request);
			return Buffer.from(JSON.stringify(request.kind === "message" ? queued(request.session, request.text.value) : configured(request.session, "k7m2qx")));
		} };
		const session = new Session(link, "k7m2qx");
		const options = { idempotencyKey: "first" };
		const schema = { properties: { value: { type: "string" } } };
		const fields = {
			tools: ["b", "a", "b"], label: "original", effort: null, metadata: { tag: "original" },
			outputSchema: schema, appTools: [{ name: "read", description: "Read", inputSchema: schema }],
		};
		const create = { preset: "standard", ...fields };
		const first = session.send("A", options);
		options.idempotencyKey = "create";
		const created = new Sessions(link).create(create, options);
		const updated = session.update(fields, { ...options, key: "update" });
		options.idempotencyKey = "second";
		create.preset = fields.label = fields.metadata.tag = "changed";
		fields.tools.push("c");
		schema.properties.value.type = "number";
		await Promise.all([first, created, updated, session.send("B", options)]);

		const original = { properties: { value: { type: "string" } } };
		const configuration = {
			tools: ["a", "b"], label: "original", effort: null, metadata: { tag: "original" },
			outputSchema: original, appTools: [{ name: "read", description: "Read", input_schema: original }],
		};
		assert.deepEqual(requests, [
			{ kind: "message", session: session.id, key: "first", text: { state: "value", value: "A" } },
			{ kind: "configure", session: "", key: "create", preset: "standard", configuration },
			{ kind: "configure", session: session.id, key: "update", configuration },
			{ kind: "message", session: session.id, key: "second", text: { state: "value", value: "B" } },
		]);
	});
}

test("create, list and send each post one fenced JSON request", { timeout: 10000 }, async (t) => {
	const common = { version: WIRE_VERSION, store: STORE };
	const configuration = { connection: "codex", model: "gpt-6-sol", tools: [], permissionMode: "ask" } as const;
	const text = "ts 雪";
	const { rui, close } = await openScripted([
		{ kind: "reply", status: 200, body: JSON.stringify(configured("")), expect: {
			path: "/v1/configure", body: { ...common, kind: "configure", key: "create", session: "", configuration },
		} },
		{ kind: "reply", status: 200, body: JSON.stringify({ sessions: [], next: null }), expect: {
			path: "/v1/list-sessions", body: { ...common, kind: "list_sessions", archive: "active", before: "0" },
		} },
		{ kind: "reply", status: 200, body: JSON.stringify(queued("abc123", text)), expect: {
			path: "/v1/message", body: { ...common, kind: "message", key: "ts", session: "abc123", text: { state: "value", value: text } },
		} },
	]);
	t.after(close);
	// @ts-expect-error JavaScript callers can still pass the old environment buffer
	await assert.rejects(rui.call("/v1/message", "{}", Buffer.alloc(0)), /environment/);
	const session = await rui.sessions.create(configuration, { idempotencyKey: "create" });
	assert.deepEqual(await rui.sessions.list(), []);
	assert.deepEqual(await session.send(text, { idempotencyKey: "ts" }), { messageId: "1" });
});

test("obsolete JavaScript options fail before a request or preset launch", async () => {
	const link: Link = { async exchange() { assert.fail("unexpected request"); } };
	const session = new Session(link, "abc123");
	const sessions = new Sessions(link);
	const stale = { model: "model", workspace: "/caller" };
	const list = { archive: "active", workspace: null } as const;
	await assert.rejects(sessions.create(stale, { idempotencyKey: "create" }), /workspace/);
	await assert.rejects(session.update(stale), /workspace/);
	await assert.rejects(sessions.list(list), /workspace/);
	assert.throws(() => launchFor({ presets: { review: stale } }, "/runtime", { binary: "/fixture/rui" }), /workspace/);
	for (const env of [undefined, {}, { X_CANARY: "ok" }]) {
		const options = { idempotencyKey: "send", env };
		await assert.rejects(session.send("text", options), /env/);
	}
});

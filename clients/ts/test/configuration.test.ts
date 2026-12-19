import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Rui, RuiRequestError, Session, type HostSettings, type SessionCreate, type SessionUpdate } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { configured } from "./mutation-reply.ts";

const id = "k7m2qx";

test("each changeable setting can be sent on its own", async () => {
	const settings = {
		connection: "work", model: "model", instructions: "", tools: [], loadedTools: [], permissionMode: "ask",
		outputSchema: null, compactAt: null, outputReservation: null, effort: null, label: null, appTools: [],
		compactionInstructions: null, metadata: null,
	} satisfies Required<SessionUpdate>;
	const sent: unknown[] = [];
	const session = new Session({ async exchange(path, build) {
		assert.equal(path, "/v1/configure");
		sent.push(JSON.parse(build("store")).configuration);
		return Buffer.from(JSON.stringify(configured(id)));
	} }, id);
	const singles = Object.entries(settings).map(([name, value]) => ({ [name]: value }));
	for (const fields of singles) await session.update(fields);
	assert.deepEqual(sent, singles);
});

for (const [key, value, code] of [
	["workspace", "/another", "workspace_is_immutable"], ["parent", "abc123", "parent_on_update"],
	["preferences", {}, "preferences_on_update"], ["preset", "review", "preset_on_update"],
] as const) {
	test(`a wider update object carrying ${key} fails before dispatch`, async () => {
		const session = new Session({ async exchange() { assert.fail("unexpected configure request"); } }, id);
		const fields = { model: "model", [key]: value };
		await assert.rejects(session.update(fields), error => error instanceof RuiRequestError && error.code === code);
	});
}

test("an empty Session handle cannot turn an update into creation", async () => {
	const session = new Session({ async exchange() { assert.fail("unexpected configure request"); } }, "");
	await assert.rejects(session.update({ model: "model" }), { code: "invalid_session_reference" });
});

function childTypes() {
	// @ts-expect-error even an empty declaration belongs to the lane root
	const direct: SessionCreate = { parent: id, model: "model", appTools: [] };
	// @ts-expect-error a preset does not let a child declare app tools
	const preset: SessionCreate = { parent: id, preset: "review", appTools: [] };
	void [direct, preset];
}
void childTypes;

const binary = process.env.RUI_BINARY;
test("the Host accepts a connection-only switch and refuses a different wire format", { skip: !binary }, async t => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-switch-")));
	let rui: Rui | undefined;
	t.after(async () => {
		await rui?.close();
		rmSync(root, { recursive: true, force: true });
	});
	const connections: HostSettings["connections"] = ["first", "second", "other"].map(name => ({
		name, label: name, base_url: "http://127.0.0.1:1/v1", credential: { kind: "none" }, headers: [], refusals: [],
		formats: [{ family: "responses", dialect: name === "other" ? "open-responses/1" : "openai-responses/3", web_search: false }],
		assign: [], models: { list: "catalog" },
	}));
	rui = await Rui.connect({
		store: { sqlite: { dir: join(root, "store") } }, providers: {}, connections, execution: { paused: true },
	}, { binary: binary ?? "rui" });
	const session = await rui.sessions.create({ workspace: root, connection: "first", model: "model-a", tools: [] }, { idempotencyKey: "root" });
	await session.update({ connection: "second" });
	await assert.rejects(session.update({ connection: "other" }), error => error instanceof RuiRequestError && error.code === "connection_wire_differs");
	const report = JSON.parse((await rui.call("/v1/inspect-session", JSON.stringify({
		version: WIRE_VERSION, kind: "inspect_session", store: rui.hostInfo?.store, session: session.id,
	}))).toString("utf8"));
	assert.equal(report.session.connection, "second");
	assert.equal(report.session.model, "model-a");
});

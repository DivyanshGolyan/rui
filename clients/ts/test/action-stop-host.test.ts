import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { Rui, RuiRequestError } from "../src/index.ts";
import { SCRIPTED_MODEL, ScriptedProvider } from "../src/testing.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";

const binary = process.env.RUI_BINARY;

type CurrentReport = Extract<components["schemas"]["InspectSessionReply"], { profile: "current"; work: unknown }>;

async function currentReport(rui: Rui, session: string): Promise<CurrentReport> {
	return JSON.parse((await rui.exchange("/v1/inspect-session", (store) => JSON.stringify({
		version: WIRE_VERSION, kind: "inspect_session", store, session,
	} satisfies components["schemas"]["InspectSessionRequest"]))).toString("utf8")) as CurrentReport;
}

test("stopAction reaches the native owner and recovers its original answer", { skip: binary ? false : "set RUI_BINARY to a built rui", timeout: 30_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-action-stop-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	provider.queue(
		{ toolCalls: [{ name: "bash", arguments: { cmd: "exit 99", description: "Await approval" }, callId: "held-call" }] },
		{ text: "done" },
	);
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({
			store: { sqlite: { dir: join(root, "store") } },
			...provider.settings,
		}, { binary: binary ?? "rui" });
		const spec = { workspace: root, connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000, tools: ["bash"], permissionMode: "ask" } satisfies Parameters<typeof rui.sessions.create>[0];
		const session = await rui.sessions.create(spec, { idempotencyKey: "session" });
		await session.send("run", { idempotencyKey: "message" });
		let action: string | undefined;
		for await (const entry of session.listActivity({ follow: true, signal: AbortSignal.any([t.signal, AbortSignal.timeout(20_000)]), kinds: ["approval_requested"] })) {
			if (entry.kind === "approval_requested") { action = entry.action; break; }
		}
		assert.ok(action, JSON.stringify({ requests: provider.requests.length, status: await session.status() }));
		const observe = JSON.parse((await rui.exchange("/v1/observe-command", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "observe_command", store, key: "message",
		} satisfies components["schemas"]["ObserveCommandRequest"]))).toString("utf8")) as components["schemas"]["ObserveCommandReply"];
		assert.ok("observation" in observe);
		const observation = observe.observation;
		assert.ok("kind" in observation && observation.kind === "message" && "work" in observation);
		assert.equal(observation.state, "waiting_for_permission");
		const waiting = await currentReport(rui, session.id);
		assert.deepEqual(observation.work, {
			state: waiting.work.state, first_action: waiting.work.first_action,
			actions: waiting.work.actions, replay_status: waiting.work.replay_status,
		});
		assert.equal(observation.work.state.kind, "approval");
		assert.equal(observation.work.first_action, action);
		assert.deepEqual(observation.work.actions, { stop: true, interrupt: null, decide: action, retry_offer: null });
		assert.deepEqual(waiting.actionable_permissions.map((permission) => permission.action), [action]);
		assert.equal(await session.stopAction(action, { idempotencyKey: "stop" }), null);
		const final = await session.readAction(action);
		assert.equal(final.state, "resolved");
		assert.ok(final.final);
		assert.equal(final.final.code, "cancelled");
		const current = await currentReport(rui, session.id);
		assert.deepEqual(current.actionable_permissions, []);
		assert.equal(current.work.first_action, null);
		assert.equal(current.work.actions.decide, null);
		assert.equal(await session.stopAction(action, { idempotencyKey: "stop" }), null);
		assert.equal(await session.stopAction(action, { idempotencyKey: "after" }), final.final.position);
		const foreign = await rui.sessions.create(spec, { idempotencyKey: "foreign" });
		await assert.rejects(foreign.stopAction(action), (error: unknown) => error instanceof RuiRequestError && error.code === "target_mismatch");
		await assert.rejects(session.stopAction("9223372036854775807"), (error: unknown) => error instanceof RuiRequestError && error.code === "unknown_action");
		await assert.rejects(session.stopAction("9223372036854775807", { idempotencyKey: "stop" }), (error: unknown) => error instanceof RuiRequestError && error.code === "idempotency_key_conflict");
	} finally {
		try { await rui?.close(); } finally {
			await provider.close();
		}
	}
});

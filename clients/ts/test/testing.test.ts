import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { Rui } from "ruicode";
import { SCRIPTED_MODEL, ScriptedProvider } from "ruicode/testing";

const binary = process.env.RUI_BINARY;

test("a scripted tool call then a final answer, read back from the second request", { skip: binary ? false : "set RUI_BINARY to a built rui", timeout: 60_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-scripted-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	provider.queue(
		{ toolCalls: [{ name: "bash", arguments: { cmd: "echo scripted-output", description: "Print a marker" }, callId: "call-1" }] },
		{ text: "done" },
	);
	const rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
	t.after(async () => {
		await rui.close();
		await provider.close();
	});
	const session = await rui.sessions.create({
		connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000,
		workspace: root, tools: ["bash"], loadedTools: ["bash"], permissionMode: "bypass",
	}, { idempotencyKey: "scripted:session" });
	await session.send("run the marker", { idempotencyKey: "scripted:message" });
	let answer: string | undefined;
	for await (const entry of session.listActivity({ follow: true, signal: AbortSignal.any([t.signal, AbortSignal.timeout(45_000)]) })) {
		if (entry.kind === "assistant") answer = entry.text ?? "";
		if (entry.kind === "turn_ended") {
			assert.equal(entry.ending, "done", JSON.stringify(entry));
			break;
		}
	}
	assert.equal(answer, "done");
	assert.equal(provider.requests.length, 2);
	const [first, second] = provider.requests as [ScriptedProvider["requests"][number], ScriptedProvider["requests"][number]];
	assert.equal(first.model, SCRIPTED_MODEL);
	// Rui offers tools in `tools` or, for a cache-safe change, as an `additional_tools` input item.
	assert.match(JSON.stringify([first.tools, first.input]), /"name":"bash"/);
	const call = second.input.find((item) => (item as { type?: string }).type === "function_call") as { call_id: string; name: string } | undefined;
	assert.deepEqual({ call_id: call?.call_id, name: call?.name }, { call_id: "call-1", name: "bash" });
	const output = second.input.find((item) => (item as { type?: string }).type === "function_call_output") as { call_id: string; output: unknown } | undefined;
	assert.equal(output?.call_id, "call-1");
	assert.match(JSON.stringify(output?.output), /scripted-output/);
	const calls = [];
	for await (const entry of session.listActivity()) if (entry.kind === "model_call") calls.push(entry);
	assert.equal(calls.length, 2);
	for (const [index, entry] of calls.entries()) {
		const rebuilt = await session.readModelRequest((entry as { operation: string }).operation);
		assert.ok(rebuilt.equals(provider.bodies[index] as Buffer), `request ${index + 1} rebuilt differently`);
	}
	await assert.rejects(session.readModelRequest("999999"), /OperationNotFound/);
});

test("a scripted context overflow ends the Turn without an answer", { skip: binary ? false : "set RUI_BINARY to a built rui", timeout: 60_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-scripted-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	provider.queue({ contextOverflow: true });
	const rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
	t.after(async () => {
		await rui.close();
		await provider.close();
	});
	const session = await rui.sessions.create({
		connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000, workspace: root, tools: [], permissionMode: "ask",
	}, { idempotencyKey: "scripted:overflow" });
	await session.send("hello", { idempotencyKey: "scripted:overflow-message" });
	for await (const entry of session.listActivity({ follow: true, signal: AbortSignal.any([t.signal, AbortSignal.timeout(45_000)]) })) {
		if (entry.kind === "turn_ended") {
			assert.notEqual(entry.ending, "done", JSON.stringify(entry));
			break;
		}
	}
	assert.ok(provider.requests.length >= 1);
});

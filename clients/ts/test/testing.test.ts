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

test("the transcript holds readable reasoning and each call's offered tool definitions", { skip: binary ? false : "set RUI_BINARY to a built rui", timeout: 60_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-scripted-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	provider.queue({ text: "done", reasoning: { summary: ["weighing it", "deciding"], text: ["the raw thought"] } });
	const rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
	t.after(async () => {
		await rui.close();
		await provider.close();
	});
	const session = await rui.sessions.create({
		connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000,
		workspace: root, tools: ["bash"], loadedTools: ["bash"], permissionMode: "bypass",
	}, { idempotencyKey: "scripted:transcript" });
	await session.send("think first", { idempotencyKey: "scripted:transcript-message" });
	for await (const entry of session.listActivity({ follow: true, signal: AbortSignal.any([t.signal, AbortSignal.timeout(45_000)]) })) {
		if (entry.kind === "turn_ended") break;
	}
	const rows = [];
	for await (const entry of session.listActivity({ kinds: ["reasoning", "model_call"] })) rows.push(entry);
	const reasoning = rows.filter((entry) => entry.kind === "reasoning");
	assert.deepEqual(reasoning.map((entry) => [entry.part, entry.text]), [["summary", "weighing it"], ["summary", "deciding"], ["text", "the raw thought"]]);
	const call = rows.find((entry) => entry.kind === "model_call");
	assert.ok(call?.kind === "model_call" && call.tools !== null, JSON.stringify(call));
	const tools = JSON.parse(await session.readContent(call)) as { name: string; server: string | null; description: string; input_schema: unknown }[];
	assert.equal(tools.length, Number(call.tools.count));
	const bash = tools.find((tool) => tool.name === "bash");
	assert.ok(bash !== undefined && bash.server === null && bash.description.length > 0 && typeof bash.input_schema === "object", JSON.stringify(tools));
	// The request the provider saw offered the same tools.
	assert.match(JSON.stringify([provider.requests[0]?.tools, provider.requests[0]?.input]), /"name":"bash"/);
});

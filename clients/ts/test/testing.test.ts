import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { Rui } from "ruicode";
import { SCRIPTED_MODEL, ScriptedProvider } from "ruicode/testing";

const binary = process.env.RUI_BINARY;

test("only an explicit shell open returns directory guidance to the model", { skip: binary ? false : "set RUI_BINARY to a built rui", timeout: 60_000 }, async (t) => {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-scripted-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	writeFileSync(join(root, "AGENTS.md"), "scripted-guidance");
	provider.queue(
		{ toolCalls: [{ name: "shell", arguments: { operation: "open", directory: root }, callId: "call-1" }] },
		{ text: "done" },
	);
	const rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
	t.after(async () => {
		await rui.close();
		await provider.close();
	});
	const session = await rui.sessions.create({
		connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000,
		tools: ["shell"], loadedTools: ["shell"], permissionMode: "bypass",
	}, { idempotencyKey: "scripted:session" });
	await session.send("open the shell", { idempotencyKey: "scripted:message" });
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
	const [first, second] = provider.requests;
	assert.ok(first && second);
	assert.equal(first.model, SCRIPTED_MODEL);
	assert.match(JSON.stringify([first.tools, first.input]), /"name":"shell"/);
	assert.doesNotMatch(JSON.stringify(first), /scripted-guidance/);
	assert.ok(!JSON.stringify(first).includes(root));
	const output = second.input.find((item) => item !== null && typeof item === "object" && "type" in item && item.type === "function_call_output");
	assert.ok(output && typeof output === "object" && "call_id" in output && "output" in output);
	assert.equal(output.call_id, "call-1");
	assert.ok(typeof output.output === "string");
	assert.match(output.output, /scripted-guidance/);
	assert.ok(output.output.includes(root));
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
		connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000, tools: [], permissionMode: "ask",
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
		tools: ["shell"], loadedTools: ["shell"], permissionMode: "bypass",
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
	const shell = tools.find((tool) => tool.name === "shell");
	assert.ok(shell !== undefined && shell.server === null && shell.description.length > 0 && typeof shell.input_schema === "object", JSON.stringify(tools));
	assert.match(JSON.stringify([provider.requests[0]?.tools, provider.requests[0]?.input]), /"name":"shell"/);
});

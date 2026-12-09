import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";

import { Rui, RuiRequestError, type Session, type TranscriptItem } from "../src/index.ts";
import { SCRIPTED_MODEL, ScriptedProvider } from "../src/testing.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

const SOURCE = { system: "pi-durable", version: "pi-durable-1.6.0", id: "maps/conversation-1" };
const LOST_RESULT = "The source of this imported history stopped before this call returned. Rui did not run it.";

const CONVERSATION: TranscriptItem[] = [
	{ kind: "instructions", text: "be brief" },
	{ kind: "user", parts: [{ kind: "text", text: "read notes.md and plan.md" }] },
	{
		kind: "assistant", dialect: "openai_responses", model: SCRIPTED_MODEL, replies: [
			{ kind: "reasoning", bag: JSON.stringify({ type: "reasoning", id: "rs_1", summary: [], encrypted_content: "opaque" }) },
			{ kind: "text", text: "Reading both." },
			{
				kind: "call", call_id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "notes.md" }),
				result: { outcome: "succeeded", parts: [{ kind: "text", text: "the notes" }] },
			},
			{
				kind: "call", call_id: "call-2", name: "read_file", arguments: JSON.stringify({ path: "plan.md" }),
				result: { outcome: "lost", parts: [] },
			},
		],
	},
	{
		kind: "assistant", dialect: "anthropic_messages", model: SCRIPTED_MODEL, replies: [
			{ kind: "reasoning", bag: JSON.stringify({ type: "thinking", thinking: "plan", signature: "sig" }) },
			{ kind: "text", text: "Here is the plan." },
		],
	},
];

const PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

const REFUSED: readonly [TranscriptItem, string][] = [
	[{ kind: "head", first_kept: 0, summary: "earlier work" }, "head_before_input"],
];

const PICTURED: TranscriptItem[] = [
	{ kind: "user", parts: [{ kind: "text", text: "show me the pixel" }] },
	{
		kind: "assistant", dialect: "openai_responses", model: SCRIPTED_MODEL, replies: [
			{ kind: "text", text: "Here it is." },
			{
				kind: "call", call_id: "call-1", name: "read_image", arguments: JSON.stringify({ path: "pixel.png" }),
				result: { outcome: "succeeded", parts: [{ kind: "text", text: "look" }, { kind: "image", media_type: "image/png", data: PIXEL_PNG }] },
			},
		],
	},
	{ kind: "assistant", dialect: "openai_responses", model: SCRIPTED_MODEL, replies: [{ kind: "text", text: "That is the pixel." }] },
];

const PICTURED_MESSAGE: TranscriptItem[] = [
	{ kind: "user", parts: [{ kind: "text", text: "what is this?" }, { kind: "image", media_type: "image/png", data: PIXEL_PNG }] },
	{ kind: "assistant", dialect: "openai_responses", model: SCRIPTED_MODEL, replies: [{ kind: "text", text: "One pixel." }] },
];

const HISTORY = [
	["user", "read notes.md and plan.md"],
	["assistant", "Reading both."],
	["tool_result", "the notes"],
	["tool_result", LOST_RESULT],
	["assistant", "Here is the plan."],
];

function tempRoot(t: TestContext): string {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-history-import-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	return root;
}

async function connect(provider: ScriptedProvider, root: string): Promise<Rui> {
	return Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
}

async function freshSession(rui: Rui, root: string): Promise<Session> {
	return rui.sessions.create({
		workspace: root, connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000,
		tools: [], permissionMode: "bypass",
	}, { idempotencyKey: "session" });
}

async function instructionsOf(session: Session, t: TestContext): Promise<string[]> {
	const read: string[] = [];
	for await (const entry of session.listActivity({ kinds: ["instruction"], signal: t.signal })) {
		if (entry.kind !== "instruction") continue;
		read.push(entry.text ?? await session.readContent(entry));
	}
	return read;
}

async function historyOf(session: Session, t: TestContext): Promise<string[][]> {
	const read: string[][] = [];
	for await (const entry of session.listActivity({ kinds: ["user", "assistant", "tool_result"], signal: t.signal })) {
		if (entry.kind !== "user" && entry.kind !== "assistant" && entry.kind !== "tool_result") continue;
		read.push([entry.kind, entry.text ?? await session.readContent(entry)]);
	}
	return read;
}

test("IMP-1 one call imports a foreign conversation into a fresh Session, which reads it back as its own history", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await freshSession(rui, root);

		for (const [item, code] of REFUSED) {
			await assert.rejects(
				rui.importHistory({ session: session.id, source: SOURCE, items: [item] }),
				(error: unknown) => error instanceof RuiRequestError && error.code === code,
				`${item.kind} is refused by ${code}`,
			);
		}

		const imported = await rui.importHistory({ session: session.id, source: SOURCE, items: CONVERSATION });

		assert.match(imported.importId, /^[0-9]+$/);
		assert.deepEqual(
			{ sealed: imported.sealed, landed: imported.landed, sent: imported.sent, skipped: imported.skipped },
			{ sealed: true, landed: 4, sent: 4, skipped: 0 },
		);
		assert.equal(imported.droppedReasoning, 1);
		assert.deepEqual(await historyOf(session, t), HISTORY);
		assert.deepEqual(await instructionsOf(session, t), ["be brief"]);
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("IMP-3 an imported tool result keeps its image, which the Session reads back as its own part list", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await freshSession(rui, root);

		const imported = await rui.importHistory({ session: session.id, source: SOURCE, items: PICTURED });
		assert.deepEqual({ sealed: imported.sealed, landed: imported.landed }, { sealed: true, landed: 3 });

		const results = [];
		for await (const entry of session.listActivity({ kinds: ["tool_result"], signal: t.signal })) {
			if (entry.kind === "tool_result") results.push(entry);
		}
		assert.equal(results.length, 1);
		const result = results[0]!;
		assert.equal(result.content?.type, "parts");
		assert.deepEqual(result.parts?.map((part) => part.type), ["text", "image"]);
		const text = result.parts![0]!;
		assert.equal(text.type === "text" ? text.text : undefined, "look");
		const image = result.parts![1]!;
		assert.deepEqual(
			image.type === "image" ? { mime: image.mime, width: image.width, height: image.height, name: image.name } : undefined,
			{ mime: "image/png", width: 1, height: 1, name: null },
		);
		assert.equal((await session.readPart(result, 1)).toString("base64"), PIXEL_PNG);
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("IMP-5 an imported user Message keeps its image, which the Session reads back as its own part list", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await freshSession(rui, root);

		const imported = await rui.importHistory({ session: session.id, source: SOURCE, items: PICTURED_MESSAGE });
		assert.deepEqual({ sealed: imported.sealed, landed: imported.landed }, { sealed: true, landed: 2 });

		const messages = [];
		for await (const entry of session.listActivity({ kinds: ["user"], signal: t.signal })) {
			if (entry.kind === "user") messages.push(entry);
		}
		assert.equal(messages.length, 1);
		const message = messages[0]!;
		assert.equal(message.content?.type, "parts");
		assert.deepEqual(message.parts?.map((part) => part.type), ["text", "image"]);
		const text = message.parts![0]!;
		assert.equal(text.type === "text" ? text.text : undefined, "what is this?");
		const image = message.parts![1]!;
		assert.deepEqual(
			image.type === "image" ? { mime: image.mime, width: image.width, height: image.height, name: image.name } : undefined,
			{ mime: "image/png", width: 1, height: 1, name: null },
		);
		assert.equal((await session.readPart(message, 1)).toString("base64"), PIXEL_PNG);
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("IMP-2 a reader that stopped mid-import resumes through begin, seals, and finds a sealed import done", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await freshSession(rui, root);

		const stopped = new AbortController();
		async function* untilStopped(): AsyncGenerator<TranscriptItem> {
			yield CONVERSATION[0]!;
			stopped.abort(new Error("the reader stopped"));
			yield CONVERSATION[1]!;
		}
		await assert.rejects(rui.importHistory({ session: session.id, source: SOURCE, items: untilStopped(), signal: stopped.signal }));

		const resumed = await rui.importHistory({ session: session.id, source: SOURCE, items: CONVERSATION });
		assert.deepEqual(
			{ sealed: resumed.sealed, landed: resumed.landed, sent: resumed.sent, skipped: resumed.skipped, dropped: resumed.droppedReasoning },
			{ sealed: true, landed: 4, sent: 3, skipped: 1, dropped: 1 },
		);
		assert.deepEqual(await historyOf(session, t), HISTORY);
		assert.deepEqual(await instructionsOf(session, t), ["be brief"]);

		const again = await rui.importHistory({ session: session.id, source: SOURCE, items: CONVERSATION });
		assert.deepEqual(
			{ id: again.importId, sealed: again.sealed, landed: again.landed, sent: again.sent },
			{ id: resumed.importId, sealed: true, landed: 4, sent: 0 },
		);
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

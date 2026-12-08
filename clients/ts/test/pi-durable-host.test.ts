import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";

import { Rui, Session } from "../src/index.ts";
import { importAll, sessionKeyOf, type PiImportOptions } from "../src/pi-durable/import.ts";
import { PI_ENTRY, type PiEntryRecord } from "../src/pi-durable/storage.ts";
import { SCRIPTED_MODEL, ScriptedProvider } from "../src/testing.ts";
import { assistantEntry, fired, FakePiStorage, RESPONSES_SIGNATURE, resultEntry, systemEntry, userEntry } from "./pi-durable-fake.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

/** What the Store resolves a call the source lost with (`src/store` writes it, not this client). */
const LOST_RESULT = "The source of this imported history stopped before this call returned. Rui did not run it.";

const NAMESPACE = "maps";

/**
 * One pi-durable namespace with two conversations. The first holds every entry kind: a system
 * prompt, user input, an assistant entry whose two calls the source answered once and lost once,
 * a compaction head, an assistant entry another dialect wrote, an application's own kind and a
 * display-only entry.
 */
const CONVERSATIONS: Readonly<Record<number, readonly PiEntryRecord[]>> = {
	1: [
		systemEntry(1, "be brief"),
		userEntry(2, "read notes.md and plan.md"),
		assistantEntry(3, {
			role: "assistant", api: "openai-responses", model: SCRIPTED_MODEL,
			content: [
				{ type: "thinking", thinking: "plan", thinkingSignature: RESPONSES_SIGNATURE },
				{ type: "text", text: "Reading both." },
				{ type: "toolCall", id: "c1", name: "read_file", arguments: { path: "notes.md" } },
				{ type: "toolCall", id: "c2", name: "read_file", arguments: { path: "plan.md" } },
			],
		}),
		resultEntry(4, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "the notes" }], isError: false }),
		userEntry(5, "and now the plan"),
		{ id: 6, conversationId: 1, kind: PI_ENTRY.compaction, head: 2, model: [{ role: "user", content: "earlier: we read the notes" }] },
		assistantEntry(7, {
			role: "assistant", api: "anthropic-messages", model: SCRIPTED_MODEL,
			content: [{ type: "thinking", thinking: "[Reasoning redacted]", thinkingSignature: "sealed", redacted: true }, { type: "text", text: "Here is the plan." }],
		}),
		{ id: 8, conversationId: 1, kind: "drift.ticket", model: [{ role: "user", content: "a ticket note" }] },
		{ id: 9, conversationId: 1, kind: PI_ENTRY.user },
	],
	2: [
		userEntry(1, "hello"),
		assistantEntry(2, { role: "assistant", api: "openai-responses", model: SCRIPTED_MODEL, content: [{ type: "text", text: "hi" }] }),
	],
};

const HISTORY: Readonly<Record<number, string[][]>> = {
	1: [
		["user", "read notes.md and plan.md"],
		["assistant", "Reading both."],
		["tool_result", "the notes"],
		["tool_result", LOST_RESULT],
		["user", "and now the plan"],
		["assistant", "Here is the plan."],
	],
	2: [["user", "hello"], ["assistant", "hi"]],
};

/** What conversation 1 leaves behind: its system prompt and its compaction head have no Store
 * door yet, and its own two entry kinds say nothing the hub can carry. */
const SKIPPED_1 = { instructions: 1, head: 1, customKind: 1, displayOnly: 1 };

function tempRoot(t: TestContext): string {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-pi-durable-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	return root;
}

function options(root: string): PiImportOptions {
	return {
		namespace: NAMESPACE,
		// A real caller passes chord's `Context`; the fake storage only records what it was given.
		context: { abortSignal: undefined },
		// One entry per scan, so a stop lands between two items of one conversation.
		pageSize: 1,
		session: {
			workspace: root, connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000,
			tools: [], permissionMode: "bypass",
		},
	};
}

/** The imported history as the Session's own feed reads it back. */
async function historyOf(rui: Rui, session: string, t: TestContext): Promise<string[][]> {
	// `sessions` creates and lists; a Session read by id is the client's own `Session` over the Host.
	const opened = new Session(rui, session);
	const read: string[][] = [];
	for await (const entry of opened.listActivity({ kinds: ["user", "assistant", "tool_result"], signal: t.signal })) {
		if (entry.kind !== "user" && entry.kind !== "assistant" && entry.kind !== "tool_result") continue;
		read.push([entry.kind, entry.text ?? await opened.readContent(entry)]);
	}
	return read;
}

test("PID-10 importAll reads a pi-durable storage through its Storage methods and each conversation reads back as a Session's own history", { skip, timeout: 120_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
		// The storage holds no tables, only the three `Storage` reads, so an import that works
		// through it works through Drift's MySQL storage too.
		const storage = new FakePiStorage(CONVERSATIONS);

		const run = await importAll(rui, storage, options(root));

		assert.deepEqual(run.failed, []);
		assert.deepEqual(run.conversations.map(({ conversationId, sealed, sent, landed }) => ({ conversationId, sealed, sent, landed })), [
			{ conversationId: 1, sealed: true, sent: 4, landed: 4 },
			{ conversationId: 2, sealed: true, sent: 2, landed: 2 },
		]);
		// Conversation 1's second answer came from another dialect, so the Host left its reasoning out.
		assert.deepEqual(run.conversations.map(({ droppedReasoning }) => droppedReasoning), [1, 0]);
		assert.deepEqual(fired(run.conversations[0]!.skipped), SKIPPED_1);
		assert.deepEqual(fired(run.conversations[1]!.skipped), {});
		assert.deepEqual(fired(run.skipped), SKIPPED_1);

		for (const imported of run.conversations) {
			assert.deepEqual(await historyOf(rui, imported.session, t), HISTORY[imported.conversationId]);
		}
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("PID-11 a run the storage stopped mid-conversation resumes in the same Sessions and lands the rest", { skip, timeout: 120_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
		// The storage stops once, on conversation 1's fifth scan: its first item has landed by then.
		const storage = new FakePiStorage(CONVERSATIONS, { conversationId: 1, onCall: 5 });

		const stopped = await importAll(rui, storage, options(root));

		assert.deepEqual(stopped.failed.map(({ conversationId }) => conversationId), [1]);
		assert.match(String((stopped.failed[0]!.error as Error).message), /the storage stopped reading conversation 1/);
		// The conversations after it are independent, so conversation 2 imported whole.
		assert.deepEqual(stopped.conversations.map(({ conversationId, sealed, landed }) => ({ conversationId, sealed, landed })), [
			{ conversationId: 2, sealed: true, landed: 2 },
		]);

		const resumed = await importAll(rui, storage, options(root));

		assert.deepEqual(resumed.failed, []);
		assert.deepEqual(resumed.conversations.map(({ conversationId, sealed, sent, landed }) => ({ conversationId, sealed, sent, landed })), [
			// Conversation 1 kept the one item the stopped run landed and sent the three missing.
			{ conversationId: 1, sealed: true, sent: 3, landed: 4 },
			// Conversation 2 was already sealed, so the resume sent it nothing.
			{ conversationId: 2, sealed: true, sent: 0, landed: 2 },
		]);
		// A sealed import is answered by begin, so the resume read conversation 2's entries no
		// second time: running the eager import again costs one read per conversation.
		assert.equal(storage.calls.get(2), 2, "two entries read one at a time, by the first run alone");
		// The same Session each time: the key names the namespace and the conversation, nothing else.
		for (const imported of resumed.conversations) {
			assert.equal(imported.session, await sessionOf(rui, root, imported.conversationId));
			// The end state an uninterrupted run leaves: the stop cost the history nothing.
			assert.deepEqual(await historyOf(rui, imported.session, t), HISTORY[imported.conversationId]);
		}
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

/** The Session the key of `conversationId` names, which `sessions.create` answers every run it is
 * given the spec the first run created it with. */
async function sessionOf(rui: Rui, root: string, conversationId: number): Promise<string> {
	const session = await rui.sessions.create(options(root).session, { idempotencyKey: sessionKeyOf(NAMESPACE, conversationId) });
	return session.id;
}

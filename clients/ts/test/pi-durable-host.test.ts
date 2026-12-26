import assert from "node:assert/strict";
import { test, type TestContext } from "node:test";

import { type Rui, Session, type SessionCreate } from "../src/index.ts";
import { importAll, importConversation, sessionKeyOf, type PiImportOptions } from "../src/pi-durable/import.ts";
import { PI_ENTRY, type PiAssistantMessage, type PiEntryRecord } from "../src/pi-durable/storage.ts";
import { SCRIPTED_MODEL } from "../src/testing.ts";
import { firstModelCall, rowsOfContext, withHost } from "./conformance.ts";
import { assistantEntry, fired, FakePiStorage, RESPONSES_SIGNATURE, resultEntry, systemEntry, userEntry } from "./pi-durable-fake.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

const LOST_RESULT = "The source of this imported history stopped before this call returned. Rui did not run it.";

const NAMESPACE = "maps";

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
		userEntry(4, "and now the plan"),
		resultEntry(5, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "the notes" }], isError: false }),
		{ id: 6, conversationId: 1, kind: PI_ENTRY.compaction, head: 2, model: [{ role: "user", content: "earlier: we read the notes" }] },
		{ id: 7, conversationId: 1, kind: "drift.ticket", model: [{ role: "user", content: "a ticket note" }, { role: "user", content: "a follow-up" }] },
		assistantEntry(8, {
			role: "assistant", api: "anthropic-messages", model: SCRIPTED_MODEL,
			content: [{ type: "thinking", thinking: "[Reasoning redacted]", thinkingSignature: "sealed", redacted: true }, { type: "text", text: "Here is the plan." }],
		}),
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
		["user", "a ticket note"],
		["user", "a follow-up"],
		["assistant", "Here is the plan."],
	],
	2: [["user", "hello"], ["assistant", "hi"]],
};

const SKIPPED_1 = { displayOnly: 1 };

function options(session: PiImportOptions["session"]): PiImportOptions {
	return { namespace: NAMESPACE, context: { abortSignal: undefined }, pageSize: 1, session };
}

async function historyOf(rui: Rui, session: string, t: TestContext): Promise<string[][]> {
	const opened = new Session(rui, session);
	const read: string[][] = [];
	for await (const entry of opened.listActivity({ kinds: ["user", "assistant", "tool_result"], signal: t.signal })) {
		if (entry.kind !== "user" && entry.kind !== "assistant" && entry.kind !== "tool_result") continue;
		read.push([entry.kind, entry.text ?? await opened.readContent(entry)]);
	}
	return read;
}

test("PID-10 importAll reads a pi-durable storage through its Storage methods and each conversation reads back as a Session's own history", { skip, timeout: 120_000 }, async (t) => {
	await withHost(t, async ({ rui, session }, provider) => {
		const storage = new FakePiStorage(CONVERSATIONS);

		const run = await importAll(rui, storage, options(session));

		assert.deepEqual(run.failed, []);
		assert.deepEqual(run.conversations.map(({ conversationId, sealed, sent, landed }) => ({ conversationId, sealed, sent, landed })), [
			{ conversationId: 1, sealed: true, sent: 8, landed: 8 },
			{ conversationId: 2, sealed: true, sent: 2, landed: 2 },
		]);
		assert.deepEqual(run.conversations.map(({ droppedReasoning }) => droppedReasoning), [1, 0]);
		assert.deepEqual(fired(run.conversations[0]!.skipped), SKIPPED_1);
		assert.deepEqual(fired(run.conversations[1]!.skipped), {});
		assert.deepEqual(fired(run.skipped), SKIPPED_1);

		for (const imported of run.conversations) {
			assert.deepEqual(await historyOf(rui, imported.session, t), HISTORY[imported.conversationId]);
		}
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	});
});

test("PID-11 a run the storage stopped mid-conversation resumes in the same Sessions and lands the rest", { skip, timeout: 120_000 }, async (t) => {
	await withHost(t, async ({ rui, session }, provider) => {
		const storage = new FakePiStorage(CONVERSATIONS, { conversationId: 1, onCall: 5 });

		const stopped = await importAll(rui, storage, options(session));

		assert.deepEqual(stopped.failed.map(({ conversationId }) => conversationId), [1]);
		assert.match(String((stopped.failed[0]!.error as Error).message), /the storage stopped reading conversation 1/);
		assert.deepEqual(stopped.conversations.map(({ conversationId, sealed, landed }) => ({ conversationId, sealed, landed })), [
			{ conversationId: 2, sealed: true, landed: 2 },
		]);

		const resumed = await importAll(rui, storage, options(session));

		assert.deepEqual(resumed.failed, []);
		assert.deepEqual(resumed.conversations.map((result) => result.scan), [{ scanned: 9, consumed: 8 }, null]);
		assert.deepEqual(resumed.conversations.map(({ conversationId, sealed, sent, landed }) => ({ conversationId, sealed, sent, landed })), [
			{ conversationId: 1, sealed: true, sent: 6, landed: 8 },
			{ conversationId: 2, sealed: true, sent: 0, landed: 2 },
		]);
		assert.equal(storage.calls.get(2), 2, "two entries read one at a time, by the first run alone");
		for (const imported of resumed.conversations) {
			assert.equal(imported.session, await sessionOf(rui, session, imported.conversationId));
			assert.deepEqual(await historyOf(rui, imported.session, t), HISTORY[imported.conversationId]);
		}
		assert.equal(provider.requests.length, 0, "an import asks the provider for nothing");
	});
});

test("PID-11 a conflicting spec stops the import until the caller explicitly resumes in the original Session", { skip }, async (t) => {
	await withHost(t, async ({ rui, session }, provider) => {
		const storage = new FakePiStorage({
			1: [
				userEntry(1, "first"), assistantEntry(2, reply("one")),
				userEntry(3, "second"), assistantEntry(4, reply("two")),
				userEntry(5, "last"), assistantEntry(6, reply("three")),
			],
			2: [],
		}, { conversationId: 1, onCall: 5 });
		const spec = { ...session, metadata: { project: "maps" } };
		await assert.rejects(importConversation(rui, storage, 1, options(spec)), /storage stopped/);
		const id = await sessionOf(rui, spec, 1);
		const prefix = await historyOf(rui, id, t);
		assert.deepEqual(prefix, [["user", "first"], ["assistant", "one"]]);

		await assert.rejects(importConversation(rui, storage, 1, options({ ...session, metadata: { project: "tickets" } })), {
			code: "idempotency_key_conflict", message: /original spec.*Host upgrade.*"existing"/,
		});
		const existing = options("existing");
		await assert.rejects(importConversation(rui, storage, 1, { ...existing, version: "another-release" }), { code: "source_format_changed" });
		assert.deepEqual(await historyOf(rui, id, t), prefix);

		const resumed = await importConversation(rui, storage, 1, existing);
		assert.ok(resumed?.sealed);
		assert.equal(resumed.session, id);
		assert.equal(resumed.sent, 3);
		assert.equal(resumed.landed, 6);
		const repeated = await importAll(rui, storage, existing);
		assert.deepEqual(repeated.conversations.map(c => [c.session, c.importId, c.sent, c.scan]), [[id, resumed.importId, 0, null]]);
		assert.deepEqual(repeated.failed.map(f => f.conversationId), [2]);
		assert.deepEqual((await rui.sessions.list()).map(s => s.id), [id]);
		assert.deepEqual(await historyOf(rui, id, t), [...prefix, ["user", "second"], ["assistant", "two"], ["user", "last"], ["assistant", "three"]]);
		assert.equal(provider.requests.length, 0);
	});
});

test("PID-11 a Pi import interrupted after text cannot resume with a GIF inserted before it", { skip }, async (t) => {
	await withHost(t, async ({ rui, session }) => {
		const id = await sessionOf(rui, session, 1);
		const version = "pi-durable-1.8.0";
		function* interrupted() {
			yield { kind: "user", parts: [{ kind: "text", text: "once" }] } as const;
			throw new Error("interrupted");
		}
		await assert.rejects(rui.importHistory({
			session: id, source: { system: "pi-durable", version: `${version}/translation-3`, id: `${NAMESPACE}/1` }, items: interrupted(),
		}), /interrupted/);
		const storage = new FakePiStorage({ 1: [
			{ id: 1, conversationId: 1, kind: PI_ENTRY.user, model: [{ role: "user", content: [{ type: "image", mimeType: "image/gif", data: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs=" }] }] },
			userEntry(2, "once"),
		] });
		await assert.rejects(importConversation(rui, storage, 1, { ...options(session), version }), { code: "source_format_changed" });
		assert.equal(storage.calls.size, 0);
	});
});

async function sessionOf(rui: Rui, spec: SessionCreate, conversationId: number): Promise<string> {
	const session = await rui.sessions.create(spec, { idempotencyKey: sessionKeyOf(NAMESPACE, conversationId) });
	return session.id;
}

function reply(text: string): PiAssistantMessage {
	return { role: "assistant", api: "openai-responses", model: SCRIPTED_MODEL, content: [{ type: "text", text }] };
}

test("PID-12 only the newest head's text reaches the next request when both keep the same exchange", { skip }, async (t) => {
	await withHost(t, async (host, provider) => {
		const storage = new FakePiStorage({ 1: [
			userEntry(1, "initial"), assistantEntry(2, reply("answer 1")),
			userEntry(3, "retained"), assistantEntry(4, reply("answer 2")),
			{ ...userEntry(5, "old summary"), kind: "app.head", head: 3 },
			{ ...userEntry(6, "new summary"), kind: "app.head", head: 3 },
			userEntry(7, "later"), assistantEntry(8, reply("answer 3")),
		] });
		const imported = await importConversation(host.rui, storage, 1, options(host.session));
		assert.ok(imported?.sealed);
		assert.equal(imported.landed, 8);
		const request = await firstModelCall(host, provider, imported.session, t);
		assert.deepEqual(rowsOfContext(request, new Set()), [
			["user", "initial"], ["user", "retained"], ["assistant", "new summary"],
			["user", "later"], ["assistant", "answer 3"], ["user", "carry on"],
		]);
	});
});

for (const [leadingHead, api, model, keep] of [
	[true, "openai-responses", SCRIPTED_MODEL, true],
	[false, "openai-responses", "other", false],
	[false, "anthropic-messages", SCRIPTED_MODEL, false],
] as const) {
	test(`PID-12 replies after ${leadingHead ? "a leading head" : "a user"} merge across pages with ${api} ${model}`, { skip }, async (t) => {
		await withHost(t, async (host, provider) => {
			const user = userEntry(1, "opening");
			const thinking = { type: "thinking", thinking: "plan", thinkingSignature: RESPONSES_SIGNATURE } as const;
			const storage = new FakePiStorage({ 1: [
				leadingHead ? { ...user, head: 1 } : user, assistantEntry(2, reply("one")),
				assistantEntry(3, { role: "assistant", api, model, content: [thinking, { type: "text", text: "two" }] }),
			] });
			const imported = await importConversation(host.rui, storage, 1, options(host.session));
			assert.ok(imported?.sealed);
			assert.equal(imported.landed, 2);
			assert.deepEqual(imported.scan, { scanned: 3, consumed: 3 });
			assert.deepEqual(fired(imported.skipped), keep ? {} : { reasoning: 1 });
			assert.equal(imported.droppedReasoning, 0);
			const request = await firstModelCall(host, provider, imported.session, t);
			assert.deepEqual(rowsOfContext(request, new Set()), [
				["user", "opening"], ["assistant", "one"], ...(keep ? [["reasoning", ""]] : []), ["assistant", "two"], ["user", "carry on"],
			]);
		});
	});
}

test("PID-12 refusals leave the landed prefix in order and later conversations still seal", { skip }, async (t) => {
	await withHost(t, async ({ rui, session }) => {
		const first = userEntry(1, "first");
		const storage = new FakePiStorage({
			1: [assistantEntry(1, reply("alone"))],
			2: [first, assistantEntry(2, reply("one")), systemEntry(3, "be brief"), assistantEntry(4, reply("two"))],
			3: [first, { ...assistantEntry(2, reply("unsupported")), head: 2 }],
			4: [first],
		});
		const run = await importAll(rui, storage, options(session));
		assert.deepEqual(run.failed.map((failure) => failure.conversationId), [1, 2, 3]);
		assert.match(String(run.failed[0]!.error), /assistant.*no (user )?input.*nothing_to_answer/i);
		assert.match(String(run.failed[1]!.error), /instructions.*nothing_to_answer/i);
		assert.match(String(run.failed[2]!.error), /Rui cannot represent .*entry 2.*unsealed/i);
		assert.deepEqual(await historyOf(rui, await sessionOf(rui, session, 2), t), [["user", "first"], ["assistant", "one"]]);
		const refused = rui.getSession(await sessionOf(rui, session, 3));
		await assert.rejects(refused.send("continue", { idempotencyKey: "wake" }), { code: "session_importing" });
		assert.deepEqual(run.conversations.map(({ conversationId, sealed }) => [conversationId, sealed]), [[4, true]]);
	});
});

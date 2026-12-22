import assert from "node:assert/strict";
import test from "node:test";

import { RuiRequestError } from "../src/errors.ts";
import type { TranscriptItem } from "../src/history-import.ts";
import { json, main, parseArguments, report } from "../src/pi-durable/cli.ts";
import { importConversation, listConversations, piDurableVersion, readConversation, sessionKeyOf, type PiImportAll, type PiImportHost, type PiImportOptions } from "../src/pi-durable/import.ts";
import { PI_DURABLE_TARGET, PI_ENTRY, type PiEntryRecord } from "../src/pi-durable/storage.ts";
import { noneSkipped, translate, type PiSkipped } from "../src/pi-durable/transcript.ts";
import { assistantEntry, fired, FakePiStorage, RESPONSES_SIGNATURE, resultEntry, systemEntry, userEntry } from "./pi-durable-fake.ts";

function entry(id: number, kind: string, rest: Partial<PiEntryRecord> = {}): PiEntryRecord {
	return { id, conversationId: 1, kind, ...rest };
}

const CALL_A = { role: "assistant", api: "api", model: "model", content: [{ type: "toolCall", id: "a", name: "read", arguments: {} }] } as const;
const RESULT_A = { role: "toolResult", toolCallId: "a", toolName: "read", content: [], isError: false } as const;

function callItem(outcome: "succeeded" | "lost"): TranscriptItem {
	return {
		kind: "assistant", dialect: "api", model: "model",
		replies: [{ kind: "call", call_id: "a", name: "read", arguments: "{}", result: { outcome, parts: [] } }],
	};
}

const KINDS: { name: string; entries: PiEntryRecord[]; items: TranscriptItem[]; skipped?: Partial<PiSkipped> }[] = [
	{
		name: "pi.user becomes a user item, its text parts in order",
		entries: [entry(1, PI_ENTRY.user, { model: [{ role: "user", content: [{ type: "text", text: "read notes.md" }, { type: "text", text: "then plan.md" }] }] })],
		items: [{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }, { kind: "text", text: "then plan.md" }] }],
	},
	{
		name: "image declarations become canonical and unsupported types are counted",
		entries: [entry(1, PI_ENTRY.user, { model: [{ role: "user", content: [
			{ type: "image", data: "AA==", mimeType: "Image/PNG" },
			{ type: "image", data: "BB==", mimeType: "Image/WeBP" },
			{ type: "image", data: "CC==", mimeType: "Image/GIF" },
			{ type: "image", data: "DD==", mimeType: "Image/Jpeg" },
			{ type: "image", data: "EE==", mimeType: "Image/BMP" },
		] }] })],
		items: [{ kind: "user", parts: [
			{ kind: "image", media_type: "image/png", data: "AA==" },
			{ kind: "image", media_type: "image/webp", data: "BB==" },
			{ kind: "image", media_type: "image/gif", data: "CC==" },
			{ kind: "image", media_type: "image/jpeg", data: "DD==" },
		] }],
		skipped: { foreignImage: 1 },
	},
	{
		name: "pi.system becomes an instructions item: its own text, then the sections it declares",
		entries: [systemEntry(1, "be brief", { tools: "use read_file", gone: null })],
		items: [{ kind: "instructions", text: "be brief\n\nuse read_file" }],
	},
	{
		name: "pi.assistant becomes an assistant item whose dialect is the api's Rui name",
		entries: [assistantEntry(1, {
			role: "assistant", api: "openai-responses", model: "gpt-6-sol",
			content: [
				{ type: "thinking", thinking: "plan", thinkingSignature: RESPONSES_SIGNATURE },
				{ type: "text", text: "Reading it." },
			],
		})],
		items: [{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "reasoning", bag: RESPONSES_SIGNATURE }, { kind: "text", text: "Reading it." }],
		}],
	},
	{
		name: "an Anthropic Messages assistant's thinking becomes that dialect's own bag",
		entries: [assistantEntry(1, {
			role: "assistant", api: "anthropic-messages", model: "claude",
			content: [
				{ type: "thinking", thinking: "first plan", thinkingSignature: "sig" },
				{ type: "thinking", thinking: "[Reasoning redacted]", thinkingSignature: "sealed", redacted: true },
				{ type: "text", text: "Here is the plan." },
			],
		})],
		items: [{
			kind: "assistant", dialect: "anthropic_messages", model: "claude",
			replies: [
				{ kind: "reasoning", bag: '{"type":"thinking","thinking":"first plan","signature":"sig"}' },
				{ kind: "reasoning", bag: '{"type":"redacted_thinking","data":"sealed"}' },
				{ kind: "text", text: "Here is the plan." },
			],
		}],
	},
	{
		name: "Anthropic thinking whose signature or redacted payload never arrived is counted, not sent",
		entries: [assistantEntry(1, {
			role: "assistant", api: "anthropic-messages", model: "claude",
			content: [
				{ type: "thinking", thinking: "cut off" },
				{ type: "thinking", thinking: "[Reasoning redacted]", thinkingSignature: "", redacted: true },
				{ type: "text", text: "Here is the plan." },
			],
		})],
		items: [{ kind: "assistant", dialect: "anthropic_messages", model: "claude", replies: [{ kind: "text", text: "Here is the plan." }] }],
		skipped: { reasoning: 2 },
	},
	{
		name: "an api Rui does not serve keeps its own dialect name, and thinking with nothing to replay is counted",
		entries: [assistantEntry(1, {
			role: "assistant", api: "google-generative-ai", model: "gemini",
			content: [{ type: "thinking", thinking: "thought" }, { type: "text", text: "Done." }],
		})],
		items: [{ kind: "assistant", dialect: "google-generative-ai", model: "gemini", replies: [{ kind: "text", text: "Done." }] }],
		skipped: { reasoning: 1 },
	},
	{
		name: "pi.tool-result is no item of its own: it resolves the call of the assistant entry that made it",
		entries: [
			assistantEntry(1, { role: "assistant", api: "openai-responses", model: "gpt-6-sol", content: [{ type: "toolCall", id: "c1", name: "read_file", arguments: { path: "notes.md" } }] }),
			resultEntry(2, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "the notes" }], isError: false }),
		],
		items: [{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "call", call_id: "c1", name: "read_file", arguments: '{"path":"notes.md"}', result: { outcome: "succeeded", parts: [{ kind: "text", text: "the notes" }] } }],
		}],
	},
	{
		name: "a tool result the source recorded as an error is a failed outcome",
		entries: [
			assistantEntry(1, { role: "assistant", api: "openai-responses", model: "gpt-6-sol", content: [{ type: "toolCall", id: "c1", name: "read_file", arguments: {} }] }),
			resultEntry(2, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "no such file" }], isError: true }),
		],
		items: [{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "call", call_id: "c1", name: "read_file", arguments: "{}", result: { outcome: "failed", parts: [{ kind: "text", text: "no such file" }] } }],
		}],
	},
	{
		name: "a call whose result the source never recorded is lost, with no parts",
		entries: [
			assistantEntry(1, { role: "assistant", api: "openai-responses", model: "gpt-6-sol", content: [{ type: "toolCall", id: "c1", name: "read_file", arguments: {} }, { type: "toolCall", id: "c2", name: "read_file", arguments: {} }] }),
			resultEntry(2, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "the notes" }], isError: false }),
		],
		items: [{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [
				{ kind: "call", call_id: "c1", name: "read_file", arguments: "{}", result: { outcome: "succeeded", parts: [{ kind: "text", text: "the notes" }] } },
				{ kind: "call", call_id: "c2", name: "read_file", arguments: "{}", result: { outcome: "lost", parts: [] } },
			],
		}],
	},
	{
		name: "pi.reset heads itself, carrying its handoff text as the summary",
		entries: [
			userEntry(1, "read notes.md"),
			entry(2, PI_ENTRY.reset, { head: 2, model: [{ role: "user", content: "carry on from here" }] }),
			userEntry(3, "what next"),
		],
		items: [
			{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }] },
			{ kind: "head", first_kept: 1, summary: "carry on from here" },
			{ kind: "user", parts: [{ kind: "text", text: "what next" }] },
		],
	},
	{
		name: "a plain pi.reset with no handoff text heads itself with no summary",
		entries: [userEntry(1, "read notes.md"), entry(2, PI_ENTRY.reset, { head: 2 })],
		items: [{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }] }, { kind: "head", first_kept: 1 }],
	},
	{
		name: "pi.compaction heads the item its first kept entry reached",
		entries: [
			userEntry(1, "read notes.md"),
			userEntry(2, "and plan.md"),
			entry(3, PI_ENTRY.compaction, { head: 2, model: [{ role: "user", content: [{ type: "text", text: "earlier: we read the notes" }] }] }),
		],
		items: [
			{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }] },
			{ kind: "user", parts: [{ kind: "text", text: "and plan.md" }] },
			{ kind: "head", first_kept: 1, summary: "earlier: we read the notes" },
		],
	},
	{
		name: "a compaction that kept an entry no item reached heads the first item at or after it",
		entries: [
			userEntry(1, "read notes.md"),
			entry(2, "drift.note"),
			userEntry(3, "and plan.md"),
			entry(4, PI_ENTRY.compaction, { head: 2, model: [{ role: "user", content: "earlier" }] }),
		],
		items: [
			{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }] },
			{ kind: "user", parts: [{ kind: "text", text: "and plan.md" }] },
			{ kind: "head", first_kept: 1, summary: "earlier" },
		],
		skipped: { customKind: 1 },
	},
	{
		name: "custom and built-in entries contribute each model message by role and count once",
		entries: [
			entry(1, "app.note", { model: [{ role: "user", content: "one" }] }),
			entry(2, PI_ENTRY.user, { model: [{ role: "system", content: "two" }, { role: "user", content: "three" }] }),
			entry(3, PI_ENTRY.system, { model: [{ role: "user", content: "four" }] }),
			entry(4, PI_ENTRY.compaction, { head: 2 }),
			entry(5, PI_ENTRY.compaction, { head: 3 }),
		],
		items: [
			{ kind: "user", parts: [{ kind: "text", text: "one" }] },
			{ kind: "instructions", text: "two" },
			{ kind: "user", parts: [{ kind: "text", text: "three" }] },
			{ kind: "user", parts: [{ kind: "text", text: "four" }] },
			{ kind: "head", first_kept: 2 },
			{ kind: "head", first_kept: 3 },
		],
	},
	{
		name: "results before the next assistant follow call order across intervening entries",
		entries: [
			assistantEntry(1, { role: "assistant", api: "api", model: "model", content: [
				{ type: "toolCall", id: "a", name: "read", arguments: {} },
				{ type: "toolCall", id: "b", name: "read", arguments: {} },
			] }),
			userEntry(2, "wait"),
			entry(3, "app.note"),
			resultEntry(4, { role: "toolResult", toolCallId: "b", toolName: "read", content: [], isError: true }),
			systemEntry(5, "be brief"),
			entry(6, "app.batch", { model: [
				{ role: "toolResult", toolCallId: "a", toolName: "read", content: [{ type: "text", text: "done" }], isError: false },
				{ role: "assistant", api: "api", model: "model", content: [{ type: "text", text: "ok" }] },
			] }),
		],
		items: [
			{ kind: "assistant", dialect: "api", model: "model", replies: [
				{ kind: "call", call_id: "a", name: "read", arguments: "{}", result: { outcome: "succeeded", parts: [{ kind: "text", text: "done" }] } },
				{ kind: "call", call_id: "b", name: "read", arguments: "{}", result: { outcome: "failed", parts: [] } },
			] },
			{ kind: "user", parts: [{ kind: "text", text: "wait" }] },
			{ kind: "instructions", text: "be brief" },
			{ kind: "assistant", dialect: "api", model: "model", replies: [{ kind: "text", text: "ok" }] },
		],
		skipped: { customKind: 1 },
	},
	{
		name: "an empty assistant still closes the preceding calls even within a single contribution",
		entries: [
			entry(1, "app.batch", { model: [
				CALL_A,
				{ role: "user", content: "wait" },
				{ role: "assistant", api: "api", model: "model", content: [] },
			] }),
			resultEntry(2, RESULT_A),
		],
		items: [
			callItem("lost"),
			{ kind: "user", parts: [{ kind: "text", text: "wait" }] },
		],
		skipped: { unmatchedResult: 1 },
	},
	{
		name: "a leading summary supplies input and later heads skip old markers and folded results",
		entries: [
			systemEntry(1, "prompt"), entry(2, PI_ENTRY.reset, { head: 2 }),
			{ ...userEntry(3, "opening"), kind: "app.start", head: 3 },
			assistantEntry(4, CALL_A), entry(5, "app.head", { head: 3 }), resultEntry(6, RESULT_A),
			userEntry(7, "kept"), { ...userEntry(8, "new"), head: 5 },
		],
		items: [
			{ kind: "instructions", text: "prompt" },
			{ kind: "user", parts: [{ kind: "text", text: "opening" }] },
			callItem("succeeded"),
			{ kind: "head", first_kept: 2 },
			{ kind: "user", parts: [{ kind: "text", text: "kept" }] },
			{ kind: "head", first_kept: 4, summary: "new" },
		],
		skipped: { emptyItem: 1 },
	},
	{
		name: "a call joins an answer while tool continuation and new instructions separate replies",
		entries: [
			userEntry(1, "read"),
			assistantEntry(2, { ...CALL_A, content: [{ type: "text", text: "starting" }] }),
			assistantEntry(3, CALL_A), entry(4, "app.head", { head: 3 }), resultEntry(5, RESULT_A),
			assistantEntry(6, { ...CALL_A, content: [{ type: "text", text: "done" }] }),
			systemEntry(7, "be brief"), assistantEntry(8, CALL_A),
		],
		items: [
			{ kind: "user", parts: [{ kind: "text", text: "read" }] },
			{ kind: "assistant", dialect: "api", model: "model", replies: [
				{ kind: "text", text: "starting" },
				{ kind: "call", call_id: "a", name: "read", arguments: "{}", result: { outcome: "succeeded", parts: [] } },
			] },
			{ kind: "head", first_kept: 1 },
			{ kind: "assistant", dialect: "api", model: "model", replies: [{ kind: "text", text: "done" }] },
			{ kind: "instructions", text: "be brief" },
			callItem("lost"),
		],
	},
	{
		name: "a display-only entry of a mapped kind changed nothing the model saw",
		entries: [entry(1, PI_ENTRY.user), entry(2, PI_ENTRY.assistant), entry(3, PI_ENTRY.toolResult)],
		items: [],
		skipped: { displayOnly: 3 },
	},
	{
		name: "an assistant entry a stop left empty says nothing, and is counted",
		entries: [assistantEntry(1, { role: "assistant", api: "openai-responses", model: "gpt-6-sol", content: [] })],
		items: [],
		skipped: { emptyItem: 1 },
	},
	{
		name: "a tool result no held call claimed is counted",
		entries: [
			resultEntry(1, { role: "toolResult", toolCallId: "c9", toolName: "read_file", content: [{ type: "text", text: "late" }], isError: false }),
			userEntry(2, "hello"),
		],
		items: [{ kind: "user", parts: [{ kind: "text", text: "hello" }] }],
		skipped: { unmatchedResult: 1 },
	},
	{
		name: "a call the hub cannot name, and a repeated call id, are counted",
		entries: [assistantEntry(1, {
			role: "assistant", api: "openai-responses", model: "gpt-6-sol",
			content: [
				{ type: "toolCall", id: "", name: "read_file", arguments: {} },
				{ type: "toolCall", id: "c1", name: "", arguments: {} },
				{ type: "toolCall", id: "c2", name: "read_file", arguments: {} },
				{ type: "toolCall", id: "c2", name: "read_file", arguments: {} },
			],
		})],
		items: [{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "call", call_id: "c2", name: "read_file", arguments: "{}", result: { outcome: "lost", parts: [] } }],
		}],
		skipped: { call: 3 },
	},
	{
		name: "an entry's context edits override what earlier entries gave the model, and are counted",
		entries: [entry(1, PI_ENTRY.user, {
			model: [{ role: "user", content: "hello" }],
			edits: [{ target: 0, action: "omit" }, { target: 0, action: "replace" }],
		})],
		items: [{ kind: "user", parts: [{ kind: "text", text: "hello" }] }],
		skipped: { contextEdits: 2 },
	},
];

for (const { name, entries, items, skipped } of KINDS) {
	test(`PID-1 ${name}`, () => {
		const translated = translate(entries);
		assert.deepEqual(translated.items, items);
		assert.deepEqual(fired(translated.skipped), skipped ?? {});
		const omitted = (skipped?.customKind ?? 0) + (skipped?.displayOnly ?? 0) + (skipped?.emptyItem ?? 0) + (skipped?.unmatchedResult ?? 0);
		assert.equal(translated.consumed, entries.length - omitted);
	});
}

for (const [api, model, keep] of [
	["azure-openai-responses", "m", true], ["anthropic-messages", "m", false], ["openai-responses", "other", false],
] as const) {
	test(`PID-1 consecutive replies keep text and only compatible reasoning from ${api} ${model}`, () => {
		const thinking = { type: "thinking", thinking: "plan", thinkingSignature: RESPONSES_SIGNATURE } as const;
		const translated = translate([
			assistantEntry(1, { role: "assistant", api: "openai-responses", model: "m", content: [thinking, { type: "text", text: "one" }] }),
			assistantEntry(2, { role: "assistant", api, model, content: [{ type: "text", text: "two" }, thinking, { type: "text", text: "three" }] }),
		]);
		const reasoning = { kind: "reasoning", bag: RESPONSES_SIGNATURE };
		assert.deepEqual(translated.items, [{ kind: "assistant", dialect: "openai_responses", model: "m", replies: [
			reasoning, { kind: "text", text: "one" }, { kind: "text", text: "two" }, ...(keep ? [reasoning] : []), { kind: "text", text: "three" },
		] }]);
		assert.deepEqual(fired(translated.skipped), keep ? {} : { reasoning: 1 });
		assert.equal(translated.consumed, 2);
	});
}

for (const stopReason of ["aborted", "error", "deferred"] as const) {
	test(`PID-1 ${stopReason} assistants contribute neither partial replies nor a boundary for results`, () => {
		const partial = {
			role: "assistant", api: "api", model: "model", stopReason,
			content: [{ type: "text", text: "partial" }, { type: "toolCall", id: "b", name: "read", arguments: {} }],
		} as const;
		const translated = translate([
			assistantEntry(1, CALL_A),
			assistantEntry(2, partial),
			entry(3, "app.batch", { model: [partial, { role: "user", content: "wait" }, { ...partial, content: [] }] }),
			resultEntry(4, RESULT_A),
			resultEntry(5, { role: "toolResult", toolCallId: "b", toolName: "read", content: [], isError: false }),
		]);
		assert.deepEqual(translated.items, [
			callItem("succeeded"),
			{ kind: "user", parts: [{ kind: "text", text: "wait" }] },
		]);
		assert.deepEqual(fired(translated.skipped), { emptyItem: 1, unmatchedResult: 1 });
		assert.equal(translated.consumed, 3);
	});
}

test("PID-1 only a single text summary or no messages can accompany a head", () => {
	for (const model of [
		[{ ...RESULT_A, content: [{ type: "text", text: "unmatched" }] }], [CALL_A], [{ ...CALL_A, stopReason: "error" }],
		[{ role: "user", content: "opening" }, CALL_A], [{ role: "system", content: "prompt" }],
		[{ role: "user", content: "one" }, { role: "user", content: "two" }],
		[{ role: "user", content: [{ type: "image", mimeType: "image/png", data: "AA==" }] }],
	] as const) {
		const head = entry(2, "app.head", { head: 2, model });
		for (const entries of [[userEntry(1, "first"), head], [head]]) {
			assert.throws(() => translate(entries), /Rui cannot represent .*entry 2.*unsealed/i);
		}
	}
});

for (const kind of ["app.boundary", PI_ENTRY.user, PI_ENTRY.reset, PI_ENTRY.compaction]) {
	for (const head of [2, 3]) {
		for (const summary of [undefined, "handoff"]) {
			test(`PID-1 ${kind} with head ${head} and ${summary ?? "no model"} matches only retained calls`, () => {
				const kept = head === 2;
				const translated = translate([
					userEntry(1, "start"), assistantEntry(2, CALL_A),
					entry(3, kind, summary === undefined ? { head } : { head, model: [{ role: "user", content: summary }] }),
					resultEntry(4, RESULT_A),
				]);
				assert.deepEqual(translated.items, [
					{ kind: "user", parts: [{ kind: "text", text: "start" }] },
					callItem(kept ? "succeeded" : "lost"),
					{ kind: "head", first_kept: kept ? 1 : 2, ...(summary === undefined ? {} : { summary }) },
				]);
				assert.deepEqual(fired(translated.skipped), kept ? {} : { unmatchedResult: 1 });
				assert.equal(translated.consumed, kept ? 4 : 3);
			});
		}
	}
}

test("PID-1 a leading reset leaves an earlier call without its late result", () => {
	const translated = translate([assistantEntry(1, CALL_A), entry(2, PI_ENTRY.reset, { head: 2 }), resultEntry(3, RESULT_A)]);
	assert.deepEqual(translated.items, [callItem("lost")]);
	assert.deepEqual(fired(translated.skipped), { emptyItem: 1, unmatchedResult: 1 });
});

const OPTIONS: PiImportOptions = {
	namespace: "maps", context: "the caller's context", pageSize: 2,
	session: { workspace: "/w", connection: "openai", model: "gpt-6-sol", effort: null, compactAt: 1000, tools: [], permissionMode: "bypass" },
};

test("PID-3 a conversation reads through Storage's own paged scans, ascending, with the caller's context", async () => {
	const storage = new FakePiStorage({
		7: [
			userEntry(1, "read notes.md"),
			assistantEntry(2, { role: "assistant", api: "openai-responses", model: "gpt-6-sol", content: [{ type: "toolCall", id: "c1", name: "read_file", arguments: {} }] }),
			resultEntry(3, { role: "toolResult", toolCallId: "c1", toolName: "read_file", content: [{ type: "text", text: "the notes" }], isError: false }),
			userEntry(4, "thanks"),
		],
	});
	const read = readConversation(storage, 7, OPTIONS);

	assert.equal(read.scan, null);
	const items: TranscriptItem[] = [];
	for await (const item of read.items) items.push(item);

	assert.deepEqual(items.map((item) => item.kind), ["user", "assistant", "user"]);
	assert.deepEqual(read.scan, { scanned: 4, consumed: 4 });
	assert.deepEqual(fired(read.skipped), {});
	assert.equal(storage.calls.get(7), 2, "four entries read two at a time");
	assert.deepEqual(new Set(storage.contexts), new Set(["the caller's context"]));
});

test("PID-3 an unsupported head stops its whole page before any of its items are sent", async () => {
	const storage = new FakePiStorage({ 1: [userEntry(1, "first"), { ...assistantEntry(2, CALL_A), head: 2 }] });
	const read = readConversation(storage, 1, OPTIONS);
	await assert.rejects(read.items[Symbol.asyncIterator]().next(), /cannot represent .*entry 2/i);
	assert.equal(read.scan, null);
});

test("a completed scan distinguishes empty history from interrupted or inconsistent reads", async () => {
	const storage = new FakePiStorage({ 1: [], 2: [userEntry(1, "first"), userEntry(2, "second")] });
	const empty = readConversation(storage, 1, OPTIONS);
	for await (const _ of empty.items) assert.fail("empty history emitted an item");
	assert.deepEqual(empty.scan, { scanned: 0, consumed: 0 });

	const partial = readConversation(storage, 2, OPTIONS);
	for await (const _ of partial.items) break;
	assert.equal(partial.scan, null);

	const inconsistent = readConversation(storage, 2, OPTIONS);
	inconsistent.skipped.customKind++;
	await assert.rejects(async () => {
		for await (const _ of inconsistent.items) continue;
	}, /scanned 2, consumed 2, skipped 1/);
	assert.equal(inconsistent.scan, null);
});

test("PID-4 conversations list ascending, through the same paging", async () => {
	const storage = new FakePiStorage({ 3: [userEntry(1, "c")], 1: [userEntry(1, "a")], 2: [userEntry(1, "b")] });
	const listed: number[] = [];
	for await (const id of listConversations(storage, OPTIONS)) listed.push(id);
	assert.deepEqual(listed, [1, 2, 3]);
});

test("PID-5 a conversation's Session key names its namespace and id, and no version", () => {
	assert.equal(sessionKeyOf("maps", 12), "pi-durable/maps/12");
	assert.equal(sessionKeyOf("tickets", 12), "pi-durable/tickets/12");
});

test("PID-6 the default release is the installed pi-durable or the release this spoke targets", () => {
	assert.equal(piDurableVersion(), `pi-durable-${PI_DURABLE_TARGET}`);
});

const RECOVERY = /same pi-durable release and translation version.*unfinished.*importConversation.*new namespace.*sealed/is;

test("PID-6 an older translation cannot resume even when the caller pins the Pi release", async () => {
	for (const options of [OPTIONS, { ...OPTIONS, version: "pi-durable-1.3.0" }]) {
		const storage = new FakePiStorage({ 7: [userEntry(1, "first"), userEntry(2, "second")] });
		const previous = options.version ?? piDurableVersion();
		const host: PiImportHost = {
			sessions: { create: async () => ({ id: "abc123" }) },
			async importHistory({ source }) {
				assert.equal(source.system, "pi-durable");
				assert.equal(source.id, "maps/7");
				assert.notEqual(source.version, previous, "the Host would resume at an ordinal from the old translation");
				assert.notEqual(source.version, `${previous}/translation-2`);
				assert.ok(source.version.includes(previous));
				throw new RuiRequestError("invocation_error", "source_format_changed");
			},
		};
		await assert.rejects(importConversation(host, storage, 7, options), {
			name: "RuiRequestError", code: "source_format_changed", message: RECOVERY,
		});
		assert.equal(storage.calls.size, 0);
	}
});

test("PID-7 the command reads its arguments and refuses what it cannot run", () => {
	assert.deepEqual(parseArguments(["--plan", "./plan.mjs"]), { plan: "./plan.mjs", namespace: undefined, json: false });
	assert.deepEqual(parseArguments(["--plan", "./plan.mjs", "--namespace", "maps", "--json"]), { plan: "./plan.mjs", namespace: "maps", json: true });
	for (const [argv, start] of [
		[[], "--plan is required"],
		[["--plan"], "--plan needs a file"],
		[["--plan", "p", "--namespace"], "--namespace needs a name"],
		[["--plan", "p", "--store", "s"], "unknown argument --store"],
	] as const) {
		const parsed = parseArguments(argv);
		assert.ok("usage" in parsed && parsed.usage.startsWith(start) && parsed.status === 2, `${argv.join(" ")} is refused by ${start}`);
	}
	const help = parseArguments(["--help"]);
	assert.ok("usage" in help && help.status === 0 && help.usage.startsWith("Usage: npx ruicode-pi-durable-import"));
});

test("PID-8 --help prints the usage and runs nothing", async () => {
	let printed = "";
	assert.equal(await main(["--help"], (text) => { printed += text; }), 0);
	assert.match(printed, /^Usage: npx ruicode-pi-durable-import/);
	assert.match(printed, RECOVERY);
	assert.equal(await main(["--nope"], (text) => { printed = text; }), 2);
	assert.match(printed, /^unknown argument --nope/);
});

test("PID-9 the run's report names each conversation, each failure and every reason", () => {
	const run: PiImportAll = {
		conversations: [
			{ conversationId: 1, namespace: "maps", session: "s1", importId: "7", scan: { scanned: 5, consumed: 3 }, sealed: true, sent: 3, landed: 3, droppedReasoning: 1, skipped: { ...noneSkipped(), reasoning: 1, customKind: 2 } },
			{ conversationId: 2, namespace: "maps", session: "s2", importId: "8", scan: null, sealed: true, sent: 0, landed: 2, droppedReasoning: 0, skipped: noneSkipped() },
			{ conversationId: 3, namespace: "maps", session: "s3", importId: "9", scan: { scanned: 1, consumed: 1 }, sealed: false, sent: 1, landed: 1, droppedReasoning: 0, skipped: noneSkipped() },
		],
		failed: [{ conversationId: 4, error: new Error("the storage stopped") }],
		skipped: { ...noneSkipped(), reasoning: 1, customKind: 2 },
	};

	assert.deepEqual(report(run), [
		"conversation 1 -> session s1: sent 3 items, 3 landed, consumed 3 of 5 entries, skipped entries customKind=2, parts or edits reasoning=1, Host reasoning drops this run=1",
		"conversation 2 -> session s2: already imported, no scan",
		"conversation 3 -> session s3: open at 1 items, consumed 1 of 1 entries",
		"conversation 4: not imported: the storage stopped",
		"2 sealed, 1 still open, 1 failed, skipped entries customKind=2, parts or edits reasoning=1",
	]);
	const refused = new RuiRequestError("invocation_error", "source_format_changed", "start again");
	class Counted extends Error {
		readonly rows = 7n;
		toJSON() { return { rows: String(this.rows) }; }
	}
	assert.deepEqual(JSON.parse(json({ ...run, failed: [...run.failed, { conversationId: 5, error: refused }, { conversationId: 6, error: new Counted("full") }] })), {
		...JSON.parse(JSON.stringify(run)), failed: [
			{ conversationId: 4, error: { message: "the storage stopped" } },
			{ conversationId: 5, error: { ...JSON.parse(JSON.stringify(refused)), message: refused.message } },
			{ conversationId: 6, error: { rows: "7" } },
		],
	});
});

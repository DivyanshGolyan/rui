import assert from "node:assert/strict";
import test from "node:test";

import type { TranscriptItem } from "../src/history-import.ts";
import { main, parseArguments, report } from "../src/pi-durable/cli.ts";
import { landable, listConversations, piDurableVersion, readConversation, sessionKeyOf, type PiImportAll, type PiImportOptions } from "../src/pi-durable/import.ts";
import { PI_DURABLE_TARGET, PI_ENTRY, type PiEntryRecord } from "../src/pi-durable/storage.ts";
import { noneSkipped, translate, type PiSkipped } from "../src/pi-durable/transcript.ts";
import { assistantEntry, fired, FakePiStorage, RESPONSES_SIGNATURE, resultEntry, systemEntry, userEntry } from "./pi-durable-fake.ts";

function entry(id: number, kind: string, rest: Partial<PiEntryRecord> = {}): PiEntryRecord {
	return { id, conversationId: 1, kind, ...rest };
}

/** One pi-durable entry kind, the items it becomes, and what it left behind. Every kind
 * pi-durable defines is here, plus an application's own kind, which is counted and skipped. */
const KINDS: { name: string; entries: PiEntryRecord[]; items: TranscriptItem[]; skipped?: Partial<PiSkipped> }[] = [
	{
		name: "pi.user becomes a user item, its text parts in order",
		entries: [entry(1, PI_ENTRY.user, { model: [{ role: "user", content: [{ type: "text", text: "read notes.md" }, { type: "text", text: "then plan.md" }] }] })],
		items: [{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }, { kind: "text", text: "then plan.md" }] }],
	},
	{
		name: "a user entry's image part carries its media type, and another type is counted",
		entries: [entry(1, PI_ENTRY.user, { model: [{ role: "user", content: [{ type: "image", data: "AA==", mimeType: "image/png" }, { type: "image", data: "BB==", mimeType: "image/webp" }] }] })],
		items: [{ kind: "user", parts: [{ kind: "image", media_type: "image/png", data: "AA==" }] }],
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
			entry(3, PI_ENTRY.compaction, { head: 2, model: [{ role: "user", content: "earlier: we read the notes" }] }),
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
		name: "an application's own entry kind is counted and skipped",
		entries: [entry(1, "drift.ticket", { model: [{ role: "user", content: "a note the model saw" }] })],
		items: [],
		skipped: { customKind: 1 },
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
	});
}

test("PID-2 an item the Host has a door for goes whole, and what it has none for is left out and counted", () => {
	const skipped = noneSkipped();
	const kept = [
		{ kind: "instructions", text: "be brief" },
		{ kind: "head", first_kept: 0, summary: "earlier" },
		{ kind: "user", parts: [{ kind: "text", text: "see this" }, { kind: "image", media_type: "image/png", data: "AA==" }] },
		{ kind: "user", parts: [{ kind: "image", media_type: "image/png", data: "AA==" }] },
		{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "call", call_id: "c1", name: "read_file", arguments: "{}", result: { outcome: "succeeded", parts: [{ kind: "image", media_type: "image/jpeg", data: "BB==" }, { kind: "text", text: "a page" }] } }],
		},
	] satisfies TranscriptItem[];
	const landed = kept.map((item) => landable(item, skipped));

	assert.deepEqual(landed, [
		// A system prompt has a door of its own, so it goes as it stands.
		{ kind: "instructions", text: "be brief" },
		undefined,
		{ kind: "user", parts: [{ kind: "text", text: "see this" }] },
		undefined,
		{
			kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol",
			replies: [{ kind: "call", call_id: "c1", name: "read_file", arguments: "{}", result: { outcome: "succeeded", parts: [{ kind: "text", text: "a page" }] } }],
		},
	]);
	assert.deepEqual(fired(skipped), { head: 1, imagePart: 3 });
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

	const items: TranscriptItem[] = [];
	for await (const item of read.items) items.push(item);

	assert.deepEqual(items.map((item) => item.kind), ["user", "assistant", "user"]);
	assert.deepEqual(fired(read.skipped), {});
	assert.equal(storage.calls.get(7), 2, "four entries read two at a time");
	assert.deepEqual(new Set(storage.contexts), new Set(["the caller's context"]));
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

test("PID-6 the source version is the pi-durable release read, or the release this spoke targets", () => {
	// pi-durable is not installed beside this client, by design: the spoke runs none of its code.
	assert.equal(piDurableVersion(), `pi-durable-${PI_DURABLE_TARGET}`);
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
	assert.equal(await main(["--nope"], (text) => { printed = text; }), 2);
	assert.match(printed, /^unknown argument --nope/);
});

test("PID-9 the run's report names each conversation, each failure and every reason", () => {
	const run: PiImportAll = {
		conversations: [
			{ conversationId: 1, namespace: "maps", session: "s1", importId: "7", sealed: true, sent: 3, landed: 3, droppedReasoning: 1, skipped: { ...noneSkipped(), head: 1, customKind: 2 } },
			{ conversationId: 2, namespace: "maps", session: "s2", importId: "8", sealed: true, sent: 0, landed: 2, droppedReasoning: 0, skipped: noneSkipped() },
			{ conversationId: 3, namespace: "maps", session: "s3", importId: "9", sealed: false, sent: 1, landed: 1, droppedReasoning: 0, skipped: noneSkipped() },
		],
		failed: [{ conversationId: 4, error: new Error("the storage stopped") }],
		skipped: { ...noneSkipped(), head: 1, customKind: 2 },
	};

	assert.deepEqual(report(run), [
		"conversation 1 -> session s1: imported 3 items, skipped customKind=2 head=1",
		"conversation 2 -> session s2: already imported",
		"conversation 3 -> session s3: open at 1 items",
		"conversation 4: not imported: the storage stopped",
		"2 sealed, 1 still open, 1 failed, skipped customKind=2 head=1",
	]);
});

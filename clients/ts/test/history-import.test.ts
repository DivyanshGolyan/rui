import assert from "node:assert/strict";
import test from "node:test";

import { RuiRequestError } from "../src/errors.ts";
import { importHistory, type TranscriptItem } from "../src/history-import.ts";
import type { Link } from "../src/sessions.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";
import { failureOf, openScripted, STORE } from "./scripted-host.ts";

type Schemas = components["schemas"];
type ImportRequest =
	| Schemas["HistoryImportBeginRequest"]
	| Schemas["HistoryImportItemRequest"]
	| Schemas["HistoryImportSealRequest"];

const SOURCE = { system: "pi-durable", version: "pi-durable-1.6.0", id: "maps/conversation-1" };

const ITEMS: TranscriptItem[] = [
	{ kind: "user", parts: [{ kind: "text", text: "read notes.md" }] },
	{
		kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol", replies: [
			{ kind: "reasoning", bag: '{"id":"rs_1"}' },
			{ kind: "text", text: "Reading it." },
			{ kind: "call", call_id: "call-1", name: "read_file", arguments: '{"path":"notes.md"}', result: { outcome: "succeeded", parts: [{ kind: "text", text: "the notes" }] } },
		],
	},
	{ kind: "assistant", dialect: "openai_responses", model: "gpt-6-sol", replies: [{ kind: "text", text: "Here is the plan." }] },
	{ kind: "instructions", text: "be brief" },
];

const begun = (next: string, sealed = false) => JSON.stringify({ import_id: "7", next_ordinal: next, sealed } satisfies Schemas["HistoryImportBeginReply"]);
const landed = (dropped: string) => JSON.stringify({ landed: true, dropped_reasoning: dropped } satisfies Schemas["HistoryImportItemReply"]);
const sealedReply = (sealed: boolean, count: string) => JSON.stringify({ sealed, landed: count } satisfies Schemas["HistoryImportSealReply"]);

/** A Link that answers the import doors from `replies` in order and records what it was sent. */
function doors(replies: readonly string[]) {
	const sent: { path: string; body: ImportRequest }[] = [];
	let at = 0;
	const link: Link = {
		async exchange(path, build) {
			sent.push({ path, body: JSON.parse(build(STORE)) });
			const reply = replies[at++];
			if (reply === undefined) throw new Error(`the test scripted no reply for ${path}`);
			return Buffer.from(reply);
		},
	};
	return { link, sent };
}

function ordinalsOf(sent: readonly { path: string; body: ImportRequest }[]): string[] {
	return sent.flatMap(({ body }) => (body.kind === "history_import_item" ? [body.ordinal] : []));
}

test("an import begins on its source, sends each item as its hub line and seals with the count", async () => {
	const items = ITEMS.slice(0, 2);
	const { link, sent } = doors([begun("0"), landed("0"), landed("1"), sealedReply(true, "2")]);

	const imported = await importHistory(link, { session: "abc123", source: SOURCE, items });

	assert.deepEqual(imported, { importId: "7", sealed: true, landed: 2, sent: 2, skipped: 0, droppedReasoning: 1 });
	assert.deepEqual(sent.map(({ path }) => path), [
		"/v1/history-import-begin", "/v1/history-import-item", "/v1/history-import-item", "/v1/history-import-seal",
	]);
	assert.deepEqual(sent[0]!.body, {
		version: WIRE_VERSION, kind: "history_import_begin", store: STORE, session: "abc123",
		source: SOURCE, transcript_version: "1",
	});
	assert.deepEqual(ordinalsOf(sent), ["0", "1"]);
	for (const [at, item] of items.entries()) {
		const body = sent[at + 1]!.body;
		assert.ok(body.kind === "history_import_item", body.kind);
		assert.equal(body.session, "abc123");
		assert.equal(body.import_id, "7");
		assert.deepEqual(JSON.parse(body.value), item, "an item travels as the hub's own JSON line");
	}
	assert.deepEqual(sent[3]!.body, {
		version: WIRE_VERSION, kind: "history_import_seal", store: STORE, import_id: "7", item_count: "2",
	});
});

test("a resumed import sends only the items begin says are missing", async () => {
	const { link, sent } = doors([begun("2"), landed("0"), landed("0"), sealedReply(true, "4")]);

	const imported = await importHistory(link, { session: "abc123", source: SOURCE, items: ITEMS });

	assert.deepEqual(imported, { importId: "7", sealed: true, landed: 4, sent: 2, skipped: 2, droppedReasoning: 0 });
	// The item at next_ordinal is sent again, so it lands whatever a crash left missing.
	assert.deepEqual(ordinalsOf(sent), ["2", "3"]);
	assert.deepEqual(sent[3]!.body, {
		version: WIRE_VERSION, kind: "history_import_seal", store: STORE, import_id: "7", item_count: "4",
	});
});

test("an import that is already sealed sends nothing more", async () => {
	const { link, sent } = doors([begun("3", true)]);

	const imported = await importHistory(link, { session: "abc123", source: SOURCE, items: ITEMS });

	assert.deepEqual(imported, { importId: "7", sealed: true, landed: 3, sent: 0, skipped: 0, droppedReasoning: 0 });
	assert.deepEqual(sent.map(({ path }) => path), ["/v1/history-import-begin"]);
});

test("a count that is not what landed leaves the import open and says how much landed", async () => {
	const { link } = doors([begun("0"), landed("0"), sealedReply(false, "3")]);

	const imported = await importHistory(link, { session: "abc123", source: SOURCE, items: ITEMS.slice(0, 1) });

	assert.deepEqual(imported, { importId: "7", sealed: false, landed: 3, sent: 1, skipped: 0, droppedReasoning: 0 });
});

test("an async item source is read one item at a time", async () => {
	const pulled: number[] = [];
	async function* reading(): AsyncGenerator<TranscriptItem> {
		for (const [at, item] of ITEMS.slice(0, 2).entries()) {
			pulled.push(at);
			yield item;
		}
	}
	const { link, sent } = doors([begun("0"), landed("0"), landed("0"), sealedReply(true, "2")]);

	const imported = await importHistory(link, { session: "abc123", source: SOURCE, items: reading() });

	assert.deepEqual(pulled, [0, 1]);
	assert.equal(imported.sent, 2);
	assert.deepEqual(ordinalsOf(sent), ["0", "1"]);
});

test("a refused item rejects with the name of the rule that refused it", async () => {
	const refusal = JSON.stringify({ version: WIRE_VERSION, type: "invocation_error", code: "head_before_input" });
	const scripted = await openScripted([
		{ kind: "reply", status: 200, body: begun("0") },
		{ kind: "reply", status: 409, body: refusal },
	]);
	try {
		const failure = await failureOf(scripted.rui.importHistory({
			session: "abc123", source: SOURCE, items: [{ kind: "head", first_kept: 0 }],
		}));
		assert.ok(failure instanceof RuiRequestError, String(failure));
		assert.equal(failure.code, "head_before_input");
		assert.equal(failure.type, "invocation_error");
	} finally {
		await scripted.close();
	}
});

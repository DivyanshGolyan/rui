import assert from "node:assert/strict";
import { channel } from "node:diagnostics_channel";
import { ClientRequest } from "node:http";
import test from "node:test";

import { RuiRequestError, RuiUnavailableError } from "../src/errors.ts";
import { importHistory, type TranscriptItem } from "../src/history-import.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";
import { failureOf, openScripted, STORE, type Step } from "./scripted-host.ts";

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

function doors(replies: readonly (string | Error)[]) {
	const sent: { path: string; body: ImportRequest }[] = [];
	let at = 0;
	const exchange: Parameters<typeof importHistory>[0] = async (path, build) => {
		sent.push({ path, body: JSON.parse(build(STORE)) });
		const reply = replies[at++];
		if (reply === undefined) throw new Error(`the test scripted no reply for ${path}`);
		if (reply instanceof Error) throw reply;
		return Buffer.from(reply);
	};
	return { exchange, sent };
}

function ordinalsOf(sent: readonly { path: string; body: ImportRequest }[]): string[] {
	return sent.flatMap(({ body }) => (body.kind === "history_import_item" ? [body.ordinal] : []));
}

test("an import begins on its source, sends each item as its hub line and seals with the count", async () => {
	const items = ITEMS.slice(0, 2);
	const { exchange, sent } = doors([begun("0"), landed("0"), landed("1"), sealedReply(true, "2")]);

	const imported = await importHistory(exchange, { session: "abc123", source: SOURCE, items });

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
	const { exchange, sent } = doors([begun("2"), landed("0"), landed("0"), sealedReply(true, "4")]);

	const imported = await importHistory(exchange, { session: "abc123", source: SOURCE, items: ITEMS });

	assert.deepEqual(imported, { importId: "7", sealed: true, landed: 4, sent: 2, skipped: 2, droppedReasoning: 0 });
	assert.deepEqual(ordinalsOf(sent), ["2", "3"]);
	assert.deepEqual(sent[3]!.body, {
		version: WIRE_VERSION, kind: "history_import_seal", store: STORE, import_id: "7", item_count: "4",
	});
});

test("an import that is already sealed sends nothing more", async () => {
	const { exchange, sent } = doors([begun("3", true)]);

	const imported = await importHistory(exchange, { session: "abc123", source: SOURCE, items: ITEMS });

	assert.deepEqual(imported, { importId: "7", sealed: true, landed: 3, sent: 0, skipped: 0, droppedReasoning: 0 });
	assert.deepEqual(sent.map(({ path }) => path), ["/v1/history-import-begin"]);
});

test("a count that is not what landed leaves the import open and says how much landed", async () => {
	const { exchange } = doors([begun("0"), landed("0"), sealedReply(false, "3")]);

	const imported = await importHistory(exchange, { session: "abc123", source: SOURCE, items: ITEMS.slice(0, 1) });

	assert.deepEqual(imported, { importId: "7", sealed: false, landed: 3, sent: 1, skipped: 0, droppedReasoning: 0 });
});

test("an uncommitted retry sends the original item at its original ordinal", async () => {
	const lost = new RuiUnavailableError("lost reply");
	const { exchange, sent } = doors([begun("0"), lost, begun("0"), landed("0"), sealedReply(true, "1")]);
	let revision = 0;
	const item: TranscriptItem = { kind: "instructions", get text() { return `revision ${++revision}`; } };
	await importHistory(exchange, { session: "abc123", source: SOURCE, items: [item] });

	assert.deepEqual(ordinalsOf(sent), ["0", "0"]);
	assert.deepEqual(sent[3], sent[1]);
});

test("a sealed recovery keeps earlier acknowledgments and stops reading", async () => {
	const lost = new RuiUnavailableError("lost reply");
	const { exchange, sent } = doors([begun("0"), landed("0"), landed("1"), lost, begun("3", true)]);
	const result = await importHistory(exchange, { session: "abc123", source: SOURCE, items: ITEMS });

	assert.deepEqual(result, { importId: "7", sealed: true, landed: 3, sent: 3, skipped: 0, droppedReasoning: 1 });
	assert.deepEqual(ordinalsOf(sent), ["0", "1", "2"]);
	assert.deepEqual(sent.at(-1), sent[0]);
});

test("recovery rejects a different import or an invalid next ordinal", async () => {
	const different = JSON.stringify({ import_id: "8", next_ordinal: "1", sealed: false });
	for (const resume of [different, begun("0"), begun("bad")]) {
		const { exchange, sent } = doors([begun("1"), new RuiUnavailableError("lost reply"), resume]);
		await assert.rejects(importHistory(exchange, { session: "abc123", source: SOURCE, items: ITEMS }),
			(error: unknown) => error instanceof RuiRequestError && error.code === "invalid_response");
		assert.deepEqual(ordinalsOf(sent), ["1"]);
	}
});

const reply = (body: string): Step => ({ kind: "reply", status: 200, body });

for (const committed of [false, true]) {
	test(`a Host exit ${committed ? "after" : "before"} commit resumes a one-pass source through begin`, async (t) => {
		const host = await openScripted(
			[reply(begun("1")), { kind: "exit" }],
			[
				reply(begun(committed ? "2" : "1")), ...(committed ? [] : [reply(landed("1"))]),
				reply(landed("0")), reply(sealedReply(true, "3")),
			],
		);
		t.after(host.close);
		const requests = channel("http.client.request.start");
		const paths: string[] = [];
		function observe(event: unknown) {
			if (event && typeof event === "object" && "request" in event && event.request instanceof ClientRequest) {
				if (event.request.path.startsWith("/v1/history-import-")) paths.push(event.request.path);
			}
		}
		requests.subscribe(observe);
		t.after(() => { requests.unsubscribe(observe); });
		const begin = "/v1/history-import-begin";
		const item = "/v1/history-import-item";
		const recovered = committed ? [begin, item, begin] : [begin, item, begin, item];
		async function* reading(): AsyncGenerator<TranscriptItem> {
			yield* ITEMS.slice(0, 2);
			assert.deepEqual(paths, recovered, "settle the current item before pulling the next");
			yield ITEMS[2]!;
		}

		const result = await host.rui.importHistory({ session: "abc123", source: SOURCE, items: reading() });

		assert.deepEqual(paths, [...recovered, item, "/v1/history-import-seal"]);
		assert.deepEqual(result, { importId: "7", sealed: true, landed: 3, sent: 2, skipped: 1, droppedReasoning: committed ? 0 : 1 });
	});
}

test("a second interruption of the same item stops the import", async (t) => {
	const host = await openScripted([reply(begun("0")), { kind: "exit" }], [reply(begun("0")), { kind: "exit" }], [reply(begun("1", true))]);
	t.after(host.close);
	await assert.rejects(host.rui.importHistory({ session: "abc123", source: SOURCE, items: ITEMS.slice(0, 1) }), RuiUnavailableError);
});

test("abandoning an import cancels its in-flight recovery", { timeout: 10_000 }, async (t) => {
	const host = await openScripted([reply(begun("0")), { kind: "exit" }], [{ kind: "hold", receipt: "resume", status: 200, body: begun("0") }]);
	t.after(host.close);
	const stop = new AbortController();
	const pending = failureOf(host.rui.importHistory({ session: "abc123", source: SOURCE, items: ITEMS, signal: stop.signal }));
	await host.receipt("resume", "held", t.signal);
	stop.abort(new Error("stop the import"));
	assert.equal(await pending, stop.signal.reason);
	await host.receipt("resume", "closed", t.signal);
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

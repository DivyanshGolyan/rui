import assert from "node:assert/strict";
import { test } from "node:test";
import { RuiRequestError, Sessions, type SessionSearchRequest, type SessionSearchKind } from "../src/index.ts";
import {
	maxCursorBytes, maxHitsPerPage, maxPageBytes, maxSessionLabelBytes, maxSnippetBytes, maxWitnessesPerHit,
} from "../src/session-search.ts";
import { WIRE_VERSION } from "../src/transport.ts";

const address = "9007199254740993";
const envelope = { version: WIRE_VERSION, kind: "session_search", store: "/store" };
const reply = { version: WIRE_VERSION, type: "session_search" };
const range = { offset: "3", length: "4" };
const hit = {
	session: "abc123", position: address, ordinal: "0", kind: "user", session_label: null, archived: true,
	snippet: "π term", highlights: [range], witnesses: [
		{ field: "text", part: "2", byte_offset: address, snippet: "π term", highlights: [range] },
		{ field: "text", part: "3", byte_offset: "0", snippet: "both", highlights: [{ offset: "0", length: "4" }] },
	],
};

test("collection search returns one addressable page and keeps its cursor opaque", async () => {
	const signal = new AbortController().signal;
	const bodies: unknown[] = [];
	const sessions = new Sessions({ exchange: async (path, body, _env, limits, forwarded) => {
		assert.equal(path, "/v1/session-search");
		assert.equal(forwarded, signal);
		assert.equal(limits?.max, 256 * 1024);
		await Promise.resolve();
		bodies.push(JSON.parse(body("/store")));
		return Buffer.from(JSON.stringify({ ...reply, status: "ready", hits: bodies.length === 1 ? [] : [hit],
			next: bodies.length === 1 ? "opaque/a+b" : null, catching_up: bodies.length === 1 }));
	} });
	const kinds: SessionSearchKind[] = ["call", "user", "user"];
	const request: SessionSearchRequest = { query: "both term", kinds, archive: "all", limit: 3 };
	const pending = sessions.search(request, { signal });
	request.query = "changed";
	kinds.push("label");
	const first = await pending;
	assert.equal(first.status, "ready");
	assert.deepEqual(first.hits, []);
	assert.equal(first.catchingUp, true);
	assert.ok(first.next);
	const continuation = { cursor: first.next };
	const next = sessions.search(continuation, { signal });
	continuation.cursor = "changed";
	const second = await next;
	assert.deepEqual(bodies, [
		{ ...envelope, query: "both term", kinds: ["user", "call"], archive: "all", limit: "3" },
		{ ...envelope, cursor: "opaque/a+b" },
	]);
	assert.deepEqual(second, { status: "ready", next: null, catchingUp: false, hits: [{
		sessionId: "abc123", position: address, ordinal: "0", kind: "user", sessionLabel: null, archived: true,
		snippet: "π term", highlights: [{ offset: 3, length: 4 }], witnesses: [
			{ field: "text", part: 2, byteOffset: address, snippet: "π term", highlights: [{ offset: 3, length: 4 }] },
			{ field: "text", part: 3, byteOffset: "0", snippet: "both", highlights: [{ offset: 0, length: 4 }] },
		],
	}] });
});

test("collection search exposes each non-ready status and delegates omitted filters to the Host", async () => {
	for (const [status, catchingUp] of [["building", true], ["building", false], ["restart", false], ["unsupported", false]] as const) {
		let requests = 0;
		const sessions = new Sessions({ exchange: async (_path, build) => {
			requests++;
			assert.deepEqual(JSON.parse(build("/store")), { ...envelope, query: "term" });
			return Buffer.from(JSON.stringify({ ...reply, status, hits: [], next: null, catching_up: catchingUp }));
		} });
		assert.deepEqual(await sessions.search({ query: "term" }), { status });
		assert.equal(requests, 1);
	}
});

test("a collection search continuation cannot discard a query or filters", async () => {
	const sessions = new Sessions({ exchange: async (_path, build) => {
		build("/store");
		assert.fail("mixed search must be rejected");
	} });
	for (const extra of [{ query: "term" }, { kinds: ["call"] }, { archive: "active" }, { limit: 2 }]) {
		// @ts-expect-error JavaScript can still pass a query or filters alongside a cursor.
		const invalid: SessionSearchRequest = { cursor: "opaque", ...extra };
		await assert.rejects(sessions.search(invalid), TypeError);
	}
});

test("collection search rejects malformed Host success pages before exposing evidence", async () => {
	const ready = { ...reply, status: "ready", hits: [hit], next: null, catching_up: false };
	const witness = hit.witnesses[0]!;
	const withRange = (offset: string, length: string) => {
		const highlights = [{ offset, length }];
		return { ...hit, highlights, witnesses: [{ ...witness, highlights }] };
	};
	const withRanges = (highlights: { offset: string; length: string }[]) => ({ ...hit, highlights, witnesses: [{ ...witness, highlights }] });
	for (const body of [null, {}, { ...ready, version: "old" }, { ...ready, type: "activity_search" },
		{ ...ready, status: "other" }, { ...ready, status: "building" }, { ...ready, next: 42 },
		{ ...ready, status: "restart", hits: [], catching_up: true }, { ...ready, status: "unsupported", hits: [], catching_up: true },
		{ ...ready, hits: [{ ...hit, position: "0" }] }, { ...ready, hits: [{ ...hit, session: "iiiiii" }] },
		{ ...ready, hits: [{ ...hit, snippet: "π xxxx" }] }, { ...ready, hits: [{ ...hit, highlights: [{ offset: "0", length: "2" }] }] },
		{ ...ready, hits: [withRange("1", "2")] }, { ...ready, hits: [withRange("0", "1")] },
		{ ...ready, hits: [{ ...hit, witnesses: [witness, { ...witness, highlights: [{ offset: "0", length: "1" }] }] }] },
		{ ...ready, hits: Array(17).fill(hit) }, { ...ready, hits: [{ ...hit, witnesses: [] }] },
		{ ...ready, hits: [{ ...hit, position: "18446744073709551616" }] },
		{ ...ready, hits: [{ ...hit, highlights: [{ offset: "200", length: "1" }] }] },
		{ ...ready, hits: [withRanges([])] },
		{ ...ready, hits: [withRanges([{ offset: "3", length: "4" }, { offset: "0", length: "2" }])] },
		{ ...ready, hits: [withRanges([{ offset: "0", length: "4" }, { offset: "3", length: "4" }])] },
		{ ...ready, hits: [withRanges(Array(9).fill({ offset: "0", length: "2" }))] },
		{ ...ready, hits: [{ ...hit, highlights: [{ offset: "0", length: "2" }, range] }] },
	]) {
		const sessions = new Sessions({ exchange: async () => Buffer.from(JSON.stringify(body)) });
		await assert.rejects(sessions.search({ query: "term" }), (error: unknown) =>
			error instanceof RuiRequestError && error.code === "invalid_response");
	}
});

test("a highlight can cover a complete multibyte character", async () => {
	const highlights = [{ offset: "0", length: "2" }];
	const match = { ...hit, highlights, witnesses: [{ ...hit.witnesses[0], highlights }] };
	const sessions = new Sessions({ exchange: async () => Buffer.from(JSON.stringify({
		...reply, status: "ready", hits: [match], next: null, catching_up: false,
	})) });
	const result = await sessions.search({ query: "π" });
	assert.equal(result.status, "ready");
	assert.deepEqual(result.hits[0]?.highlights, [{ offset: 0, length: 2 }]);
});

test("a page built from the largest permitted hits fits the page limit and still parses", async () => {
	const control = "\u0001".repeat(maxSnippetBytes);
	const witness = { field: "description", part: "4294967295", byte_offset: "18446744073709551615", snippet: control,
		highlights: [{ offset: "159", length: "1" }] };
	const largest = { ...hit, kind: "call", archived: true, session_label: "\u0001".repeat(maxSessionLabelBytes),
		snippet: control, highlights: [{ offset: "159", length: "1" }], witnesses: Array(maxWitnessesPerHit).fill(witness) };
	const body = Buffer.from(JSON.stringify({ ...reply, status: "ready", hits: Array(maxHitsPerPage).fill(largest),
		next: "\u0001".repeat(maxCursorBytes), catching_up: false }));
	assert.ok(body.byteLength <= maxPageBytes, `page is ${body.byteLength} bytes`);
	const sessions = new Sessions({ exchange: async () => body });
	const result = await sessions.search({ query: "term" });
	assert.equal(result.status, "ready");
	assert.equal(result.hits.length, maxHitsPerPage);
	assert.equal(result.hits[0]?.witnesses.length, maxWitnessesPerHit);
});

test("a snippet marks every query word it shows, in order", async () => {
	const highlights = [{ offset: "0", length: "2" }, { offset: "3", length: "4" }];
	const match = { ...hit, highlights, witnesses: [{ ...hit.witnesses[0], highlights }] };
	const sessions = new Sessions({ exchange: async () => Buffer.from(JSON.stringify({
		...reply, status: "ready", hits: [match], next: null, catching_up: false,
	})) });
	const result = await sessions.search({ query: "π term" });
	assert.equal(result.status, "ready");
	assert.deepEqual(result.hits[0]?.highlights, [{ offset: 0, length: 2 }, { offset: 3, length: 4 }]);
	assert.deepEqual(result.hits[0]?.witnesses[0]?.highlights, [{ offset: 0, length: 2 }, { offset: 3, length: 4 }]);
});

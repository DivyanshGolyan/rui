import assert from "node:assert/strict";
import { test } from "node:test";
import { RuiRequestError, Session, type DiagnosticSelector } from "../src/index.ts";
import { once } from "node:events";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { HostFenceReply, post, WIRE_VERSION } from "../src/transport.ts";

const operation = "9007199254740993";
const selector: DiagnosticSelector = { kind: "model", operation, attempt: "1" };
const answer = { cause: { kind: "http", detail: null, http: "401" }, status: null, effect: "answered", declaration: null };
const evidence = { primary: answer, renewal: { ...answer, cause: { kind: "credential", detail: "renewal", http: null }, status: "503" }, cleanup: null, capture: "inapplicable", dropped: "0" };
const row = { owner: "model", id: operation, occurrence: "1", observed_at: "1700000000", retry_due_ms: null, claimed: true, settled: true, evidence, decoder_reason: null };
const page = { version: WIRE_VERSION, type: "diagnostics", rows: [row], next: null };

function sessionFor(value: unknown, occurrence = "1") {
	return new Session({ exchange: async (path, build) => {
		assert.equal(path, "/v1/diagnostics");
		assert.deepEqual(JSON.parse(build("/store")), { version: WIRE_VERSION, kind: "diagnostics", store: "/store", session: "k7m2qx", owner: "model", id: operation, occurrence });
		return Buffer.from(JSON.stringify(value));
	} }, "k7m2qx");
}

test("diagnostics preserve decimal identity and distinct exchange effects and strip extra fields", async () => {
	const session = sessionFor({ ...page, rows: [{ ...row, private: "sentinel", evidence: { ...evidence, headers: "sentinel" } }] });
	assert.deepEqual(await session.diagnostics(selector), page);
});

const annotated = {
	...row, occurrence: "5", decoder_reason: "IncompleteProviderOutput",
	evidence: { ...evidence, primary: { ...answer, cause: { kind: "tool", detail: "sandbox", http: null }, status: "200", effect: "excluded" } },
};

test("diagnostics pass through wire facts without inferring how the Host classified them", async () => {
	const expected = { ...page, rows: [annotated] };
	assert.deepEqual(await sessionFor(expected, "5").diagnostics({ ...selector, attempt: "5" }), expected);
});

test("diagnostics reject malformed required data and wrong lookup subjects", async () => {
	for (const invalid of [
		{ ...row, id: "42" }, { ...row, observed_at: "18446744073709551616" }, { ...row, claimed: null },
		{ ...row, decoder_reason: undefined }, { ...row, evidence: { ...evidence, primary: null } },
	]) await assert.rejects(sessionFor({ ...page, rows: [invalid] }).diagnostics(selector), { code: "invalid_response" });
});

const timer = { action_id: "9", ordinal: "1", settings_revision: "2" };
const ending = { operation, session: "k7m2qx", ending: "failed", chatgpt: true, timer_source: timer, diagnostic: row };

async function activity(...values: unknown[]) {
	const items = values.map((value, index) => ({ value, at: "1", position: String(index + 1), ordinal: "0" }));
	const work = { actions: { stop: false, interrupt: null, decide: null } };
	const session = new Session({ exchange: async () => Buffer.from(JSON.stringify({ delta: "full", items, work, more: false })) }, "k7m2qx");
	const entries = [];
	for await (const entry of session.listActivity()) entries.push(entry);
	return entries;
}

test("diagnostic details allow 32 UTF-8 bytes on explicit reads and in Activity", async () => {
	function withDetail(detail: string) {
		const primary = { ...answer, cause: { kind: "tool", detail, http: null } };
		return { ...row, evidence: { ...evidence, primary } };
	}
	const limit = "é".repeat(16);
	const accepted = withDetail(limit);
	const oversized = withDetail(limit + "x");
	const expected = { ...page, rows: [accepted] };
	assert.deepEqual(await sessionFor(expected).diagnostics(selector), expected);
	await assert.rejects(sessionFor({ ...page, rows: [oversized] }).diagnostics(selector), { code: "invalid_response" });
	const entries = await activity({ tool_result: { diagnostic: accepted } }, { tool_result: { diagnostic: oversized } });
	assert.deepEqual(entries.map(entry => "diagnostic" in entry && entry.diagnostic), [accepted, null]);
});

test("Activity keeps later entries when an optional diagnostic is malformed", async () => {
	const entries = await activity(
		{ tool_result: { diagnostic: { ...annotated, owner: "attempted" } } },
		{ turn_ended: { ...ending, diagnostic: { ...row, decoder_reason: "sentinel" } } },
		{ tool_result: { diagnostic: { ...row, evidence: false } } },
		{ turn_ended: { ...ending, timer_source: { ...timer, extra: "sentinel" }, diagnostic: { ...annotated, raw: "sentinel" } } },
	);
	assert.deepEqual(entries.map(entry => "diagnostic" in entry && entry.diagnostic), [{ ...annotated, owner: "attempted" }, null, null, annotated]);
	const last = entries.at(-1);
	assert.equal(last?.kind, "turn_ended");
	assert.deepEqual(last.timerSource, timer);
});

test("Activity rejects malformed Turn fields independently of diagnostics", async () => {
	for (const patch of [{ session: "d8mv7p" }, { chatgpt: null }, { timer_source: { ...timer, ordinal: "0" } }]) {
		await assert.rejects(activity({ turn_ended: { ...ending, diagnostic: null, ...patch } }), { code: "invalid_response" });
	}
});

test("diagnostic lists are Session scoped and forward cancellation", async () => {
	const signal = new AbortController().signal;
	const session = new Session({ exchange: async (path, build, _env, _limits, forwarded) => {
		assert.equal(path, "/v1/diagnostics");
		assert.equal(forwarded, signal);
		assert.deepEqual(JSON.parse(build("/store")), { version: WIRE_VERSION, kind: "diagnostics", store: "/store", session: "k7m2qx", cursor: null });
		return Buffer.from(JSON.stringify(page));
	} }, "k7m2qx");
	assert.deepEqual(await session.diagnostics({ kind: "list" }, { signal }), page);
});

test("diagnostic lists forward opaque cursors up to 128 UTF-8 bytes in both directions", async () => {
	const cursor = "é".repeat(64);
	const next = "ø".repeat(64);
	function listing(token: string) {
		return new Session({ exchange: async (_path, build) => {
			assert.equal(JSON.parse(build("/store")).cursor, cursor);
			return Buffer.from(JSON.stringify({ ...page, next: token }));
		} }, "k7m2qx");
	}
	assert.equal((await listing(next).diagnostics({ kind: "list", cursor })).next, next);
	await assert.rejects(listing(next).diagnostics({ kind: "list", cursor: cursor + "x" }), TypeError);
	await assert.rejects(listing(next + "x").diagnostics({ kind: "list", cursor }), { code: "invalid_response" });
});

test("diagnostics preserve Host refusals and reject malformed envelopes", async t => {
	const directory = realpathSync(mkdtempSync(join(tmpdir(), "rui-diag-")));
	const socketPath = join(directory, "rui.sock");
	let status = 409;
	let response = "";
	const server = createServer((request, reply) => {
		request.resume();
		reply.writeHead(status, { "content-type": "application/json" });
		reply.end(response);
	});
	server.listen(socketPath);
	await once(server, "listening");
	t.after(() => {
		server.close();
		server.closeAllConnections();
		rmSync(directory, { recursive: true, force: true });
	});
	const session = new Session({ exchange: (path, build, _env, limits) => post({ path, socketPath, body: build("/store"), ...(limits && { limits }) }) }, "k7m2qx");
	for (const [http, type, code, fence] of [
		[503, "host_unavailable", "multi_lane_dispatch_unavailable", false],
		[500, "observation_error", "NewReadError", false],
		[500, "invocation_error", "canonical_store_failure", true],
		[503, "host_unavailable", "dispatch_fenced", true],
	] as const) {
		status = http;
		response = JSON.stringify({ version: WIRE_VERSION, type, code });
		await assert.rejects(session.diagnostics(), (error: unknown) => {
			assert.ok(error instanceof RuiRequestError);
			assert.equal(error.code, code);
			assert.equal(error.type, type);
			assert.equal(error.status, http);
			assert.equal(error instanceof HostFenceReply, fence);
			return true;
		});
	}
	status = 500;
	response = JSON.stringify({ version: WIRE_VERSION, type: "invented", code: "NewReadError" });
	await assert.rejects(session.diagnostics(), { code: "invalid_response" });
	status = 409;
	const refusal = { version: WIRE_VERSION, type: "activity_unavailable", code: "DiagnosticsUnavailable" };
	for (const patch of [
		{ version: "old" }, { type: "" }, { code: "" }, { code: 1 }, { type: "x".repeat(33) },
		{ code: "é".repeat(49) }, { code: "\ud800" }, { answer: {} }, { observation: null },
		{ code: "canonical_store_failure" }, { code: "host_instance_changed" }, { type: "result_unavailable" },
	]) {
		response = JSON.stringify({ ...refusal, ...patch });
		await assert.rejects(session.diagnostics(), { code: "invalid_response" });
	}
});

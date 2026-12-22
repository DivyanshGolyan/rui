import { DECODER_CAUSES, DECODER_REASONS } from "../src/turn-endings.ts";
import { createHash } from "node:crypto";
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

function sessionFor(value: unknown) {
	return new Session({ exchange: async (path, build) => {
		assert.equal(path, "/v1/diagnostics");
		assert.deepEqual(JSON.parse(build("/store")), { version: WIRE_VERSION, kind: "diagnostics", store: "/store", session: "k7m2qx", owner: "model", id: operation, occurrence: "1" });
		return Buffer.from(JSON.stringify(value));
	} }, "k7m2qx");
}

test("diagnostics preserve decimal identity and distinct exchange effects and strip extra fields", async () => {
	const session = sessionFor({ ...page, rows: [{ ...row, private: "sentinel", evidence: { ...evidence, headers: "sentinel" } }] });
	assert.deepEqual(await session.diagnostics(selector), page);
});

test("diagnostics preserve why a saved connection prevented a model request", async () => {
	for (const detail of ["incompatible_connection", "model_not_allowed"]) {
		const primary = { ...answer, cause: { kind: "codec", detail, http: null }, effect: "excluded" };
		const failed = { ...row, claimed: false, evidence: { ...evidence, primary, renewal: null } };
		const expected = { ...page, rows: [failed] };
		assert.deepEqual(await sessionFor(expected).diagnostics(selector), expected);
	}
});

const rejected = {
	...row, claimed: false, decoder_reason: "IncompleteProviderOutput",
	evidence: { ...evidence, renewal: null, primary: { ...answer, cause: { kind: "provider", detail: "malformed_output", http: null }, status: "200" } },
};

test("diagnostics validate every generated decoder cause", async () => {
	assert.equal(DECODER_CAUSES.UnsupportedNormalizedLayout, "malformed_output");
	assert.equal(DECODER_CAUSES.UnsupportedOutputSchema, "unsupported_output");
	for (const decoder_reason of DECODER_REASONS) {
		const primary = rejected.evidence.primary;
		for (const detail of ["malformed_output", "unsupported_output"]) {
			const candidate = { ...rejected, decoder_reason, evidence: { ...rejected.evidence, primary: { ...primary, cause: { ...primary.cause, detail } } } };
			const result = sessionFor({ ...page, rows: [candidate] }).diagnostics(selector);
			if (detail === DECODER_CAUSES[decoder_reason]) assert.deepEqual((await result).rows, [candidate]);
			else await assert.rejects(result, RuiRequestError);
		}
	}
});

test("only a final model reply with matching evidence can carry a decoder reason", async () => {
	const result = await sessionFor({ ...page, rows: [{ ...rejected, raw: "sentinel" }] }).diagnostics(selector);
	assert.deepEqual(result.rows, [rejected]);
	for (const patch of [
		{ decoder_reason: "secret" }, { decoder_reason: "UnsupportedItemType" }, { claimed: true }, { evidence: null },
		{ retry_due_ms: "5" }, { evidence }, { evidence: { ...rejected.evidence, primary: { ...rejected.evidence.primary, status: "500" } } },
	]) await assert.rejects(sessionFor({ ...page, rows: [{ ...rejected, ...patch }] }).diagnostics(selector), RuiRequestError);
});

test("diagnostics reject a wrong subject, contradictory delivery and arbitrary cause text", async () => {
	for (const invalid of [
		{ ...row, id: "42" },
		{ ...row, observed_at: "9223372036854775808" },
		{ ...row, retry_due_ms: "9223372036854775808" },
		{ ...row, evidence: { ...evidence, primary: { ...answer, effect: "excluded" } } },
		{ ...row, evidence: { ...evidence, primary: { ...answer, cause: { kind: "credential", detail: "sentinel", http: null } } } },
	]) await assert.rejects(sessionFor({ ...page, rows: [invalid] }).diagnostics(selector), RuiRequestError);
});

test("Activity keeps only safe local terminal evidence for the matching operation", async () => {
	const timer = { action_id: "9", ordinal: "1", settings_revision: "2" };
	const ending = { operation, session: "k7m2qx", ending: "failed", chatgpt: true, timer_source: timer, diagnostic: row };
	async function read(value: unknown) {
		const items = [{ value, at: "1", position: "1", ordinal: "0" }];
		const work = { actions: { stop: false, interrupt: null, decide: null } };
		const session = new Session({ exchange: async () => Buffer.from(JSON.stringify({ delta: "full", items, work, more: false })) }, "k7m2qx");
		for await (const entry of session.listActivity()) return entry;
		throw new Error("Missing entry");
	}
	const entry = await read({ turn_ended: { ...ending, timer_source: { ...timer, extra: "sentinel" }, diagnostic: { ...row, raw: "sentinel" } } });
	assert.equal(entry.kind, "turn_ended");
	assert.deepEqual(entry.diagnostic, row);
	assert.deepEqual(entry.timerSource, timer);
	const failed = await read({ turn_ended: { ...ending, diagnostic: rejected } });
	assert.equal(failed.kind, "turn_ended");
	assert.deepEqual(failed.diagnostic, rejected);
	await assert.rejects(read({ turn_ended: { ...ending, diagnostic: { ...rejected, decoder_reason: "sentinel" } } }), RuiRequestError);
	for (const patch of [{ session: "d8mv7p" }, { operation: "3" }, { ending: "done" }, { timer_source: { ...timer, ordinal: "0" } }, { diagnostic: { ...row, settled: false } }]) {
		await assert.rejects(read({ turn_ended: { ...ending, ...patch } }), RuiRequestError);
	}
	await assert.rejects(read({ tool_result: { diagnostic: row } }), RuiRequestError);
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
	await assert.rejects(session.diagnostics({ kind: "list", cursor: "foreign" }, { signal }), TypeError);
});

test("diagnostic continuation rejects repeated pages and Session replacement", async () => {
	const prefix = createHash("sha256").update("/store").digest("hex").slice(0, 32) + ".k7m2qx.";
	const cursor = prefix + "1.model.7.1";
	for (const next of [cursor, prefix + "1.model.6.1", prefix + "2.model.8.1"]) {
		const session = new Session({ exchange: async (_path, build) => {
			assert.equal(JSON.parse(build("/store")).cursor, cursor);
			return Buffer.from(JSON.stringify({ ...page, rows: [], next }));
		} }, "k7m2qx");
		await assert.rejects(session.diagnostics({ kind: "list", cursor }), RuiRequestError);
	}
});

test("diagnostics refuse untrusted errors without losing Store fences or busy responses", async t => {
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
	const missing = { version: WIRE_VERSION, type: "activity_unavailable", code: "DiagnosticsUnavailable" };
	for (const [http, value, code] of [
		[409, missing, missing.code],
		[409, { ...missing, version: "old" }, "invalid_response"],
		[409, { ...missing, code: "private-sentinel" }, "invalid_response"],
		[409, { answer: { status: "failed", code: "private-sentinel" } }, "invalid_response"],
		[409, { ...missing, answer: {} }, "invalid_response"],
		[503, missing, "invalid_response"],
		[500, { ...missing, type: "observation_error", code: "SessionDamaged" }, "SessionDamaged"],
		[409, { ...missing, type: "observation_error", code: "SessionDamaged" }, "invalid_response"],
		[503, { ...missing, type: "busy", code: "line_capacity_exhausted" }, "line_capacity_exhausted"],
		[507, { ...missing, type: "observation_error", code: "ReportScratchExhausted" }, "ReportScratchExhausted"],
		[500, { ...missing, type: "invocation_error", code: "canonical_store_failure" }, "canonical_store_failure"],
		[503, { ...missing, type: "host_unavailable", code: "dispatch_fenced" }, "dispatch_fenced"],
	] as const) {
		status = http;
		response = JSON.stringify(value);
		await assert.rejects(session.diagnostics(), (error: unknown) => {
			assert.ok(error instanceof RuiRequestError);
			assert.equal(error.code, code);
			assert.equal(error instanceof HostFenceReply, code === "canonical_store_failure" || code === "dispatch_fenced");
			assert.ok(!error.message.includes("private-sentinel"));
			return true;
		});
	}
});

test("a final model attempt cannot claim another exchange or schedule another retry", async () => {
	for (const value of [{ ...row, occurrence: "4" }, { ...row, occurrence: "4", claimed: false, retry_due_ms: "2" }]) {
		const session = new Session({ exchange: async (_path, build) => {
			build("/store");
			return Buffer.from(JSON.stringify({ ...page, rows: [value] }));
		} }, "k7m2qx");
		await assert.rejects(session.diagnostics(), RuiRequestError);
	}
});

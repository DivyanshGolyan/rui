import { isUtf8 } from "node:buffer";
import { createHash } from "node:crypto";
import { RuiRequestError } from "./errors.ts";
import { DECODER_REASONS, ENDING_SIGN } from "./turn-endings.ts";
import { SESSION_ID } from "./follow.ts";
import type { Link } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];
export type DiagnosticPage = Schemas["DiagnosticsReply"];
type Row = DiagnosticPage["rows"][number];
type Key = Pick<Row, "owner" | "id" | "occurrence">;
export type DiagnosticSelector =
	| { kind: "list"; cursor?: string }
	| { kind: "model"; operation: string; attempt: string }
	| { kind: "action"; action: string; occurrence: string; edge: Exclude<Key["owner"], "model"> };

const details = {
	unknown: [], interrupted: [], http: [],
	credential: ["unknown", "read", "lock", "validation", "renewal", "publication", "login_required"],
	codec: ["unknown", "unsupported_feature", "unsupported_item", "web_search"],
	transport: ["unknown", "timeout", "trust", "proxy", "connection"],
	tool: ["unknown", "prepare", "spawn", "denied", "superseded", "capture", "disconnected"],
	storage: ["unknown", "capacity", "unavailable"],
	provider: ["unknown", "quota", "policy", "plan", "unavailable", "malformed_output", "unsupported_output"],
} satisfies Record<Schemas["DiagnosticCause"]["kind"], string[]>;

function invalid(): never {
	throw new RuiRequestError("invocation_error", "invalid_response");
}

function object(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function member<const T extends string>(value: unknown, choices: readonly T[]): value is T {
	return choices.some(choice => choice === value);
}

function number(value: unknown, min = 0n, max = 9223372036854775807n): value is string {
	return typeof value === "string" && /^(0|[1-9][0-9]{0,18})$/u.test(value) && BigInt(value) >= min && BigInt(value) <= max;
}

function cause(value: unknown): Schemas["DiagnosticCause"] {
	if (!object(value)) invalid();
	const { kind, detail, http } = value;
	if (!member(kind, ["unknown", "interrupted", "http", "credential", "codec", "transport", "tool", "storage", "provider"])) invalid();
	if (kind === "http") {
		if (!number(http, 100n, 599n) || detail !== null) invalid();
		return { kind, detail, http };
	}
	if (http !== null) invalid();
	if (kind === "unknown" || kind === "interrupted") {
		if (detail !== null) invalid();
	} else if (!member(detail, details[kind])) invalid();
	return { kind, detail, http };
}

function fact(value: unknown): Schemas["DiagnosticFact"] {
	if (!object(value)) invalid();
	const { effect, status, declaration } = value;
	const reason = cause(value.cause);
	if (!member(effect, ["unknown", "excluded", "possible", "answered", "committed"]) ||
		(status !== null && (!number(status, 100n, 599n) || reason.kind === "http")) ||
		((reason.kind === "http" || status !== null) && effect !== "answered") ||
		(declaration !== null && !number(declaration, 0n, 65535n))) invalid();
	return { cause: reason, effect, status, declaration };
}

function evidence(value: unknown): Row["evidence"] {
	if (value === null) return null;
	if (!object(value)) invalid();
	const { primary, renewal, cleanup, capture, dropped } = value;
	if (!member(capture, ["unknown", "inapplicable", "disabled", "empty", "complete", "partial", "omitted", "failed"]) || !number(dropped, 0n, 65535n)) invalid();
	return { primary: fact(primary), renewal: renewal === null ? null : fact(renewal), cleanup: cleanup === null ? null : cause(cleanup), capture, dropped };
}

function key(owner: unknown, id: unknown, occurrence: unknown): Key | null {
	if (!member(owner, ["model", "attempted", "unattempted", "legacy_terminal"]) || !number(id, 1n) ||
		!number(occurrence, owner === "unattempted" ? 0n : 1n, owner === "model" ? 4n : undefined)) return null;
	return { owner, id, occurrence };
}

function row(value: unknown): Row {
	if (!object(value)) invalid();
	const subject = key(value.owner, value.id, value.occurrence);
	const { observed_at, retry_due_ms, claimed, settled } = value;
	if (!subject || !number(observed_at) || typeof claimed !== "boolean" || typeof settled !== "boolean" || (!claimed && !settled) ||
		(claimed && (subject.owner !== "model" || subject.occurrence === "4")) || (retry_due_ms !== null &&
		(!number(retry_due_ms) || !settled || subject.owner !== "model" || subject.occurrence === "4"))) invalid();
	const facts = evidence(value.evidence);
	const decoder_reason = value.decoder_reason === undefined ? null : value.decoder_reason;
	if (decoder_reason !== null) {
		if (!member(decoder_reason, DECODER_REASONS) || subject.owner !== "model" || claimed || !settled || retry_due_ms !== null ||
			facts?.primary.effect !== "answered" || facts.primary.status !== "200" || facts.primary.cause.kind !== "provider") invalid();
		const unsupported = decoder_reason !== "UnsupportedNormalizedLayout" && decoder_reason.startsWith("Unsupported");
		if (facts.primary.cause.detail !== (unsupported ? "unsupported_output" : "malformed_output")) invalid();
	}
	return { ...subject, observed_at, retry_due_ms, claimed, settled, evidence: facts, decoder_reason };
}

export function checkActivityDiagnostics(value: Schemas["ActivityItem"]["value"], session: string): void {
	if ("tool_result" in value) {
		const result = value.tool_result;
		if (result.diagnostic === null) return;
		const observed = row(result.diagnostic);
		if (observed.owner === "model") invalid();
		result.diagnostic = observed;
	} else if ("turn_ended" in value) {
		const ended = value.turn_ended;
		if (typeof ended.chatgpt !== "boolean") invalid();
		if (!ended.chatgpt && ended.timer_source === null && ended.diagnostic === null) return;
		if (ended.session !== session || ENDING_SIGN[ended.ending] !== "failed") invalid();
		if (ended.timer_source !== null) {
			if (!object(ended.timer_source)) invalid();
			const { action_id, ordinal, settings_revision } = ended.timer_source;
			if (!number(action_id, 1n) || !number(ordinal, 1n) || !number(settings_revision, 1n)) invalid();
			ended.timer_source = { action_id, ordinal, settings_revision };
		}
		if (ended.diagnostic !== null) {
			const observed = row(ended.diagnostic);
			if (observed.owner !== "model" || observed.id !== ended.operation || !observed.settled || observed.retry_due_ms !== null) invalid();
			ended.diagnostic = observed;
		}
	}
}

function continuation(token: string, store: string, session: string) {
	if (typeof token !== "string" || token.length > 128) return null;
	const [binding, address, seq, owner, id, occurrence, ...extra] = token.split(".");
	const after = key(owner, id, occurrence);
	if (extra.length || address !== session || !number(seq, 1n) || !after ||
		binding !== createHash("sha256").update(store).digest("hex").slice(0, 32)) return null;
	return { seq, after };
}

const edgeOrder = { model: 0, attempted: 1, unattempted: 2, legacy_terminal: 3 } satisfies Record<Key["owner"], number>;

function before(a: Key, b: Key) {
	if ((a.owner === "model") !== (b.owner === "model")) return a.owner === "model";
	if (a.id !== b.id) return BigInt(a.id) < BigInt(b.id);
	if (a.occurrence !== b.occurrence) return BigInt(a.occurrence) < BigInt(b.occurrence);
	return edgeOrder[a.owner] < edgeOrder[b.owner];
}

export async function readDiagnostics(link: Link, session: string, selector: DiagnosticSelector, signal?: AbortSignal): Promise<DiagnosticPage> {
	if (!SESSION_ID.test(session)) throw new TypeError("Invalid Session ID");
	const subject = selector.kind === "list" ? null : selector.kind === "model" ? key("model", selector.operation, selector.attempt) : key(selector.edge, selector.action, selector.occurrence);
	if (selector.kind !== "list" && (!subject || (selector.kind === "action" && subject.owner === "model"))) throw new TypeError("Invalid diagnostic subject");
	const cursor = selector.kind === "list" ? selector.cursor ?? null : null;
	let identity: string | undefined;
	const bytes = await link.exchange("/v1/diagnostics", store => {
		identity = store;
		if (cursor !== null && !continuation(cursor, store, session)) throw new TypeError("Invalid diagnostic cursor");
		return JSON.stringify({ version: WIRE_VERSION, kind: "diagnostics", store, session, ...(subject ?? { cursor }) } satisfies Schemas["DiagnosticsRequest"]);
	}, undefined, { max: 64 * 1024 }, signal);
	if (!isUtf8(bytes)) invalid();
	let reply: unknown;
	try { reply = JSON.parse(bytes.toString("utf8")); } catch { invalid(); }
	if (!object(reply) || reply.version !== WIRE_VERSION || reply.type !== "diagnostics" || !Array.isArray(reply.rows) || reply.rows.length > 16) invalid();
	const { next } = reply;
	if (identity === undefined || (next !== null && typeof next !== "string")) invalid();
	const prior = cursor === null ? null : continuation(cursor, identity, session);
	const rows = reply.rows.map(row);
	let last = prior?.after;
	for (const item of rows) {
		if (last && !before(last, item)) invalid();
		last = item;
	}
	if (next !== null) {
		const more = continuation(next, identity, session);
		if (!more || (prior && (prior.seq !== more.seq || !before(prior.after, more.after))) || (last && before(more.after, last))) invalid();
	}
	if (subject && (next !== null || rows.length > 1 || rows.some(r => r.owner !== subject.owner || r.id !== subject.id || r.occurrence !== subject.occurrence))) invalid();
	return { version: WIRE_VERSION, type: "diagnostics", rows, next };
}

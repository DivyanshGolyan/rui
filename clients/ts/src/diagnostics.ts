import { isUtf8 } from "node:buffer";
import { decimal, invalid, isDecimal, record } from "./reply.ts";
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

function member<const T extends string>(value: unknown, choices: readonly T[]): value is T {
	return choices.some(choice => choice === value);
}

function timerId(value: unknown): value is string {
	return isDecimal(value) && value !== "0" && BigInt(value) <= 9223372036854775807n;
}

function cause(value: unknown): Schemas["DiagnosticCause"] {
	const { kind, detail, http } = record(value);
	if (!member(kind, ["unknown", "interrupted", "http", "credential", "codec", "transport", "tool", "storage", "provider"]) ||
		(detail !== null && (typeof detail !== "string" || Buffer.byteLength(detail) > 32))) invalid();
	return { kind, detail, http: http === null ? null : decimal(http) };
}

function fact(value: unknown): Schemas["DiagnosticFact"] {
	const { effect, status, declaration, cause: reason } = record(value);
	if (!member(effect, ["unknown", "excluded", "possible", "answered", "committed"])) invalid();
	return { cause: cause(reason), effect, status: status === null ? null : decimal(status), declaration: declaration === null ? null : decimal(declaration) };
}

function evidence(value: unknown): Row["evidence"] {
	if (value === null) return null;
	const { primary, renewal, cleanup, capture, dropped } = record(value);
	if (!member(capture, ["unknown", "inapplicable", "disabled", "empty", "complete", "partial", "omitted", "failed"])) invalid();
	return { primary: fact(primary), renewal: renewal === null ? null : fact(renewal), cleanup: cleanup === null ? null : cause(cleanup), capture, dropped: decimal(dropped) };
}

const owners = ["model", "attempted", "unattempted", "legacy_terminal"] as const;

function subjectOf(selector: DiagnosticSelector): Key | null {
	if (selector.kind === "list") return null;
	const { owner, id, occurrence } = selector.kind === "model"
		? { owner: "model", id: selector.operation, occurrence: selector.attempt }
		: { owner: selector.edge, id: selector.action, occurrence: selector.occurrence };
	if (!member(owner, owners) || (selector.kind === "action" && owner === "model") || !isDecimal(id) || !isDecimal(occurrence)) {
		throw new TypeError("Invalid diagnostic subject");
	}
	return { owner, id, occurrence };
}

function row(value: unknown): Row {
	const { owner, id, occurrence, observed_at, retry_due_ms, claimed, settled, evidence: facts, decoder_reason } = record(value);
	if (!member(owner, owners) || typeof claimed !== "boolean" || typeof settled !== "boolean" ||
		(decoder_reason !== null && !member(decoder_reason, DECODER_REASONS))) invalid();
	return {
		owner, id: decimal(id), occurrence: decimal(occurrence), observed_at: decimal(observed_at),
		retry_due_ms: retry_due_ms === null ? null : decimal(retry_due_ms), claimed, settled, evidence: evidence(facts), decoder_reason,
	};
}

function optionalRow(value: unknown): Row | null {
	if (value == null) return null;
	try {
		return row(value);
	} catch (error) {
		if (error instanceof RuiRequestError && error.code === "invalid_response") return null;
		throw error;
	}
}

export function checkActivityDiagnostics(value: Schemas["ActivityItem"]["value"], session: string): void {
	if ("tool_result" in value) {
		value.tool_result.diagnostic = optionalRow(value.tool_result.diagnostic);
	} else if ("turn_ended" in value) {
		const ended = value.turn_ended;
		ended.diagnostic = optionalRow(ended.diagnostic);
		if (typeof ended.chatgpt !== "boolean") invalid();
		if (!ended.chatgpt && ended.timer_source === null) return;
		if (ended.session !== session || ENDING_SIGN[ended.ending] !== "failed") invalid();
		if (ended.timer_source !== null) {
			const { action_id, ordinal, settings_revision } = record(ended.timer_source);
			if (!timerId(action_id) || !timerId(ordinal) || !timerId(settings_revision)) invalid();
			ended.timer_source = { action_id, ordinal, settings_revision };
		}
	}
}

function isCursor(value: unknown): value is string | null {
	return value === null || (typeof value === "string" && Buffer.byteLength(value) <= 128);
}

export async function readDiagnostics(link: Link, session: string, selector: DiagnosticSelector, signal?: AbortSignal): Promise<DiagnosticPage> {
	if (!SESSION_ID.test(session)) throw new TypeError("Invalid Session ID");
	const subject = subjectOf(selector);
	const cursor = selector.kind === "list" ? selector.cursor ?? null : null;
	if (!isCursor(cursor)) throw new TypeError("Invalid diagnostic cursor");
	const bytes = await link.exchange("/v1/diagnostics", store =>
		JSON.stringify({ version: WIRE_VERSION, kind: "diagnostics", store, session, ...(subject ?? { cursor }) } satisfies Schemas["DiagnosticsRequest"]),
		undefined, { max: 64 * 1024 }, signal);
	if (!isUtf8(bytes)) invalid();
	let reply: unknown;
	try { reply = JSON.parse(bytes.toString("utf8")); } catch { invalid(); }
	const { version, type, rows: items, next } = record(reply);
	if (version !== WIRE_VERSION || type !== "diagnostics" || !Array.isArray(items) || items.length > 16 || !isCursor(next)) invalid();
	const rows = items.map(row);
	if (subject && (next !== null || rows.length > 1 || rows.some(r => r.owner !== subject.owner || r.id !== subject.id || r.occurrence !== subject.occurrence))) invalid();
	return { version, type, rows, next };
}

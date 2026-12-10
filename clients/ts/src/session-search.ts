import { isUtf8 } from "node:buffer";
import { RuiRequestError } from "./errors.ts";
import { SESSION_ID } from "./follow.ts";
import type { Link } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];
export type SessionSearchKind = "user" | "assistant" | "call" | "label";

export type SessionSearchRequest =
	| { query: string; kinds?: readonly SessionSearchKind[]; archive?: "all" | "active" | "archived"; limit?: number; cursor?: never }
	| { cursor: string; query?: never; kinds?: never; archive?: never; limit?: never };

export interface SessionSearchHighlight {
	/** UTF-8 byte range within the returned snippet. */
	offset: number;
	length: number;
}

export interface SessionSearchWitness {
	field: "text" | "name" | "description" | "label";
	part: number | null;
	/** Decimal byte offset of the snippet within its source field or Text part. */
	byteOffset: string;
	snippet: string;
	highlights: SessionSearchHighlight[];
}

export interface SessionSearchHit {
	sessionId: string;
	position: string;
	ordinal: string;
	kind: SessionSearchKind;
	sessionLabel: string | null;
	archived: boolean;
	snippet: string;
	highlights: SessionSearchHighlight[];
	witnesses: SessionSearchWitness[];
}

export type SessionSearchPage =
	| { status: "ready"; hits: SessionSearchHit[]; next: string | null; catchingUp: boolean }
	| { status: "building" | "restart" | "unsupported" };

const kindOrder = ["user", "assistant", "call", "label"] as const satisfies readonly SessionSearchKind[];

function body(store: string, request: SessionSearchRequest): string {
	const envelope = { version: WIRE_VERSION, kind: "session_search", store } as const;
	if (request.cursor !== undefined) {
		if (request.query !== undefined || request.kinds !== undefined || request.archive !== undefined || request.limit !== undefined) {
			throw new TypeError("a search cursor must be used alone");
		}
		return JSON.stringify({ ...envelope, cursor: request.cursor } satisfies Schemas["SessionSearchRequest"]);
	}
	let kinds: SessionSearchKind[] | undefined;
	if (request.kinds !== undefined) {
		const selected = new Set(request.kinds);
		kinds = kindOrder.filter(kind => selected.has(kind));
		if (kinds.length !== selected.size) throw new TypeError("unknown session search kind");
	}
	return JSON.stringify({ ...envelope, query: request.query,
		...(kinds === undefined ? {} : { kinds }),
		...(request.archive === undefined ? {} : { archive: request.archive }),
		...(request.limit === undefined ? {} : { limit: String(request.limit) }),
	} satisfies Schemas["SessionSearchRequest"]);
}

export const maxPageBytes = 256 * 1024;
export const maxHitsPerPage = 16;
export const maxWitnessesPerHit = 8;
export const maxSnippetBytes = 160;
export const maxHighlightsPerSnippet = 8;
export const maxSessionLabelBytes = 100;
export const maxCursorBytes = 512;

function invalid(): never {
	throw new RuiRequestError("invocation_error", "invalid_response");
}

function record(value: unknown): Record<string, unknown> {
	if (typeof value !== "object" || value === null || Array.isArray(value)) invalid();
	return value as Record<string, unknown>;
}

function decimal(value: unknown): string {
	if (typeof value !== "string" || !/^(0|[1-9][0-9]{0,19})$/u.test(value) ||
		(value.length === 20 && value > "18446744073709551615")) invalid();
	return value;
}

function boundedText(value: unknown, max: number): value is string {
	return typeof value === "string" && Buffer.byteLength(value) <= max && !/[\uD800-\uDFFF]/u.test(value);
}

function excerpt(row: Record<string, unknown>) {
	if (!boundedText(row.snippet, maxSnippetBytes) || !Array.isArray(row.highlights) ||
		row.highlights.length < 1 || row.highlights.length > maxHighlightsPerSnippet) invalid();
	const bytes = Buffer.from(row.snippet);
	let floor = 0;
	const highlights = row.highlights.map(value => {
		const range = record(value);
		const offset = Number(decimal(range.offset));
		const length = Number(decimal(range.length));
		if (length === 0 || offset < floor || offset + length > bytes.length || !isUtf8(bytes.subarray(offset, offset + length))) invalid();
		floor = offset + length;
		return { offset, length };
	});
	return { snippet: row.snippet, highlights };
}

function toWitness(value: unknown): SessionSearchWitness {
	const row = record(value);
	if (row.field !== "text" && row.field !== "name" && row.field !== "description" && row.field !== "label") invalid();
	const part = row.part === null ? null : Number(decimal(row.part));
	if (part !== null && part > 0xffffffff) invalid();
	return { field: row.field, part, byteOffset: decimal(row.byte_offset), ...excerpt(row) };
}

function toHit(value: unknown): SessionSearchHit {
	const hit = record(value);
	if (typeof hit.session !== "string" || !SESSION_ID.test(hit.session) ||
		(hit.kind !== "user" && hit.kind !== "assistant" && hit.kind !== "call" && hit.kind !== "label") ||
		typeof hit.archived !== "boolean" || (hit.session_label !== null && !boundedText(hit.session_label, maxSessionLabelBytes)) ||
		!Array.isArray(hit.witnesses) || hit.witnesses.length < 1 || hit.witnesses.length > maxWitnessesPerHit) invalid();
	const position = decimal(hit.position);
	if (position === "0") invalid();
	const witnesses = hit.witnesses.map(toWitness);
	const first = witnesses[0]!;
	const primary = excerpt(hit);
	if (primary.snippet !== first.snippet || primary.highlights.length !== first.highlights.length ||
		primary.highlights.some((range, i) => range.offset !== first.highlights[i]!.offset || range.length !== first.highlights[i]!.length)) invalid();
	return {
		sessionId: hit.session, position, ordinal: decimal(hit.ordinal), kind: hit.kind,
		sessionLabel: hit.session_label, archived: hit.archived, ...primary, witnesses,
	};
}

function page(bytes: Buffer): SessionSearchPage {
	if (!isUtf8(bytes)) invalid();
	const reply = record(JSON.parse(bytes.toString("utf8")));
	if (reply.version !== WIRE_VERSION || reply.type !== "session_search" || !Array.isArray(reply.hits) ||
		reply.hits.length > maxHitsPerPage || typeof reply.catching_up !== "boolean" ||
		(reply.next !== null && (!boundedText(reply.next, maxCursorBytes) || !reply.next.length))) invalid();
	switch (reply.status) {
		case "ready": return { status: "ready", hits: reply.hits.map(toHit), next: reply.next, catchingUp: reply.catching_up };
		case "building": case "restart": case "unsupported":
			if (reply.hits.length || reply.next !== null || (reply.status !== "building" && reply.catching_up)) invalid();
			return { status: reply.status };
		default: return invalid();
	}
}

export async function searchSessions(link: Link, request: SessionSearchRequest, signal?: AbortSignal): Promise<SessionSearchPage> {
	const bytes = await link.exchange("/v1/session-search", store => body(store, request), undefined, { max: maxPageBytes }, signal);
	try {
		return page(bytes);
	} catch (error) {
		if (error instanceof SyntaxError || error instanceof TypeError) invalid();
		throw error;
	}
}

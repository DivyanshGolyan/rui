import { isUtf8 } from "node:buffer";
import { RuiRequestError } from "./errors.ts";
import type { Link } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];
export type SessionSearchKind = "user" | "assistant" | "call";

export type SessionSearchRequest =
	| { query: string; kinds?: readonly SessionSearchKind[]; archive?: "all" | "active" | "archived"; limit?: number; cursor?: never }
	| { cursor: string; query?: never; kinds?: never; archive?: never; limit?: never };

export interface SessionSearchHighlight {
	/** UTF-8 byte range within the returned snippet. */
	offset: number;
	length: number;
}

export interface SessionSearchWitness {
	field: "text" | "name" | "description";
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

const kindOrder = ["user", "assistant", "call"] as const satisfies readonly SessionSearchKind[];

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

// Six JSON bytes per escaped source byte, 16 hits with up to 8 witnesses each,
// 160 bytes per snippet, 100 per label and 512 per cursor fit within 256 KiB.
const maxPageBytes = 256 * 1024;

function invalid(): never {
	throw new RuiRequestError("invocation_error", "invalid_response");
}

function decimal(value: string): string {
	if (typeof value !== "string" || !/^(0|[1-9][0-9]{0,19})$/u.test(value) ||
		(value.length === 20 && value > "18446744073709551615")) invalid();
	return value;
}

function boundedText(value: string, max: number): boolean {
	return typeof value === "string" && Buffer.byteLength(value) <= max;
}

function excerpt(row: Pick<Schemas["SearchWitness"], "snippet" | "highlights">) {
	if (!boundedText(row.snippet, 160) || !Array.isArray(row.highlights) || row.highlights.length !== 1) invalid();
	const highlights = row.highlights.map(range => {
		const offset = Number(decimal(range.offset));
		const length = Number(decimal(range.length));
		if (length === 0 || offset + length > Buffer.byteLength(row.snippet)) invalid();
		return { offset, length };
	});
	return { snippet: row.snippet, highlights };
}

function toHit(hit: Schemas["SearchHit"]): SessionSearchHit {
	if (!boundedText(hit.session, 6) || hit.session.length !== 6 || !kindOrder.includes(hit.kind) ||
		typeof hit.archived !== "boolean" || (hit.session_label !== null && !boundedText(hit.session_label, 100)) ||
		!Array.isArray(hit.witnesses) || hit.witnesses.length < 1 || hit.witnesses.length > 8) invalid();
	return {
		sessionId: hit.session, position: decimal(hit.position), ordinal: decimal(hit.ordinal), kind: hit.kind,
		sessionLabel: hit.session_label, archived: hit.archived, ...excerpt(hit),
		witnesses: hit.witnesses.map(witness => {
			if (witness.field !== "text" && witness.field !== "name" && witness.field !== "description") invalid();
			const part = witness.part === null ? null : Number(decimal(witness.part));
			if (part !== null && part > 0xffffffff) invalid();
			return { field: witness.field, part, byteOffset: decimal(witness.byte_offset), ...excerpt(witness) };
		}),
	};
}

function page(bytes: Buffer): SessionSearchPage {
	if (!isUtf8(bytes)) invalid();
	const reply: Schemas["SessionSearchReply"] = JSON.parse(bytes.toString("utf8"));
	if (reply.version !== WIRE_VERSION || reply.type !== "session_search" || !Array.isArray(reply.hits) ||
		reply.hits.length > 16 || typeof reply.catching_up !== "boolean" ||
		(reply.next !== null && (!boundedText(reply.next, 512) || !reply.next.length))) invalid();
	switch (reply.status) {
		case "ready": return { status: "ready", hits: reply.hits.map(toHit), next: reply.next, catchingUp: reply.catching_up };
		case "building": case "restart": case "unsupported":
			if (reply.hits.length || reply.next !== null || reply.catching_up) invalid();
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

import { RuiUnavailableError } from "./errors.ts";
import { decimal, invalid, record } from "./reply.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];
type Exchange = (path: string, build: (store: string) => string, retry: boolean) => Promise<Buffer>;

const TRANSCRIPT_VERSION = "1";

/** One part of a user Message or a tool result. An image is base64 in `data`, of the type
 * `media_type` names (`src/input_media.zig`). */
export type TranscriptPart =
	| { kind: "text"; text: string }
	| { kind: "image"; media_type: Extract<Schemas["InputPartSchema"], { type: "image" }>["mime"]; data: string };

/** What the source recorded for a call. The outcome is `lost` when the source stopped before the
 * call returned, and `parts` is then empty. */
export interface TranscriptResult {
	outcome: "succeeded" | "failed" | "lost";
	parts: readonly TranscriptPart[];
}

/** One thing the assistant produced. `bag` is the dialect's own reasoning payload, opaque here and
 * replayed only to the provider and model that wrote it. `arguments` is a JSON object as the model
 * wrote it, and a call always carries its result. */
export type TranscriptReply =
	| { kind: "text"; text: string }
	| { kind: "reasoning"; bag: string }
	| { kind: "call"; call_id: string; name: string; arguments: string; result: TranscriptResult };

/**
 * One `transcript/1` item, which is one line of a foreign conversation as its model saw it, neutral
 * to the harness it came from. The hub `src/import_transcript.zig` owns every rule an item holds.
 * Each member keeps the hub's own name, because an item is the JSON line a reader writes.
 *
 * An `instructions` item is the Session's next instructions revision, so the last one landed is
 * the system prompt it holds. A `head` says where the model's context starts: the model saw
 * `summary`, if any, and then the items from ordinal `first_kept` on. The Host refuses a `head`
 * until it has a Store door of its own.
 */
export type TranscriptItem =
	| { kind: "user"; parts: readonly TranscriptPart[] }
	| { kind: "instructions"; text: string }
	| { kind: "assistant"; dialect: string; model: string; replies: readonly TranscriptReply[] }
	| { kind: "head"; first_kept: number; summary?: string };

/** The foreign conversation an import reads: the harness, the version of its format, and the
 * conversation's id there. One source imports into one Session. */
export interface ImportSource {
	system: string;
	version: string;
	id: string;
}

export interface ImportHistoryOptions {
	/** The fresh Session that takes the history. It refuses Messages until the import is sealed. */
	session: string;
	source: ImportSource;
	/** Items in model order, starting with the first. This call reads the source at most once. */
	items: Iterable<TranscriptItem> | AsyncIterable<TranscriptItem>;
	/** Abandons the import where it stands. Call again with the same source to resume. */
	signal?: AbortSignal;
}

/** What one `importHistory` call left behind. */
export interface ImportedHistory {
	/** The import this Session is bound to, for a later resume. */
	importId: string;
	/** The Session accepts Messages again. A seal request leaves the import open if the submitted
	 * item count differs from the stored count. */
	sealed: boolean;
	/** Items the import holds now, this call's and every earlier call's. */
	landed: number;
	/** Distinct item ordinals this call sent, counting a resend once. */
	sent: number;
	/** Items this call read but did not send because the Host already held them. */
	skipped: number;
	/** Reasoning bags the Host reported dropping in this call's item replies. Drops from
	 * earlier calls and from items confirmed only by their ordinal are unknown to this call. */
	droppedReasoning: number;
}

export async function importHistory(exchange: Exchange, options: ImportHistoryOptions): Promise<ImportedHistory> {
	const { session, source, items, signal } = options;
	let beginBody: string | undefined;
	async function begin() {
		const reply = parse(await exchange("/v1/history-import-begin", (store) => beginBody ??= JSON.stringify({
			version: WIRE_VERSION, kind: "history_import_begin", store, session, source, transcript_version: TRANSCRIPT_VERSION,
		} satisfies Schemas["HistoryImportBeginRequest"]), true));
		if (typeof reply.sealed !== "boolean") invalid();
		return { importId: decimal(reply.import_id), next: count(reply.next_ordinal), sealed: reply.sealed };
	}

	let progress = await begin();
	const { importId } = progress;
	let counted = 0;
	let skipped = 0;
	let droppedReasoning = 0;
	function result(sealed: boolean, landed: number): ImportedHistory {
		return { importId, sealed, landed, sent: counted - skipped, skipped, droppedReasoning };
	}

	if (progress.sealed) return result(true, progress.next);
	for await (const item of items) {
		signal?.throwIfAborted();
		const ordinal = counted++;
		if (ordinal < progress.next) {
			skipped++;
			continue;
		}
		let body: string | undefined;
		const send = () => exchange("/v1/history-import-item", (store) => body ??= JSON.stringify({
			version: WIRE_VERSION, kind: "history_import_item", store, session,
			import_id: importId, ordinal: String(ordinal), value: JSON.stringify(item),
		} satisfies Schemas["HistoryImportItemRequest"]), false);
		let reply: Buffer;
		try {
			reply = await send();
		} catch (error) {
			signal?.throwIfAborted();
			if (!(error instanceof RuiUnavailableError) || body === undefined) throw error;
			progress = await begin();
			if (progress.importId !== importId || progress.next < ordinal) invalid();
			if (progress.sealed) return result(true, progress.next);
			if (progress.next > ordinal) continue;
			reply = await send();
		}
		const itemReply = parse(reply);
		if (itemReply.landed !== true) invalid();
		droppedReasoning += count(itemReply.dropped_reasoning);
	}

	const seal = parse(await exchange("/v1/history-import-seal", (store) => JSON.stringify({
		version: WIRE_VERSION, kind: "history_import_seal", store, import_id: importId, item_count: String(counted),
	} satisfies Schemas["HistoryImportSealRequest"]), true));
	if (typeof seal.sealed !== "boolean") invalid();
	return result(seal.sealed, count(seal.landed));
}

function parse(reply: Buffer) {
	return record(JSON.parse(reply.toString("utf8")));
}

function count(value: unknown): number {
	const number = Number(decimal(value));
	if (!Number.isSafeInteger(number)) invalid();
	return number;
}

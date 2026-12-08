import type { Link } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];

/** The hub version these item types mirror, and the only one the Host reads. */
const TRANSCRIPT_VERSION = "1";

/** One part of a user Message or a tool result. An image is base64 in `data`, of the type
 * `media_type` names (`src/input_media.zig`). The Host has no door for one yet and refuses it. */
export type TranscriptPart =
	| { kind: "text"; text: string }
	| { kind: "image"; media_type: "image/png" | "image/jpeg"; data: string };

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
	/** The conversation's items, in the order the model saw them, from the first one. */
	items: Iterable<TranscriptItem> | AsyncIterable<TranscriptItem>;
	/** Abandons the import where it stands. Call again with the same source to resume. */
	signal?: AbortSignal;
}

/** What one `importHistory` call left behind. */
export interface ImportedHistory {
	/** The import this Session is bound to, for a later resume. */
	importId: string;
	/** The import ended, so the Session takes Messages again. It is false when `landed` is not the
	 * number of items this call counted, and the import then stays open. */
	sealed: boolean;
	/** Items the import holds now, this call's and every earlier call's. */
	landed: number;
	/** Items this call sent. */
	sent: number;
	/** Items an earlier call had already landed, which this call skipped. */
	skipped: number;
	/** Reasoning bags the Host dropped from the items this call sent, because another provider or
	 * model wrote them. An earlier call's drops are not counted here. */
	droppedReasoning: number;
}

/**
 * Imports one foreign conversation into a fresh Session over the Host's three import doors. It
 * begins the import on `source`, sends each item of `items` in order, and seals the import with the
 * number of items it counted.
 *
 * A reader that crashed calls this again with the same source and the whole conversation. Begin
 * answers where the import stands, so the items an earlier call landed are skipped, and the item it
 * stopped inside lands what is still missing. An import that is already sealed returns at once.
 *
 * Every rule an item breaks is the Host's, and rejects with `RuiRequestError` carrying the name of
 * the rule that refused it, such as `head_unsupported`, `image_part_unsupported` or `not_next`.
 */
export async function importHistory(link: Link, options: ImportHistoryOptions): Promise<ImportedHistory> {
	const { session, source, items, signal } = options;
	const begun = parse<Schemas["HistoryImportBeginReply"]>(await link.exchange("/v1/history-import-begin", (store) => JSON.stringify({
		version: WIRE_VERSION, kind: "history_import_begin", store, session, source, transcript_version: TRANSCRIPT_VERSION,
	} satisfies Schemas["HistoryImportBeginRequest"]), undefined, undefined, signal));
	const importId = begun.import_id;
	const resumeAt = Number(begun.next_ordinal);
	if (begun.sealed) return { importId, sealed: true, landed: resumeAt, sent: 0, skipped: 0, droppedReasoning: 0 };

	let counted = 0;
	let sent = 0;
	let skipped = 0;
	let droppedReasoning = 0;
	for await (const item of items) {
		const ordinal = counted++;
		// A reader resumes only through begin, so an item before `next_ordinal` is already whole.
		if (ordinal < resumeAt) {
			skipped++;
			continue;
		}
		const landed = parse<Schemas["HistoryImportItemReply"]>(await link.exchange("/v1/history-import-item", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "history_import_item", store, session,
			import_id: importId, ordinal: String(ordinal), value: JSON.stringify(item),
		} satisfies Schemas["HistoryImportItemRequest"]), undefined, undefined, signal));
		sent++;
		droppedReasoning += Number(landed.dropped_reasoning);
	}

	const sealed = parse<Schemas["HistoryImportSealReply"]>(await link.exchange("/v1/history-import-seal", (store) => JSON.stringify({
		version: WIRE_VERSION, kind: "history_import_seal", store, import_id: importId, item_count: String(counted),
	} satisfies Schemas["HistoryImportSealRequest"]), undefined, undefined, signal));
	return { importId, sealed: sealed.sealed, landed: Number(sealed.landed), sent, skipped, droppedReasoning };
}

function parse<T>(reply: Buffer): T {
	return JSON.parse(reply.toString("utf8")) as T;
}

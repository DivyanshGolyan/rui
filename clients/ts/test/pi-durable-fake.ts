/**
 * What the `pi-durable-storage@1` spoke's tests share: a pi-durable `Storage` to hand it, typed
 * against the interface the spoke copied from the published package (`src/pi-durable/storage.ts`),
 * the entry shapes the fixtures are built from, and the reasons a run left behind. The storage holds
 * conversations and their entries in memory and pages them the way the real contract says:
 * `scanEntries` ascends only when the query names `ascending`, and a cursor only continues the
 * scan that returned it.
 *
 * The spoke never runs pi-durable's code, so nothing here mimics its behavior beyond those reads.
 */

import type {
	PiAssistantMessage,
	PiConversationQuery,
	PiConversationRecord,
	PiCursor,
	PiEntryQuery,
	PiEntryRecord,
	PiPage,
	PiStorage,
	PiSystemMessage,
	PiToolResultMessage,
	PiUserMessage,
} from "../src/pi-durable/storage.ts";
import { PI_ENTRY } from "../src/pi-durable/storage.ts";
import type { PiSkipped } from "../src/pi-durable/transcript.ts";

/** Only the reasons that fired, so a case names what a run left behind and nothing else. */
export function fired(skipped: PiSkipped): Partial<PiSkipped> {
	return Object.fromEntries(Object.entries(skipped).filter(([, count]) => count > 0));
}

/** A reasoning payload shaped as pi-ai stores one for the OpenAI Responses family: the provider's
 * own reasoning item as JSON, which is the bag `src/codecs/responses.zig` reads back. */
export const RESPONSES_SIGNATURE = JSON.stringify({ type: "reasoning", id: "rs_1", summary: [], encrypted_content: "opaque" });

export function userEntry(id: number, text: string): PiEntryRecord {
	return { id, conversationId: 0, kind: PI_ENTRY.user, model: [{ role: "user", content: text } satisfies PiUserMessage] };
}

export function systemEntry(id: number, content: string, sections?: Record<string, string | null>): PiEntryRecord {
	const message: PiSystemMessage = sections === undefined ? { role: "system", content } : { role: "system", content, sections };
	return { id, conversationId: 0, kind: PI_ENTRY.system, model: [message] };
}

export function assistantEntry(id: number, message: PiAssistantMessage): PiEntryRecord {
	return { id, conversationId: 0, kind: PI_ENTRY.assistant, model: [message] };
}

export function resultEntry(id: number, result: PiToolResultMessage): PiEntryRecord {
	return { id, conversationId: 0, kind: PI_ENTRY.toolResult, model: [result] };
}

/** What `scanEntries` throws for a cursor from another scan, as the contract's `StorageRequestError`. */
export class FakeStorageRequestError extends Error {}

/** Where a scan of one conversation stops once, so a test can stop a run mid-import. */
export interface Stop {
	readonly conversationId: number;
	/** The call of `scanEntries` for that conversation this storage fails: 1 is its first. */
	readonly onCall: number;
}

export class FakePiStorage implements PiStorage {
	/** Conversation id to its entries, in the order they were appended. */
	readonly #entries = new Map<number, PiEntryRecord[]>();
	/** `scanEntries` calls made per conversation, which `stop` counts against. */
	readonly calls = new Map<number, number>();
	/** Contexts every read was given, so a test can show the caller's own context is passed on. */
	readonly contexts: unknown[] = [];
	stop: Stop | undefined;

	constructor(conversations: Readonly<Record<number, readonly PiEntryRecord[]>>, stop?: Stop) {
		for (const [id, entries] of Object.entries(conversations)) {
			this.#entries.set(Number(id), entries.map((entry) => ({ ...entry, conversationId: Number(id) })));
		}
		this.stop = stop;
	}

	async conversation(id: number, context: unknown): Promise<PiConversationRecord | undefined> {
		this.contexts.push(context);
		return this.#entries.has(id) ? { id } : undefined;
	}

	async scanConversations(query: PiConversationQuery, limit: number, cursor: PiCursor | undefined, context: unknown): Promise<PiPage<PiConversationRecord>> {
		this.contexts.push(context);
		if (query.order !== "ascending") throw new FakeStorageRequestError("this fake is scanned ascending only");
		const ids = [...this.#entries.keys()].sort((left, right) => left - right);
		return page(ids.map((id) => ({ id })), limit, cursor, "conversations");
	}

	async scanEntries(query: PiEntryQuery, limit: number, cursor: PiCursor | undefined, context: unknown): Promise<PiPage<PiEntryRecord>> {
		this.contexts.push(context);
		if (query.order !== "ascending") throw new FakeStorageRequestError("this fake is scanned ascending only");
		const entries = this.#entries.get(query.conversationId);
		if (entries === undefined) throw new FakeStorageRequestError(`no conversation ${query.conversationId}`);
		const call = (this.calls.get(query.conversationId) ?? 0) + 1;
		this.calls.set(query.conversationId, call);
		if (this.stop?.conversationId === query.conversationId && this.stop.onCall === call) {
			this.stop = undefined;
			throw new Error(`the storage stopped reading conversation ${query.conversationId}`);
		}
		return page(entries, limit, cursor, `entries/${query.conversationId}`);
	}
}

/** One page of `items` from where `cursor` left off, with a cursor only this scan accepts. */
function page<T>(items: readonly T[], limit: number, cursor: PiCursor | undefined, scan: string): PiPage<T> {
	let from = 0;
	if (cursor !== undefined) {
		if (cursor.scan !== scan) throw new FakeStorageRequestError(`a cursor of ${String(cursor.scan)} cannot continue ${scan}`);
		from = cursor.from as number;
	}
	const to = Math.min(from + limit, items.length);
	const taken = items.slice(from, to);
	return to === items.length ? { items: taken } : { items: taken, next: { scan, from: to } };
}

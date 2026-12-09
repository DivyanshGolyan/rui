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

export function fired(skipped: PiSkipped): Partial<PiSkipped> {
	return Object.fromEntries(Object.entries(skipped).filter(([, count]) => count > 0));
}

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

export class FakeStorageRequestError extends Error {}

export interface Stop {
	readonly conversationId: number;
	readonly onCall: number;
}

export class FakePiStorage implements PiStorage {
	readonly #entries = new Map<number, PiEntryRecord[]>();
	readonly calls = new Map<number, number>();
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

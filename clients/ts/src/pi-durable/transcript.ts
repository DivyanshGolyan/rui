import type { TranscriptItem, TranscriptPart, TranscriptReply } from "../history-import.ts";
import {
	PI_ENTRY,
	type PiAssistantMessage,
	type PiEntryRecord,
	type PiImageContent,
	type PiMessage,
	type PiSystemMessage,
	type PiTextContent,
	type PiThinkingContent,
	type PiToolCall,
	type PiToolResultMessage,
} from "./storage.ts";

type ImageMime = Extract<TranscriptPart, { kind: "image" }>["media_type"];

const imageTypes = { "image/png": true, "image/jpeg": true, "image/gif": true, "image/webp": true } satisfies Record<ImageMime, true>;

function imageMime(value: string): value is ImageMime {
	return Object.hasOwn(imageTypes, value);
}

/**
 * `customKind`, `displayOnly`, `emptyItem` and `unmatchedResult` each count whole entries.
 * `reasoning`, `call`, `foreignImage` and `contextEdits` count parts or edits, possibly several
 * per entry, even on a skipped entry. Host reasoning drops are reported separately.
 */
export interface PiSkipped {
	/** Source: a custom entry without model messages or a context head. */
	customKind: number;
	/** Source: a built-in entry without model messages or a context head. */
	displayOnly: number;
	/** Source: an entry whose content held nothing the hub can say, such as an assistant entry a
	 * stop left empty, or a user entry whose only part this spoke could not carry. */
	emptyItem: number;
	/** Source: an unconsumed entry containing a result with no matching call. */
	unmatchedResult: number;
	/** Thinking omitted from a summary or lacking a replayable payload for this item's dialect and model. */
	reasoning: number;
	/** Calls omitted from a summary, unnamed calls and duplicate call ids. */
	call: number;
	/** Images omitted from a summary or with an unsupported MIME type. */
	foreignImage: number;
	/** Source: one `EntryRecord.edits` override, which changes what an earlier entry gave the
	 * model. The hub has no member for one. */
	contextEdits: number;
}

export const ENTRY_SKIPS = ["customKind", "displayOnly", "emptyItem", "unmatchedResult"] as const;
export const PART_SKIPS = ["reasoning", "call", "foreignImage", "contextEdits"] as const;
const partitioned: [Exclude<keyof PiSkipped, (typeof ENTRY_SKIPS)[number] | (typeof PART_SKIPS)[number]>] extends [never] ? true : never = true;
void partitioned;

/** Counts for a completed scan of one conversation's visible entries. */
export interface PiScan {
	readonly scanned: number;
	readonly consumed: number;
}

/** A fresh count, every reason at zero. */
export function noneSkipped(): PiSkipped {
	return {
		customKind: 0, displayOnly: 0, emptyItem: 0, unmatchedResult: 0, reasoning: 0, call: 0,
		foreignImage: 0, contextEdits: 0,
	};
}

/** Adds `addition` into `total`, so a run over several conversations reports one count. */
export function addSkipped(total: PiSkipped, addition: PiSkipped): PiSkipped {
	for (const reason of Object.keys(total) as (keyof PiSkipped)[]) total[reason] += addition[reason];
	return total;
}

/** Whether anything was left behind. */
export function anySkipped(skipped: PiSkipped): boolean {
	return Object.values(skipped).some((count) => count > 0);
}

const EXCLUDED_STOP_REASONS = new Set(["aborted", "error", "deferred"]);

const DIALECTS: Readonly<Record<string, string>> = {
	"openai-responses": "openai_responses",
	"azure-openai-responses": "openai_responses",
	"openai-codex-responses": "openai_responses",
	"anthropic-messages": "anthropic_messages",
};

type Call = Extract<TranscriptReply, { kind: "call" }>;

interface Mark {
	readonly entry: number;
	readonly ordinal: number;
}

interface Held {
	entry: number;
	readonly ordinal: number;
	readonly dialect: string;
	readonly model: string;
	readonly replies: TranscriptReply[];
	readonly calls: Map<string, Call>;
	readonly items: TranscriptItem[];
}

/**
 * Translates one conversation's entries, in ascending id order, into its `transcript/1` items.
 * `push` takes each entry and returns the items it completed; `end` returns what the last entry
 * left held. The items of one conversation are the `push` returns in order, then `end`'s.
 */
export class PiTranslator {
	readonly skipped: PiSkipped = noneSkipped();
	#next = 0;
	#consumed = 0;
	#held: Held | undefined;
	#hasUser = false;
	readonly #marks: Mark[] = [];

	/** Entries accepted so far, including each result folded into an assistant item. */
	get consumed(): number {
		return this.#consumed;
	}

	/** Check the translation against the number of visible entries the reader saw. */
	verifyScan(scanned: number): PiScan {
		const skipped = ENTRY_SKIPS.reduce((sum, reason) => sum + this.skipped[reason], 0);
		if (scanned !== this.consumed + skipped) {
			throw new Error(`pi-durable entry mismatch: scanned ${scanned}, consumed ${this.consumed}, skipped ${skipped}`);
		}
		return { scanned, consumed: this.consumed };
	}

	/** The items `entry` completes, which may be none. */
	push(entry: PiEntryRecord): TranscriptItem[] {
		this.skipped.contextEdits += entry.edits?.length ?? 0;
		const { head, model = [] } = entry;
		if (head === undefined && model.length === 0) {
			if (Object.values(PI_ENTRY).some((kind) => kind === entry.kind)) this.skipped.displayOnly += 1;
			else this.skipped.customKind += 1;
			return [];
		}

		const ready: TranscriptItem[] = [];
		const messages = model.filter((message) =>
			message.role !== "assistant" || message.stopReason === undefined || !EXCLUDED_STOP_REASONS.has(message.stopReason));
		if (head !== undefined && this.#hasUser) {
			const held = this.#held;
			if (held && (held.calls.size === 0 || held.entry < head)) this.#flush(ready);
			const first_kept = this.#firstKept(head);
			const summary = summaryOf(messages, this.skipped);
			(this.#held?.items ?? ready).push({ kind: "head", first_kept, ...(summary ? { summary } : {}) });
			this.#next += 1;
			this.#consumed += 1;
			return ready;
		}

		let first = this.#next;
		let skipped: "emptyItem" | "unmatchedResult" | undefined = "emptyItem";
		const take = (item: TranscriptItem) => {
			skipped = undefined;
			this.#next += 1;
			(this.#held?.items ?? ready).push(item);
		};
		for (const message of messages) {
			switch (message.role) {
				case "user": {
					const parts = this.#parts(typeof message.content === "string" ? [{ type: "text", text: message.content }] : message.content);
					if (parts.length === 0) break;
					if (this.#held?.calls.size === 0) this.#flush(ready);
					this.#hasUser = true;
					take({ kind: "user", parts });
					break;
				}
				case "system": {
					const text = instructionsOf(message);
					if (text.length !== 0) take({ kind: "instructions", text });
					break;
				}
				case "assistant": {
					if (this.#held?.calls.size) this.#flush(ready);
					const ordinal = this.#assistant(entry.id, message);
					if (ordinal !== undefined) {
						first = Math.min(first, ordinal);
						skipped = undefined;
					}
					break;
				}
				case "toolResult": {
					if (this.#result(message, ready)) skipped = undefined;
					else if (skipped !== undefined) skipped = "unmatchedResult";
					break;
				}
			}
		}
		if (this.#next !== first) this.#marks.push({ entry: entry.id, ordinal: first });
		if (skipped === undefined) this.#consumed += 1;
		else this.skipped[skipped] += 1;
		return ready;
	}

	/** Release the final assistant and any intervening items, leaving unanswered calls lost. */
	end(): TranscriptItem[] {
		return this.#flush([]);
	}

	#flush(ready: TranscriptItem[]): TranscriptItem[] {
		if (this.#held !== undefined) {
			const { dialect, model, replies, items } = this.#held;
			ready.push({ kind: "assistant", dialect, model, replies });
			for (const item of items) ready.push(item);
			this.#held = undefined;
		}
		return ready;
	}

	#result(message: PiToolResultMessage, ready: TranscriptItem[]): boolean {
		const held = this.#held;
		const call = held?.calls.get(message.toolCallId);
		if (held === undefined || call === undefined) return false;
		call.result = { outcome: message.isError ? "failed" : "succeeded", parts: this.#parts(message.content) };
		held.calls.delete(message.toolCallId);
		if (held.calls.size === 0) this.#flush(ready);
		return true;
	}

	#firstKept(head: number): number {
		let low = 0;
		let high = this.#marks.length;
		while (low < high) {
			const middle = (low + high) >> 1;
			if (this.#marks[middle]!.entry < head) low = middle + 1;
			else high = middle;
		}
		return this.#marks[low]?.ordinal ?? this.#next;
	}

	#assistant(entry: number, message: PiAssistantMessage): number | undefined {
		const dialect = DIALECTS[message.api] ?? message.api;
		const held: Held = this.#held ?? {
			entry, ordinal: this.#next, dialect, model: message.model, replies: [], calls: new Map(), items: [],
		};
		const { calls, replies } = held;
		const before = replies.length;
		for (const block of message.content) {
			if (block.type === "text") {
				if (block.text.length !== 0) replies.push({ kind: "text", text: block.text });
			} else if (block.type === "thinking") {
				const bag = held.dialect === dialect && held.model === message.model ? bagOf(dialect, block) : undefined;
				if (bag === undefined) this.skipped.reasoning += 1;
				else replies.push({ kind: "reasoning", bag });
			} else if (block.type === "toolCall") {
				const call = callOf(block);
				if (call === undefined || calls.has(call.call_id)) {
					this.skipped.call += 1;
					continue;
				}
				calls.set(call.call_id, call);
				replies.push(call);
			}
		}
		if (replies.length === before) return undefined;
		if (!this.#held) this.#next += 1;
		held.entry = entry;
		this.#held = held;
		return held.ordinal;
	}

	#parts(content: readonly (PiTextContent | PiImageContent)[]): TranscriptPart[] {
		const parts: TranscriptPart[] = [];
		for (const block of content) {
			if (block.type === "text") {
				if (block.text.length !== 0) parts.push({ kind: "text", text: block.text });
				continue;
			}
			const media_type = block.mimeType.toLowerCase();
			if (!imageMime(media_type)) {
				this.skipped.foreignImage += 1;
				continue;
			}
			parts.push({ kind: "image", media_type, data: block.data });
		}
		return parts;
	}
}

/** Translates `entries`, in ascending id order, into one conversation's items and what it skipped. */
export function translate(entries: Iterable<PiEntryRecord>): { items: TranscriptItem[]; skipped: PiSkipped; consumed: number } {
	const translator = new PiTranslator();
	const items: TranscriptItem[] = [];
	for (const entry of entries) {
		for (const item of translator.push(entry)) items.push(item);
	}
	for (const item of translator.end()) items.push(item);
	return { items, skipped: translator.skipped, consumed: translator.consumed };
}

function instructionsOf(message: PiSystemMessage): string {
	const parts = typeof message.content === "string" ? [message.content] : message.content.map((block) => block.text);
	for (const section of Object.values(message.sections ?? {})) if (section !== null) parts.push(section);
	return parts.filter((part) => part.length !== 0).join("\n\n");
}

function summaryOf(messages: readonly PiMessage[], skipped: PiSkipped): string {
	const parts: string[] = [];
	for (const message of messages) {
		if (message.role === "system") parts.push(instructionsOf(message));
		else if (typeof message.content === "string") parts.push(message.content);
		else for (const block of message.content) {
			switch (block.type) {
				case "text": parts.push(block.text); break;
				case "image": skipped.foreignImage += 1; break;
				case "thinking": skipped.reasoning += 1; break;
				case "toolCall": skipped.call += 1; break;
			}
		}
	}
	return parts.filter((part) => part.length !== 0).join("\n\n");
}

function bagOf(dialect: string, block: PiThinkingContent): string | undefined {
	const signature = block.thinkingSignature ?? "";
	if (signature.length === 0) return undefined;
	if (dialect === "anthropic_messages") {
		return block.redacted === true
			? JSON.stringify({ type: "redacted_thinking", data: signature })
			: JSON.stringify({ type: "thinking", thinking: block.thinking, signature });
	}
	return signature;
}

function callOf(block: PiToolCall): Call | undefined {
	if (block.id.length === 0 || block.name.length === 0) return undefined;
	return {
		kind: "call", call_id: block.id, name: block.name,
		arguments: JSON.stringify(block.arguments ?? {}),
		result: { outcome: "lost", parts: [] },
	};
}

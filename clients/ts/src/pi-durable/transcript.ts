import type { TranscriptItem, TranscriptPart, TranscriptReply, TranscriptResult } from "../history-import.ts";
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
	type PiUserMessage,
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
	/** Source: an entry of a kind this spoke does not map, such as an app's own `defineEntry` kind. */
	customKind: number;
	/** Source: an entry of a kind this spoke maps whose `model` is absent, so it is display-only
	 * and changed nothing the model saw. */
	displayOnly: number;
	/** Source: an entry whose content held nothing the hub can say, such as an assistant entry a
	 * stop left empty, or a user entry whose only part this spoke could not carry. */
	emptyItem: number;
	/** Source: a `pi.tool-result` entry no held call claimed, by `toolCallId`. */
	unmatchedResult: number;
	/** Source: a thinking block with no payload the hub can carry: no signature to replay, or a
	 * dialect whose reasoning bag this spoke does not build. */
	reasoning: number;
	/** Source: a tool call the hub cannot name, because its id or name is empty. */
	call: number;
	/** Source: an image part with an unsupported MIME type. */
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

const DIALECTS: Readonly<Record<string, string>> = {
	"openai-responses": "openai_responses",
	"azure-openai-responses": "openai_responses",
	"openai-codex-responses": "openai_responses",
	"anthropic-messages": "anthropic_messages",
};

interface Held {
	readonly ordinal: number;
	readonly dialect: string;
	readonly model: string;
	readonly replies: TranscriptReply[];
	readonly outstanding: Map<string, number>;
}

interface Mark {
	readonly entry: number;
	readonly ordinal: number;
}

/**
 * Translates one conversation's entries, in ascending id order, into its `transcript/1` items.
 * `push` takes each entry and returns the items it completed; `end` returns what the last entry
 * left held. The items of one conversation are the `push` returns in order, then `end`'s.
 */
export class PiTranslator {
	readonly skipped: PiSkipped = noneSkipped();
	#next = 0;
	#held: Held | undefined;
	readonly #marks: Mark[] = [];

	/** Entries accepted so far, including each result folded into an assistant item. */
	get consumed(): number {
		return this.#marks.length;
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
		if (entry.edits !== undefined) this.skipped.contextEdits += entry.edits.length;
		if (entry.kind === PI_ENTRY.toolResult) return this.#result(entry);
		const earlier = this.#flush();
		const own = this.#item(entry);
		return own === undefined ? earlier : [...earlier, own];
	}

	/** The item the last entry left held, with every call it never saw a result for lost. */
	end(): TranscriptItem[] {
		return this.#flush();
	}

	#result(entry: PiEntryRecord): TranscriptItem[] {
		const message = single<PiToolResultMessage>(entry, "toolResult");
		if (message === undefined) {
			this.skipped.displayOnly += 1;
			return [];
		}
		const held = this.#held;
		const at = held?.outstanding.get(message.toolCallId);
		if (held === undefined || at === undefined) {
			this.skipped.unmatchedResult += 1;
			return [];
		}
		held.outstanding.delete(message.toolCallId);
		const reply = held.replies[at];
		if (reply !== undefined && reply.kind === "call") held.replies[at] = { ...reply, result: this.#resultOf(message) };
		this.#marks.push({ entry: entry.id, ordinal: held.ordinal });
		return held.outstanding.size === 0 ? this.#flush() : [];
	}

	#resultOf(message: PiToolResultMessage): TranscriptResult {
		return { outcome: message.isError ? "failed" : "succeeded", parts: this.#parts(message.content) };
	}

	#flush(): TranscriptItem[] {
		const held = this.#held;
		if (held === undefined) return [];
		this.#held = undefined;
		return [{ kind: "assistant", dialect: held.dialect, model: held.model, replies: held.replies }];
	}

	#item(entry: PiEntryRecord): TranscriptItem | undefined {
		switch (entry.kind) {
			case PI_ENTRY.user: {
				const message = single<PiUserMessage>(entry, "user");
				if (message === undefined) return this.#noModel();
				const parts = this.#parts(typeof message.content === "string" ? [{ type: "text", text: message.content }] : message.content);
				if (parts.length === 0) return this.#empty();
				return this.#take(entry, { kind: "user", parts });
			}
			case PI_ENTRY.system: {
				const message = single<PiSystemMessage>(entry, "system");
				if (message === undefined) return this.#noModel();
				const text = instructionsOf(message);
				if (text.length === 0) return this.#empty();
				return this.#take(entry, { kind: "instructions", text });
			}
			case PI_ENTRY.assistant: {
				const message = single<PiAssistantMessage>(entry, "assistant");
				if (message === undefined) return this.#noModel();
				return this.#hold(entry, message);
			}
			case PI_ENTRY.reset:
			case PI_ENTRY.compaction: {
				const ordinal = this.#mark(entry.id);
				const summary = summaryOf(entry.model);
				const head = entry.kind === PI_ENTRY.reset ? entry.id : entry.head;
				const first = this.#firstKept(head ?? entry.id, ordinal);
				return summary === undefined ? { kind: "head", first_kept: first } : { kind: "head", first_kept: first, summary };
			}
			default:
				this.skipped.customKind += 1;
				return undefined;
		}
	}

	#firstKept(head: number, own: number): number {
		let low = 0;
		let high = this.#marks.length;
		while (low < high) {
			const middle = (low + high) >> 1;
			if (this.#marks[middle]!.entry < head) low = middle + 1;
			else high = middle;
		}
		return this.#marks[low]?.ordinal ?? own;
	}

	#mark(id: number): number {
		const ordinal = this.#next;
		this.#marks.push({ entry: id, ordinal });
		this.#next += 1;
		return ordinal;
	}

	#take(entry: PiEntryRecord, item: TranscriptItem): TranscriptItem {
		this.#mark(entry.id);
		return item;
	}

	#noModel(): undefined {
		this.skipped.displayOnly += 1;
		return undefined;
	}

	#empty(): undefined {
		this.skipped.emptyItem += 1;
		return undefined;
	}

	#hold(entry: PiEntryRecord, message: PiAssistantMessage): undefined {
		const dialect = DIALECTS[message.api] ?? message.api;
		const replies: TranscriptReply[] = [];
		const outstanding = new Map<string, number>();
		for (const block of message.content) {
			if (block.type === "text") {
				if (block.text.length !== 0) replies.push({ kind: "text", text: block.text });
			} else if (block.type === "thinking") {
				const bag = bagOf(dialect, block);
				if (bag === undefined) this.skipped.reasoning += 1;
				else replies.push({ kind: "reasoning", bag });
			} else if (block.type === "toolCall") {
				const call = callOf(block);
				if (call === undefined) {
					this.skipped.call += 1;
					continue;
				}
				const repeatedCallId = (id: string) => outstanding.has(id) || replies.some((reply) => reply.kind === "call" && reply.call_id === id);
				if (repeatedCallId(call.call_id)) {
					this.skipped.call += 1;
					continue;
				}
				outstanding.set(call.call_id, replies.length);
				replies.push(call);
			}
		}
		if (replies.length === 0) {
			this.#empty();
			return undefined;
		}
		this.#held = { ordinal: this.#mark(entry.id), dialect, model: message.model, replies, outstanding };
		return undefined;
	}

	#parts(content: readonly (PiTextContent | PiImageContent)[]): TranscriptPart[] {
		const parts: TranscriptPart[] = [];
		for (const block of content) {
			if (block.type === "text") {
				if (block.text.length !== 0) parts.push({ kind: "text", text: block.text });
				continue;
			}
			if (!imageMime(block.mimeType)) {
				this.skipped.foreignImage += 1;
				continue;
			}
			parts.push({ kind: "image", media_type: block.mimeType, data: block.data });
		}
		return parts;
	}
}

/** Translates `entries`, in ascending id order, into one conversation's items and what it skipped. */
export function translate(entries: Iterable<PiEntryRecord>): { items: TranscriptItem[]; skipped: PiSkipped; consumed: number } {
	const translator = new PiTranslator();
	const items: TranscriptItem[] = [];
	for (const entry of entries) items.push(...translator.push(entry));
	items.push(...translator.end());
	return { items, skipped: translator.skipped, consumed: translator.consumed };
}

function single<T extends PiMessage>(entry: PiEntryRecord, role: T["role"]): T | undefined {
	const model = entry.model;
	if (model === undefined || model.length !== 1) return undefined;
	const message = model[0]!;
	return message.role === role ? (message as T) : undefined;
}

function instructionsOf(message: PiSystemMessage): string {
	const parts = [textOf(message.content)];
	for (const section of Object.values(message.sections ?? {})) if (section !== null) parts.push(section);
	return parts.filter((part) => part.length !== 0).join("\n\n");
}

function summaryOf(model: readonly PiMessage[] | undefined): string | undefined {
	const message = model?.length === 1 ? model[0]! : undefined;
	if (message === undefined || message.role !== "user") return undefined;
	const text = textOf(message.content);
	return text.length === 0 ? undefined : text;
}

function textOf(content: string | readonly { readonly type: string; readonly text?: string }[]): string {
	if (typeof content === "string") return content;
	return content.filter((block) => block.type === "text").map((block) => block.text ?? "").join("\n\n");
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

function callOf(block: PiToolCall): Extract<TranscriptReply, { kind: "call" }> | undefined {
	if (block.id.length === 0 || block.name.length === 0) return undefined;
	return {
		kind: "call", call_id: block.id, name: block.name,
		arguments: JSON.stringify(block.arguments ?? {}),
		result: { outcome: "lost", parts: [] },
	};
}

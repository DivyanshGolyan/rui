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
	/** Source: a thinking block with no payload the hub can carry: no signature to replay, or a
	 * dialect whose reasoning bag this spoke does not build. */
	reasoning: number;
	/** Source: a tool call the hub cannot name, because its id or name is empty. */
	call: number;
	/** Source: an image part whose `mimeType` is neither `image/png` nor `image/jpeg`, the only
	 * two the hub carries. */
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
	#lastAssistant: number | undefined;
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
		if (head !== undefined) {
			this.#head(head, messages, ready);
		} else {
			const first = this.#next;
			const skipped = this.#messages(entry.id, messages, ready);
			if (this.#next !== first) this.#marks.push({ entry: entry.id, ordinal: first });
			if (skipped !== undefined) {
				this.skipped[skipped] += 1;
				return ready;
			}
		}
		this.#consumed += 1;
		return ready;
	}

	/** Release the final assistant and any intervening items, leaving unanswered calls lost. */
	end(): TranscriptItem[] {
		return this.#flush([]);
	}

	#head(head: number, messages: readonly PiMessage[], ready: TranscriptItem[]): void {
		const precedesAssistant = this.#lastAssistant !== undefined && this.#lastAssistant >= head;
		if (!precedesAssistant) this.#flush(ready);
		const output = this.#held?.items ?? ready;
		const first_kept = this.#firstKept(head);
		const summary = summaryOf(messages);
		output.push(summary === undefined ? { kind: "head", first_kept } : { kind: "head", first_kept, summary });
		this.#next += 1;
		if (summary !== undefined || messages.length === 0) return;

		const retained = this.#held;
		this.#held = undefined;
		this.#messages(undefined, messages, output);
		if (precedesAssistant) {
			this.#flush(output);
			this.#held = retained;
		}
	}

	#messages(entry: number | undefined, messages: readonly PiMessage[], ready: TranscriptItem[]): "emptyItem" | "unmatchedResult" | undefined {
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
					if (parts.length !== 0) take({ kind: "user", parts });
					break;
				}
				case "system": {
					const text = instructionsOf(message);
					if (text.length !== 0) take({ kind: "instructions", text });
					break;
				}
				case "assistant": {
					this.#flush(ready);
					if (entry !== undefined) this.#lastAssistant = entry;
					const item = this.#assistant(message);
					if (item !== undefined) take(item);
					break;
				}
				case "toolResult": {
					if (this.#result(message, ready)) skipped = undefined;
					else if (skipped !== undefined) skipped = "unmatchedResult";
					break;
				}
			}
		}
		return skipped;
	}

	#flush(ready: TranscriptItem[]): TranscriptItem[] {
		if (this.#held !== undefined) {
			for (const item of this.#held.items) ready.push(item);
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

	#assistant(message: PiAssistantMessage): TranscriptItem | undefined {
		const dialect = DIALECTS[message.api] ?? message.api;
		const replies: TranscriptReply[] = [];
		const calls = new Map<string, Call>();
		for (const block of message.content) {
			if (block.type === "text") {
				if (block.text.length !== 0) replies.push({ kind: "text", text: block.text });
			} else if (block.type === "thinking") {
				const bag = bagOf(dialect, block);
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
		if (calls.size !== 0) this.#held = { calls, items: [] };
		return replies.length === 0 ? undefined : { kind: "assistant", dialect, model: message.model, replies };
	}

	#parts(content: readonly (PiTextContent | PiImageContent)[]): TranscriptPart[] {
		const parts: TranscriptPart[] = [];
		for (const block of content) {
			if (block.type === "text") {
				if (block.text.length !== 0) parts.push({ kind: "text", text: block.text });
				continue;
			}
			if (block.mimeType !== "image/png" && block.mimeType !== "image/jpeg") {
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
	for (const entry of entries) {
		for (const item of translator.push(entry)) items.push(item);
	}
	for (const item of translator.end()) items.push(item);
	return { items, skipped: translator.skipped, consumed: translator.consumed };
}

function instructionsOf(message: PiSystemMessage): string {
	const parts = [textOf(message.content)];
	for (const section of Object.values(message.sections ?? {})) if (section !== null) parts.push(section);
	return parts.filter((part) => part.length !== 0).join("\n\n");
}

function summaryOf(model: readonly PiMessage[]): string | undefined {
	const [message] = model;
	if (model.length !== 1 || message?.role !== "user") return undefined;
	if (typeof message.content !== "string" && message.content.some((block) => block.type === "image")) return undefined;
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

function callOf(block: PiToolCall): Call | undefined {
	if (block.id.length === 0 || block.name.length === 0) return undefined;
	return {
		kind: "call", call_id: block.id, name: block.name,
		arguments: JSON.stringify(block.arguments ?? {}),
		result: { outcome: "lost", parts: [] },
	};
}

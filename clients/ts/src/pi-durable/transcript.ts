/**
 * The `pi-durable-storage@1` spoke's translator: pi-durable entries to `transcript/1` items, the
 * hub `src/import_transcript.zig` owns. It is the one owner of the mapping; the reader
 * (`read.ts`) only pages entries into it, and the import (`import.ts`) only sends what it yields.
 *
 * pi-durable records a call and its result as two entries, and the hub's rule is that a call
 * carries its result, so the translator holds an assistant entry until its calls' results arrive.
 * A call still outstanding when the next entry displaces it is what the source lost, which the hub
 * says with outcome `lost`.
 *
 * Nothing is left behind uncounted: every entry, part, call and override the translator cannot say
 * raises its reason in `PiSkipped`.
 */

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

/**
 * Why a translation or an import left something behind, and how often. Each reason names its
 * owner: the **source**, where pi-durable recorded something the hub cannot say, or the **Host**,
 * where the hub says it and `src/server_import.zig` has no Store door for it yet. The Host's
 * reasons stay zero in a plain translation, which yields those items; `importConversation` counts
 * them as it leaves them out.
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
	/** Source: an image part whose `mimeType` is neither `image/png` nor `image/jpeg`, the only
	 * two the hub carries. */
	foreignImage: number;
	/** Source: one `EntryRecord.edits` override, which changes what an earlier entry gave the
	 * model. The hub has no member for one. */
	contextEdits: number;
	/** Host: a `pi.system` entry's instructions (`instructions_unsupported`). */
	instructions: number;
	/** Host: a `pi.reset` or `pi.compaction` context head (`head_unsupported`). */
	head: number;
	/** Host: an image part of a user item or of a call's result (`image_part_unsupported`). */
	imagePart: number;
}

/** A fresh count, every reason at zero. */
export function noneSkipped(): PiSkipped {
	return {
		customKind: 0, displayOnly: 0, emptyItem: 0, unmatchedResult: 0, reasoning: 0, call: 0,
		foreignImage: 0, contextEdits: 0, instructions: 0, head: 0, imagePart: 0,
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

/**
 * The Rui dialect each pi-ai `api` writes its reasoning in (`src/codec_abi.zig` names the two).
 * An api absent here keeps its own name as the dialect: the hub takes any name, and the Host then
 * drops the reasoning as another dialect's and counts it in `droppedReasoning`.
 */
const DIALECTS: Readonly<Record<string, string>> = {
	"openai-responses": "openai_responses",
	"azure-openai-responses": "openai_responses",
	"openai-codex-responses": "openai_responses",
	"anthropic-messages": "anthropic_messages",
};

/** One assistant entry held until its calls' results arrive. */
interface Held {
	readonly ordinal: number;
	readonly dialect: string;
	readonly model: string;
	readonly replies: TranscriptReply[];
	/** `toolCallId` to its index in `replies`, for the results still to come. */
	readonly outstanding: Map<string, number>;
}

/** One emitted item's entry, so a later head resolves to the ordinal that entry reached. */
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
	/** The ordinal the next item takes. Ordinals count items from 0, as the hub's `first_kept` does. */
	#next = 0;
	#held: Held | undefined;
	/** Ascending by `entry`, so a head's first kept item is one binary search. */
	readonly #marks: Mark[] = [];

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

	/** A `pi.tool-result` resolves the held call its `toolCallId` names, and is no item of its own. */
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
		// The entry reached the held item's ordinal, so a head pointing here starts at that item.
		this.#marks.push({ entry: entry.id, ordinal: held.ordinal });
		return held.outstanding.size === 0 ? this.#flush() : [];
	}

	#resultOf(message: PiToolResultMessage): TranscriptResult {
		return { outcome: message.isError ? "failed" : "succeeded", parts: this.#parts(message.content) };
	}

	/** Sends the held assistant item, if any. */
	#flush(): TranscriptItem[] {
		const held = this.#held;
		if (held === undefined) return [];
		this.#held = undefined;
		return [{ kind: "assistant", dialect: held.dialect, model: held.model, replies: held.replies }];
	}

	/** The item `entry` is, or undefined when it is no item of the hub's. Every item but a held
	 * assistant's is returned at once; a held one takes its ordinal here and is sent later. */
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
				// A reset heads itself and a compaction the first entry it kept, so a head's own
				// mark goes in first: it is the ordinal a self-head and a lost head both resolve to.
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

	/** The ordinal of the first item at or after entry `head`; `own` when no item is. */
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

	/** The one owner of an item's ordinal: takes the next one for the item entry `id` reached, and
	 * records it so a later head resolves to it. */
	#mark(id: number): number {
		const ordinal = this.#next;
		this.#marks.push({ entry: id, ordinal });
		this.#next += 1;
		return ordinal;
	}

	/** Takes the next ordinal for `item` and records the entry that reached it. */
	#take(entry: PiEntryRecord, item: TranscriptItem): TranscriptItem {
		this.#mark(entry.id);
		return item;
	}

	/** A kind that needs a model has none, so it is display-only. A reset without one is still a
	 * head, and never reaches here. */
	#noModel(): undefined {
		this.skipped.displayOnly += 1;
		return undefined;
	}

	#empty(): undefined {
		this.skipped.emptyItem += 1;
		return undefined;
	}

	/** Holds the assistant item until the results of its calls arrive. */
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
				// A repeated id would break the hub's `repeated_call_id`, and only the first call
				// of that id could take a result anyway.
				if (outstanding.has(call.call_id) || replies.some((reply) => reply.kind === "call" && reply.call_id === call.call_id)) {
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

	/** The parts the hub carries, with the rest counted. */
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
export function translate(entries: Iterable<PiEntryRecord>): { items: TranscriptItem[]; skipped: PiSkipped } {
	const translator = new PiTranslator();
	const items: TranscriptItem[] = [];
	for (const entry of entries) items.push(...translator.push(entry));
	items.push(...translator.end());
	return { items, skipped: translator.skipped };
}

/** The one model message of `entry`, when it holds exactly that one and it has `role`. */
function single<T extends PiMessage>(entry: PiEntryRecord, role: T["role"]): T | undefined {
	const model = entry.model;
	if (model === undefined || model.length !== 1) return undefined;
	const message = model[0]!;
	return message.role === role ? (message as T) : undefined;
}

/** What one `pi.system` entry added to the prompt: its own instructions, then the sections it
 * declares. A `null` section removes one, and the hub has no member for a removal. */
function instructionsOf(message: PiSystemMessage): string {
	const parts = [textOf(message.content)];
	for (const section of Object.values(message.sections ?? {})) if (section !== null) parts.push(section);
	return parts.filter((part) => part.length !== 0).join("\n\n");
}

/** A reset's handoff text or a compaction's summary, both `[UserMessage]`. */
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

/**
 * The reasoning bag the dialect's codec reads back (`src/codecs/responses.zig`,
 * `src/codecs/messages.zig`), built from what pi-ai stored for the provider to replay:
 * for the Responses family the reasoning item as JSON, for Anthropic Messages the signature or
 * the redacted payload. Undefined when nothing replayable was stored.
 */
function bagOf(dialect: string, block: PiThinkingContent): string | undefined {
	const signature = block.thinkingSignature ?? "";
	// Every dialect replays only what the provider gave back: without it there is nothing to send.
	if (signature.length === 0) return undefined;
	if (dialect === "anthropic_messages") {
		return block.redacted === true
			? JSON.stringify({ type: "redacted_thinking", data: signature })
			: JSON.stringify({ type: "thinking", thinking: block.thinking, signature });
	}
	// Every other dialect, served or not, replays that verbatim.
	return signature;
}

/** A call with its result still to come. The hub needs one, so an outstanding call carries the
 * `lost` result until its `pi.tool-result` entry replaces it. */
function callOf(block: PiToolCall): Extract<TranscriptReply, { kind: "call" }> | undefined {
	if (block.id.length === 0 || block.name.length === 0) return undefined;
	return {
		kind: "call", call_id: block.id, name: block.name,
		arguments: JSON.stringify(block.arguments ?? {}),
		result: { outcome: "lost", parts: [] },
	};
}

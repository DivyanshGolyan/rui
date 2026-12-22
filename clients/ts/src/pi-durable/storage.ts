/**
 * The part of pi-durable's own surface the `pi-durable-storage@1` spoke reads, copied from the
 * published `@earendil-works/pi-durable` type declarations so the spoke needs neither the package
 * nor its dependencies. Every member below keeps pi-durable's own name and shape, and each type's
 * doc names the declaration it mirrors, so a reviewer can diff it against the release.
 *
 * The spoke reads a conversation only through `Storage`'s own methods, never its tables, so it
 * works with any backend that implements them, Drift's MySQL storage included. The methods are
 * declared with method syntax, which TypeScript checks bivariantly, so a real `Storage` whose
 * `context` is chord's `Context` and whose ids are branded numbers satisfies these shapes.
 */

/** The pi-durable release these shapes were copied from. The spoke targets the latest release,
 * which is what Drift upgrades to before its data moves (#2082). */
export const PI_DURABLE_TARGET = "1.8.0";

/** `source.system` of every import this spoke begins (`src/store/domain/history_import.zig`). */
export const PI_DURABLE_SYSTEM = "pi-durable";

/**
 * The entry kinds pi-durable itself defines (`dist/entries.d.ts`). Every other kind is an
 * application's own `defineEntry` kind and can also contribute model messages.
 */
export const PI_ENTRY = {
	/** `UserEntry`: `model` is `[UserMessage]`. */
	user: "pi.user",
	/** `AssistantEntry`: `model` is `[AssistantMessage]`, with any stop reason. */
	assistant: "pi.assistant",
	/** `SystemEntry`: `model` is `[SystemMessage]`, the positional prompt and tool change. */
	system: "pi.system",
	/** `ToolResultEntry`: `model` is `[ToolResultMessage]`, whose content ends with the rendered
	 * diagnostics block, so `data` holds nothing the model saw. */
	toolResult: "pi.tool-result",
	/** `ResetEntry`: always `head: "self"`, with `model` absent or `[UserMessage]` carrying the
	 * handoff text. */
	reset: "pi.reset",
	/** `CompactionEntry`: `model` is `[UserMessage]` with the wrapped summary, `head` the first
	 * entry it kept. */
	compaction: "pi.compaction",
} as const;

/** pi-ai `TextContent`. `textSignature` is the dialect's own text id, which the hub has no member
 * for, so the spoke drops it. */
export interface PiTextContent {
	readonly type: "text";
	readonly text: string;
}

/** pi-ai `ThinkingContent`. `thinkingSignature` is the reasoning payload the provider replays:
 * the OpenAI Responses reasoning item as JSON, or Anthropic's signature or redacted data. */
export interface PiThinkingContent {
	readonly type: "thinking";
	readonly thinking: string;
	readonly thinkingSignature?: string;
	readonly redacted?: boolean;
}

/** pi-ai `ImageContent`. */
export interface PiImageContent {
	readonly type: "image";
	readonly data: string;
	readonly mimeType: string;
}

/** pi-ai `ToolCall`. `arguments` is `{}` when the model's own text was not a JSON object, and
 * `argumentsError` then says so. */
export interface PiToolCall {
	readonly type: "toolCall";
	readonly id: string;
	readonly name: string;
	readonly arguments: Readonly<Record<string, unknown>>;
	readonly argumentsError?: string;
}

/** pi-ai `SystemMessage`. The leading one is the prompt; a later one adds instructions, replaces
 * named `sections` (`null` removes one) and changes the tool set. */
export interface PiSystemMessage {
	readonly role: "system";
	readonly content: string | readonly PiTextContent[];
	readonly sections?: Readonly<Record<string, string | null>>;
}

/** pi-ai `UserMessage`. */
export interface PiUserMessage {
	readonly role: "user";
	readonly content: string | readonly (PiTextContent | PiImageContent)[];
}

/** pi-ai `AssistantMessage`. `api` names the provider dialect that wrote the reasoning payloads. */
export interface PiAssistantMessage {
	readonly role: "assistant";
	readonly stopReason?: string;
	readonly content: readonly (PiTextContent | PiThinkingContent | PiToolCall)[];
	readonly api: string;
	readonly model: string;
}

/** pi-ai `ToolResultMessage`. */
export interface PiToolResultMessage {
	readonly role: "toolResult";
	readonly toolCallId: string;
	readonly toolName: string;
	readonly content: readonly (PiTextContent | PiImageContent)[];
	readonly isError: boolean;
}

/** pi-ai `Message`. */
export type PiMessage = PiSystemMessage | PiUserMessage | PiAssistantMessage | PiToolResultMessage;

/** pi-durable `ContextEdit`: an immutable override of what one earlier visible entry gave the
 * model. The hub has no member for one, so the spoke counts every edit it meets. */
export interface PiContextEdit {
	readonly target: number;
	readonly action: "omit" | "replace";
}

/** pi-durable `EntryRecord`, the immutable transcript event. `model` is what the model saw and is
 * absent for a display or bookkeeping entry; `head` is the first entry of the context this entry
 * starts. */
export interface PiEntryRecord {
	readonly id: number;
	readonly conversationId: number;
	readonly kind: string;
	readonly model?: readonly PiMessage[];
	readonly head?: number;
	readonly edits?: readonly PiContextEdit[];
}

/** pi-durable `ConversationRecord`, narrowed to its id: `scanEntries` is already fork-aware, so
 * the spoke never walks `parent` itself. */
export interface PiConversationRecord {
	readonly id: number;
}

/** pi-durable `Cursor`: backend-owned continuation state a caller only round-trips to the same
 * scan. It carries the scan's order, so a scan given one must not name a different `order`. */
export type PiCursor = Readonly<Record<string, unknown>>;

/** pi-durable `Page`. */
export interface PiPage<T> {
	readonly items: readonly T[];
	readonly next?: PiCursor;
}

/** pi-durable `ConversationQuery`, narrowed to the order the spoke asks for. */
export interface PiConversationQuery {
	readonly order?: "ascending" | "descending";
}

/** pi-durable `EntryQuery`, narrowed to what the spoke asks for. Its `order` defaults to
 * `descending`, so the spoke always names `ascending`. */
export interface PiEntryQuery {
	readonly conversationId: number;
	readonly order?: "ascending" | "descending";
}

/**
 * The three `Storage` reads this spoke needs. Any pi-durable `Storage` has them, so Drift's MySQL
 * storage can be handed over as it is.
 *
 * `findLatestHeadMarker` is not among them: `scanEntries` returns every visible entry, the head
 * markers included, so the spoke reads each head where it stands instead of asking twice.
 */
export interface PiStorage {
	/** Look up one conversation by exact id; `undefined` when it is absent. */
	conversation(id: number, context: unknown): Promise<PiConversationRecord | undefined>;
	/** Scan conversations in `query.order` (default ascending) by id. */
	scanConversations(query: PiConversationQuery, limit: number, cursor: PiCursor | undefined, context: unknown): Promise<PiPage<PiConversationRecord>>;
	/** Scan the conversation's whole visible, fork-aware history in `query.order`. */
	scanEntries(query: PiEntryQuery, limit: number, cursor: PiCursor | undefined, context: unknown): Promise<PiPage<PiEntryRecord>>;
}

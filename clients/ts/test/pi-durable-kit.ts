/**
 * The conformance suite's scripts as the entries a published pi-durable release writes (#3117).
 *
 * One kit is one release. It opens that release's own in-memory `Storage` through that release's own
 * `createSession`, appends each event of a script with that release's own entry kinds (`UserEntry`
 * … `CompactionEntry`, and an application's `defineEntry` kind), and hands the spoke the storage to
 * read. Nothing here states what a record looks like: every id, kind and head is the release's own,
 * and every message is typed against the release's `EntryDraft`, so a release that changes the
 * format fails this suite instead of reaching Drift.
 *
 * The types are the latest release's, from the `@earendil-works/pi-durable` devDependency; an older
 * release is loaded through its own npm alias and read as that same surface, so a release missing
 * part of it fails its own run. `pi-durable-drift.test.ts` is where those published declarations
 * meet the spoke's own copy of them (`src/pi-durable/storage.ts`).
 */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";

import type { Entry, EntryDraft, EntryId, EntryRecord, Storage, TypedEntryDraft } from "@earendil-works/pi-durable";

import { SCRIPTED_MODEL } from "../src/testing.ts";
import type { Script, SourceCall, SourceEvent } from "./conformance.ts";
import { RESPONSES_SIGNATURE } from "./pi-durable-fake.ts";

/** The surface a kit calls of one release: the published package's own module type. */
export type PiRelease = typeof import("@earendil-works/pi-durable");

/** The three reads the spoke makes, as a release declares them. The spoke's own `PiStorage`
 * (`src/pi-durable/storage.ts`) asks for no more, which `pi-durable-drift.test.ts` states. */
export type PiReads = Pick<Storage, "conversation" | "scanConversations" | "scanEntries">;

/** One message of an entry, as a release's own `EntryDraft` declares it (pi-ai's `Message`). */
type PiDraftMessage = NonNullable<EntryDraft["model"]>[number];

/** What an entry's `data` is, as a release declares it: pi-durable's own `JsonValue`. */
type PiJson = NonNullable<EntryRecord["data"]>;

/** One release, loaded: the module a script is written through, and the version it published. */
export interface PiKit {
	/** The specifier the release is installed under: the package itself, or an npm alias of it. */
	readonly specifier: string;
	/** The release's own `version`, as its manifest gives it. */
	readonly version: string;
	readonly release: PiRelease;
}

/** One script, written as one conversation of a storage of its release. */
export interface PiWritten {
	/** The storage the spoke reads, holding the one conversation the script became. */
	readonly storage: PiReads;
	readonly conversationId: number;
	/** Entries the release appended for the script. */
	readonly records: number;
	/** Those whose content another entry's item carries: a tool result the hub folds into the call
	 * it answers. */
	readonly merged: number;
	/** Makes the next read of this storage stop partway, as a crashed reader leaves it. */
	stopOnce(): void;
}

/**
 * pi-durable's own invocation context, which every `Storage` call and every commit takes. A
 * `MemoryStorage` and a plain `Session` read nothing from one, so the kit passes the shape the
 * import passes its storage and the suite needs neither chord nor a telemetry span of its own.
 */
const CONTEXT = { abortSignal: undefined } as unknown as Parameters<PiReads["conversation"]>[1];

/** The ownership of a conversation no task owns. */
const OWNERLESS = { ownership: { kind: "ownerless" } } as const;

/** An application's own `defineEntry` kind, which pi-durable itself does not define. */
const CUSTOM_KIND = "drift.ticket";

/** The pi-ai `api` and provider of the Session's own dialect, whose reasoning the Host replays, and
 * of another provider's, whose reasoning the Host drops and counts. */
const OWN = { api: "openai-responses", provider: "openai" } as const;
const FOREIGN = { api: "anthropic-messages", provider: "anthropic" } as const;

/** A one-pixel PNG: the smallest image a source can have recorded. */
const PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

/** The image part a user turn or a tool result carried, when the script says it did. */
const PIXEL_PART = { type: "image", data: PIXEL_PNG, mimeType: "image/png" } as const;

/** The usage the provider reported for every answer in these histories: none, costed in full. */
const NO_USAGE: Extract<PiDraftMessage, { role: "assistant" }>["usage"] = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };

/** The first message's timestamp; each later one ascends with the entries, so one script's records
 * are the same on every run. */
const EPOCH = 1_700_000_000_000;

/** Loads the release installed under `specifier`, and rejects when it is not installed. */
export async function loadKit(specifier: string): Promise<PiKit> {
	const release = (await import(specifier)) as PiRelease;
	const manifest = createRequire(import.meta.url).resolve(`${specifier}/package.json`);
	const { version } = JSON.parse(readFileSync(manifest, "utf8")) as { version?: unknown };
	if (typeof version !== "string" || version.length === 0) throw new Error(`${specifier} declares no version in ${manifest}`);
	return { specifier, version, release };
}

/**
 * Writes `script` as one conversation of a fresh storage of `kit`'s release, in one commit, and
 * returns the storage the spoke reads it from.
 *
 * The Session stays open: a plain one holds no document and arms no timer, and closing it would
 * close the storage the spoke is about to read.
 */
export async function writeScript(kit: PiKit, script: Script): Promise<PiWritten> {
	const { AssistantEntry, CompactionEntry, MemoryStorage, ResetEntry, ToolResultEntry, UserEntry, createSession, defineEntry } = kit.release;
	const custom = defineEntry(CUSTOM_KIND);
	const storage = new MemoryStorage();
	const session = createSession(storage);
	let records = 0;
	let merged = 0;
	const conversationId = await session.commit(async (tx) => {
		const conversation = await tx.createConversation(OWNERLESS);
		/** The entry each event's first record took, so a compaction's head names what it keeps from. */
		const firstOf = new Map<number, EntryId>();
		const append = async <D extends PiJson>(kind: Entry<D>, draft: TypedEntryDraft<D>): Promise<EntryId> => {
			const { id } = await tx.appendEntry(kind, conversation.id, draft);
			records += 1;
			return id;
		};
		for (const [index, event] of script.entries()) {
			const at = EPOCH + records;
			switch (event.kind) {
				case "ask":
					firstOf.set(index, await append(UserEntry, { model: [asked(event, at)] }));
					break;
				case "answer":
					firstOf.set(index, await append(AssistantEntry, { model: [answered(event, at)] }));
					for (const call of event.calls ?? []) {
						// A call the source lost has no result entry: that is what the crash left.
						if (call.result === undefined) continue;
						await append(ToolResultEntry, { model: [resulted(call, call.result, EPOCH + records)], data: { diagnostics: [] } });
						merged += 1;
					}
					break;
				case "note": {
					// A reset always heads itself; a compaction heads the entry its context keeps from.
					if (event.keeps === undefined) {
						firstOf.set(index, await append(ResetEntry, { head: "self", model: [said(event.summary, at)] }));
						break;
					}
					const head = firstOf.get(event.keeps);
					assert.ok(head !== undefined, `a compaction keeps event ${event.keeps}, which the script writes before it`);
					firstOf.set(index, await append(CompactionEntry, { head, model: [said(event.summary, at)], data: { reason: "threshold" } }));
					break;
				}
				case "custom":
					firstOf.set(index, await append(custom, { model: [said("a ticket note", at)] }));
					break;
			}
		}
		return conversation.id;
	}, CONTEXT);
	const reader = new StoppingReader(storage, records);
	return { storage: reader, conversationId, records, merged, stopOnce: () => reader.stopOnce() };
}

/** What the user sent, with an image part beside its text when the script says so. */
function asked(event: Extract<SourceEvent, { kind: "ask" }>, at: number): Extract<PiDraftMessage, { role: "user" }> {
	if (event.image !== true) return said(event.text, at);
	return { role: "user", content: [{ type: "text", text: event.text }, PIXEL_PART], timestamp: at };
}

/** One user message of plain text: what the user sent, a reset's handoff text, a compaction's
 * summary, or an application entry's own note. */
function said(text: string, at: number): Extract<PiDraftMessage, { role: "user" }> {
	return { role: "user", content: text, timestamp: at };
}

/** What the model produced, as the one assistant message its entry holds. The dialect its reasoning
 * was written in is the api of the model that wrote the answer. */
function answered(event: Extract<SourceEvent, { kind: "answer" }>, at: number): Extract<PiDraftMessage, { role: "assistant" }> {
	const wrote = event.reasoning === "foreign" ? FOREIGN : OWN;
	const calls = event.calls ?? [];
	return {
		role: "assistant", api: wrote.api, provider: wrote.provider, model: SCRIPTED_MODEL, usage: NO_USAGE,
		stopReason: calls.length === 0 ? "stop" : "toolUse", timestamp: at,
		content: [
			// The thinking block a provider sealed: its signature is the only payload the hub replays.
			...(event.reasoning === undefined ? [] : [{ type: "thinking" as const, thinking: "weighing it", thinkingSignature: wrote === OWN ? RESPONSES_SIGNATURE : "sealed" }]),
			...(event.text === undefined ? [] : [{ type: "text" as const, text: event.text }]),
			...calls.map((call) => ({ type: "toolCall" as const, id: call.id, name: call.name, arguments: { path: call.name } })),
		],
	};
}

/** The tool-result message that answers `call`. */
function resulted(call: SourceCall, answer: NonNullable<SourceCall["result"]>, at: number): Extract<PiDraftMessage, { role: "toolResult" }> {
	return {
		role: "toolResult", toolCallId: call.id, toolName: call.name, isError: answer.failed === true, timestamp: at,
		content: answer.image === true ? [{ type: "text", text: answer.text }, PIXEL_PART] : [{ type: "text", text: answer.text }],
	};
}

/**
 * A reader of one release's storage that stops once, as a crashed reader leaves an import: every
 * read is the release's own, and only the stop is this suite's.
 */
class StoppingReader implements PiReads {
	readonly #storage: PiReads;
	/** Entries the conversation holds, and so how many scans read it a page at a time. */
	readonly #records: number;
	/** The `scanEntries` call to fail, counting from 1; undefined when none is armed. */
	#stopAt: number | undefined;
	#scans = 0;

	constructor(storage: PiReads, records: number) {
		this.#storage = storage;
		this.#records = records;
	}

	/** Stops the next read half way through the conversation, so the run that meets it leaves items
	 * landed and the import open: what a reader that crashed leaves for the next run. */
	stopOnce(): void {
		this.#stopAt = this.#scans + Math.max(2, Math.ceil(this.#records / 2));
	}

	conversation(...args: Parameters<PiReads["conversation"]>): ReturnType<PiReads["conversation"]> {
		return this.#storage.conversation(...args);
	}

	scanConversations(...args: Parameters<PiReads["scanConversations"]>): ReturnType<PiReads["scanConversations"]> {
		return this.#storage.scanConversations(...args);
	}

	async scanEntries(...args: Parameters<PiReads["scanEntries"]>): ReturnType<PiReads["scanEntries"]> {
		this.#scans += 1;
		if (this.#scans === this.#stopAt) {
			this.#stopAt = undefined;
			throw new Error(`the storage stopped reading conversation ${String(args[0].conversationId)}`);
		}
		return this.#storage.scanEntries(...args);
	}
}

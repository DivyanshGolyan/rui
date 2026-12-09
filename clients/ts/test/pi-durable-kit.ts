import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";

import type { Entry, EntryDraft, EntryId, EntryRecord, Storage, TypedEntryDraft } from "@earendil-works/pi-durable";

import { SCRIPTED_MODEL } from "../src/testing.ts";
import type { Script, SourceCall, SourceEvent } from "./conformance.ts";
import { RESPONSES_SIGNATURE } from "./pi-durable-fake.ts";

export type PiRelease = typeof import("@earendil-works/pi-durable");

export type PiReads = Pick<Storage, "conversation" | "scanConversations" | "scanEntries">;

type PiDraftMessage = NonNullable<EntryDraft["model"]>[number];

type PiJson = NonNullable<EntryRecord["data"]>;

export interface PiKit {
	readonly specifier: string;
	readonly version: string;
	readonly release: PiRelease;
}

export interface PiWritten {
	readonly storage: PiReads;
	readonly conversationId: number;
	readonly records: number;
	readonly merged: number;
	stopOnce(): void;
}

const CONTEXT = { abortSignal: undefined } as unknown as Parameters<PiReads["conversation"]>[1];

const OWNERLESS = { ownership: { kind: "ownerless" } } as const;

const CUSTOM_KIND = "drift.ticket";

const OWN = { api: "openai-responses", provider: "openai" } as const;
const FOREIGN = { api: "anthropic-messages", provider: "anthropic" } as const;

const PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

const PIXEL_PART = { type: "image", data: PIXEL_PNG, mimeType: "image/png" } as const;

const NO_USAGE: Extract<PiDraftMessage, { role: "assistant" }>["usage"] = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };

const EPOCH = 1_700_000_000_000;

export async function loadKit(specifier: string): Promise<PiKit> {
	const release = (await import(specifier)) as PiRelease;
	const manifest = createRequire(import.meta.url).resolve(`${specifier}/package.json`);
	const { version } = JSON.parse(readFileSync(manifest, "utf8")) as { version?: unknown };
	if (typeof version !== "string" || version.length === 0) throw new Error(`${specifier} declares no version in ${manifest}`);
	return { specifier, version, release };
}

export async function writeScript(kit: PiKit, script: Script): Promise<PiWritten> {
	const { AssistantEntry, CompactionEntry, MemoryStorage, ResetEntry, ToolResultEntry, UserEntry, createSession, defineEntry } = kit.release;
	const custom = defineEntry(CUSTOM_KIND);
	const storage = new MemoryStorage();
	const session = createSession(storage);
	let records = 0;
	let merged = 0;
	const conversationId = await session.commit(async (tx) => {
		const conversation = await tx.createConversation(OWNERLESS);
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
						if (call.result === undefined) continue;
						await append(ToolResultEntry, { model: [resulted(call, call.result, EPOCH + records)], data: { diagnostics: [] } });
						merged += 1;
					}
					break;
				case "note": {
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

function asked(event: Extract<SourceEvent, { kind: "ask" }>, at: number): Extract<PiDraftMessage, { role: "user" }> {
	if (event.image !== true) return said(event.text, at);
	return { role: "user", content: [{ type: "text", text: event.text }, PIXEL_PART], timestamp: at };
}

function said(text: string, at: number): Extract<PiDraftMessage, { role: "user" }> {
	return { role: "user", content: text, timestamp: at };
}

function answered(event: Extract<SourceEvent, { kind: "answer" }>, at: number): Extract<PiDraftMessage, { role: "assistant" }> {
	const wrote = event.reasoning === "foreign" ? FOREIGN : OWN;
	const calls = event.calls ?? [];
	return {
		role: "assistant", api: wrote.api, provider: wrote.provider, model: SCRIPTED_MODEL, usage: NO_USAGE,
		stopReason: calls.length === 0 ? "stop" : "toolUse", timestamp: at,
		content: [
			...(event.reasoning === undefined ? [] : [{ type: "thinking" as const, thinking: "weighing it", thinkingSignature: wrote === OWN ? RESPONSES_SIGNATURE : "sealed" }]),
			...(event.text === undefined ? [] : [{ type: "text" as const, text: event.text }]),
			...calls.map((call) => ({ type: "toolCall" as const, id: call.id, name: call.name, arguments: { path: call.name } })),
		],
	};
}

function resulted(call: SourceCall, answer: NonNullable<SourceCall["result"]>, at: number): Extract<PiDraftMessage, { role: "toolResult" }> {
	return {
		role: "toolResult", toolCallId: call.id, toolName: call.name, isError: answer.failed === true, timestamp: at,
		content: answer.image === true ? [{ type: "text", text: answer.text }, PIXEL_PART] : [{ type: "text", text: answer.text }],
	};
}

class StoppingReader implements PiReads {
	readonly #storage: PiReads;
	readonly #records: number;
	#stopAt: number | undefined;
	#scans = 0;

	constructor(storage: PiReads, records: number) {
		this.#storage = storage;
		this.#records = records;
	}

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

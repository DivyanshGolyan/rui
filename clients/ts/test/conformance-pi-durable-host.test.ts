/**
 * The `pi-durable-storage@1` spoke's conformance run (#3117): every case of the suite
 * (`conformance.ts`), written as pi-durable entries and imported through the spoke's own
 * `importConversation`, against a real Host.
 *
 * The entries are hand-written here, over the fake `Storage` the spoke's other tests share
 * (`pi-durable-fake.ts`), so this run needs neither the pi-durable package nor its dependencies.
 * `PiFixtureKit` is the seam a generator from pi-durable's own test kit plugs into: one kit per
 * published release, each writing the suite's same scripts and naming the version its imports
 * record, and `KIT` says which kit this run uses.
 */

import assert from "node:assert/strict";

import { importConversation, piDurableVersion, type PiImportOptions } from "../src/pi-durable/import.ts";
import {
	PI_DURABLE_SYSTEM,
	PI_ENTRY,
	type PiAssistantMessage,
	type PiEntryRecord,
	type PiImageContent,
	type PiTextContent,
	type PiUserMessage,
} from "../src/pi-durable/storage.ts";
import type { PiSkipped } from "../src/pi-durable/transcript.ts";
import { SCRIPTED_MODEL } from "../src/testing.ts";
import {
	runConformance,
	type ConformanceHost,
	type ConformanceSpoke,
	type Script,
	type SourceCall,
	type SourceEvent,
	type SourceHistory,
	type SpokeImport,
} from "./conformance.ts";
import { assistantEntry, FakePiStorage, RESPONSES_SIGNATURE, resultEntry, userEntry } from "./pi-durable-fake.ts";

/** The one conversation each built history holds: one conversation is one Session. */
const CONVERSATION = 1;

/** The pi-ai `api` of the Session's own dialect, whose reasoning the Host replays, and of another
 * provider's, whose reasoning the Host drops and counts. */
const OWN_API = "openai-responses";
const FOREIGN_API = "anthropic-messages";

/** A one-pixel PNG: the smallest image a source can have recorded. */
const PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";

/** How one pi-durable release's histories are written: the version its imports record, and the
 * entries one of the suite's scripts becomes in a storage of that release. */
interface PiFixtureKit {
	readonly version: string;
	entries(script: Script): PiEntryRecord[];
}

/** The hand-written kit: entries this repository states, for the release the spoke targets. */
const HAND_WRITTEN: PiFixtureKit = { version: piDurableVersion(), entries: handWrittenEntries };

const KIT = HAND_WRITTEN;

/** One script written as pi-durable entries, in the fake `Storage` the spoke reads them from. */
interface PiHistory extends SourceHistory {
	readonly storage: FakePiStorage;
	/** Names the namespace and so the Session this run imports into. */
	readonly run: string;
	readonly version: string;
}

/**
 * `script` as the entries a pi-durable storage would hold, in ascending id order. Each event is one
 * entry, except an answer whose calls the source answered: pi-durable records a call and its result
 * as two entries, so each answered call adds one more.
 */
function handWrittenEntries(script: Script): PiEntryRecord[] {
	const entries: PiEntryRecord[] = [];
	/** The entry each event's first record took, so a compaction's head names what it keeps from. */
	const firstOf = new Map<number, number>();
	for (const [index, event] of script.entries()) {
		const id = entries.length + 1;
		firstOf.set(index, id);
		switch (event.kind) {
			case "ask":
				entries.push(event.image === true ? askedWithImage(id, event.text) : userEntry(id, event.text));
				break;
			case "answer":
				entries.push(assistantEntry(id, answer(event)));
				for (const call of event.calls ?? []) {
					// A call the source lost has no result entry: that is what the crash left.
					if (call.result !== undefined) entries.push(result(entries.length + 1, call, call.result));
				}
				break;
			case "note": {
				const summary: PiUserMessage = { role: "user", content: event.summary };
				// A reset always heads itself; a compaction heads the entry its context keeps from.
				entries.push(event.keeps === undefined
					? { id, conversationId: CONVERSATION, kind: PI_ENTRY.reset, model: [summary] }
					: { id, conversationId: CONVERSATION, kind: PI_ENTRY.compaction, head: firstOf.get(event.keeps) ?? id, model: [summary] });
				break;
			}
			case "custom":
				// An application's own `defineEntry` kind, which pi-durable itself does not define.
				entries.push({ id, conversationId: CONVERSATION, kind: "drift.ticket", model: [{ role: "user", content: "a ticket note" }] });
				break;
		}
	}
	return entries;
}

/** A user entry whose text arrived with an image beside it. */
function askedWithImage(id: number, text: string): PiEntryRecord {
	const content: (PiTextContent | PiImageContent)[] = [{ type: "text", text }, { type: "image", data: PIXEL_PNG, mimeType: "image/png" }];
	return { id, conversationId: CONVERSATION, kind: PI_ENTRY.user, model: [{ role: "user", content } satisfies PiUserMessage] };
}

/** What the model produced, as the one assistant message its entry holds. */
function answer(event: Extract<SourceEvent, { kind: "answer" }>): PiAssistantMessage {
	const content: PiAssistantMessage["content"] = [
		...reasoning(event.reasoning),
		...(event.text === undefined ? [] : [{ type: "text", text: event.text } satisfies PiTextContent]),
		...(event.calls ?? []).map((call) => ({ type: "toolCall", id: call.id, name: call.name, arguments: { path: call.name } }) as const),
	];
	// The dialect the reasoning was written in is the api of the model that wrote the answer.
	return { role: "assistant", api: event.reasoning === "foreign" ? FOREIGN_API : OWN_API, model: SCRIPTED_MODEL, content };
}

/** The thinking block a provider sealed, whose signature is the only payload the hub can replay. */
function reasoning(wrote: "own" | "foreign" | undefined): PiAssistantMessage["content"] {
	if (wrote === undefined) return [];
	return [{ type: "thinking", thinking: "weighing it", thinkingSignature: wrote === "own" ? RESPONSES_SIGNATURE : "sealed" }];
}

/** The tool-result entry that answers `call`. */
function result(id: number, call: SourceCall, answered: NonNullable<SourceCall["result"]>): PiEntryRecord {
	const content: (PiTextContent | PiImageContent)[] = [{ type: "text", text: answered.text }];
	if (answered.image === true) content.push({ type: "image", data: PIXEL_PNG, mimeType: "image/png" });
	return resultEntry(id, { role: "toolResult", toolCallId: call.id, toolName: call.name, content, isError: answered.failed === true });
}

/** Reasons that name a whole entry pi-durable recorded. */
const DROPPED = ["customKind", "displayOnly", "emptyItem", "unmatchedResult", "instructions", "head"] as const;
/** Reasons that name something inside an entry whose item still landed. */
const TRIMMED = ["reasoning", "call", "foreignImage", "contextEdits", "imagePart"] as const;
/** Every reason the spoke counts belongs to exactly one of the two, so a new reason stops this
 * build until this run says which grain it has. */
const partitioned: [Exclude<keyof PiSkipped, (typeof DROPPED)[number] | (typeof TRIMMED)[number]>] extends [never] ? true : never = true;
void partitioned;

/** Only the reasons of `grain` that fired, which is what the suite reconciles. */
function only(skipped: PiSkipped, grain: readonly (keyof PiSkipped)[]): Record<string, number> {
	return Object.fromEntries(grain.filter((reason) => skipped[reason] > 0).map((reason) => [reason, skipped[reason]]));
}

const PI_DURABLE: ConformanceSpoke<PiHistory> = {
	system: PI_DURABLE_SYSTEM,

	build(script: Script, run: string): PiHistory {
		const entries = KIT.entries(script);
		const storage = new FakePiStorage({ [CONVERSATION]: entries });
		return {
			storage, run, version: KIT.version,
			records: entries.length,
			// The hub folds a result into the call it answers, so a result entry carries no item of
			// its own. Every result these kits write answers a call the same conversation made.
			merged: entries.filter((entry) => entry.kind === PI_ENTRY.toolResult).length,
			stopOnce() {
				// One page is one entry, so a stop half way through them leaves items landed and
				// the import open: what a reader that crashed leaves for the next run.
				storage.stop = { conversationId: CONVERSATION, onCall: Math.max(2, Math.ceil(entries.length / 2)) };
			},
		};
	},

	async importInto(host: ConformanceHost, history: PiHistory): Promise<SpokeImport> {
		const options: PiImportOptions = {
			// The run names the namespace, so the two runs of one case import into two Sessions.
			namespace: history.run,
			// A real caller passes chord's `Context`; the fake storage only records what it was given.
			context: { abortSignal: undefined },
			// One entry a scan, so a stopped read stops between two items of one conversation.
			pageSize: 1,
			session: host.session,
			version: history.version,
		};
		const imported = await importConversation(host.rui, history.storage, CONVERSATION, options);
		assert.ok(imported !== undefined, "the fake storage holds the conversation the suite built");
		return {
			session: imported.session,
			sealed: imported.sealed,
			landed: imported.landed,
			sent: imported.sent,
			droppedReasoning: imported.droppedReasoning,
			dropped: only(imported.skipped, DROPPED),
			trimmed: only(imported.skipped, TRIMMED),
		};
	},
};

runConformance(PI_DURABLE);

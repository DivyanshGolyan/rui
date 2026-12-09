import assert from "node:assert/strict";
import { test } from "node:test";

import { AssistantEntry, CompactionEntry, MemoryStorage, ResetEntry, SystemEntry, ToolResultEntry, UserEntry } from "@earendil-works/pi-durable";
import type { EntryRecord, Storage } from "@earendil-works/pi-durable";

import { piDurableVersion } from "../src/pi-durable/import.ts";
import { PI_DURABLE_TARGET, PI_ENTRY, type PiEntryRecord, type PiStorage } from "../src/pi-durable/storage.ts";

function copied(released: Storage, written: EntryRecord): void {
	const storage: PiStorage = released;
	const memory: PiStorage = new MemoryStorage();
	const entry: PiEntryRecord = written;
	void storage;
	void memory;
	void entry;
}
void copied;

test("TS-18 the spoke's copy of pi-durable names the kinds and the release it was copied from", () => {
	assert.deepEqual({ ...PI_ENTRY }, {
		user: UserEntry.kind,
		assistant: AssistantEntry.kind,
		system: SystemEntry.kind,
		toolResult: ToolResultEntry.kind,
		reset: ResetEntry.kind,
		compaction: CompactionEntry.kind,
	});
	assert.equal(piDurableVersion(), `pi-durable-${PI_DURABLE_TARGET}`,
		`the installed @earendil-works/pi-durable is not the release the spoke targets: diff its declarations against src/pi-durable/storage.ts, then move PI_DURABLE_TARGET`);
});

/**
 * The spoke's copy of pi-durable's surface (`src/pi-durable/storage.ts`) against the published
 * declarations it was copied from (#3117). The spoke reads a `Storage` it never imports, so the
 * assignments below are the only place the copy meets the real thing: each one stops the build the
 * moment a release changes a shape the spoke reads, which is what keeps the copy honest.
 *
 * Two assignments cover the whole copy, because the copy is reachable from them: a release's
 * `Storage` carries its query, page and cursor types, and a release's `EntryRecord` carries its
 * messages, content blocks and context edits.
 *
 * This file and the conformance kit are the only ones in `clients/ts` that read pi-durable's
 * declarations, so `tsconfig.pi-durable.json` checks them and `tsconfig.json` leaves them out:
 * pi-durable's own dependencies do not pass this repository's `skipLibCheck: false`, and their
 * errors are not this client's to fix.
 */

import assert from "node:assert/strict";
import { test } from "node:test";

import { AssistantEntry, CompactionEntry, MemoryStorage, ResetEntry, SystemEntry, ToolResultEntry, UserEntry } from "@earendil-works/pi-durable";
import type { EntryRecord, Storage } from "@earendil-works/pi-durable";

import { piDurableVersion } from "../src/pi-durable/import.ts";
import { PI_DURABLE_TARGET, PI_ENTRY, type PiEntryRecord, type PiStorage } from "../src/pi-durable/storage.ts";

/**
 * The copy against the published declarations. Nothing calls this: the assignments are the check,
 * and `npm run check` is where they fail.
 *
 * Every storage the spoke is handed is a `PiStorage`: a release's own `Storage`, which is what Drift
 * hands it, and the in-memory one the conformance kit writes the suite's histories through. Every
 * record it reads is a record a release wrote, `model`, `head` and `edits` included.
 */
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
	// `PI_ENTRY` is the spoke's whole account of the kinds pi-durable defines, so it is compared
	// whole: a release that renames one, or adds one these tests do not write, fails here.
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

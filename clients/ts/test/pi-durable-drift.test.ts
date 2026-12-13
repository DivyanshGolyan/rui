import assert from "node:assert/strict";
import { test } from "node:test";

import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createSession, AssistantEntry, CompactionEntry, MemoryStorage, ResetEntry, SystemEntry, ToolResultEntry, UserEntry } from "@earendil-works/pi-durable";
import type { EntryRecord, Storage } from "@earendil-works/pi-durable";

import { piDurableVersion, readConversation } from "../src/pi-durable/import.ts";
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

test("a fork counts its inherited prefix and its own entries across pages", async () => {
	const storage = new MemoryStorage();
	const owner = { ownership: { kind: "ownerless" } } as const;
	const session = createSession(storage);
	const { parent, first } = await session.commit(async (tx) => {
		const parent = await tx.createConversation(owner);
		const first = await tx.appendEntry(UserEntry, parent.id, { model: [{ role: "user", content: "shared", timestamp: 1 }] });
		await tx.appendEntry(UserEntry, parent.id, { model: [{ role: "user", content: "parent", timestamp: 2 }] });
		return { parent, first };
	}, BACKGROUND_CONTEXT);
	const { id: fork } = await session.commit((tx) => tx.forkConversation(parent.id, first.id, owner), BACKGROUND_CONTEXT);
	await session.commit(async (tx) => {
		await tx.appendEntry(UserEntry, fork, { model: [{ role: "user", content: "child", timestamp: 3 }] });
	}, BACKGROUND_CONTEXT);
	const read = readConversation(storage, fork, {
		namespace: "fork", context: BACKGROUND_CONTEXT, pageSize: 1,
		session: { workspace: "/w", connection: "openai", model: "gpt-6-sol", effort: null, compactAt: 1000, tools: [], permissionMode: "bypass" },
	});
	const items = [];
	for await (const item of read.items) items.push(item);
	assert.deepEqual(items, ["shared", "child"].map((text) => ({ kind: "user", parts: [{ kind: "text", text }] })));
	assert.deepEqual(read.scan, { scanned: 2, consumed: 2 });
});

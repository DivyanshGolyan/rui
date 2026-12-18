import assert from "node:assert/strict";
import { test } from "node:test";

import { Session } from "../src/sessions.ts";
import { activityPage, gatedPages } from "./scripted-line.ts";

const ROOT = "r00t00";
const CHILD = "ch1ld1";

function ending(position: string, session: string, turn: string): ReturnType<typeof activityPage>["items"][number] {
	return {
		position, ordinal: "0", at: position,
		value: { turn_ended: { timer_source: null, chatgpt: false, diagnostic: null, session, turn, operation: turn, ending: "done", code: "done", content: null, report: null } },
	};
}

test("following a tree delivers descendant and root work across empty commit pages", { timeout: 5000 }, async (t) => {
	const approval = {
		position: "3", ordinal: "0", at: "3",
		value: { approval_requested: { session: CHILD, action: "2", operation: "2", call_ordinal: "0", description: "Fetch page", tool: "fetch_page", server: "docs" } },
	};
	const cases = [
		{ name: "forwarded approval after the root ends", updates: [
			{ row: approval, expected: { kind: "approval_requested", session: CHILD } },
		] },
		{ name: "child ending before the owed root Turn", updates: [
			{ row: ending("3", CHILD, "2"), expected: { kind: "turn_ended", session: CHILD, turn: "2" } },
			{ row: ending("5", ROOT, "3"), expected: { kind: "turn_ended", session: ROOT, turn: "3" } },
		] },
	];
	for (const { name, updates } of cases) await t.test(name, async (caseTest) => {
		const controller = new AbortController();
		const line = gatedPages(caseTest.signal);
		const watch = new Session(line.link, ROOT).watch({ signal: controller.signal });
		try {
			const first = watch.next();
			line.changed(ROOT);
			(await line.nextPage()).reply(activityPage("1", [ending("1", ROOT, "1")]));
			const rootEnding = (await first).value;
			assert.equal(rootEnding?.kind, "turn_ended");
			assert.equal(rootEnding.turn, "1");
			let position = 1;
			for (const { row, expected } of updates) {
				const pending = watch.next();
				line.changed(ROOT);
				const empty = await line.nextPage();
				assert.equal(empty.body.session, ROOT);
				assert.equal(empty.body.position, String(position));
				line.changed(ROOT);
				empty.reply(activityPage(String(++position), []));
				const committed = await line.nextPage();
				assert.equal(committed.body.position, String(position));
				committed.reply(activityPage(String(++position), [row]));
				const value = (await pending).value;
				assert.equal(value?.kind, expected.kind);
				if (value?.kind === "turn_ended" || value?.kind === "approval_requested") assert.equal(value.sessionId, expected.session);
				if ("turn" in expected) {
					assert.equal(value?.kind, "turn_ended");
					assert.equal(value.turn, expected.turn);
				}
			}
			assert.equal(line.reads.length, 1 + updates.length * 2);
		} finally {
			controller.abort();
			await watch.return(undefined);
		}
	});
});

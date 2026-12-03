import assert from "node:assert/strict";
import { test } from "node:test";

import { encodeCursor, type WatchOptions } from "../src/feed.ts";
import { RuiRequestError, RuiUnavailableError } from "../src/errors.ts";
import { Session } from "../src/sessions.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { activityPage, gatedPages, nextKeys } from "./scripted-line.ts";

const SESSION = "k7m2qx";
const OTHER = "09azvw";
const done = { done: true, value: undefined };

function keys(first: number, last: number): string[] {
	return Array.from({ length: last - first + 1 }, (_, index) => String(first + index));
}

function stops(first: number, last: number): ReturnType<typeof activityPage>["items"] {
	return keys(first, last).map((position) => ({
		position, ordinal: "0", at: "1", value: { stop: { key: position, turn: null, cutoff: "1", completion: "completed" } },
	}));
}

test("TS-14 a watched cursor delivers each row once across pages and nudges", { timeout: 5_000 }, async (t) => {
	for (const entry of ["watch", "listActivity"] as const) await t.test(entry, async (caseTest) => {
		const line = gatedPages(caseTest.signal);
		const session = new Session(line.link, SESSION);
		const controller = new AbortController();
		const watch = entry === "watch" ? session.watch({ signal: controller.signal }) : session.listActivity({ follow: true, signal: controller.signal });
		try {
			const catchUp = nextKeys(watch, 20);
			line.changed(SESSION);
			const initial = await line.nextPage();
			assert.equal(initial.body.position, "0");
			initial.reply(activityPage("20", stops(1, 16), { more: true }));
			const continuation = await line.nextPage();
			assert.deepEqual([continuation.body.position, continuation.body.ordinal, continuation.body.since], ["16", "0", undefined]);
			continuation.reply(activityPage("20", stops(17, 20)));
			assert.deepEqual(await catchUp, keys(1, 20));

			const next = nextKeys(watch, 2);
			line.changed(SESSION);
			const unchanged = await line.nextPage();
			assert.deepEqual([unchanged.body.position, unchanged.body.ordinal, unchanged.body.since], ["20", null, "t20"]);
			line.resync();
			assert.equal(line.reads.length, 3, "the in-flight read keeps ownership until it replies");
			unchanged.reply({ version: WIRE_VERSION, type: "activity_page", delta: "not_modified", since: "t20-new" });
			const afterResync = await line.nextPage();
			assert.deepEqual([afterResync.body.position, afterResync.body.ordinal, afterResync.body.since], ["20", null, "t20-new"]);
			afterResync.reply(activityPage("22", stops(21, 22)));
			assert.deepEqual(await next, keys(21, 22));
		} finally {
			controller.abort();
			await watch.return(undefined);
		}
	});
});

test("TS-14 a caught-up watch only reads when nudged, even while awaiting its next page", { timeout: 5_000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
	const line = gatedPages(t.signal);
	const watcher = line.follows.join(SESSION, { position: "0", ordinal: null, since: null }, ["stop"]);
	try {
		line.changed(SESSION);
		const initial = activityPage("1", stops(1, 1));
		(await line.nextPage()).reply(initial);
		assert.deepEqual(await watcher.take(), initial);
		t.mock.timers.tick(60_000);
		assert.equal(line.reads.length, 1, "a caught-up watch does not poll");
		const pending = watcher.take();
		t.mock.timers.tick(60_000);
		assert.equal(line.reads.length, 1, "waiting for the next page does not poll");
		line.changed(SESSION);
		const next = await line.nextPage();
		assert.deepEqual([next.body.position, next.body.since], ["1", "t1"]);
		const update = activityPage("2", stops(2, 2));
		next.reply(update);
		assert.deepEqual(await pending, update);
	} finally {
		line.follows.leave(watcher);
	}
});

test("TS-14 a departing watch releases its subscription while waiting or yielding", { timeout: 5_000 }, async (t) => {
	for (const state of ["waiting on a page", "caught up and waiting", "paused after a row", "returned after a row"] as const) await t.test(state, async (caseTest) => {
		const line = gatedPages(caseTest.signal);
		const controller = new AbortController();
		const watch = new Session(line.link, SESSION).watch({ signal: controller.signal });
		try {
			const first = watch.next();
			line.changed(SESSION);
			const request = await line.nextPage();
			if (state === "waiting on a page") {
				controller.abort();
				assert.deepEqual(line.lines, [[SESSION], []]);
				assert.equal(request.signal?.aborted, true);
				assert.deepEqual(await first, done);
				request.reply(activityPage("2", stops(1, 2)));
			} else {
				const caughtUp = state === "caught up and waiting";
				request.reply(caughtUp ? activityPage("1", stops(1, 1)) : activityPage("2", stops(1, 2)));
				assert.equal((await first).value?.position, "1");
				const pending = caughtUp ? watch.next() : undefined;
				if (state === "returned after a row") assert.deepEqual(await watch.return(undefined), done);
				else controller.abort();
				assert.deepEqual(line.lines, [[SESSION], []]);
				assert.deepEqual(await (pending ?? watch.next()), done);
				assert.equal(line.reads.length, 1);
			}
		} finally {
			controller.abort();
			await watch.return(undefined);
		}
	});
});

test("TS-14 a shared page stays open for its remaining watchers", { timeout: 5_000 }, async (t) => {
	for (const finish of ["reply", "last abort"] as const) await t.test(finish, async (caseTest) => {
		const line = gatedPages(caseTest.signal);
		const session = new Session(line.link, SESSION);
		const left = new AbortController();
		const right = new AbortController();
		try {
			const departing = session.watch({ signal: left.signal }).next();
			line.changed(SESSION);
			const shared = await line.nextPage();
			const peer = session.watch({ signal: right.signal });
			const pending = peer.next();
			left.abort();
			assert.deepEqual(await departing, done);
			assert.deepEqual(line.lines, [[SESSION]]);
			assert.equal(shared.signal?.aborted, false);
			assert.equal(line.reads.length, 1);
			if (finish === "reply") {
				shared.reply(activityPage("1", stops(1, 1)));
				assert.equal((await pending).value?.position, "1");
				await peer.return(undefined);
			} else {
				right.abort();
				assert.equal(shared.signal?.aborted, true);
				assert.deepEqual(await pending, done);
				shared.reply(activityPage("1", stops(1, 1)));
			}
			assert.deepEqual(line.lines, [[SESSION], []]);
		} finally {
			left.abort();
			right.abort();
		}
	});
});

test("TS-14 a failed client ends every watched Session with its error and releases the line", { timeout: 5_000 }, async (t) => {
	const line = gatedPages(t.signal);
	const old = new Session(line.link, SESSION).watch();
	const first = old.next();
	line.changed(SESSION);
	(await line.nextPage()).reply(activityPage("2", stops(1, 2)));
	assert.equal((await first).value?.position, "1");

	const failure = new RuiUnavailableError("the Rui client is closed");
	const waiting = new Session(line.link, OTHER).watch();
	const failed = assert.rejects(waiting.next(), (error) => error === failure);
	line.changed(OTHER);
	const oldPage = await line.nextPage();
	assert.deepEqual(line.lines, [[SESSION], [SESSION, OTHER]]);
	line.follows.fail(failure);
	assert.deepEqual(line.lines.at(-1), []);
	assert.equal(oldPage.signal?.reason, failure);
	await failed;
	oldPage.reply(activityPage("1", stops(1, 1)));

	const controller = new AbortController();
	const fresh = new Session(line.link, SESSION).watch({ signal: controller.signal });
	try {
		const pending = nextKeys(fresh, 1);
		line.changed(SESSION);
		const freshPage = await line.nextPage();
		await assert.rejects(old.next(), (error) => error === failure);
		assert.deepEqual(line.lines.at(-1), [SESSION], "the old iterator does not unsubscribe its replacement");
		freshPage.reply(activityPage("1", stops(1, 1)));
		assert.deepEqual(await pending, ["1"]);
	} finally {
		controller.abort();
		await fresh.return(undefined);
	}
});

test("TS-14 a Session id outside the Host's grammar is refused before the line opens", { timeout: 5_000 }, async (t) => {
	const line = gatedPages(t.signal);
	await assert.rejects(new Session(line.link, "not-an-id").watch().next(), RangeError);
	assert.deepEqual(line.lines, []);
});

test("TS-14 a page refusal reaches only the enrolled requests in its Session and nudge generation", { timeout: 5_000 }, async (t) => {
	const cases = [
		{ name: "different cursor", session: SESSION, options: { kinds: ["stop"], after: encodeCursor("4", "0") } },
		{ name: "different kinds", session: SESSION, options: { kinds: ["user", "stop"] } },
		{ name: "new nudge generation", session: SESSION, options: { kinds: ["stop"] } },
		{ name: "different Session", session: OTHER, options: { kinds: ["stop"] } },
	] satisfies { name: string; session: string; options: WatchOptions }[];
	for (const config of cases) await t.test(config.name, async (caseTest) => {
		const line = gatedPages(caseTest.signal);
		const controller = new AbortController();
		const refusal = config.session === OTHER ? new RuiUnavailableError("the page read failed") : new RuiRequestError("activity_unavailable", "InvalidCursor");
		const session = new Session(line.link, SESSION);
		const denied = () => assert.rejects(session.watch({ kinds: ["stop"], signal: controller.signal }).next(), (error) => error === refusal);
		const first = denied();
		line.changed(SESSION);
		const firstPage = await line.nextPage();
		const peer = denied();
		if (config.name === "new nudge generation") line.changed(SESSION);
		const healthy = new Session(line.link, config.session).watch({ ...config.options, signal: controller.signal });
		try {
			const pending = Promise.allSettled([nextKeys(healthy, 1)]);
			if (config.session === OTHER) {
				line.changed(OTHER);
				const parallel = await line.nextPage();
				assert.equal(parallel.body.session, OTHER);
				parallel.reply(activityPage("5", stops(5, 5)));
				assert.deepEqual(await pending, [{ status: "fulfilled", value: ["5"] }]);
			}
			firstPage.refuse(refusal);
			await Promise.all([first, peer]);
			assert.deepEqual(line.lines.at(-1), [config.session]);
			if (config.session === SESSION) {
				const next = await line.nextPage();
				assert.deepEqual([next.body.session, next.body.position, next.body.kinds], [SESSION, config.options.after ? "4" : "0", config.options.kinds]);
				next.reply(activityPage("5", stops(5, 5)));
				assert.deepEqual(await pending, [{ status: "fulfilled", value: ["5"] }]);
			}
		} finally {
			controller.abort();
			await healthy.return(undefined);
		}
	});
});

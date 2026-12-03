import assert from "node:assert/strict";
import { test } from "node:test";

import { RuiRequestError, type Rui, type Session } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { nextKeys } from "./scripted-line.ts";
import { emptyPage, failureOf, info, openScriptedLine, type Step } from "./scripted-host.ts";

const SESSION = "k7m2qx";

function pageOf(rows: [number, string][]): string {
	const last = rows.at(-1)?.[0] ?? 0;
	return JSON.stringify({
		version: WIRE_VERSION, type: "activity_page", delta: "full", since: `t${last}`,
		items: rows.map(([position, key]) => ({ position: String(position), ordinal: "0", at: "1", value: { stop: { key, turn: null, cutoff: "1", completion: "completed" } } })),
		more: false, end: String(last), aggregates: { as_of: String(last), call_activity: { total: "0", entries: [] }, queued: { count: "0" } },
		work: { actions: { stop: false, interrupt: null, decide: null }, state: { kind: "working", since: "1" } },
	});
}

async function keysWithin(watch: AsyncIterator<unknown>, count: number, what: string, ms = 3000): Promise<string[]> {
	let timer: NodeJS.Timeout | undefined;
	const deadline = new Promise<never>((_, reject) => {
		timer = setTimeout(() => reject(new Error(`${what}: no rows within ${ms} ms`)), ms);
	});
	try {
		return await Promise.race([nextKeys(watch, count), deadline]);
	} finally {
		clearTimeout(timer);
	}
}

async function releaseAndRead(rui: Rui, watch: AsyncIterator<unknown>, count: number, what: string, ms = 3000): Promise<string[]> {
	const pulse = setInterval(() => {
		if (rui.pid !== undefined) try { process.kill(rui.pid, "SIGUSR1"); } catch { /* the Host is restarting */ }
	}, 50);
	try {
		return await keysWithin(watch, count, what, ms);
	} finally {
		clearInterval(pulse);
	}
}

test("TS-14 the line's frames drive the reads of the watchers", { timeout: 60_000 }, async (t) => {
	await t.test("changed after a new page appears gives exactly the new rows, in order", async () => {
		const { rui, close } = await openScriptedLine(
			[[{ wait: true }, { type: "changed", session: SESSION }]],
			[{ kind: "reply", status: 200, body: emptyPage }, { kind: "reply", status: 200, body: pageOf([[1, "a1"], [2, "a2"]]) }],
		);
		const controller = new AbortController();
		try {
			const watch = rui.getSession(SESSION).watch({ signal: controller.signal });
			assert.deepEqual(await releaseAndRead(rui, watch, 2, "changed"), ["a1", "a2"]);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("resync re-reads every cursor and gives the rows it finds", async () => {
		const { rui, close } = await openScriptedLine(
			[[{ wait: true }, { type: "resync" }]],
			[{ kind: "reply", status: 200, body: emptyPage }, { kind: "reply", status: 200, body: pageOf([[1, "r1"]]) }],
		);
		const controller = new AbortController();
		try {
			const watch = rui.getSession(SESSION).watch({ signal: controller.signal });
			assert.deepEqual(await releaseAndRead(rui, watch, 1, "resync"), ["r1"]);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("a dropped line reconnects, re-watches and catches up from the cursor", async () => {
		const { rui, close } = await openScriptedLine(
			[[{ wait: true }, { drop: true }]],
			[{ kind: "reply", status: 200, body: pageOf([[1, "c1"]]) }, { kind: "reply", status: 200, body: pageOf([[2, "d2"]]) }],
		);
		const controller = new AbortController();
		try {
			const watch = rui.getSession(SESSION).watch({ signal: controller.signal });
			assert.deepEqual(await keysWithin(watch, 1, "catch-up"), ["c1"], "the first line delivers its catch-up");
			assert.deepEqual(await releaseAndRead(rui, watch, 1, "reconnect"), ["d2"]);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("failed host_stopping, then the line closes, then the client reconnects to the restarted Host", async () => {
		const { rui, close } = await openScriptedLine(
			[[{ wait: true }, { type: "failed", code: "host_stopping" }, { exit: true }], []],
			[{ kind: "reply", status: 200, body: pageOf([[1, "h1"]]) }],
			[{ kind: "reply", status: 200, body: pageOf([[2, "h2"]]) }],
		);
		const controller = new AbortController();
		try {
			const watch = rui.getSession(SESSION).watch({ signal: controller.signal });
			assert.deepEqual(await keysWithin(watch, 1, "catch-up"), ["h1"], "the first Host's catch-up");
			const before = rui.pid;
			assert.deepEqual(await releaseAndRead(rui, watch, 1, "restart", 10_000), ["h2"]);
			assert.notEqual(rui.pid, before, "the rows come from the restarted Host");
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("a line refused with 503 line_capacity_exhausted ends its watchers with RuiRequestError, and later calls still succeed", async () => {
		const busy = JSON.stringify({ version: WIRE_VERSION, type: "busy", code: "line_capacity_exhausted" });
		const { rui, close } = await openScriptedLine([[{ refuse: { status: 503, body: busy } }]], []);
		const controller = new AbortController();
		try {
			const watch = rui.getSession(SESSION).watch({ signal: controller.signal });
			const failure = await failureOf(watch.next());
			assert.ok(failure instanceof RuiRequestError, `expected RuiRequestError, got ${String(failure)}`);
			assert.equal(failure.code, "line_capacity_exhausted");
			assert.ok(Buffer.isBuffer(await info(rui)), "a later call still reaches the Host");
		} finally {
			controller.abort();
			await close();
		}
	});
});

test("TS-14 abort completes Activity iteration and closes held sockets", { timeout: 30_000 }, async (t) => {
	const reply = (body: string): Step => ({ kind: "reply", status: 200, body });
	const hold: Step = { kind: "hold", status: 200, body: "pending", partial: true, receipt: "activity" };
	const value = { bytes: "2", sha256: "f".repeat(64) };
	const text = { type: "text", ...value };
	const parts = { type: "parts", ...value, owner: { message: "1" } };
	const page = (content: typeof text | typeof parts) => JSON.stringify({
		...JSON.parse(pageOf([[1, "unused"]])),
		items: [{ position: "1", ordinal: "0", at: "1", value: { user: { content } } }],
	});
	const manifest = JSON.stringify({ value: parts, parts: [{ type: "text", ordinal: "0", ...value }] });
	const watch = (session: Session, signal: AbortSignal) => session.watch({ signal });
	const list = (session: Session, signal: AbortSignal) => session.listActivity({ signal });
	const search = (session: Session, signal: AbortSignal) => session.searchActivity("hello", { signal });
	const cases = [
		{ name: "watch page", open: watch, steps: [hold] },
		{ name: "watch inline text", open: watch, steps: [reply(page(text)), hold] },
		{ name: "watch parts manifest", open: watch, steps: [reply(page(parts)), hold] },
		{ name: "watch text part", open: watch, steps: [reply(page(parts)), reply(manifest), hold] },
		{ name: "finite Activity page", open: list, steps: [hold] },
		{ name: "finite Activity text", open: list, steps: [reply(page(text)), hold] },
		{ name: "finite Activity search", open: search, steps: [hold] },
	];
	for (const { name, open, steps } of cases) await t.test(name, async (caseTest) => {
		const { rui, close, receipt } = await openScriptedLine([[]], steps);
		const controller = new AbortController();
		try {
			const iterator = open(rui.getSession(SESSION), controller.signal);
			const parked = failureOf(iterator.next().then((next) => assert.deepEqual(next, { done: true, value: undefined })));
			await receipt("activity", "held", AbortSignal.any([caseTest.signal, AbortSignal.timeout(3_000)]));
			controller.abort();
			await assert.doesNotReject(receipt("activity", "closed", AbortSignal.any([caseTest.signal, AbortSignal.timeout(1_000)])),
				"aborting must close the held Activity socket");
			assert.equal(await parked, undefined);
			assert.ok(Buffer.isBuffer(await info(rui)));
		} finally {
			controller.abort();
			await close();
		}
	});
});

test("TS-14 a Host page refusal leaves healthy watches of the same Session running", { timeout: 5_000 }, async () => {
	const refusal = JSON.stringify({ version: WIRE_VERSION, type: "activity_unavailable", code: "InvalidCursor" });
	const { rui, close } = await openScriptedLine([[]], [
		{ kind: "reply", status: 409, body: refusal },
		{ kind: "reply", status: 200, body: pageOf([[1, "healthy"]]) },
	]);
	const controller = new AbortController();
	try {
		const session = rui.getSession(SESSION);
		const refused = failureOf(session.watch({ kinds: [], signal: controller.signal }).next());
		const healthy = Promise.allSettled([nextKeys(session.watch({ signal: controller.signal }), 1)]);
		const error = await refused;
		assert.ok(error instanceof RuiRequestError);
		assert.equal(error.code, "InvalidCursor");
		assert.deepEqual(await healthy, [{ status: "fulfilled", value: ["healthy"] }]);
	} finally {
		controller.abort();
		await close();
	}
});

test("TS-14 a held line upgrade belongs to the currently watched Sessions", { timeout: 15_000 }, async (t) => {
	const plans = [{ kind: "reply", status: 200, body: pageOf([[1, "live"]]) }] satisfies Step[];
	for (const peerRemains of [false, true]) await t.test(peerRemains ? "still watched" : "last watcher leaves", async (caseTest) => {
		const { rui, close, receipt } = await openScriptedLine([[{ holdUpgrade: true }]], plans);
		const first = new AbortController();
		const second = new AbortController();
		const deadline = () => AbortSignal.any([caseTest.signal, AbortSignal.timeout(3_000)]);
		const remainingSession = peerRemains ? "09azvw" : SESSION;
		const nextRows = () => nextKeys(rui.getSession(remainingSession).watch({ signal: AbortSignal.any([second.signal, deadline()]) }), 1);
		try {
			const pending = rui.getSession(SESSION).watch({ signal: first.signal }).next();
			await receipt("upgrade", "held", deadline());
			const survivor = peerRemains ? nextRows() : undefined;
			first.abort();
			const rows = Promise.allSettled([survivor ?? nextRows()]);
			assert.deepEqual(await pending, { done: true, value: undefined });
			if (peerRemains) {
				assert.ok(rui.pid);
				process.kill(rui.pid, "SIGUSR1");
				await receipt("upgrade", "accepted", deadline());
			}
			assert.deepEqual(await rows, [{ status: "fulfilled", value: ["live"] }],
				peerRemains ? "the existing upgrade must deliver to the surviving watcher" : "the withdrawn socket must close before the replacement can deliver");
		} finally {
			first.abort();
			second.abort();
			await close();
		}
	});
});

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test, type TestContext } from "node:test";

import { RuiRequestError, RuiStoreFailedError, RuiWaitTimeoutError } from "../src/errors.ts";
import { readToolsStatus, reloadTools, type Link } from "../src/sessions.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";

function mockClock(t: TestContext) {
	t.mock.timers.enable({ apis: ["setTimeout"] });
	const clock = { wall: 0, elapsed: 0 };
	t.mock.method(Date, "now", () => clock.wall);
	t.mock.method(performance, "now", () => clock.elapsed);
	return clock;
}

async function advance(t: TestContext, ms: number): Promise<void> {
	for (let elapsed = 0; elapsed < ms; elapsed += 250) {
		await new Promise((resolve) => setImmediate(resolve));
		t.mock.timers.tick(250);
	}
	await new Promise((resolve) => setImmediate(resolve));
}

type Asks = components["schemas"]["ToolsReloadReply"]["asked"];
type Row = components["schemas"]["ToolsStatusReply"]["servers"][number];
type Status = Row[] | "busy";
type Poll = Status | ((signal?: AbortSignal) => Status | Promise<Status>);

const fixture: {
	instance: string;
	asked: Asks;
	first: Row[];
	later: Row[];
	complete: { server: string; outcome: string; tools: number; left_out: number }[];
	partial: { server: string; outcome: string }[];
} = JSON.parse(readFileSync(new URL("../../../src/testing/fixtures/mcp-reload.json", import.meta.url), "utf8"));
const HOST = fixture.instance;
const RESTARTED_HOST = "22".repeat(16);
const expected = fixture.complete.map(({ left_out, ...row }) => ({ ...row, leftOut: left_out }));
const pending = fixture.partial.filter((row) => row.outcome === "unresolved").map((row) => row.server);

function timedOut(error: unknown): boolean {
	assert.ok(error instanceof RuiWaitTimeoutError);
	assert.equal(error.code, "wait_timed_out");
	assert.equal(error.message, `MCP tool lists still pending after 60 seconds: ${pending.join(", ")}`);
	return true;
}

function fakeLink(asked: Asks, statuses: Poll[], reloadInstance = HOST, statusInstance = HOST) {
	const bodies: { path: string; body: unknown }[] = [];
	let polls = 0;
	const link: Link = {
		exchange: async (path, build, _environment, _limits, signal) => {
			const body = JSON.parse(build('store"\n'));
			bodies.push({ path, body });
			if (path === "/v1/control/tools-reload") {
				return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "tools_reload_reply", instance: reloadInstance, asked }));
			}
			assert.equal(path, "/v1/tools-status");
			const status = statuses[Math.min(polls, statuses.length - 1)];
			polls += 1;
			const next = typeof status === "function" ? await status(signal) : status;
			if (next === "busy") throw new RuiRequestError("busy", "ordinary_capacity_exhausted");
			return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "tools_status", instance: statusInstance, servers: next }));
		},
	};
	return { link, bodies, polls: () => polls };
}

test("tools_status rows carry each stream's listen state, and reloadTools reads them with the list outcome", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const landed: Row[] = [
		{ server: "docs", state: "idle", last: "listed", finished: "1", tools: "3", left_out: "0", listen: "open" },
		{ server: "notes", state: "idle", last: "listed", finished: "1", tools: "1", left_out: "0", listen: "unsupported" },
		{ server: "wiki", state: "idle", last: "listed", finished: "1", tools: "1", left_out: "0", listen: "off" },
	];
	const { link } = fakeLink([{ server: "docs", generation: "1" }], [landed]);
	const result = reloadTools(link);
	await advance(t, 500);
	assert.deepEqual(await result, [{ server: "docs", outcome: "listed", tools: 3, leftOut: 0 }]);
	const status = await readToolsStatus(link);
	assert.deepEqual(status?.servers.map((row) => [row.server, row.listen]), [["docs", "open"], ["notes", "unsupported"], ["wiki", "off"]]);
});


test("reloadTools asks every server, polls tools_status until each generation lands, and reports outcomes", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const waiting: Row[] = [
		{ server: "docs", state: "listing", last: "listed", finished: "1", tools: "10", left_out: "0", listen: "open" },
		{ server: "notes", state: "waiting", last: "failed", finished: "1", tools: "0", left_out: "0", listen: "open" },
	];
	const landed: Row[] = [
		{ server: "docs", state: "idle", last: "listed", finished: "2", tools: "12", left_out: "0", listen: "open" },
		{ server: "notes", state: "idle", last: "failed", finished: "2", tools: "0", left_out: "0", listen: "open" },
	];
	const { link, bodies, polls } = fakeLink(
		[{ server: "docs", generation: "2" }, { server: "notes", generation: "2" }],
		[waiting, waiting, landed],
	);
	const result = reloadTools(link);
	await advance(t, 500);
	assert.deepEqual(await result, [
		{ server: "docs", outcome: "listed", tools: 12, leftOut: 0 },
		{ server: "notes", outcome: "failed", tools: 0, leftOut: 0 },
	]);
	assert.equal(polls(), 3);
	assert.deepEqual(bodies[0], { path: "/v1/control/tools-reload", body: { version: WIRE_VERSION, kind: "tools_reload", store: 'store"\n' } });
	assert.deepEqual(bodies[1], { path: "/v1/tools-status", body: { version: WIRE_VERSION, kind: "tools_status", store: 'store"\n' } });
});

test("reloadTools names one server when asked and treats a finished generation above the ask as landed", async () => {
	const { link, bodies } = fakeLink(
		[{ server: "docs", generation: "3" }],
		[[{ server: "docs", state: "idle", last: "failed", finished: "4", tools: "0", left_out: "0", listen: "open" }]],
	);
	assert.deepEqual(await reloadTools(link, "docs"), [{ server: "docs", outcome: "failed", tools: 0, leftOut: 0 }]);
	assert.deepEqual(bodies[0]?.body, { version: WIRE_VERSION, kind: "tools_reload", store: 'store"\n', server: "docs" });
});

test("reloadTools with no configured servers resolves to an empty list without polling", async () => {
	const { link, polls } = fakeLink([], []);
	assert.deepEqual(await reloadTools(link), []);
	assert.equal(polls(), 0);
});

test("reloadTools rejects an invalid reply when an asked server has no status row", async () => {
	const { link } = fakeLink(
		[{ server: "docs", generation: "2" }, { server: "notes", generation: "2" }],
		[[{ server: "docs", state: "idle", last: "listed", finished: "2", tools: "1", left_out: "0", listen: "open" }]],
	);
	await assert.rejects(reloadTools(link), (error: unknown) => error instanceof RuiRequestError && error.code === "invalid_response");
});

test("reloadTools rejects an invalid reply when a landed server reports never", async () => {
	const { link } = fakeLink(
		[{ server: "docs", generation: "2" }],
		[[{ server: "docs", state: "idle", last: "never", finished: "2", tools: "0", left_out: "0", listen: "open" }]],
	);
	await assert.rejects(reloadTools(link), (error: unknown) => error instanceof RuiRequestError && error.code === "invalid_response");
});

test("reloadTools in a restarted Host waits out finished 0 and lands once its startup list has finished", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const startingUp: Row[] = [{ server: "docs", state: "listing", last: "never", finished: "0", tools: "0", left_out: "0", listen: "open" }];
	const startupListed: Row[] = [{ server: "docs", state: "idle", last: "listed", finished: "1", tools: "7", left_out: "0", listen: "open" }];
	const { link, polls } = fakeLink([{ server: "docs", generation: "5" }], [startingUp, startupListed], HOST, RESTARTED_HOST);
	const result = reloadTools(link, "docs");
	await advance(t, 500);
	assert.deepEqual(await result, [{ server: "docs", outcome: "listed", tools: 7, leftOut: 0 }]);
	assert.equal(polls(), 2);
});

test("reloadTools keeps each server's first completed listing and both counts in ask order", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const { link } = fakeLink(fixture.asked, [fixture.first, fixture.later]);
	const [result] = await Promise.all([reloadTools(link), advance(t, 250)]);
	assert.deepEqual(result, expected);
});

test("reloadTools accepts a timely completion when the wall clock jumps forward", async (t) => {
	const clock = mockClock(t);
	const { link } = fakeLink(fixture.asked, [fixture.first, () => {
		clock.wall += 61_000;
		clock.elapsed = 250;
		return fixture.later;
	}]);
	const [result] = await Promise.all([reloadTools(link), advance(t, 250)]);
	assert.deepEqual(result, expected);
});

test("reloadTools accepts just the pending rows a fraction of a millisecond before the deadline", async (t) => {
	const clock = mockClock(t);
	const { link } = fakeLink(fixture.asked, [fixture.first, "busy", () => {
		clock.elapsed = 59_999.75;
		return fixture.later.filter((row) => pending.includes(row.server));
	}]);
	const [result] = await Promise.all([reloadTools(link), advance(t, 500)]);
	assert.deepEqual(result, expected);
});

test("reloadTools propagates a Store failure after some servers have finished", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const failure = new RuiStoreFailedError();
	const { link } = fakeLink(fixture.asked, [fixture.first, () => Promise.reject(failure)]);
	await Promise.all([assert.rejects(reloadTools(link), (error: unknown) => error === failure), advance(t, 250)]);
});

for (const elapsed of [60_000, 61_000]) {
	test(`reloadTools rejects a completion at ${elapsed} ms and names only the pending servers`, async (t) => {
		const clock = mockClock(t);
		const { link } = fakeLink(fixture.asked, [fixture.first, () => {
			clock.elapsed = elapsed;
			return fixture.later;
		}]);
		await Promise.all([assert.rejects(reloadTools(link), timedOut), advance(t, 250)]);
	});
}

test("reloadTools stops polling at the deadline after a busy Host reply", async (t) => {
	const clock = mockClock(t);
	const { link, polls } = fakeLink(fixture.asked, [fixture.first, () => {
		clock.elapsed = 59_900;
		return "busy";
	}, fixture.later]);
	const result = assert.rejects(reloadTools(link), timedOut);
	await advance(t, 250);
	clock.elapsed = 60_000;
	t.mock.timers.tick(100);
	await result;
	assert.equal(polls(), 2);
});

test("reloadTools cancels a blocked status read at the original deadline", async (t) => {
	const clock = mockClock(t);
	let read: AbortSignal | undefined;
	const { link } = fakeLink(fixture.asked, [fixture.first, (signal) => new Promise<Status>((_, reject) => {
		assert.ok(signal);
		read = signal;
		signal.addEventListener("abort", () => reject(signal.reason), { once: true });
	})]);
	const result = assert.rejects(reloadTools(link), timedOut);
	await advance(t, 250);
	clock.elapsed = 59_999.75;
	t.mock.timers.tick(59_750);
	assert.equal(read?.aborted, false);
	clock.elapsed = 60_000;
	t.mock.timers.tick(1);
	await result;
});

test("reloadTools keeps polling through a busy Host until the asked list lands", async (t) => {
	t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
	const landed: Row[] = [{ server: "docs", state: "idle", last: "listed", finished: "2", tools: "12", left_out: "0", listen: "open" }];
	const { link, polls } = fakeLink([{ server: "docs", generation: "2" }], ["busy", "busy", landed]);
	const result = reloadTools(link);
	await advance(t, 500);
	assert.deepEqual(await result, [{ server: "docs", outcome: "listed", tools: 12, leftOut: 0 }]);
	assert.equal(polls(), 3);
});

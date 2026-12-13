import assert from "node:assert/strict";
import { EventEmitter, once } from "node:events";

import { readPage } from "../src/feed.ts";
import { Follows, type LineControl, type Page } from "../src/follow.ts";
import type { Link } from "../src/sessions.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";

type Exchange = Link["exchange"];

export function scriptedLink(exchange: Exchange, catchUp = true) {
	const lines: string[][] = [];
	const line: LineControl = { watch: (sessions) => {
		lines.push([...sessions]);
		if (catchUp) for (const session of sessions) follows.nudge(session);
	} };
	const follows: Follows = new Follows((session, request, signal) => readPage({ exchange }, session, request, signal), line);
	const link: Link = { exchange, follows };
	return {
		link,
		follows,
		lines,
		changed: (session: string) => follows.nudge(session),
		resync: () => follows.nudgeAll(),
	};
}

type Schemas = components["schemas"];

interface PageExchange {
	body: Schemas["ActivityPageRequest"];
	signal: AbortSignal | undefined;
	reply(page: Schemas["ActivityPageReply"]): void;
	refuse(error: Error): void;
}

export function gatedPages(watchdog: AbortSignal, exchange?: Exchange) {
	const reads: PageExchange[] = [];
	const entered = new EventEmitter<{ page: [] }>();
	const line = scriptedLink((path, build, environment, limits, signal) => {
		if (exchange && path !== "/v1/activity-page") return exchange(path, build, environment, limits, signal);
		assert.equal(path, "/v1/activity-page");
		return new Promise((resolve, reject) => {
			reads.push({
				body: JSON.parse(build("store")), signal,
				reply: (page) => resolve(Buffer.from(JSON.stringify(page))),
				refuse: reject,
			});
			entered.emit("page");
		});
	}, false);
	let taken = 0;
	return {
		...line,
		reads,
		async nextPage(): Promise<PageExchange> {
			const index = taken++;
			while (!reads[index]) await once(entered, "page", { signal: watchdog });
			return reads[index];
		},
	};
}

export function activityPage(end: string, items: Page["items"], { more = false, since = `t${end}` } = {}): Page {
	return {
		version: WIRE_VERSION, type: "activity_page", delta: "full", direction: "forward", end, items, more, since,
		aggregates: null,
		work: {
			creator: null, read_version: "1", revision: "1", workspace: "/work", turn: null, operation: null, first_action: null, replay_status: null,
			actions: { stop: false, interrupt: null, decide: null, retry_offer: null }, state: { kind: "idle", since: "1" },
		},
	};
}

export async function nextKeys(feed: AsyncIterator<unknown>, count: number): Promise<string[]> {
	const keys: string[] = [];
	for (let index = 0; index < count; index++) {
		const next = await feed.next();
		if (next.done) throw new Error("the feed ended");
		keys.push(keyOf(next.value));
	}
	return keys;
}

function keyOf(entry: unknown): string {
	const value = entry as { kind: string; key?: string };
	if (value.kind !== "stop" || value.key === undefined) throw new Error(`unexpected entry ${JSON.stringify(entry)}`);
	return value.key;
}

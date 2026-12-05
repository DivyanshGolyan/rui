import type { FeedKind, PageRequest } from "./feed.ts";
import type { components } from "./wire.ts";

type Reply = components["schemas"]["ActivityPageReply"];
export type Page = Extract<Reply, { delta: "full" }>;

export const MAX_WATCHED_SESSIONS = 256;

export const SESSION_ID = /^[0-9a-hjkmnp-tv-z]{6}$/;

export interface LineControl {
	watch(sessions: readonly string[]): void;
}

export type PageReader = (session: string, request: PageRequest, signal: AbortSignal) => Promise<Reply>;

export interface Cursor {
	position: string;
	ordinal: string | null;
	since: string | null;
}

export class Follows {
	readonly #read: PageReader;
	readonly #line: LineControl;
	readonly #sessions = new Map<string, SessionFollow>();

	constructor(read: PageReader, line: LineControl) {
		this.#read = read;
		this.#line = line;
	}

	join(session: string, cursor: Cursor, kinds: readonly FeedKind[]): Watcher {
		if (!SESSION_ID.test(session)) throw new RangeError(`not a Session id: ${JSON.stringify(session)}`);
		let follow = this.#sessions.get(session);
		const added = follow === undefined;
		if (!follow) {
			if (this.#sessions.size >= MAX_WATCHED_SESSIONS) throw new RangeError(`a client watches at most ${MAX_WATCHED_SESSIONS} Sessions`);
			follow = new SessionFollow(session, this);
			this.#sessions.set(session, follow);
		}
		const watcher = new Watcher(cursor, kinds, follow);
		follow.add(watcher);
		if (added) this.#line.watch([...this.#sessions.keys()]);
		else follow.drive();
		return watcher;
	}

	leave(watcher: Watcher, reason?: unknown): void {
		const follow = watcher.follow;
		if (!follow.remove(watcher)) return;
		watcher.release(reason);
		if (follow.watchers.size === 0 && this.#sessions.get(follow.session) === follow) {
			this.#sessions.delete(follow.session);
			this.#line.watch([...this.#sessions.keys()]);
		}
	}

	nudge(session: string): void {
		this.#sessions.get(session)?.nudge();
	}

	nudgeAll(): void {
		for (const follow of this.#sessions.values()) follow.nudge();
	}

	fail(error: Error): void {
		const all = [...this.#sessions.values()];
		this.#sessions.clear();
		for (const follow of all) follow.failWatchers(error);
		this.#line.watch([]);
	}

	get read(): PageReader {
		return this.#read;
	}
}

interface PageGroup {
	key: string;
	stamp: number;
	members: Set<Watcher>;
	controller: AbortController;
}

class SessionFollow {
	readonly session: string;
	readonly watchers = new Set<Watcher>();
	readonly #follows: Follows;
	#group: PageGroup | undefined;
	#nudges = 0;

	constructor(session: string, follows: Follows) {
		this.session = session;
		this.#follows = follows;
	}

	nudge(): void {
		this.#nudges++;
		for (const watcher of this.watchers) watcher.due = true;
		this.drive();
	}

	add(watcher: Watcher): void {
		this.watchers.add(watcher);
		const group = this.#group;
		if (group && !group.controller.signal.aborted && group.stamp === this.#nudges && watcher.key === group.key) {
			group.members.add(watcher);
		}
	}

	remove(watcher: Watcher): boolean {
		const group = this.#group;
		if (group?.members.delete(watcher) && group.members.size === 0) group.controller.abort();
		return this.watchers.delete(watcher);
	}

	drive(): void {
		if (this.#group) return;
		const next = this.#nextDue();
		if (next) void this.#run(next);
	}

	async #run(next: Watcher): Promise<void> {
		const request = next.request;
		const key = JSON.stringify(request);
		const group: PageGroup = {
			key, stamp: this.#nudges,
			members: new Set([...this.watchers].filter((watcher) => watcher.due && !watcher.hasPages && watcher.key === key)),
			controller: new AbortController(),
		};
		this.#group = group;
		try {
			const page = await this.#follows.read(this.session, request, group.controller.signal);
			for (const watcher of group.members) watcher.deliver(page, group.stamp === this.#nudges);
		} catch (error) {
			const failure = error instanceof Error ? error : new Error(String(error));
			for (const watcher of group.members) this.#follows.leave(watcher, failure);
		} finally {
			this.#group = undefined;
			this.drive();
		}
	}

	#nextDue(): Watcher | undefined {
		for (const watcher of this.watchers) if (watcher.due && !watcher.hasPages) return watcher;
		return undefined;
	}

	failWatchers(error: Error): void {
		const watchers = [...this.watchers];
		this.watchers.clear();
		for (const watcher of watchers) watcher.release(error);
		this.#group?.members.clear();
		this.#group?.controller.abort(error);
	}
}

export class Watcher {
	position: string;
	ordinal: string | null;
	since: string | null;
	readonly kinds: readonly FeedKind[];
	readonly follow: SessionFollow;
	due = true;
	readonly #pages: Page[] = [];
	readonly #lifetime = new AbortController();
	#wake: (() => void) | undefined;

	constructor(cursor: Cursor, kinds: readonly FeedKind[], follow: SessionFollow) {
		this.position = cursor.position;
		this.ordinal = cursor.ordinal;
		this.since = cursor.since;
		this.kinds = kinds;
		this.follow = follow;
	}

	get hasPages(): boolean {
		return this.#pages.length > 0;
	}

	get request(): PageRequest {
		return { end: null, position: this.position, ordinal: this.ordinal, since: this.since, kinds: this.kinds };
	}

	get key(): string {
		return JSON.stringify(this.request);
	}

	get signal(): AbortSignal {
		return this.#lifetime.signal;
	}

	deliver(page: Reply, settled: boolean): void {
		if (page.delta === "not_modified") {
			this.since = page.since;
			this.due = !settled;
			return;
		}
		this.#pages.push(page);
		const last = page.items.at(-1);
		if (page.more && last) {
			this.position = last.position;
			this.ordinal = last.ordinal;
			this.since = null;
			this.due = true;
		} else {
			this.position = page.end;
			this.ordinal = null;
			this.since = page.since;
			this.due = !settled;
		}
		this.#notify();
	}

	async take(): Promise<Page> {
		for (;;) {
			this.signal.throwIfAborted();
			const page = this.#pages.shift();
			if (page !== undefined) {
				if (this.due) this.follow.drive();
				return page;
			}
			await new Promise<void>((resolve) => { this.#wake = resolve; });
		}
	}

	release(reason?: unknown): void {
		this.#pages.length = 0;
		this.due = false;
		this.#lifetime.abort(reason);
		this.#notify();
	}

	#notify(): void {
		const wake = this.#wake;
		this.#wake = undefined;
		wake?.();
	}
}

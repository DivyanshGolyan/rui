import type { FeedKind, PageRequest } from "./feed.ts";
import type { components } from "./wire.ts";

type Reply = components["schemas"]["ActivityPageReply"];
export type Page = Extract<Reply, { delta: "full" }>;

export const MAX_WATCHED_SESSIONS = 256;

const SESSION_ID = /^[0-9a-hjkmnp-tv-z]{6}$/;

export interface LineControl {
	watch(sessions: readonly string[]): void;
}

export type PageReader = (session: string, request: PageRequest) => Promise<Reply>;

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
		follow.watchers.add(watcher);
		if (added) this.#line.watch([...this.#sessions.keys()]);
		else follow.drive();
		return watcher;
	}

	leave(watcher: Watcher): void {
		const follow = watcher.follow;
		if (!follow.watchers.delete(watcher)) return;
		watcher.release();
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

	failFollow(follow: SessionFollow, error: Error): void {
		if (this.#sessions.get(follow.session) === follow) {
			this.#sessions.delete(follow.session);
			this.#line.watch([...this.#sessions.keys()]);
		}
		follow.failWatchers(error);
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

class SessionFollow {
	readonly session: string;
	readonly watchers = new Set<Watcher>();
	readonly #follows: Follows;
	#reading = false;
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

	drive(): void {
		if (this.#reading) return;
		this.#reading = true;
		void this.#run();
	}

	async #run(): Promise<void> {
		try {
			for (let next = this.#nextDue(); next !== undefined; next = this.#nextDue()) {
				const key = next.key;
				const stamp = this.#nudges;
				const page = await this.#follows.read(this.session, next.request);
				const settled = stamp === this.#nudges;
				for (const watcher of this.watchers) {
					if (watcher.due && watcher.isWaitingAt(key)) watcher.deliver(page, settled);
				}
			}
		} catch (error) {
			this.#reading = false;
			this.#follows.failFollow(this, error instanceof Error ? error : new Error(String(error)));
			return;
		}
		this.#reading = false;
	}

	#nextDue(): Watcher | undefined {
		for (const watcher of this.watchers) if (watcher.due && !watcher.hasPages) return watcher;
		return undefined;
	}

	failWatchers(error: Error): void {
		const watchers = [...this.watchers];
		this.watchers.clear();
		for (const watcher of watchers) watcher.fail(error);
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
	#error: Error | undefined;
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
		return JSON.stringify([this.position, this.ordinal, this.since, this.kinds]);
	}

	isWaitingAt(key: string): boolean {
		return this.key === key && !this.hasPages;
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

	fail(error: Error): void {
		this.#error = error;
		this.#notify();
	}

	async take(signal: AbortSignal | undefined): Promise<Page | undefined> {
		for (;;) {
			if (this.#error) throw this.#error;
			const page = this.#pages.shift();
			if (page !== undefined) {
				if (this.due) this.follow.drive();
				return page;
			}
			if (signal?.aborted) return undefined;
			await new Promise<void>((resolve) => {
				const wake = () => {
					signal?.removeEventListener("abort", wake);
					this.#wake = undefined;
					resolve();
				};
				this.#wake = wake;
				signal?.addEventListener("abort", wake, { once: true });
			});
		}
	}

	release(): void {
		this.#pages.length = 0;
		this.due = false;
		this.#notify();
	}

	#notify(): void {
		const wake = this.#wake;
		this.#wake = undefined;
		wake?.();
	}
}

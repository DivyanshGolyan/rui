import { createHash } from "node:crypto";

import type { Line, LineFrame, LineHandler } from "./line.ts";
import { Session, type AppToolSpec, type Link } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];

/** What a running app tool call can see and do. */
export interface AppToolContext {
	/** The Session that made the call. */
	readonly session: string;
	/** The call's Action. */
	readonly action: string;
	/** Aborts when the call ends without this answer: a stop, its wait limit, or the line closing. */
	readonly signal: AbortSignal;
	/** Publishes a value the Session's readers see while the call runs. */
	publish(key: string, value: string): Promise<void>;
}

/** A tool's answer: its text, or text the model reads as a failure. */
export type AppToolResult = string | { readonly text: string; readonly failed?: boolean };

/** An app tool: its declaration and the function that answers its calls. */
export interface AppTool extends AppToolSpec {
	run(input: unknown, context: AppToolContext): AppToolResult | Promise<AppToolResult>;
}

/** Names an app tool. Declare its spec in a lane root's `appTools`, then answer its calls with `rui.tools.serve`. */
export function appTool(tool: AppTool): AppTool {
	return tool;
}

/** The link `serve` needs: requests, and a line on which the Host nudges changed Sessions. */
export interface ServeLink extends Link {
	openLine(handler: LineHandler, signal: AbortSignal): Promise<Line>;
}

export interface ServeOptions {
	/** Stops serving: running calls abort, and the Host ends any call still held. */
	signal?: AbortSignal;
}

/** A running `serve`. `done` settles once it stops. */
export interface AppToolServer {
	readonly done: Promise<void>;
	close(): void;
}

const REOPEN_MS = 250;
const MAX_RETRY_MS = 8_000;

/** Claims and answers `tools`' calls in `lane` until closed. A call made against another declaration
 * of a tool (an older or newer deploy) is never claimed here, since the claim names record digests. */
export function serveAppTools(link: ServeLink, lane: string, tools: readonly AppTool[], options: ServeOptions = {}): AppToolServer {
	const byName = new Map(tools.map((tool) => [tool.name, tool]));
	if (byName.size !== tools.length) throw new TypeError("serve: two app tools share a name");
	if (tools.length === 0) throw new TypeError("serve: no app tools to serve");
	const served = tools.map((tool) => recordDigest(tool));
	const stop = new AbortController();
	const stopped = new Promise<void>((resolve) => stop.signal.addEventListener("abort", () => resolve(), { once: true }));
	const held = new Map<string, { session: string; action: string; controller: AbortController }>();
	let line: Line | undefined;
	// The open line's token, and a count that moves whenever a line opens or closes: a claim belongs to
	// the line it was sent under, and a reply that comes back after that line closed is not run.
	let lineNumber: number | undefined;
	let generation = 0;
	let claims = 0;
	let claiming: Promise<void> | undefined;
	let again = false;

	const lineClosed = () => {
		line = undefined;
		lineNumber = undefined;
		generation++;
		endHeld();
	};

	const endHeld = () => {
		for (const call of held.values()) call.controller.abort(new Error("the app's line closed"));
		held.clear();
	};

	const answer = async (call: Schemas["ClaimedAppCall"]) => {
		const tool = byName.get(call.name);
		const controller = new AbortController();
		held.set(call.handle, { session: call.session, action: call.action, controller });
		const signal = AbortSignal.any([controller.signal, stop.signal]);
		let outcome: "succeeded" | "failed" = "succeeded";
		let text: string;
		try {
			if (!tool) throw new Error(`no app tool named ${call.name} is served here`);
			const argumentsText = (await link.exchange("/v1/read-action-arguments", (store) => JSON.stringify({
				version: WIRE_VERSION, kind: "read_action_arguments", store, session: call.session, action: call.action,
			} satisfies Schemas["ReadActionArgumentsRequest"]))).toString("utf8");
			const result = await tool.run(JSON.parse(argumentsText), {
				session: call.session,
				action: call.action,
				signal,
				publish: async (key, value) => {
					await link.exchange("/v1/action-publish", (store) => JSON.stringify({
						version: WIRE_VERSION, kind: "action_publish", store, handle: call.handle, key, value,
					} satisfies Schemas["ActionPublishRequest"]));
				},
			});
			text = typeof result === "string" ? result : result.text;
			if (typeof result !== "string" && result.failed) outcome = "failed";
			if (text.length === 0) throw new Error(`app tool ${call.name} answered with empty text`);
		} catch (error) {
			outcome = "failed";
			text = error instanceof Error ? error.message || error.name : String(error);
		}
		if (signal.aborted || !held.delete(call.handle)) return;
		await link.exchange("/v1/app-call-result", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "app_call_result", store, handle: call.handle, outcome, value: text,
		} satisfies Schemas["AppCallResultRequest"]));
	};

	const claimAll = async () => {
		let claim: string | undefined;
		for (let delay = REOPEN_MS; lineNumber !== undefined && !stop.signal.aborted;) {
			const sentUnder = generation;
			const token = String(lineNumber);
			// A claim keeps its number until a reply arrives: the Host answers a repeated number with the call it
			// already took under it, so a lost reply never strands a call.
			const number = (claim ??= String(++claims));
			let reply: Schemas["AppCallClaimReply"];
			try {
				reply = JSON.parse((await link.exchange("/v1/app-call-claim", (store) => JSON.stringify({
					version: WIRE_VERSION, kind: "app_call_claim", store, lane, line: token, claim: number, served,
				} satisfies Schemas["AppCallClaimRequest"]))).toString("utf8")) as Schemas["AppCallClaimReply"];
			} catch {
				if (generation !== sentUnder) return;
				await Promise.race([new Promise((resolve) => setTimeout(resolve, delay).unref()), stopped]);
				delay = Math.min(delay * 2, MAX_RETRY_MS);
				continue;
			}
			claim = undefined;
			delay = REOPEN_MS;
			// The line closed while the claim was out: the Host cut the call off, so it must not run here.
			if (reply.call === null || generation !== sentUnder) return;
			void answer(reply.call).catch(() => {});
		}
	};

	// One claim pass at a time; a nudge during a pass runs one more pass after it.
	const kick = () => {
		if (claiming) {
			again = true;
			return;
		}
		claiming = claimAll()
			.catch(() => {})
			.finally(() => {
				claiming = undefined;
				if (again) {
					again = false;
					kick();
				}
			});
	};

	// A call ended by anything but its answer (stop, wait limit) changes its Session; read the held
	// calls there and abort the ones that resolved.
	const checkHeld = async (session: string | undefined) => {
		for (const [handle, call] of held) {
			if (session !== undefined && call.session !== session) continue;
			const status = await new Session(link, call.session).readAction(call.action).catch(() => undefined);
			if (status?.state === "resolved" && held.delete(handle)) call.controller.abort(new Error("the call ended"));
		}
	};

	const handler: LineHandler = {
		frame(frame: LineFrame) {
			switch (frame.type) {
				case "hello":
					lineNumber = frame.line;
					generation++;
					kick();
					return;
				case "changed":
					void checkHeld(frame.session);
					kick();
					return;
				case "resync":
					void checkHeld(undefined);
					kick();
					return;
				default:
					return;
			}
		},
		closed(closedLine) {
			if (line !== closedLine) return;
			lineClosed();
		},
	};

	const done = (async () => {
		while (!stop.signal.aborted) {
			try {
				const opened = await link.openLine(handler, stop.signal);
				line = opened;
				// The line may have ended before this await returned, when its close was not yet ours to see.
				if (!opened.isOpen) lineClosed();
				else opened.watchAll();
				await new Promise<void>((resolve) => {
					const poll = setInterval(() => {
						if (line !== opened || !opened.isOpen || stop.signal.aborted) {
							clearInterval(poll);
							resolve();
						}
					}, REOPEN_MS);
				});
				if (stop.signal.aborted) opened.close();
				if (line === opened) lineClosed();
			} catch {
				if (stop.signal.aborted) break;
			}
			await Promise.race([new Promise((resolve) => setTimeout(resolve, REOPEN_MS).unref()), stopped]);
		}
		line?.close();
		endHeld();
		await claiming;
	})();

	options.signal?.addEventListener("abort", () => stop.abort(options.signal?.reason), { once: true });
	return { done, close: () => stop.abort() };
}

/** The digest the Host stores for an app tool's record (`tool_record.RecordIdentity.digest`). A claim
 * names these, so the Host hands out only calls made against the declaration this process serves. */
export function recordDigest(spec: AppToolSpec): string {
	const replay = spec.replay ?? "unsafe";
	const restartLimit = replay === "unsafe" ? 0 : spec.restartLimit ?? 3;
	const wait = Buffer.alloc(4);
	wait.writeUInt32BE(spec.waitMs ?? 900_000);
	const hash = createHash("sha256");
	field(hash, "rui/tool-record/v1");
	field(hash, spec.name);
	field(hash, "app");
	field(hash, "");
	hash.update(contentDigest(spec.description));
	hash.update(contentDigest(JSON.stringify(spec.inputSchema)));
	field(hash, "rui/tool-record/app-policy");
	field(hash, replay);
	field(hash, Buffer.of(restartLimit));
	field(hash, wait);
	return hash.digest("hex");
}

function contentDigest(value: string): Buffer {
	const hash = createHash("sha256");
	field(hash, "rui/content/v1");
	hash.update(value, "utf8");
	return hash.digest();
}

function field(hash: ReturnType<typeof createHash>, value: string | Buffer): void {
	const bytes = typeof value === "string" ? Buffer.from(value, "utf8") : value;
	const length = Buffer.alloc(8);
	length.writeBigUInt64BE(BigInt(bytes.length));
	hash.update(length);
	hash.update(bytes);
}

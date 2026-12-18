import { createHash } from "node:crypto";
import { addAbortListener } from "node:events";
import { setTimeout as delay } from "node:timers/promises";

import type { Line, LineHandler } from "./line.ts";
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

export interface ServeLink extends Link {
	openLine(handler: LineHandler, signal: AbortSignal): Promise<Line>;
}

export interface ServeOptions {
	/** Stops serving: running calls abort, and the Host ends any call still held. */
	signal?: AbortSignal;
}

/** A running `serve`. `done` waits for submitted answers and rejects if delivery fails. */
export interface AppToolServer {
	readonly done: Promise<void>;
	close(): void;
}

const REOPEN_MS = 250;
const MAX_RETRY_MS = 8_000;

async function pause(ms: number, signal: AbortSignal): Promise<void> {
	try {
		await delay(ms, undefined, { signal, ref: false });
	} catch (error) {
		if (!signal.aborted) throw error;
	}
}

function singleFlight(pass: () => Promise<void>, fail: (error: unknown) => void): { kick(): void; idle(): Promise<void> } {
	let running: Promise<void> | undefined;
	let again = false;
	const kick = () => {
		if (running) {
			again = true;
			return;
		}
		running = pass()
			.catch(fail)
			.finally(() => {
				running = undefined;
				if (again) {
					again = false;
					kick();
				}
			});
	};
	const idle = async () => {
		while (running) await running;
	};
	return { kick, idle };
}

export function serveAppTools(link: ServeLink, lane: string, tools: readonly AppTool[], options: ServeOptions = {}): AppToolServer {
	const byName = new Map(tools.map((tool) => [tool.name, tool]));
	if (byName.size !== tools.length) throw new TypeError("serve: two app tools share a name");
	if (tools.length === 0) throw new TypeError("serve: no app tools to serve");
	const served = tools.map((tool) => recordDigest(tool));
	const stop = new AbortController();
	const stopping = options.signal ? AbortSignal.any([stop.signal, options.signal]) : stop.signal;
	const failures: unknown[] = [];
	const deliveries = new Map<string, Promise<void>>();
	let claims = 0;

	const fail = (error: unknown) => {
		failures.push(error);
		stop.abort(error);
	};

	const submit = async (handle: string, outcome: "succeeded" | "failed", value: string) => {
		const response = await link.exchange("/v1/app-call-result", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "app_call_result", store, handle, outcome, value,
		} satisfies Schemas["AppCallResultRequest"]));
		const reply: unknown = JSON.parse(response.toString("utf8"));
		if (!reply || typeof reply !== "object" || !("settled" in reply) || typeof reply.settled !== "boolean") {
			throw new Error("invalid app call result reply");
		}
	};

	const serveLine = async () => {
		const departed = new AbortController();
		const signal = AbortSignal.any([stopping, departed.signal]);
		const runningCalls = new Map<string, { session: string; action: string; controller: AbortController }>();
		let token: string | undefined;
		let line: Line | undefined;

		let changedDuringClaim = false;
		const statusLink: Link = {
			exchange: (path, build, environment, limits) => link.exchange(path, build, environment, limits, signal),
		};
		const abortIfResolved = async (handle: string) => {
			const call = runningCalls.get(handle);
			if (!call) return;
			const status = await new Session(statusLink, call.session).readAction(call.action).catch(() => undefined);
			if (status?.state === "resolved" && runningCalls.delete(handle)) call.controller.abort(new Error("the call ended"));
		};
		const abortResolvedHeld = async (session: string | undefined) => {
			changedDuringClaim = true;
			for (const [handle, call] of runningCalls) {
				if (session === undefined || call.session === session) await abortIfResolved(handle);
			}
		};

		const answer = async (call: Schemas["ClaimedAppCall"]) => {
			const tool = byName.get(call.name);
			const controller = new AbortController();
			runningCalls.set(call.handle, { session: call.session, action: call.action, controller });
			const running = AbortSignal.any([controller.signal, signal]);
			if (changedDuringClaim) await abortIfResolved(call.handle);
			if (running.aborted) return;
			let outcome: "succeeded" | "failed" = "succeeded";
			let text: string;
			try {
				if (!tool) throw new Error(`no app tool named ${call.name} is served here`);
				const argumentsText = (await link.exchange("/v1/read-action-arguments", (store) => JSON.stringify({
					version: WIRE_VERSION, kind: "read_action_arguments", store, session: call.session, action: call.action,
				} satisfies Schemas["ReadActionArgumentsRequest"]), undefined, undefined, running)).toString("utf8");
				if (running.aborted) return;
				const result = await tool.run(JSON.parse(argumentsText), {
					session: call.session,
					action: call.action,
					signal: running,
					publish: async (key, value) => {
						await link.exchange("/v1/action-publish", (store) => JSON.stringify({
							version: WIRE_VERSION, kind: "action_publish", store, handle: call.handle, key, value,
						} satisfies Schemas["ActionPublishRequest"]), undefined, undefined, running);
					},
				});
				text = typeof result === "string" ? result : result.text;
				if (typeof result !== "string" && result.failed) outcome = "failed";
				if (text.length === 0) throw new Error(`app tool ${call.name} answered with empty text`);
			} catch (error) {
				outcome = "failed";
				text = error instanceof Error ? error.message || error.name : String(error);
			}
			if (running.aborted) return;
			const delivery = submit(call.handle, outcome, text).catch(fail).finally(() => deliveries.delete(call.handle));
			deliveries.set(call.handle, delivery);
			runningCalls.delete(call.handle);
		};

		const claimAll = async () => {
			let pendingClaim: string | undefined;
			for (let wait = REOPEN_MS; token !== undefined && !signal.aborted;) {
				if (pendingClaim === undefined) changedDuringClaim = false;
				const claim = (pendingClaim ??= String(++claims));
				const under = token;
				let reply: Schemas["AppCallClaimReply"];
				try {
					reply = JSON.parse((await link.exchange("/v1/app-call-claim", (store) => JSON.stringify({
						version: WIRE_VERSION, kind: "app_call_claim", store, lane, line: under, claim, served,
					} satisfies Schemas["AppCallClaimRequest"]), undefined, undefined, signal)).toString("utf8"));
				} catch {
					if (signal.aborted) return;
					await pause(wait, signal);
					wait = Math.min(wait * 2, MAX_RETRY_MS);
					continue;
				}
				pendingClaim = undefined;
				wait = REOPEN_MS;
				if (reply.call === null || signal.aborted || token !== under) return;
				void answer(reply.call).catch(fail);
			}
		};

		const claimer = singleFlight(claimAll, fail);
		try {
			line = await link.openLine({
				frame(frame) {
					if (signal.aborted) return;
					switch (frame.type) {
						case "hello": token = String(frame.line); break;
						case "changed": void abortResolvedHeld(frame.session); break;
						case "resync": void abortResolvedHeld(undefined); break;
						default: return;
					}
					if (line) claimer.kick();
				},
				closed() {
					departed.abort(new Error("the app's line closed"));
				},
			}, stopping);
		} catch {
			departed.abort();
			return;
		}
		try {
			if (!line.isOpen || signal.aborted) return;
			line.watchAll();
			if (token !== undefined) claimer.kick();
			await new Promise<void>((resolve) => addAbortListener(signal, () => resolve()));
		} finally {
			departed.abort();
			line.close();
			runningCalls.clear();
			await claimer.idle();
		}
	};

	const done = (async () => {
		while (!stopping.aborted) {
			await serveLine().catch(fail);
			if (!stopping.aborted) await pause(REOPEN_MS, stopping);
		}
		await Promise.all(deliveries.values());
		if (failures.length === 1) throw failures[0];
		if (failures.length > 1) throw new AggregateError(failures, "app tool delivery failed");
	})();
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

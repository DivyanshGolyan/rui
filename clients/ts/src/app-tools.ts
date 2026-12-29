import { contentDigest, field } from "./digest.ts";
import { createHash } from "node:crypto";
import { addAbortListener } from "node:events";
import { setTimeout as delay } from "node:timers/promises";

import { RuiRequestError, RuiStoreFailedError, RuiUnavailableError } from "./errors.ts";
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
	readonly stopped?: AbortSignal;
	openLine(handler: LineHandler, signal: AbortSignal): Promise<Line>;
}

export interface ServeOptions {
	/** Stops serving: running calls abort, and the Host ends any call still held. */
	signal?: AbortSignal;
}

/** A running `serve`. `done` waits for submitted answers and rejects if the Host refuses a claim permanently, a waiting call has a different definition, a status check fails or delivery fails. */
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

function transientRefusal(error: RuiRequestError): boolean {
	return error.type === "busy" || error.type === "host_unavailable" ||
		(error.type === "observation_error" && error.code === "ReportScratchExhausted") ||
		(error.type === "invocation_error" && error.code === "ScratchCapacityExhausted");
}

function retryStatusRead(error: unknown, attempt: number): boolean {
	if (error instanceof RuiStoreFailedError) return false;
	if (error instanceof RuiRequestError) return transientRefusal(error);
	return error instanceof RuiUnavailableError || attempt === 0;
}

function singleFlight(pass: () => Promise<void>, fail: (error: unknown) => void) {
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
	return { kick, get pending() { return running; } };
}

export function serveAppTools(link: ServeLink, lane: string, tools: readonly AppTool[], options: ServeOptions = {}): AppToolServer {
	const byName = new Map(tools.map((tool) => [tool.name, tool]));
	if (byName.size !== tools.length) throw new TypeError("serve: two app tools share a name");
	if (tools.length === 0) throw new TypeError("serve: no app tools to serve");
	const served = tools.map((tool) => ({ name: tool.name, digest: recordDigest(tool) }));
	const stop = new AbortController();
	const signals = [stop.signal];
	if (link.stopped) signals.push(link.stopped);
	if (options.signal) signals.push(options.signal);
	const stopping = AbortSignal.any(signals);
	const failures: unknown[] = [];
	const deliveries = new Map<string, Promise<void>>();
	let claims = 0;

	const isLatchedStoreFailure = (error: unknown) => error instanceof RuiStoreFailedError && link.stopped?.reason === error;
	const fail = (error: unknown) => {
		if (isLatchedStoreFailure(error) && failures.includes(error)) return;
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
		const lineClosed = () => departed.abort(new Error("the app's line closed"));
		const signal = AbortSignal.any([stopping, departed.signal]);
		const runningCalls = new Map<string, { session: string; controller: AbortController; status: ReturnType<typeof singleFlight> }>();
		let token: string | undefined;
		let line: Line | undefined;

		let changedDuringClaim = false;
		const statusLink: Link = {
			async exchange(path, build, environment, limits) {
				for (let attempt = 0; ; attempt++) {
					signal.throwIfAborted();
					try {
						return await link.exchange(path, build, environment, limits, signal);
					} catch (error) {
						if (signal.aborted || !retryStatusRead(error, attempt)) throw error;
						await pause(Math.min(REOPEN_MS * 2 ** attempt, MAX_RETRY_MS), signal);
					}
				}
			},
		};
		const recheckHeld = (session: string | undefined) => {
			changedDuringClaim = true;
			for (const call of runningCalls.values()) {
				if (session === undefined || call.session === session) call.status.kick();
			}
		};

		const answer = async (call: Schemas["ClaimedAppCall"]) => {
			const tool = byName.get(call.name);
			const controller = new AbortController();
			const running = controller.signal;
			const status = singleFlight(async () => {
				if (running.aborted) return;
				const reply = await new Session(statusLink, call.session).readAction(call.action);
				if (reply?.type !== "action_read") throw new Error("invalid Action status reply");
				if (reply.state === "attempted") return;
				if (reply.state !== "resolved") throw new Error("unexpected claimed Action state");
				runningCalls.delete(call.handle);
				controller.abort(new Error("the call ended"));
			}, (error) => {
				if (!running.aborted || isLatchedStoreFailure(error)) fail(error);
			});
			runningCalls.set(call.handle, { session: call.session, controller, status });
			if (changedDuringClaim) status.kick();
			while (status.pending) await status.pending;
			if (running.aborted) return;
			let outcome: "succeeded" | "failed" = "succeeded";
			let text: string;
			try {
				if (!tool) throw new Error(`no app tool named ${call.name} is served here`);
				const argumentsText = (await link.exchange("/v1/read-action-arguments", (store) => JSON.stringify({
					version: WIRE_VERSION, kind: "read_action_arguments", store, session: call.session, action: call.action,
				} satisfies Schemas["ReadActionArgumentsRequest"]), undefined, undefined, running)).toString("utf8");
				do await status.pending; while (status.pending);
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
			do await status.pending; while (status.pending);
			if (running.aborted) return;
			runningCalls.delete(call.handle);
			const delivery = submit(call.handle, outcome, text).catch(fail).finally(() => deliveries.delete(call.handle));
			deliveries.set(call.handle, delivery);
		};

		const claimAll = async () => {
			let pendingClaim: string | undefined;
			for (let wait = REOPEN_MS; token !== undefined && !signal.aborted;) {
				const retrying = pendingClaim !== undefined;
				if (!retrying) changedDuringClaim = false;
				const claim = (pendingClaim ??= String(++claims));
				const under = token;
				let reply: Schemas["AppCallClaimReply"];
				try {
					reply = JSON.parse((await link.exchange("/v1/app-call-claim", (store) => JSON.stringify({
						version: WIRE_VERSION, kind: "app_call_claim", store, lane, line: under, claim, served,
					} satisfies Schemas["AppCallClaimRequest"]), undefined, undefined, signal)).toString("utf8"));
				} catch (error) {
					if (signal.aborted && !isLatchedStoreFailure(error)) return;
					if (error instanceof RuiStoreFailedError) throw error;
					if (error instanceof RuiRequestError) {
						if (error.type === "invocation_error" && error.code === "line_closed") return lineClosed();
						if (!transientRefusal(error)) throw error;
					}
					await pause(wait, signal);
					wait = Math.min(wait * 2, MAX_RETRY_MS);
					continue;
				}
				pendingClaim = undefined;
				wait = REOPEN_MS;
				if (signal.aborted || token !== under) return;
				if ("mismatch" in reply) throw new Error(`App tool ${reply.mismatch} has a different definition from the waiting call on lane ${lane}`);
				if (reply.call === null) {
					if (retrying) continue;
					return;
				}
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
						case "changed": recheckHeld(frame.session); break;
						case "resync": recheckHeld(undefined); break;
						default: return;
					}
					if (line) claimer.kick();
				},
				closed: lineClosed,
			}, stopping);
		} catch {
			departed.abort();
			return;
		}
		try {
			if (!line.isOpen || signal.aborted) return;
			line.watchAll();
			if (token !== undefined) claimer.kick();
			await new Promise<void>((resolve) => addAbortListener(signal, () => {
				for (const call of runningCalls.values()) call.controller.abort(signal.reason);
				resolve();
			}));
		} finally {
			departed.abort();
			line.close();
			if (link.stopped?.reason instanceof RuiStoreFailedError) {
				await Promise.all(Array.from(runningCalls.values(), (call) => call.status.pending));
			}
			runningCalls.clear();
			while (claimer.pending) await claimer.pending;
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

function schemaJson(value: unknown): string {
	if (Array.isArray(value)) return `[${value.map(schemaJson).join(",")}]`;
	if (value === null || typeof value !== "object") return JSON.stringify(value);
	const entries = Object.entries(value).sort(([a], [b]) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
	return `{${entries.map(([key, child]) => `${JSON.stringify(key)}:${schemaJson(child)}`).join(",")}}`;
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
	hash.update(contentDigest(schemaJson(JSON.parse(JSON.stringify(spec.inputSchema)))));
	field(hash, "rui/tool-record/app-policy");
	field(hash, replay);
	field(hash, Buffer.of(restartLimit));
	field(hash, wait);
	return hash.digest("hex");
}

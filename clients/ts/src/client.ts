import { spawn, type ChildProcess } from "node:child_process";
import { addAbortListener, EventEmitter } from "node:events";
import { mkdtemp, rm, symlink } from "node:fs/promises";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import type { Writable } from "node:stream";
import { StringDecoder } from "node:string_decoder";
import { setTimeout as sleep } from "node:timers/promises";

import { prepareSettings, type HostSettings, type PreparedSettings } from "./settings.ts";
import { McpServers } from "./mcp.ts";
import { Follows } from "./follow.ts";
import { readPage } from "./feed.ts";
import { importHistory, type ImportedHistory, type ImportHistoryOptions } from "./history-import.ts";
import { Line, LineProtocolError, type LineFrame, type LineHandler } from "./line.ts";
import { serveAppTools, type AppTool, type AppToolServer, type ServeOptions } from "./app-tools.ts";
import { openRecorder, type Recorder } from "./profile.ts";
import { resolveBinary } from "./binary.ts";
import { TRANSPORT_ENVIRONMENT } from "./host-environment.ts";
import { RuiRequestError, RuiStartError, RuiStoreFailedError, RuiUnavailableError } from "./errors.ts";
import { models, reloadTools, Session, Sessions, type ModelSummary, type ToolReloadOutcome } from "./sessions.ts";
import { ConnectionError, HostFenceReply, post, WIRE_VERSION, type ReplyLimits } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];

export type { HostSettings } from "./settings.ts";

/** Options belonging to the client, not the Host settings document. */
export interface ClientOptions {
	/** Record HTTP attempts when local recording is enabled with `rui profile enable`. */
	profile?: boolean;
	/** How long connect retries another Host's Store lock. Default 120 000 ms. */
	lockWaitMs?: number;
	/** Default: the installed platform package's executable; `connect` refuses when there is none. */
	binary?: string;
}

/**
 * Fires once per Host child exit. `restarting` reports the client's plan when it emits the event.
 * An exit listener can still cancel that restart by calling `close()`.
 */
export interface ExitEvent {
	code: number | null;
	signal: NodeJS.Signals | null;
	restarting: boolean;
}

type HostInfo = components["schemas"]["HostInfoReply"];

const SOCKET_NAME = "rui.sock";
const DEFAULT_LOCK_WAIT_MS = 120_000;
const LOCK_RETRY_MS = 500;
const FIRST_RESTART_MS = 500;
const MAX_RESTART_MS = 30_000;
const CLOSE_GRACE_MS = 15_000;
const READY_POLL_MS = 25;
const READINESS_RECEIPT_BYTES = Buffer.byteLength("ready instance=") + 32 + 1;
const PIPE_FAILURE_GRACE_MS = 1_000;
const OUTPUT_GRACE_MS = 1_000;
const MAX_LINE_CHARS = 64 * 1024;
const RETRYABLE_START_CODES = new Set<RuiStartError["code"]>(["store_locked", "mysql_unreachable"]);

type Exit = Pick<ExitEvent, "code" | "signal">;

interface Retirement {
	exit: Exit;
	refusal: RuiStartError | undefined;
}

interface Child {
	child: ChildProcess;
	exited: Promise<Exit>;
	retired: Promise<Retirement>;
	fenced: Promise<RuiStartError>;
}

interface Host extends Child {
	instance: string;
	info: HostInfo;
	exitObserved: AbortSignal;
}

type CurrentChild =
	| { phase: "starting"; run: Promise<Child | undefined>; closing: AbortController }
	| { phase: "serving" | "stopping"; run: Host; published: Promise<void> };

interface Waiter {
	resolve: (host: Host) => void;
	reject: (error: unknown) => void;
}

interface Launch {
	binary: string;
	paused?: boolean;
	document: Buffer;
	interfaceDir: PreparedSettings["interfaceDir"];
	aliasReady?: Promise<void>;
	detached: boolean;
	socketPath: string;
	env: NodeJS.ProcessEnv;
}

class AttemptFailed extends Error {
	readonly error: Error;
	readonly exit: Exit | undefined;

	constructor(error: Error, exit: Exit | undefined) {
		super(error.message);
		this.error = error;
		this.exit = exit;
	}
}

export class Rui extends EventEmitter<{ exit: [ExitEvent] }> {
	readonly #launch: Launch;
	readonly #profile: Recorder | undefined;
	readonly #runtimeDir: string;
	#current: CurrentChild | undefined;
	readonly #waiters = new Set<Waiter>();
	readonly #exchanges = new Set<(error: Error) => void>();
	#backoff = FIRST_RESTART_MS;
	#restart: NodeJS.Timeout | undefined;
	readonly #stopServing = new AbortController();
	#closing: Promise<void> | undefined;
	#dead: Error | undefined;
	#storeFailed: RuiStoreFailedError | undefined;
	readonly follows: Follows = new Follows((session, request, signal) => readPage(this, session, request, signal), { watch: (sessions) => this.#watchLine(sessions) });
	#line: Line | undefined;
	#lineSessions: readonly string[] = [];
	#silentCloses = 0;
	#opening: AbortController | undefined;
	readonly #lineHandler: LineHandler = {
		frame: (frame) => this.#lineFrame(frame),
		closed: (line, error) => this.#lineClosed(line, error),
	};
	/** Inspect and change this Host's live MCP servers across Sessions. */
	readonly mcp = new McpServers((path, build, retry) => this.#exchange(path, build, retry));
	/** Create, list and search Sessions. */
	readonly sessions: Sessions = new Sessions(this);
	/** Answer app tool calls: `serve(lane, tools)` claims the calls a lane's Sessions make to `tools`. */
	readonly tools = {
		serve: (lane: string, tools: readonly AppTool[], options?: ServeOptions): AppToolServer => serveAppTools({
			stopped: this.#stopServing.signal,
			exchange: (path, build, environment, limits, signal) => this.exchange(path, build, environment, limits, signal),
			openLine: async (handler, signal) => {
				const host = await this.#ready(signal);
				return this.#requestLine(host, handler, signal);
			},
		}, lane, tools, options),
	};

	private constructor(launch: Launch, runtimeDir: string, host: Host, profile: Recorder | undefined) {
		super();
		this.#launch = launch;
		this.#profile = profile;
		this.#runtimeDir = runtimeDir;
		this.#watchFence(host);
		this.#adopt(host);
	}

	/** Starts Rui as a child of this process and resolves once it is ready. */
	static async connect(settings: HostSettings, options: ClientOptions = {}): Promise<Rui> {
		const runtimeDir = await mkdtemp(join(tmpdir(), "rui-"));
		let launch: Launch | undefined;
		let profile: Recorder | undefined;
		try {
			launch = launchFor(settings, runtimeDir, options);
			if (options.profile === true) profile = await openRecorder(launch.binary);
			const deadline = Date.now() + (options.lockWaitMs ?? DEFAULT_LOCK_WAIT_MS);
			for (;;) {
				try {
					return new Rui(launch, runtimeDir, await start(launch), profile);
				} catch (failure) {
					const error = failure instanceof AttemptFailed ? failure.error : (failure as Error);
					const remaining = deadline - Date.now();
					if (!(error instanceof RuiStartError && error.code === "store_locked") || remaining <= 0) throw error;
					await sleep(Math.min(LOCK_RETRY_MS, remaining));
				}
			}
		} catch (error) {
			await profile?.close();
			if (launch) disposeLaunch(launch);
			await rm(runtimeDir, { recursive: true, force: true });
			throw error;
		}
	}

	/** A handle on an existing Session. Does no I/O: an unknown id fails on the first call (D16). */
	getSession(id: string): Session {
		return new Session(this, id);
	}

	/** The models each provider offers. */
	models(): Promise<ModelSummary[]> {
		return models(this);
	}

	/** Holds every new Turn until `resume`. Running work continues. */
	pause(): Promise<void> {
		return this.#setPaused(true);
	}

	resume(): Promise<void> {
		return this.#setPaused(false);
	}

	async #setPaused(paused: boolean): Promise<void> {
		this.#launch.paused = paused;
		let host = this.#host;
		if (!host) {
			host = await this.#ready();
			if (this.#launch.paused !== paused || host.info.paused === paused) return;
		}
		try {
			await this.#exchange("/v1/control/host-pause", (store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "host_pause",
				store,
				paused,
			} satisfies Schemas["HostPauseRequest"]), false);
		} catch (error) {
			if (!(error instanceof RuiUnavailableError && host.exitObserved.aborted)) throw error;
			await this.#ready();
		}
	}

	/**
	 * Imports a foreign conversation into a fresh Session and seals it. After a lost item reply,
	 * the client checks the next ordinal and resends the item at most once if it is still missing.
	 * To resume an interrupted call, supply the same source and items starting with the first one.
	 */
	importHistory(options: ImportHistoryOptions): Promise<ImportedHistory> {
		const { signal } = options;
		return importHistory((path, build, retry) => this.#exchange(path, build, retry, undefined, undefined, signal), options);
	}

	/**
	 * Lists one MCP server, or every configured server when `server` is omitted, again, and resolves once each list has
	 * landed. Rejects with RuiWaitTimeoutError after 60 s.
	 */
	reloadTools(server?: string): Promise<ToolReloadOutcome[]> {
		return reloadTools(this, server);
	}

	/**
	 * Stops serving app tools and closes the child's stdin. A detached Host also receives SIGTERM.
	 * If the child is still running after 15 s, the client sends SIGKILL and waits for exit.
	 * Forced termination leaves Host cleanup unconfirmed. There is no completion deadline.
	 * After exit the client waits up to 1 s for final stdout, even if the child never became ready.
	 * Repeated calls share one promise. It resolves after the exit event and client cleanup.
	 * Later requests fail with RuiUnavailableError unless the Store has failed.
	 */
	close(): Promise<void> {
		this.#closing ??= this.#close();
		this.#stopServing.abort();
		return this.#closing;
	}

	async #close(): Promise<void> {
		clearTimeout(this.#restart);
		this.#fail(new RuiUnavailableError("the Rui client is closed"));
		const current = this.#current;
		this.#current = undefined;
		try {
			if (!current) return;
			if (current.phase === "starting") current.closing.abort();
			const run = current.phase === "starting" ? await current.run : current.run;
			if (!run) return;
			const { child, exited } = run;
			if (child.exitCode === null && child.signalCode === null) {
				if (current.phase !== "stopping") this.#requestShutdown(child);
				const timer = setTimeout(() => child.kill("SIGKILL"), CLOSE_GRACE_MS);
				await exitHoldingLoop(child, exited);
				clearTimeout(timer);
			}
			await (current.phase === "starting" ? this.#publishExit(run) : current.published);
		} finally {
			await this.#profile?.close();
			disposeLaunch(this.#launch);
			await rm(this.#runtimeDir, { recursive: true, force: true });
		}
	}

	#requestShutdown(child: ChildProcess): void {
		child.stdin?.end();
		if (this.#launch.detached) child.kill("SIGTERM");
	}

	call(path: string, body: string, environment?: Buffer, limits?: ReplyLimits): Promise<Buffer> {
		return this.exchange(path, () => body, environment, limits);
	}

	exchange(path: string, build: (store: string) => string, environment?: Buffer, limits?: ReplyLimits, signal?: AbortSignal): Promise<Buffer> {
		return this.#exchange(path, build, true, environment, limits, signal);
	}

	#exchange(path: string, build: (store: string) => string, retry: boolean, environment?: Buffer, limits?: ReplyLimits, signal?: AbortSignal): Promise<Buffer> {
		if (this.#storeFailed) return Promise.reject(this.#storeFailed);
		if (signal?.aborted) return Promise.reject(signal.reason);
		return new Promise((resolve, reject) => {
			const cancellation = new AbortController();
			const finish = () => {
				if (!this.#exchanges.delete(fail)) return false;
				abort?.[Symbol.dispose]();
				return true;
			};
			const fail = (error: unknown) => {
				if (!finish()) return;
				reject(error);
				cancellation.abort(error);
			};
			const abort = signal && addAbortListener(signal, () => fail(signal.reason));
			this.#exchanges.add(fail);
			void this.#runExchange(path, build, retry, environment, limits, cancellation.signal).then((reply) => {
				if (finish()) resolve(reply);
			}, fail);
		});
	}

	async #runExchange(path: string, build: (store: string) => string, retry: boolean, environment: Buffer | undefined, limits: ReplyLimits | undefined, signal: AbortSignal): Promise<Buffer> {
		let body: string | undefined;
		let retryStart = 0n;
		for (let canRetry = retry; ; canRetry = false) {
			const host = await this.#ready(signal);
			signal.throwIfAborted();
			body ??= build(host.info.store);
			try {
				return await post({
					attempt: this.#profile?.begin(retryStart),
					socketPath: this.#launch.socketPath,
					path,
					body,
					instance: host.instance,
					signal,
					...(environment ? { environment } : {}),
					...(limits ? { limits } : {}),
				});
			} catch (error) {
				if (this.#profile) retryStart = process.hrtime.bigint();
				await this.#retryAfter(host, error, !canRetry, signal);
			}
		}
	}

	async #retryAfter(host: Host, error: unknown, retried: boolean, signal?: AbortSignal): Promise<void> {
		signal?.throwIfAborted();
		this.#checkStoreFence(error);
		if (error instanceof HostFenceReply) {
			await settle(host, signal);
			throw this.#storeFailed ?? error;
		}
		const stopping = error instanceof RuiRequestError && error.code === "host_stopping";
		if (!(error instanceof ConnectionError || stopping)) throw error;
		const gone = await settle(host, signal);
		if (this.#storeFailed) throw this.#storeFailed;
		if (!gone || retried) throw new RuiUnavailableError("the Rui Host did not answer", { cause: error });
	}

	get #host(): Host | undefined {
		return this.#current?.phase === "serving" ? this.#current.run : undefined;
	}

	get pid(): number | undefined {
		return this.#host?.child.pid;
	}

	get hostInfo(): HostInfo | undefined {
		return this.#host?.info;
	}

	#ready(signal?: AbortSignal): Promise<Host> {
		if (this.#storeFailed) return Promise.reject(this.#storeFailed);
		if (signal?.aborted) return Promise.reject(signal.reason);
		if (this.#closing) return Promise.reject(new RuiUnavailableError("the Rui client is closed"));
		const host = this.#host;
		if (host) return Promise.resolve(host);
		const failed = this.#dead;
		if (failed) return Promise.reject(failed);
		this.#restart?.ref();
		return new Promise((resolve, reject) => {
			const cleanup = () => {
				this.#waiters.delete(waiter);
				abort?.[Symbol.dispose]();
				if (this.#waiters.size === 0) this.#restart?.unref();
			};
			const waiter: Waiter = {
				resolve: (host) => { cleanup(); resolve(host); },
				reject: (error) => { cleanup(); reject(error); },
			};
			const abort = signal && addAbortListener(signal, () => waiter.reject(signal.reason));
			this.#waiters.add(waiter);
		});
	}

	#watchFence(child: Child): void {
		void child.fenced.then((cause) => this.#latchStoreFailed(cause));
	}

	#adopt(host: Host): void {
		const phase = this.#storeFailed ? "stopping" : "serving";
		this.#current = { phase, run: host, published: this.#publishExit(host) };
		if (phase === "stopping") return this.#requestShutdown(host.child);
		this.#backoff = FIRST_RESTART_MS;
		for (const waiter of this.#waiters) waiter.resolve(host);
	}

	async #publishExit(child: Child): Promise<void> {
		this.#finishAttempt(await child.retired);
	}

	#finishAttempt(outcome: Retirement | AttemptFailed): void {
		this.#current = undefined;
		if (outcome instanceof AttemptFailed && !this.#storeFailed) this.#rejectRestart(outcome.error);
		if (outcome.exit) this.emit("exit", { ...outcome.exit, restarting: this.#canRestart });
		this.#scheduleRestart();
	}

	#checkStoreFence(error: unknown): void {
		if (this.#storeFailed) throw this.#storeFailed;
		if (error instanceof HostFenceReply && error.kind === "store") throw this.#latchStoreFailed(error);
	}

	#latchStoreFailed(cause: unknown): RuiStoreFailedError {
		if (this.#storeFailed) return this.#storeFailed;
		this.#storeFailed = new RuiStoreFailedError({ cause });
		clearTimeout(this.#restart);
		for (const fail of this.#exchanges) fail(this.#storeFailed);
		this.#fail(this.#storeFailed);
		this.#stopServing.abort(this.#storeFailed);
		return this.#storeFailed;
	}

	#fail(error: Error): void {
		this.follows.fail(error);
		for (const waiter of this.#waiters) waiter.reject(error);
	}

	#watchLine(sessions: readonly string[]): void {
		this.#lineSessions = sessions;
		if (sessions.length === 0) {
			const line = this.#line;
			const opening = this.#opening;
			this.#line = undefined;
			this.#opening = undefined;
			opening?.abort();
			line?.close();
			return;
		}
		if (this.#line) this.#line.watch(sessions);
		else this.#openLine();
	}

	#openLine(): void {
		if (this.#opening) return;
		const opening = new AbortController();
		this.#opening = opening;
		this.#connectLine(opening.signal)
			.catch((error: unknown) => {
				if (!opening.signal.aborted) this.follows.fail(error instanceof Error ? error : new RuiUnavailableError(String(error)));
			})
			.finally(() => {
				if (this.#opening !== opening) return;
				this.#opening = undefined;
				if (this.#lineSessions.length > 0 && !this.#line && !this.#closing && !this.#storeFailed) this.#openLine();
			});
	}

	async #requestLine(host: Host, handler: LineHandler, signal: AbortSignal): Promise<Line> {
		try {
			return await Line.open({
				socketPath: this.#launch.socketPath, instance: host.instance, signal,
				handler: {
					frame: (frame) => {
						if (frame.type === "failed" && frame.code === "store_failed") {
							this.#latchStoreFailed(new RuiUnavailableError("the Rui Host's line reported store_failed"));
						} else handler.frame(frame);
					},
					closed: (line, error) => handler.closed(line, error),
				},
			});
		} catch (error) {
			this.#checkStoreFence(error);
			throw error;
		}
	}

	async #connectLine(signal: AbortSignal): Promise<void> {
		for (let attempt = 1; ; attempt++) {
			const host = await this.#ready(signal);
			try {
				const line = await this.#requestLine(host, this.#lineHandler, signal);
				if (signal.aborted) {
					line.close();
					return;
				}
				if (!line.isOpen) throw new ConnectionError("the line closed while it opened");
				this.#line = line;
				line.watch(this.#lineSessions);
				return;
			} catch (error) {
				if (this.#storeFailed) return;
				await this.#retryAfter(host, error, attempt > 1, signal);
			}
		}
	}

	#lineFrame(frame: LineFrame): void {
		if (frame.type === "changed" || frame.type === "resync" || frame.type === "failed") this.#silentCloses = 0;
		switch (frame.type) {
			case "changed":
				this.follows.nudge(frame.session);
				return;
			case "resync":
				this.follows.nudgeAll();
				return;
			default:
				return;
		}
	}

	#lineClosed(line: Line, error: Error | undefined): void {
		if (this.#line !== line) return;
		this.#line = undefined;
		if (this.#closing || this.#storeFailed || this.#lineSessions.length === 0) return;
		if (error instanceof LineProtocolError) {
			this.follows.fail(new RuiUnavailableError("the Rui Host sent a malformed line frame", { cause: error }));
			return;
		}
		if (++this.#silentCloses > 1) {
			this.follows.fail(new RuiUnavailableError("the Rui Host closed its line twice without a frame"));
			return;
		}
		this.#openLine();
	}

	#rejectRestart(error: Error): void {
		this.#fail(new RuiUnavailableError(`the Rui Host could not restart: ${error.message}`, { cause: error }));
		if (error instanceof RuiUnavailableError || (error instanceof RuiStartError && RETRYABLE_START_CODES.has(error.code))) return;
		this.#dead = new RuiUnavailableError(`the Rui Host cannot restart: ${error.message}`, { cause: error });
		this.#stopServing.abort(this.#dead);
	}

	get #canRestart(): boolean {
		return !this.#closing && !this.#storeFailed && !this.#dead;
	}

	#scheduleRestart(): void {
		if (!this.#canRestart) return;
		const delay = this.#backoff;
		this.#backoff = Math.min(this.#backoff * 2, MAX_RESTART_MS);
		this.#restart = setTimeout(() => void this.#restartNow(), delay);
		if (this.#waiters.size === 0) this.#restart.unref();
	}

	async #restartNow(): Promise<void> {
		if (!this.#canRestart) return;
		let spawned!: (child: Child | undefined) => void;
		const run = new Promise<Child | undefined>((resolve) => (spawned = resolve));
		const closing = new AbortController();
		this.#current = { phase: "starting", run, closing };
		try {
			const host = await start(this.#launch, closing.signal, (child) => {
				if (child) this.#watchFence(child);
				spawned(child);
			});
			if (!this.#closing) this.#adopt(host);
		} catch (failure) {
			if (this.#closing) return;
			this.#finishAttempt(failure instanceof AttemptFailed ? failure : new AttemptFailed(failure as Error, undefined));
			if (this.#closing || this.#canRestart) return;
			await this.#profile?.close();
			disposeLaunch(this.#launch);
		}
	}
}

export const INHERITED_ENVIRONMENT = ["PATH", "HOME", "TMPDIR", ...TRANSPORT_ENVIRONMENT] as const;

export function launchFor(settings: HostSettings, runtimeDir: string, options: ClientOptions = {}): Launch {
	const env: NodeJS.ProcessEnv = Object.create(null);
	for (const name of INHERITED_ENVIRONMENT) {
		const value = process.env[name];
		if (value !== undefined) env[name] = value;
	}
	const { document, interfaceDir, detached } = prepareSettings(settings, runtimeDir, env);
	return {
		binary: resolveBinary(options.binary), document: encodeSettings(document), interfaceDir,
		socketPath: join(runtimeDir, "interface", SOCKET_NAME), env, detached,
	};
}

function disposeLaunch(launch: Launch): void {
	launch.document.fill(0);
	for (const name of Object.keys(launch.env)) delete launch.env[name];
}

async function start(launch: Launch, closing?: AbortSignal, spawned?: (child: Child | undefined) => void): Promise<Host> {
	let child;
	try {
		const args = ["host", "serve", "--settings", "-"];
		if (launch.paused !== undefined) args.push("--paused", String(launch.paused));
		child = spawn(launch.binary, args, {
			env: launch.env,
			stdio: ["pipe", "pipe", "inherit"],
		});
	} catch (error) {
		spawned?.(undefined);
		throw new AttemptFailed(new RuiUnavailableError(`could not start ${launch.binary}`, { cause: error }), undefined);
	}
	const launchError = new Promise<RuiUnavailableError>((done) => child.once("error", (cause) => {
		done(new RuiUnavailableError(`could not start ${launch.binary}: ${cause.message}`, { cause }));
	}));
	if (child.pid === undefined) {
		spawned?.(undefined);
		throw new AttemptFailed(await launchError, undefined);
	}
	const receipt = Buffer.alloc(READINESS_RECEIPT_BYTES);
	let receiptBytes = 0;
	let refusal: RuiStartError | undefined;
	let fence!: (cause: RuiStartError) => void;
	const fenced = new Promise<RuiStartError>((done) => (fence = done));
	const decoder = new StringDecoder("utf8");
	let pending = "";
	let readingLegacyPaths = false;
	const observeLine = (line: string) => {
		if (refusal?.code === "store_fenced") return;
		if (line.startsWith("ready instance=") && (line.includes(" store=/") || line.includes(" socket=/"))) readingLegacyPaths = true;
		if (readingLegacyPaths) {
			readingLegacyPaths = !line.includes(`/${SOCKET_NAME} active_capacity=`);
			return;
		}
		if (!line.includes("rui_start_error")) return;
		const error = startError(line);
		if (!error) return;
		refusal = error;
		if (error.code === "store_fenced") fence(error);
	};
	const announced = new Promise<string>((receive) => child.stdout.on("data", (chunk: Buffer) => {
		if (receiptBytes < receipt.length) {
			receiptBytes += chunk.copy(receipt, receiptBytes, 0, receipt.length - receiptBytes);
			if (receiptBytes === receipt.length) {
				const instance = readinessInstance(receipt);
				if (instance !== undefined) receive(instance);
			}
		}
		const lines = (pending + decoder.write(chunk)).split("\n");
		chunk.fill(0);
		pending = lines.pop() ?? "";
		if (pending.length > MAX_LINE_CHARS) pending = "";
		for (const line of lines) observeLine(line);
	}));
	const outputEnded = new Promise<void>((done) => child.stdout.once("close", () => {
		observeLine(pending + decoder.end());
		done();
	}));
	const exited = new Promise<Exit>((done) => child.once("exit", (code, signal) => done({ code, signal })));
	const exitObserved = observe(exited);
	const outputObserved = observe(outputEnded);
	if (child.stdout instanceof Socket) child.stdout.unref();
	if (child.stdin instanceof Socket) child.stdin.unref();

	const failed = new AbortController();
	void launchError.then((error) => failed.abort(error));
	const exitOrClose = closing ? AbortSignal.any([exitObserved, closing]) : exitObserved;
	const stopped = AbortSignal.any([exitOrClose, failed.signal]);
	const interrupted = new Promise<undefined>((resolve) => addAbortListener(stopped, () => resolve(undefined)));
	let pipeFailure: RuiUnavailableError | undefined;
	const written = writeSettings(child.stdin, launch.document, (cause) => {
		pipeFailure ??= new RuiUnavailableError("could not write the Rui Host settings", { cause });
		failed.abort(pipeFailure);
	});
	const retired = exited.then(async (exit) => {
		await waitForObservation(outputObserved, OUTPUT_GRACE_MS);
		const result = { exit, refusal };
		await written;
		return result;
	});
	const run = { child, exited, retired, fenced };
	spawned?.(run);
	try {
		const ready = Promise.all([announced, written]).then(([instance]) => instance);
		const instance = await Promise.race([ready, interrupted]);
		while (instance !== undefined && !stopped.aborted) {
			const info = await probe(launch, instance, stopped);
			if (info && !stopped.aborted) {
				child.unref();
				return { ...run, instance, info, exitObserved };
			}
			await waitForObservation(stopped, READY_POLL_MS);
		}
	} catch (error) {
		if (error !== stopped.reason) failed.abort(error);
	} finally {
		receipt.fill(0);
	}
	const reason: unknown = failed.signal.reason;
	const disconnect = reason instanceof ConnectionError ? reason : undefined;
	if (pipeFailure && reason === pipeFailure) await waitForObservation(exitOrClose, PIPE_FAILURE_GRACE_MS);
	if (disconnect || (reason instanceof HostFenceReply && reason.kind === "dispatch")) await waitForObservation(exitOrClose, CLOSE_GRACE_MS);
	const failure = disconnect && exitObserved.aborted
		? new RuiUnavailableError("the Rui Host exited during its readiness probe", { cause: disconnect.cause })
		: disconnect?.cause ?? reason;
	if (!exitOrClose.aborted) child.kill("SIGKILL");
	const result = await retired;
	const { code, signal } = result.exit;
	const cause = failure instanceof Error ? failure : pipeFailure;
	throw new AttemptFailed(result.refusal ?? cause ?? new RuiUnavailableError(`rui exited before it was ready (code ${code}, signal ${signal})`), result.exit);
}

function writeSettings(input: Writable, document: Buffer, fail: (cause: unknown) => void): Promise<void> {
	input.on("error", fail);
	return new Promise((done) => {
		const bytes = Buffer.from(document);
		const closed = () => finish(new Error("the Host closed stdin before the settings write completed"));
		const finish = (error?: unknown) => {
			input.off("close", closed);
			bytes.fill(0);
			if (error != null) fail(error);
			done();
		};
		input.once("close", closed);
		try {
			input.write(bytes, finish);
		} catch (error) {
			finish(error);
		}
	});
}

function observe(done: Promise<unknown>): AbortSignal {
	const observed = new AbortController();
	void done.then(() => observed.abort());
	return observed.signal;
}

async function settle(host: Host, signal?: AbortSignal): Promise<boolean> {
	const gone = await waitForObservation(host.exitObserved, CLOSE_GRACE_MS, signal);
	if (gone) await host.retired;
	return gone;
}

function waitForObservation(observed: AbortSignal, ms: number, signal?: AbortSignal): Promise<boolean> {
	signal?.throwIfAborted();
	if (observed.aborted) return Promise.resolve(true);
	const interruption = signal ? AbortSignal.any([observed, signal]) : observed;
	return new Promise((resolve, reject) => {
		const timer = setTimeout(() => {
			interruption.removeEventListener("abort", wake);
			resolve(false);
		}, ms);
		const wake = () => {
			clearTimeout(timer);
			if (signal?.aborted) reject(signal.reason);
			else resolve(true);
		};
		interruption.addEventListener("abort", wake, { once: true });
	});
}

async function createInterfaceAlias(launch: Launch): Promise<void> {
	const dir = launch.interfaceDir;
	const target = typeof dir === "string" ? dir : Buffer.from(dir.hex, "hex");
	// Node: the socket API takes string paths only.
	await symlink(target, dirname(launch.socketPath));
}

async function probe(launch: Launch, instance: string, signal: AbortSignal): Promise<HostInfo | undefined> {
	await (launch.aliasReady ??= createInterfaceAlias(launch));
	const body = JSON.stringify({
		version: WIRE_VERSION,
		kind: "host_info",
		store: "",
	} satisfies Schemas["HostInfoRequest"]);
	const reply = await post({ socketPath: launch.socketPath, path: "/v1/host-info", body, instance, signal }).catch((error: unknown) => {
		if (!(error instanceof ConnectionError && error.cause instanceof Error)) throw error;
		switch ("code" in error.cause ? error.cause.code : undefined) {
			case "ENOENT": return undefined;
			case "ECONNREFUSED":
			case "ECONNRESET":
			case "ECONNABORTED":
			case "EPIPE": throw error;
			default: throw error.cause;
		}
	});
	if (reply === undefined) return undefined;
	const info = JSON.parse(reply.toString("utf8")) as HostInfo;
	if (info.instance !== instance) throw new RuiUnavailableError("the Host socket did not match the started child's readiness instance");
	if (info.version !== WIRE_VERSION) throw new RuiUnavailableError("The Host wire version does not match this client. Use a matching Rui binary.");
	return info;
}

export function encodeSettings(document: Schemas["HostSettings"]): Buffer {
	const json = Buffer.from(JSON.stringify(document));
	try {
		const out = Buffer.alloc(4 + json.length);
		out.writeUInt32BE(json.length, 0);
		json.copy(out, 4);
		return out;
	} finally {
		json.fill(0);
	}
}

export function readinessInstance(prefix: Buffer): string | undefined {
	if (prefix.length !== READINESS_RECEIPT_BYTES) return undefined;
	return /^ready instance=([0-9a-f]{32}) $/.exec(prefix.toString("latin1"))?.[1];
}

export function startError(line: string): RuiStartError | undefined {
	try {
		const parsed: Partial<Schemas["StartError"]> | null = JSON.parse(line);
		const refusal = parsed?.rui_start_error;
		if (refusal && typeof refusal.code === "string") {
			return new RuiStartError(refusal.code, typeof refusal.message === "string" ? refusal.message : refusal.code);
		}
	} catch {
	}
	return undefined;
}

function exitHoldingLoop(child: ChildProcess, exited: Promise<Exit>): Promise<Exit> {
	child.ref();
	return exited;
}

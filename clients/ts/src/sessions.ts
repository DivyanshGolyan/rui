import { readDiagnostics, type DiagnosticSelector, type DiagnosticPage } from "./diagnostics.ts";
import { searchSessions, type SessionSearchRequest, type SessionSearchPage } from "./session-search.ts";
import { randomUUID } from "node:crypto";

import type { SESSION_UPDATE_FIELDS } from "./session-update.ts";
import { createdSessionId, mutate } from "./mutation.ts";
import type { Follows } from "./follow.ts";
import { RuiRequestError, RuiWaitTimeoutError, type RequestRejectionCode } from "./errors.ts";
import { servedWork, listActivity, watchActivity, searchActivity, type ActivitySearchEntry, type SearchActivityOptions, readContent, readContentBytes, type ContentOptions, type FeedEntry, type ListActivityOptions, type WatchOptions } from "./feed.ts";
import { readPartBytes, type AvailableContent } from "./parts.ts";
import { WIRE_VERSION, type ReplyLimits } from "./transport.ts";
import type { components } from "./wire.ts";

export interface Link {
	readonly follows?: Follows;
	exchange(path: string, build: (store: string) => string, environment?: Buffer, limits?: ReplyLimits, signal?: AbortSignal): Promise<Buffer>;
}

type Schemas = components["schemas"];
type SessionEffort = Schemas["PreferencesShape"]["reasoning_effort"];
export type ActionStatus = Schemas["ReadActionReply"];
export type ActionSelection = Extract<Schemas["ActionBackgroundReply"]["answer"], { status: "accepted" }>["action_selection"];

/** An app tool a lane root declares: a tool its caller runs, served to the model beside the Host's own tools. */
export interface AppToolSpec {
	/** 1 to 64 ASCII letters, digits, `_` or `-`; not a built-in tool's name. */
	name: string;
	/** 1 to 200 bytes of valid UTF-8. */
	description: string;
	/** The JSON Schema object of the tool's input. */
	inputSchema: Record<string, unknown>;
	/** `safe` lets the Host repeat a call that did not finish; `unsafe` (the default) never repeats one. */
	replay?: "safe" | "unsafe";
	/** Repeats a safe call may take, 0 to 16. Only a safe tool has repeats; the default is 3. */
	restartLimit?: number;
	/** Milliseconds an unclaimed call waits, 1000 to 3600000. The default is 900000. */
	waitMs?: number;
}

/** Session settings. The Host resolves omitted creation settings. */
export interface SessionSpec {
	/** The Session Workspace, fixed for its life. Root creation requires it; children inherit it. */
	workspace?: string;
	/** A served connection name. Switching API formats is allowed if the connection supports the Session's tools and any persistent reasoning client clock. */
	connection?: NonNullable<Schemas["AgentSpec"]["connection"]>;
	/** Creation requires a model, supplied directly or by a preset. May change later; a new connection must offer the Session's tools. */
	model: string;
	instructions?: string;
	/** JSON output schema object; `null` clears it. */
	outputSchema?: Record<string, unknown> | null;
	/** Configured allowed tool names, such as `bash` and `web_search`. */
	tools?: readonly string[];
	/** Loaded tool intent within `tools`; each Operation freezes its effective model offer. */
	loadedTools?: readonly string[];
	/** Tokens reserved for model output; null clears the override. */
	outputReservation?: number | null;
	permissionMode?: "ask" | "bypass";
	/** Reasoning effort. `null` requests the Host default for the selected model. */
	effort?: SessionEffort | null;
	/** Compact the conversation at this many tokens. `null` requests the Host default. */
	compactAt?: number | null;
	/** Compact by asking the model for a summary under these instructions; `null` compacts the provider's way. */
	compactionInstructions?: string | null;
	/** The app's own flat object of strings, sent as `dev.rui/sessionMetadata` on every MCP call. An agent's child carries its parent's. */
	metadata?: Record<string, string> | null;
	/** Soft creation preferences, used when no stronger setting applies. */
	preferences?: { reasoningEffort?: NonNullable<SessionEffort>; permissionMode?: "ask" | "bypass" };
	/** A name shown in lists. `null` clears it. */
	label?: string | null;
	/** The app tools a lane root declares; `[]` clears them. A child Session cannot declare them. */
	appTools?: readonly AppToolSpec[];
}

/** Session settings supplied by a connect-time preset. */
export type AgentSpec = SessionSpec;

type CreationSettings = (SessionSpec & { preset?: never }) | (Partial<SessionSpec> & { preset: string });

/** Creation needs a model, directly or from a preset. Roots carry a Workspace; children inherit it. */
export type SessionCreate = CreationSettings & (
	| { workspace: string; parent?: never }
	| { preset: string; parent?: never }
	| {
		/** Create an attached child, inheriting provider, Workspace and Bash environment. */
		parent: string;
		workspace?: never;
		connection?: never;
		appTools?: never;
	}
);

/** The settings `update` may change: everything but the ones fixed at creation. */
export type SessionUpdate = Partial<Pick<SessionSpec, typeof SESSION_UPDATE_FIELDS[number]>>;

const creationOnly = {
	workspace: "workspace_is_immutable",
	parent: "parent_on_update",
	preferences: "preferences_on_update",
} satisfies Record<Exclude<keyof Schemas["Configuration"], keyof SessionUpdate>, RequestRejectionCode>;

export interface WriteOptions {
	/** Optional caller-supplied key for replay. Takes precedence over `idempotencyKey`. */
	key?: string;
	/** Required on `create` and `send`, built as `kind:driftId`. Other writes get a fresh UUIDv4 when it is left out (D123). */
	idempotencyKey?: string;
}

export interface SendOptions {
	idempotencyKey: string;
	/** The environment Bash runs in. Defaults to empty: the caller's own never reaches Bash (D121). */
	env?: Record<string, string>;
}

export type SessionArchiveState = CurrentReport["archive_state"];

export interface ListSessionsOptions {
	/** Defaults to active, including Sessions still settling an archive request. */
	archive?: Schemas["ListSessionsRequest"]["archive"];
}

export interface SessionArchiveResult {
	archived: boolean;
	/** Accepted intent can remain pending until stopped work has really settled. */
	completion: "pending" | "completed";
}

export type SessionPinResult = Pick<Extract<Schemas["SessionPinReply"]["answer"], { status: "accepted" }>, "pinned">;

export interface ServedWork {
	canStop: boolean;
	decide: string | null;
	interruptTarget: InterruptTarget | null;
	/** The Host-served retry offer for the observed failure. */
	retryOffer: Schemas["WorkActionsJson"]["retry_offer"];
}

export interface SessionSummary extends ServedWork {
	/** Decimal times and counts remain lossless strings. */
	stateChangeAt: Schemas["SessionRow"]["state_change_at"];
	subtreeStateChangeAt: Schemas["SessionRow"]["subtree_state_change_at"];
	descendantCount: Schemas["SessionRow"]["descendant_count"];
	descendantNeedsYouCount: Schemas["SessionRow"]["descendant_needs_you_count"];
	id: string;
	label: string | null;
	/** The Session's work state, such as `idle`, `working` or `approval`. */
	state: string;
	archiveState: SessionArchiveState;
	parent: string | null;
	/** Session that started this Session, including a detached agent. */
	creator: Schemas["SessionRow"]["creator"];
}

type CurrentReport = Extract<Schemas["InspectSessionReply"], { profile: "current"; work: unknown }>;

/** The observed Turn and Operation IDs as decimal strings. */
export interface InterruptTarget { turn: string; operation: string }

/** Current Host facts. Decimal counts, times and IDs remain lossless strings. */
export interface SessionStatus extends ServedWork {
	archiveState: SessionArchiveState;
	/** `working` includes owed attached-tree work, including unpublished child endings. */
	state: CurrentReport["work"]["state"]["kind"];
	since: CurrentReport["work"]["state"]["since"];
	turn: CurrentReport["work"]["turn"];
	operation: CurrentReport["work"]["operation"];
	/** The Host-served target for interrupting the observed model call. */
	interruptTarget: InterruptTarget | null;
	pendingMessages: CurrentReport["pending_messages"];
	parent: CurrentReport["session"]["parent"];
	label: CurrentReport["session"]["label"];
	model: CurrentReport["session"]["model"];
	effort: CurrentReport["session"]["reasoning_effort"];
	/** Configured allowed tool names. */
	tools: CurrentReport["session"]["tools"];
	/** Loaded tool intent; an active Operation keeps its frozen model offer. */
	loadedTools: CurrentReport["session"]["loaded_tools"];
	/** Names of the app tools this Session's lane declared. */
	appTools: CurrentReport["session"]["app_tools"];
	permissionMode: CurrentReport["session"]["permission_mode"];
	latestOutcome: CurrentReport["work"]["latest_outcome"];
}

export interface ModelSummary {
	connection: string;
	id: string;
	known: boolean;
	/** Connections that refused this model at their current epoch (docs/contracts/inspection.md). */
	refused: string[];
}

function appToolRecord(tool: AppToolSpec): NonNullable<Schemas["Configuration"]["appTools"]>[number] {
	return {
		name: tool.name,
		description: tool.description,
		input_schema: tool.inputSchema,
		...(tool.replay === undefined ? {} : { replay: tool.replay }),
		...(tool.restartLimit === undefined ? {} : { restart_limit: tool.restartLimit }),
		...(tool.waitMs === undefined ? {} : { wait_ms: tool.waitMs }),
	};
}

export function agentSpec(spec: Partial<SessionSpec>): Schemas["Configuration"] {
	return {
		...(spec.workspace === undefined ? {} : { workspace: spec.workspace }),
		...(spec.connection === undefined ? {} : { connection: spec.connection }),
		...(spec.model === undefined ? {} : { model: spec.model }),
		...(spec.instructions === undefined ? {} : { instructions: spec.instructions }),
		...(spec.tools === undefined ? {} : { tools: [...new Set(spec.tools)].sort() }),
		...(spec.loadedTools === undefined ? {} : { loadedTools: [...new Set(spec.loadedTools)].sort() }),
		...(spec.permissionMode === undefined ? {} : { permissionMode: spec.permissionMode }),
		...(spec.outputSchema === undefined ? {} : { outputSchema: spec.outputSchema }),
		...(spec.compactAt === undefined ? {} : { compactAt: spec.compactAt }),
		...(spec.compactionInstructions === undefined ? {} : { compactionInstructions: spec.compactionInstructions }),
		...(spec.metadata === undefined ? {} : { metadata: spec.metadata }),
		...(spec.outputReservation === undefined ? {} : { outputReservation: spec.outputReservation }),
		...(spec.effort === undefined ? {} : { effort: spec.effort }),
		...(spec.label === undefined ? {} : { label: spec.label }),
		...(spec.appTools === undefined ? {} : { appTools: spec.appTools.map(appToolRecord) }),
		...(spec.preferences === undefined ? {} : { preferences: {
			...(spec.preferences.reasoningEffort === undefined ? {} : { reasoning_effort: spec.preferences.reasoningEffort }),
			...(spec.preferences.permissionMode === undefined ? {} : { permission_mode: spec.preferences.permissionMode }),
		} }),
	};
}

function configureRequest(key: string, session: string, spec: Partial<SessionSpec> & { preset?: string; parent?: string }) {
	const { parent, preset } = spec;
	const configuration: Schemas["Configuration"] = JSON.parse(JSON.stringify({
		...agentSpec(spec), ...(parent === undefined ? {} : { parent }),
	}));
	return {
		kind: "configure", key, session, configuration,
		...(preset === undefined ? {} : { preset }),
	} satisfies Omit<Schemas["ConfigureRequest"], "version" | "store">;
}

function key(options: WriteOptions | undefined): string {
	return options?.key ?? options?.idempotencyKey ?? randomUUID();
}

function parse<T>(reply: Buffer): T {
	return JSON.parse(reply.toString("utf8")) as T;
}

export function environmentBytes(env: Record<string, string> | undefined): Buffer {
	const forwarded = Object.entries(env ?? {}).filter(
		([name, entry]) => name !== "" && !name.startsWith("RUI_") && !/[=\0]/.test(name) && !entry.includes("\0"),
	);
	return Buffer.from(forwarded.map(([name, entry]) => `${name}=${entry}\0`).join(""), "utf8");
}

export class Session {
	readonly #link: Link;
	#interruptTarget: InterruptTarget | null = null;
	readonly id: string;

	constructor(link: Link, id: string) {
		this.#link = link;
		this.id = id;
	}

	/** Read safe diagnostic facts for this Session without exporting raw provider responses. */
	diagnostics(selector: DiagnosticSelector = { kind: "list" }, options?: { signal?: AbortSignal }): Promise<DiagnosticPage> {
		return readDiagnostics(this.#link, this.id, selector, options?.signal);
	}

	/**
	 * The Session's feed, in order, as an async iterator (D9). Without `follow`
	 * it ends at the current end. With it, the iterator is `watch`.
	 */
	listActivity(options?: ListActivityOptions): AsyncGenerator<FeedEntry, void, undefined> {
		return listActivity(this.#link, this.id, options, (target) => { this.#interruptTarget = target; });
	}

	/**
	 * Follows the Session's feed from `after`, yielding each new entry once and in order. The Host's line nudges
	 * this client when the Session commits; the iterator reads only then, so an idle Session makes no requests.
	 * Every watcher of this client shares one line. `signal` abort ends the iterator, even while it waits.
	 */
	watch(options?: WatchOptions): AsyncGenerator<FeedEntry, void, undefined> {
		return watchActivity(this.#link, this.id, options, (target) => { this.#interruptTarget = target; });
	}

	/** Search public feed text newest first, with bounded snippets. */
	searchActivity(query: string, options?: SearchActivityOptions): AsyncGenerator<ActivitySearchEntry, void, undefined> {
		return searchActivity(this.#link, this.id, query, options);
	}

	/** The whole text of an entry (D134). Past about 512 MiB a string cannot hold it and this throws: use `readContentBytes`. */
	readContent(entry: Pick<FeedEntry, "position" | "ordinal">, options?: ContentOptions): Promise<string> {
		return readContent(this.#link, this.id, entry, options);
	}

	/** The whole text of an entry as UTF-8 bytes, up to the Host's limit of about 1 GiB. */
	readContentBytes(entry: Pick<FeedEntry, "position" | "ordinal">, options?: ContentOptions): Promise<Buffer> {
		return readContentBytes(this.#link, this.id, entry, options);
	}

	/** The exact bytes of one part of a parts entry; rejects with `TypeError` for an entry whose content is not parts, unavailable included. */
	async readPart(entry: { content: AvailableContent | null }, ordinal: number): Promise<Buffer> {
		if (entry.content?.type !== "parts") throw new TypeError("entry content is not parts");
		return readPartBytes(this.#link, this.id, entry.content.owner, ordinal);
	}

	/** A Current report's summary (D12). A separate ending is not reported. */
	async status(): Promise<SessionStatus> {
		const reply = parse<Extract<Schemas["InspectSessionReply"], { profile: "current" }>>(
			await this.#link.exchange("/v1/inspect-session", (store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "inspect_session",
				store,
				session: this.id,
			} satisfies Schemas["InspectSessionRequest"])),
		);
		if (reply.session === null) throw new RuiRequestError("invocation_error", "session_not_found");
		const served = servedWork(reply.work);
		this.#interruptTarget = served.interruptTarget === null ? null : { ...served.interruptTarget };
		return {
			archiveState: reply.archive_state,
			state: reply.work.state.kind,
			since: reply.work.state.since,
			turn: reply.work.turn,
			operation: reply.work.operation,
			...served,
			pendingMessages: reply.pending_messages,
			parent: reply.session.parent,
			label: reply.session.label,
			model: reply.session.model,
			effort: reply.session.reasoning_effort,
			tools: reply.session.tools,
			loadedTools: reply.session.loaded_tools,
			appTools: reply.session.app_tools,
			permissionMode: reply.session.permission_mode,
			latestOutcome: reply.work.latest_outcome,
		};
	}

	/** Sends a Message. The receipt is its admission number; the answer arrives in the feed (D8). */
	async send(text: string, { idempotencyKey, env }: SendOptions): Promise<{ messageId: string }> {
		return mutate(this.#link, {
			kind: "message", key: idempotencyKey, session: this.id, text: { state: "value", value: text },
		}, environmentBytes(env));
	}

	/** Changes settings. Omitted fields stay as they are. Resolves once the Host accepted the change (D7). */
	async update(fields: SessionUpdate, options?: WriteOptions): Promise<void> {
		if (this.id === "") throw new RuiRequestError("invocation_error", "invalid_session_reference");
		const request = configureRequest(key(options), this.id, fields);
		if (request.preset !== undefined) throw new RuiRequestError("invocation_error", "preset_on_update");
		for (const [name, code] of Object.entries(creationOnly)) {
			if (Object.hasOwn(request.configuration, name)) throw new RuiRequestError("invocation_error", code);
		}
		await mutate(this.#link, request);
	}

	/** Stops the current and queued work. The Session stays usable (D14). */
	async stop(options?: WriteOptions): Promise<void> {
		return mutate(this.#link, { kind: "session_stop", key: key(options), session: this.id });
	}

	/** Stops work and archives after real settlement, using one durable intent. */
	archive(options?: WriteOptions): Promise<SessionArchiveResult> {
		return this.#setArchived(true, options);
	}

	/** Restores organization only. Previously stopped work is never resumed. */
	unarchive(options?: WriteOptions): Promise<SessionArchiveResult> {
		return this.#setArchived(false, options);
	}

	async #setArchived(archived: boolean, options?: WriteOptions): Promise<SessionArchiveResult> {
		return mutate(this.#link, { kind: "session_archive", key: key(options), session: this.id, archived });
	}

	/** Pins this Session without starting or interrupting work. Repeated pins preserve its position. */
	pin(options?: WriteOptions): Promise<SessionPinResult> {
		return this.#setPinned(true, options);
	}

	/** Removes this Session's pin without changing its work. */
	unpin(options?: WriteOptions): Promise<SessionPinResult> {
		return this.#setPinned(false, options);
	}

	async #setPinned(pinned: boolean, options?: WriteOptions): Promise<SessionPinResult> {
		return mutate(this.#link, { kind: "session_pin", key: key(options), session: this.id, pinned });
	}

	/** Releases the original call with an immutable receipt. Poll `readAction` for the sole final result. */
	async backgroundAction(action: string, options?: WriteOptions): Promise<ActionSelection> {
		return mutate(this.#link, { kind: "action_background", key: key(options), session: this.id, action });
	}

	/** Selects an owned Action for stop. Reuse the key to recover a lost reply. */
	async stopAction(action: string, options?: WriteOptions): Promise<string | null> {
		return mutate(this.#link, { kind: "action_stop", key: key(options), session: this.id, action });
	}

	/** Reads an owned Action. Acceptance and attempted state do not assert a running process. */
	async readAction(action: string, offset = "0", after = "0"): Promise<ActionStatus> {
		return parse<ActionStatus>(await this.#link.exchange("/v1/read-action", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "read_action", store, session: this.id, action, offset, after,
		} satisfies Schemas["ReadActionRequest"])));
	}

	/** Interrupt an observed target with one keyed request. Reuse the key to replay its answer.
	 * `operation_resolved` and `target_mismatch` resolve without effect. With no target, use this handle's
	 * last status or feed observation; send nothing when it had no interrupt target.
	 * Neither form reads first.
	 */
	interrupt(target: InterruptTarget, options?: WriteOptions): Promise<void>;
	interrupt(options?: WriteOptions): Promise<void>;
	async interrupt(targetOrOptions?: InterruptTarget | WriteOptions, options?: WriteOptions): Promise<void> {
		const explicit = targetOrOptions !== undefined && "turn" in targetOrOptions;
		const target = explicit ? targetOrOptions : this.#interruptTarget;
		if (target === null) return;
		const { turn, operation } = target;
		const idempotencyKey = key(explicit ? options : targetOrOptions);
		try {
			await mutate(this.#link, {
				kind: "model_interruption", key: idempotencyKey, target: { session: this.id, turn, operation },
			});
		} catch (error) {
			const gone = error instanceof RuiRequestError && (error.code === "operation_resolved" || error.code === "target_mismatch");
			if (!gone) throw error;
		}
	}

	/** Answers an approval. `requestId` is the Action id of the `approval_requested` entry (D15). */
	async decide(requestId: string, decision: "allow" | "deny", options?: WriteOptions): Promise<void> {
		return mutate(this.#link, {
			kind: "permission_decision", key: key(options), session: this.id, action: requestId,
			decision: decision === "allow" ? "allow_once" : "deny",
		});
	}
}

export class Sessions {
	readonly #link: Link;

	constructor(link: Link) {
		this.#link = link;
	}

	/** Creates a Session. The key is required: a repeat returns the same Session (D7, D17). */
	async create(spec: SessionCreate, options: { idempotencyKey: string }): Promise<Session> {
		const id = await mutate(this.#link, configureRequest(options.idempotencyKey, "", spec));
		return new Session(this.#link, id);
	}

	/** Look up an accepted `sessions.create` by key. Returns undefined for an absent key, a rejection or a different command. */
	async createdBy(key: string, signal?: AbortSignal): Promise<Session | undefined> {
		const id = await createdSessionId(this.#link, key, signal);
		return id === undefined ? undefined : new Session(this.#link, id);
	}

	/** Find one page of public Activity across this Store's Sessions. */
	search(request: SessionSearchRequest, options?: { signal?: AbortSignal }): Promise<SessionSearchPage> {
		return searchSessions(this.#link, request, options?.signal);
	}

	/** Configured Sessions, newest first; archived Sessions are hidden by default. */
	async list(options?: ListSessionsOptions): Promise<SessionSummary[]> {
		const archive = options?.archive ?? "active";
		const summaries: SessionSummary[] = [];
		let before = "0";
		for (;;) {
			const wireBefore = before;
			const page = parse<Exclude<Schemas["ListSessionsReply"], { next: { more_above: boolean } }>>(
				await this.#link.exchange(
					"/v1/list-sessions",
					(store) => JSON.stringify({
						version: WIRE_VERSION,
						kind: "list_sessions",
						store,
						workspace: null,
						archive,
						before: wireBefore,
					} satisfies Schemas["ListSessionsRequest"]),
				),
			);
			for (const row of page.sessions) {
				summaries.push({
					id: row.reference, label: row.label, state: row.work.state.kind, ...servedWork(row.work), archiveState: row.archive_state, parent: row.parent, creator: row.creator,
					stateChangeAt: row.state_change_at, subtreeStateChangeAt: row.subtree_state_change_at,
					descendantCount: row.descendant_count, descendantNeedsYouCount: row.descendant_needs_you_count,
				});
			}
			if (page.next === null || !("before" in page.next)) return summaries;
			before = page.next.before;
		}
	}
}

export async function models(link: Link): Promise<ModelSummary[]> {
	const reply = parse<Schemas["ModelListReply"]>(
		await link.exchange("/v1/model-list", (store) => JSON.stringify({
			version: WIRE_VERSION,
			kind: "model_list",
			store,
		} satisfies Schemas["ModelListRequest"])),
	);
	return reply.connections.flatMap((entry) => entry.models.map((model) => ({ connection: entry.connection, id: model.id, known: model.known, refused: model.refused })));
}

export async function setPaused(link: Link, paused: boolean): Promise<void> {
	await link.exchange("/v1/control/host-pause", (store) => JSON.stringify({
		version: WIRE_VERSION,
		kind: "host_pause",
		store,
		paused,
	} satisfies Schemas["HostPauseRequest"]));
}

const RELOAD_POLL_MS = 250;
const RELOAD_WAIT_MS = 60_000;

export interface ToolReloadOutcome {
	server: string;
	/** The first result observed for this request, including a startup list after a Host restart. */
	outcome: "listed" | "failed";
	tools: number;
	/** Number of listed tools omitted from the offered set. */
	leftOut: number;
}

type ToolListing = Schemas["ToolsReloadReply"]["asked"][number] | ToolReloadOutcome;

export async function reloadTools(link: Link, server?: string): Promise<ToolReloadOutcome[]> {
	const reply = parse<Schemas["ToolsReloadReply"]>(
		await link.exchange("/v1/control/tools-reload", (store) => JSON.stringify({
			version: WIRE_VERSION,
			kind: "tools_reload",
			store,
			...(server === undefined ? {} : { server }),
		} satisfies Schemas["ToolsReloadRequest"])),
	);
	if (reply.asked.length === 0) return [];
	const deadline = performance.now() + RELOAD_WAIT_MS;
	const remainingMs = () => Math.ceil(deadline - performance.now());
	let listings: ToolListing[] = reply.asked;
	const timeout = () => {
		const pending = listings.filter((listing) => "generation" in listing);
		return new RuiWaitTimeoutError(`MCP tool lists still pending after 60 seconds: ${pending.map((ask) => ask.server).join(", ")}`);
	};
	const controller = new AbortController();
	let timer: NodeJS.Timeout | undefined;
	const abortAtDeadline = () => {
		const delay = remainingMs();
		if (delay > 0) timer = setTimeout(abortAtDeadline, delay);
		else controller.abort(timeout());
	};
	abortAtDeadline();
	try {
		while (remainingMs() > 0) {
			const status = await readToolsStatus(link, controller.signal);
			if (remainingMs() <= 0) break;
			if (status !== undefined) {
				listings = listings.map((listing) => observeListing(listing, reply.instance, status));
				if (listings.every((listing) => "outcome" in listing)) return listings;
			}
			const delay = Math.min(RELOAD_POLL_MS, remainingMs());
			if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
		}
		throw timeout();
	} finally {
		clearTimeout(timer);
	}
}

export async function readToolsStatus(link: Link, signal?: AbortSignal): Promise<Schemas["ToolsStatusReply"] | undefined> {
	try {
		return parse<Schemas["ToolsStatusReply"]>(
			await link.exchange("/v1/tools-status", (store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "tools_status",
				store,
			} satisfies Schemas["ToolsStatusRequest"]), undefined, undefined, signal),
		);
	} catch (error) {
		if (error instanceof RuiRequestError && error.type === "busy") return undefined;
		throw error;
	}
}

function observeListing(listing: ToolListing, reloadInstance: string, status: Schemas["ToolsStatusReply"]): ToolListing {
	if ("outcome" in listing) return listing;
	const row = status.servers.find((entry) => entry.server === listing.server);
	if (row === undefined) throw invalidToolsReply();
	const generation = status.instance === reloadInstance ? BigInt(listing.generation) : 1n;
	if (BigInt(row.finished) < generation) return listing;
	if (row.last === "never") throw invalidToolsReply();
	return { server: listing.server, outcome: row.last, tools: Number(row.tools), leftOut: Number(row.left_out) };
}

function invalidToolsReply(): RuiRequestError {
	return new RuiRequestError("invocation_error", "invalid_response");
}

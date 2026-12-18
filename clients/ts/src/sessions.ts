import { readDiagnostics, type DiagnosticSelector, type DiagnosticPage } from "./diagnostics.ts";
import { searchSessions, type SessionSearchRequest, type SessionSearchPage } from "./session-search.ts";
import { randomUUID } from "node:crypto";

import type { Follows } from "./follow.ts";
import { RuiRequestError, RuiWaitTimeoutError, type RequestAnswer } from "./errors.ts";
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
type Preferences<Effort> = { reasoningEffort?: Effort; permissionMode?: "ask" | "bypass" };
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
	/** A served connection name. May change later only to another served connection of the same wire format. */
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
	preferences?: Preferences<NonNullable<SessionEffort>>;
	/** A name shown in lists. `null` clears it. */
	label?: string | null;
	/** The app tools a lane root declares; `[]` clears them. A child Session cannot declare them. */
	appTools?: readonly AppToolSpec[];
}

/** Connect-time presets use the narrower start_agent effort choices. */
export interface AgentSpec extends SessionSpec {
	effort?: Schemas["AgentSpec"]["effort"];
	preferences?: Preferences<NonNullable<Schemas["AgentSpec"]["effort"]>>;
}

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
	}
);

/** The settings `update` may change: everything but the ones fixed at creation. */
export type SessionUpdate = Partial<Pick<SessionSpec, "model" | "instructions" | "outputSchema" | "tools" | "permissionMode" | "effort" | "compactAt" | "label" | "loadedTools" | "outputReservation" | "appTools" | "compactionInstructions" | "metadata">>;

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

function configureBody(key: string, session: string, spec: Partial<SessionSpec> & { preset?: string; parent?: string }): (store: string) => string {
	const { parent, preset } = spec;
	const configuration: Schemas["Configuration"] = JSON.parse(JSON.stringify({
		...agentSpec(spec), ...(parent === undefined ? {} : { parent }),
	}));
	return (store) => JSON.stringify({
		version: WIRE_VERSION,
		kind: "configure",
		store,
		key,
		session,
		configuration,
		...(preset === undefined ? {} : { preset }),
	} satisfies Schemas["ConfigureRequest"]);
}

function key(options: WriteOptions | undefined): string {
	return options?.key ?? options?.idempotencyKey ?? randomUUID();
}

function parse<T>(reply: Buffer): T {
	return JSON.parse(reply.toString("utf8")) as T;
}

function accepted<A extends RequestAnswer>(answer: A): Extract<A, { status: "accepted" }> {
	if (answer.status !== "accepted")
		throw new RuiRequestError(answer.status, answer.code, "message" in answer ? answer.message : undefined, "missing" in answer ? answer.missing : undefined);
	return answer as Extract<A, { status: "accepted" }>;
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
		const body = (store: string) =>
			JSON.stringify({
				version: WIRE_VERSION,
				kind: "message",
				store,
				key: idempotencyKey,
				session: this.id,
				text: { state: "value", value: text },
			} satisfies Schemas["MessageRequest"]);
		const reply = parse<Schemas["MessageReply"]>(await this.#link.exchange("/v1/message", body, environmentBytes(env)));
		const messageId = accepted(reply.answer).admission;
		return { messageId };
	}

	/** Changes settings. Omitted fields stay as they are. Resolves once the Host accepted the change (D7). */
	async update(fields: SessionUpdate, options?: WriteOptions): Promise<void> {
		const idempotencyKey = key(options);
		const reply = parse<Schemas["ConfigureReply"]>(
			await this.#link.exchange("/v1/configure", configureBody(idempotencyKey, this.id, fields)),
		);
		accepted(reply.answer);
	}

	/** Stops the current and queued work. The Session stays usable (D14). */
	async stop(options?: WriteOptions): Promise<void> {
		const idempotencyKey = key(options);
		const body = (store: string) =>
			JSON.stringify({
				version: WIRE_VERSION,
				kind: "session_stop",
				store,
				key: idempotencyKey,
				session: this.id,
			} satisfies Schemas["SessionStopRequest"]);
		accepted(parse<Schemas["SessionStopReply"]>(await this.#link.exchange("/v1/control/session-stop", body)).answer);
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
		const idempotencyKey = key(options);
		const reply = parse<Schemas["SessionArchiveReply"]>(await this.#link.exchange(
			"/v1/control/session-archive",
			(store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "session_archive",
				store,
				key: idempotencyKey,
				session: this.id,
				archived,
			} satisfies Schemas["SessionArchiveRequest"]),
		));
		const answer = accepted(reply.answer);
		const completion = reply.completion.status;
		if (completion === "unavailable") throw new RuiRequestError("invocation_error", "invalid_response");
		return { archived: answer.archived, completion };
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
		const idempotencyKey = key(options);
		const reply = parse<Schemas["SessionPinReply"]>(await this.#link.exchange(
			"/v1/control/session-pin",
			(store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "session_pin",
				store,
				key: idempotencyKey,
				session: this.id,
				pinned,
			} satisfies Schemas["SessionPinRequest"]),
		));
		const answer = accepted(reply.answer);
		return { pinned: answer.pinned };
	}

	/** Releases the original call with an immutable receipt. Poll `readAction` for the sole final result. */
	async backgroundAction(action: string, options?: WriteOptions): Promise<ActionSelection> {
		const idempotencyKey = key(options);
		const reply = parse<Schemas["ActionBackgroundReply"]>(await this.#link.exchange(
			"/v1/control/action-background",
			(store) => JSON.stringify({
				version: WIRE_VERSION, kind: "action_background", store,
				key: idempotencyKey, session: this.id, action,
			} satisfies Schemas["ActionBackgroundRequest"]),
		));
		const answer = accepted(reply.answer);
		return answer.action_selection;
	}

	/** Selects an owned Action for stop. Reuse the key to recover a lost reply. */
	async stopAction(action: string, options?: WriteOptions): Promise<string | null> {
		const idempotencyKey = key(options);
		const reply = parse<Schemas["ActionStopReply"]>(await this.#link.exchange(
			"/v1/control/action-stop",
			(store) => JSON.stringify({
				version: WIRE_VERSION, kind: "action_stop", store,
				key: idempotencyKey, session: this.id, action,
			} satisfies Schemas["ActionStopRequest"]),
		));
		const answer = accepted(reply.answer);
		return answer.resolution_position;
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
		const body = (store: string) => JSON.stringify({
			version: WIRE_VERSION, kind: "model_interruption", store,
			key: idempotencyKey, target: { session: this.id, turn, operation },
		} satisfies Schemas["ModelInterruptionRequest"]);
		try {
			accepted(parse<Schemas["ModelInterruptionReply"]>(await this.#link.exchange("/v1/control/model-interruption", body)).answer);
		} catch (error) {
			const gone = error instanceof RuiRequestError && (error.code === "operation_resolved" || error.code === "target_mismatch");
			if (!gone) throw error;
		}
	}

	/** Answers an approval. `requestId` is the Action id of the `approval_requested` entry (D15). */
	async decide(requestId: string, decision: "allow" | "deny", options?: WriteOptions): Promise<void> {
		const idempotencyKey = key(options);
		const wire = decision === "allow" ? "allow_once" : "deny";
		const body = (store: string) =>
			JSON.stringify({
				version: WIRE_VERSION,
				kind: "permission_decision",
				store,
				key: idempotencyKey,
				session: this.id,
				action: requestId,
				decision: wire,
			} satisfies Schemas["PermissionDecisionRequest"]);
		accepted(parse<Schemas["PermissionDecisionReply"]>(await this.#link.exchange("/v1/control/permission-decision", body)).answer);
	}
}

export class Sessions {
	readonly #link: Link;

	constructor(link: Link) {
		this.#link = link;
	}

	/** Creates a Session. The key is required: a repeat returns the same Session (D7, D17). */
	async create(spec: SessionCreate, options: { idempotencyKey: string }): Promise<Session> {
		const reply = parse<Schemas["ConfigureReply"]>(
			await this.#link.exchange("/v1/configure", configureBody(options.idempotencyKey, "", spec)),
		);
		return new Session(this.#link, accepted(reply.answer).session);
	}

	/** Find one page of public Activity across this Store's Sessions. */
	search(request: SessionSearchRequest, options?: { signal?: AbortSignal }): Promise<SessionSearchPage> {
		return searchSessions(this.#link, request, options?.signal);
	}

	/** Configured Sessions, newest first; archived Sessions are hidden by default. */
	async list(options?: ListSessionsOptions): Promise<SessionSummary[]> {
		const archive = options?.archive ?? "active";
		const summaries: SessionSummary[] = [];
		let after = "0";
		let ceiling = "0";
		for (;;) {
			const wireAfter = after;
			const wireCeiling = ceiling;
			const page = parse<Exclude<Schemas["ListSessionsReply"], { next: { more_above: boolean } }>>(
				await this.#link.exchange(
					"/v1/list-sessions",
					(store) => JSON.stringify({
						version: WIRE_VERSION,
						kind: "list_sessions",
						store,
						workspace: null,
						archive,
						after: wireAfter,
						ceiling: wireCeiling,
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
			if (page.next === null || !("after" in page.next)) return summaries.reverse();
			after = page.next.after;
			ceiling = page.next.ceiling;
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
	/** The latest outcome of the asked list. */
	outcome: "listed" | "failed";
	tools: number;
	/** Tools the server listed that the offered set left out (a clashing name, a name too long after prefixing, or the record limit). */
	leftOut: number;
}

type ToolsAsk = Schemas["ToolsReloadReply"]["asked"][number];
type ToolsStatusRow = Schemas["ToolsStatusReply"]["servers"][number];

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
	const deadline = Date.now() + RELOAD_WAIT_MS;
	for (;;) {
		const status = await readToolsStatus(link);
		const pending = status === undefined ? reply.asked : reply.asked.filter((ask) => !serverLanded(reply.instance, status, ask));
		if (status !== undefined && pending.length === 0) {
			return reply.asked.map((ask) => {
				const row = statusRow(status, ask.server);
				return { server: ask.server, outcome: toolOutcome(row), tools: Number(row.tools), leftOut: Number(row.left_out) };
			});
		}
		const remaining = deadline - Date.now();
		if (remaining <= 0) {
			throw new RuiWaitTimeoutError(`MCP tool lists still pending after 60 seconds: ${pending.map((ask) => ask.server).join(", ")}`);
		}
		await new Promise((resolve) => setTimeout(resolve, Math.min(RELOAD_POLL_MS, remaining)));
	}
}

export async function readToolsStatus(link: Link): Promise<Schemas["ToolsStatusReply"] | undefined> {
	try {
		return parse<Schemas["ToolsStatusReply"]>(
			await link.exchange("/v1/tools-status", (store) => JSON.stringify({
				version: WIRE_VERSION,
				kind: "tools_status",
				store,
			} satisfies Schemas["ToolsStatusRequest"])),
		);
	} catch (error) {
		if (error instanceof RuiRequestError && error.type === "busy") return undefined;
		throw error;
	}
}

function serverLanded(reloadInstance: string, status: Schemas["ToolsStatusReply"], ask: ToolsAsk): boolean {
	const row = statusRow(status, ask.server);
	const finished = BigInt(row.finished);
	const landed = status.instance === reloadInstance ? finished >= BigInt(ask.generation) : finished >= 1n;
	if (landed && row.last === "never") throw invalidToolsReply();
	return landed;
}

function statusRow(status: Schemas["ToolsStatusReply"], name: string): ToolsStatusRow {
	const row = status.servers.find((entry) => entry.server === name);
	if (row === undefined) throw invalidToolsReply();
	return row;
}

function toolOutcome(row: ToolsStatusRow): ToolReloadOutcome["outcome"] {
	if (row.last === "never") throw invalidToolsReply();
	return row.last;
}

function invalidToolsReply(): RuiRequestError {
	return new RuiRequestError("invocation_error", "invalid_response");
}

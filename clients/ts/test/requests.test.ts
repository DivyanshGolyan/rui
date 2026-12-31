import { configured } from "./mutation-reply.ts";
import assert from "node:assert/strict";
import test from "node:test";

import { Session, Sessions, type SessionSpec, type SessionUpdate, type Link } from "../src/sessions.ts";
import type { components } from "../src/wire.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { RuiRequestError } from "../src/errors.ts";
import { REJECTION_SENTENCES } from "../src/rejections.ts";
import type { HostSettings } from "../src/settings.ts";

test("configuration preserves omitted, null and value states and normalizes tools", async () => {
	const requests: components["schemas"]["ConfigureRequest"][] = [];
	const link: Link = {
		async exchange(_path, build) {
			requests.push(JSON.parse(build("store")));
			return Buffer.from(JSON.stringify(configured("session")));
		},
	};
	const session = new Session(link, "session");
	await session.update({ tools: ["write", "shell", "write"], compactAt: 0, effort: null, label: 'a"\nlabel' });
	await session.update({ compactAt: 2000, effort: "none", label: null });
	await session.update({});
	const [first, second, third] = requests;
	assert.ok(first && second && third);
	assert.equal(first.version, WIRE_VERSION);
	assert.deepEqual(first.configuration, {
        tools: ["shell", "write"], compactAt: 0, effort: null, label: 'a"\nlabel',
    });
    assert.equal(second.configuration.compactAt, 2000);
    assert.equal(second.configuration.effort, "none");
    assert.equal(second.configuration.label, null);
    assert.deepEqual(third.configuration, {});
});

test("the shared write key takes precedence over idempotencyKey", async () => {
	const session = new Session({ async exchange(_path, build) {
		assert.equal(JSON.parse(build("store")).key, "preferred");
		return Buffer.from(JSON.stringify(configured("session")));
	} }, "session");
	await session.update({}, { key: "preferred", idempotencyKey: "older" });
});

type CurrentReport = Extract<components["schemas"]["InspectSessionReply"], { profile: "current"; work: unknown }>;

function report(work: CurrentReport["work"], parent: string | null = null): CurrentReport {
	return {
		version: WIRE_VERSION, type: "session_report", delta: "full", since: null, profile: "current", archive_state: "active",
		session: {
			reference: "abc123", parent, connection: "openai", model: "model-a", revision: "1",
			tools: ["shell"], loaded_tools: ["shell"], app_tools: [], permission_mode: "ask", label: "Review", created_at: "1",
			instructions: { type: "text", bytes: "0", sha256: "0".repeat(64) }, output_schema: null, compaction_instructions: null, metadata: null,
			compaction_trigger: "100000", context_estimate: null, output_reservation: "0",
			compaction_trigger_override: null, output_reservation_override: null,
			reasoning_effort: "high", reasoning_effort_override: null,
		},
		pending_messages: "9007199254740993", work,
		peers: { from_person_at: null }, first_message: null, selected_message: null,
		recent_messages: [], actions: { count: "0", unresolved: [], resolved: [] },
		rejected_calls: { count: "0", items: [] }, actionable_permissions: [], background_actions: [],
		execution: { status: "partial", dispatch_fenced: false, custody_occupied: "0", scratch_used_bytes: "0", unavailable: ["structured_output"] },
	};
}

type CommandObservation = Extract<components["schemas"]["ObserveCommandReply"], { observation: unknown }>["observation"];
type PendingMessageWork = Extract<CommandObservation, { kind: "message"; work: unknown }>["work"];

function messageWorkTypeContract(work: PendingMessageWork): void {
	const { actions: _actions, ...withoutActions } = work;
	// @ts-expect-error Message work always carries the Host's valid actions.
	const missingActions: PendingMessageWork = withoutActions;
	void missingActions;
}
void messageWorkTypeContract;

function commandObservationTypeContract(): void {
	const pin = { kind: "session_pin", target: "k7m2qx" } as const;
	const observations: CommandObservation[] = [
		{ ...pin, status: "accepted", pinned: false },
		{ ...pin, status: "rejected", code: "unknown_session" },
		// @ts-expect-error An accepted pin carries the saved boolean.
		{ ...pin, status: "accepted" },
		// @ts-expect-error A number is not a pin state.
		{ ...pin, status: "accepted", pinned: 7 },
		// @ts-expect-error A rejection carries a code.
		{ ...pin, status: "rejected" },
		{ kind: "action_stop", status: "accepted", target: "k7m2qx", action_target: { action: "29" }, resolution_position: null },
		// @ts-expect-error An accepted stop includes the position even when unresolved.
		{ kind: "action_stop", status: "accepted", target: "k7m2qx", action_target: { action: "29" } },
	];
	void observations;
}
void commandObservationTypeContract;

const idleWork: CurrentReport["work"] = {
	state: { kind: "idle", since: "9007199254740993" }, turn: null, operation: null, first_action: null, actions: { stop: false, interrupt: null, decide: null, retry_offer: null }, latest_outcome: null,
};

test("status requests the Current profile and maps reported facts and parent losslessly", async () => {
	const latestOutcome = { code: "failed_saved", content: { type: "text", bytes: "7", sha256: "a".repeat(64) } } as const;
	for (const archiveState of ["active", "archiving", "archived"] as const) for (const parent of [null, "p4rent"]) {
		const link: Link = {
			async exchange(path, build) {
				assert.equal(path, "/v1/inspect-session");
				assert.deepEqual(JSON.parse(build('store"\n')), {
					version: WIRE_VERSION, kind: "inspect_session", store: 'store"\n', session: 'session"\n',
				});
				return Buffer.from(JSON.stringify({ ...report({ ...idleWork, latest_outcome: latestOutcome }, parent), archive_state: archiveState }));
			},
		};
		assert.deepEqual(await new Session(link, 'session"\n').status(), {
			archiveState, state: "idle", since: "9007199254740993", turn: null, operation: null, canStop: false, decide: null, interruptTarget: null, retryOffer: null, pendingMessages: "9007199254740993",
			parent, label: "Review", model: "model-a", effort: "high", tools: ["shell"], loadedTools: ["shell"], appTools: [], permissionMode: "ask", latestOutcome,
		});
	}
});

async function servedCase0() {
	const facts = { actions: { stop: true, interrupt: { turn: "7", operation: "8" }, decide: null, retry_offer: null } } as const;
	const link: Link = { async exchange(path) {
		return Buffer.from(JSON.stringify(path === "/v1/inspect-session"
			? report({ ...idleWork, ...facts })
			: { sessions: [{ reference: "abc123", label: null, state: "idle", archive_state: "active", parent: null, creator: null, work: { ...idleWork, ...facts } }], next: null }));
	} };
	const expected = { canStop: true, decide: null, interruptTarget: facts.actions.interrupt, retryOffer: facts.actions.retry_offer };
	const status = await new Session(link, "abc123").status();
	const [row] = await new Sessions(link).list();
	for (const result of [status, row]) {
		assert.ok(result);
		for (const [key, value] of Object.entries(expected)) assert.deepEqual(result[key as keyof typeof expected], value);
	}
}

async function servedCase1() {
	for (const missing of ["actions"] as const) {
		const work: Record<string, unknown> = { ...idleWork };
		delete work[missing];
		const link: Link = { async exchange(path) { return Buffer.from(JSON.stringify(path === "/v1/inspect-session"
			? { ...report(idleWork), work }
			: { sessions: [{ reference: "abc123", work }], next: null })); } };
		await assert.rejects(new Session(link, "abc123").status(), /missing served facts/);
		await assert.rejects(new Sessions(link).list(), /missing served facts/);
	}
}

test("status preserves configured and loaded tool intent from each Current report", async () => {
	const configurations = [
		{ tools: ["find_tools", "lookup", "none", "shell"], loaded_tools: ["find_tools", "none"] },
		{ tools: ["find_tools", "lookup", "none", "shell"], loaded_tools: ["find_tools", "lookup", "none"] },
		{ tools: ["find_tools", "shell"], loaded_tools: ["find_tools"] },
		{ tools: ["shell"], loaded_tools: ["shell"] },
		{ tools: [], loaded_tools: [] },
	];
	let reads = 0;
	const session = new Session({
		async exchange(path) {
			assert.equal(path, "/v1/inspect-session");
			const configuration = configurations[reads++];
			assert.ok(configuration);
			const current = report(idleWork);
			Object.assign(current.session, configuration);
			return Buffer.from(JSON.stringify(current));
		},
	}, "abc123");
	for (const configuration of configurations) {
		const status = await session.status();
		const loadedTools: string[] = status.loadedTools;
		assert.deepEqual(loadedTools, configuration.loaded_tools);
		assert.deepEqual(status.tools, configuration.tools);
	}
	assert.equal(reads, configurations.length);
});

test("status reports a missing Session as a request error", async () => {
	const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ session: null })) };
	await assert.rejects(new Session(link, "absent").status(), (error: unknown) => error instanceof RuiRequestError && error.code === "session_not_found");
});

test("interrupt sends one keyed request naming the explicit target", async () => {
	const requests: unknown[] = [];
	const session = new Session({ async exchange(path, build) {
		requests.push({ path, body: JSON.parse(build("store")) });
		return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "model_interruption_reply", answer: { status: "accepted", replayed: false, target: JSON.parse(build("store")).target } }));
	} }, "session");
	await session.interrupt({ turn: "7", operation: "19" }, { key: "saved" });
	assert.deepEqual(requests, [{ path: "/v1/control/model-interruption", body: {
		version: WIRE_VERSION, kind: "model_interruption", store: "store", key: "saved",
		target: { session: "session", turn: "7", operation: "19" },
	} }]);
});

test("interrupt snapshots its explicit target before transport readiness", async () => {
	let release!: () => void;
	const ready = new Promise<void>((resolve) => { release = resolve; });
	let request: components["schemas"]["ModelInterruptionRequest"] | undefined;
	const session = new Session({ async exchange(_path, build) {
		await ready;
		request = JSON.parse(build("store"));
		return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "model_interruption_reply", answer: { status: "accepted", replayed: false, target: JSON.parse(build("store")).target } }));
	} }, "session");
	const target = { turn: "1", operation: "2" };
	const pending = session.interrupt(target, { key: "saved" });
	target.operation = "3";
	release();
	await pending;
	assert.deepEqual(request?.target, { session: "session", turn: "1", operation: "2" });
});

test("interrupt also uses the established idempotencyKey option", async () => {
	const keys: string[] = [];
	const session = new Session({ async exchange(_path, build) {
		keys.push(JSON.parse(build("store")).key);
		return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "model_interruption_reply", answer: { status: "accepted", replayed: false, target: JSON.parse(build("store")).target } }));
	} }, "session");
	const target = { turn: "1", operation: "2" };
	await session.interrupt(target, { idempotencyKey: "same" });
	await session.interrupt(target, { idempotencyKey: "same" });
	assert.deepEqual(keys, ["same", "same"]);
});

test("interrupt uses the last status observation without another read", async () => {
	const paths: string[] = [];
	let target: { turn: string; operation: string } | null = { turn: "7", operation: "19" };
	const session = new Session({ async exchange(path, build) {
		paths.push(path);
		if (path === "/v1/inspect-session") return Buffer.from(JSON.stringify(report({ ...idleWork, actions: { ...idleWork.actions, interrupt: target } })));
		const body = JSON.parse(build("store"));
		assert.deepEqual(body.target, { session: "session", turn: "7", operation: "19" });
		assert.equal(body.key, "repeat");
		return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "model_interruption_reply", answer: { status: "accepted", replayed: false, target: JSON.parse(build("store")).target } }));
	} }, "session");
	await session.interrupt();
	assert.deepEqual(paths, []);
	const observed = (await session.status()).interruptTarget;
	assert.deepEqual(observed, target);
	assert.ok(observed);
	observed.operation = "changed by caller";
	await session.interrupt({ key: "repeat" });
	assert.deepEqual(paths, ["/v1/inspect-session", "/v1/control/model-interruption"]);
	target = null;
	await session.status();
	await session.interrupt();
	assert.deepEqual(paths, ["/v1/inspect-session", "/v1/control/model-interruption", "/v1/inspect-session"]);
});

test("interrupt treats only resolved or mismatched targets as no effect", async () => {
	for (const code of ["operation_resolved", "target_mismatch", "unknown_operation"]) {
		const session = new Session({ async exchange() { return Buffer.from(JSON.stringify({ answer: { status: "rejected", code } })); } }, "session");
		const result = session.interrupt({ turn: "1", operation: "2" });
		if (code === "unknown_operation") await assert.rejects(result, (error: unknown) => error instanceof RuiRequestError && error.code === code);
		else await result;
	}
});


test("creation sends explicit settings without Host client defaults", async () => {
	const spec = { model: "custom-model", effort: null, compactAt: 1234, tools: [] as readonly string[], permissionMode: "ask" } satisfies SessionSpec;
	const link: Link = {
		async exchange(_path, build) {
			const request = JSON.parse(build("store"));
			assert.equal(request.session, "");
			assert.deepEqual(request.configuration.model, "custom-model");
			assert.deepEqual(request.configuration.compactAt, 1234);
			assert.deepEqual(request.configuration.effort, null);
			assert.deepEqual(request.configuration.tools, []);
			assert.deepEqual(request.configuration.permissionMode, "ask");
			assert.deepEqual(request.configuration.connection, undefined);
			assert.ok(!Object.hasOwn(request.configuration, "workspace"));
			return Buffer.from(JSON.stringify(configured("")));
		},
	};
	assert.equal((await new Sessions(link).create(spec, { idempotencyKey: "create" })).id, "abc123");
});


test("model updates serialize without changing omitted settings", async () => {
	let calls = 0;
	const update: SessionUpdate = { model: "other-model" };
	const link: Link = {
		async exchange(path, build) {
			calls++;
			assert.equal(path, "/v1/configure");
			const request = JSON.parse(build("store"));
			assert.equal(request.session, "existing-session");
			assert.equal(request.key, "change-model");
			assert.deepEqual(request.configuration, { model: "other-model" });
			return Buffer.from(JSON.stringify(configured(request.session)));
		},
	};
	await new Session(link, "existing-session").update(update, { idempotencyKey: "change-model" });
	assert.equal(calls, 1);
});

test("settings resets forward null to the Host without completing omitted settings", async () => {
	const update: SessionUpdate = { effort: null, compactAt: null };
	let calls = 0;
	const link: Link = {
		async exchange(path, build) {
			calls++;
			assert.equal(path, "/v1/configure");
			const request = JSON.parse(build("store"));
			assert.equal(request.session, "existing-session");
			assert.equal(request.key, "reset-defaults");
			assert.deepEqual(request.configuration, { effort: null, compactAt: null });
			return Buffer.from(JSON.stringify(configured(request.session)));
		},
	};
	await new Session(link, "existing-session").update(update, { idempotencyKey: "reset-defaults" });
	assert.equal(calls, 1);
});

function sessionTypeContract(spec: SessionSpec): void {
	const { effort: _effort, ...withoutEffort } = spec;
	const missingEffort: SessionSpec = withoutEffort;
	const minimal: SessionSpec = { model: "gpt-6.1-sol" };
	// @ts-expect-error creation needs an explicit model
	const missingModel: SessionSpec = {};
	// @ts-expect-error presets must supply their model
	const missingPresetModel: HostSettings = { presets: { review: {} } };
	// @ts-expect-error an explicit null model cannot request the Host default
	const nullModel: SessionSpec = { model: null };
	const nullCompaction: SessionUpdate = { compactAt: null };
	const sparse: SessionUpdate = {};
	void [missingEffort, minimal, missingModel, missingPresetModel, nullModel, nullCompaction, sparse];
}
void sessionTypeContract;

test("creation can name a preset without inventing missing fields", async () => {
	const link: Link = {
		async exchange(_path, build) {
			const request = JSON.parse(build("store"));
			assert.equal(request.preset, "review");
			assert.deepEqual(request.configuration.model, undefined);
			assert.deepEqual(request.configuration.tools, undefined);
			assert.deepEqual(request.configuration.effort, null);
			assert.deepEqual(request.configuration.outputSchema, null);
			return Buffer.from(JSON.stringify(configured("")));
		},
	};
	await new Sessions(link).create({ preset: "review", effort: null, outputSchema: null }, { idempotencyKey: "preset" });
});

function presetTypeContract(sessions: Sessions, session: Session): void {
	void sessions.create({ preset: "review" }, { idempotencyKey: "preset" });
	void sessions.create({ model: "gpt-6.1-sol" }, { idempotencyKey: "empty-settings" });
	void sessions.create({ model: "gpt-6.1-sol", instructions: "Do this" }, { idempotencyKey: "partial" });
	void sessions.create({ parent: "p4rent", model: "gpt-6.1-sol" }, { idempotencyKey: "child" });
	void sessions.create({ parent: "p4rent", preset: "review", connection: "openai" }, { idempotencyKey: "child-preset" });
	// @ts-expect-error a root needs a model unless a preset supplies it
	void sessions.create({}, { idempotencyKey: "missing-root-model" });
	// @ts-expect-error a child needs a model unless a preset supplies it
	void sessions.create({ parent: "p4rent" }, { idempotencyKey: "missing-child-model" });
	void sessions.create({ model: "gpt-6.1-sol", tools: [] }, { idempotencyKey: "no-tools" });
	// @ts-expect-error a Session has no directory
	void sessions.create({ model: "gpt-6.1-sol", workspace: "/caller" }, { idempotencyKey: "root-workspace" });
	// @ts-expect-error a preset override has no directory
	void sessions.create({ preset: "review", workspace: "/caller" }, { idempotencyKey: "preset-workspace" });
	// @ts-expect-error a child has no directory
	void sessions.create({ parent: "p4rent", model: "gpt-6.1-sol", workspace: "/caller" }, { idempotencyKey: "child-workspace" });
	// @ts-expect-error a Message has no environment
	void session.send("message", { idempotencyKey: "message", env: {} });
	void sessions.create({ parent: "p4rent", model: "gpt-6.1-sol", connection: "openai" }, { idempotencyKey: "child-provider" });
	// @ts-expect-error an explicit null model is never valid
	void sessions.create({ model: null }, { idempotencyKey: "null-model" });
	// @ts-expect-error a preset name is never null
	void sessions.create({ preset: null }, { idempotencyKey: "null" });
	// @ts-expect-error presets only seed creation
	const update: SessionUpdate = { preset: "review" };
	void update;
}
void presetTypeContract;

test("unknown tool refusals preserve MCP advisory detail through request errors", async () => {
	const message = "spec.tools: lookup is not a known tool; MCP server notes is unavailable and may provide it";
	for (const code of ["mcp_server_unavailable", "unknown_tool"] as const) {
		const detail = code === "mcp_server_unavailable" ? message : "spec.tools: lookup is not a known tool";
		const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ answer: { status: "rejected", code, message: detail } })) };
		const session = new Session(link, "abc123");
		const spec = { model: "model-a", effort: null, compactAt: 1000, tools: ["lookup"], permissionMode: "ask" } satisfies SessionSpec;
		for (const request of [
			() => new Sessions(link).create(spec, { idempotencyKey: "create" }),
			() => session.update({ tools: ["lookup"] }),
			() => session.send("task", { idempotencyKey: "send" }),
		]) {
			await assert.rejects(request(), (error: unknown) => error instanceof RuiRequestError && error.code === code && error.message === (detail ?? `Rui rejected the request: ${code}`));
		}
	}
});

test("TS-11 a rejection without detail reads as the Host catalog's sentence", async () => {
	const codes = Object.keys(REJECTION_SENTENCES);
	assert.ok(codes.includes("missing_settings") && codes.includes("unknown_session"));
	for (const [code, sentence] of [
		...Object.entries(REJECTION_SENTENCES),
		["future_rejection", "Rui rejected the request."],
		["constructor", "Rui rejected the request."],
	] as const) {
		const missing = code === "missing_settings" ? ["model", "workspace"] : null;
		const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ answer: { status: "rejected", code, message: null, missing } })) };
		await assert.rejects(new Session(link, "abc123").send("task", { idempotencyKey: "send" }), (error: unknown) =>
			error instanceof RuiRequestError && error.code === code
			&& error.message === `${sentence}${missing ? " Missing: model, workspace." : ""} [${code}]`);
	}
});

test("create parent is a create-only relation in the shared wire spec", async () => {
    const requests: components["schemas"]["ConfigureRequest"][] = [];
    const link: Link = { async exchange(path, build) {
        assert.equal(path, "/v1/configure");
        requests.push(JSON.parse(build("store")));
        return Buffer.from(JSON.stringify(configured("")));
    } };
    const sessions = new Sessions(link);
    await sessions.create({ parent: "p4rent", connection: "other", model: "model-a", tools: ["shell"], permissionMode: "ask", effort: null, compactAt: 1000 }, { idempotencyKey: "child" });
    assert.deepEqual(requests[0]?.configuration, { parent: "p4rent", connection: "other", model: "model-a", tools: ["shell"], permissionMode: "ask", effort: null, compactAt: 1000 });
    // @ts-expect-error parent cannot change on an existing Session
    const invalid: SessionUpdate = { parent: "p4rent" };
    void invalid;
});


test("Action reads preserve identity and byte cursor without mutation", async () => {
	const action = "9007199254740993";
	for (const [offset, after, more] of [["0", "0", false], ["16383", "9007199254740995", true]] as const) {
		const values = { items: [{ ordinal: "9007199254740996", key: "k", text: "雪" }], next: "9007199254740996", more };
		const link: Link = {
			async exchange(path, build) {
				assert.equal(path, "/v1/read-action");
				assert.deepEqual(JSON.parse(build("store")), { version: WIRE_VERSION, kind: "read_action", store: "store", session: "session", action, offset, after });
				return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "action_read", session: "session", action, state: "queued", final: null, values }));
			},
		};
		const session = new Session(link, "session");
		const result = offset === "0" ? await session.readAction(action) : await session.readAction(action, offset, after);
		assert.deepEqual(result.values, values);
	}
});


test("Action promotion preserves the key and lossless saved selection", async () => {
	for (const kind of ["background", "final"] as const) {
		const action = "9007199254740993";
		const selection = { kind, position: "9007199254740995" };
		const link: Link = {
			async exchange(path, build) {
				assert.equal(path, "/v1/control/action-background");
				assert.deepEqual(JSON.parse(build('store"\n')), {
					version: WIRE_VERSION, kind: "action_background", store: 'store"\n',
					key: "promote", session: "session", action,
				});
				return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "action_background_reply", answer: { status: "accepted", replayed: true, session: "session", action, action_selection: selection } }));
			},
		};
		assert.deepEqual(await new Session(link, "session").backgroundAction(action, { idempotencyKey: "promote" }), selection);
	}
});

test("Action promotion reports capacity refusal and changed-key conflicts", async () => {
	for (const [status, code] of [["rejected", "background_unavailable"], ["conflict", "idempotency_key_conflict"]]) {
		const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ answer: { status, code } })) };
		await assert.rejects(new Session(link, "session").backgroundAction("1"), (error: unknown) =>
			error instanceof RuiRequestError && error.type === status && error.code === code);
	}
});

test("stop Action sends the selected Session, Action and recoverable request key", async () => {
	const link: Link = {
		async exchange(path, build) {
			assert.equal(path, "/v1/control/action-stop");
			assert.deepEqual(JSON.parse(build("store")), {
				version: WIRE_VERSION, kind: "action_stop", store: "store",
				key: "stop-request", session: "session", action: "42",
			});
			return Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "action_stop_reply", answer: { status: "accepted", replayed: false, session: "session", action: "42", resolution_position: null } }));
		},
	};
	assert.equal(await new Session(link, "session").stopAction("42", { idempotencyKey: "stop-request" }), null);
});

test("stop Action reports refusal and request key conflicts", async () => {
	for (const [status, code] of [["rejected", "unknown_action"], ["rejected", "target_mismatch"], ["conflict", "idempotency_key_conflict"]]) {
		const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ answer: { status, code } })) };
		await assert.rejects(new Session(link, "session").stopAction("1", { idempotencyKey: "stop-request" }), (error: unknown) =>
			error instanceof RuiRequestError && error.type === status && error.code === code);
	}
});

test("stop Action preserves the existing Resolution position", async () => {
    const link: Link = { exchange: async () => Buffer.from(JSON.stringify({ version: WIRE_VERSION, type: "action_stop_reply", answer: { status: "accepted", replayed: false, session: "session", action: "42", resolution_position: "9007199254740993" } })) };
    assert.equal(await new Session(link, "session").stopAction("42"), "9007199254740993");
});

async function servedCase2() {
	for (const missing of ["actions"] as const) {
		const work: Record<string, unknown> = { ...idleWork };
		delete work[missing];
		const session = new Session({ async exchange() {
			return Buffer.from(JSON.stringify({ delta: "full", since: null, items: [], more: false, end: "0", work }));
		} }, "abc123");
		await assert.rejects(session.listActivity().next(), /missing served facts/);
	}
}

test("Session status and list preserve an opaque retry offer and handle its absence", async () => {
	let offer: unknown;
	const link: Link = { async exchange(path) {
		const work = {
			...idleWork,
			state: { kind: "failed", since: "1", code: "failed_saved", resets_at: null },
			turn: "18446744073709551615",
			operation: "21",
			actions: { ...idleWork.actions, retry_offer: offer },
		};
		return Buffer.from(JSON.stringify(path === "/v1/inspect-session"
			? { ...report(idleWork), work }
			: { sessions: [{ reference: "abc123", work }], next: null }));
	} };
	const session = new Session(link, "abc123");
	const sessions = new Sessions(link);
	for (offer of [undefined, null, "18446744073709551615"]) {
		assert.equal((await session.status()).retryOffer, offer ?? null);
		assert.equal((await sessions.list())[0]?.retryOffer, offer ?? null);
	}
	for (offer of [0, 1, "", "0", "01", "1\n", "18446744073709551616"]) {
		await assert.rejects(session.status(), /invalid retry offer/);
		await assert.rejects(sessions.list(), /invalid retry offer/);
	}
});

test("SUI-57 typescript_served_work", async () => {
	await servedCase0();
	await servedCase1();
	await servedCase2();
});

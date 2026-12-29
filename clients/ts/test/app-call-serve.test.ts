import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { appTool, recordDigest, serveAppTools, type AppTool, type ServeLink } from "../src/app-tools.ts";
import { RuiRequestError, RuiStoreFailedError, RuiUnavailableError } from "../src/errors.ts";
import type { Line, LineHandler } from "../src/line.ts";
import type { AppToolSpec } from "../src/sessions.ts";

type WireRecord = { name: string; description: string; input_schema: Record<string, unknown>; replay?: "safe" | "unsafe"; restart_limit?: number; wait_ms?: number };
const fixture = JSON.parse(readFileSync(new URL("../../../src/testing/fixtures/app-tool-record-digests.json", import.meta.url), "utf8")) as {
	declaration: WireRecord[];
	digests: Record<string, string>;
};
const declared = (name: string): AppToolSpec => {
	const record = fixture.declaration.find((entry) => entry.name === name)!;
	return {
		name: record.name,
		description: record.description,
		inputSchema: record.input_schema,
		...(record.replay === undefined ? {} : { replay: record.replay }),
		...(record.restart_limit === undefined ? {} : { restartLimit: record.restart_limit }),
		...(record.wait_ms === undefined ? {} : { waitMs: record.wait_ms }),
	};
};

const alpha = appTool({ ...declared("alpha"), run: (input) => `alpha got ${(input as { text: string }).text}` });
const beta = appTool({ ...declared("beta"), run: () => "beta" });

test("an app computes the record digests the Host stores for its declaration", () => {
	for (const record of fixture.declaration) assert.equal(recordDigest(declared(record.name)), fixture.digests[record.name]);
	assert.equal(fixture.declaration.length, Object.keys(fixture.digests).length);
	assert.notEqual(recordDigest({ ...beta, waitMs: 60_000 }), recordDigest(beta));
	assert.equal(recordDigest({ ...beta, restartLimit: 5 }), recordDigest(beta));
});

type Call = { handle: string; session: string; action: string; name: string };

function scripted(options: { intercept?: (path: string, signal?: AbortSignal) => Promise<Buffer> | undefined; calls: Call[]; resolved?: Set<string>; argumentsText?: string; claim?: (request: Record<string, unknown>) => Promise<Buffer> | undefined; openedClosed?: boolean }) {
	const requests: Record<string, unknown>[] = [];
	let handler: LineHandler | undefined;
	let opens = 0;
	const lines: { isOpen: boolean }[] = [];
	const newLine = () => {
		const state = { isOpen: true };
		lines.push(state);
		return Object.assign(state, {
			watchAll() {},
			close() {
				state.isOpen = false;
			},
		}) as unknown as Line;
	};
	let current: Line | undefined;
	const link: ServeLink = {
		async exchange(path, build, _environment, _limits, signal) {
			const request = JSON.parse(build("/store")) as Record<string, unknown>;
			requests.push({ path, ...request });
			const intercepted = options.intercept?.(path, signal);
			if (intercepted) return intercepted;
			switch (path) {
				case "/v1/app-call-claim":
					return (await options.claim?.(request)) ?? Buffer.from(JSON.stringify({ call: options.calls.shift() ?? null }));
				case "/v1/read-action-arguments":
					return Buffer.from(options.argumentsText ?? '{"text":"hi"}');
				case "/v1/app-call-result":
					return Buffer.from('{"settled":true}');
				case "/v1/action-publish":
					return Buffer.from("{}");
				case "/v1/read-action":
					return Buffer.from(JSON.stringify({ type: "action_read", state: options.resolved?.has(String(request.action)) ? "resolved" : "attempted" }));
				default:
					throw new Error(`unexpected ${path}`);
			}
		},
		async openLine(lineHandler) {
			handler = lineHandler;
			current = newLine();
			if (options.openedClosed && opens++ === 0) {
				(current as unknown as { isOpen: boolean }).isOpen = false;
				lineHandler.closed(current, undefined);
			}
			return current;
		},
	};
	return {
		link,
		requests,
		opens: () => lines.length,
		hello: (line = 7) => handler!.frame({ type: "hello", line, instance: "ab" }),
		changed: (session: string) => handler!.frame({ type: "changed", session }),
		closeLine: () => {
			(current as unknown as { isOpen: boolean }).isOpen = false;
			handler!.closed(current!, undefined);
		},
		isClosed: () => lines.every((line) => !line.isOpen),
	};
}

async function until(done: () => boolean): Promise<void> {
	const deadline = Date.now() + 5_000;
	while (!done()) {
		assert.ok(Date.now() < deadline, "serve never got there");
		await new Promise((resolve) => setImmediate(resolve));
	}
	await settle();
}

async function settle(): Promise<void> {
	for (let i = 0; i < 20; i++) await new Promise((resolve) => setImmediate(resolve));
}

test("serve claims under its line with its digests, runs the tool and answers with the claim handle", async () => {
	const host = scripted({ calls: [{ handle: "h1", session: "abc123", action: "4", name: "alpha" }] });
	const server = serveAppTools(host.link, "abc123", [alpha, beta]);
	await settle();
	host.hello();
	await settle();
	const claims = host.requests.filter((request) => request.path === "/v1/app-call-claim");
	assert.equal(claims.length, 2, "it claims until none waits");
	assert.deepEqual(claims[0], {
		path: "/v1/app-call-claim", version: claims[0]!.version, kind: "app_call_claim", store: "/store",
		lane: "abc123", line: "7", claim: "1", served: [{ name: "alpha", digest: recordDigest(alpha) }, { name: "beta", digest: recordDigest(beta) }],
	});
	assert.equal(claims[1]!.claim, "2", "each claim has its own number");
	const result = host.requests.find((request) => request.path === "/v1/app-call-result");
	assert.deepEqual(result && { handle: result.handle, outcome: result.outcome, value: result.value }, { handle: "h1", outcome: "succeeded", value: "alpha got hi" });
	server.close();
	await server.done;
	assert.ok(host.isClosed());
});

test("a tool that throws, answers empty or is not served here answers failed", async () => {
	const throws: AppTool = { ...beta, name: "throws", run: () => { throw new Error("broke"); } };
	const empty: AppTool = { ...beta, name: "empty", run: () => "" };
	const host = scripted({ calls: [
		{ handle: "h1", session: "abc123", action: "1", name: "throws" },
		{ handle: "h2", session: "abc123", action: "2", name: "empty" },
		{ handle: "h3", session: "abc123", action: "3", name: "gone" },
	] });
	const server = serveAppTools(host.link, "abc123", [throws, empty]);
	await settle();
	host.hello();
	await settle();
	const results = host.requests.filter((request) => request.path === "/v1/app-call-result").map((request) => [request.handle, request.outcome, request.value]);
	assert.deepEqual(results.sort(), [
		["h1", "failed", "broke"],
		["h2", "failed", "app tool empty answered with empty text"],
		["h3", "failed", "no app tool named gone is served here"],
	]);
	server.close();
	await server.done;
});

test("a held call aborts and sends no answer once its Action resolves elsewhere or its line closes", async () => {
	const signals: AbortSignal[] = [];
	const releases: (() => void)[] = [];
	const slow: AppTool = { ...beta, name: "slow", run: async (_input, context) => {
		signals.push(context.signal);
		await context.publish("progress", "half");
		await new Promise<void>((resolve) => releases.push(resolve));
		return "late";
	} };
	const resolved = new Set<string>();
	const host = scripted({ calls: [
		{ handle: "h1", session: "s1aaaa", action: "1", name: "slow" },
		{ handle: "h2", session: "s2bbbb", action: "2", name: "slow" },
	], resolved });
	const server = serveAppTools(host.link, "s1aaaa", [slow]);
	await settle();
	host.hello();
	await settle();
	assert.equal(signals.length, 2);
	const publish = host.requests.find((request) => request.path === "/v1/action-publish");
	assert.deepEqual(publish && [publish.handle, publish.key, publish.value], ["h1", "progress", "half"]);
	resolved.add("1");
	host.changed("s1aaaa");
	await settle();
	assert.deepEqual(signals.map((signal) => signal.aborted), [true, false]);
	host.closeLine();
	assert.ok(signals[1]!.aborted);
	for (const release of releases) release();
	await settle();
	assert.equal(host.requests.filter((request) => request.path === "/v1/app-call-result").length, 0);
	server.close();
	await server.done;
});

const transientRefusals = [
	new RuiRequestError("busy", "ordinary_capacity_exhausted"),
	new RuiRequestError("observation_error", "ReportScratchExhausted"),
	new RuiRequestError("host_unavailable", "multi_lane_dispatch_unavailable"),
	new RuiRequestError("invocation_error", "ScratchCapacityExhausted"),
];

for (const refusal of transientRefusals) {
	test(`a lost claim and a transient refusal retry under one number until answered (${refusal.code})`, async (t) => {
		const failures = [new Error("connection reset"), refusal];
		const host = scripted({
			calls: [{ handle: "h1", session: "abc123", action: "4", name: "alpha" }],
			claim() {
				const error = failures.shift();
				if (error) return Promise.reject(error);
			},
		});
		const server = serveAppTools(host.link, "abc123", [alpha]);
		t.after(() => server.close());
		await settle();
		host.hello();
		await until(() => host.requests.some((request) => request.path === "/v1/app-call-result"));
		const claims = host.requests.filter((request) => request.path === "/v1/app-call-claim").map((request) => request.claim);
		assert.deepEqual(claims, ["1", "1", "1", "2"]);
		assert.ok(host.requests.some((request) => request.path === "/v1/app-call-result" && request.handle === "h1"));
		server.close();
		await server.done;
	});
}

for (const waiting of [false, true]) {
	test(`an empty claim retry checks once without another Line event (${waiting ? "next call" : "idle"})`, async (t) => {
		let lost = false;
		const host = scripted({
			calls: waiting ? [{ handle: "next", session: "abc123", action: "5", name: "alpha" }] : [],
			claim: ({ claim }) => {
				if (claim !== "1") return undefined;
				if (lost) return Promise.resolve(Buffer.from('{"call":null}'));
				lost = true;
				return Promise.reject(new Error("connection reset"));
			},
		});
		const server = serveAppTools(host.link, "abc123", [alpha]);
		t.after(() => server.close());
		await settle();
		host.hello();
		await until(() => host.requests.length >= 2);
		const claims = host.requests.filter((request) => request.path === "/v1/app-call-claim");
		assert.deepEqual(claims.map((request) => request.claim), waiting ? ["1", "1", "2", "3"] : ["1", "1", "2"]);
		const results = host.requests.filter((request) => request.path === "/v1/app-call-result");
		assert.deepEqual(results.map((request) => request.handle), waiting ? ["next"] : []);
		server.close();
		await server.done;
	});
}

test("a call claimed under a line that closed before the reply is not run, and the next line claims under its own token", async () => {
	let release: (() => void) | undefined;
	let first = true;
	const runs: string[] = [];
	const counted: AppTool = { ...beta, name: "counted", run: (_input, context) => (runs.push(context.action), "ok") };
	const host = scripted({
		calls: [{ handle: "h1", session: "abc123", action: "1", name: "counted" }],
		claim: () => {
			if (!first) return undefined;
			first = false;
			return new Promise<Buffer>((resolve) => {
				release = () => resolve(Buffer.from(JSON.stringify({ call: { handle: "h0", session: "abc123", action: "0", name: "counted" } })));
			});
		},
	});
	const server = serveAppTools(host.link, "abc123", [counted]);
	await settle();
	host.hello(7);
	await settle();
	host.closeLine();
	release!();
	await settle();
	assert.deepEqual(runs, [], "the Host cut that call off with its line");
	await until(() => host.opens() === 2);
	host.hello(8);
	await settle();
	assert.deepEqual(runs, ["1"]);
	const lastClaim = host.requests.filter((request) => request.path === "/v1/app-call-claim").at(-1);
	assert.equal(lastClaim!.line, "8");
	server.close();
	await server.done;
});

test("a line that ended before serve saw it open is reopened", async () => {
	const host = scripted({ calls: [], openedClosed: true });
	const server = serveAppTools(host.link, "abc123", [beta]);
	await until(() => host.opens() === 2);
	server.close();
	await server.done;
});

const firstCall = { handle: "h1", session: "abc123", action: "1", name: "alpha" };

for (const code of ["line_closed", "InvalidToolName"]) {
	test(`a claim refusal before the socket closes ${code === "line_closed" ? "reopens the line" : "stops an invalid declaration"} (${code})`, async (t) => {
		const refusal = new RuiRequestError("invocation_error", code);
		const host = scripted({
			calls: [firstCall],
			claim: ({ line }) => line === "7" ? Promise.reject(refusal) : undefined,
		});
		const tools = code === "line_closed" ? [alpha] : [alpha, { ...beta, name: "bad.name" }];
		const server = serveAppTools(host.link, firstCall.session, tools);
		t.after(() => server.close());
		let failure: unknown;
		const done = server.done.catch((error: unknown) => { failure = error; });
		await settle();
		host.hello(7);
		await until(() => failure !== undefined || host.opens() === 2);
		if (code === "InvalidToolName") {
			assert.equal(failure, refusal);
			assert.equal(host.opens(), 1);
			assert.equal(host.requests.length, 1);
			assert.ok(host.isClosed());
			return;
		}
		assert.ifError(failure);
		host.hello(8);
		await settle();
		const claims = host.requests.filter((request) => request.kind === "app_call_claim");
		assert.deepEqual(claims.map(({ line, claim }) => [line, claim]), [["7", "1"], ["8", "2"], ["8", "3"]]);
		const results = host.requests.filter((request) => request.kind === "app_call_result");
		assert.deepEqual(results.map((request) => request.value), ["alpha got hi"]);
		server.close();
		await done;
		assert.ifError(failure);
		assert.ok(host.isClosed());
	});
}

test("a pre-aborted server opens no line and starts no tool", async (t) => {
	const host = scripted({ calls: [firstCall] });
	const server = serveAppTools(host.link, firstCall.session, [alpha], { signal: AbortSignal.abort() });
	t.after(() => server.close());
	assert.equal(host.opens(), 0);
	await server.done;
	assert.deepEqual(host.requests, []);
});

for (const [stage, cancellations] of Object.entries({
	"app-call-claim": ["close", "abort", "disconnect"],
	"read-action-arguments": ["close", "abort", "disconnect", "resolution"],
})) {
	for (const cancel of cancellations) {
		test(`${cancel} during ${stage} cancels the exchange and prevents execution even if the reply arrives`, async () => {
			const external = new AbortController();
			let runs = 0;
			let release: (() => void) | undefined;
			let pending: AbortSignal | undefined;
			const host = scripted({
				calls: [firstCall],
				resolved: new Set([firstCall.action]),
				intercept(path, signal) {
					if (path !== `/v1/${stage}`) return;
					pending = signal;
					return new Promise((resolve) => {
						release = () => resolve(Buffer.from(stage === "app-call-claim" ? JSON.stringify({ call: firstCall }) : "{}"));
					});
				},
			});
			const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run() { runs++; return "ok"; } }], { signal: external.signal });
			await settle();
			host.hello();
			await settle();
			assert.ok(release);
			if (cancel === "close") server.close();
			else if (cancel === "abort") external.abort();
			else if (cancel === "resolution") {
				host.changed(firstCall.session);
				await settle();
			} else host.closeLine();
			const cancelled = pending?.aborted;
			release();
			await settle();
			server.close();
			await server.done;
			assert.equal(runs, 0);
			assert.equal(cancelled, true);
			assert.ok(!host.requests.some((request) => request.kind === "app_call_result"));
		});
	}
}

for (const reply of ["accepted", "stale", "refused", "lost", "malformed"]) {
	test(`serve accounts for a result once across shutdown (${reply})`, async () => {
		let runs = 0;
		let release: (() => void) | undefined;
		const failure = new Error(reply);
		const host = scripted({
			calls: [firstCall],
			intercept(path) {
				if (path !== "/v1/app-call-result") return;
				return new Promise((resolve, reject) => {
					release = () => {
						if (reply === "refused" || reply === "lost") reject(failure);
						else resolve(Buffer.from(reply === "malformed" ? "{}" : JSON.stringify({ settled: reply === "accepted" })));
					};
				});
			},
		});
		const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run() { runs++; return "ok"; } }]);
		let finished = false;
		const outcome = server.done.then(() => { finished = true; }, (error: unknown) => { finished = true; return error; });
		await settle();
		host.hello();
		await settle();
		assert.ok(release);
		if (reply === "lost") host.closeLine();
		if (reply === "accepted" || reply === "lost") server.close();
		await settle();
		const early = finished;
		release();
		await settle();
		const stopped = host.isClosed();
		server.close();
		const error = await outcome;
		assert.equal(early, false);
		assert.equal(runs, 1);
		assert.equal(host.requests.filter((request) => request.kind === "app_call_result").length, 1);
		if (reply === "accepted" || reply === "stale") assert.equal(error, undefined);
		else if (reply === "malformed") assert.ok(error instanceof Error);
		else assert.equal(error, failure);
		assert.equal(stopped, reply !== "stale");
	});
}

test("a failed delivery aborts running tools, closes the line and reports all failed submissions", async () => {
	const pending: ((error: Error) => void)[] = [];
	const cancelled: string[] = [];
	const host = scripted({
		calls: [firstCall, { ...firstCall, handle: "h2", action: "2" }, { ...firstCall, handle: "h3", action: "3" }],
		intercept(path) {
			if (path === "/v1/app-call-result") return new Promise((_resolve, reject) => pending.push(reject));
		},
	});
	const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run(_input, context) {
		context.signal.addEventListener("abort", () => cancelled.push(context.action), { once: true });
		if (context.action !== "3") return "ok";
		return new Promise<string>(() => {});
	} }]);
	const errors: [Error, Error] = [new Error("refused"), new Error("lost")];
	const done = server.done.catch((error: unknown) => error);
	await settle();
	host.hello();
	await settle();
	assert.equal(pending.length, 2);
	const [first, second] = pending;
	assert.ok(first && second);
	first(errors[0]);
	await settle();
	assert.ok(host.isClosed());
	assert.deepEqual(cancelled, ["3"]);
	second(errors[1]);
	server.close();
	const error = await done;
	assert.deepEqual(cancelled, ["3"]);
	assert.ok(error instanceof AggregateError);
	assert.deepEqual(error.errors, errors);
});

test("a change before the claim reply rechecks the Action before starting the tool", async () => {
	for (const ended of [true, false]) {
		const resolved = new Set<string>();
		let release: (() => void) | undefined;
		let runs = 0;
		const host = scripted({
			calls: [], resolved,
			claim(request) {
				if (request.claim !== "1") return;
				return new Promise((resolve) => {
					release = () => resolve(Buffer.from(JSON.stringify({ call: firstCall })));
				});
			},
		});
		const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run() { runs++; return "ok"; } }]);
		await settle();
		host.hello();
		await settle();
		assert.ok(release);
		if (ended) resolved.add(firstCall.action);
		host.changed(firstCall.session);
		release();
		await settle();
		server.close();
		await server.done;
		assert.equal(runs, ended ? 0 : 1);
		assert.equal(host.requests.filter((request) => request.kind === "app_call_result").length, runs);
	}
});

for (const stage of ["claim", "arguments", "running tool"]) {
	for (const outcome of ["resolved", "attempted", "refused", "disconnected"]) {
		test(`a lost Action read during ${stage} waits for a definite outcome (${outcome})`, async (t) => {
			const refusal = new RuiRequestError("action_unavailable", "action_not_found");
			let reads = 0;
			let retry: AbortSignal | undefined;
			let reply: (() => void) | undefined;
			let releaseArguments: (() => void) | undefined;
			let finish: (() => void) | undefined;
			const runs: AbortSignal[] = [];
			const host = scripted({
				calls: [firstCall],
				intercept(path, signal) {
					if (stage === "arguments" && path === "/v1/read-action-arguments") {
						return new Promise((resolve) => { releaseArguments = () => resolve(Buffer.from("{}")); });
					}
					if (path !== "/v1/read-action") return;
					if (++reads === 1) return Promise.reject(new RuiUnavailableError("lost read"));
					retry = signal;
					return new Promise((resolve, reject) => {
						reply = () => {
							if (outcome === "refused") return reject(refusal);
							const state = outcome === "resolved" ? "resolved" : "attempted";
							resolve(Buffer.from(JSON.stringify({ type: "action_read", state })));
						};
					});
				},
			});
			const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run(_input, context) {
				runs.push(context.signal);
				return new Promise<string>((resolve) => { finish = () => resolve("ok"); });
			} }]);
			t.after(() => server.close());
			const done = server.done.catch((error: unknown) => error);
			await settle();
			host.hello();
			if (stage !== "claim") await settle();
			host.changed(firstCall.session);
			releaseArguments?.();
			await settle();
			const started = stage === "running tool";
			assert.equal(runs.length, started ? 1 : 0, "a failed read cannot authorize execution");
			await until(() => reply !== undefined || host.isClosed());
			assert.ok(reply && retry);
			if (outcome === "disconnected") host.closeLine();
			assert.equal(retry.aborted, outcome === "disconnected");
			reply();
			await settle();
			const active = outcome === "attempted";
			assert.equal(runs.length, started || active ? 1 : 0);
			if (started || active) assert.equal(runs[0]?.aborted, !active);
			finish?.();
			await settle();
			assert.equal(host.requests.filter((request) => request.kind === "app_call_result").length, active ? 1 : 0);
			assert.equal(host.isClosed(), outcome === "refused" || outcome === "disconnected");
			server.close();
			assert.equal(await done, outcome === "refused" ? refusal : undefined);
		});
	}
}

for (const stage of ["arguments", "tool result"]) {
	for (const state of ["resolved", "attempted"]) {
		test(`a change queued with the ${stage} delays the next effect until the Action is ${state}`, async (t) => {
			let release: (() => void) | undefined;
			let reply: (() => void) | undefined;
			const runs: AbortSignal[] = [];
			const host = scripted({ calls: [firstCall] });
			const results = () => host.requests.filter((request) => request.kind === "app_call_result");
			const link: ServeLink = {
				...host.link,
				exchange(path, ...args) {
					if (stage === "arguments" && path === "/v1/read-action-arguments") {
						return new Promise((resolve) => { release = () => resolve(Buffer.from("{}")); });
					}
					if (path === "/v1/read-action") {
						return new Promise((resolve) => {
							reply = () => resolve(Buffer.from(JSON.stringify({ type: "action_read", state })));
						});
					}
					return host.link.exchange(path, ...args);
				},
			};
			const server = serveAppTools(link, firstCall.session, [{ ...alpha, run(_input, context) {
				runs.push(context.signal);
				if (stage === "arguments") return "ok";
				return new Promise<string>((resolve) => { release = () => resolve("ok"); });
			} }]);
			t.after(() => server.close());
			await settle();
			host.hello();
			await settle();
			assert.ok(release);
			release();
			queueMicrotask(() => host.changed(firstCall.session));
			await settle();
			assert.equal(runs.length, stage === "arguments" ? 0 : 1, "started before the status reply");
			assert.equal(results().length, 0, "submitted before the status reply");
			assert.ok(reply);
			reply();
			await settle();
			const active = state === "attempted";
			assert.equal(runs.length, active || stage === "tool result" ? 1 : 0);
			if (runs.length) assert.equal(runs[0]?.aborted, !active);
			assert.deepEqual(results().map((request) => request.value), active ? ["ok"] : []);
			server.close();
			await server.done;
		});
	}
}

const unavailable = new RuiUnavailableError("lost read");
for (const { name, errors, fatal } of [
	...transientRefusals.map((error) => ({ name: error.code, errors: [error, error], fatal: false })),
	{ name: "Host unavailable", errors: [unavailable, unavailable], fatal: false },
	{ name: "Store failed", errors: [new RuiStoreFailedError()], fatal: true },
	{ name: "one unknown failure", errors: [new Error("lost")], fatal: false },
	{ name: "two unknown failures", errors: [new Error("lost"), new Error("lost again")], fatal: true },
]) {
	test(`a claimed call ${fatal ? "stops serving" : "recovers"} after a status error (${name})`, async (t) => {
		const stopped = new AbortController();
		let reads = 0;
		let runs = 0;
		const host = scripted({
			calls: [firstCall],
			intercept(path) {
				if (path !== "/v1/read-action") return;
				const error = errors[reads++];
				if (error instanceof RuiStoreFailedError) stopped.abort(error);
				if (error) return Promise.reject(error);
			},
		});
		const results = () => host.requests.filter((request) => request.kind === "app_call_result");
		const server = serveAppTools({ ...host.link, stopped: stopped.signal }, firstCall.session, [{ ...alpha, run() { runs++; return "ok"; } }]);
		t.after(() => server.close());
		const done = server.done.catch((error: unknown) => error);
		await settle();
		host.hello();
		host.changed(firstCall.session);
		await until(() => host.isClosed() || results().length > 0);
		assert.equal(reads, errors.length + (fatal ? 0 : 1));
		assert.equal(runs, fatal ? 0 : 1);
		assert.deepEqual(results().map((request) => request.value), fatal ? [] : ["ok"]);
		assert.equal(host.isClosed(), fatal);
		server.close();
		assert.equal(await done, fatal ? errors.at(-1) : undefined);
	});
}

test("a change during a status read keeps an answer pending until the new status is known", async () => {
	let reply: (() => void) | undefined;
	let finish: (() => void) | undefined;
	let running: AbortSignal | undefined;
	const host = scripted({
		calls: [firstCall],
		resolved: new Set([firstCall.action]),
		intercept(path) {
			if (path !== "/v1/read-action" || reply) return;
			return new Promise((resolve) => {
				reply = () => resolve(Buffer.from('{"type":"action_read","state":"attempted"}'));
			});
		},
	});
	const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run(_input, context) {
		running = context.signal;
		return new Promise<string>((resolve) => { finish = () => resolve("late"); });
	} }]);
	await settle();
	host.hello();
	await settle();
	host.changed(firstCall.session);
	assert.ok(reply && running && finish);
	finish();
	await settle();
	assert.ok(!host.requests.some((request) => request.kind === "app_call_result"));
	host.changed(firstCall.session);
	reply();
	await settle();
	assert.ok(running.aborted);
	assert.ok(!host.requests.some((request) => request.kind === "app_call_result"));
	server.close();
	await server.done;
});

test("an invalid status cannot start a claimed tool and rejects done", async () => {
	for (const invalid of ["{", "{}", '{"type":"action_read","state":"queued"}']) {
		const host = scripted({
			calls: [firstCall],
			intercept: (path) => path === "/v1/read-action" ? Promise.resolve(Buffer.from(invalid)) : undefined,
		});
		let runs = 0;
		const server = serveAppTools(host.link, firstCall.session, [{ ...alpha, run() { runs++; return "ok"; } }]);
		const done = assert.rejects(server.done, Error);
		await settle();
		host.hello();
		host.changed(firstCall.session);
		await done;
		assert.equal(runs, 0);
		assert.ok(host.isClosed());
	}
});

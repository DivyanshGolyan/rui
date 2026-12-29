import assert from "node:assert/strict";
import { once } from "node:events";
import { test } from "node:test";

import { RuiRequestError, RuiStartError, RuiStoreFailedError, RuiUnavailableError } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { canonical, dispatched, emptyPage, failureOf, info, openScripted, openScriptedLine, unrelatedBusy, unrelatedInvocation, type Step } from "./scripted-host.ts";

const tool = { name: "ping", description: "Return ok.", inputSchema: { type: "object" }, run: () => "ok" };

for (const concurrent of [false, true]) {
	test(`a Store failure on an app claim rejects done with the latched error (${concurrent ? "pending status read" : "claim alone"})`, { timeout: 5_000 }, async (t) => {
		const steps: Step[] = [];
		if (concurrent) {
			const call = { session: "k7m2qx", handle: "h1", action: "1", name: tool.name };
			steps.push({ kind: "reply", status: 200, body: JSON.stringify({ call }) }, { kind: "hold", status: 200, body: "{}" });
		}
		steps.push({ kind: "reply", status: 500, body: canonical });
		const { rui, close } = await openScriptedLine([[{ type: "resync" }]], steps);
		t.after(close);
		const server = rui.tools.serve("k7m2qx", [tool]);
		const error = await failureOf(server.done);
		assert.ok(error instanceof RuiStoreFailedError);
		assert.equal(await failureOf(info(rui)), error);
	});
}

test("a Store failure frame during an app claim rejects done with the latched error", { timeout: 5_000 }, async (t) => {
	const { rui, receipt, close } = await openScriptedLine([[{ wait: true }, { type: "failed", code: "store_failed" }]], [
		{ kind: "hold", status: 200, body: '{"call":null}', receipt: "claim" },
	]);
	t.after(close);
	const server = rui.tools.serve("k7m2qx", [tool]);
	await receipt("claim", "held", t.signal);
	assert.ok(rui.pid);
	process.kill(rui.pid, "SIGUSR1");
	const error = await failureOf(server.done);
	assert.ok(error instanceof RuiStoreFailedError);
	assert.equal(await failureOf(info(rui)), error);
});

test("a caller's Store error cancels a pending claim without fencing this client", { timeout: 5_000 }, async (t) => {
	const { rui, receipt, close } = await openScriptedLine([[]], [
		{ kind: "hold", status: 200, body: '{"call":null}', receipt: "claim" },
		{ kind: "reply", status: 200, body: "healthy" },
	]);
	t.after(close);
	const caller = new AbortController();
	const server = rui.tools.serve("k7m2qx", [tool], { signal: caller.signal });
	await receipt("claim", "held", t.signal);
	caller.abort(new RuiStoreFailedError());
	await server.done;
	assert.equal((await info(rui)).toString(), "healthy");
});

for (const { name, plans, error } of [
	{ name: "Store failure", plans: [[{ kind: "reply", status: 500, body: canonical }]], error: RuiStoreFailedError },
	{ name: "fatal restart", plans: [[{ kind: "exit" }], [{ kind: "dispatch_fenced", storeFailed: false }]], error: RuiUnavailableError },
] satisfies { name: string; plans: Step[][]; error: typeof RuiStoreFailedError | typeof RuiUnavailableError }[]) {
	test(`app tools stop on ${name} without closing the client`, { timeout: 5_000 }, async (t) => {
		const { rui, receipt, close } = await openScriptedLine([[{ holdUpgrade: true }]], ...plans);
		t.after(close);
		const server = rui.tools.serve("k7m2qx", [tool]);
		await receipt("upgrade", "held", t.signal);
		await assert.rejects(info(rui), error);
		await server.done;
		await rui.tools.serve("k7m2qx", [tool]).done;
	});
}

for (const [name, failure] of [
	["upgrade refusal", { refuse: { status: 500, body: canonical } }],
	["line frame", { type: "failed", code: "store_failed" }],
] as const) {
	test(`an app-tool ${name} alone latches the Store failure`, { timeout: 5_000 }, async (t) => {
		const { rui, receipt, close } = await openScriptedLine([[failure]], [
			{ kind: "hold", status: 200, body: '{"call":null}', receipt: "claim" },
		]);
		t.after(close);
		const server = rui.tools.serve("k7m2qx", [tool]);
		await Promise.race([
			server.done,
			receipt("claim", "held", t.signal).then(() => assert.fail("claimed work after the Store failure")),
		]);
		const error = await failureOf(info(rui));
		assert.ok(error instanceof RuiStoreFailedError);
		await rui.tools.serve("k7m2qx", [tool]).done;
		assert.equal(await failureOf(info(rui)), error);
	});
}

test("a retryable app-tool line refusal leaves serving enabled", { timeout: 5_000 }, async (t) => {
	const { rui, receipt, close } = await openScriptedLine([[{ refuse: { status: 503, body: unrelatedBusy } }, { holdUpgrade: true }]], []);
	t.after(close);
	const server = rui.tools.serve("k7m2qx", [tool]);
	await receipt("upgrade", "held", t.signal);
	server.close();
	await server.done;
});

test("app tools reopen after a retryable restart failure", { timeout: 10_000 }, async (t) => {
	const { rui, receipt, close } = await openScriptedLine(
		[[], [], [{ holdUpgrade: true }]], [{ kind: "exit" }], [{ kind: "exit_before_ready" }], [],
	);
	t.after(close);
	const exited = once(rui, "exit");
	const pending = failureOf(info(rui));
	await exited;
	const server = rui.tools.serve("k7m2qx", [tool]);
	assert.ok(await pending instanceof RuiUnavailableError);
	await receipt("upgrade", "held", t.signal);
	server.close();
	await server.done;
});

test("TS-13 a Store fence latches RuiStoreFailedError over every signal, and nothing else latches it", { timeout: 90_000 }, async (t) => {
	await t.test("a canonical_store_failure reply rejects the pending calls and every later call with one error", async () => {
		const { rui, close } = await openScripted([
			{ kind: "reply", status: 500, body: canonical },
			{ kind: "reply", status: 500, body: canonical },
		]);
		try {
			const [first, second] = await Promise.all([failureOf(info(rui)), failureOf(info(rui))]);
			assert.ok(first instanceof RuiStoreFailedError);
			assert.equal(first.code, "store_failed");
			assert.equal(second, first);
			assert.equal(await failureOf(info(rui)), first);
		} finally {
			await close();
		}
	});

	await t.test("an older Host can report a genuine fence after a multiline readiness path", async () => {
		const store = `/first\n${JSON.stringify({ rui_start_error: { code: "store_fenced", message: "path" } })}\nlast`;
		const { rui, close } = await openScripted([
			{ kind: "legacy_ready", store },
			{ kind: "reply", status: 200, body: "healthy" },
			{ kind: "fence", when: "after_ready" },
		]);
		try {
			assert.equal((await info(rui)).toString(), "healthy");
			const failure = await failureOf(info(rui));
			assert.ok(failure instanceof RuiStoreFailedError);
			assert.equal(await failureOf(info(rui)), failure);
		} finally {
			await close();
		}
	});

	for (const when of ["with_ready", "across_ready"] as const) {
		await t.test(`a fence starting with the readiness receipt survives adoption (${when})`, async () => {
			const { rui, close } = await openScripted([
				{ kind: "fence", when },
				{ kind: "hold", status: 200, body: "pending" },
			]);
			try {
				const exited = once(rui, "exit");
				assert.ok(rui.pid);
				const pending = failureOf(info(rui));
				process.kill(rui.pid, "SIGTERM");
				assert.deepEqual((await exited)[0], { code: 1, signal: null, restarting: false });
				const failure = await pending;
				assert.ok(failure instanceof RuiStoreFailedError);
				assert.equal(await failureOf(info(rui)), failure);
			} finally {
				await close();
			}
		});
	}

	for (const when of ["before_ready", "during_probe", "after_ready"] as const) {
		await t.test(`a replacement Host fence ${when} rejects retried, queued and later calls with one error`, async () => {
			const replacement: Step = when === "during_probe" ? { kind: "dispatch_fenced", storeFailed: true } : { kind: "fence", when };
			const { rui, close } = await openScripted([{ kind: "exit" }], [replacement]);
			try {
				const exited = once(rui, "exit");
				const first = failureOf(info(rui));
				await exited;
				const replacementExit = once(rui, "exit");
				const [a, b] = await Promise.all([first, failureOf(info(rui))]);
				assert.ok(a instanceof RuiStoreFailedError, String(a));
				assert.deepEqual((await replacementExit)[0], { code: 1, signal: null, restarting: false });
				assert.ok(a.cause instanceof RuiStartError);
				assert.equal(a.cause.code, "store_fenced");
				assert.equal(b, a);
				assert.equal(await failureOf(info(rui)), a);
			} finally {
				await close();
			}
		});
	}

	await t.test("a replacement's dispatch_fenced probe alone preserves the request failure", async () => {
		const { rui, close } = await openScripted([{ kind: "exit" }], [{ kind: "dispatch_fenced", storeFailed: false }]);
		try {
			for (const failure of [await failureOf(info(rui)), await failureOf(info(rui))]) {
				assert.ok(failure instanceof RuiUnavailableError);
				assert.ok(failure.cause instanceof RuiRequestError);
				assert.equal(failure.cause.code, "dispatch_fenced");
			}
		} finally {
			await close();
		}
	});

	await t.test("a Store fence closes pending exchanges and preserves completed replies", async (caseTest) => {
		const { rui, close, receipt } = await openScripted([
			{ kind: "reply", status: 200, body: "finished" },
			{ kind: "hold", status: 200, body: "pending", receipt: "headers" },
			{ kind: "hold", status: 200, body: "pending", receipt: "body", partial: true },
			{ kind: "hold", status: 500, body: unrelatedInvocation, receipt: "refusal" },
			{ kind: "reply", status: 500, body: canonical },
		]);
		const deadline = AbortSignal.any([caseTest.signal, AbortSignal.timeout(5_000)]);
		try {
			assert.equal((await info(rui)).toString(), "finished");
			const headers = failureOf(info(rui));
			await receipt("headers", "held", deadline);
			const body = failureOf(rui.exchange("/v1/scripted", () => "{}"));
			await receipt("body", "held", deadline);
			const refusal = failureOf(info(rui));
			await receipt("refusal", "held", deadline);
			const fence = await failureOf(info(rui));
			assert.ok(fence instanceof RuiStoreFailedError);
			await Promise.all(["headers", "body", "refusal"].map((name) => receipt(name, "closed", deadline)));
			assert.equal(await headers, fence);
			assert.equal(await body, fence);
			assert.equal(await refusal, fence);
			await rui.close();
			assert.equal(await failureOf(info(rui)), fence);
		} finally {
			await close();
		}
	});

	await t.test("a store_fenced line written more than 2 s after the connection drops still latches the pending call", async () => {
		const { rui, close } = await openScripted([{ kind: "late_fence" }]);
		try {
			const pending = await failureOf(info(rui));
			assert.ok(pending instanceof RuiStoreFailedError);
			assert.equal(await failureOf(info(rui)), pending);
		} finally {
			await close();
		}
	});

	await t.test("a store_fenced line that a Host writes before exiting latches a call that already succeeded", async () => {
		const { rui, close } = await openScripted([{ kind: "reply_then_fence", status: 200, body: "{}" }]);
		try {
			const exited = once(rui, "exit");
			await info(rui);
			const [event] = await exited;
			assert.equal(event.restarting, false, "a fenced Host is not restarted");
			const later = await failureOf(info(rui));
			assert.ok(later instanceof RuiStoreFailedError);
		} finally {
			await close();
		}
	});

	await t.test("activity watchers parked before the latch reject with it", async () => {
		const { rui, close } = await openScripted([{ kind: "reply", status: 500, body: canonical }]);
		const controller = new AbortController();
		try {
			const watch = rui.getSession("k7m2qx").watch({ signal: controller.signal });
			const parked = failureOf(watch.next());
			const latch = await failureOf(info(rui));
			assert.ok(latch instanceof RuiStoreFailedError);
			assert.equal(await parked, latch);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("a line that closes twice without answering a watch set ends its watchers, rather than reconnecting forever", async () => {
		const { rui, close } = await openScriptedLine([[{ silent: true }], [{ silent: true }]], [{ kind: "reply", status: 200, body: emptyPage }]);
		const controller = new AbortController();
		try {
			const watch = rui.getSession("k7m2qx").watch({ signal: controller.signal });
			const failure = await failureOf(watch.next());
			assert.ok(failure instanceof RuiUnavailableError, `expected the closed-line failure, got ${String(failure)}`);
			assert.match(failure.message, /closed its line twice/);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("a store_failed line frame latches the watchers parked on it and every call", async () => {
		const { rui, close } = await openScriptedLine([[{ type: "failed", code: "store_failed" }]], [{ kind: "reply", status: 200, body: emptyPage }]);
		const controller = new AbortController();
		try {
			const watch = rui.getSession("k7m2qx").watch({ signal: controller.signal });
			const parked = await failureOf(watch.next());
			assert.ok(parked instanceof RuiStoreFailedError, "the line's fence latches the watcher");
			assert.equal(await failureOf(info(rui)), parked);
		} finally {
			controller.abort();
			await close();
		}
	});

	await t.test("a canonical_store_failure refusal of the line latches the parked watcher and the next call with the same error", async () => {
		const { rui, close } = await openScriptedLine([[{ refuse: { status: 500, body: canonical } }]], []);
		const controller = new AbortController();
		try {
			const watch = rui.getSession("k7m2qx").watch({ signal: controller.signal });
			const parked = await failureOf(watch.next());
			assert.ok(parked instanceof RuiStoreFailedError, `expected the latch, got ${String(parked)}`);
			assert.equal(parked.code, "store_failed");
			assert.equal(await failureOf(info(rui)), parked);
		} finally {
			controller.abort();
			await close();
		}
	});

	const dispatchOutcomes: { name: string; steps: Step[]; latched: boolean; restarting?: boolean }[] = [
		{
			name: "a 503 dispatch_fenced followed by a store_fenced line and an exit latches RuiStoreFailedError, and the Host is not restarted",
			steps: [{ kind: "reply_then_fence", status: 503, body: dispatched }],
			latched: true,
			restarting: false,
		},
		{
			name: "a 503 dispatch_fenced followed by a plain exit, as a stop or cleanup phase does, is its own error and the Host restarts",
			steps: [{ kind: "reply_then_exit", status: 503, body: dispatched }],
			latched: false,
			restarting: true,
		},
		{
			name: "a 503 dispatch_fenced from a Host still running past the grace is its own error and does not latch",
			steps: [{ kind: "reply", status: 503, body: dispatched }],
			latched: false,
		},
	];
	for (const outcome of dispatchOutcomes) {
		await t.test(outcome.name, async () => {
			const { rui, close } = await openScripted(outcome.steps, []);
			try {
				const exited = outcome.restarting === undefined ? undefined : once(rui, "exit");
				const first = await failureOf(info(rui));
				if (outcome.latched) {
					assert.ok(first instanceof RuiStoreFailedError);
					assert.equal(first.code, "store_failed");
				} else {
					assert.ok(first instanceof RuiRequestError);
					assert.equal(first.code, "dispatch_fenced");
					assert.ok(!(first instanceof RuiStoreFailedError));
				}
				if (exited) {
					const [event] = await exited;
					assert.equal(event.restarting, outcome.restarting);
				}
				const later = await failureOf(info(rui));
				if (outcome.latched) assert.equal(later, first);
				else assert.equal(later, undefined, "a Host that is not fenced still answers");
			} finally {
				await close();
			}
		});
	}

	await t.test("an exit without the fence line restarts the Host and the call gets RuiUnavailableError, not the latch", async () => {
		const { rui, close } = await openScripted([{ kind: "exit" }], [{ kind: "exit" }], []);
		try {
			const lost = await failureOf(info(rui));
			assert.ok(lost instanceof RuiUnavailableError);
			assert.ok(!(lost instanceof RuiStoreFailedError));
			assert.ok(Buffer.isBuffer(await info(rui)), "the restarted Host answers later calls");
		} finally {
			await close();
		}
	});

	await t.test("a retry keeps its built body and sends it to the newly ready Host instance", async () => {
		const { rui, close } = await openScripted([{ kind: "exit" }], [{ kind: "echo" }]);
		try {
			const before = rui.hostInfo?.instance;
			let builds = 0;
			const reply = await rui.exchange("/v1/scripted", (store) => JSON.stringify({ store, key: ++builds }));
			const restarted = rui.hostInfo;
			assert.ok(restarted);
			assert.notEqual(restarted.instance, before);
			assert.equal(builds, 1);
			assert.deepEqual(JSON.parse(reply.toString()), {
				sentInstance: restarted.instance,
				body: JSON.stringify({ store: restarted.store, key: 1 }),
			});
		} finally {
			await close();
		}
	});

	await t.test("only a current-wire HTTP fence with unique root authority fields latches", async () => {
		const storeCode = "canonical_store_failure";
		const dispatchCode = "dispatch_fenced";
		const fields = canonical.slice(1, -1);
		const ordinary = [
			{ status: 500, body: unrelatedInvocation, code: "invalid_arguments" },
			{ status: 503, body: unrelatedBusy, code: "ordinary_capacity_exhausted" },
			{ status: 503, body: canonical, code: storeCode },
			{ status: 500, body: canonical.replace(`"${WIRE_VERSION}"`, '"0"'), code: storeCode },
			{ status: 500, body: `{${fields},"co\\u0064e":"${storeCode}"}`, code: storeCode },
			{ status: 500, body: `{"vers\\u0069on":"0",${fields}}`, code: storeCode },
			{ status: 500, body: `{"ty\\u0070e":"busy",${fields}}`, code: storeCode },
			{ status: 500, body: JSON.stringify({ version: WIRE_VERSION, type: "invocation_error", answer: { status: "invocation_error", code: storeCode } }), code: storeCode },
			{ status: 500, body: `{${fields},"extra":[}`, code: "http_500" },
			{ status: 500, body: dispatched, code: dispatchCode },
			{ status: 503, body: dispatched.replace(`"${WIRE_VERSION}"`, '"0"'), code: dispatchCode },
		];
		const steps = ordinary.map(({ status, body }): Step => ({ kind: "reply", status, body }));
		const extended = `{${fields.replace('"code"', '"co\\u0064e"')},"extra":"\\\"}","extra":{"code":"other"}}`;
		const { rui, close } = await openScripted([
			...steps,
			{ kind: "reply", status: 200, body: "{}" },
			{ kind: "reply", status: 500, body: extended },
		]);
		try {
			for (const { code } of ordinary) {
				const failure = await failureOf(info(rui));
				assert.ok(failure instanceof RuiRequestError, `expected an ordinary refusal with ${code}`);
				assert.equal(failure.code, code);
			}
			assert.ok(Buffer.isBuffer(await info(rui)));
			assert.ok(await failureOf(info(rui)) instanceof RuiStoreFailedError);
		} finally {
			await close();
		}
	});
});

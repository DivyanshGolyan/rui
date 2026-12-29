import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";

import { appTool, Rui, type AppTool, type Session } from "../src/index.ts";
import { SCRIPTED_MODEL, ScriptedProvider } from "../src/testing.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

function gated(name: string, replay: "safe" | "unsafe") {
	const runs: { input: unknown; signal: AbortSignal; open: (text: string) => void }[] = [];
	const waiters: ((index: number) => void)[] = [];
	const tool = appTool({
		name,
		description: `${name} answers when the test opens its gate.`,
		inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
		replay,
		...(replay === "safe" ? { restartLimit: 1 } : {}),
		waitMs: 60_000,
		run: (input, context) => new Promise<string>((resolve, reject) => {
			context.signal.addEventListener("abort", () => reject(context.signal.reason), { once: true });
			runs.push({ input, signal: context.signal, open: resolve });
			waiters.shift()?.(runs.length - 1);
		}),
	});
	return {
		tool,
		runs,
		started(index: number): Promise<void> {
			if (runs.length > index) return Promise.resolve();
			return new Promise((resolve, reject) => {
				waiters.push((seen) => { if (seen >= index) resolve(); });
				AbortSignal.timeout(30_000).addEventListener("abort", () => reject(new Error(`${name} did not start run ${index + 1}`)), { once: true });
			});
		},
	};
}

async function connect(provider: ScriptedProvider, root: string): Promise<Rui> {
	return Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
}

async function startSession(rui: Rui, root: string, tools: readonly AppTool[]): Promise<Session> {
	const session = await rui.sessions.create({
		workspace: root, connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100000, tools: [], permissionMode: "bypass", appTools: tools,
	}, { idempotencyKey: "session" });
	await session.send("call the tool", { idempotencyKey: "message" });
	return session;
}

async function turnResults(session: Session, t: TestContext): Promise<string[]> {
	const found: string[] = [];
	for await (const entry of session.listActivity({ follow: true, signal: AbortSignal.any([t.signal, AbortSignal.timeout(30_000)]) })) {
		if (entry.kind === "tool_result") found.push(entry.text ?? await session.readContent(entry));
		if (entry.kind === "turn_ended") return found;
	}
	throw new Error("the Turn did not end");
}

function tempRoot(t: TestContext): string {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-app-call-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	return root;
}

test("APC-1 an app answers a call through a real Host regardless of schema key order", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	provider.queue({ toolCalls: [{ name: "echo", arguments: { text: "hi" }, callId: "echo-call" }] }, { text: "done" });
	const echo = appTool({
		name: "echo", description: "Echo repeats its text.", replay: "safe", waitMs: 5_000,
		inputSchema: { type: "object", properties: { text: { type: "string", minLength: 1 } }, required: ["text"] },
		run(input) {
			if (!input || typeof input !== "object" || !("text" in input)) throw new Error("missing text");
			return `echo ${input.text}`;
		},
	});
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await startSession(rui, root, [echo]);
		const server = rui.tools.serve(session.id, [{
			...echo, restartLimit: 3,
			inputSchema: { required: ["text"], properties: { text: { minLength: 1, type: "string" } }, type: "object" },
		}]);
		try {
			assert.deepEqual(await turnResults(session, t), ["echo hi"]);
		} finally {
			server.close();
			await server.done;
		}
		assert.equal(provider.requests.length, 2);
		assert.match(JSON.stringify(provider.requests[1]), /echo hi/);
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("serve names a mismatched tool and leaves the waiting call for the matching server", { skip, timeout: 15_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	provider.queue({ toolCalls: [{ name: "lookup", arguments: {}, callId: "lookup-call" }] }, { text: "done" });
	const lookup = appTool({ name: "lookup", description: "Find a record.", inputSchema: { type: "object" }, run: () => "found" });
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await startSession(rui, root, [lookup]);
		const wrong = rui.tools.serve(session.id, [{ ...lookup, description: "Delete a record.", run: () => "wrong" }], { signal: t.signal });
		await assert.rejects(wrong.done, /lookup.*definition/i);
		const server = rui.tools.serve(session.id, [lookup]);
		try {
			assert.deepEqual(await turnResults(session, t), ["found"]);
		} finally {
			server.close();
			await server.done;
		}
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("an invalid served name rejects done after one claim", { skip, timeout: 15_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	const lookup = appTool({ name: "lookup", description: "Find a record.", inputSchema: { type: "object" }, run: () => "found" });
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await rui.sessions.create({
			workspace: root, connection: "openai", model: SCRIPTED_MODEL, tools: [], appTools: [lookup],
		}, { idempotencyKey: "invalid-served-name" });
		const exchange = t.mock.method(rui, "exchange");
		const server = rui.tools.serve(session.id, [lookup, { ...lookup, name: "bad.name" }], { signal: t.signal });
		await assert.rejects(server.done, { name: "RuiRequestError", code: "InvalidToolName" });
		assert.equal(exchange.mock.calls.filter(({ arguments: [path] }) => path === "/v1/app-call-claim").length, 1);
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("APC-2 a safe call the app drops is offered again under the same call and answered by the next app", { skip, timeout: 60_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	provider.queue({ toolCalls: [{ name: "fetch", arguments: { text: "page" }, callId: "fetch-call" }] }, { text: "done" });
	const fetch = gated("fetch", "safe");
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await startSession(rui, root, [fetch.tool]);
		const first = rui.tools.serve(session.id, [fetch.tool]);
		await fetch.started(0);
		first.close();
		await first.done;
		assert.ok(fetch.runs[0]!.signal.aborted);
		const second = rui.tools.serve(session.id, [fetch.tool]);
		try {
			await fetch.started(1);
			assert.deepEqual(fetch.runs[1]!.input, { text: "page" });
			fetch.runs[1]!.open("fetched page");
			assert.deepEqual(await turnResults(session, t), ["fetched page"]);
		} finally {
			second.close();
			await second.done;
		}
		assert.equal(fetch.runs.length, 2);
		assert.equal(fetch.runs[1]!.signal.aborted, false);
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

test("APC-3 after a Host restart a held safe call is offered again, and a held unsafe call ends uncertain", { skip, timeout: 90_000 }, async (t) => {
	const root = tempRoot(t);
	const provider = await ScriptedProvider.start();
	provider.queue(
		{ toolCalls: [{ name: "fetch", arguments: { text: "page" }, callId: "fetch-call" }, { name: "charge", arguments: { text: "card" }, callId: "charge-call" }] },
		{ text: "done" },
	);
	const fetch = gated("fetch", "safe");
	const charge = gated("charge", "unsafe");
	let rui: Rui | undefined;
	try {
		rui = await connect(provider, root);
		const session = await startSession(rui, root, [fetch.tool, charge.tool]);
		const first = rui.tools.serve(session.id, [fetch.tool, charge.tool], { signal: t.signal });
		await Promise.all([fetch.started(0), charge.started(0)]);
		const closing = rui.close();
		assert.equal(rui.close(), closing);
		await closing;
		await first.done;
		assert.ok(fetch.runs[0]!.signal.aborted);
		assert.ok(charge.runs[0]!.signal.aborted);
		rui = await connect(provider, root);
		const reopened = await startSession(rui, root, [fetch.tool, charge.tool]);
		assert.equal(reopened.id, session.id);
		const second = rui.tools.serve(reopened.id, [fetch.tool, charge.tool]);
		try {
			await fetch.started(1);
			assert.equal(charge.runs.length, 1, "an unsafe call is never run again");
			fetch.runs[1]!.open("fetched page");
			const results = await turnResults(reopened, t);
			assert.equal(results.length, 2, JSON.stringify(results));
			assert.ok(results.includes("fetched page"), JSON.stringify(results));
			assert.equal(charge.runs.length, 1, "an unsafe call is never run again");
		} finally {
			second.close();
			await second.done;
		}
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
});

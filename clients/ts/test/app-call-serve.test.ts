import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { appTool, recordDigest, serveAppTools, type AppTool, type ServeLink } from "../src/app-tools.ts";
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

function scripted(options: { calls: Call[]; resolved?: Set<string>; argumentsText?: string; claim?: (request: Record<string, unknown>) => Promise<Buffer> | undefined; openedClosed?: boolean }) {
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
		async exchange(path, build) {
			const request = JSON.parse(build("/store")) as Record<string, unknown>;
			requests.push({ path, ...request });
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
		lane: "abc123", line: "7", claim: "1", served: [recordDigest(alpha), recordDigest(beta)],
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

test("a claim whose reply is lost is sent again under the same number, so the call it took is answered", async () => {
	let failures = 1;
	const host = scripted({
		calls: [{ handle: "h1", session: "abc123", action: "4", name: "alpha" }],
		claim: () => (failures-- > 0 ? Promise.reject(new Error("connection reset")) : undefined),
	});
	const server = serveAppTools(host.link, "abc123", [alpha]);
	await settle();
	host.hello();
	await until(() => host.requests.some((request) => request.path === "/v1/app-call-result"));
	const claims = host.requests.filter((request) => request.path === "/v1/app-call-claim").map((request) => request.claim);
	assert.deepEqual(claims, ["1", "1", "2"]);
	assert.ok(host.requests.some((request) => request.path === "/v1/app-call-result" && request.handle === "h1"));
	server.close();
	await server.done;
});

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

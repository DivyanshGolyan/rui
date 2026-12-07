import assert from "node:assert/strict";
import { test } from "node:test";

import { appTool, recordDigest, serveAppTools, type AppTool, type ServeLink } from "../src/app-tools.ts";
import type { Line, LineHandler } from "../src/line.ts";

const alpha = appTool({
	name: "alpha",
	description: "Alpha runs the first app tool.",
	inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
	replay: "safe",
	restartLimit: 2,
	waitMs: 5000,
	run: (input) => `alpha got ${(input as { text: string }).text}`,
});
const beta = appTool({ name: "beta", description: "Beta has the default policy.", inputSchema: { type: "object" }, run: () => "beta" });

test("an app computes the record digests the Host stores for its declaration", () => {
	// The same values are pinned in src/tool_record.zig, from the Host's own parse of this declaration.
	assert.equal(recordDigest(alpha), "bff456b1588283b5bcb3927319c37287dbdd91f8067e7342efed86ba95ed0c9c");
	assert.equal(recordDigest(beta), "d6550c8e402c0f48a42b97754d157d9b67fac73cd30e9a0730d9612654d0b178");
	// The policy is part of the digest, and an unsafe tool's restart limit is not.
	assert.notEqual(recordDigest({ ...beta, waitMs: 60_000 }), recordDigest(beta));
	assert.equal(recordDigest({ ...beta, restartLimit: 5 }), recordDigest(beta));
});

type Call = { handle: string; session: string; action: string; name: string };

function scripted(options: { calls: Call[]; resolved?: Set<string>; argumentsText?: string }) {
	const requests: Record<string, unknown>[] = [];
	let handler: LineHandler | undefined;
	let closed = false;
	const line = {
		watchAll() {},
		close() {
			closed = true;
		},
	} as unknown as Line;
	const link: ServeLink = {
		async exchange(path, build) {
			const request = JSON.parse(build("/store")) as Record<string, unknown>;
			requests.push({ path, ...request });
			switch (path) {
				case "/v1/app-call-claim":
					return Buffer.from(JSON.stringify({ call: options.calls.shift() ?? null }));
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
			return line;
		},
	};
	return {
		link,
		requests,
		line,
		hello: () => handler!.frame({ type: "hello", line: 7, instance: "ab" }),
		changed: (session: string) => handler!.frame({ type: "changed", session }),
		closeLine: () => handler!.closed(line, undefined),
		isClosed: () => closed,
	};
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
	// A stop resolved the first call: the nudge for its Session aborts it, and only it.
	resolved.add("1");
	host.changed("s1aaaa");
	await settle();
	assert.deepEqual(signals.map((signal) => signal.aborted), [true, false]);
	// The line closes: the Host cuts off what it held, so the second call aborts too.
	host.closeLine();
	assert.ok(signals[1]!.aborted);
	for (const release of releases) release();
	await settle();
	assert.equal(host.requests.filter((request) => request.path === "/v1/app-call-result").length, 0);
	server.close();
	await server.done;
});

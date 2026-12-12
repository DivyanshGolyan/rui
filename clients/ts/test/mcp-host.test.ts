import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtemp, realpath, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";

import { Rui, RuiMcpError } from "../src/index.ts";

const binary = process.env.RUI_BINARY;

test("live MCP edits change the native Host's tool list and preserve disabled state across replacement", {
	skip: binary ? false : "set RUI_BINARY to a built rui",
	timeout: 30_000,
}, async (t) => {
	assert.ok(binary);
	const root = await realpath(await mkdtemp(join(tmpdir(), "rui-live-mcp-")));
	const fixture = createServer((request, response) => {
		let body = "";
		request.setEncoding("utf8");
		request.on("data", (chunk: string) => { body += chunk; });
		request.on("end", () => {
			const { method, id } = JSON.parse(body);
			const name = request.url === "/first" ? "first_tool" : "second_tool";
			response.writeHead(200, { "content-type": "application/json", connection: "close" });
			const answer = method === "tools/list"
				? { result: { tools: [{ name, description: name, inputSchema: { type: "object", properties: {} } }] } }
				: { error: { code: -32601, message: "unsupported" } };
			response.end(JSON.stringify({ jsonrpc: "2.0", id, ...answer }));
		});
	});
	const previousHome = process.env.HOME;
	let rui: Rui | undefined;
	try {
		process.env.HOME = root;
		fixture.listen(0, "127.0.0.1");
		await once(fixture, "listening");
		const address = fixture.address();
		assert.ok(address && typeof address !== "string");
		const url = `http://127.0.0.1:${address.port}`;
		rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, providers: {} }, { binary });
		const { mcp, pid } = rui;
		async function listed(tool: string) {
			for (;;) {
				const current = await mcp.get("docs");
				if (current.status === "connected" && current.tools === 1) {
					assert.deepEqual(current.tool_names, [tool]);
					return;
				}
				await delay(25, undefined, { signal: t.signal });
			}
		}
		assert.deepEqual(await mcp.list(), []);
		await mcp.add("docs", { url: `${url}/first` });
		await listed("first_tool");
		assert.equal((await mcp.disable("docs")).status, "disabled");
		const replacement = await mcp.update("docs", { url: `${url}/second` });
		assert.equal(replacement.enabled, false);
		assert.equal(replacement.status, "disabled");
		await mcp.enable("docs");
		await listed("second_tool");
		assert.equal((await mcp.reload("docs"))[0]?.name, "docs");
		assert.equal((await rui.reloadTools("docs"))[0]?.outcome, "listed");
		await mcp.remove("docs");
		assert.deepEqual(await mcp.list(), []);
		await assert.rejects(mcp.get("docs"), RuiMcpError);
		assert.equal(rui.pid, pid);
	} finally {
		if (previousHome === undefined) delete process.env.HOME;
		else process.env.HOME = previousHome;
		await rui?.close();
		fixture.close();
		await rm(root, { recursive: true, force: true });
	}
});

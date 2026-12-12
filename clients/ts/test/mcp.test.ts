import assert from "node:assert/strict";
import { test } from "node:test";

import { McpServers, RuiMcpError, RuiRequestError, RuiUnavailableError, type McpServer } from "../src/index.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { openScripted } from "./scripted-host.ts";

const server: McpServer = {
	name: "docs", enabled: true, transport: "http", url: "https://example.org/mcp",
	status: "authentication_required", auth: "pending", tools: 0, left_out: 0,
};

function reply(servers: McpServer[], fields: object = {}) {
	return JSON.stringify({ version: WIRE_VERSION, type: "mcp_management", servers, ...fields });
}

test("MCP operations address the current Store and preserve nested settings and authorization URLs", async () => {
	const store = 'store"\n';
	const authorizationUrl = "https://example.org/authorize?state=a%2Bb";
	const commands: unknown[] = [];
	const mcp = new McpServers(async (path, build) => {
		assert.equal(path, "/v1/control/mcp-manage");
		const { command, ...envelope } = JSON.parse(build(store));
		assert.deepEqual(envelope, { version: WIRE_VERSION, kind: "mcp_manage", store });
		commands.push(command);
		return Buffer.from(reply(command.operation === "remove" ? [] : [server],
			command.operation === "sign_in" ? { authorization_url: authorizationUrl } : {}));
	});
	const name = server.name;
	const http = { url: "https://example.org/mcp", bearerToken: { file: "/private/token" } };
	const local = { stdio: { command: "docs", args: ["one argument", ""], env: { TOKEN: { env: "DOCS_TOKEN" } } } };
	assert.deepEqual(await mcp.list(), [server]);
	assert.deepEqual(await mcp.get(name), server);
	assert.deepEqual(await mcp.add(name, http), server);
	assert.deepEqual(await mcp.update(name, local), server);
	assert.deepEqual(await mcp.disable(name), server);
	assert.deepEqual(await mcp.enable(name), server);
	assert.deepEqual(await mcp.reload(name), [server]);
	assert.deepEqual(await mcp.reload(), [server]);
	assert.deepEqual(await mcp.signIn(name), { server, authorizationUrl });
	assert.deepEqual(await mcp.signOut(name), server);
	assert.equal(await mcp.remove(name), undefined);
	assert.deepEqual(commands, [
		{ operation: "list" }, { operation: "get", name },
		{ operation: "add", name, config: http }, { operation: "update", name, config: local },
		{ operation: "disable", name }, { operation: "enable", name },
		{ operation: "reload", name }, { operation: "reload" },
		{ operation: "sign_in", name }, { operation: "sign_out", name }, { operation: "remove", name },
	]);
});

test("MCP distinguishes action failures, disconnected servers and missing or mismatched replies", async () => {
	const mcp = (body: string) => new McpServers(async () => Buffer.from(body));
	const disconnected = { ...server, status: "disconnected", error: "connection refused" } satisfies McpServer;
	assert.deepEqual(await mcp(reply([disconnected])).get(server.name), disconnected);
	await assert.rejects(mcp(reply([], { error: "unknown server" })).get(server.name),
		(error: unknown) => error instanceof RuiMcpError && error.message === "unknown server");
	for (const body of ["{}", reply([]), reply([server, server]), reply([{ ...server, name: "other" }])]) {
		await assert.rejects(mcp(body).get(server.name),
			(error: unknown) => error instanceof RuiRequestError && error.code === "invalid_response");
	}
});

test("a replacement Host never receives an interrupted MCP edit", async (t) => {
	const host = await openScripted([{ kind: "exit" }], [{ kind: "reply", status: 200, body: reply([server]) }]);
	t.after(host.close);
	await assert.rejects(host.rui.mcp.remove(server.name), RuiUnavailableError);
	assert.deepEqual(await host.rui.mcp.list(), [server]);
});

test("MCP reads retry after a Host restart", async (t) => {
	const host = await openScripted([{ kind: "exit" }], [{ kind: "reply", status: 200, body: reply([server]) }]);
	t.after(host.close);
	assert.deepEqual(await host.rui.mcp.get(server.name), server);
});

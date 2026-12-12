import { RuiRequestError } from "./errors.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Exchange = (path: string, build: (store: string) => string, retry: boolean) => Promise<Buffer>;

type Schemas = components["schemas"];
type Request = Schemas["McpManageRequest"];
type Reply = Schemas["McpManageReply"];
type Config = Schemas["McpServerConfig"];

/** One HTTP or stdio entry in the Host's MCP settings. */
export type McpServerConfig = Config & (
	| { url: string; stdio?: null }
	| { stdio: NonNullable<Config["stdio"]> & { command: string }; url?: null }
);

/** Current Host status, with connection details and tool counts. */
export type McpServer = Reply["servers"][number];

/** Open authorizationUrl in a browser when present, then check the server with get(). */
export interface McpSignIn {
	server: McpServer;
	authorizationUrl?: string;
}

/** The Host could not complete an MCP management operation. */
export class RuiMcpError extends Error {
	override readonly name = "RuiMcpError";
}

/** Manage the running Host's MCP servers across Sessions. */
export class McpServers {
	readonly #exchange: Exchange;

	constructor(exchange: Exchange) {
		this.#exchange = exchange;
	}

	/** List all configured servers, including disabled servers. */
	async list(): Promise<McpServer[]> {
		return (await this.#manage({ operation: "list" })).servers;
	}

	/** Inspect a server's connection, authentication and tools. */
	get(name: string): Promise<McpServer> {
		return this.#one({ operation: "get", name });
	}

	/** Add a server to this Host. Check its status to see whether it connected. */
	add(name: string, config: McpServerConfig): Promise<McpServer> {
		return this.#one({ operation: "add", name, config });
	}

	/** Replace the entire configuration while keeping the server's enabled state. */
	update(name: string, config: McpServerConfig): Promise<McpServer> {
		return this.#one({ operation: "update", name, config });
	}

	/** Reconnect a disabled server. */
	enable(name: string): Promise<McpServer> {
		return this.#one({ operation: "enable", name });
	}

	/** Stop offering the server's tools and keep its configuration. */
	disable(name: string): Promise<McpServer> {
		return this.#one({ operation: "disable", name });
	}

	/** Refresh a named server or all servers when the name is omitted. */
	async reload(name?: string): Promise<McpServer[]> {
		return (await this.#manage(name === undefined ? { operation: "reload" } : { operation: "reload", name })).servers;
	}

	/** Start OAuth sign-in without waiting for the browser flow to finish. */
	async signIn(name: string): Promise<McpSignIn> {
		const reply = await this.#manage({ operation: "sign_in", name });
		const server = singleServer(reply, name);
		return reply.authorization_url === undefined ? { server } : { server, authorizationUrl: reply.authorization_url };
	}

	/** Sign out of the named server. */
	signOut(name: string): Promise<McpServer> {
		return this.#one({ operation: "sign_out", name });
	}

	/** Remove a server and its configuration from this Host. */
	async remove(name: string): Promise<void> {
		await this.#manage({ operation: "remove", name });
	}

	async #one(command: Extract<Request["command"], { name: string }>): Promise<McpServer> {
		return singleServer(await this.#manage(command), command.name);
	}

	async #manage(command: Request["command"]): Promise<Reply> {
		const bytes = await this.#exchange("/v1/control/mcp-manage", (store) => JSON.stringify({
			version: WIRE_VERSION, kind: "mcp_manage", store, command,
		} satisfies Request), command.operation === "list" || command.operation === "get");
		const reply: Reply = JSON.parse(bytes.toString("utf8"));
		if (reply?.type !== "mcp_management" || !Array.isArray(reply.servers)) throw invalidReply();
		if (reply.error !== undefined) throw new RuiMcpError(reply.error);
		return reply;
	}
}

function singleServer(reply: Reply, name: string): McpServer {
	const [server] = reply.servers;
	if (reply.servers.length !== 1 || !server || server.name !== name) throw invalidReply();
	return server;
}

function invalidReply(): RuiRequestError {
	return new RuiRequestError("invocation_error", "invalid_response");
}

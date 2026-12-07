import { once } from "node:events";
import { createServer, type Http2Server, type ServerHttp2Session } from "node:http2";

import type { HostSettings } from "./client.ts";

/** One model call the test scripts: what the next request the Host sends gets back. */
export type ScriptedReply =
	| { text: string; reasoning?: ScriptedReasoning }
	| { toolCalls: { name: string; arguments: unknown; callId?: string }[]; reasoning?: ScriptedReasoning }
	| { failure: { status: number; body?: string } }
	| { contextOverflow: true };

/** Readable reasoning the model shows before its output: summary texts and reasoning texts, in order. */
export interface ScriptedReasoning {
	summary?: string[];
	text?: string[];
}

/** A request body the Host sent, as the provider received it. */
export interface ScriptedRequest {
	model: string;
	instructions?: string;
	tools?: unknown[];
	input: unknown[];
	[field: string]: unknown;
}

/** The model the scripted provider lists and answers as. */
export const SCRIPTED_MODEL = "scripted";

/**
 * A local model provider for application tests. It speaks the Responses wire the Host's OpenAI codec speaks,
 * over plain HTTP/2 on 127.0.0.1, so it needs no network, key or certificate.
 */
export class ScriptedProvider {
	/** Every request the Host sent to the Responses endpoint, in order. */
	readonly requests: ScriptedRequest[] = [];
	readonly #replies: ScriptedReply[] = [];
	readonly #server: Http2Server;
	readonly #connections = new Set<ServerHttp2Session>();
	readonly #port: number;

	private constructor(server: Http2Server, port: number) {
		this.#server = server;
		this.#port = port;
		server.on("session", (connection) => {
			this.#connections.add(connection);
			connection.on("close", () => this.#connections.delete(connection));
		});
	}

	static async start(): Promise<ScriptedProvider> {
		const server = createServer();
		server.listen(0, "127.0.0.1");
		await once(server, "listening");
		const address = server.address();
		if (address === null || typeof address === "string") throw new Error("the scripted provider has no TCP address");
		const provider = new ScriptedProvider(server, address.port);
		server.on("stream", (stream, headers) => {
			const chunks: Buffer[] = [];
			stream.on("data", (chunk: Buffer) => chunks.push(chunk));
			stream.on("end", () => {
				const path = String(headers[":path"]);
				if (path === "/v1/models") {
					stream.respond({ ":status": 200, "content-type": "application/json" });
					stream.end(JSON.stringify({ object: "list", data: [{ id: SCRIPTED_MODEL, object: "model", owned_by: "scripted" }] }));
					return;
				}
				if (path !== "/v1/responses") {
					stream.respond({ ":status": 404 });
					stream.end();
					return;
				}
				provider.requests.push(JSON.parse(Buffer.concat(chunks).toString("utf8")) as ScriptedRequest);
				const { status, type, body } = answer(provider.#replies.shift(), provider.requests.length);
				stream.respond({ ":status": status, "content-type": type });
				stream.end(body);
			});
		});
		return provider;
	}

	/** Host settings that route the `openai` connection to this provider; merge them into `Rui.connect`'s settings. */
	get settings(): Pick<HostSettings, "providers"> {
		return { providers: { openai: { endpoint: `http://127.0.0.1:${this.#port}/v1/responses`, unauthenticated: true } } };
	}

	/** Adds replies for the next requests, in order. A request with none queued gets an HTTP 500. */
	queue(...replies: ScriptedReply[]): void {
		this.#replies.push(...replies);
	}

	async close(): Promise<void> {
		for (const connection of this.#connections) connection.destroy();
		await new Promise<void>((resolve) => this.#server.close(() => resolve()));
	}
}

function answer(reply: ScriptedReply | undefined, index: number): { status: number; type: string; body: string } {
	if (reply === undefined) return { status: 500, type: "application/json", body: JSON.stringify({ error: { code: "scripted_reply_missing", message: `no reply queued for request ${index}` } }) };
	if ("failure" in reply) return { status: reply.failure.status, type: "application/json", body: reply.failure.body ?? JSON.stringify({ error: { code: "scripted_failure" } }) };
	if ("contextOverflow" in reply) return { status: 400, type: "application/json", body: JSON.stringify({ error: { code: "context_length_exceeded" } }) };
	const reasoning = reply.reasoning === undefined ? [] : [{
		type: "reasoning", id: `rs-${index}`,
		summary: (reply.reasoning.summary ?? []).map((text) => ({ type: "summary_text", text })),
		content: (reply.reasoning.text ?? []).map((text) => ({ type: "reasoning_text", text })),
		// The Host continues a Turn only from reasoning it can hand back; a real provider seals it the same way.
		encrypted_content: `sealed-${index}`,
	}];
	const output = "text" in reply
		? [{ type: "message", id: `msg-${index}`, status: "completed", role: "assistant", phase: "final_answer", content: [{ type: "output_text", text: reply.text, annotations: [] }] }]
		: reply.toolCalls.map((call, position) => ({
			type: "function_call", id: `fc-${index}-${position}`, status: "completed", name: call.name,
			call_id: call.callId ?? `call-${index}-${position}`,
			arguments: typeof call.arguments === "string" ? call.arguments : JSON.stringify(call.arguments),
		}));
	const items: { type: string; id: string }[] = [...reasoning, ...output];
	const events = [
		...items.flatMap((item, position) => [
			{ type: "response.output_item.added", output_index: position, item: { type: item.type, id: item.id } },
			{ type: "response.output_item.done", output_index: position, item },
		]),
		{ type: "response.completed", response: { id: `resp-${index}`, status: "completed", model: SCRIPTED_MODEL, output: items, usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 } } },
	];
	return { status: 200, type: "text/event-stream", body: events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n" };
}

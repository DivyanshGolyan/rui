import { isUtf8 } from "node:buffer";
import { createHash } from "node:crypto";
import { addAbortListener } from "node:events";
import { existsSync, readFileSync } from "node:fs";
import { request, type ClientRequest, type IncomingMessage } from "node:http";

import type { Attempt } from "./profile.ts";
import { RuiRequestError, type RequestAnswer } from "./errors.ts";
import { ERROR_TYPES } from "./rejections.ts";
import type { components } from "./wire.ts";

export const WIRE_VERSION = wireVersion();

function wireVersion(): string {
	const packed = new URL("./wire-version.json", import.meta.url);
	if (existsSync(packed)) return JSON.parse(readFileSync(packed, "utf8")).wire_version;
	return wireVersionOf(readFileSync(new URL("../../../openapi.json", import.meta.url)));
}

export function wireVersionOf(contract: Uint8Array): string {
	return createHash("sha256").update(contract).digest("hex").slice(0, 8);
}

const MAX_REPLY_BYTES = 64 * 1024 * 1024;

const TRANSFER_IDLE_MS = 60_000;

export interface Post {
	attempt?: Attempt | undefined;
	socketPath: string;
	path: string;
	body: string;
	instance?: string;
	environment?: Buffer;
	limits?: ReplyLimits;
	signal?: AbortSignal;
}

export interface ReplyLimits {
	prefix?: number;
	max?: number;
	idleMs?: number;
}

export class ConnectionError extends Error {
	override readonly name = "ConnectionError";
}

export class HostFenceReply extends RuiRequestError {
	readonly kind: "store" | "dispatch";

	constructor(kind: HostFenceReply["kind"], status: number) {
		if (kind === "store") super("invocation_error", "canonical_store_failure", undefined, undefined, status);
		else super("host_unavailable", "dispatch_fenced", undefined, undefined, status);
		this.kind = kind;
	}
}

export function post(call: Post): Promise<Buffer> {
	if (call.signal?.aborted) return Promise.reject(call.signal.reason);
	const json = Buffer.from(call.body);
	const payload = call.environment ? Buffer.concat([call.environment, json]) : json;
	const headers: Record<string, string> = {
		"Content-Type": "application/json",
		"Content-Length": String(payload.length),
		"X-Rui-Wire-Version": WIRE_VERSION,
	};
	if (call.instance !== undefined) headers["X-Rui-Host-Instance"] = call.instance;
	if (call.environment !== undefined) headers["X-Rui-Environment-Bytes"] = String(call.environment.length);
	if (call.attempt) headers["X-Rui-Profile"] = call.attempt.id;
	let timings: string[] | undefined;
	const result = new Promise<Buffer>((resolve, reject) => {
		const outgoing = request({ socketPath: call.socketPath, path: call.path, method: "POST", headers, agent: false });
		if (call.attempt) outgoing.on("response", (response) => { timings = response.headersDistinct["x-rui-profile"]; });
		readHttpReply(outgoing, call, reject, resolve);
		outgoing.end(payload);
	});
	return call.attempt ? result.finally(() => call.attempt?.finish(timings)) : result;
}

export function readHttpReply(
	outgoing: ClientRequest,
	{ signal, limits }: Pick<Post, "signal" | "limits">,
	reject: (error: unknown) => void,
	accept200?: (reply: Buffer) => void,
): () => void {
	let incoming: IncomingMessage | undefined;
	const cleanup = () => abort?.[Symbol.dispose]();
	const fail = (error: unknown) => { cleanup(); reject(error); };
	const connectionError = (error: Error) => fail(new ConnectionError(error.message, { cause: error }));
	const abort = signal && addAbortListener(signal, () => {
		fail(signal.reason);
		incoming?.destroy();
		outgoing.destroy();
	});
	const idle = limits?.idleMs ?? TRANSFER_IDLE_MS;
	outgoing.setTimeout(idle, () => outgoing.destroy(new Error("the Host made no progress in time")));
	outgoing.on("error", connectionError);
	outgoing.on("response", (response) => {
		incoming = response;
		outgoing.setTimeout(idle);
		const accept = response.statusCode === 200 ? accept200 : undefined;
		const prefix = accept && limits?.prefix;
		const max = limits?.max ?? MAX_REPLY_BYTES;
		const chunks: Buffer[] = [];
		let length = 0;
		response.on("data", (chunk: Buffer) => {
			length += chunk.length;
			if (prefix === undefined && length > max) {
				response.destroy(new Error(`the reply exceeds ${max} bytes`));
				return;
			}
			chunks.push(chunk);
			if (accept && prefix !== undefined && length >= prefix) {
				response.destroy();
				cleanup();
				accept(Buffer.concat(chunks).subarray(0, prefix));
			}
		});
		response.on("error", connectionError);
		response.on("end", () => {
			cleanup();
			const reply = Buffer.concat(chunks);
			if (accept) accept(reply);
			else reject(refusal(response.statusCode, reply, outgoing.path === "/v1/diagnostics"));
		});
	});
	return cleanup;
}

function diagnosticCode(value: unknown): boolean {
	return typeof value === "string" && value.length > 0 && Buffer.byteLength(value) <= 96 && !/[\uD800-\uDFFF]/u.test(value);
}

function refusal(status: number | undefined, reply: Buffer, diagnostics = false): Error {
	const text = reply.toString("utf8");
	let parsed: (components["schemas"]["ErrorReply"] & { answer?: Partial<Extract<RequestAnswer, { code: string }>> }) | undefined;
	try {
		parsed = JSON.parse(text);
	} catch {
	}
	const store = status === 500 && parsed?.type === "invocation_error" && parsed.code === "canonical_store_failure";
	const dispatch = status === 503 && parsed?.type === "host_unavailable" && parsed.code === "dispatch_fenced";
	const current = (diagnostics || store || dispatch) && parsed?.version === WIRE_VERSION && isUtf8(reply) && hasUniqueFenceFields(text);
	if (diagnostics && (!parsed || !current || status === undefined || "answer" in parsed || "observation" in parsed ||
		typeof parsed.type !== "string" || !diagnosticCode(parsed.code) || parsed.type === "result_unavailable" ||
		(parsed.code === "canonical_store_failure" && !store) ||
		(parsed.code === "host_instance_changed" && parsed.type !== "invocation_error"))) {
		return new RuiRequestError("invocation_error", "invalid_response");
	}
	if ((store || dispatch) && current) {
		return new HostFenceReply(store ? "store" : "dispatch", status);
	}
	if (parsed && typeof parsed.code === "string" && typeof parsed.type === "string") {
		if (!ERROR_TYPES.includes(parsed.type)) return new RuiRequestError("invocation_error", "invalid_response");
		return new RuiRequestError(parsed.type, parsed.code, undefined, undefined, status);
	}
	if (parsed?.answer && typeof parsed.answer.code === "string" && typeof parsed.answer.status === "string") {
		return new RuiRequestError(parsed.answer.status, parsed.answer.code);
	}
	return new RuiRequestError("invocation_error", `http_${status ?? "unknown"}`);
}

function hasUniqueFenceFields(json: string): boolean {
	// Node: JSON.parse validates syntax but has already discarded duplicate object keys.
	const punctuation = /[{}\[\]"\\]/g;
	const colon = /\s*:/y;
	const seen = new Set<string>();
	let depth = 0;
	let quote = -1;
	for (let token; (token = punctuation.exec(json)) !== null;) {
		const char = token[0];
		if (quote !== -1) {
			if (char === "\\") punctuation.lastIndex++;
			if (char !== '"') continue;
			colon.lastIndex = punctuation.lastIndex;
			if (depth === 1 && colon.test(json)) {
				const key: unknown = JSON.parse(json.slice(quote, punctuation.lastIndex));
				if (key === "version" || key === "type" || key === "code") {
					if (seen.has(key)) return false;
					seen.add(key);
				}
			}
			quote = -1;
		} else if (char === '"') quote = token.index;
		else if (char === "{" || char === "[") depth++;
		else if (char === "}" || char === "]") depth--;
	}
	return seen.size === 3;
}

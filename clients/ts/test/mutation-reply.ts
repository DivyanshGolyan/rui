import { contentDigest } from "../src/digest.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import type { components } from "../src/wire.ts";

type Schemas = components["schemas"];

export function configured(session: string, id = "abc123") {
	return {
		version: WIRE_VERSION, type: "configuration_reply",
		answer: {
			status: "accepted", replayed: false, session: session || id, revision: "1", created: !session,
			...(!session && { configuration: {
				connection: "local", model: "model", reasoning_effort: null, workspace: "/caller",
				tools: [], loaded_tools: [], permission_mode: "ask", compaction_trigger: null,
			} }),
		},
		execution: { status: "unavailable", reason: "direct_reply_does_not_wait_for_model_processing" },
	} satisfies Schemas["ConfigureReply"];
}

export function queued(session: string, text: string) {
	return {
		version: WIRE_VERSION, type: "message_reply",
		answer: { status: "accepted", replayed: false, session, admission: "1" },
		queue: { status: "queued", admission: "1" }, execution: { status: "queued" },
		input: { type: "text", bytes: String(Buffer.byteLength(text)), sha256: contentDigest(text).toString("hex") },
	} satisfies Schemas["MessageReply"];
}

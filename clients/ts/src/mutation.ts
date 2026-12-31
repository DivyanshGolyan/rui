import { contentDigest } from "./digest.ts";
import { RuiRequestError, type RequestAnswer } from "./errors.ts";
import { SESSION_ID } from "./follow.ts";
import { UPDATE_REJECTION_SENTENCES } from "./rejections.ts";
import { decimal, invalid, record } from "./reply.ts";
import type { ActionSelection, Link, SessionArchiveResult, SessionPinResult } from "./sessions.ts";
import { WIRE_VERSION } from "./transport.ts";
import type { components } from "./wire.ts";

type Schemas = components["schemas"];
type Mutation = "Configure" | "Message" | "SessionStop" | "SessionArchive" | "SessionPin" |
	"ActionBackground" | "ActionStop" | "PermissionDecision" | "ModelInterruption";
type Request = { [M in Mutation]: Omit<M extends "Message" ? Extract<Schemas["MessageRequest"], { text: unknown }> :
	Schemas[`${M}Request`], "store" | "version"> }[Mutation];

const routes = {
	configure: ["/v1/configure", "configuration_reply"],
	message: ["/v1/message", "message_reply"],
	session_stop: ["/v1/control/session-stop", "session_stop_reply"],
	session_archive: ["/v1/control/session-archive", "session_archive_reply"],
	session_pin: ["/v1/control/session-pin", "session_pin_reply"],
	action_background: ["/v1/control/action-background", "action_background_reply"],
	action_stop: ["/v1/control/action-stop", "action_stop_reply"],
	permission_decision: ["/v1/control/permission-decision", "permission_decision_reply"],
	model_interruption: ["/v1/control/model-interruption", "model_interruption_reply"],
} satisfies { [M in Mutation as Schemas[`${M}Request`]["kind"]]: [string, Schemas[`${M}Reply`]["type"]] };

type Results = {
	configure: string;
	message: { messageId: string };
	session_stop: void;
	session_archive: SessionArchiveResult;
	session_pin: SessionPinResult;
	action_background: ActionSelection;
	action_stop: string | null;
	permission_decision: void;
	model_interruption: void;
};

function decode(bytes: Buffer): Record<string, unknown> {
	try {
		return record(JSON.parse(bytes.toString("utf8")));
	} catch {
		invalid();
	}
}

export async function createdSessionId(link: Link, key: string, signal?: AbortSignal): Promise<string | undefined> {
	const reply = decode(await link.exchange("/v1/observe-command", store => JSON.stringify({
		version: WIRE_VERSION, kind: "observe_command", store, key,
	} satisfies Schemas["ObserveCommandRequest"]), undefined, undefined, signal));
	if (reply.version !== WIRE_VERSION || reply.type !== "command_observation" || reply.key !== key || reply.delta !== "full") invalid();
	const observation = record(reply.observation);
	if (observation.status !== "accepted" || observation.kind !== "configure" || observation.created !== true) return undefined;
	if (typeof observation.target !== "string" || !SESSION_ID.test(observation.target) || decimal(observation.revision) === "0") invalid();
	return observation.target;
}

export function mutate<R extends Request>(link: Link, request: R, environment?: Buffer): Promise<Results[R["kind"]]>;
export async function mutate(link: Link, request: Request, environment?: Buffer): Promise<Results[Request["kind"]]> {
	const [path, type] = routes[request.kind];
	const reply = decode(await link.exchange(path, store => JSON.stringify({ version: WIRE_VERSION, store, ...request }), environment));
	const answer = record(reply.answer);
	if (answer.status !== "accepted") {
		if ((answer.status !== "rejected" && answer.status !== "conflict") || typeof answer.code !== "string") invalid();
		const refusal = answer as Extract<RequestAnswer, { code: string }>;
		const detail = "message" in refusal ? refusal.message : undefined;
		const edit = request.kind === "configure" && request.session !== "" && Object.hasOwn(UPDATE_REJECTION_SENTENCES, refusal.code)
			? `${UPDATE_REJECTION_SENTENCES[refusal.code]} [${refusal.code}]` : undefined;
		throw new RuiRequestError(refusal.status, refusal.code, detail ?? edit, "missing" in refusal ? refusal.missing : undefined);
	}
	if (reply.version !== WIRE_VERSION || reply.type !== type || typeof answer.replayed !== "boolean") invalid();
	if (request.kind === "model_interruption") {
		const target = record(answer.target);
		if (target.session !== request.target.session || target.turn !== request.target.turn || target.operation !== request.target.operation) invalid();
		return;
	}
	const creating = request.kind === "configure" && request.session === "";
	if (typeof answer.session !== "string" || (creating ? !SESSION_ID.test(answer.session) : answer.session !== request.session)) invalid();
	if ("action" in request && answer.action !== request.action) invalid();
	switch (request.kind) {
		case "configure":
			if (answer.created !== creating || ("configuration" in answer) !== creating) invalid();
			if (creating) record(answer.configuration);
			return answer.session;
		case "message": {
			const input = record(reply.input);
			const queue = record(reply.queue);
			const text = request.text.value;
			if ("configuration" in answer || queue.status !== "queued" || queue.admission !== answer.admission ||
				input.type !== "text" || input.bytes !== String(Buffer.byteLength(text)) ||
				input.sha256 !== contentDigest(text).toString("hex")) invalid();
			return { messageId: decimal(answer.admission) };
		}
		case "session_stop":
		case "session_archive": {
			const completion = record(reply.completion).status;
			if (completion !== "pending" && completion !== "completed") invalid();
			if (request.kind === "session_stop") return;
			if (typeof answer.archived !== "boolean" || answer.archived !== request.archived) invalid();
			return { archived: answer.archived, completion };
		}
		case "session_pin":
			if (answer.pinned !== request.pinned) invalid();
			return { pinned: request.pinned };
		case "action_background": {
			const { kind, position } = record(answer.action_selection);
			if (kind !== "background" && kind !== "final") invalid();
			return { kind, position: decimal(position) };
		}
		case "action_stop":
			return answer.resolution_position === null ? null : decimal(answer.resolution_position);
		case "permission_decision":
			if (answer.decision !== request.decision) invalid();
			return;
	}
}

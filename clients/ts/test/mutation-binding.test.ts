import assert from "node:assert/strict";
import { test } from "node:test";
import { Session, Sessions, RuiRequestError } from "../src/index.ts";
import type { Link } from "../src/sessions.ts";
import { WIRE_VERSION } from "../src/transport.ts";
import { configured, queued } from "./mutation-reply.ts";

const session = "k7m2qx";
const other = "abc123";
const options = { idempotencyKey: "repeat" };
const target = { session, turn: "1", operation: "2" };
const completed = { completion: { status: "completed" } };
const unavailable = { completion: { status: "unavailable" } };

function success(type: string, fields: object, extra = {}) {
	return { version: WIRE_VERSION, type, answer: { status: "accepted", replayed: true, ...fields }, ...extra };
}

function check(name: string, call: (s: Session, link: Link) => Promise<unknown>, valid: ReturnType<typeof success>, wrong: Record<string, object>) {
	function run(reply: object) {
		const link: Link = { async exchange(_path, build) {
			assert.equal(JSON.parse(build("/store")).key, options.idempotencyKey);
			return Buffer.from(JSON.stringify(reply));
		} };
		return call(new Session(link, session), link);
	}
	test(`${name} accepts a matching receipt`, async () => { await run(valid); });
	for (const [field, reply] of Object.entries({
		version: { ...valid, version: "wrong" }, type: { ...valid, type: "other_reply" }, ...wrong,
	})) {
		test(`${name} rejects a mismatched ${field}`, async () => {
			await assert.rejects(run(reply), error => error instanceof RuiRequestError && error.code === "invalid_response");
		});
	}
}

const archive = (archived: boolean, id = session) => success("session_archive_reply", { session: id, archived }, completed);
check("archive", s => s.archive(options), archive(true), {
	intent: archive(false), session: archive(true, other), completion: { ...archive(true), ...unavailable },
});
const pin = (pinned: boolean) => success("session_pin_reply", { session, pinned });
check("unpin", s => s.unpin(options), pin(false), { intent: pin(true) });
const stop = success("session_stop_reply", { session, selection: { turn: null, admission_cutoff: "0" } }, completed);
check("stop", s => s.stop(options), stop, { completion: { ...stop, ...unavailable } });

const created = configured("", session);
check("create", (_, link) => new Sessions(link).create({ workspace: "/caller", model: "model" }, options), created, {
	mode: configured(session), session: configured("", "bad"),
	configuration: { ...created, answer: { ...created.answer, configuration: undefined } },
});
check("update", s => s.update({}, options), configured(session), { mode: created, session: configured(other) });

const sent = queued(session, "run");
sent.input.sha256 = "110ac54fbfea4465ca128a96fe87fedf65072bbeffeab602bff12371302620e5";
check("send", s => s.send("run", options), sent, {
	digest: queued(session, "fun"), admission: { ...sent, queue: { status: "queued", admission: "2" } },
	length: { ...sent, input: { ...sent.input, bytes: "4" } },
});

const background = (action: string) => success("action_background_reply", { session, action, action_selection: { kind: "background", position: "1" } });
check("background", s => s.backgroundAction("1", options), background("1"), { action: background("2") });
const stopped = (action: string) => success("action_stop_reply", { session, action, resolution_position: null });
check("stop Action", s => s.stopAction("1", options), stopped("1"), { action: stopped("2") });
const decided = (action: string, decision: string) => success("permission_decision_reply", { session, action, decision });
check("decision", s => s.decide("1", "deny", options), decided("1", "deny"), {
	decision: decided("1", "allow_once"), action: decided("2", "deny"),
});
const interrupted = (changes = {}) => success("model_interruption_reply", { target: { ...target, ...changes } });
check("interrupt", s => s.interrupt(target, options), interrupted(), {
	session: interrupted({ session: other }), turn: interrupted({ turn: "2" }), operation: interrupted({ operation: "3" }),
});

test("only an accepted Session creation can recover a Session by key", async () => {
	const key = options.idempotencyKey;
	const creation = { status: "accepted", kind: "configure", target: session, revision: "1", created: true };
	const full = { version: WIRE_VERSION, type: "command_observation", key, delta: "full", since: null, observation: creation };
	function lookup(reply: object) {
		return new Sessions({ async exchange(path, build) {
			assert.equal(path, "/v1/observe-command");
			assert.deepEqual(JSON.parse(build("/store")), { version: WIRE_VERSION, kind: "observe_command", key, store: "/store" });
			return Buffer.from(JSON.stringify(reply));
		} }).createdBy(key);
	}
	assert.equal((await lookup(full))?.id, session);
	for (const observation of [
		{ status: "absent" },
		{ status: "rejected", kind: "configure", target: "", code: "missing_settings" },
		{ ...creation, created: false },
		{ status: "accepted", kind: "session_pin", target: session, pinned: true },
	]) assert.equal(await lookup({ ...full, observation }), undefined);
	for (const reply of [
		{ ...full, key: "different" }, { ...full, delta: "not_modified" },
		{ ...full, observation: { ...creation, target: "invalid" } },
		{ ...full, observation: { ...creation, revision: "0" } },
	]) await assert.rejects(lookup(reply), { code: "invalid_response" });
});

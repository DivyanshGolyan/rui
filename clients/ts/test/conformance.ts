/**
 * The conformance suite every history importer passes, so a new source harness needs only its own
 * spoke (#3117). The suite owns the tricky histories and the checks. A spoke owns two things: it
 * writes one `Script` as the records its own harness holds, through that harness's own code
 * (`build`), and it imports those records the way its own entry point does (`importInto`). Nothing
 * here names a harness, a storage, a package or a reason: a case is a script, and every expectation
 * is derived from that script.
 *
 * The checks run against a real Host (`RUI_BINARY`), because what they check is the Host's: the
 * records the Session reads back, the context its next model call carries, and the counts the
 * import reported. The Host's own refusals are part of the expectation: a record of a kind no
 * `transcript/1` item carries lands nothing (`src/server_import.zig`), so the suite expects each
 * one to be counted, not carried.
 */

import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";

import { Rui } from "../src/index.ts";
import type { SessionCreate } from "../src/sessions.ts";
import { SCRIPTED_MODEL, ScriptedProvider, type ScriptedRequest } from "../src/testing.ts";

const binary = process.env.RUI_BINARY;
const skip = binary ? false : "set RUI_BINARY to a built rui";

/** Turns in the long history, and so the items it lands: two items a turn. Measured at about 1.3 s
 * an import against a local Host, which is why the case runs in seconds. */
const LONG_TURNS = 100;

/** A call the source's model made. `result` absent is what a crash in the middle of a tool call
 * leaves behind: the source recorded the call and never its answer, so the hub says `lost` and the
 * Store resolves it with its own text. */
export interface SourceCall {
	readonly id: string;
	readonly name: string;
	readonly result?: { readonly text: string; readonly failed?: boolean; readonly image?: boolean };
}

/**
 * One thing a source recorded, in terms every harness has. A spoke writes each event as its own
 * records, which may be more than one: a harness that records a call and its result separately
 * writes two, and says so in `SourceHistory.merged`.
 */
export type SourceEvent =
	/** What the user sent, optionally with an image part beside its text. */
	| { readonly kind: "ask"; readonly text: string; readonly image?: boolean }
	/**
	 * What the model produced: its text, its calls, and whose reasoning it holds. `own` reasoning
	 * is the Session's own dialect and model, which the Host replays; `foreign` is another
	 * provider's, which the Host drops and counts.
	 */
	| { readonly kind: "answer"; readonly text?: string; readonly reasoning?: "own" | "foreign"; readonly calls?: readonly SourceCall[] }
	/**
	 * A note that says where the model's context starts: a compaction, which keeps the events from
	 * `keeps` on, or a reset when `keeps` is absent, which keeps nothing before itself. Its summary
	 * is what the model saw in place of what it replaced.
	 */
	| { readonly kind: "note"; readonly summary: string; readonly keeps?: number }
	/** A record no `transcript/1` item carries, such as an application's own entry kind. */
	| { readonly kind: "custom" };

/** One tricky source history, as the events its harness recorded, in the order the model saw them. */
export type Script = readonly SourceEvent[];

/** The Host the suite runs a case against, and the spec every Session the spoke creates carries. */
export interface ConformanceHost {
	readonly rui: Rui;
	/**
	 * The Session spec the spoke passes to the Host unchanged. It names this suite's scripted
	 * provider and a workspace of its own, and it stays the same across the runs of one case, so a
	 * spoke that finds its Session by idempotency key finds the same Session on a resume.
	 */
	readonly session: SessionCreate;
}

/**
 * A script, written as one harness's own records and ready to import. The two counts are the census
 * the suite reconciles the import's own counts against: a source record either lands an item, or is
 * merged into another record's item, or is counted under a reason.
 */
export interface SourceHistory {
	/** Source records the spoke wrote for the script. */
	readonly records: number;
	/** Those whose content another record's item carries, such as a tool result the hub folds into
	 * the call it answers. */
	readonly merged: number;
	/**
	 * Makes the next import of this history stop partway, as a crashed reader leaves it: after at
	 * least one item has landed and before the import is sealed. The stop fires once, so the import
	 * after it resumes.
	 */
	stopOnce(): void;
}

/**
 * What one import of a source history left behind, in the terms every spoke reports. `dropped` and
 * `trimmed` hold only the reasons that fired, each with a positive count: a spoke names its own
 * reasons, and the suite reconciles their totals against the script.
 */
export interface SpokeImport {
	/** The Session the history landed in. */
	readonly session: string;
	/** The import ended, so the Session takes Messages again. */
	readonly sealed: boolean;
	/** Items the import holds, this run's and every earlier run's. */
	readonly landed: number;
	/** Items this run sent. */
	readonly sent: number;
	/** Reasoning bags the Host dropped from what this run sent, because another dialect or model
	 * wrote them. */
	readonly droppedReasoning: number;
	/** Whole source records this run left behind, by the spoke's own reason. */
	readonly dropped: Readonly<Record<string, number>>;
	/** Parts of a record this run landed that it left behind, by the spoke's own reason. */
	readonly trimmed: Readonly<Record<string, number>>;
}

/** One history importer under test. */
export interface ConformanceSpoke<History extends SourceHistory> {
	/** The importer, as every test of it is named: a spoke that runs once per release of its source
	 * harness names the release, so each release's run is its own named test. */
	readonly name: string;
	/** Writes `script` as its own harness's records, through that harness's own code. `run` names
	 * this run, so the two runs of one case are two sources in two Sessions. */
	build(script: Script, run: string): Promise<History>;
	/** Imports `history` into a Session of `host`, through the spoke's own entry point. It rejects
	 * when the read stopped, which is what a crashed reader leaves for the next run. */
	importInto(host: ConformanceHost, history: History): Promise<SpokeImport>;
}

/** One case: a tricky source history, and the id its test carries for every spoke. */
interface ConformanceCase {
	readonly id: string;
	readonly title: string;
	readonly script: Script;
}

/** One row the suite compares: a kind, and the one detail that kind carries. */
type Row = readonly [string, string];

/** A long history, as turns of an ask and an answer whose one call the source answered. */
function longScript(turns: number): Script {
	const script: SourceEvent[] = [];
	for (let turn = 0; turn < turns; turn += 1) {
		script.push({ kind: "ask", text: `question ${turn}` });
		script.push({ kind: "answer", text: `answer ${turn}`, calls: [{ id: `c${turn}`, name: "read_file", result: { text: `file ${turn}` } }] });
	}
	return script;
}

/** The compaction case's script, which the pending case reads again for its own head. */
const NOTES: Script = [
	{ kind: "ask", text: "start the migration" },
	{ kind: "answer", text: "Reading the schema.", calls: [{ id: "n1", name: "read_file", result: { text: "the schema" } }] },
	// A reset: the model's context starts at the note itself, with the handoff text it carries.
	{ kind: "note", summary: "earlier: we read the schema" },
	{ kind: "ask", text: "carry on" },
	{ kind: "answer", text: "Writing the migration." },
	// A compaction: the model's context starts at this summary, then the events from `keeps` on.
	{ kind: "note", summary: "earlier: the schema read and the migration written", keeps: 3 },
	{ kind: "ask", text: "and the tests?" },
	{ kind: "answer", text: "Added." },
];

/** Every case every spoke runs, each a history a source harness can leave behind. */
const CASES: readonly ConformanceCase[] = [
	{
		id: "CFM-1",
		title: "a crash in the middle of a tool call lands the call with a result the model can read",
		script: [
			{ kind: "ask", text: "read notes.md and plan.md" },
			{
				kind: "answer", text: "Reading both.", calls: [
					{ id: "c1", name: "read_file", result: { text: "the notes" } },
					// The source stopped here, so this call has no result of its own.
					{ id: "c2", name: "read_file" },
					{ id: "c3", name: "read_file", result: { text: "no such file", failed: true } },
				],
			},
			{ kind: "ask", text: "and the plan?" },
			{ kind: "answer", text: "Here it is." },
		],
	},
	{ id: "CFM-2", title: "a reset note and a compaction note each land their summary, and cost the rest of the history nothing", script: NOTES },
	{
		id: "CFM-3",
		title: "an image in a user turn and in a tool result lands beside its text, and the model is shown it",
		script: [
			{ kind: "ask", text: "what is on this screen?", image: true },
			{ kind: "answer", text: "Opening it.", calls: [{ id: "i1", name: "screenshot", result: { text: "a login form", image: true } }] },
			{ kind: "answer", text: "A login form." },
		],
	},
	{
		id: "CFM-4",
		title: "reasoning this model wrote is replayed and another provider's is dropped and counted",
		script: [
			{ kind: "ask", text: "plan the refactor" },
			{ kind: "answer", text: "Here is the plan.", reasoning: "own" },
			{ kind: "ask", text: "again, with the other model" },
			{ kind: "answer", text: "The same plan.", reasoning: "foreign" },
		],
	},
	{
		id: "CFM-5",
		title: "records of a kind no transcript item carries are counted, and cost the turns around them nothing",
		script: [
			{ kind: "ask", text: "file a ticket" },
			{ kind: "custom" },
			{ kind: "answer", text: "Filed." },
			{ kind: "custom" },
			{ kind: "ask", text: "and another" },
			{ kind: "answer", text: "Filed too." },
		],
	},
	{
		id: "CFM-6",
		title: `a long history of ${LONG_TURNS} turns imports whole and resumes`,
		script: longScript(LONG_TURNS),
	},
];

/** Registers every case against `spoke`, plus the case that reads one script for its own head. */
export function runConformance<History extends SourceHistory>(spoke: ConformanceSpoke<History>): void {
	for (const { id, title, script } of CASES) {
		test(`${id} ${spoke.name}: ${title}`, { skip, timeout: 240_000 }, async (t) => {
			await withHost(t, async (host, provider) => {
				const single = await spoke.build(script, `${id}-single`);
				const imported = await spoke.importInto(host, single);

				assert.equal(imported.sealed, true, "a whole read seals its import");
				assert.equal(imported.landed, itemsOf(script), "every event the Host has a door for lands one item");
				assert.equal(imported.droppedReasoning, foreignOf(script), "the Host drops the reasoning another provider wrote, and counts it");
				checkCounts(script, single, imported);
				assert.deepEqual(await rowsOfFeed(host, imported.session, t), feedOf(script));

				const context = rowsOfContext(await firstModelCall(host, provider, imported.session, t), lostOf(script));
				assert.deepEqual(unanswered(context), [], "the Session reads back no call without its result");
				const expected = contextOf(script);
				assert.deepEqual(context.slice(0, expected.length), expected);

				// The same source, read a second time by a reader that stops partway, as a crash
				// leaves it: the resumed run must leave the Session in the state one run leaves.
				const crashed = await spoke.build(script, `${id}-resumed`);
				crashed.stopOnce();
				await assert.rejects(spoke.importInto(host, crashed), "a read that stopped must reject, so a later run resumes it");
				const resumed = await spoke.importInto(host, crashed);

				assert.equal(resumed.sealed, true, "the run after a stopped one seals the import");
				assert.ok(resumed.sent > 0 && resumed.sent < resumed.landed, `the resumed run sent ${resumed.sent} of ${resumed.landed} items, so it neither started over nor found the import whole`);
				assert.equal(resumed.landed, imported.landed);
				checkCounts(script, crashed, resumed);
				assert.deepEqual(await rowsOfFeed(host, resumed.session, t), feedOf(script), "a resumed import leaves the rows one run leaves");
			});
		});
	}

	test(`CFM-7 ${spoke.name}: a compacted history replays as one Rui compacted itself, from the newest summary's own floor`, {
		skip,
		timeout: 240_000,
	}, async (t) => {
		await withHost(t, async (host, provider) => {
			const imported = await spoke.importInto(host, await spoke.build(NOTES, "CFM-7"));
			const context = rowsOfContext(await firstModelCall(host, provider, imported.session, t), lostOf(NOTES));
			const kept = fromNewestNote(NOTES);
			assert.deepEqual(context.slice(0, kept.length), kept);
		});
	});
}

/** The counts one run reported, against what the script says must be left behind. */
function checkCounts(script: Script, history: SourceHistory, imported: SpokeImport): void {
	for (const [reason, count] of [...Object.entries(imported.dropped), ...Object.entries(imported.trimmed)]) {
		assert.ok(count > 0, `${reason} is reported with a count of ${count}: a run reports the reasons that fired`);
	}
	assert.equal(total(imported.dropped), droppedOf(script), `records left behind, by reason: ${JSON.stringify(imported.dropped)}`);
	assert.equal(total(imported.trimmed), 0, `parts left behind, by reason: ${JSON.stringify(imported.trimmed)}`);
	// One record the hub can say is one item, so both sides of the census are in records.
	assert.equal(history.records, imported.landed + history.merged + total(imported.dropped),
		`${history.records} records read, ${imported.landed} landed, ${history.merged} merged into another record's item, ${total(imported.dropped)} left behind`);
}

function total(counts: Readonly<Record<string, number>>): number {
	return Object.values(counts).reduce((sum, count) => sum + count, 0);
}

/** Items the Host has a door for: an ask, an answer and a note each land one, and a custom record
 * lands none. */
function itemsOf(script: Script): number {
	return script.filter((event) => event.kind !== "custom").length;
}

/** Records no item carries, so a run must count each one: a custom kind. */
function droppedOf(script: Script): number {
	return script.filter((event) => event.kind === "custom").length;
}

/** Reasoning another provider wrote, which the Host drops from what it lands. */
function foreignOf(script: Script): number {
	return script.filter((event) => event.kind === "answer" && event.reasoning === "foreign").length;
}

/** The rows the Session's own feed holds after the import, in order: what a reader of the Session
 * sees. A result's row carries the outcome the Store resolved it with, not its text, which the
 * Store owns and the model's context shows. */
function feedOf(script: Script): Row[] {
	const rows: Row[] = [];
	for (const event of script) {
		if (event.kind === "ask") rows.push(["user", event.text]);
		// An image lands as the Message's own part, after its text.
		if (event.kind === "ask" && event.image === true) rows.push(["image", "image/png"]);
		if (event.kind !== "answer") continue;
		if (event.text !== undefined) rows.push(["assistant", event.text]);
		for (const call of event.calls ?? []) rows.push(["call", call.name]);
		for (const call of event.calls ?? []) rows.push(["tool_result", outcomeOf(call)]);
	}
	return rows;
}

/** What the Store resolves a call with: its own outcome, or `indeterminate` for one the source
 * lost, which it answers with a text of its own. */
function outcomeOf(call: SourceCall): string {
	if (call.result === undefined) return "indeterminate";
	return call.result.failed === true ? "failed" : "succeeded";
}

/** The context the script's events give the model, in order: from the newest note's summary when
 * the script holds one, since a note says where the model's context starts, and every event
 * otherwise. */
function contextOf(script: Script): Row[] {
	return newestNote(script) === -1 ? script.flatMap(contextRowsOf) : fromNewestNote(script);
}

function contextRowsOf(event: SourceEvent): Row[] {
	if (event.kind === "ask") return event.image === true ? [["user", event.text], ["image", ""]] : [["user", event.text]];
	if (event.kind !== "answer") return [];
	const rows: Row[] = [];
	// The Host replays the Session's own dialect and model, and drops every other provider's.
	if (event.reasoning === "own") rows.push(["reasoning", ""]);
	if (event.text !== undefined) rows.push(["assistant", event.text]);
	for (const call of event.calls ?? []) rows.push(["call", call.id]);
	for (const call of event.calls ?? []) {
		rows.push(["result", resultOf(call)]);
		if (call.result?.image === true) rows.push(["image", ""]);
	}
	return rows;
}

/** A result's row: its call and the text the model reads. */
function resultOf(call: SourceCall): string {
	return `${call.id}: ${call.result?.text ?? LOST_TEXT}`;
}

/** What a result row says for a call the source lost: its text is the Store's own, so the row
 * records only that the model has one to read. */
const LOST_TEXT = "<a text of the Store's own>";

/** The calls the source lost, whose result the Store answered with a text of its own. */
function lostOf(script: Script): ReadonlySet<string> {
	const lost = new Set<string>();
	for (const event of script) {
		if (event.kind !== "answer") continue;
		for (const call of event.calls ?? []) if (call.result === undefined) lost.add(call.id);
	}
	return lost;
}

/** Where the newest note sits in `script`, or -1 when it holds none. */
function newestNote(script: Script): number {
	return script.reduce((newest, event, index) => event.kind === "note" ? index : newest, -1);
}

/**
 * The context the newest note leaves the model, in the order Rui replays a compaction's: each row
 * at the position it holds, so the note's summary stands as the model's own answer where the note
 * itself sits, and every event after it replays whole.
 *
 * Below the summary only what the user sent replays: the Messages the note's floor kept, and the
 * Session's first Message, which Rui pins whatever the floor. The model's own output there is what
 * the summary stands in place of, so a kept answer's text, calls and results are left out even
 * above the floor. An older note leaves nothing at all, because only the newest is the base a
 * request replays.
 */
function fromNewestNote(script: Script): Row[] {
	const at = newestNote(script);
	const note = script[at];
	assert.ok(note !== undefined && note.kind === "note", "the case's script holds a note");
	const keeps = note.keeps ?? at;
	const firstAsk = script.findIndex((event) => event.kind === "ask");
	return script.flatMap((event, index): Row[] => {
		if (index === at) return [["assistant", note.summary]];
		if (event.kind === "note" || event.kind === "custom") return [];
		if (index > at) return contextRowsOf(event);
		if (event.kind !== "ask") return [];
		return index >= keeps || index === firstAsk ? contextRowsOf(event) : [];
	});
}

/** Every call in the model's context that no result answers, and every result that answers no
 * call: the hub's own invariant, as the model sees it. */
function unanswered(context: readonly Row[]): Row[] {
	const answered = new Set(context.filter(([kind]) => kind === "result").map(([, detail]) => callOf(detail)));
	const called = new Set(context.filter(([kind]) => kind === "call").map(([, detail]) => detail));
	return [
		...context.filter(([kind, detail]) => kind === "call" && !answered.has(detail)),
		...context.filter(([kind, detail]) => kind === "result" && !called.has(callOf(detail))),
	];
}

/** The call a result's row answers. */
function callOf(detail: string): string {
	return detail.split(": ")[0] ?? "";
}

/**
 * The rows of a model call's context, in its order, without the Host's own leading instructions
 * and its trailing settings. A result of a call in `lost` carries a text the Store wrote, which no
 * script states, so its row records only that the model has one to read.
 */
function rowsOfContext(request: ScriptedRequest, lost: ReadonlySet<string>): Row[] {
	const rows: Row[] = [];
	for (const item of request.input as readonly ContextItem[]) {
		const text = (item.content ?? []).map((part) => part.text ?? "").join("");
		if (item.type === "reasoning") rows.push(["reasoning", ""]);
		else if (item.type === "function_call") rows.push(["call", item.call_id ?? ""]);
		else if (item.type === "function_call_output") {
			rows.push(["result", `${item.call_id ?? ""}: ${outputOf(item, lost)}`]);
			if (typeof item.output !== "string") rows.push(...imagesIn(item.output ?? []));
		} else if (item.role === "user") rows.push(["user", text], ...imagesIn(item.content ?? []));
		else if (item.role === "assistant") rows.push(["assistant", text]);
	}
	return rows;
}

/** One row per image the model was shown among `parts`. */
function imagesIn(parts: readonly ContextPart[]): Row[] {
	return parts.filter((part) => part.type?.includes("image") === true).map((): Row => ["image", ""]);
}

function outputOf(item: ContextItem, lost: ReadonlySet<string>): string {
	// A result with an image reaches the model as a part list; its text is what the model reads.
	const output = typeof item.output === "string" || item.output === undefined
		? item.output ?? ""
		: item.output.map((part) => part.text ?? "").join("");
	if (!lost.has(item.call_id ?? "")) return output;
	return output.length === 0 ? "<no text at all>" : LOST_TEXT;
}

/** One item of a model call's context, as the provider receives it. */
interface ContextItem {
	readonly type?: string;
	readonly role?: string;
	readonly call_id?: string;
	readonly output?: string | readonly ContextPart[];
	readonly content?: readonly ContextPart[];
}

/** One part of a context item's content or of a result's output. */
interface ContextPart {
	readonly type?: string;
	readonly text?: string;
}

/** The rows the Session reads back: what a reader of the imported Session sees, in order. */
async function rowsOfFeed(host: ConformanceHost, session: string, t: TestContext): Promise<Row[]> {
	const opened = host.rui.getSession(session);
	const rows: Row[] = [];
	for await (const entry of opened.listActivity({ kinds: ["user", "assistant", "call", "tool_result"], signal: t.signal })) {
		if (entry.kind === "user" && entry.parts !== undefined) {
			rows.push(["user", entry.parts.map((part) => part.type === "text" ? part.text ?? "" : "").join("")]);
			for (const part of entry.parts) if (part.type === "image") rows.push(["image", part.mime]);
		} else if (entry.kind === "user" || entry.kind === "assistant") rows.push([entry.kind, entry.text ?? await opened.readContent(entry)]);
		else if (entry.kind === "call") rows.push(["call", entry.tool ?? ""]);
		else if (entry.kind === "tool_result") rows.push(["tool_result", entry.presentation.code]);
	}
	return rows;
}

/**
 * The context the Host's first model call after the import carried. The Session is woken with a
 * Message, which only a sealed import lets it take; whether that Message is in the call is the
 * Host's own admission rule, so the checks read the imported prefix of the context and nothing
 * after it.
 */
async function firstModelCall(host: ConformanceHost, provider: ScriptedProvider, session: string, t: TestContext): Promise<ScriptedRequest> {
	const opened = host.rui.getSession(session);
	// An import writes the Turns the source recorded, ends included, so the Turn this wakes is the
	// first one to end after the import's own last row.
	let after: string | undefined;
	for await (const entry of opened.listActivity({ kinds: ["turn_ended"], signal: t.signal })) after = entry.cursor;
	// Two answers: the Host may already be continuing the imported history when the Message lands.
	provider.queue({ text: "done" }, { text: "done" });
	await opened.send("carry on", { idempotencyKey: "conformance-wake" });
	const ended = AbortSignal.any([t.signal, AbortSignal.timeout(120_000)]);
	for await (const entry of opened.listActivity({ follow: true, kinds: ["turn_ended"], signal: ended, ...(after === undefined ? {} : { after }) })) {
		if (entry.kind === "turn_ended") break;
	}
	const request = provider.requests[0];
	assert.ok(request !== undefined, "the Host made no model call after the import, so the model's context cannot be read");
	return request;
}

/** One Host of its own per case, with the scripted provider its Sessions answer from. */
async function withHost(t: TestContext, run: (host: ConformanceHost, provider: ScriptedProvider) => Promise<void>): Promise<void> {
	const root = realpathSync(mkdtempSync(join(tmpdir(), "rui-ts-conformance-")));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const provider = await ScriptedProvider.start();
	let rui: Rui | undefined;
	try {
		rui = await Rui.connect({ store: { sqlite: { dir: join(root, "store") } }, ...provider.settings }, { binary: binary ?? "rui" });
		await run({
			rui,
			session: {
				workspace: root, connection: "openai", model: SCRIPTED_MODEL, effort: null, compactAt: 100_000,
				tools: [], permissionMode: "bypass",
			},
		}, provider);
	} finally {
		try { await rui?.close(); } finally { await provider.close(); }
	}
}

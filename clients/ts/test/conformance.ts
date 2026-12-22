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

const LONG_TURNS = 100;

export interface SourceCall {
	readonly id: string;
	readonly name: string;
	readonly result?: { readonly text: string; readonly failed?: boolean; readonly image?: boolean };
}

export type SourceEvent =
	| { readonly kind: "ask"; readonly text: string; readonly image?: boolean }
	| { readonly kind: "answer"; readonly text?: string; readonly reasoning?: "own" | "foreign"; readonly calls?: readonly SourceCall[] }
	| { readonly kind: "note"; readonly summary: string; readonly keeps?: number }
	| { readonly kind: "custom" };

export type Script = readonly SourceEvent[];

export interface ConformanceHost {
	readonly rui: Rui;
	readonly session: SessionCreate;
}

export interface SourceHistory {
	readonly records: number;
	readonly merged: number;
	stopOnce(): void;
}

export interface SpokeImport {
	readonly session: string;
	readonly sealed: boolean;
	readonly landed: number;
	readonly sent: number;
	readonly droppedReasoning: number;
	readonly dropped: Readonly<Record<string, number>>;
	readonly trimmed: Readonly<Record<string, number>>;
}

export interface ConformanceSpoke<History extends SourceHistory> {
	readonly name: string;
	build(script: Script, run: string): Promise<History>;
	importInto(host: ConformanceHost, history: History): Promise<SpokeImport>;
}

interface ConformanceCase {
	readonly id: string;
	readonly title: string;
	readonly script: Script;
}

type Row = readonly [string, string];

function longScript(turns: number): Script {
	const script: SourceEvent[] = [];
	for (let turn = 0; turn < turns; turn += 1) {
		script.push({ kind: "ask", text: `question ${turn}` });
		script.push({ kind: "answer", text: `answer ${turn}`, calls: [{ id: `c${turn}`, name: "read_file", result: { text: `file ${turn}` } }] });
	}
	return script;
}

const NOTES: Script = [
	{ kind: "ask", text: "start the migration" },
	{ kind: "answer", text: "Reading the schema.", calls: [{ id: "n1", name: "read_file", result: { text: "the schema" } }] },
	{ kind: "note", summary: "earlier: we read the schema" },
	{ kind: "ask", text: "carry on" },
	{ kind: "answer", text: "Writing the migration." },
	{ kind: "note", summary: "earlier: the schema read and the migration written", keeps: 3 },
	{ kind: "ask", text: "and the tests?" },
	{ kind: "answer", text: "Added." },
];

const CASES: readonly ConformanceCase[] = [
	{
		id: "CFM-1",
		title: "a crash in the middle of a tool call lands the call with a result the model can read",
		script: [
			{ kind: "ask", text: "read notes.md and plan.md" },
			{
				kind: "answer", text: "Reading both.", calls: [
					{ id: "c1", name: "read_file", result: { text: "the notes" } },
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

function checkCounts(script: Script, history: SourceHistory, imported: SpokeImport): void {
	for (const [reason, count] of [...Object.entries(imported.dropped), ...Object.entries(imported.trimmed)]) {
		assert.ok(count > 0, `${reason} is reported with a count of ${count}: a run reports the reasons that fired`);
	}
	assert.equal(total(imported.dropped), droppedOf(script), `records left behind, by reason: ${JSON.stringify(imported.dropped)}`);
	assert.equal(total(imported.trimmed), 0, `parts left behind, by reason: ${JSON.stringify(imported.trimmed)}`);
	assert.equal(history.records, imported.landed + history.merged + total(imported.dropped),
		`${history.records} records read, ${imported.landed} landed, ${history.merged} merged into another record's item, ${total(imported.dropped)} left behind`);
}

function total(counts: Readonly<Record<string, number>>): number {
	return Object.values(counts).reduce((sum, count) => sum + count, 0);
}

function itemsOf(script: Script): number {
	return script.filter((event) => event.kind !== "custom").length;
}

function droppedOf(script: Script): number {
	return script.filter((event) => event.kind === "custom").length;
}

function foreignOf(script: Script): number {
	return script.filter((event) => event.kind === "answer" && event.reasoning === "foreign").length;
}

function feedOf(script: Script): Row[] {
	const rows: Row[] = [];
	for (const event of script) {
		if (event.kind === "ask") rows.push(["user", event.text]);
		if (event.kind === "ask" && event.image === true) rows.push(["image", "image/png"]);
		if (event.kind !== "answer") continue;
		if (event.text !== undefined) rows.push(["assistant", event.text]);
		for (const call of event.calls ?? []) rows.push(["call", call.name]);
		for (const call of event.calls ?? []) rows.push(["tool_result", outcomeOf(call)]);
	}
	return rows;
}

function outcomeOf(call: SourceCall): string {
	if (call.result === undefined) return "indeterminate";
	return call.result.failed === true ? "failed" : "succeeded";
}

function contextOf(script: Script): Row[] {
	return newestNote(script) === -1 ? script.flatMap(contextRowsOf) : fromNewestNote(script);
}

function contextRowsOf(event: SourceEvent): Row[] {
	if (event.kind === "ask") return event.image === true ? [["user", event.text], ["image", ""]] : [["user", event.text]];
	if (event.kind !== "answer") return [];
	const rows: Row[] = [];
	if (event.reasoning === "own") rows.push(["reasoning", ""]);
	if (event.text !== undefined) rows.push(["assistant", event.text]);
	for (const call of event.calls ?? []) rows.push(["call", call.id]);
	for (const call of event.calls ?? []) {
		rows.push(["result", resultOf(call)]);
		if (call.result?.image === true) rows.push(["image", ""]);
	}
	return rows;
}

function resultOf(call: SourceCall): string {
	return `${call.id}: ${call.result?.text ?? LOST_TEXT}`;
}

const LOST_TEXT = "<a text of the Store's own>";

function lostOf(script: Script): ReadonlySet<string> {
	const lost = new Set<string>();
	for (const event of script) {
		if (event.kind !== "answer") continue;
		for (const call of event.calls ?? []) if (call.result === undefined) lost.add(call.id);
	}
	return lost;
}

function newestNote(script: Script): number {
	return script.reduce((newest, event, index) => event.kind === "note" ? index : newest, -1);
}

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

function unanswered(context: readonly Row[]): Row[] {
	const answered = new Set(context.filter(([kind]) => kind === "result").map(([, detail]) => callOf(detail)));
	const called = new Set(context.filter(([kind]) => kind === "call").map(([, detail]) => detail));
	return [
		...context.filter(([kind, detail]) => kind === "call" && !answered.has(detail)),
		...context.filter(([kind, detail]) => kind === "result" && !called.has(callOf(detail))),
	];
}

function callOf(detail: string): string {
	return detail.split(": ")[0] ?? "";
}

export function rowsOfContext(request: ScriptedRequest, lost: ReadonlySet<string>): Row[] {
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

function imagesIn(parts: readonly ContextPart[]): Row[] {
	return parts.filter((part) => part.type?.includes("image") === true).map((): Row => ["image", ""]);
}

function outputOf(item: ContextItem, lost: ReadonlySet<string>): string {
	const output = typeof item.output === "string" || item.output === undefined
		? item.output ?? ""
		: item.output.map((part) => part.text ?? "").join("");
	if (!lost.has(item.call_id ?? "")) return output;
	return output.length === 0 ? "<no text at all>" : LOST_TEXT;
}

interface ContextItem {
	readonly type?: string;
	readonly role?: string;
	readonly call_id?: string;
	readonly output?: string | readonly ContextPart[];
	readonly content?: readonly ContextPart[];
}

interface ContextPart {
	readonly type?: string;
	readonly text?: string;
}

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

export async function firstModelCall(host: ConformanceHost, provider: ScriptedProvider, session: string, t: TestContext): Promise<ScriptedRequest> {
	const opened = host.rui.getSession(session);
	let after: string | undefined;
	for await (const entry of opened.listActivity({ kinds: ["turn_ended"], signal: t.signal })) after = entry.cursor;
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

export async function withHost(t: TestContext, run: (host: ConformanceHost, provider: ScriptedProvider) => Promise<void>): Promise<void> {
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

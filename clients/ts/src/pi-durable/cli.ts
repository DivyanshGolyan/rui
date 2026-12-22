#!/usr/bin/env node

import { pathToFileURL } from "node:url";

import { RuiRequestError } from "../errors.ts";
import { Rui, type ClientOptions, type HostSettings } from "../client.ts";
import type { SessionCreate } from "../sessions.ts";
import type { PiStorage } from "./storage.ts";
import { importAll, RESUME_GUIDANCE, type PiConversationImport, type PiImportAll } from "./import.ts";
import { ENTRY_SKIPS, PART_SKIPS, type PiSkipped } from "./transcript.ts";

/** What a plan module's default export returns: everything one import run needs. */
export interface PiImportPlan {
	/** The pi-durable storage to read, already open. */
	readonly storage: PiStorage;
	/** pi-durable's own invocation context for every `Storage` call, such as
	 * `BACKGROUND_CONTEXT` from `@earendil-works/chord/context`. */
	readonly context: unknown;
	/** The Host to import into. */
	readonly settings: HostSettings;
	/** The spec each imported conversation's Session is created with. */
	readonly session: SessionCreate;
	/** The pi-durable namespace these conversations belong to. `--namespace` overrides it. */
	readonly namespace?: string;
	/** The pi-durable release to record alongside the translation version. Defaults to the installed release. */
	readonly version?: string;
	/** Passed to `Rui.connect`, for a Host binary somewhere other than the platform package. */
	readonly client?: ClientOptions;
	/** Called once the run is over, before the command exits, so the plan can close its storage. */
	close?(): void | Promise<void>;
}

type PlanModule = { readonly default?: PiImportPlan | (() => PiImportPlan | Promise<PiImportPlan>) };

const USAGE = `Usage: npx ruicode-pi-durable-import --plan <file> [--namespace <name>] [--json]

Imports every conversation of a pi-durable storage into its own Rui Session, once per
namespace. ${RESUME_GUIDANCE}

  --plan <file>         A module whose default export is the import plan, or a function
                        that opens one: { storage, context, settings, session, namespace }.
                        A relative path is resolved against the working directory.
  --namespace <name>    The pi-durable namespace, overriding the plan's own.
  --json                Print one JSON object instead of lines of text.
  --help                Print this.

It exits 0 when every conversation's import is sealed, and 1 when any failed or stayed open.`;

interface Arguments {
	readonly plan: string;
	readonly namespace: string | undefined;
	readonly json: boolean;
}

export function parseArguments(argv: readonly string[]): Arguments | { readonly usage: string; readonly status: number } {
	let plan: string | undefined;
	let namespace: string | undefined;
	let json = false;
	for (let at = 0; at < argv.length; at++) {
		const flag = argv[at]!;
		const value = (): string | undefined => argv[++at];
		switch (flag) {
			case "--help":
			case "-h":
				return { usage: USAGE, status: 0 };
			case "--json":
				json = true;
				break;
			case "--plan":
				plan = value();
				if (plan === undefined) return { usage: `${flag} needs a file\n\n${USAGE}`, status: 2 };
				break;
			case "--namespace":
				namespace = value();
				if (namespace === undefined) return { usage: `${flag} needs a name\n\n${USAGE}`, status: 2 };
				break;
			default:
				return { usage: `unknown argument ${flag}\n\n${USAGE}`, status: 2 };
		}
	}
	if (plan === undefined) return { usage: `--plan is required\n\n${USAGE}`, status: 2 };
	return { plan, namespace, json };
}

export function report(run: PiImportAll): string[] {
	const lines = run.conversations.map(describe);
	for (const { conversationId, error } of run.failed) lines.push(`conversation ${conversationId}: not imported: ${message(error)}`);
	const open = run.conversations.filter((imported) => !imported.sealed).length;
	lines.push(`${run.conversations.length - open} sealed, ${open} still open, ${run.failed.length} failed${reasons(run.skipped)}`);
	return lines;
}

export function json(run: PiImportAll): string {
	const failed = run.failed.map(({ conversationId, error }) => ({
		conversationId, error: { message: message(error), ...(error instanceof RuiRequestError ? { code: error.code } : {}) },
	}));
	return JSON.stringify({ ...run, failed });
}

function describe(imported: PiConversationImport): string {
	const state = !imported.sealed ? `open at ${imported.landed} items`
		: imported.scan === null ? "already imported" : `sent ${imported.sent} items, ${imported.landed} landed`;
	const scan = imported.scan === null ? "no scan" : `consumed ${imported.scan.consumed} of ${imported.scan.scanned} entries`;
	const drops = imported.droppedReasoning ? `, Host reasoning drops this run=${imported.droppedReasoning}` : "";
	return `conversation ${imported.conversationId} -> session ${imported.session}: ${state}, ${scan}${reasons(imported.skipped)}${drops}`;
}

function reasons(skipped: PiSkipped): string {
	function group(label: string, keys: readonly (keyof PiSkipped)[]): string {
		const counts = keys.filter((key) => skipped[key] > 0).map((key) => `${key}=${skipped[key]}`);
		return counts.length ? `, ${label} ${counts.join(" ")}` : "";
	}
	return group("skipped entries", ENTRY_SKIPS) + group("parts or edits", PART_SKIPS);
}

function message(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

async function closeAll(closes: readonly (Promise<unknown> | undefined)[]): Promise<unknown | undefined> {
	const settled = await Promise.allSettled(closes);
	const refused = settled.find((outcome) => outcome.status === "rejected");
	return refused?.status === "rejected" ? refused.reason : undefined;
}

export async function main(argv: readonly string[], write: (text: string) => void = (text) => process.stdout.write(text)): Promise<number> {
	const parsed = parseArguments(argv);
	if ("usage" in parsed) {
		write(`${parsed.usage}\n`);
		return parsed.status;
	}
	const loaded = (await import(pathToFileURL(parsed.plan).href)) as PlanModule;
	const exported = loaded.default;
	if (exported === undefined) throw new Error(`${parsed.plan} default-exports no import plan`);
	const plan = typeof exported === "function" ? await exported() : exported;
	const namespace = parsed.namespace ?? plan.namespace;
	if (namespace === undefined) throw new Error("name the pi-durable namespace with --namespace or in the plan");
	const rui = await Rui.connect(plan.settings, plan.client ?? {});
	const outcome = await importAll(rui, plan.storage, {
		namespace, context: plan.context, session: plan.session,
		...(plan.version === undefined ? {} : { version: plan.version }),
	}).then((run) => ({ run }), (error: unknown) => ({ error }));
	const closeFailure = await closeAll([rui.close(), Promise.resolve(plan.close?.())]);
	if ("error" in outcome) throw outcome.error;
	if (closeFailure !== undefined) throw closeFailure;
	const run = outcome.run;
	write(parsed.json ? `${json(run)}\n` : `${report(run).join("\n")}\n`);
	return run.failed.length === 0 && run.conversations.every((imported) => imported.sealed) ? 0 : 1;
}

// Node 22.6 (`package.json`): `import.meta.main` needs Node 24.
if (process.argv[1] !== undefined && import.meta.url === pathToFileURL(process.argv[1]).href) {
	process.exitCode = await main(process.argv.slice(2)).catch((error: unknown) => {
		process.stderr.write(`${error instanceof Error ? error.stack ?? error.message : String(error)}\n`);
		return 1;
	});
}

#!/usr/bin/env node
/**
 * `npx ruicode-pi-durable-import`: the eager import of #2082 from a shell. It loads one module
 * that opens the caller's pi-durable `Storage` and says which Host and Session spec to import
 * into, then runs `importAll` and reports what landed.
 *
 * The module is the caller's, because only they can open their storage: Drift's is its own MySQL
 * backend, with its own credentials. Everything else the import needs is in the plan it returns,
 * so the command itself takes no settings.
 */

import { pathToFileURL } from "node:url";

import { Rui, type ClientOptions, type HostSettings } from "../client.ts";
import type { SessionCreate } from "../sessions.ts";
import type { PiStorage } from "./storage.ts";
import { importAll, type PiConversationImport, type PiImportAll } from "./import.ts";
import { anySkipped, type PiSkipped } from "./transcript.ts";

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
	/** The source format version each import records. Default: the installed pi-durable release. */
	readonly version?: string;
	/** Passed to `Rui.connect`, for a Host binary somewhere other than the platform package. */
	readonly client?: ClientOptions;
	/** Called once the run is over, before the command exits, so the plan can close its storage. */
	close?(): void | Promise<void>;
}

/** A plan module default-exports the plan, or a function that opens one. */
type PlanModule = { readonly default?: PiImportPlan | (() => PiImportPlan | Promise<PiImportPlan>) };

const USAGE = `Usage: npx ruicode-pi-durable-import --plan <file> [--namespace <name>] [--json]

Imports every conversation of a pi-durable storage into its own Rui Session, once per
namespace. Each conversation keeps its Session on every later run, so a run that stopped
resumes where it left off.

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

/** Reads `argv`, or the usage to print and the status to exit with. */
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

/** One line per conversation, then the run's own, as a person reads them. */
export function report(run: PiImportAll): string[] {
	const lines = run.conversations.map(describe);
	for (const { conversationId, error } of run.failed) lines.push(`conversation ${conversationId}: not imported: ${message(error)}`);
	const open = run.conversations.filter((imported) => !imported.sealed).length;
	lines.push(`${run.conversations.length - open} sealed, ${open} still open, ${run.failed.length} failed${anySkipped(run.skipped) ? `, skipped ${reasons(run.skipped)}` : ""}`);
	return lines;
}

function describe(imported: PiConversationImport): string {
	const state = imported.sealed ? (imported.sent === 0 ? "already imported" : `imported ${imported.sent} items`) : `open at ${imported.landed} items`;
	return `conversation ${imported.conversationId} -> session ${imported.session}: ${state}${anySkipped(imported.skipped) ? `, skipped ${reasons(imported.skipped)}` : ""}`;
}

/** Every reason that held something back, so nothing is left behind silently. */
function reasons(skipped: PiSkipped): string {
	return Object.entries(skipped).filter(([, count]) => count > 0).map(([reason, count]) => `${reason}=${count}`).join(" ");
}

function message(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

/** Runs one plan and returns the exit status. */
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
	// Both closes run whichever of them fails, so neither the Host nor the storage is left open,
	// and the run's own failure is the one raised: a close failure never hides it.
	const closed = await Promise.allSettled([rui.close(), plan.close?.()]);
	if ("error" in outcome) throw outcome.error;
	const refused = closed.find((settled) => settled.status === "rejected");
	if (refused?.status === "rejected") throw refused.reason;
	const run = outcome.run;
	write(parsed.json ? `${JSON.stringify(run)}\n` : `${report(run).join("\n")}\n`);
	return run.failed.length === 0 && run.conversations.every((imported) => imported.sealed) ? 0 : 1;
}

// `import.meta.main` needs Node 24, and this package serves Node 22.6 (`package.json`).
if (process.argv[1] !== undefined && import.meta.url === pathToFileURL(process.argv[1]).href) {
	process.exitCode = await main(process.argv.slice(2)).catch((error: unknown) => {
		process.stderr.write(`${error instanceof Error ? error.stack ?? error.message : String(error)}\n`);
		return 1;
	});
}

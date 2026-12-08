/**
 * The `pi-durable-storage@1` spoke's conformance run (#3117): every case of the suite
 * (`conformance.ts`), as a history pi-durable itself recorded (`pi-durable-kit.ts`), imported
 * through the spoke's own `importConversation`, against a real Host.
 *
 * The suite runs once per release in `KITS`: the latest, which the spoke targets and Drift upgrades
 * to, and the oldest release that installs beside it, so a release that changes what a `Storage`
 * holds fails this suite instead of reaching Drift. The span is the measured one: 1.3.0 is the
 * oldest release whose own dependencies are pinned, and so the oldest that an npm alias installs
 * faithfully next to the latest. Another release is one entry here and one alias in `package.json`.
 */

import assert from "node:assert/strict";
import { test } from "node:test";

import { importConversation, type PiImportOptions } from "../src/pi-durable/import.ts";
import { PI_DURABLE_SYSTEM } from "../src/pi-durable/storage.ts";
import type { PiSkipped } from "../src/pi-durable/transcript.ts";
import {
	runConformance,
	type ConformanceHost,
	type ConformanceSpoke,
	type Script,
	type SourceHistory,
	type SpokeImport,
} from "./conformance.ts";
import { loadKit, writeScript, type PiKit, type PiWritten } from "./pi-durable-kit.ts";

/** The releases the suite runs, each installed under its own specifier. */
const KITS = ["@earendil-works/pi-durable", "pi-durable-1-3"];

/** One script, written by one release and ready to import. */
interface PiHistory extends SourceHistory, PiWritten {
	/** Names the namespace and so the Session this run imports into. */
	readonly run: string;
	/** The source format version the import records, as the spoke spells one. */
	readonly version: string;
}

/** Reasons that name a whole entry pi-durable recorded. */
const DROPPED = ["customKind", "displayOnly", "emptyItem", "unmatchedResult", "head"] as const;
/** Reasons that name something inside an entry whose item still landed. */
const TRIMMED = ["reasoning", "call", "foreignImage", "contextEdits", "imagePart"] as const;
/** Every reason the spoke counts belongs to exactly one of the two, so a new reason stops this
 * build until this run says which grain it has. */
const partitioned: [Exclude<keyof PiSkipped, (typeof DROPPED)[number] | (typeof TRIMMED)[number]>] extends [never] ? true : never = true;
void partitioned;

/** Only the reasons of `grain` that fired, which is what the suite reconciles. */
function only(skipped: PiSkipped, grain: readonly (keyof PiSkipped)[]): Record<string, number> {
	return Object.fromEntries(grain.filter((reason) => skipped[reason] > 0).map((reason) => [reason, skipped[reason]]));
}

/** The spoke, reading the histories `kit`'s release wrote. */
function spokeOf(kit: PiKit): ConformanceSpoke<PiHistory> {
	return {
		name: `${PI_DURABLE_SYSTEM} ${kit.version}`,

		async build(script: Script, run: string): Promise<PiHistory> {
			return { ...await writeScript(kit, script), run, version: `pi-durable-${kit.version}` };
		},

		async importInto(host: ConformanceHost, history: PiHistory): Promise<SpokeImport> {
			const options: PiImportOptions = {
				// The run names the namespace, so the two runs of one case import into two Sessions.
				namespace: history.run,
				// The context every `Storage` call takes, which this release's storage reads nothing from.
				context: { abortSignal: undefined },
				// One entry a scan, so a stopped read stops between two items of one conversation.
				pageSize: 1,
				session: host.session,
				version: history.version,
			};
			const imported = await importConversation(host.rui, history.storage, history.conversationId, options);
			assert.ok(imported !== undefined, "the release wrote the conversation the suite built");
			return {
				session: imported.session,
				sealed: imported.sealed,
				landed: imported.landed,
				sent: imported.sent,
				droppedReasoning: imported.droppedReasoning,
				dropped: only(imported.skipped, DROPPED),
				trimmed: only(imported.skipped, TRIMMED),
			};
		},
	};
}

const kits = await Promise.all(KITS.map(loadKit)).catch((error: unknown) => error);

if (Array.isArray(kits)) for (const kit of kits) runConformance(spokeOf(kit));
// The histories are pi-durable's own, so without its releases installed there is nothing to run.
else test(`CFM ${PI_DURABLE_SYSTEM}`, { skip: `run npm ci first: the histories are written by pi-durable itself (${String(kits)})` }, () => {});

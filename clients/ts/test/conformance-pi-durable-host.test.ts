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

const KITS = ["@earendil-works/pi-durable", "pi-durable-1-3"];

interface PiHistory extends SourceHistory, PiWritten {
	readonly run: string;
	readonly version: string;
}

const DROPPED = ["customKind", "displayOnly", "emptyItem", "unmatchedResult"] as const;
const TRIMMED = ["reasoning", "call", "foreignImage", "contextEdits"] as const;
const partitioned: [Exclude<keyof PiSkipped, (typeof DROPPED)[number] | (typeof TRIMMED)[number]>] extends [never] ? true : never = true;
void partitioned;

function only(skipped: PiSkipped, grain: readonly (keyof PiSkipped)[]): Record<string, number> {
	return Object.fromEntries(grain.filter((reason) => skipped[reason] > 0).map((reason) => [reason, skipped[reason]]));
}

function spokeOf(kit: PiKit): ConformanceSpoke<PiHistory> {
	return {
		name: `${PI_DURABLE_SYSTEM} ${kit.version}`,

		async build(script: Script, run: string): Promise<PiHistory> {
			return { ...await writeScript(kit, script), run, version: `pi-durable-${kit.version}` };
		},

		async importInto(host: ConformanceHost, history: PiHistory): Promise<SpokeImport> {
			const options: PiImportOptions = {
				namespace: history.run,
				context: { abortSignal: undefined },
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
else test(`CFM ${PI_DURABLE_SYSTEM}`, { skip: `run npm ci first: the histories are written by pi-durable itself (${String(kits)})` }, () => {});

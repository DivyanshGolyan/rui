/**
 * The `pi-durable-storage@1` spoke: it reads a pi-durable conversation through `Storage`'s own
 * methods, translates it to `transcript/1` items (`transcript.ts`), and lands them in a Session
 * over the Host's import doors (`src/server_import.zig`), so Drift's existing chats arrive in Rui
 * without anyone copying them by hand (#2082).
 *
 * One conversation is one Session, found by the same idempotency key every run and bound to the
 * same source, so a run that stopped resumes in the Session its items already landed in and lands
 * only what is missing. `importAll` is the eager entry point and
 * `npx ruicode-pi-durable-import` (`cli.ts`) is that entry point from a shell. The lazy path,
 * `ruiStorage({ legacy })`, belongs to the `ruicode/pi-durable` compat package, which this
 * repository does not hold yet; `importConversation` is the call it will make on first open.
 */

import { readFileSync } from "node:fs";
import { createRequire } from "node:module";

import { RuiRequestError } from "../errors.ts";
import type { ImportedHistory, ImportHistoryOptions, ImportSource, TranscriptItem, TranscriptPart } from "../history-import.ts";
import type { SessionCreate } from "../sessions.ts";
import { PI_DURABLE_SYSTEM, PI_DURABLE_TARGET, type PiCursor, type PiStorage } from "./storage.ts";
import { addSkipped, noneSkipped, PiTranslator, type PiSkipped } from "./transcript.ts";

/** Entries or conversations one `Storage` scan asks for. */
const PAGE = 256;

/** What this spoke needs of a Host: a Session by idempotency key, and the import driver over the
 * three doors. `Rui` has both. */
export interface PiImportHost {
	readonly sessions: {
		create(spec: SessionCreate, options: { idempotencyKey: string }): Promise<{ readonly id: string }>;
	};
	importHistory(options: ImportHistoryOptions): Promise<ImportedHistory>;
}

/** What a read or an import of one pi-durable namespace needs. */
export interface PiImportOptions {
	/**
	 * The pi-durable namespace the conversations belong to. It names each Session and each
	 * source id, so two namespaces' conversation 1 import into two Sessions instead of the Host
	 * refusing the second with `source_in_other_session`.
	 */
	readonly namespace: string;
	/**
	 * pi-durable's own invocation context, passed to every `Storage` call unchanged:
	 * `BACKGROUND_CONTEXT` from `@earendil-works/chord/context`, or the `Context` of the work
	 * this import runs inside. This spoke never builds one, because only the caller's pi-durable
	 * knows what its storage reads from it.
	 */
	readonly context: unknown;
	/**
	 * The spec each imported conversation's Session is created with. It stays the same across the
	 * runs of one namespace: a Session is found by its idempotency key, and the Host refuses a
	 * repeat of a key whose content changed (`idempotency_key_conflict`), so a spec edited while
	 * an import is open leaves that import unfinished until the old spec is passed again.
	 */
	readonly session: SessionCreate;
	/**
	 * The source format version each import records. Default: the installed pi-durable release
	 * (`piDurableVersion`). Pin it to resume an import begun before an upgrade, which the Host
	 * otherwise refuses with `source_format_changed`.
	 */
	readonly version?: string;
	/** Entries per `scanEntries` call, and conversations per `scanConversations` call. */
	readonly pageSize?: number;
	/** Abandons the run where it stands. A later run resumes each conversation through begin. */
	readonly signal?: AbortSignal;
	/** Called as each conversation is imported, for a caller that reports progress. */
	readonly onConversation?: (imported: PiConversationImport) => void;
}

/** What one conversation's import left behind. */
export interface PiConversationImport {
	readonly conversationId: number;
	readonly namespace: string;
	/** The Session this conversation's history is in, now and on every later run. */
	readonly session: string;
	readonly importId: string;
	/** The import ended, so the Session takes Messages. */
	readonly sealed: boolean;
	/** Items this run sent. Zero when an earlier run had sealed the import. */
	readonly sent: number;
	/** Items the import holds, this run's and every earlier run's. */
	readonly landed: number;
	/** Reasoning bags the Host dropped from what this run sent, because another dialect or model
	 * wrote them. */
	readonly droppedReasoning: number;
	/** What this run left behind, by reason. */
	readonly skipped: PiSkipped;
}

/** What one `importAll` run left behind. */
export interface PiImportAll {
	/** Every conversation whose import this run reached, in ascending id order. */
	readonly conversations: readonly PiConversationImport[];
	/** Conversations this run did not finish. A later run retries each: an import is resumable,
	 * so one conversation's failure costs the others nothing. */
	readonly failed: readonly { readonly conversationId: number; readonly error: unknown }[];
	/** Every conversation's skips, added up. */
	readonly skipped: PiSkipped;
}

/** One conversation read: its items, and what the read left behind. */
export interface PiRead {
	/** The conversation's `transcript/1` items, in the order its model saw them. */
	readonly items: AsyncIterable<TranscriptItem>;
	/** Filled as `items` is pulled, and complete once it is exhausted. */
	readonly skipped: PiSkipped;
}

/** The answer `piDurableVersion` found: an installed package's version does not change under a
 * running process, so the manifest is resolved and read once. */
let installedVersion: string | undefined;

/**
 * The pi-durable release this reader read, as the installed package's own manifest gives it, or
 * the release this spoke targets when pi-durable is not installed beside `ruicode`. It is read,
 * never imported: the spoke runs no pi-durable code.
 */
export function piDurableVersion(): string {
	return (installedVersion ??= readInstalledVersion());
}

function readInstalledVersion(): string {
	try {
		const manifest = createRequire(import.meta.url).resolve("@earendil-works/pi-durable/package.json");
		const { version } = JSON.parse(readFileSync(manifest, "utf8")) as { version?: unknown };
		if (typeof version === "string" && version.length !== 0) return `pi-durable-${version}`;
	} catch {
		// Not installed, or a manifest without a version: the targeted release is what was read.
	}
	return `pi-durable-${PI_DURABLE_TARGET}`;
}

/** The foreign conversation one Session is bound to. */
function sourceOf(namespace: string, conversationId: number, version: string): ImportSource {
	return { system: PI_DURABLE_SYSTEM, version, id: `${namespace}/${conversationId}` };
}

/**
 * The key the Session of one conversation is created under, every run. It names no version, so an
 * upgrade of pi-durable still finds the Session an earlier run began the import in.
 */
export function sessionKeyOf(namespace: string, conversationId: number): string {
	return `pi-durable/${namespace}/${conversationId}`;
}

/** Every conversation of `storage`, in ascending id order. */
export async function* listConversations(storage: PiStorage, options: PiImportOptions): AsyncGenerator<number> {
	const limit = options.pageSize ?? PAGE;
	let cursor: PiCursor | undefined;
	for (;;) {
		options.signal?.throwIfAborted();
		const page = await storage.scanConversations({ order: "ascending" }, limit, cursor, options.context);
		for (const conversation of page.items) yield conversation.id;
		if (page.next === undefined) return;
		cursor = page.next;
	}
}

/**
 * Reads one conversation's whole visible history through `scanEntries`, which is fork-aware, so a
 * forked conversation reads as the linear view its model saw.
 */
export function readConversation(storage: PiStorage, conversationId: number, options: PiImportOptions): PiRead {
	const translator = new PiTranslator();
	const limit = options.pageSize ?? PAGE;
	async function* items(): AsyncGenerator<TranscriptItem> {
		let cursor: PiCursor | undefined;
		for (;;) {
			options.signal?.throwIfAborted();
			const page = await storage.scanEntries({ conversationId, order: "ascending" }, limit, cursor, options.context);
			for (const entry of page.items) yield* translator.push(entry);
			if (page.next === undefined) break;
			cursor = page.next;
		}
		yield* translator.end();
	}
	return { items: items(), skipped: translator.skipped };
}

/**
 * `item` as the Host can land it today, or undefined when nothing of it has a door. The hub says
 * more than the Store holds: `src/server_import.zig` refuses a context `head`
 * (`head_unsupported`) and a user item's image parts (`image_part_unsupported`). A call result's
 * images do land, and this reader leaves them out until it sends them. Each one left out is
 * counted under its reason's own name, and the reader still yields them all, so a Host that grows
 * a door needs no new reader.
 */
export function landable(item: TranscriptItem, skipped: PiSkipped): TranscriptItem | undefined {
	switch (item.kind) {
		case "instructions":
			return item;
		case "head":
			skipped.head += 1;
			return undefined;
		case "user": {
			const parts = withoutImages(item.parts, skipped);
			// The hub refuses an item with no parts, so an item that was only an image goes with it.
			return parts.length === 0 ? undefined : { kind: "user", parts };
		}
		case "assistant":
			return {
				kind: "assistant", dialect: item.dialect, model: item.model,
				replies: item.replies.map((reply) => reply.kind !== "call" ? reply : {
					...reply, result: { outcome: reply.result.outcome, parts: withoutImages(reply.result.parts, skipped) },
				}),
			};
	}
}

function withoutImages(parts: readonly TranscriptPart[], skipped: PiSkipped): TranscriptPart[] {
	const kept = parts.filter((part) => part.kind === "text");
	skipped.imagePart += parts.length - kept.length;
	return kept;
}

/**
 * Imports one conversation into its Session and seals it. Undefined when `storage` holds no such
 * conversation, which is the answer a lazy open gives for an unknown id.
 *
 * It is idempotent: a sealed import sends nothing, and an open one resumes at the ordinal begin
 * answers, so a crashed run costs the history nothing.
 */
export async function importConversation(
	host: PiImportHost,
	storage: PiStorage,
	conversationId: number,
	options: PiImportOptions,
): Promise<PiConversationImport | undefined> {
	if (await storage.conversation(conversationId, options.context) === undefined) return undefined;
	const { namespace, signal } = options;
	const key = sessionKeyOf(namespace, conversationId);
	const session = await host.sessions.create(options.session, { idempotencyKey: key }).catch((error: unknown) => {
		// The key is how every run finds the same Session, so a changed spec cannot be answered
		// here: say which spec the Host is holding the key against.
		if (error instanceof RuiRequestError && error.code === "idempotency_key_conflict") {
			throw new RuiRequestError(error.type, error.code, `The Session of pi-durable conversation ${conversationId} (${key}) was created with another spec: pass the spec its import began with. [${error.code}]`);
		}
		throw error;
	});
	const read = readConversation(storage, conversationId, options);
	const imported = await host.importHistory({
		session: session.id,
		source: sourceOf(namespace, conversationId, options.version ?? piDurableVersion()),
		items: landableItems(read.items, read.skipped),
		...(signal === undefined ? {} : { signal }),
	});
	return {
		conversationId, namespace, session: session.id, importId: imported.importId, sealed: imported.sealed,
		sent: imported.sent, landed: imported.landed, droppedReasoning: imported.droppedReasoning, skipped: read.skipped,
	};
}

async function* landableItems(items: AsyncIterable<TranscriptItem>, skipped: PiSkipped): AsyncGenerator<TranscriptItem> {
	for await (const item of items) {
		const landed = landable(item, skipped);
		if (landed !== undefined) yield landed;
	}
}

/**
 * Imports every conversation of `storage`, in ascending id order, each into its own Session. This
 * is the eager entry point: Drift calls it once per namespace and its chats are in Rui.
 *
 * A conversation whose import does not finish goes in `failed` and the run carries on, because
 * each conversation's import is independent and resumable; a later run retries it from where it
 * stands. An abandoned run (`options.signal`) rejects instead, because its caller asked it to stop.
 */
export async function importAll(host: PiImportHost, storage: PiStorage, options: PiImportOptions): Promise<PiImportAll> {
	// One version for the whole run, so an upgrade underway cannot split one conversation's import.
	const version = options.version ?? piDurableVersion();
	const run: PiImportOptions = { ...options, version };
	const conversations: PiConversationImport[] = [];
	const failed: { conversationId: number; error: unknown }[] = [];
	const skipped = noneSkipped();
	for await (const conversationId of listConversations(storage, run)) {
		try {
			const imported = await importConversation(host, storage, conversationId, run);
			if (imported === undefined) throw new Error(`pi-durable conversation ${conversationId} is gone from the storage this run scanned`);
			conversations.push(imported);
			addSkipped(skipped, imported.skipped);
			options.onConversation?.(imported);
		} catch (error) {
			if (options.signal?.aborted === true) throw error;
			failed.push({ conversationId, error });
		}
	}
	return { conversations, failed, skipped };
}

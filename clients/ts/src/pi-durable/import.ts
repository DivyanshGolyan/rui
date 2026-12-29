import { readFileSync } from "node:fs";
import { createRequire } from "node:module";

import { RuiRequestError } from "../errors.ts";
import type { ImportedHistory, ImportHistoryOptions, ImportSource, TranscriptItem } from "../history-import.ts";
import type { SessionCreate } from "../sessions.ts";
import { PI_DURABLE_SYSTEM, PI_DURABLE_TARGET, type PiCursor, type PiStorage } from "./storage.ts";
import { addSkipped, noneSkipped, PiTranslator, type PiScan, type PiSkipped } from "./transcript.ts";

const PAGE = 256;
const TRANSLATION_VERSION = 4;

export const RESUME_GUIDANCE = `Resuming requires the same pi-durable release and translation version, and a
conversation that nothing has added to since. If any of them changes, restart only unfinished imports. Call importConversation with each
conversation ID, a new namespace and a Session spec. The CLI would also copy sealed conversations.`;

/** What this spoke needs of a Host: a Session by idempotency key, and the import driver over the
 * three doors. `Rui` has both. */
export interface PiImportHost {
	readonly sessions: {
		create(spec: SessionCreate, options: { idempotencyKey: string }): Promise<{ readonly id: string }>;
		/** Required only for `session: "existing"`. Look up the accepted creation without submitting a spec. */
		createdBy?(key: string, signal?: AbortSignal): Promise<{ readonly id: string } | undefined>;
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
	 * Pass the same spec on each run to create or replay the Session. To resume after a Host
	 * upgrade that refuses the original spec, pass `"existing"` to use only the Session created
	 * under the conversation's key. This never creates a Session or submits new settings.
	 */
	readonly session: SessionCreate | "existing";
	/**
	 * The pi-durable release to record, defaulting to `piDurableVersion()`. The source format
	 * also includes the translation version. Pinning the release cannot resume an import
	 * whose item ordinals came from another translation.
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
	/** Full visible history, including the prefix on resume. Null when the Host reports a seal before the scan ends. */
	readonly scan: PiScan | null;
	/** Distinct item ordinals this run sent. A resend counts once. A previously sealed import sends none. */
	readonly sent: number;
	/** Items the import holds, this run's and every earlier run's. */
	readonly landed: number;
	/** Reasoning bags the Host reported dropping in this run's item replies. Excludes
	 * earlier runs and items whose replies were lost after commit. */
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
	/** Null until the reader exhausts and verifies the scan. */
	readonly scan: PiScan | null;
	/** The conversation's `transcript/1` items, in the order its model saw them. */
	readonly items: AsyncIterable<TranscriptItem>;
	/** Filled as `items` is pulled, and complete once it is exhausted. */
	readonly skipped: PiSkipped;
}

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
	}
	return `pi-durable-${PI_DURABLE_TARGET}`;
}

function sourceOf(namespace: string, conversationId: number, version: string): ImportSource {
	return { system: PI_DURABLE_SYSTEM, version: `${version}/translation-${TRANSLATION_VERSION}`, id: `${namespace}/${conversationId}` };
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
	let scan: PiScan | null = null;
	const limit = options.pageSize ?? PAGE;
	async function* items(): AsyncGenerator<TranscriptItem> {
		let scanned = 0;
		let cursor: PiCursor | undefined;
		for (;;) {
			options.signal?.throwIfAborted();
			const page = await storage.scanEntries({ conversationId, order: "ascending" }, limit, cursor, options.context);
			scanned += page.items.length;
			yield* page.items.flatMap((entry) => translator.push(entry));
			if (page.next === undefined) break;
			cursor = page.next;
		}
		yield* translator.end();
		scan = translator.verifyScan(scanned);
	}
	return { items: items(), skipped: translator.skipped, get scan() { return scan; } };
}

async function importSessionId(sessions: PiImportHost["sessions"], key: string, { session, signal }: PiImportOptions): Promise<string> {
	if (session === "existing") {
		if (!sessions.createdBy) throw new Error(`Recovering ${key} requires a Host client with sessions.createdBy`);
		const saved = await sessions.createdBy(key, signal);
		if (!saved) throw new Error(`No Session was created under ${key}. Check the namespace and conversation ID.`);
		return saved.id;
	}
	try {
		return (await sessions.create(session, { idempotencyKey: key })).id;
	} catch (error) {
		if (!(error instanceof RuiRequestError) || error.code !== "idempotency_key_conflict") throw error;
		throw new RuiRequestError(error.type, error.code, `The Session key ${key} conflicts. Check the original spec. If that spec conflicts after a Host upgrade, pass session: "existing" to resume with the saved Session. [${error.code}]`);
	}
}

/**
 * Imports one conversation into its Session and seals it. Undefined when `storage` holds no such
 * conversation, which is the answer a lazy open gives for an unknown id.
 *
 * With the same source format, a sealed import sends nothing and an open one resumes at the
 * ordinal begin answers. A format change leaves the previous import untouched.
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
	const session = await importSessionId(host.sessions, key, options);
	const read = readConversation(storage, conversationId, options);
	const imported = await host.importHistory({
		session,
		source: sourceOf(namespace, conversationId, options.version ?? piDurableVersion()),
		items: read.items,
		...(signal === undefined ? {} : { signal }),
	}).catch((error: unknown) => {
		if (error instanceof RuiRequestError && error.code === "nothing_to_answer") {
			throw new RuiRequestError(error.type, error.code, `The assistant reply in pi-durable conversation ${conversationId} (${key}) has no user input left to answer. Rui cannot join replies across a change of instructions. [${error.code}]`);
		}
		if (error instanceof RuiRequestError && error.code === "source_format_changed") {
			throw new RuiRequestError(error.type, error.code, `The source format of pi-durable conversation ${conversationId} (${key}) changed. Sealed imports are unchanged. ${RESUME_GUIDANCE} [${error.code}]`);
		}
		throw error;
	});
	return {
		conversationId, namespace, session, importId: imported.importId, sealed: imported.sealed,
		scan: read.scan, sent: imported.sent, landed: imported.landed, droppedReasoning: imported.droppedReasoning, skipped: read.skipped,
	};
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
	const runVersion = options.version ?? piDurableVersion();
	const pinned: PiImportOptions = { ...options, version: runVersion };
	const conversations: PiConversationImport[] = [];
	const failed: { conversationId: number; error: unknown }[] = [];
	const skipped = noneSkipped();
	for await (const conversationId of listConversations(storage, pinned)) {
		try {
			const imported = await importConversation(host, storage, conversationId, pinned);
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

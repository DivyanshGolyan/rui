/**
 * `ruicode/pi-durable`: the `pi-durable-storage@1` import spoke (#2082). It reads a pi-durable
 * conversation through that library's own `Storage` methods and lands it in a Rui Session as
 * `transcript/1` items, eagerly through `importAll` or `npx ruicode-pi-durable-import`, and one
 * conversation at a time through `importConversation`, which is what a lazy open will call.
 *
 * This is the reader only. The `ruicode/pi-durable` compat package that runs pi-durable's own
 * interface on Rui, and its `ruiStorage({ legacy })` lazy open, are a later unit.
 */

export { PI_DURABLE_SYSTEM, PI_DURABLE_TARGET, PI_ENTRY } from "./storage.ts";
export type {
	PiAssistantMessage,
	PiContextEdit,
	PiConversationQuery,
	PiConversationRecord,
	PiCursor,
	PiEntryQuery,
	PiEntryRecord,
	PiImageContent,
	PiMessage,
	PiPage,
	PiStorage,
	PiSystemMessage,
	PiTextContent,
	PiThinkingContent,
	PiToolCall,
	PiToolResultMessage,
	PiUserMessage,
} from "./storage.ts";

export { addSkipped, anySkipped, noneSkipped, PiTranslator, translate } from "./transcript.ts";
export type { PiSkipped } from "./transcript.ts";

export {
	importAll,
	importConversation,
	landable,
	listConversations,
	piDurableVersion,
	readConversation,
	sessionKeyOf,
} from "./import.ts";
export type { PiConversationImport, PiImportAll, PiImportHost, PiImportOptions, PiRead } from "./import.ts";

export type { PiImportPlan } from "./cli.ts";

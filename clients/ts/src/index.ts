export type { DiagnosticSelector, DiagnosticPage } from "./diagnostics.ts";
export { McpServers, RuiMcpError, type McpServer, type McpServerConfig, type McpSignIn } from "./mcp.ts";
export { Rui, type HostSettings, type ClientOptions, type ExitEvent } from "./client.ts";
export { ContentIsPartsError, RuiRequestError, RuiStartError, RuiStoreFailedError, RuiUnavailableError, RuiWaitTimeoutError, type MissingSetting } from "./errors.ts";
export {
	Session,
	Sessions,
	type AgentSpec,
	type ActionStatus,
	type ActionSelection,
	type ListSessionsOptions,
	type SessionArchiveState,
	type SessionArchiveResult,
	type SessionPinResult,
	type SessionCreate,
	type ModelSummary,
	type SendOptions,
	type SessionSpec,
	type SessionSummary,
	type SessionStatus,
	type InterruptTarget,
	type SessionUpdate,
	type WriteOptions,
	type ToolReloadOutcome,
} from "./sessions.ts";
export { FEED_KINDS, INLINE_TEXT_BYTES, type EntryText, type FeedEntry, type FeedKind, type ListActivityOptions, type WatchOptions, type SearchActivityOptions, type ActivitySearchEntry } from "./feed.ts";

export type { AvailableContent, ContentValue, PartOwner, Part } from "./parts.ts";

export type {
	ImportedHistory,
	ImportHistoryOptions,
	ImportSource,
	TranscriptItem,
	TranscriptPart,
	TranscriptReply,
	TranscriptResult,
} from "./history-import.ts";

export type { SessionSearchRequest, SessionSearchKind, SessionSearchPage, SessionSearchHit, SessionSearchWitness, SessionSearchHighlight } from "./session-search.ts";
export { appTool, recordDigest, type AppTool, type AppToolContext, type AppToolResult, type AppToolServer, type ServeOptions } from "./app-tools.ts";

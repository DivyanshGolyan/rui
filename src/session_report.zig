const model_capability = @import("model_capability.zig");
const provider_name = @import("provider_name.zig");
const cli_value = @import("cli_value.zig");
const mutation_answer = @import("mutation_answer.zig");
const session_archive = @import("session_archive.zig");
const session_list = @import("session_list.zig");
const session_work = @import("session_work.zig");
const tool_presentation = @import("tool_presentation.zig");
const first_line = @import("first_line.zig");
const Bounded = @import("bounded.zig").Bounded;

pub const Execution = struct {
    dispatch_fenced: bool,
    custody_occupied: usize,
    scratch_used_bytes: u64,
};

pub const Content = struct { length: u64, digest: [32]u8 };

const Available = @import("content_value.zig").Available;

pub const Current = struct {
    reference: []const u8,
    parent: ?[]const u8,
    workspace: []const u8,
    provider: @import("connection.zig").Name,
    model: []const u8,
    compaction_trigger: ?u64,
    context_estimate: ?u64,
    output_reservation: u64,
    compaction_trigger_override: ?u64,
    output_reservation_override: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    reasoning_effort_override: ?model_capability.ReasoningEffort,
    revision: u64,
    tools: []const []const u8,
    loaded_tools: []const []const u8,
    app_tools: []const []const u8 = &.{},
    permission_mode: cli_value.PermissionMode,
    instructions: Available,
    output_schema: ?Available,
    label: ?[]const u8,
    compaction_instructions: ?Available = null,
    metadata: ?Available = null,
    created_at: u64,
    archive_state: session_archive.State,
    pending_messages: u64,
    work: session_work.Work,
    latest_outcome: ?Outcome,
    peers: session_list.Peers,
    first_message: ?session_list.FirstMessage,
    selected_message: ?[]const u8,
    actions: u64,
    rejected_calls: u64,
};

pub const Outcome = struct { code: []const u8, content: ?Available };

pub const List = enum { recent_messages, unresolved_actions, resolved_actions, rejected_calls, actionable_permissions, background_actions };

pub const Row = union(List) {
    recent_messages: Recent,
    unresolved_actions: Unresolved,
    resolved_actions: Resolved,
    rejected_calls: Rejected,
    actionable_permissions: Actionable,
    background_actions: Background,
};

pub const Recent = struct { turn: u64, message: []const u8, outcome: []const u8 };

pub const Authorization = enum { core, pending, bypass, allow_once };

pub const Unresolved = struct {
    action: u64,
    parent_operation: u64,
    call_ordinal: u64,
    /// The tool's name, or null once a database team deleted it (#2371); the report shows it unavailable.
    tool: ?[]const u8,
    permission_revision: u64,
    authorization: Authorization,
    call_id: Available,
    server: ?[]const u8,
    arguments: Available,
    presentation: tool_presentation.ToolPresentation,
};

pub const Resolved = struct {
    action: u64,
    parent_operation: u64,
    call_ordinal: u64,
    code: []const u8,
    acceptance_position: u64,
    result: Available,
    presentation: tool_presentation.ToolPresentation,
};

pub const Rejected = struct {
    parent_operation: u64,
    call_ordinal: u64,
    code: []const u8,
    acceptance_position: u64,
    result: Available,
    name: Available,
    call_id: Available,
    arguments: Available,
    presentation: tool_presentation.ToolPresentation,
};

pub const Actionable = struct { action: u64, permission_revision: u64 };

/// One unresolved Action in the background, in background order, whatever Turn proposed it.
pub const Background = struct {
    action: u64,
    /// The tool's name, or null once a database team deleted it (#2371); the report shows it unavailable.
    tool: ?[]const u8,
    server: ?[]const u8,
    presentation: tool_presentation.ToolPresentation,
    /// Host seconds; null while it waits for a credit.
    attempted_at: ?u64,
    background_at: u64,
    /// Values published so far; ordinals run 1 to `values`.
    values: u64,
    latest_value: ?Value,

    /// `line` is the value's first line, cut to `first_line.max_line_bytes`, so a list can name it without reading the value.
    pub const Value = struct { ordinal: u64, published_at: u64, text: Available, line: Bounded(first_line.max_line_bytes) };
};

pub const FullList = enum {
    session_revisions,
    messages,
    conversation,
    turns,
    model_operations,
    tool_calls,
    actions,
    permission_decisions,
    session_stops,
    model_interruptions,
    tool_results,
};

pub const Text = struct { id: u64, length: u64, digest: [32]u8 };

/// Text a row stores, or `unavailable` once a database team deleted it (#2371).
pub const AvailableText = union(enum) { text: Text, unavailable };

/// Content a row stores, or `unavailable` once a database team deleted it (#2371).
pub const Stored = union(enum) { text: Text, parts: @import("content_value.zig").Value.Parts, unavailable };

pub const RevisionField = enum { instructions, output_schema };

pub const Owner = struct { revision: u64, field: RevisionField };

/// A revision's own content inline, a reference to the earlier revision that owns it, or `unavailable` once deleted.
pub const RevisionContent = union(enum) {
    text: Text,
    owned_by: struct { text: Text, owner: Owner },
    unavailable,
};

pub const FullRow = union(enum) {
    revision: Revision,
    revision_contents: RevisionContents,
    message: Message,
    conversation: Conversation,
    turn: Turn,
    operation: Operation,
    call: Call,
    action: Action,
    decision: Decision,
    stop: Stop,
    interruption: Interruption,
    result: Result,
};

pub const Revision = struct {
    revision: u64,
    command_key: []const u8,
    workspace: []const u8,
    provider: @import("connection.zig").Name,
    model: []const u8,
    compaction_trigger: ?u64,
    output_reservation: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    label: ?[]const u8,
    tools: []const []const u8,
    loaded_tools: []const []const u8,
    app_tools: []const []const u8 = &.{},
    permission_mode: cli_value.PermissionMode,
};

pub const RevisionContents = struct { instructions: RevisionContent, output_schema: ?RevisionContent };

pub const Application = enum { applied, pending, excluded };

pub const Message = struct {
    admission: u64,
    command_key: []const u8,
    content: Stored,
    application: union(Application) {
        applied: struct { turn: u64, outcome: ?Outcome },
        pending,
        excluded: []const u8,
    },
};

pub const EntryKind = enum { message, settings, assistant, skill, agents_md };

pub const Conversation = struct {
    ordinal: u64,
    position: u64,
    kind: EntryKind,
    turn: ?u64,
    source_admission: ?u64,
    source_revision: ?u64,
    source_catalog_position: ?u64,
    source_skill_position: ?u64,
    source_operation: ?u64,
    content: Available,
};

pub const Turn = struct {
    turn: u64,
    first_admission: u64,
    input_cutoff: u64,
    operation: u64,
    outcome: ?Outcome,
};

pub const Operation = struct {
    operation: u64,
    turn: u64,
    resolution: ?Resolution,
    interrupted_by: ?[]const u8,
    settings_revision: u64,
    offered_tools: []const []const u8,
    request_id: ?[]const u8,
    reasoning_effort: ?model_capability.ReasoningEffort,
};

pub const Resolution = struct { code: []const u8, content: ?AvailableText };

pub const Call = struct {
    operation: u64,
    call_ordinal: u64,
    item_ordinal: u64,
    rejection: ?[]const u8,
    acceptance_position: ?u64,
    name: AvailableText,
    call_id: AvailableText,
    arguments: AvailableText,
    rejection_result: ?AvailableText,
};

pub const Permission = enum { denied, authorized, requested };

pub const max_action_resolution_bytes = "infrastructure_shutdown".len;

pub const Action = struct {
    action: u64,
    parent_operation: u64,
    call_ordinal: u64,
    permission_revision: u64,
    permission: Permission,
    resolution: ?[]const u8,
    result: ?Stored,
    acceptance_position: ?u64,
};

pub const Decision = struct {
    command_key: []const u8,
    action: []const u8,
    decision: mutation_answer.PermissionDecision,
    accepted: bool,
    code: []const u8,
};

pub const Stop = struct {
    command_key: []const u8,
    accepted: bool,
    code: []const u8,
    selected_turn: ?u64,
    admission_cutoff: ?u64,
};

pub const Interruption = struct {
    command_key: []const u8,
    accepted: bool,
    code: []const u8,
    turn: []const u8,
    operation: []const u8,
};

pub const Result = struct {
    operation: u64,
    call_ordinal: u64,
    acceptance_position: u64,
    call_id: AvailableText,
    code: []const u8,
    result: Stored,
};

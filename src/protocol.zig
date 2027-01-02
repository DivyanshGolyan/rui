const std = @import("std");
const Protocol = @This();
const session_settings = @import("session_settings.zig");
const cli_value = @import("cli_value.zig");
const command_spec = @import("command_spec.zig");
const built_in_tool = @import("built_in_tool.zig");
const model_capability = @import("model_capability.zig");
const model_list = @import("model_list.zig");
const provider_name = @import("provider_name.zig");
const connection = @import("connection.zig");
const command_input = @import("command_input.zig");
const mutation_answer = @import("mutation_answer.zig");
const turn_ending = @import("turn_ending.zig");
const tool_proposal = @import("tool_proposal.zig");
const message_admission = @import("message_admission.zig");
const configuration_admission = @import("configuration_admission.zig");
const workspace_path = @import("workspace_path.zig");
const store_path = @import("store_path.zig");
const provider_route = @import("provider_route.zig");
const outcome_code = @import("outcome_code.zig");
const failure_report = @import("failure_report.zig");
const content_string = @import("content_string.zig");
const tool_presentation = @import("tool_presentation.zig");
const tool_name = @import("tool_name.zig");
const idempotency_key = @import("idempotency_key.zig");
const message_observation = @import("message_observation.zig");
const conversation_read = @import("conversation_read.zig");
const session_list = @import("session_list.zig");
const diagnostic_key = @import("diagnostic_key.zig");
const session_search = @import("session_search.zig");
const activity_read = @import("activity_read.zig");
const activity_facts = @import("activity_facts.zig");
const history_import_limits = @import("history_import_limits.zig");

pub const wire_version = @import("wire_version.zig").wire_version;
pub const other_wire_version = @import("wire_version.zig").other_wire_version;

pub const MessageRequestState = message_observation.MessageRequestState;

pub const message_recovery_limit = message_observation.message_recovery_limit;
pub const max_key_bytes = idempotency_key.max_bytes;
pub const reserved_key_prefix = idempotency_key.reserved_prefix;
pub const max_session_bytes = session_id.max_reference_bytes;
pub const max_store_bytes = store_path.max_bytes;
pub const max_workspace_bytes = workspace_path.max_bytes;
const spec_content_count = count: {
    var total: usize = 0;
    for (session_settings.entries) |entry| {
        if (entry.kind == .content or entry.kind == .app_tools) total += 1;
    }
    break :count total;
};
pub const max_request_contents = 1 + spec_content_count;
pub const max_environment_bytes = 64 * 1024;
pub const max_model_bytes = model_capability.max_model_bytes;
pub const max_code_bytes = outcome_code.max_bytes;
pub const max_report_bytes = outcome_code.max_report_bytes;
pub const max_tool_description_bytes = tool_presentation.max_description_bytes;
pub const max_tool_name_bytes = tool_name.max_bytes;
pub const max_tools = tool_name.max_tools;
pub const max_tool_list_name_bytes = tool_name.max_list_name_bytes;
pub const max_preset_name_bytes = command_input.max_preset_name_bytes;
pub const max_label_bytes = tool_presentation.max_label_bytes;
pub const validLabel = tool_presentation.validLabel;
pub const Provider = provider_name.Provider;
pub const Route = provider_route.Route;
pub const Served = provider_route.Served;
pub const servedBuiltIns = provider_route.builtIns;
pub const servedEntry = provider_route.builtIn;

/// RFC 5321: its path limit bounds the longest email address.
pub const max_account_bytes = 320;
pub const AccountEmail = Bounded(max_account_bytes);

pub fn plainAccount(text: []const u8) bool {
    if (text.len == 0 or text.len > max_account_bytes) return false;
    for (text) |byte| if (byte <= ' ' or byte >= 0x7f or byte == '"' or byte == '\\') return false;
    return true;
}

pub const UsageFact = struct {
    reading: ?UsageReading = null,
    account: AccountEmail = .{},
};

pub const AccountEmailJson = struct {
    value: []const u8,

    pub const openapi_name = "AccountEmail";
    pub const json_shape = .{ "\"", Hole{ .text = max_account_bytes }, "\"" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const AccountEmailJson, out: *std.Io.Writer) !void {
        std.debug.assert(plainAccount(self.value));
        try writeShape(out, json_shape, .{self.value});
    }
};

pub const ConnectionFact = struct {
    name: connection.Name,
    label: provider_route.Label,
    route: Route,
    account: ?AccountEmail = null,
    usage: ?UsageReading = null,
};

pub const HostCapabilities = struct {
    bash: bool,
    connections: Connections = .{},
};

pub fn connectionsOfRoutes(routes: std.enums.EnumFieldStruct(Provider, Route, null)) Connections {
    var out: Connections = .{};
    inline for (@typeInfo(Provider).@"enum".field_names) |field| {
        const route: Route = @field(routes, field);
        if (route != .unserved) {
            const built_in = provider_route.builtIn(std.meta.stringToEnum(Provider, field).?, route);
            out.items[out.len] = .{ .name = built_in.name, .label = built_in.label, .route = route };
            out.len += 1;
        }
    }
    return out;
}

pub const Connections = struct {
    items: [provider_route.max_served]ConnectionFact = undefined,
    len: usize = 0,

    pub fn slice(self: *const Connections) []const ConnectionFact {
        return self.items[0..self.len];
    }

    pub fn route(self: *const Connections, name: []const u8) Route {
        for (self.slice()) |fact| if (std.mem.eql(u8, fact.name.slice(), name)) return fact.route;
        return .unserved;
    }

    pub fn servesModel(self: *const Connections) bool {
        return self.len != 0;
    }

    pub fn jsonStringify(self: *const Connections, jws: anytype) !void {
        try jws.beginArray();
        for (self.slice()) |fact| {
            try jws.beginObject();
            try jws.objectField("name");
            try jws.write(fact.name.slice());
            try jws.objectField("label");
            try jws.write(fact.label.slice());
            try jws.objectField("route");
            try jws.write(@tagName(fact.route));
            try jws.endObject();
        }
        try jws.endArray();
    }
};

pub const Codec = provider_name.Codec;
pub const ReasoningEffort = model_capability.ReasoningEffort;
pub const max_connection_bytes = command_input.max_connection_bytes;
pub const max_header_bytes = 16 * 1024;
pub const content_window_bytes = conversation_read.content_window_bytes;
pub const max_json_depth = @import("json_limits.zig").max_depth;
pub const max_sqlite_content_bytes = content_string.max_bytes;
pub const session_list_page_size = session_list.session_list_page_size;

pub const Bounded = @import("bounded.zig").Bounded;

const session_id = @import("session_id.zig");
pub const session_id_bytes = session_id.bytes;
pub const session_alphabet = session_id.alphabet;
pub const validSessionId = session_id.valid;

pub const Address = command_input.Address;
pub const FieldState = command_input.FieldState;
pub const OptionalBounded = command_input.OptionalBounded;

pub fn isJsonContentType(value: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, value[0..end], " \t"), "application/json")) return false;
    var rest = value[end..];
    while (rest.len != 0) {
        if (rest[0] != ';') return false;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (rest.len == 0 or rest[0] == ';') continue;
        const name, const parameter = std.mem.cutScalar(u8, rest, '=') orelse return false;
        if (!@import("http1").Parser.isToken(name)) return false;
        rest = std.mem.trimStart(u8, afterParameterValue(parameter) orelse return false, " \t");
    }
    return true;
}

fn afterParameterValue(value: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, value, "\"")) {
        const end = std.mem.findAny(u8, value, "; \t") orelse value.len;
        if (!@import("http1").Parser.isToken(value[0..end])) return null;
        return value[end..];
    }
    var i: usize = 1;
    while (i < value.len) : (i += 1) {
        if (value[i] == '"') return value[i + 1 ..];
        if (value[i] == '\\') {
            i += 1;
            if (i == value.len) return null;
        }
        if (value[i] != '\t' and (value[i] < ' ' or value[i] == 0x7f)) return null;
    }
    return null;
}

pub fn Requests(comptime Custody: type) type {
    return struct {
        pub const ContentField = command_input.Commands(Custody).ContentField;
        pub const Configuration = command_input.Commands(Custody).Configuration;
        pub const ConfigureCommand = command_input.Commands(Custody).ConfigureCommand;
        pub const MessageCommand = command_input.Commands(Custody).MessageCommand;
        pub const Request = RequestOf(Custody);
        pub const Parser = ParserOf(Custody);
    };
}

pub const ToolsField = command_input.ToolsField;

pub const max_tool_names_bytes = tool_name.max_names_bytes;
pub const max_tool_names_json_bytes = tool_name.max_names_json_bytes;

pub const BuiltInTool = built_in_tool.BuiltInTool;
pub const ToolSelection = built_in_tool.Selection;

pub fn builtInTool(name: []const u8) ?BuiltInTool {
    return std.meta.stringToEnum(BuiltInTool, name);
}

comptime {
    const tools = std.enums.values(BuiltInTool);
    for (tools[1..], tools[0 .. tools.len - 1]) |tool, previous| {
        if (std.mem.order(u8, @tagName(previous), @tagName(tool)) != .lt) @compileError("built-in tools in name order");
    }
}
pub const validToolName = tool_name.valid;

pub const Kind = enum {
    host_info,
    host_stop,
    host_pause,
    configure,
    message,
    session_stop,
    session_archive,
    session_pin,
    session_retry,
    model_interruption,
    permission_decision,
    action_background,
    action_stop,
    action_publish,
    app_call_claim,
    app_call_result,
    history_import_begin,
    history_import_item,
    history_import_seal,
    observe_command,
    read_result,
    read_action,
    read_action_call_id,
    read_action_arguments,
    inspect_session,
    list_sessions,
    session_search,
    diagnostics,
    activity_page,
    activity_search,
    activity_content,
    public_parts,
    public_part_content,
    skill_suggestions,
    model_list,
    mcp_manage,
    tools_reload,
    tools_status,

    pub fn httpPath(self: Kind) []const u8 {
        @setEvalBranchQuota(10_000);
        return switch (self) {
            .host_info => "/v1/host-info",
            .host_stop => "/v1/control/host-stop",
            .host_pause => "/v1/control/host-pause",
            .action_publish => "/v1/action-publish",
            .app_call_claim => "/v1/app-call-claim",
            .app_call_result => "/v1/app-call-result",
            .history_import_begin => "/v1/history-import-begin",
            .history_import_item => "/v1/history-import-item",
            .history_import_seal => "/v1/history-import-seal",
            .observe_command => "/v1/observe-command",
            .read_result => "/v1/read-result",
            .read_action => "/v1/read-action",
            .read_action_call_id => "/v1/read-action-call-id",
            .read_action_arguments => "/v1/read-action-arguments",
            .inspect_session => "/v1/inspect-session",
            .list_sessions => "/v1/list-sessions",
            .session_search => "/v1/session-search",
            .diagnostics => "/v1/diagnostics",
            .activity_page => "/v1/activity-page",
            .activity_search => "/v1/activity-search",
            .activity_content => "/v1/activity-content",
            .public_parts => "/v1/public-parts",
            .public_part_content => "/v1/public-part-content",
            .skill_suggestions => "/v1/skill-suggestions",
            .model_list => "/v1/model-list",
            .mcp_manage => mcp_manage.path,
            .tools_reload => "/v1/control/tools-reload",
            .tools_status => "/v1/tools-status",
            inline else => |kind| (comptime std.meta.stringToEnum(CommandKind, @tagName(kind)).?).route(),
        };
    }
};

pub const SkillsReloadStatus = mutation_answer.SkillsReloadStatus;

pub const SkillRequest = struct {
    operation: enum { invoke, reload } = .invoke,
    name: ?Bounded(64) = null,
};

pub const SessionStopCommand = command_input.SessionStopCommand;
pub const SessionArchiveCommand = command_input.SessionArchiveCommand;
pub const SessionPinCommand = command_input.SessionPinCommand;
pub const SessionRetryCommand = command_input.SessionRetryCommand;
pub const ModelInterruptionCommand = command_input.ModelInterruptionCommand;

pub const PermissionDecision = mutation_answer.PermissionDecision;

pub const ConfigurationRejection = configuration_admission.Rejection;
pub const MessageRejection = message_admission.Rejection;
pub const CommandKind = cli_value.CommandKind;

pub fn CommandField(comptime kind: CommandKind) type {
    return switch (kind) {
        .configure => enum { key, session, configuration, preset, require_model, reload_skills },
        .message => enum { key, session, configuration, text, parts, require_model },
        .session_stop => enum { key, session },
        .session_archive => enum { key, session, archived },
        .session_pin => enum { key, session, pinned },
        .session_retry => enum { key, session, retry_offer },
        .model_interruption => enum { key, target },
        .permission_decision => enum { key, session, action, decision },
        .action_background, .action_stop => enum { key, session, action },
    };
}

pub const CommandObservationStatus = message_observation.CommandObservationStatus;
pub const SessionStopCompletion = mutation_answer.SessionStopCompletion;
pub const SessionArchiveState = @import("session_archive.zig").State;
pub const SessionArchiveFilter = @import("session_archive.zig").Filter;
pub const SessionArchiveObservation = mutation_answer.SessionArchiveObservation;

pub const TurnEnding = turn_ending.TurnEnding;
pub const SessionStopRejection = mutation_answer.SessionStopRejection;
pub const SessionArchiveRejection = mutation_answer.SessionArchiveRejection;
pub const SessionPinRejection = mutation_answer.SessionPinRejection;
pub const SessionRetryRejection = mutation_answer.SessionRetryRejection;
pub const ModelInterruptionRejection = mutation_answer.ModelInterruptionRejection;
pub const PermissionDecisionRejection = mutation_answer.PermissionDecisionRejection;
pub const MessageProgressStatus = WorkState.Progress;

pub const PermissionDecisionCommand = command_input.PermissionDecisionCommand;

pub const content_value = @import("content_value.zig");

pub const PublicParts = struct {
    store: Bounded(max_store_bytes) = .{},
    session: Bounded(max_session_bytes) = .{},
    owner: content_value.Owner = .{ .message = 0 },
};

pub const PublicPartContent = struct {
    store: Bounded(max_store_bytes) = .{},
    session: Bounded(max_session_bytes) = .{},
    owner: content_value.Owner = .{ .message = 0 },
    part: u32 = 0,
    start: u64 = 0,
    stream: bool = false,
};

pub const AppCallClaim = struct {
    store: Bounded(max_store_bytes) = .{},
    lane: Bounded(max_session_bytes) = .{},
    line: u64 = 0,
    claim: u64 = 0,
    served: [max_app_call_served]ServedAppTool = undefined,
    served_len: usize = 0,
};

const ServedAppTool = @import("tool_record.zig").app_tools.Served;
pub const max_app_call_served = ServedAppTool.max_count;

pub const AppCallOutcome = enum { succeeded, failed };

pub const HistoryImportSource = struct {
    system: Bounded(history_import_limits.max_system_bytes) = .{},
    version: Bounded(history_import_limits.max_version_bytes) = .{},
    id: Bounded(history_import_limits.max_source_id_bytes) = .{},
};

pub const ReadActionArguments = struct {
    store: Bounded(max_store_bytes) = .{},
    session: Bounded(max_session_bytes) = .{},
    action_id: u64 = 0,
};

pub const ObserveCommand = struct {
    since: ?change_ring.SessionToken = null,
    store: Bounded(max_store_bytes) = .{},
    key: Bounded(max_key_bytes) = .{},
};

pub const ReadResult = struct {
    store: Bounded(max_store_bytes) = .{},
    key: Bounded(max_key_bytes) = .{},
};

pub const ReportProfile = cli_value.ReportProfile;

pub const FailedResponsePart = cli_value.FailedResponsePart;
pub const FailedResponseExport = struct {
    operation: u64,
    attempt: u64,
    part: FailedResponsePart,
};

pub const InspectSession = struct {
    since: ?change_ring.SessionToken = null,
    store: Bounded(max_store_bytes) = .{},
    session: Bounded(max_session_bytes) = .{},
    profile: ReportProfile = .current,
    failed_response: ?FailedResponseExport = null,
};

pub const InstanceId = [16]u8;

pub fn parseInstanceId(text: []const u8) !InstanceId {
    if (text.len != 32) return error.InvalidInstanceId;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.InvalidInstanceId;
    }
    var id: InstanceId = undefined;
    _ = try std.fmt.hexToBytes(&id, text);
    return id;
}

pub const HostInfo = struct {
    version: []const u8,
    type: []const u8,
    store: []const u8,
    instance: []const u8,
    active_capacity: []const u8,
    intake_capacity: []const u8 = "100",
    descriptor_limit: []const u8 = "unlimited",
    started_at: []const u8,
    custody_occupied: []const u8,
    paused: bool,
    innodb_doublewrite: ?[]const u8 = null,
    settings_digest: ?[]const u8 = null,
    capabilities: struct {
        bash: bool,
        connections: []const struct {
            name: []const u8,
            label: []const u8,
            route: Route,
            account: ?[]const u8 = null,
            usage: ?struct {
                observed_at: []const u8,
                primary: ?UsageWindowWire = null,
                secondary: ?UsageWindowWire = null,
            } = null,
        },
    },
};

pub const ListSessions = session_list.ListSessions;

pub const ListDelta = session_list.ListDelta;

pub const ProposalFieldReference = activity_read.ProposalFieldReference;
pub const ProposalRejection = tool_proposal.Rejection;
pub const ProposalMetadata = activity_read.ProposalMetadata;

pub const ActivityPage = activity_read.ActivityPage;
pub const ActivitySearch = activity_read.ActivitySearch;

pub const ActivitySearchFacts = activity_facts.Search;

pub const ToolPresentation = tool_presentation.ToolPresentation;
pub const ToolLine = tool_presentation.Line;
pub const ToolLineJson = struct {
    value: ToolLine,

    pub const openapi_name = "ToolLine";
    pub const json_shape = .{ "{\"before\":", Hole{ .optional_string = max_tool_description_bytes }, ",\"peer\":", Hole{ .optional_json = NamedPeerJson }, ",\"after\":", Hole{ .optional_string = max_tool_description_bytes }, "}" };
    const hole_bytes = Hole.maxBytes(.{ .optional_string = max_tool_description_bytes });
    pub const max_json_bytes = shapeBytes(json_shape) - 2 * hole_bytes + Hole.maxBytes(.{ .string = max_tool_description_bytes }) + "\"\"".len;

    pub fn optional(value: ?ToolLine) ?ToolLineJson {
        return if (value) |line| .{ .value = line } else null;
    }

    pub fn writeJson(self: *const ToolLineJson, out: *std.Io.Writer) !void {
        const line = &self.value;
        const at = if (line.link) |link| link.at else line.words.len;
        const before = line.words.bytes[0..at];
        const after = line.words.slice()[at..];
        try writeShape(out, json_shape, .{
            if (before.len == 0) null else before,
            if (line.link) |*link| NamedPeerJson{ .value = link.peer } else null,
            if (after.len == 0) null else after,
        });
    }
};

pub const ToolPresentationJson = struct {
    value: ToolPresentation,

    pub const openapi_name = "ToolPresentation";
    pub const json_shape = .{ "{\"line\":", Hole{ .optional_json = ToolLineJson }, ",\"code\":\"", Hole{ .tag = ToolPresentation.Code }, "\",\"sign\":\"", Hole{ .tag = ToolPresentation.Sign }, "\",\"publication_position\":", Hole.optional_id, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: ToolPresentationJson, out: *std.Io.Writer) !void {
        const presentation = self.value;
        try writeShape(out, json_shape, .{ ToolLineJson.optional(presentation.line), presentation.code, presentation.sign, presentation.publication_position });
    }
};

pub const HostedActionJson = struct {
    value: activity_facts.Item.HostedAction,

    pub const openapi_name = "HostedAction";
    pub const head = .{ "{\"kind\":\"", Hole{ .tag = @import("hosted_action.zig").HostedAction }, "\",\"targets\":[" };
    pub const tail = .{ "],\"targets_total\":\"", Hole.decimal, "\",\"pattern\":", Hole{ .optional_json = AvailableTextJson }, "}" };
    pub const max_served = activity_facts.Item.HostedAction.Targets.max_served;
    pub const max_json_bytes = shapeBytes(head) + jsonListBytes(max_served, AvailableTextJson.max_json_bytes) + shapeBytes(tail);

    pub fn writeJson(self: *const HostedActionJson, out: *std.Io.Writer) !void {
        const action = &self.value;
        try writeShape(out, head, .{action.kind});
        for (action.targets.served(), 0..) |target, index| {
            if (index != 0) try out.writeByte(',');
            try (AvailableTextJson{ .value = target.reference() }).writeJson(out);
        }
        try writeShape(out, tail, .{ action.targets_total, if (action.pattern) |pattern| AvailableTextJson{ .value = pattern.reference() } else null });
    }
};

pub const Peer = struct {
    session: Bounded(max_session_bytes),

    pub const json_shape = .{ "{\"session\":", Hole{ .string = max_session_bytes }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: Peer, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{self.session.slice()});
    }
};

pub const NamedPeer = activity_facts.NamedPeer;

pub const NamedPeerJson = struct {
    value: NamedPeer,

    pub const openapi_name = "NamedPeer";
    pub const json_shape = .{ "{\"session\":", Hole{ .string = max_session_bytes }, ",\"label\":", Hole{ .optional_string = max_label_bytes }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn optional(value: ?NamedPeer) ?NamedPeerJson {
        return if (value) |peer| .{ .value = peer } else null;
    }

    pub fn writeJson(self: *const NamedPeerJson, out: *std.Io.Writer) !void {
        const peer = &self.value;
        try writeShape(out, json_shape, .{ peer.session.slice(), if (peer.label.len == 0) null else peer.label.slice() });
    }
};

pub const Origin = activity_facts.Item.Origin;

pub const OriginJson = struct {
    value: Origin,

    pub const openapi_name = "MessageOrigin";
    pub const person_shape = .{"{\"person\":{}}"};
    pub const peer_shape = .{ "{\"peer\":", Hole{ .json = NamedPeerJson }, "}" };
    pub const action_shape = .{ "{\"action\":\"", Hole.decimal, "\"}" };
    pub const server_event_shape = .{"{\"server_event\":{}}"};
    pub const openapi_shapes = .{ person_shape, peer_shape, action_shape, server_event_shape };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const OriginJson, out: *std.Io.Writer) !void {
        switch (self.value) {
            .person => try writeShape(out, person_shape, .{}),
            .peer => |peer| try writeShape(out, peer_shape, .{NamedPeerJson{ .value = peer }}),
            .action => |id| try writeShape(out, action_shape, .{id}),
            .server_event => try writeShape(out, server_event_shape, .{}),
        }
    }
};

pub const SessionField = session_settings.SessionField;

pub const ActivityItem = activity_facts.Item;

pub const ReadActivityContent = activity_read.ReadActivityContent;
pub const ReadSkillSuggestions = struct {
    store: Bounded(max_store_bytes) = .{},
    session: ?Bounded(max_session_bytes) = null,
    workspace: ?Bounded(max_workspace_bytes) = null,
    prefix: Bounded(64) = .{},
};

pub const CallActivity = activity_facts.CallActivity;
pub const Queued = activity_facts.Queued;

pub const session_work = @import("session_work.zig");
pub const WorkState = session_work.WorkState;
pub const change_ring = @import("change_ring.zig");
pub const SinceToken = change_ring.Token;

comptime {
    std.debug.assert(session_work.max_code_bytes == max_code_bytes);
    std.debug.assert(session_work.max_description_bytes == max_tool_description_bytes);
}

pub const WorkStateJson = struct {
    state: WorkState,

    const PlainKind = enum { idle, pending, working, approval, stopping, finished };

    pub const plain_shape = .{ "{\"kind\":\"", Hole{ .tag = PlainKind }, "\",\"since\":\"", Hole.decimal, "\"}" };
    pub const compacting_shape = .{ "{\"kind\":\"working\",\"since\":\"", Hole.decimal, "\",\"compaction\":true}" };
    pub const retrying_shape = .{ "{\"kind\":\"retrying\",\"since\":\"", Hole.decimal, "\",\"due_at_ms\":\"", Hole.decimal, "\",\"cause\":", Hole{ .string = max_code_bytes }, ",\"attempt\":\"", Hole.decimal, "\"}" };
    pub const older_bash_shape = .{ "{\"kind\":\"bash\",\"since\":\"", Hole.decimal, "\",\"description\":", Hole{ .optional_string = session_work.max_description_bytes }, ",\"running\":\"", Hole.decimal, "\",\"approvals\":\"", Hole.decimal, "\"}" };
    pub const bash_shape = .{ "{\"kind\":\"bash\",\"since\":\"", Hole.decimal, "\",\"call\":\"", Hole.decimal, "\",\"description\":", Hole{ .optional_string = session_work.max_description_bytes }, ",\"running\":\"", Hole.decimal, "\",\"approvals\":\"", Hole.decimal, "\"}" };
    pub const failed_shape = .{ "{\"kind\":\"failed\",\"since\":\"", Hole.decimal, "\",\"code\":", Hole{ .string = max_code_bytes }, ",\"resets_at\":", Hole.optional_id, "}" };
    pub const stopped_shape = .{ "{\"kind\":\"stopped\",\"since\":\"", Hole.decimal, "\",\"cause\":\"", Hole{ .tag = session_work.StopCause }, "\"}" };
    pub const openapi_shapes = .{ plain_shape, compacting_shape, retrying_shape, bash_shape, older_bash_shape, failed_shape, stopped_shape };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const WorkStateJson, out: *std.Io.Writer) !void {
        switch (self.state) {
            .working => |value| if (value.compaction) try writeShape(out, compacting_shape, .{value.since}) else try writeShape(out, plain_shape, .{ PlainKind.working, value.since }),
            .retrying => |value| try writeShape(out, retrying_shape, .{ value.since, value.due_at_ms, value.cause.slice(), value.attempt }),
            .bash => |value| {
                const description = if (value.description) |text| text.slice() else null;
                if (value.call) |call| try writeShape(out, bash_shape, .{ value.since, call, description, value.running, value.approvals }) else try writeShape(out, older_bash_shape, .{ value.since, description, value.running, value.approvals });
            },
            .failed => |value| try writeShape(out, failed_shape, .{ value.since, value.code.slice(), value.resets_at }),
            .stopped => |value| try writeShape(out, stopped_shape, .{ value.since, value.cause }),
            inline else => |value, kind| {
                const plain = comptime std.meta.stringToEnum(PlainKind, @tagName(kind)).?;
                try writeShape(out, plain_shape, .{ plain, value.since });
            },
        }
    }
};

pub const WorkInterruptJson = struct {
    turn: u64,
    operation: u64,
    pub const json_shape = .{ "{\"turn\":\"", Hole.decimal, "\",\"operation\":\"", Hole.decimal, "\"}" };
    pub const max_json_bytes = shapeBytes(json_shape);
    pub fn writeJson(self: *const WorkInterruptJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.turn, self.operation });
    }
};

pub const WorkActionsJson = struct {
    value: session_work.Actions,
    pub const json_shape = .{ "{\"stop\":", Hole.boolean, ",\"interrupt\":", Hole{ .optional_json = WorkInterruptJson }, ",\"decide\":", Hole.optional_id, ",\"retry_offer\":", Hole.optional_id, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);
    pub fn writeJson(self: *const WorkActionsJson, out: *std.Io.Writer) !void {
        const target: ?WorkInterruptJson = if (self.value.interrupt) |v| .{ .turn = v.turn, .operation = v.operation } else null;
        try writeShape(out, json_shape, .{ self.value.stop, target, self.value.decide, self.value.retry_offer });
    }
};

pub const SessionWork = struct {
    state: WorkState = .{ .idle = .{ .since = 0 } },
    turn: ?u64 = null,
    operation: ?u64 = null,
    first_action: ?u64 = null,
    actions: session_work.Actions = .{},

    pub const extra_fields = .{ ",\"actions\":", Hole{ .json = WorkActionsJson } };
    pub const fields = .{ "\"state\":", Hole{ .json = WorkStateJson }, ",\"turn\":", Hole.optional_id, ",\"operation\":", Hole.optional_id, ",\"first_action\":", Hole.optional_id } ++ extra_fields;
    pub const json_shape = .{"{"} ++ fields ++ .{"}"};
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn fromCore(work: session_work.Work) SessionWork {
        return .{ .state = work.state, .turn = work.turn, .operation = work.operation, .first_action = work.first_action, .actions = work.actions };
    }

    pub fn core(self: SessionWork) session_work.Work {
        return .{ .state = self.state, .turn = self.turn, .operation = self.operation, .first_action = self.first_action, .actions = self.actions };
    }

    pub fn extraArgs(self: *const SessionWork) struct { WorkActionsJson } {
        return .{.{ .value = self.actions }};
    }

    pub fn args(self: *const SessionWork) struct { WorkStateJson, ?u64, ?u64, ?u64, WorkActionsJson } {
        const extra = self.extraArgs();
        return .{ .{ .state = self.state }, self.turn, self.operation, self.first_action, extra[0] };
    }

    pub fn writeJson(self: *const SessionWork, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, self.args());
    }
};

pub const PageWork = activity_facts.PageWork;

pub const PeerFacts = struct {
    from_person_at: ?u64 = null,

    pub const json_shape = .{ "{\"from_person_at\":", Hole.optional_id, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const PeerFacts, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{self.from_person_at});
    }
};

pub const FirstMessage = struct {
    position: u64,
    admission: u64,
    admitted_at: u64,
    sender: ?Peer,
    content: content_value.Available,

    pub const json_shape = .{ "{\"position\":\"", Hole.decimal, "\",\"admission\":\"", Hole.decimal, "\",\"admitted_at\":\"", Hole.decimal, "\",\"sender\":", Hole{ .optional_json = Peer }, ",\"content\":", Hole{ .json = AvailableContentJson }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn fromCore(first: session_list.FirstMessage) FirstMessage {
        return .{
            .position = first.position,
            .admission = first.admission,
            .admitted_at = first.admitted_at,
            .sender = if (first.sender) |sender| .{ .session = sender } else null,
            .content = first.content,
        };
    }

    pub fn writeJson(self: *const FirstMessage, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.position, self.admission, self.admitted_at, self.sender, AvailableContentJson{ .value = self.content } });
    }
};

pub const PermissionMode = cli_value.PermissionMode;

pub const SessionRow = struct {
    read_version: change_ring.Token = .{ .instance = @splat(0), .generation = 0 },
    archive_state: SessionArchiveState = .active,
    pin_order: ?u64 = null,
    reference: Bounded(max_session_bytes) = .{},
    archive_seq: ?u64 = null,
    workspace: Bounded(max_workspace_bytes) = .{},
    provider: connection.Name = connection.Name.parse("codex").?,
    model: Bounded(max_model_bytes) = .{},
    tools: ToolsField = .{ .state = .value },
    permission_mode: PermissionMode = .ask,
    parent: ?Bounded(session_id_bytes) = null,
    creator: ?Bounded(session_id_bytes) = null,
    label: ?Bounded(max_label_bytes) = null,
    created_at: u64 = 0,
    state_change_at: u64 = 0,
    subtree_state_change_at: u64 = 0,
    descendant_count: u64 = 0,
    descendant_needs_you_count: u64 = 0,
    revision: u64 = 0,
    end: u64 = 0,
    first_message: ?FirstMessage = null,
    work: SessionWork = .{},
    peers: PeerFacts = .{},

    pub const json_shape = .{
        "{\"read_version\":\"", Hole{ .text = change_ring.Token.max_bytes }, "\",\"archive_state\":\"", Hole{ .tag = SessionArchiveState }, "\",\"pin_order\":",         Hole.optional_id,                          ",\"reference\":",                   Hole{ .string = max_session_bytes }, ",\"archive_seq\":",          Hole.optional_id,                            ",\"workspace\":",                      Hole{ .string = max_workspace_bytes },
        ",\"connection\":\"",   Hole{ .text = connection.max_name_bytes },   "\",\"model\":",           Hole{ .string = max_model_bytes },  ",\"tools\":",               Hole{ .text = max_tool_names_json_bytes }, ",\"permission_mode\":\"",           Hole{ .tag = PermissionMode },       "\",\"parent\":",             Hole{ .optional_string = session_id_bytes }, ",\"creator\":",                        Hole{ .optional_string = session_id_bytes },
        ",\"label\":",          Hole{ .optional_string = max_label_bytes },  ",\"created_at\":\"",      Hole.decimal,                       "\",\"state_change_at\":\"", Hole.decimal,                              "\",\"subtree_state_change_at\":\"", Hole.decimal,                        "\",\"descendant_count\":\"", Hole.decimal,                                "\",\"descendant_needs_you_count\":\"", Hole.decimal,
        "\",\"revision\":\"",   Hole.decimal,                                "\",\"end\":\"",           Hole.decimal,                       "\",\"first_message\":",     Hole{ .optional_json = FirstMessage },     ",\"work\":",                        Hole{ .json = SessionWork },         ",\"peers\":",                Hole{ .json = PeerFacts },                   "}",
    };
    pub const max_json_bytes = shapeBytes(json_shape);
    pub const budget_bytes = 36 * 1024;
    comptime {
        std.debug.assert(max_json_bytes <= budget_bytes);
    }

    pub const Fields = struct {
        read_version: change_ring.Token = .{ .instance = @splat(0), .generation = 0 },
        archive_state: SessionArchiveState = .active,
        pin_order: ?u64 = null,
        reference: []const u8,
        archive_seq: ?u64 = null,
        workspace: []const u8,
        provider: connection.Name,
        model: []const u8,
        tools: []const u8,
        permission_mode: PermissionMode,
        parent: ?[]const u8,
        creator: ?[]const u8 = null,
        label: ?[]const u8,
        created_at: u64,
        state_change_at: u64,
        subtree_state_change_at: u64,
        descendant_count: u64,
        descendant_needs_you_count: u64,
        revision: u64,
        end: u64,
        first_message: ?FirstMessage,
        work: *const SessionWork,
        peers: *const PeerFacts,

        pub const max_json_bytes = SessionRow.max_json_bytes;

        pub fn writeJson(f: *const Fields, out: *std.Io.Writer) !void {
            var token_buffer: [change_ring.Token.max_bytes]u8 = undefined;
            try writeShape(out, json_shape, .{
                f.read_version.format(&token_buffer), f.archive_state,              f.pin_order, f.reference, f.archive_seq,   f.workspace,  f.provider.slice(), f.model,
                f.tools,                              f.permission_mode,            f.parent,    f.creator,   f.label,         f.created_at, f.state_change_at,  f.subtree_state_change_at,
                f.descendant_count,                   f.descendant_needs_you_count, f.revision,  f.end,       f.first_message, f.work,       f.peers,
            });
        }
    };

    pub fn writeJson(self: *const SessionRow, out: *std.Io.Writer) !void {
        var tools_buffer: [max_tool_names_json_bytes]u8 = undefined;
        var tools_writer = std.Io.Writer.fixed(&tools_buffer);
        try tools_writer.writeByte('[');
        var names = self.tools.iterator();
        var first = true;
        while (names.next()) |name| {
            if (!first) try tools_writer.writeByte(',');
            first = false;
            try tools_writer.print("\"{s}\"", .{name});
        }
        try tools_writer.writeByte(']');
        const fields: Fields = .{
            .read_version = self.read_version,
            .archive_state = self.archive_state,
            .pin_order = self.pin_order,
            .reference = self.reference.slice(),
            .archive_seq = self.archive_seq,
            .workspace = self.workspace.slice(),
            .provider = self.provider,
            .model = self.model.slice(),
            .tools = tools_writer.buffered(),
            .permission_mode = self.permission_mode,
            .parent = if (self.parent) |*parent| parent.slice() else null,
            .creator = if (self.creator) |*creator| creator.slice() else null,
            .label = if (self.label) |*label| label.slice() else null,
            .created_at = self.created_at,
            .state_change_at = self.state_change_at,
            .subtree_state_change_at = self.subtree_state_change_at,
            .descendant_count = self.descendant_count,
            .descendant_needs_you_count = self.descendant_needs_you_count,
            .revision = self.revision,
            .end = self.end,
            .first_message = self.first_message,
            .work = &self.work,
            .peers = &self.peers,
        };
        try fields.writeJson(out);
    }
};

pub const ArchivedRow = struct {
    pub const Fields = struct {
        reference: []const u8,
        archive_seq: u64,
        stopped_at: u64,
        label: ?[]const u8,
        first: ?FirstMessage,
        first_prefix: ?[]const u8,
        unreadable: bool = false,

        pub const json_shape = .{ "{\"reference\":", Hole{ .string = session_id_bytes }, ",\"archive_seq\":\"", Hole.decimal, "\",\"stopped_at\":\"", Hole.decimal, "\",\"label\":", Hole{ .optional_string = max_label_bytes }, ",\"first\":", Hole{ .optional_json = FirstMessage }, ",\"first_prefix\":", Hole{ .optional_string = session_list.max_first_prefix_bytes }, ",\"unreadable\":", Hole.boolean, "}" };
        pub const max_json_bytes = shapeBytes(json_shape);

        pub fn writeJson(self: *const Fields, out: *std.Io.Writer) !void {
            try writeShape(out, json_shape, .{ self.reference, self.archive_seq, self.stopped_at, self.label, self.first, self.first_prefix, self.unreadable });
        }
    };
    comptime {
        std.debug.assert(Fields.max_json_bytes <= session_list.ArchivedRow.max_json_bytes);
    }
};

pub const LeftOutJson = struct {
    references: []const change_ring.Id,

    pub const openapi_references = true;
    pub const max_json_bytes = jsonListBytes(session_list_page_size, maximumJsonStringBytes(session_id_bytes)) + "[]".len;

    pub fn writeJson(self: *const LeftOutJson, out: *std.Io.Writer) !void {
        try out.writeByte('[');
        for (self.references, 0..) |*reference, index| {
            if (index != 0) try out.writeByte(',');
            try out.print("\"{s}\"", .{reference});
        }
        try out.writeByte(']');
    }
};

pub const session_list_reply = struct {
    pub const head = .{"{\"version\":\"" ++ wire_version ++ "\",\"type\":\"session_list\",\"sessions\":["};
    const facts = .{ "],\"left_out\":", Hole{ .json = LeftOutJson }, ",\"delta\":\"", Hole{ .tag = ListDelta }, "\",\"since\":\"", Hole{ .text = SinceToken.max_bytes }, "\",\"next\":" };
    pub const full_tail = facts ++ .{ "{\"before\":\"", Hole.decimal, "\"}}" };
    pub const changed_tail = facts ++ .{ "{\"through\":\"", Hole.decimal, "\",\"after_reference\":", Hole{ .string = session_id_bytes }, "}}" };
    pub const last_tail = facts ++ .{"null}"};
    pub const window_tail = .{ "],\"delta\":\"", Hole{ .tag = ListDelta }, "\",\"since\":\"", Hole{ .text = SinceToken.max_bytes }, "\",\"next\":{\"first\":", Hole.optional_id, ",\"last\":", Hole.optional_id, ",\"more_above\":", Hole.boolean, ",\"more_below\":", Hole.boolean, "}}" };
    pub const max_bytes = shapeBytes(head) + @max(jsonListBytes(session_list_page_size, SessionRow.max_json_bytes), jsonListBytes(session_list.max_window_rows, ArchivedRow.Fields.max_json_bytes)) + maxShapeBytes(.{ full_tail, changed_tail, last_tail, window_tail });
};

pub const ActivityFacts = activity_facts.Page;

fn RequestOf(comptime Custody: type) type {
    const ContentField = Requests(Custody).ContentField;
    const ConfigureCommand = Requests(Custody).ConfigureCommand;
    const MessageCommand = Requests(Custody).MessageCommand;
    return union(Kind) {
        const Request = @This();

        host_info: struct { store: Bounded(max_store_bytes) = .{} },
        host_stop: struct { store: Bounded(max_store_bytes) = .{}, drain_seconds: ?u32 = null },
        host_pause: struct { store: Bounded(max_store_bytes) = .{}, paused: bool = false },
        configure: ConfigureCommand,
        message: MessageCommand,
        session_stop: SessionStopCommand,
        session_archive: SessionArchiveCommand,
        session_pin: SessionPinCommand,
        session_retry: SessionRetryCommand,
        model_interruption: ModelInterruptionCommand,
        permission_decision: PermissionDecisionCommand,
        action_background: command_input.ActionBackgroundCommand,
        action_stop: command_input.ActionStopCommand,
        action_publish: struct { store: Bounded(max_store_bytes) = .{}, handle: Bounded(32) = .{}, key: Bounded(max_key_bytes) = .{}, text: ContentField = .{} },
        app_call_claim: AppCallClaim,
        app_call_result: struct { store: Bounded(max_store_bytes) = .{}, handle: Bounded(32) = .{}, outcome: AppCallOutcome = .succeeded, text: ContentField = .{} },
        history_import_begin: struct { store: Bounded(max_store_bytes) = .{}, session: Bounded(max_session_bytes) = .{}, source: HistoryImportSource = .{}, transcript_version: u32 = 0 },
        history_import_item: struct { store: Bounded(max_store_bytes) = .{}, session: Bounded(max_session_bytes) = .{}, import_id: u64 = 0, ordinal: u64 = 0, item: ContentField = .{} },
        history_import_seal: struct { store: Bounded(max_store_bytes) = .{}, import_id: u64 = 0, item_count: u64 = 0 },
        observe_command: ObserveCommand,
        read_result: ReadResult,
        read_action: @import("action_read.zig").Request,
        read_action_call_id: ReadActionArguments,
        read_action_arguments: ReadActionArguments,
        inspect_session: InspectSession,
        list_sessions: ListSessions,
        session_search: struct { store: Bounded(max_store_bytes) = .{}, request: session_search.Request = undefined },
        diagnostics: struct { store: Bounded(max_store_bytes), request: @import("diagnostic_read.zig").Request = .{} },
        activity_page: ActivityPage,
        activity_search: ActivitySearch,
        activity_content: ReadActivityContent,
        public_parts: PublicParts,
        public_part_content: PublicPartContent,
        skill_suggestions: ReadSkillSuggestions,
        model_list: struct {
            store: Bounded(max_store_bytes) = .{},
            mode: enum { list, snapshot, refresh, observe, resolve } = .list,
            model: ?Bounded(max_model_bytes) = null,
            connection: ?@import("connection.zig").Name = null,
            instance: ?InstanceId = null,
            generation: ?u64 = null,
        },
        mcp_manage: struct { store: Bounded(max_store_bytes), command: []const u8 },
        tools_reload: struct { store: Bounded(max_store_bytes) = .{}, server: ?Bounded(@import("tool_record.zig").max_server_bytes) = null },
        tools_status: struct { store: Bounded(max_store_bytes) = .{} },

        pub fn removeTemporaryContent(self: *Request, io: Custody.Io) !void {
            switch (self.*) {
                .configure => |*command| try command.removeTemporaryContent(io),
                .message => |*command| try command.removeTemporaryContent(io),
                .action_publish => |*command| try command.text.removeTemporaryContent(io),
                .app_call_result => |*command| try command.text.removeTemporaryContent(io),
                .history_import_item => |*command| try command.item.removeTemporaryContent(io),
                .history_import_begin, .history_import_seal, .app_call_claim, .host_info, .host_stop, .host_pause, .session_stop, .session_archive, .session_pin, .session_retry, .model_interruption, .permission_decision, .action_background, .action_stop, .observe_command, .read_result, .read_action, .read_action_call_id, .read_action_arguments, .inspect_session, .list_sessions, .session_search, .diagnostics, .activity_page, .activity_search, .activity_content, .public_parts, .public_part_content, .skill_suggestions, .model_list, .mcp_manage, .tools_reload, .tools_status => {},
            }
        }

        pub fn store(self: *const Request) []const u8 {
            return switch (self.*) {
                inline else => |*request| request.store.slice(),
            };
        }
    };
}

pub const contentHasher = content_string.hasher;
pub const contentDigest = content_string.digest;

pub const MetadataSource = struct {
    input: []const u8,
    start: usize = 0,

    fn readByte(self: *MetadataSource) !u8 {
        if (self.start == self.input.len) return error.NeedInput;
        const byte = self.input[self.start];
        self.start += 1;
        return byte;
    }

    fn atEnd(self: *const MetadataSource) bool {
        return self.start == self.input.len;
    }
};

pub const PartsProgress = struct {
    start: usize,
    end: usize,
    count: u32,
};

fn ParserOf(comptime Custody: type) type {
    const ContentField = Requests(Custody).ContentField;
    const Configuration = Requests(Custody).Configuration;
    const ConfigureCommand = Requests(Custody).ConfigureCommand;
    const MessageCommand = Requests(Custody).MessageCommand;
    const Request = Requests(Custody).Request;
    return struct {
        const Parser = @This();

        source: *MetadataSource,
        expected_kind: ?Kind = null,
        content_ordinal: u8 = 0,
        part_ordinal: u32 = 0,
        part_started: u32 = 0,
        part_finished: u32 = 0,
        parts_progress: ?*?PartsProgress = null,
        part_image: bool = false,
        part_format: ?@import("input_media.zig").Format = null,
        captured: []const ContentField = &.{},
        spec_field: Bounded(32) = .{},

        pub fn parse(self: *Parser, out: *Request) !void {
            const start = self.source.start;
            const header = try self.scanHeader();
            self.source.start = start;
            self.content_ordinal = 0;
            self.part_ordinal = 0;
            try self.expectByte('{');
            var members: Members = .{};
            const store = header.store;
            switch (header.kind) {
                .host_info => {
                    out.* = .{ .host_info = .{ .store = store } };
                    try self.endCommand(&members);
                },
                .host_stop => {
                    out.* = .{ .host_stop = .{ .store = store } };
                    try self.parseHostStop(&out.host_stop, &members);
                },
                .host_pause => {
                    out.* = .{ .host_pause = .{ .store = store } };
                    try self.parseHostPause(&out.host_pause, &members);
                },
                .model_list => {
                    out.* = .{ .model_list = .{ .store = store } };
                    try self.parseModelList(&out.model_list, &members);
                },
                .mcp_manage => {
                    const Field = enum { command };
                    var seen: std.enums.EnumSet(Field) = .empty;
                    _ = try self.nextCommandField(Field, &members, &seen) orelse return error.MissingField;
                    try self.skipWhitespace();
                    const command_start = self.source.start;
                    if (self.source.input[command_start] != '{') return error.InvalidJsonShape;
                    try self.skipNestedValue(max_json_depth);
                    if (self.source.start - command_start > mcp_manage.max_command_bytes) return error.ValueTooLong;
                    out.* = .{ .mcp_manage = .{ .store = store, .command = self.source.input[command_start..self.source.start] } };
                    try self.endCommand(&members);
                },
                .tools_reload => {
                    out.* = .{ .tools_reload = .{ .store = store } };
                    try self.parseToolsReload(&out.tools_reload, &members);
                },
                .tools_status => {
                    out.* = .{ .tools_status = .{ .store = store } };
                    try self.endCommand(&members);
                },
                .configure => {
                    out.* = .{ .configure = .{ .store = store, .configuration = .{ .workspace = .{ .value = .{ .len = 0 } } } } };
                    try self.parseConfigure(&out.configure, &members);
                },
                .message => {
                    out.* = .{ .message = .{ .store = store } };
                    try self.parseMessage(&out.message, &members);
                },
                .session_stop => {
                    out.* = .{ .session_stop = .{ .store = store } };
                    try self.parseSessionStop(&out.session_stop, &members);
                },
                .session_archive => {
                    out.* = .{ .session_archive = .{ .store = store } };
                    try self.parseSessionArchive(&out.session_archive, &members);
                },
                .session_pin => {
                    out.* = .{ .session_pin = .{ .store = store } };
                    try self.parseSessionPin(&out.session_pin, &members);
                },
                .session_retry => {
                    out.* = .{ .session_retry = .{ .store = store } };
                    try self.parseSessionRetry(&out.session_retry, &members);
                },
                .model_interruption => {
                    out.* = .{ .model_interruption = .{ .store = store } };
                    try self.parseModelInterruption(&out.model_interruption, &members);
                },
                .permission_decision => {
                    out.* = .{ .permission_decision = .{ .store = store } };
                    try self.parsePermissionDecision(&out.permission_decision, &members);
                },
                .action_background => {
                    out.* = .{ .action_background = .{ .store = store } };
                    try self.parseActionBackground(&out.action_background, &members);
                },
                .action_stop => {
                    out.* = .{ .action_stop = .{ .store = store } };
                    try self.parseActionStop(&out.action_stop, &members);
                },
                .action_publish => {
                    out.* = .{ .action_publish = .{ .store = store } };
                    try self.parseActionPublish(&out.action_publish, &members);
                },
                .app_call_claim => {
                    out.* = .{ .app_call_claim = .{ .store = store } };
                    try self.parseAppCallClaim(&out.app_call_claim, &members);
                },
                .app_call_result => {
                    out.* = .{ .app_call_result = .{ .store = store } };
                    try self.parseAppCallResult(&out.app_call_result, &members);
                },
                .history_import_begin => {
                    out.* = .{ .history_import_begin = .{ .store = store } };
                    try self.parseHistoryImportBegin(&out.history_import_begin, &members);
                },
                .history_import_item => {
                    out.* = .{ .history_import_item = .{ .store = store } };
                    try self.parseHistoryImportItem(&out.history_import_item, &members);
                },
                .history_import_seal => {
                    out.* = .{ .history_import_seal = .{ .store = store } };
                    try self.parseHistoryImportSeal(&out.history_import_seal, &members);
                },
                .read_action => {
                    out.* = .{ .read_action = .{ .store = store } };
                    try self.parseReadAction(&out.read_action, &members);
                },
                .observe_command => {
                    out.* = .{ .observe_command = .{ .store = store } };
                    try self.parseObserveCommand(&out.observe_command, &members);
                },
                .read_result => {
                    out.* = .{ .read_result = .{ .store = store } };
                    try self.parseKeyOnly(&out.read_result.key, &members);
                },
                .read_action_call_id => {
                    out.* = .{ .read_action_call_id = .{ .store = store } };
                    try self.parseReadActionArguments(&out.read_action_call_id, &members);
                },
                .read_action_arguments => {
                    out.* = .{ .read_action_arguments = .{ .store = store } };
                    try self.parseReadActionArguments(&out.read_action_arguments, &members);
                },
                .inspect_session => {
                    out.* = .{ .inspect_session = .{ .store = store } };
                    try self.parseInspect(&out.inspect_session, &members);
                },
                .list_sessions => {
                    out.* = .{ .list_sessions = .{ .store = store } };
                    try self.parseListSessions(&out.list_sessions, &members);
                },
                .diagnostics => {
                    out.* = .{ .diagnostics = .{ .store = store } };
                    try self.parseDiagnostics(store.slice(), &out.diagnostics.request, &members);
                },
                .session_search => {
                    out.* = .{ .session_search = .{ .store = store } };
                    try self.parseSessionSearch(&out.session_search.request, &members);
                },
                .activity_search => {
                    out.* = .{ .activity_search = .{ .store = store } };
                    try self.parseActivitySearch(&out.activity_search, &members);
                },
                .activity_page => {
                    out.* = .{ .activity_page = .{ .store = store } };
                    try self.parseActivityPage(&out.activity_page, &members);
                },
                .activity_content => {
                    out.* = .{ .activity_content = .{ .store = store } };
                    try self.parseActivityContent(&out.activity_content, &members);
                },
                .public_parts => {
                    out.* = .{ .public_parts = .{ .store = store } };
                    try self.parsePublicParts(&out.public_parts, &members);
                },
                .public_part_content => {
                    out.* = .{ .public_part_content = .{ .store = store } };
                    try self.parsePublicPartContent(&out.public_part_content, &members);
                },
                .skill_suggestions => {
                    out.* = .{ .skill_suggestions = .{ .store = store } };
                    const Field = enum { session, workspace, prefix };
                    var seen: std.enums.EnumSet(Field) = .empty;
                    while (try self.nextCommandField(Field, &members, &seen)) |field| switch (field) {
                        .session => {
                            out.skill_suggestions.session = .{};
                            try self.readSmallString(&out.skill_suggestions.session.?);
                        },
                        .workspace => {
                            out.skill_suggestions.workspace = .{};
                            try self.readSmallString(&out.skill_suggestions.workspace.?);
                        },
                        .prefix => try self.readSmallString(&out.skill_suggestions.prefix),
                    };
                    if (seen.contains(.session) == seen.contains(.workspace) or !seen.contains(.prefix)) return error.MissingField;
                    if (out.skill_suggestions.session) |session| if (!validSessionId(session.slice())) return error.InvalidSession;
                    if (out.skill_suggestions.workspace) |workspace| if (workspace.len == 0) return error.InvalidWorkspace;
                },
            }
            if (!self.source.atEnd()) {
                return error.TrailingInput;
            }
        }

        const Header = struct { kind: Kind, store: Bounded(max_store_bytes) };

        fn scanHeader(self: *Parser) !Header {
            const Field = enum { version, kind, store, text, value, parts, configuration, command };
            try self.expectByte('{');
            var members: Members = .{};
            var seen: std.enums.EnumSet(Field) = .empty;
            var kind: ?Kind = null;
            var store: Bounded(max_store_bytes) = .{};
            var key: Bounded(32) = .{};
            while (try members.next(self, &key)) {
                const field = std.meta.stringToEnum(Field, key.slice()) orelse {
                    try self.skipValue();
                    continue;
                };
                if (seen.contains(field)) return error.UnexpectedField;
                seen.insert(field);
                switch (field) {
                    .version => {
                        var version: Bounded(8) = .{};
                        try self.readSmallString(&version);
                        if (!version.eql(wire_version)) return error.WrongWireVersion;
                    },
                    .kind => {
                        var text: Bounded(32) = .{};
                        try self.readSmallString(&text);
                        const named = std.meta.stringToEnum(Kind, text.slice()) orelse return error.UnknownCommand;
                        if (self.expected_kind) |expected| {
                            if (named != expected) return error.RouteKindMismatch;
                        }
                        kind = named;
                    },
                    .store => try self.readSmallString(&store),
                    .command => try self.skipNestedValue(max_json_depth),
                    .text => {
                        if (kind) |named| if (named != .message) return error.UnexpectedField;
                        try self.scanContentEnvelope(true);
                    },
                    .value => {
                        if (self.expected_kind) |expected| if (!carriesValue(expected)) return error.UnexpectedField;
                        if (kind) |named| if (!carriesValue(named)) return error.UnexpectedField;
                        var counted: ContentField = .{};
                        try self.readContentString(&counted);
                    },
                    .parts => {
                        if (kind) |named| if (named != .message) return error.UnexpectedField;
                        try self.scanParts();
                    },
                    .configuration => {
                        if (kind) |named| if (named != .configure and named != .message) return error.UnexpectedField;
                        try self.scanConfiguration();
                    },
                }
            }
            if (!seen.contains(.version) or !seen.contains(.store)) return error.MissingField;
            const selected = kind orelse return error.MissingField;
            if (seen.contains(.value) and !carriesValue(selected)) return error.UnexpectedField;
            return .{ .kind = selected, .store = store };
        }

        fn scanParts(self: *Parser) !void {
            const Field = enum { type, mime, text, data };
            try self.expectByte('[');
            const start = self.source.start;
            std.debug.assert(self.part_ordinal == 0);
            if (self.parts_progress) |progress| if (progress.*) |saved| {
                std.debug.assert(saved.start == start and saved.end <= self.source.input.len and saved.count <= self.part_finished);
                self.source.start = saved.end;
                self.part_ordinal = saved.count;
            };
            if (try self.consumeIf(']')) {
                if (self.part_ordinal == 0) return error.InvalidMessage;
                return;
            }
            if (self.part_ordinal != 0) try self.expectByte(',');
            while (true) {
                if (self.part_ordinal >= @import("input_parts.zig").max_parts) return error.TooManyInputParts;
                const ordinal = self.part_ordinal;
                self.part_ordinal += 1;
                try self.expectByte('{');
                var members: Members = .{};
                var seen: std.enums.EnumSet(Field) = .empty;
                var kind: Bounded(8) = .{};
                var mime: Bounded(16) = .{};
                while (try self.nextField(Field, &members, &seen)) |field| switch (field) {
                    .type => try self.readSmallString(&kind),
                    .mime => try self.readSmallString(&mime),
                    .text, .data => {
                        self.part_image = field == .data;
                        if (ordinal >= self.part_started) return error.NeedPartStart;
                        try self.expectByte('"');
                        if (try self.source.readByte() != '"') return error.InvalidJsonShape;
                    },
                };
                if (!seen.contains(.type)) return error.MissingField;
                self.part_image = kind.eql("image");
                if (kind.eql("text")) {
                    if (!seen.contains(.text) or seen.contains(.data) or seen.contains(.mime)) return error.InvalidMessage;
                    self.part_format = null;
                } else if (self.part_image) {
                    if (!seen.contains(.data) or seen.contains(.text) or !seen.contains(.mime)) return error.InvalidMessage;
                    self.part_format = @import("input_media.zig").Format.fromApiMime(mime.slice()) orelse return error.UnsupportedImage;
                } else return error.InvalidMessage;
                if (ordinal >= self.part_finished) return error.NeedPartEnd;
                if (self.parts_progress) |progress| progress.* = .{ .start = start, .end = self.source.start, .count = self.part_ordinal };
                if (try self.consumeIf(']')) break;
                try self.expectByte(',');
            }
        }

        fn scanConfiguration(self: *Parser) !void {
            try self.expectByte('{');
            var members: Members = .{};
            var seen = std.enums.EnumSet(std.meta.FieldEnum(Configuration)).empty;
            var key: Bounded(32) = .{};
            while (try members.next(self, &key)) {
                const field = try specField(&key, &seen);
                switch (field) {
                    .preferences => try self.skipValue(),
                    inline else => |tag| {
                        const entry = session_settings.spec_entries[@backingInt(tag)];
                        if (entry.kind == .content or entry.kind == .app_tools) {
                            const document = entry.json_object or entry.kind == .app_tools;
                            const array = entry.kind == .app_tools;
                            self.skipWhitespace() catch |err| return if (err == error.NeedInput and self.content_ordinal >= self.captured.len) (if (array) error.NeedArray else if (document) error.NeedSchema else error.NeedContent) else err;
                            if (!try self.readNull()) {
                                if (self.content_ordinal == max_request_contents) return error.UnexpectedField;
                                var counted: ContentField = .{};
                                if (array) try self.readSchema(&counted, true) else if (document) try self.readSchema(&counted, false) else try self.readContentString(&counted);
                            }
                        } else try self.skipValue();
                    },
                }
            }
        }

        fn scanContentEnvelope(self: *Parser, content: bool) !void {
            try self.expectByte('{');
            var members: Members = .{};
            var value = false;
            var key: Bounded(32) = .{};
            while (try members.next(self, &key)) {
                if (!key.eql("value")) {
                    try self.skipValue();
                    continue;
                }
                if (value) return error.UnexpectedField;
                if (!content) return error.InvalidFieldState;
                value = true;
                if (self.content_ordinal == max_request_contents) return error.UnexpectedField;
                var counted: ContentField = .{};
                try self.readContentString(&counted);
            }
        }

        const Members = struct {
            started: bool = false,

            fn next(self: *Members, parser: *Parser, key: *Bounded(32)) !bool {
                if (try parser.consumeIf('}')) return false;
                if (self.started) try parser.expectByte(',');
                self.started = true;
                key.* = .{};
                parser.readSmallString(key) catch |err| return switch (err) {
                    error.ValueTooLong => error.UnexpectedField,
                    else => err,
                };
                try parser.expectByte(':');
                return true;
            }
        };

        fn nextField(self: *Parser, comptime Field: type, members: *Members, seen: *std.enums.EnumSet(Field)) !?Field {
            var key: Bounded(32) = .{};
            if (!try members.next(self, &key)) return null;
            return try fieldOf(Field, &key, seen);
        }

        fn nextCommandField(self: *Parser, comptime Field: type, members: *Members, seen: *std.enums.EnumSet(Field)) !?Field {
            var key: Bounded(32) = .{};
            while (try members.next(self, &key)) {
                if (isHeader(&key)) {
                    try self.skipValue();
                    continue;
                }
                return try fieldOf(Field, &key, seen);
            }
            return null;
        }

        fn endCommand(self: *Parser, members: *Members) !void {
            var key: Bounded(32) = .{};
            while (try members.next(self, &key)) {
                if (!isHeader(&key)) return error.UnexpectedField;
                try self.skipValue();
            }
        }

        fn isHeader(key: *const Bounded(32)) bool {
            return key.eql("version") or key.eql("kind") or key.eql("store");
        }

        fn fieldOf(comptime Field: type, key: *const Bounded(32), seen: *std.enums.EnumSet(Field)) !Field {
            const field = std.meta.stringToEnum(Field, key.slice()) orelse return error.UnexpectedField;
            if (seen.contains(field)) return error.UnexpectedField;
            seen.insert(field);
            return field;
        }

        fn require(comptime Field: type, seen: std.enums.EnumSet(Field), required: []const Field) !void {
            for (required) |field| if (!seen.contains(field)) return error.MissingField;
        }

        fn parseHostStop(self: *Parser, out: *@FieldType(Request, "host_stop"), members: *Members) !void {
            const Field = enum { drain_seconds };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .drain_seconds => {
                    const seconds = std.math.cast(u32, try self.readCanonicalU64()) orelse return error.InvalidDrainSeconds;
                    _ = @import("host_drain.zig").Bound.seconds(seconds) catch |err| return err;
                    out.drain_seconds = seconds;
                },
            };
        }

        fn parseModelList(self: *Parser, out: *@FieldType(Request, "model_list"), members: *Members) !void {
            const Field = enum { mode, connection, model, instance, generation };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .mode => {
                    var value: Bounded(16) = .{};
                    try self.readSmallString(&value);
                    out.mode = std.meta.stringToEnum(@FieldType(@FieldType(Request, "model_list"), "mode"), value.slice()) orelse return error.UnexpectedField;
                },
                .connection => {
                    var value: Bounded(@import("connection.zig").max_name_bytes) = .{};
                    try self.readSmallString(&value);
                    out.connection = @import("connection.zig").Name.parse(value.slice()) orelse return error.InvalidIdentity;
                },
                .model => {
                    var value: Bounded(max_model_bytes) = .{};
                    try self.readSmallString(&value);
                    if (!model_capability.validModelSyntax(value.slice())) return error.InvalidIdentity;
                    out.model = value;
                },
                .instance => {
                    var value: Bounded(32) = .{};
                    try self.readSmallString(&value);
                    out.instance = parseInstanceId(value.slice()) catch return error.InvalidIdentity;
                },
                .generation => out.generation = try self.readCanonicalU64(),
            };
            if ((out.mode == .resolve) != (out.model != null)) return error.InvalidIdentity;
            switch (out.mode) {
                .list, .snapshot => if (out.connection != null or out.instance != null or out.generation != null) return error.UnexpectedField,
                .refresh, .resolve => if (out.connection == null or out.instance != null or out.generation != null) return error.InvalidIdentity,
                .observe => if (out.connection == null or out.instance == null or out.generation == null or out.generation.? == 0) return error.InvalidIdentity,
            }
        }

        fn parseToolsReload(self: *Parser, out: *@FieldType(Request, "tools_reload"), members: *Members) !void {
            const Field = enum { server };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .server => {
                    var name: Bounded(@import("tool_record.zig").max_server_bytes) = .{};
                    try self.readSmallString(&name);
                    out.server = name;
                },
            };
        }

        fn parseHostPause(self: *Parser, out: *@FieldType(Request, "host_pause"), members: *Members) !void {
            const Field = enum { paused };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .paused => out.paused = try self.readBoolean(),
            };
            try require(Field, seen, &.{.paused});
        }

        fn readSessionToken(self: *Parser) !?change_ring.SessionToken {
            if (try self.readNull()) return null;
            var token: Bounded(change_ring.SessionToken.max_bytes) = .{};
            self.readSmallString(&token) catch return error.InvalidSince;
            return change_ring.SessionToken.parse(token.slice()) catch return error.InvalidSince;
        }

        fn parseObserveCommand(self: *Parser, out: *ObserveCommand, members: *Members) !void {
            const Field = enum { key, since };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readSmallString(&out.key),
                .since => out.since = try self.readSessionToken(),
            };
            try require(Field, seen, &.{.key});
        }

        fn parseKeyOnly(self: *Parser, key: *Bounded(max_key_bytes), members: *Members) !void {
            const Field = enum { key };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readSmallString(key),
            };
            try require(Field, seen, &.{.key});
        }

        fn parseConfigure(self: *Parser, out: *ConfigureCommand, members: *Members) !void {
            const Field = CommandField(.configure);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .configuration => try self.parseConfiguration(&out.configuration),
                .preset => {
                    out.preset = .{};
                    try self.readSmallString(&out.preset.?);
                },
                .require_model => out.require_model = try self.readBoolean(),
                .reload_skills => out.reload_skills = try self.readBoolean(),
            };
            try require(Field, seen, &.{ .key, .session, .configuration });
        }

        fn specField(key: *const Bounded(32), seen: *std.enums.EnumSet(std.meta.FieldEnum(Configuration))) !std.meta.FieldEnum(Configuration) {
            inline for (session_settings.spec_entries, 0..) |entry, index| {
                if (key.eql(entry.spec)) {
                    const field: std.meta.FieldEnum(Configuration) = @fromBackingInt(@intCast(index));
                    if (seen.contains(field)) return error.UnexpectedField;
                    seen.insert(field);
                    return field;
                }
            }
            if (key.eql("preferences")) {
                if (seen.contains(.preferences)) return error.UnexpectedField;
                seen.insert(.preferences);
                return .preferences;
            }
            return error.UnexpectedField;
        }

        pub fn parseConfiguration(self: *Parser, out: *Configuration) !void {
            try self.expectByte('{');
            var members: Members = .{};
            var seen = std.enums.EnumSet(std.meta.FieldEnum(Configuration)).empty;
            while (try members.next(self, &self.spec_field)) {
                const field = try specField(&self.spec_field, &seen);
                switch (field) {
                    .preferences => {
                        out.preferences = .{};
                        try self.parsePreferences(&out.preferences.?);
                    },
                    inline else => |tag| {
                        const entry = session_settings.spec_entries[@backingInt(tag)];
                        const name = entry.field;
                        const value = &@field(out, name);
                        if (try self.readNull()) {
                            if (!entry.nullable) return error.InvalidFieldState;
                            value.state = .explicit_null;
                            continue;
                        }
                        value.state = .value;
                        switch (entry.kind) {
                            .text, .choice => try self.readSmallString(&value.value),
                            .content => if (entry.json_object) try self.readSchema(value, false) else try self.readContentString(value),
                            .tools => try self.readToolList(value),
                            .decimal_policy => try self.readSpecDecimal(&value.value),
                            .app_tools => try self.readSchema(value, true),
                        }
                    },
                }
            }
        }

        fn parsePreferences(self: *Parser, out: *@import("command_input.zig").Preferences) !void {
            try self.expectByte('{');
            var members: Members = .{};
            const Field = enum { reasoning_effort, permission_mode };
            var seen = std.enums.EnumSet(Field).empty;
            while (try self.nextField(Field, &members, &seen)) |field| {
                const value = switch (field) {
                    .reasoning_effort => &out.reasoning_effort,
                    .permission_mode => &out.permission_mode,
                };
                value.state = .value;
                try self.readSmallString(&value.value);
            }
        }

        fn readSpecDecimal(self: *Parser, value: *Bounded(20)) !void {
            try self.skipWhitespace();
            value.len = 0;
            while (true) {
                const byte = try self.source.readByte();
                if (byte < '0' or byte > '9') {
                    self.source.start -= 1;
                    break;
                }
                if (value.len == value.bytes.len) return error.ValueTooLong;
                value.bytes[value.len] = byte;
                value.len += 1;
            }
            if (value.len == 0 or (value.len > 1 and value.bytes[0] == '0')) return error.InvalidJsonShape;
        }

        fn readToolList(self: *Parser, tools: *ToolsField) !void {
            try self.expectByte('[');
            tools.count = 0;
            tools.names.len = 0;
            if (!try self.consumeIf(']')) while (true) {
                var name: Bounded(max_tool_name_bytes) = .{};
                self.readSmallString(&name) catch |err| return if (err == error.ValueTooLong) error.InvalidToolName else err;
                try tools.insert(name.slice());
                if (try self.consumeIf(']')) break;
                try self.expectByte(',');
            };
        }

        fn parseMessage(self: *Parser, out: *MessageCommand, members: *Members) !void {
            const Field = CommandField(.message);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .configuration => {
                    out.configuration = .{ .workspace = .{ .value = .{ .len = 0 } } };
                    try self.parseConfiguration(&out.configuration.?);
                },
                .text => try self.readContent(&out.text, false, true),
                .parts => try self.scanParts(),
                .require_model => out.require_model = try self.readBoolean(),
            };
            try require(Field, seen, &.{ .key, .session });
            if (seen.contains(.text) == seen.contains(.parts)) return error.InvalidMessage;
            if (out.session.len == 0 and out.configuration == null) return error.MissingField;
            if (out.session.len != 0 and out.configuration != null) return error.UnexpectedField;
            if (seen.contains(.text) and out.text.state != .value) return error.InvalidMessage;
        }

        fn parseSessionStop(self: *Parser, out: *SessionStopCommand, members: *Members) !void {
            const Field = CommandField(.session_stop);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
            };
            try require(Field, seen, &.{ .key, .session });
        }

        fn parseSessionArchive(self: *Parser, out: *SessionArchiveCommand, members: *Members) !void {
            const Field = CommandField(.session_archive);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .archived => out.archived = try self.readBoolean(),
            };
            try require(Field, seen, &.{ .key, .session });
        }

        fn parseSessionPin(self: *Parser, out: *SessionPinCommand, members: *Members) !void {
            const Field = CommandField(.session_pin);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .pinned => out.pinned = try self.readBoolean(),
            };
            try require(Field, seen, &.{ .key, .session, .pinned });
        }
        fn parseSessionRetry(self: *Parser, out: *SessionRetryCommand, members: *Members) !void {
            const Field = CommandField(.session_retry);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .retry_offer => out.retry_offer = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .key, .session, .retry_offer });
            if (out.retry_offer == 0) return error.InvalidIdentity;
        }

        fn parseModelInterruption(self: *Parser, out: *ModelInterruptionCommand, members: *Members) !void {
            const Field = CommandField(.model_interruption);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .target => {
                    const Target = enum { session, turn, operation };
                    try self.expectByte('{');
                    var target_members: Members = .{};
                    var target_seen: std.enums.EnumSet(Target) = .empty;
                    while (try self.nextField(Target, &target_members, &target_seen)) |member| switch (member) {
                        .session => try self.readSmallString(&out.session),
                        .turn => out.turn_id = try self.readCanonicalU64(),
                        .operation => out.operation_id = try self.readCanonicalU64(),
                    };
                    try require(Target, target_seen, &.{ .session, .turn, .operation });
                },
            };
            try require(Field, seen, &.{ .key, .target });
        }

        fn parsePermissionDecision(self: *Parser, out: *PermissionDecisionCommand, members: *Members) !void {
            const Field = CommandField(.permission_decision);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .action => out.action_id = try self.readCanonicalU64(),
                .decision => {
                    var decision: Bounded(16) = .{};
                    try self.readSmallString(&decision);
                    out.decision = if (decision.eql("deny"))
                        .deny
                    else if (decision.eql("allow_once"))
                        .allow_once
                    else
                        return error.UnsupportedPermissionDecision;
                },
            };
            try require(Field, seen, &.{ .key, .session, .action, .decision });
        }

        fn parseActionBackground(self: *Parser, out: *command_input.ActionBackgroundCommand, members: *Members) !void {
            const Field = CommandField(.action_background);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .action => out.action_id = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .key, .session, .action });
        }

        fn parseActionStop(self: *Parser, out: *command_input.ActionStopCommand, members: *Members) !void {
            const Field = CommandField(.action_stop);
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .key => try self.readCommandKey(&out.key),
                .session => try self.readSmallString(&out.session),
                .action => out.action_id = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .key, .session, .action });
        }

        fn parseActionPublish(self: *Parser, out: anytype, members: *Members) !void {
            const Field = enum { handle, key, value };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .handle => try self.readSmallString(&out.handle),
                .key => try self.readSmallString(&out.key),
                .value => {
                    try self.readContentString(&out.text);
                    out.text.state = .value;
                },
            };
            try require(Field, seen, &.{ .handle, .key, .value });
            if (out.key.len == 0) return error.InvalidKey;
        }

        fn parseAppCallClaim(self: *Parser, out: *AppCallClaim, members: *Members) !void {
            const Field = enum { lane, line, claim, served };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .lane => try self.readSmallString(&out.lane),
                .line => out.line = try self.readCanonicalU64(),
                .claim => out.claim = try self.readCanonicalU64(),
                .served => {
                    try self.expectByte('[');
                    out.served_len = 0;
                    if (!try self.consumeIf(']')) while (true) {
                        if (out.served_len == max_app_call_served) return error.InvalidJsonShape;
                        const tool = &out.served[out.served_len];
                        tool.name = .{};
                        const Member = enum { name, digest };
                        var fields: Members = .{};
                        var found: std.enums.EnumSet(Member) = .empty;
                        try self.expectByte('{');
                        while (try self.nextField(Member, &fields, &found)) |member| switch (member) {
                            .name => try self.readSmallString(&tool.name),
                            .digest => {
                                var hex: Bounded(64) = .{};
                                try self.readSmallString(&hex);
                                if (hex.len != 64) return error.InvalidJsonShape;
                                _ = std.fmt.hexToBytes(&tool.digest, hex.slice()) catch return error.InvalidJsonShape;
                            },
                        };
                        try require(Member, found, &.{ .name, .digest });
                        if (!tool_name.valid(tool.name.slice())) return error.InvalidToolName;
                        out.served_len += 1;
                        if (try self.consumeIf(']')) break;
                        try self.expectByte(',');
                    };
                },
            };
            try require(Field, seen, &.{ .lane, .line, .claim, .served });
            if (out.served_len == 0) return error.InvalidJsonShape;
            if (!validSessionId(out.lane.slice())) return error.InvalidSession;
        }

        fn parseAppCallResult(self: *Parser, out: anytype, members: *Members) !void {
            const Field = enum { handle, outcome, value };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .handle => try self.readSmallString(&out.handle),
                .outcome => {
                    var text: Bounded(16) = .{};
                    try self.readSmallString(&text);
                    out.outcome = std.meta.stringToEnum(AppCallOutcome, text.slice()) orelse return error.InvalidJsonShape;
                },
                .value => {
                    try self.readContentString(&out.text);
                    out.text.state = .value;
                },
            };
            try require(Field, seen, &.{ .handle, .outcome, .value });
            if (out.handle.len != 32) return error.InvalidJsonShape;
            if (out.text.length == 0) return error.InvalidJsonShape;
        }

        fn parseHistoryImportBegin(self: *Parser, out: anytype, members: *Members) !void {
            const Field = enum { session, source, transcript_version };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .source => {
                    const Member = enum { system, version, id };
                    try self.expectByte('{');
                    var source_members: Members = .{};
                    var source_seen: std.enums.EnumSet(Member) = .empty;
                    while (try self.nextField(Member, &source_members, &source_seen)) |member| switch (member) {
                        .system => try self.readSmallString(&out.source.system),
                        .version => try self.readSmallString(&out.source.version),
                        .id => try self.readSmallString(&out.source.id),
                    };
                    try require(Member, source_seen, &.{ .system, .version, .id });
                },
                .transcript_version => out.transcript_version = std.math.cast(u32, try self.readCanonicalU64()) orelse return error.InvalidJsonShape,
            };
            try require(Field, seen, &.{ .session, .source, .transcript_version });
            if (!validSessionId(out.session.slice())) return error.InvalidSession;
        }

        fn parseHistoryImportItem(self: *Parser, out: anytype, members: *Members) !void {
            const Field = enum { session, import_id, ordinal, value };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .import_id => out.import_id = try self.readCanonicalU64(),
                .ordinal => out.ordinal = try self.readCanonicalU64(),
                .value => {
                    try self.readContentString(&out.item);
                    out.item.state = .value;
                },
            };
            try require(Field, seen, &.{ .session, .import_id, .ordinal, .value });
            if (!validSessionId(out.session.slice())) return error.InvalidSession;
            if (out.item.length == 0) return error.InvalidJsonShape;
        }

        fn parseHistoryImportSeal(self: *Parser, out: anytype, members: *Members) !void {
            const Field = enum { import_id, item_count };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .import_id => out.import_id = try self.readCanonicalU64(),
                .item_count => out.item_count = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .import_id, .item_count });
        }

        fn parsePublicParts(self: *Parser, out: *PublicParts, members: *Members) !void {
            const Field = enum { session, owner };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .owner => out.owner = try self.readOwner(),
            };
            try require(Field, seen, &.{ .session, .owner });
        }

        fn parsePublicPartContent(self: *Parser, out: *PublicPartContent, members: *Members) !void {
            const Field = enum { session, owner, part, start, stream };
            var seen: std.enums.EnumSet(Field) = .empty;
            var part: u64 = 0;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .owner => out.owner = try self.readOwner(),
                .part => part = try self.readCanonicalU64(),
                .start => out.start = try self.readCanonicalU64(),
                .stream => {
                    for ("true") |byte| try self.expectByte(byte);
                    out.stream = true;
                },
            };
            try require(Field, seen, &.{ .session, .owner, .part, .start });
            if (part >= @import("input_parts.zig").max_parts or (out.stream and out.start != 0)) return error.InvalidCursor;
            out.part = @intCast(part);
        }

        fn readOwner(self: *Parser) !content_value.Owner {
            try self.expectByte('{');
            var members: Members = .{};
            var key: Bounded(32) = .{};
            if (!try members.next(self, &key)) return error.MissingField;
            const kind = std.meta.stringToEnum(content_value.Owner.Kind, key.slice()) orelse return error.InvalidTarget;
            const id = try self.readCanonicalU64();
            if (try members.next(self, &key)) return error.UnexpectedField;
            if (id == 0 or id > std.math.maxInt(i64)) return error.InvalidTarget;
            return .of(kind, id);
        }

        fn parseReadAction(self: *Parser, out: *@import("action_read.zig").Request, members: *Members) !void {
            const Field = enum { session, action, offset, after };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .action => out.action_id = try self.readCanonicalU64(),
                .offset => out.offset = try self.readCanonicalU64(),
                .after => out.after = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .session, .action });
        }

        fn parseReadActionArguments(self: *Parser, out: *ReadActionArguments, members: *Members) !void {
            const Field = enum { session, action };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .action => out.action_id = try self.readCanonicalU64(),
            };
            try require(Field, seen, &.{ .session, .action });
        }

        fn readCanonicalU64(self: *Parser) !u64 {
            try self.expectByte('"');
            var digits: [20]u8 = undefined;
            var used: usize = 0;
            while (true) {
                const byte = try self.source.readByte();
                if (byte == '"') break;
                if (byte < '0' or byte > '9' or used == digits.len) return error.InvalidIdentity;
                digits[used] = byte;
                used += 1;
            }
            if (used == 0 or (used > 1 and digits[0] == '0')) return error.InvalidIdentity;
            return std.fmt.parseInt(u64, digits[0..used], 10) catch error.InvalidIdentity;
        }

        fn parseInspect(self: *Parser, out: *InspectSession, members: *Members) !void {
            const Field = enum { session, profile, failed_response, operation, attempt, since };
            var seen: std.enums.EnumSet(Field) = .empty;
            var part: ?FailedResponsePart = null;
            var operation: u64 = 0;
            var attempt: u64 = 0;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .profile => {
                    var profile: Bounded(16) = .{};
                    try self.readSmallString(&profile);
                    out.profile = if (profile.eql("full")) .full else return error.UnknownReportProfile;
                },
                .failed_response => {
                    var text: Bounded(16) = .{};
                    try self.readSmallString(&text);
                    part = std.meta.stringToEnum(FailedResponsePart, text.slice()) orelse return error.InvalidTarget;
                },
                .operation => operation = try self.readCanonicalU64(),
                .attempt => attempt = try self.readCanonicalU64(),
                .since => out.since = try self.readSessionToken(),
            };
            try require(Field, seen, &.{.session});
            if (seen.contains(.since) and (seen.contains(.profile) or seen.contains(.failed_response))) return error.UnexpectedField;
            const selected = part orelse {
                if (seen.contains(.operation) or seen.contains(.attempt)) return error.UnexpectedField;
                return;
            };
            if (seen.contains(.profile)) return error.UnexpectedField;
            try require(Field, seen, &.{ .operation, .attempt });
            if (operation == 0 or operation > std.math.maxInt(i64) or attempt == 0 or attempt > std.math.maxInt(i64)) return error.InvalidTarget;
            out.failed_response = .{ .operation = operation, .attempt = attempt, .part = selected };
        }

        fn parseListSessions(self: *Parser, out: *ListSessions, members: *Members) !void {
            const Field = enum { workspace, archive, before, since, through, after_reference, window, limit };
            var seen: std.enums.EnumSet(Field) = .empty;
            var through: u64 = 0;
            var cursor: ?session_list.ArchivedCursor = null;
            var rows: u64 = 0;
            var reference: Bounded(session_id_bytes) = .{};
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .workspace => if (!try self.readNull()) {
                    out.workspace = .{ .len = 0 };
                    try self.readSmallString(&out.workspace.?);
                },
                .archive => {
                    var archive: Bounded(16) = .{};
                    try self.readSmallString(&archive);
                    out.archive = std.meta.stringToEnum(SessionArchiveFilter, archive.slice()) orelse return error.InvalidArchiveFilter;
                },
                .before => out.before = try self.readCanonicalU64(),
                .since => {
                    var token: Bounded(SinceToken.max_bytes) = .{};
                    try self.readSmallString(&token);
                    out.since = SinceToken.parse(token.slice()) catch return error.InvalidCursor;
                },
                .through => through = try self.readCanonicalU64(),
                .after_reference => {
                    try self.readSmallString(&reference);
                    if (reference.len != session_id_bytes) return error.InvalidCursor;
                },
                .window => {
                    var text: Bounded(session_list.archived_cursor_text_bytes) = .{};
                    try self.readSmallString(&text);
                    cursor = session_list.parseArchivedCursor(text.slice()) catch return error.InvalidCursor;
                },
                .limit => rows = try self.readCanonicalU64(),
            };
            if (seen.contains(.window) != seen.contains(.limit)) return error.InvalidCursor;
            if (cursor) |at| out.window = .{ .cursor = at, .rows = std.math.cast(u8, rows) orelse return error.InvalidCursor };
            try require(Field, seen, &.{ .workspace, .before });
            if (seen.contains(.through) or seen.contains(.after_reference)) {
                if (!seen.contains(.through) or !seen.contains(.after_reference) or out.since == null) return error.InvalidCursor;
                out.changed = .{ .through = through, .after_reference = reference.bytes[0..session_id_bytes].* };
            }
            try out.validate();
        }

        fn parseDiagnostics(self: *Parser, store: []const u8, out: *@import("diagnostic_read.zig").Request, members: *Members) !void {
            const Field = enum { session, cursor, owner, id, occurrence };
            var seen: std.enums.EnumSet(Field) = .empty;
            var key: diagnostic_key.Key = undefined;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .cursor => if (!try self.readNull()) {
                    var token: diagnostic_key.Token = .{};
                    try self.readSmallString(&token);
                    out.selector = .{ .list = try diagnostic_key.decode(store, token.slice()) };
                },
                .owner => {
                    var owner: Bounded(32) = .{};
                    try self.readSmallString(&owner);
                    key.owner = std.meta.stringToEnum(diagnostic_key.Owner, owner.slice()) orelse return error.InvalidCursor;
                },
                .id => key.id = try self.readCanonicalU64(),
                .occurrence => key.occurrence = try self.readCanonicalU64(),
            };
            if (seen.contains(.cursor)) {
                try require(Field, seen, &.{ .session, .cursor });
                if (seen.count() != 2) return error.UnexpectedField;
            } else {
                try require(Field, seen, &.{ .session, .owner, .id, .occurrence });
                out.selector = .{ .one = try key.subjectOf() };
            }
            try out.validate();
        }

        fn parseSessionSearch(self: *Parser, out: *session_search.Request, members: *Members) !void {
            var fields: session_search.Arguments = .{};
            while (try self.nextCommandField(session_search.Arguments.Key, members, &fields.seen)) |field| switch (field) {
                .query => try self.readSmallString(&fields.start.query),
                .cursor => try self.readSmallString(&fields.cursor),
                .archive => {
                    var text: Bounded(16) = .{};
                    try self.readSmallString(&text);
                    fields.start.archive = std.meta.stringToEnum(session_search.Archive, text.slice()) orelse return error.InvalidQuery;
                },
                .limit => fields.setLimit(try self.readCanonicalU64()),
                .kinds => {
                    try self.expectByte('[');
                    fields.start.kinds = .empty;
                    if (!try self.consumeIf(']')) while (true) {
                        var name: Bounded(16) = .{};
                        try self.readSmallString(&name);
                        const kind = std.meta.stringToEnum(session_search.Kind, name.slice()) orelse return error.InvalidQuery;
                        if (fields.start.kinds.contains(kind)) return error.InvalidJsonShape;
                        fields.start.kinds.insert(kind);
                        if (try self.consumeIf(']')) break;
                        try self.expectByte(',');
                    };
                },
            };
            out.* = try fields.request();
        }

        fn parseActivityPage(self: *Parser, out: *ActivityPage, members: *Members) !void {
            const Field = enum { session, end, position, ordinal, direction, kinds, limit, view, since };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .since => out.since = try self.readSessionToken(),
                .end => if (!try self.readNull()) {
                    out.end = try self.readCanonicalU64();
                },
                .position => out.position = try self.readCanonicalU64(),
                .ordinal => if (!try self.readNull()) {
                    out.ordinal = try self.readCanonicalU64();
                },
                .view => {
                    var view: Bounded(8) = .{};
                    try self.readSmallString(&view);
                    out.view = std.meta.stringToEnum(ActivityPage.View, view.slice()) orelse return error.InvalidCursor;
                },
                .direction => {
                    var direction: Bounded(8) = .{};
                    try self.readSmallString(&direction);
                    out.direction = std.meta.stringToEnum(@FieldType(ActivityPage, "direction"), direction.slice()) orelse return error.InvalidCursor;
                },
                .kinds => {
                    try self.expectByte('[');
                    out.kinds = .empty;
                    var last: ?ActivityItem.Kind = null;
                    if (!try self.consumeIf(']')) while (true) {
                        var name: Bounded(32) = .{};
                        try self.readSmallString(&name);
                        const kind = std.meta.stringToEnum(ActivityItem.Kind, name.slice()) orelse return error.InvalidCursor;
                        if (last) |previous| if (@backingInt(kind) <= @backingInt(previous)) return error.InvalidJsonShape;
                        out.kinds.insert(kind);
                        last = kind;
                        if (try self.consumeIf(']')) break;
                        try self.expectByte(',');
                    };
                },
                .limit => out.limit = std.math.cast(u8, try self.readCanonicalU64()) orelse return error.InvalidCursor,
            };
            try require(Field, seen, &.{ .session, .end, .position, .ordinal, .direction, .kinds, .limit });
            try out.validate();
        }

        fn parseActivitySearch(self: *Parser, out: *ActivitySearch, members: *Members) !void {
            const Field = enum { session, query, before_position, before_ordinal, kinds, limit };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .query => try self.readSmallString(&out.query),
                .before_position => if (!try self.readNull()) {
                    out.before_position = try self.readCanonicalU64();
                },
                .before_ordinal => if (!try self.readNull()) {
                    out.before_ordinal = try self.readCanonicalU64();
                },
                .kinds => {
                    try self.expectByte('[');
                    out.kinds = .empty;
                    var last: ?ActivityItem.Kind = null;
                    if (!try self.consumeIf(']')) while (true) {
                        var name: Bounded(32) = .{};
                        try self.readSmallString(&name);
                        const kind = std.meta.stringToEnum(ActivityItem.Kind, name.slice()) orelse return error.InvalidCursor;
                        if (last) |previous| if (@backingInt(kind) <= @backingInt(previous)) return error.InvalidJsonShape;
                        out.kinds.insert(kind);
                        last = kind;
                        if (try self.consumeIf(']')) break;
                        try self.expectByte(',');
                    };
                },
                .limit => out.limit = std.math.cast(u8, try self.readCanonicalU64()) orelse return error.InvalidCursor,
            };
            try require(Field, seen, &.{ .session, .query });
            try out.validate();
        }

        fn parseActivityContent(self: *Parser, out: *ReadActivityContent, members: *Members) !void {
            const Field = enum { session, position, ordinal, field };
            var seen: std.enums.EnumSet(Field) = .empty;
            while (try self.nextCommandField(Field, members, &seen)) |field| switch (field) {
                .session => try self.readSmallString(&out.session),
                .position => out.position = try self.readCanonicalU64(),
                .ordinal => out.ordinal = try self.readCanonicalU64(),
                .field => out.field = std.math.cast(u8, try self.readCanonicalU64()) orelse return error.InvalidCursor,
            };
            try require(Field, seen, &.{ .session, .position, .ordinal });
            if (out.position == 0 or out.position > std.math.maxInt(i64) or out.ordinal > std.math.maxInt(i64)) return error.InvalidCursor;
        }

        const Envelope = enum { state, value };

        fn envelopeState(state: *const Bounded(16), seen: std.enums.EnumSet(Envelope), allow_null: bool) !FieldState {
            if (!seen.contains(.state)) return error.MissingField;
            const result: FieldState = if (state.eql("omitted"))
                .omitted
            else if (allow_null and state.eql("null"))
                .explicit_null
            else if (state.eql("value"))
                .value
            else
                return error.InvalidFieldState;
            if (seen.contains(.value) != (result == .value)) return error.InvalidFieldState;
            return result;
        }

        fn readContent(self: *Parser, field: *ContentField, allow_null: bool, allow_value: bool) !void {
            try self.expectByte('{');
            var members: Members = .{};
            var seen: std.enums.EnumSet(Envelope) = .empty;
            var state: Bounded(16) = .{};
            while (try self.nextField(Envelope, &members, &seen)) |member| switch (member) {
                .state => try self.readSmallString(&state),
                .value => {
                    if (!allow_value) return error.InvalidFieldState;
                    try self.readContentString(field);
                },
            };
            field.state = try envelopeState(&state, seen, allow_null);
        }

        fn readNull(self: *Parser) !bool {
            if (!try self.consumeIf('n')) return false;
            for ("ull") |expected| if (try self.source.readByte() != expected) return error.InvalidJsonShape;
            return true;
        }

        fn skipValue(self: *Parser) !void {
            try self.skipNestedValue(4);
        }

        fn skipNestedValue(self: *Parser, comptime limit: usize) !void {
            var closers: [limit]u8 = undefined;
            var depth: usize = 0;
            var discard: DiscardSink = .{};
            while (true) {
                try self.skipWhitespace();
                const first = try self.source.readByte();
                switch (first) {
                    '"' => {
                        self.source.start -= 1;
                        try self.readJsonString(&discard);
                    },
                    't', 'f', 'n' => {
                        const rest: []const u8 = switch (first) {
                            't' => "rue",
                            'f' => "alse",
                            else => "ull",
                        };
                        for (rest) |expected| if (try self.source.readByte() != expected) return error.InvalidJsonShape;
                    },
                    '{', '[' => {
                        const closer: u8 = if (first == '{') '}' else ']';
                        if (!try self.consumeIf(closer)) {
                            if (depth == closers.len) return error.InvalidJsonShape;
                            closers[depth] = closer;
                            depth += 1;
                            if (closer == '}') try self.skipKey(&discard);
                            continue;
                        }
                    },
                    '0'...'9' => {
                        self.source.start -= 1;
                        var digits: Bounded(20) = .{};
                        try self.readSpecDecimal(&digits);
                    },
                    else => return error.InvalidJsonShape,
                }
                while (depth > 0) {
                    if (try self.consumeIf(closers[depth - 1])) {
                        depth -= 1;
                        continue;
                    }
                    try self.expectByte(',');
                    if (closers[depth - 1] == '}') try self.skipKey(&discard);
                    break;
                }
                if (depth == 0) return;
            }
        }

        fn skipKey(self: *Parser, discard: *DiscardSink) !void {
            try self.readJsonString(discard);
            try self.expectByte(':');
        }

        fn readCommandKey(self: *Parser, key: *Bounded(max_key_bytes)) !void {
            try self.readSmallString(key);
            if (std.mem.startsWith(u8, key.slice(), reserved_key_prefix)) return error.ReservedCommandKey;
        }

        fn readSmallString(self: *Parser, destination: anytype) !void {
            var sink = SmallSink(@TypeOf(destination.*)){ .destination = destination };
            try self.readJsonString(&sink);
            if (!std.unicode.utf8ValidateSlice(destination.slice())) return error.InvalidUtf8;
        }

        fn readSchema(self: *Parser, field: *ContentField, comptime array: bool) !void {
            self.content_ordinal += 1;
            if (self.content_ordinal > self.captured.len) return if (array) error.NeedArray else error.NeedSchema;
            try self.expectByte('[');
            try self.expectByte(']');
            const original = self.captured[self.content_ordinal - 1];
            field.length = original.length;
            field.digest = original.digest;
            field.capture = self.content_ordinal;
            field.borrowed = original.borrowed;
        }

        fn readContentString(self: *Parser, field: *ContentField) !void {
            self.content_ordinal += 1;
            if (self.content_ordinal > self.captured.len) return error.NeedContent;
            try self.expectByte('"');
            if (try self.source.readByte() != '"') return error.InvalidJsonShape;
            const original = self.captured[self.content_ordinal - 1];
            field.length = original.length;
            field.digest = original.digest;
            field.capture = self.content_ordinal;
            field.borrowed = original.borrowed;
        }

        fn readJsonString(self: *Parser, sink: anytype) !void {
            try self.expectByte('"');
            var decoder = StringDecoder{};
            while (!try decoder.feed(try self.source.readByte(), sink)) {}
        }

        fn expectByte(self: *Parser, expected: u8) !void {
            try self.skipWhitespace();
            if (try self.source.readByte() != expected) return error.InvalidJsonShape;
        }

        fn readBoolean(self: *Parser) !bool {
            try self.skipWhitespace();
            const first = try self.source.readByte();
            const rest: []const u8 = switch (first) {
                't' => "rue",
                'f' => "alse",
                else => return error.InvalidJsonShape,
            };
            for (rest) |expected| if (try self.source.readByte() != expected) return error.InvalidJsonShape;
            return first == 't';
        }

        fn consumeIf(self: *Parser, expected: u8) !bool {
            try self.skipWhitespace();
            const byte = try self.source.readByte();
            if (byte == expected) return true;
            self.source.start -= 1;
            return false;
        }

        fn skipWhitespace(self: *Parser) !void {
            while (true) {
                const byte = try self.source.readByte();
                switch (byte) {
                    ' ', '\t', '\r', '\n' => {},
                    else => {
                        self.source.start -= 1;
                        return;
                    },
                }
            }
        }
    };
}

pub fn missingCreatingSetting(configuration: anytype) ?[]const u8 {
    inline for (session_settings.entries) |entry| {
        const name = entry.field;
        switch (entry.create) {
            .optional => {},
            .must_value => if (@field(configuration, name).state != .value) return entry.spec,
        }
    }
    return null;
}

pub fn parseAgentSpec(comptime Custody: type, arena: std.mem.Allocator, spec: std.json.ObjectMap, configuration: *Requests(Custody).Configuration) error{OutOfMemory}!?[]const u8 {
    const ContentField = Requests(Custody).ContentField;
    var captured: [spec_content_count]ContentField = @splat(.{});
    var content_count: usize = 0;
    var metadata: std.json.ObjectMap = .empty;
    var fields = spec.iterator();
    while (fields.next()) |field| {
        var value = field.value_ptr.*;
        inline for (session_settings.entries) |entry| {
            if (entry.kind == .content and std.mem.eql(u8, entry.spec, field.key_ptr.*)) {
                if (entry.json_object and value != .object and value != .null)
                    return try std.fmt.allocPrint(arena, "spec.{s} must be a JSON object or null", .{entry.spec});
                const content: ?[]const u8 = if (entry.json_object and value == .object)
                    try std.json.Stringify.valueAlloc(arena, value, .{})
                else if (!entry.json_object and value == .string)
                    value.string
                else
                    null;
                if (content) |bytes| {
                    if (!std.unicode.utf8ValidateSlice(bytes)) return try std.fmt.allocPrint(arena, "spec.{s} must be UTF-8 text", .{entry.spec});
                    captured[content_count] = .{ .state = .value, .borrowed = bytes.ptr, .length = bytes.len, .digest = contentDigest(bytes) };
                    content_count += 1;
                    value = if (entry.json_object) .{ .array = std.json.Array.init(arena) } else .{ .string = "" };
                }
            }
        }
        try metadata.put(arena, field.key_ptr.*, value);
    }
    const bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = metadata }, .{});
    var source: MetadataSource = .{ .input = bytes };
    var parser: Requests(Custody).Parser = .{ .source = &source, .captured = captured[0..content_count] };
    configuration.* = .{ .workspace = .{ .value = .{ .len = 0 } } };
    parser.parseConfiguration(configuration) catch |err| {
        if (parser.spec_field.eql("tools") or parser.spec_field.eql("loadedTools"))
            return try std.fmt.allocPrint(arena, "spec.{s} must be a list of distinct tool names", .{parser.spec_field.slice()});
        return try std.fmt.allocPrint(arena, "spec.{s}: invalid agent spec ({s})", .{ parser.spec_field.slice(), @errorName(err) });
    };
    std.debug.assert(source.atEnd());
    return null;
}

pub const Utf8State = @import("utf8_validation.zig").State;

pub const StringDecoder = struct {
    state: enum { plain, escape, hex, surrogate_slash, surrogate_u } = .plain,
    digits: u3 = 0,
    value: u16 = 0,
    high_surrogate: ?u16 = null,

    pub fn feed(self: *StringDecoder, byte: u8, sink: anytype) !bool {
        switch (self.state) {
            .plain => switch (byte) {
                '"' => {
                    try sink.endString();
                    return true;
                },
                0...0x1f => return error.InvalidJsonString,
                '\\' => self.state = .escape,
                else => try sink.write(&.{byte}),
            },
            .escape => {
                self.state = .plain;
                switch (byte) {
                    '"', '\\', '/' => try sink.write(&.{byte}),
                    'b' => try sink.write("\x08"),
                    'f' => try sink.write("\x0c"),
                    'n' => try sink.write("\n"),
                    'r' => try sink.write("\r"),
                    't' => try sink.write("\t"),
                    'u' => {
                        self.state = .hex;
                        self.digits = 0;
                        self.value = 0;
                    },
                    else => return error.InvalidJsonEscape,
                }
            },
            .hex => {
                const digit: u16 = std.fmt.charToDigit(byte, 16) catch return error.InvalidUnicodeEscape;
                self.value = self.value * 16 + digit;
                self.digits += 1;
                if (self.digits != 4) return false;
                const codepoint: u21 = if (self.high_surrogate) |high| blk: {
                    if (self.value < 0xdc00 or self.value > 0xdfff) return error.InvalidUnicodeEscape;
                    self.high_surrogate = null;
                    break :blk @intCast(0x10000 + ((@as(u32, high) - 0xd800) << 10) + (@as(u32, self.value) - 0xdc00));
                } else blk: {
                    if (self.value >= 0xd800 and self.value <= 0xdbff) {
                        self.high_surrogate = self.value;
                        self.state = .surrogate_slash;
                        return false;
                    }
                    if (self.value >= 0xdc00 and self.value <= 0xdfff) return error.InvalidUnicodeEscape;
                    break :blk self.value;
                };
                var encoded: [4]u8 = undefined;
                const length = try std.unicode.utf8Encode(codepoint, &encoded);
                try sink.write(encoded[0..length]);
                self.state = .plain;
            },
            .surrogate_slash => {
                if (byte != '\\') return error.InvalidUnicodeEscape;
                self.state = .surrogate_u;
            },
            .surrogate_u => {
                if (byte != 'u') return error.InvalidUnicodeEscape;
                self.state = .hex;
                self.value = 0;
                self.digits = 0;
            },
        }
        return false;
    }
};

const DiscardSink = struct {
    fn write(_: *DiscardSink, _: []const u8) !void {}
    fn endString(_: *DiscardSink) !void {}
};

fn SmallSink(comptime T: type) type {
    return struct {
        destination: *T,

        fn write(self: *@This(), bytes: []const u8) !void {
            if (self.destination.len + bytes.len > self.destination.bytes.len) return error.ValueTooLong;
            @memcpy(self.destination.bytes[self.destination.len..][0..bytes.len], bytes);
            self.destination.len += bytes.len;
        }

        fn endString(_: *@This()) !void {}
    };
}

pub fn maximumJsonStringBytes(input_bytes: usize) usize {
    return 2 + 6 * input_bytes;
}

pub const Hole = union(enum) {
    boolean,
    decimal,
    optional_id,
    tag: type,
    optional_tag: type,
    tag_set: type,
    string: usize,
    optional_string: usize,
    text: usize,
    hex: usize,
    json: type,
    optional_json: type,

    pub fn maxBytes(comptime hole: Hole) usize {
        return switch (hole) {
            .boolean => "false".len,
            .decimal => std.fmt.count("{d}", .{std.math.maxInt(u64)}),
            .optional_id => @max("null".len, 2 + (comptime Hole.maxBytes(.decimal))),
            .tag => |T| maxTagBytes(T),
            .optional_tag => |T| @max("null".len, 2 + maxTagBytes(T)),
            .tag_set => |T| blk: {
                var bytes = "[]".len + std.meta.tags(T).len - 1;
                for (std.meta.tags(T)) |tag| bytes += 2 + @tagName(tag).len;
                break :blk bytes;
            },
            .string => |bytes| maximumJsonStringBytes(bytes),
            .optional_string => |bytes| @max("null".len, maximumJsonStringBytes(bytes)),
            .text => |bytes| bytes,
            .hex => |bytes| 2 * bytes,
            .json => |T| T.max_json_bytes,
            .optional_json => |T| @max("null".len, T.max_json_bytes),
        };
    }

    fn maxTagBytes(comptime T: type) usize {
        var bytes = 0;
        for (std.meta.tags(T)) |tag| bytes = @max(bytes, @tagName(tag).len);
        return bytes;
    }
};

pub fn shapeBytes(comptime shape: anytype) usize {
    comptime var bytes = 0;
    inline for (shape) |part| bytes += if (comptime isLiteral(part)) part.len else (comptime Hole.maxBytes(part));
    return bytes;
}

pub fn maxShapeBytes(comptime shapes: anytype) usize {
    comptime var bytes = 0;
    inline for (shapes) |shape| bytes = @max(bytes, comptime shapeBytes(shape));
    return bytes;
}

pub fn writeShape(out: *std.Io.Writer, comptime shape: anytype, args: anytype) !void {
    comptime var next = 0;
    inline for (shape) |part| {
        if (comptime isLiteral(part)) {
            try out.writeAll(part);
        } else {
            const argument = args[next];
            next += 1;
            switch (comptime @as(Hole, part)) {
                .boolean => try out.writeAll(if (@as(bool, argument)) "true" else "false"),
                .decimal => try out.print("{d}", .{@as(u64, argument)}),
                .optional_id => if (@as(?u64, argument)) |id| try out.print("\"{d}\"", .{id}) else try out.writeAll("null"),
                .tag => |T| try out.writeAll(@tagName(@as(T, argument))),
                .optional_tag => |T| if (@as(?T, argument)) |tag| try out.print("\"{s}\"", .{@tagName(tag)}) else try out.writeAll("null"),
                .tag_set => |T| {
                    try out.writeByte('[');
                    var first = true;
                    for (std.meta.tags(T)) |tag| if (@as(std.enums.EnumSet(T), argument).contains(tag)) {
                        if (!first) try out.writeByte(',');
                        first = false;
                        try out.print("\"{s}\"", .{@tagName(tag)});
                    };
                    try out.writeByte(']');
                },
                .string => |bytes| {
                    const value: []const u8 = argument;
                    std.debug.assert(value.len <= bytes);
                    try std.json.Stringify.encodeJsonString(value, .{}, out);
                },
                .optional_string => |bytes| if (@as(?[]const u8, argument)) |value| {
                    std.debug.assert(value.len <= bytes);
                    try std.json.Stringify.encodeJsonString(value, .{}, out);
                } else try out.writeAll("null"),
                .text => |bytes| {
                    const value: []const u8 = argument;
                    std.debug.assert(value.len <= bytes);
                    try out.writeAll(value);
                },
                .hex => |bytes| try out.writeAll(&std.fmt.bytesToHex(@as([bytes]u8, argument), .lower)),
                .json => |T| {
                    const value: *const T = if (@TypeOf(argument) == T) &argument else argument;
                    try value.writeJson(out);
                },
                .optional_json => |T| if (@as(?T, argument)) |value| try value.writeJson(out) else try out.writeAll("null"),
            }
        }
    }
    comptime if (next != args.len) @compileError("a JSON shape needs one argument per hole");
}

fn isLiteral(comptime part: anytype) bool {
    return @typeInfo(@TypeOf(part)) == .pointer;
}

const store_hole = Hole{ .string = max_store_bytes };
const key_hole = Hole{ .string = max_key_bytes };
const session_hole = Hole{ .string = max_session_bytes };

pub const session_stop_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_stop\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, "}" };
pub const session_archive_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_archive\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole };
    pub const archived = .{ ",\"archived\":", Hole.boolean };
    pub const tail = .{"}"};
    pub const all = head ++ archived ++ tail;
};
pub const session_retry_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_retry\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, ",\"retry_offer\":\"", Hole.decimal, "\"}" };
pub const session_pin_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_pin\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole };
    pub const pinned = .{ ",\"pinned\":", Hole.boolean };
    pub const tail = .{"}"};
    pub const all = head ++ pinned ++ tail;
};
pub const model_interruption_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_interruption\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"target\":{\"session\":", session_hole, ",\"turn\":\"", Hole.decimal, "\",\"operation\":\"", Hole.decimal, "\"}}" };
pub const permission_decision_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"permission_decision\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\",\"decision\":\"", Hole{ .tag = PermissionDecision }, "\"}" };
pub const action_background_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"action_background\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"}" };
pub const action_stop_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"action_stop\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"}" };
pub const max_action_value_bytes = @import("action_value_limits.zig").max_value_bytes;
pub const action_publish_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"action_publish\",\"store\":", store_hole, ",\"handle\":", Hole{ .string = 32 }, ",\"key\":", key_hole, ",\"value\":", Hole{ .string = max_action_value_bytes }, "}" };
pub fn carriesValue(kind: Kind) bool {
    return kind == .action_publish or kind == .app_call_result or kind == .history_import_item;
}

pub const app_call_claim_request_head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"app_call_claim\",\"store\":", store_hole, ",\"lane\":", session_hole, ",\"line\":\"", Hole.decimal, "\",\"claim\":\"", Hole.decimal, "\",\"served\":[" };
pub const app_call_served_tool = .{ "{\"name\":", Hole{ .string = max_tool_name_bytes }, ",\"digest\":\"", Hole{ .hex = 32 }, "\"}" };
pub const app_call_claim_request = app_call_claim_request_head ++ app_call_served_tool ++ .{"]}"};
pub const app_call_claim_request_bytes = shapeBytes(app_call_claim_request) + (max_app_call_served - 1) * (",".len + shapeBytes(app_call_served_tool));
pub const app_call_mismatch_reply = .{ "{\"mismatch\":", Hole{ .string = max_tool_name_bytes }, "}" };
pub const app_call_claim_reply = .{ "{\"call\":", Hole{ .optional_json = ClaimedAppCallJson }, "}" };

pub const ClaimedAppCall = struct {
    handle: [32]u8,
    session: [session_id_bytes]u8,
    action_id: u64,
    name: Bounded(max_tool_name_bytes),
};

pub const ClaimedAppCallJson = struct {
    value: ClaimedAppCall,

    pub const openapi_name = "ClaimedAppCall";
    pub const json_shape = .{ "{\"handle\":", Hole{ .string = 32 }, ",\"session\":", Hole{ .string = session_id_bytes }, ",\"action\":\"", Hole.decimal, "\",\"name\":", Hole{ .string = max_tool_name_bytes }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn optional(value: ?ClaimedAppCall) ?ClaimedAppCallJson {
        return if (value) |call| .{ .value = call } else null;
    }

    pub fn writeJson(self: *const ClaimedAppCallJson, out: *std.Io.Writer) !void {
        const call = &self.value;
        try writeShape(out, json_shape, .{ @as([]const u8, &call.handle), @as([]const u8, &call.session), call.action_id, call.name.slice() });
    }
};
pub const app_call_result_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"app_call_result\",\"store\":", store_hole, ",\"handle\":", Hole{ .string = 32 }, ",\"outcome\":\"", Hole{ .tag = AppCallOutcome }, "\",\"value\":", Hole{ .string = max_sqlite_content_bytes }, "}" };
pub const app_call_result_reply = .{ "{\"settled\":", Hole.boolean, "}" };

pub const history_import_begin_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"history_import_begin\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"source\":{\"system\":", Hole{ .string = history_import_limits.max_system_bytes }, ",\"version\":", Hole{ .string = history_import_limits.max_version_bytes }, ",\"id\":", Hole{ .string = history_import_limits.max_source_id_bytes }, "},\"transcript_version\":\"", Hole.decimal, "\"}" };
pub const history_import_begin_reply = .{ "{\"import_id\":\"", Hole.decimal, "\",\"next_ordinal\":\"", Hole.decimal, "\",\"sealed\":", Hole.boolean, "}" };

pub const history_import_item_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"history_import_item\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"import_id\":\"", Hole.decimal, "\",\"ordinal\":\"", Hole.decimal, "\",\"value\":", Hole{ .string = history_import_limits.max_item_bytes }, "}" };
pub const history_import_item_reply = .{ "{\"landed\":", Hole.boolean, ",\"dropped_reasoning\":\"", Hole.decimal, "\"}" };

pub const history_import_seal_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"history_import_seal\",\"store\":", store_hole, ",\"import_id\":\"", Hole.decimal, "\",\"item_count\":\"", Hole.decimal, "\"}" };
pub const history_import_seal_reply = .{ "{\"sealed\":", Hole.boolean, ",\"landed\":\"", Hole.decimal, "\"}" };
pub const action_publish_reply = .{ "{\"action_id\":\"", Hole.decimal, "\",\"ordinal\":\"", Hole.decimal, "\",\"admission_id\":", Hole.optional_id, ",\"replayed\":", Hole.boolean, "}" };
pub const observe_command_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"observe_command\",\"store\":", store_hole, ",\"key\":", key_hole };
    pub const since = .{ ",\"since\":", Hole{ .optional_string = change_ring.SessionToken.max_bytes } };
    pub const tail = .{"}"};
    pub const all = head ++ since ++ tail;
};
pub const host_info_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"host_info\",\"store\":", store_hole, "}" };
pub const skill_suggestions_session_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"skill_suggestions\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"prefix\":", Hole{ .string = 64 }, "}" };
pub const skill_suggestions_workspace_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"skill_suggestions\",\"store\":", store_hole, ",\"workspace\":", Hole{ .string = max_workspace_bytes }, ",\"prefix\":", Hole{ .string = 64 }, "}" };
pub const skill_suggestions_reply = struct {
    pub const entry = .{ "{\"name\":", Hole{ .string = 64 }, ",\"description\":", Hole{ .string = 4096 }, "}" };
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"skill_suggestions\",\"revision\":\"", Hole.decimal, "\",\"total\":\"", Hole.decimal, "\",\"entries\":[" };
    pub const tail = "]}";
    pub const max_bytes = shapeBytes(head) + jsonListBytes(24, shapeBytes(entry)) + tail.len;
};
pub const model_list_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":", store_hole, "}" };
pub const model_snapshot_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":", store_hole, ",\"mode\":\"snapshot\"}" };
pub const model_refresh_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":", store_hole, ",\"mode\":\"refresh\",\"connection\":", Hole{ .string = @import("connection.zig").max_name_bytes }, "}" };
pub const model_resolve_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":", store_hole, ",\"mode\":\"resolve\",\"connection\":", Hole{ .string = @import("connection.zig").max_name_bytes }, ",\"model\":", Hole{ .string = max_model_bytes }, "}" };
pub const model_observe_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":", store_hole, ",\"mode\":\"observe\",\"connection\":", Hole{ .string = @import("connection.zig").max_name_bytes }, ",\"instance\":\"", Hole{ .hex = @typeInfo(InstanceId).array.len }, "\",\"generation\":\"", Hole.decimal, "\"}" };

pub const mcp_manage = struct {
    pub const path = "/v1/control/mcp-manage";
    pub const max_command_bytes = @import("host_settings.zig").max_document_bytes;
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"mcp_manage\",\"store\":", store_hole, ",\"command\":" };
    pub const request = head ++ .{ Hole{ .text = max_command_bytes }, "}" };
    pub const reply_type = "mcp_management";
};

pub const tools_reload_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_reload\",\"store\":", store_hole };
    pub const server = .{ ",\"server\":", Hole{ .string = @import("tool_record.zig").max_server_bytes } };
    pub const tail = .{"}"};
    pub const all = head ++ tail;
    pub const named = head ++ server ++ tail;
    pub const max_bytes = maxShapeBytes(.{ all, named });
};
pub const tools_status_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_status\",\"store\":", store_hole, "}" };
pub const host_pause_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"host_pause\",\"store\":", store_hole, ",\"paused\":", Hole.boolean, "}" };
pub const host_stop_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"host_stop\",\"store\":", store_hole, "}" };
pub const host_drain_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"host_stop\",\"store\":", store_hole, ",\"drain_seconds\":\"", Hole.decimal, "\"}" };
pub const read_result_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"read_result\",\"store\":", store_hole, ",\"key\":", key_hole, "}" };
pub const inspect_session_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":", store_hole, ",\"session\":", session_hole };
    pub const since = .{ ",\"since\":", Hole{ .optional_string = change_ring.SessionToken.max_bytes } };
    pub const profile = .{",\"profile\":\"full\""};
    pub const failed_response = .{ ",\"failed_response\":\"", Hole{ .tag = FailedResponsePart }, "\",\"operation\":\"", Hole.decimal, "\",\"attempt\":\"", Hole.decimal, "\"" };
    pub const tail = .{"}"};
    pub const max_bytes = maxShapeBytes(.{ head ++ since ++ tail, head ++ profile ++ tail, head ++ failed_response ++ tail });
};
pub const list_sessions_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":", store_hole, ",\"workspace\":", Hole{ .optional_string = max_workspace_bytes } };
    pub const archive = .{ ",\"archive\":\"", Hole{ .tag = SessionArchiveFilter }, "\"" };
    pub const archived_archive = .{",\"archive\":\"archived\""};
    pub const cursor = .{ ",\"before\":\"", Hole.decimal, "\"" };
    pub const since = .{ ",\"since\":\"", Hole{ .text = SinceToken.max_bytes }, "\"" };
    pub const through = .{ ",\"through\":\"", Hole.decimal, "\"" };
    pub const after_reference = .{ ",\"after_reference\":", Hole{ .string = session_id_bytes } };
    pub const window = .{ ",\"window\":\"", Hole{ .text = session_list.archived_cursor_text_bytes }, "\",\"limit\":\"", Hole.decimal, "\"" };
    pub const tail = .{"}"};
    pub const all = head ++ archive ++ cursor ++ since ++ through ++ after_reference ++ tail;
};
pub const read_action_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"read_action\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"" };
    pub const offset = .{ ",\"offset\":\"", Hole.decimal, "\"" };
    pub const tail = .{"}"};
    pub const after = .{ ",\"after\":\"", Hole.decimal, "\"" };
    pub const all = head ++ offset ++ after ++ tail;
};

pub const read_action_arguments_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"read_action_arguments\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"}" };
pub const read_action_call_id_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"read_action_call_id\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"}" };
pub const diagnostics_request = struct {
    const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"diagnostics\",\"store\":", store_hole, ",\"session\":", session_hole };
    pub const list = head ++ .{ ",\"cursor\":", Hole{ .optional_string = diagnostic_key.cursor_bytes }, "}" };
    pub const one = head ++ key_shape ++ .{"}"};
    pub const max_bytes = @max(shapeBytes(list), shapeBytes(one));
    pub const key_shape = .{ ",\"owner\":\"", Hole{ .tag = diagnostic_key.Owner }, "\",\"id\":\"", Hole.decimal, "\",\"occurrence\":\"", Hole.decimal, "\"" };
};
pub const session_search_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_search\",\"store\":", store_hole };
    pub const query = .{ ",\"query\":", Hole{ .string = session_search.max_query_bytes } };
    pub const kinds = .{ ",\"kinds\":", Hole{ .tag_set = session_search.Kind } };
    pub const archive = .{ ",\"archive\":\"", Hole{ .tag = session_search.Archive }, "\"" };
    pub const limit = .{ ",\"limit\":\"", Hole.decimal, "\"" };
    pub const start = query ++ kinds ++ archive ++ limit ++ .{"}"};
    pub const continuation = .{ ",\"cursor\":", Hole{ .string = session_search.max_cursor_bytes }, "}" };
    pub const all = head ++ start;
};
pub const activity_search_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_search\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"query\":", Hole{ .string = 256 } };
    pub const kinds = .{ ",\"kinds\":", Hole{ .tag_set = ActivityItem.Kind } };
    pub const before_position = .{ ",\"before_position\":", Hole.optional_id };
    pub const before_ordinal = .{ ",\"before_ordinal\":", Hole.optional_id };
    pub const limit = .{ ",\"limit\":\"", Hole.decimal, "\"" };
    pub const tail = .{"}"};
    pub const all = head ++ kinds ++ before_position ++ before_ordinal ++ limit ++ tail;
};
pub const activity_page_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_page\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"end\":", Hole.optional_id, ",\"position\":\"", Hole.decimal, "\",\"ordinal\":", Hole.optional_id, ",\"direction\":\"", Hole{ .tag = @FieldType(ActivityPage, "direction") }, "\",\"kinds\":", Hole{ .tag_set = ActivityItem.Kind }, ",\"limit\":\"", Hole.decimal, "\"" };
    pub const view = .{ ",\"view\":\"", Hole{ .tag = ActivityPage.View }, "\"" };
    pub const since = .{ ",\"since\":", Hole{ .optional_string = change_ring.SessionToken.max_bytes } };
    pub const tail = .{"}"};
    pub const all = head ++ view ++ since ++ tail;
};
pub const OwnerJson = struct {
    owner: content_value.Owner,

    pub const openapi_name = "PartOwner";
    pub const message_shape = .{ "{\"message\":\"", Hole.decimal, "\"}" };
    pub const action_shape = .{ "{\"action\":\"", Hole.decimal, "\"}" };
    pub const openapi_shapes = .{ message_shape, action_shape };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const OwnerJson, out: *std.Io.Writer) !void {
        switch (self.owner) {
            .message => |id| try writeShape(out, message_shape, .{id}),
            .action => |id| try writeShape(out, action_shape, .{id}),
        }
    }
};

pub const FailureReportJson = struct {
    value: failure_report.Report,

    pub const openapi_name = "FailureReport";
    pub const json_shape = .{ "{\"code\":", Hole{ .optional_string = failure_report.max_part_bytes }, ",\"message\":", Hole{ .optional_string = failure_report.max_stored_bytes }, ",\"code_cut\":", Hole.boolean, ",\"message_cut\":", Hole.boolean, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn optional(report: failure_report.Report) ?FailureReportJson {
        return if (report.isEmpty()) null else .{ .value = report };
    }

    pub fn writeJson(self: *const FailureReportJson, out: *std.Io.Writer) !void {
        const report = &self.value;
        try writeShape(out, json_shape, .{
            if (report.code.text.len == 0) null else report.code.text.slice(),
            if (report.message.text.len == 0) null else report.message.text.slice(),
            report.code.cut,
            report.message.cut,
        });
    }
};

pub const ToolSetJson = struct {
    value: activity_facts.Item.ToolSet,

    pub const openapi_name = "OfferedToolSet";
    pub const json_shape = .{ "{\"sha256\":\"", Hole{ .hex = 32 }, "\",\"count\":\"", Hole.decimal, "\"}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const ToolSetJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.value.digest, self.value.count });
    }
};

pub const ContentValueJson = struct {
    value: content_value.Value,

    pub const openapi_name = "ContentValue";
    pub const text_shape = content_reference_shape;
    const parts_head = .{ "{\"type\":\"parts\",\"bytes\":\"", Hole.decimal, "\",\"sha256\":\"", Hole{ .hex = 32 }, "\",\"owner\":" };
    pub const parts_shape = parts_head ++ .{ Hole{ .json = OwnerJson }, "}" };
    pub const openapi_shapes = .{ text_shape, parts_shape };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn text(reference: content_value.Reference) ContentValueJson {
        return .{ .value = .{ .text = reference } };
    }

    pub fn optionalText(reference: ?content_value.Reference) ?ContentValueJson {
        return if (reference) |value| text(value) else null;
    }

    pub fn writeJson(self: *const ContentValueJson, out: *std.Io.Writer) !void {
        switch (self.value) {
            .text => |reference| try writeShape(out, text_shape, .{ reference.length, reference.digest }),
            .parts => |parts| try writeShape(out, parts_shape, .{ parts.identity.length, parts.identity.digest, OwnerJson{ .owner = parts.owner } }),
        }
    }
};

pub const AvailableContentJson = struct {
    value: content_value.Available,

    pub const openapi_name = "AvailableContent";
    pub const unavailable_shape = .{"{\"type\":\"unavailable\"}"};
    pub const openapi_shapes = ContentValueJson.openapi_shapes ++ .{unavailable_shape};
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const AvailableContentJson, out: *std.Io.Writer) !void {
        switch (self.value) {
            .value => |value| try (ContentValueJson{ .value = value }).writeJson(out),
            .unavailable => try writeShape(out, unavailable_shape, .{}),
        }
    }
};

pub const MessageInputJson = struct {
    value: content_value.Value,

    pub const openapi_name = "MessageInput";
    pub const openapi_shapes = .{
        ContentValueJson.text_shape,
        ContentValueJson.parts_head ++ OwnerJson.message_shape ++ .{"}"},
    };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const MessageInputJson, out: *std.Io.Writer) !void {
        try (ContentValueJson{ .value = self.value }).writeJson(out);
    }
};

pub const AvailableTextJson = struct {
    value: ?content_value.Reference,

    pub const openapi_name = "AvailableText";
    pub const openapi_shapes = .{ ContentValueJson.text_shape, AvailableContentJson.unavailable_shape };
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const AvailableTextJson, out: *std.Io.Writer) !void {
        if (self.value) |reference| return writeShape(out, ContentValueJson.text_shape, .{ reference.length, reference.digest });
        try writeShape(out, AvailableContentJson.unavailable_shape, .{});
    }
};

pub const AvailableMessageInputJson = struct {
    value: content_value.Available,

    pub const openapi_name = "AvailableMessageInput";
    pub const openapi_shapes = MessageInputJson.openapi_shapes ++ .{AvailableContentJson.unavailable_shape};
    pub const max_json_bytes = maxShapeBytes(openapi_shapes);

    pub fn writeJson(self: *const AvailableMessageInputJson, out: *std.Io.Writer) !void {
        switch (self.value) {
            .value => |value| try (MessageInputJson{ .value = value }).writeJson(out),
            .unavailable => try writeShape(out, AvailableContentJson.unavailable_shape, .{}),
        }
    }
};

pub const public_parts_request = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"public_parts\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"owner\":", Hole{ .json = OwnerJson }, "}" };
pub const public_part_content_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"public_part_content\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"owner\":", Hole{ .json = OwnerJson }, ",\"part\":\"", Hole.decimal, "\",\"start\":\"", Hole.decimal, "\"" };
    pub const stream = .{",\"stream\":true"};
    pub const tail = .{"}"};
    pub const all = head ++ stream ++ tail;
};

pub const public_parts_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"public_parts\",\"session\":", session_hole, ",\"value\":", Hole{ .json = ContentValueJson }, ",\"parts\":[" };
    pub const text = .{ "{\"ordinal\":\"", Hole.decimal, "\",\"type\":\"text\",\"bytes\":\"", Hole.decimal, "\",\"sha256\":\"", Hole{ .hex = 32 }, "\"}" };
    pub const image = .{ "{\"ordinal\":\"", Hole.decimal, "\",\"type\":\"image\",\"mime\":", Hole{ .string = 10 }, ",\"width\":\"", Hole.decimal, "\",\"height\":\"", Hole.decimal, "\",\"name\":", Hole{ .optional_string = @import("input_parts.zig").max_name_bytes }, ",\"bytes\":\"", Hole.decimal, "\",\"sha256\":\"", Hole{ .hex = 32 }, "\"}" };
    pub const tail = .{"]}"};
    pub const max_part_bytes = maxShapeBytes(.{ text, image });
    pub const max_bytes = shapeBytes(head) + @import("input_parts.zig").max_parts * (max_part_bytes + 1) + shapeBytes(tail);

    pub fn Writer(comptime Capture: type) type {
        return struct {
            capture: *Capture,
            session: []const u8,
            parts: u32 = 0,

            pub fn head(self: *@This(), value: content_value.Value.Parts) !void {
                try appendCapture(self.capture, public_parts_reply.head, .{ self.session, ContentValueJson{ .value = .{ .parts = value } } });
            }

            pub fn part(self: *@This(), value: content_value.Part) !void {
                if (self.parts != 0) try self.capture.append(",");
                self.parts += 1;
                switch (value.kind) {
                    .text => try appendCapture(self.capture, text, .{ value.ordinal, value.reference.length, value.reference.digest }),
                    .image => |media| try appendCapture(self.capture, image, .{ value.ordinal, media.media.format.mime(), media.media.width, media.media.height, if (media.name) |*name| name.slice() else null, value.reference.length, value.reference.digest }),
                }
            }

            pub fn finish(self: *@This()) !void {
                try appendCapture(self.capture, tail, .{});
            }
        };
    }

    fn appendCapture(capture: anytype, comptime shape: anytype, args: anytype) !void {
        var buffer: [@max(shapeBytes(head), max_part_bytes, shapeBytes(tail))]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        writeShape(&out, shape, args) catch return error.ReplyShapeOverflow;
        try capture.append(out.buffered());
    }
};
pub const activity_content_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_content\",\"store\":", store_hole, ",\"session\":", session_hole, ",\"position\":\"", Hole.decimal, "\",\"ordinal\":\"", Hole.decimal, "\"" };
    pub const field = .{ ",\"field\":\"", Hole.decimal, "\"" };
    pub const tail = .{"}"};
    pub const all = head ++ field ++ tail;
};
pub const configure_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole, ",\"configuration\":" };
    pub const reload_skills = .{",\"reload_skills\":true"};
    pub const require_model = .{",\"require_model\":true"};
    pub const preset = .{ ",\"preset\":", Hole{ .string = max_preset_name_bytes } };
    pub const tail = .{"}"};
};
pub const message_request = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"message\",\"store\":", store_hole, ",\"key\":", key_hole, ",\"session\":", session_hole };
    pub const configuration = .{",\"configuration\":"};
    pub const text = .{",\"text\":{\"state\":\"value\",\"value\":"};
    pub const parts = .{",\"parts\":"};
    pub const text_tail = .{"}"};
    pub const require_model = .{",\"require_model\":true"};
    pub const tail = .{"}"};
};

pub const max_host_info_request_bytes = shapeBytes(host_info_request);
pub const max_host_stop_request_bytes = @max(shapeBytes(host_stop_request), shapeBytes(host_drain_request));
pub const max_host_pause_request_bytes = shapeBytes(host_pause_request);
pub const max_tools_reload_request_bytes = tools_reload_request.max_bytes;
pub const max_tools_status_request_bytes = shapeBytes(tools_status_request);
pub const max_inspect_session_request_bytes = inspect_session_request.max_bytes;
pub const max_session_search_request_bytes = maxShapeBytes(.{ session_search_request.all, session_search_request.head ++ session_search_request.continuation });
pub const max_client_request_bytes = @max(max_inspect_session_request_bytes, diagnostics_request.max_bytes, max_session_search_request_bytes, maxShapeBytes(.{
    observe_command_request.all,     host_info_request,                 host_stop_request,
    host_drain_request,              host_pause_request,                read_result_request,
    list_sessions_request.all,       read_action_request.all,           read_action_arguments_request,
    read_action_call_id_request,     activity_search_request.all,       activity_page_request.all,
    activity_content_request.all,    skill_suggestions_session_request, skill_suggestions_workspace_request,
    model_list_request,              model_snapshot_request,            model_refresh_request,
    model_observe_request,           model_resolve_request,             public_parts_request,
    public_part_content_request.all, tools_reload_request.all,          tools_reload_request.named,
    tools_status_request,
}));

pub fn jsonListBytes(count: usize, comptime item_bytes: usize) usize {
    return count * item_bytes + count -| 1;
}

pub const content_reference_shape = .{ "{\"type\":\"text\",\"bytes\":\"", Hole.decimal, "\",\"sha256\":\"", Hole{ .hex = 32 }, "\"}" };
pub const parts_reference_shape = .{ "{\"type\":\"parts\",\"bytes\":\"", Hole.decimal, "\",\"sha256\":\"", Hole{ .hex = 32 }, "\"}" };

pub const creation_configuration_shape = .{ ",\"configuration\":{\"connection\":\"", Hole{ .text = connection.max_name_bytes }, "\",\"model\":", Hole{ .string = max_model_bytes }, ",\"reasoning_effort\":", Hole{ .optional_tag = ReasoningEffort }, ",\"workspace\":", Hole{ .string = max_workspace_bytes }, ",\"tools\":", Hole{ .json = @import("creation_receipt_wire.zig").NamesJson }, ",\"loaded_tools\":", Hole{ .json = @import("creation_receipt_wire.zig").NamesJson }, ",\"permission_mode\":\"", Hole{ .tag = cli_value.PermissionMode }, "\",\"compaction_trigger\":", Hole.optional_id, "}" };

pub fn writeCreationConfiguration(writer: *std.Io.Writer, config: *const @import("creation_receipt.zig").Configuration) !void {
    const NamesJson = @import("creation_receipt_wire.zig").NamesJson;
    try writeShape(writer, creation_configuration_shape, .{
        config.connection.slice(),
        config.model.slice(),
        config.reasoning_effort,
        config.workspace.slice(),
        NamesJson{ .value = config.tools.slice() },
        NamesJson{ .value = config.loaded_tools.slice() },
        config.permission_mode,
        config.compaction_trigger,
    });
}

pub const ChatChoiceJson = struct {
    value: @import("chat_choice.zig").Choice,

    pub const openapi_name = "ChatChoice";
    pub const json_shape = .{ "{\"connection\":\"", Hole{ .text = connection.max_name_bytes }, "\",\"model\":", Hole{ .string = max_model_bytes }, ",\"effort\":", Hole{ .optional_tag = ReasoningEffort }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const ChatChoiceJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.value.connection.slice(), self.value.model.slice(), self.value.effort });
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ChatChoiceJson {
        const field = @import("wire_field.zig");
        const Wire = struct {
            connection: field.JsonString(connection.max_name_bytes),
            model: field.JsonString(max_model_bytes),
            effort: ?field.JsonEnum(ReasoningEffort),
        };
        var strict = options;
        strict.ignore_unknown_fields = false;
        const wire = try std.json.innerParse(Wire, allocator, source, strict);
        if (!model_capability.validModelSyntax(wire.model.slice())) return error.InvalidCharacter;
        return .{ .value = .{
            .connection = connection.Name.parse(wire.connection.slice()) orelse return error.InvalidCharacter,
            .model = wire.model.value,
            .effort = if (wire.effort) |effort| effort.value else null,
        } };
    }

    pub const member = .{ ",\"choice\":", Hole{ .json = ChatChoiceJson } };
};

pub const mutation_session = .{ ",\"session\":", session_hole };

pub const configuration_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.configure).reply_type ++ "\",\"answer\":{\"status\":";
    const execution = "},\"execution\":{\"status\":\"unavailable\",\"reason\":\"direct_reply_does_not_wait_for_model_processing\"}}";
    const accepted_head = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session;
    const created = command_observation_reply.revision;
    const addressed = command_observation_reply.existing_revision;
    pub const skills = .{ ",\"skills\":\"", Hole{ .tag = SkillsReloadStatus }, "\"" };
    pub const accepted_create_head = accepted_head ++ created;
    pub const accepted_create_tail = .{execution};
    pub const accepted = accepted_create_head ++ accepted_create_tail;
    pub const accepted_create = accepted_create_head ++ creation_configuration_shape ++ accepted_create_tail;
    pub const accepted_skills = accepted_head ++ addressed ++ skills ++ .{execution};
    pub const accepted_choice = accepted_head ++ addressed ++ ChatChoiceJson.member ++ .{execution};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = ConfigurationRejection }, "\",\"message\":", Hole{ .optional_string = @import("tool_record.zig").HostToolSet.max_refusal_message_bytes }, ",\"missing\":", Hole{ .optional_json = @import("required_settings.zig").Missing }, execution };
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"" ++ execution };
    pub const max_bytes = maxShapeBytes(.{ accepted, accepted_create, accepted_skills, accepted_choice, rejected, conflict });
};

pub const message_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.message).reply_type ++ "\",\"answer\":{\"status\":";
    const execution = ",\"execution\":{\"status\":\"queued\"}}";
    pub const admission = .{ ",\"admission\":\"", Hole.decimal, "\"" };
    pub const queue = .{ ",\"queue\":{\"status\":\"queued\",\"admission\":\"", Hole.decimal, "\"}" };
    pub const accepted_create_head = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session ++ admission;
    pub const accepted_create_tail = .{ "},\"input\":", Hole{ .json = MessageInputJson } } ++ queue ++ .{execution};
    pub const accepted = accepted_create_head ++ accepted_create_tail;
    pub const accepted_create = accepted_create_head ++ creation_configuration_shape ++ accepted_create_tail;
    const rejection = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = MessageRejection }, "\",\"message\":", Hole{ .optional_string = @import("tool_record.zig").HostToolSet.max_refusal_message_bytes }, ",\"missing\":", Hole{ .optional_json = @import("required_settings.zig").Missing }, "},\"input\":" };
    pub const rejected = rejection ++ content_reference_shape ++ .{execution};
    pub const rejected_parts = rejection ++ parts_reference_shape ++ .{execution};
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"}" ++ execution };
    pub const max_bytes = maxShapeBytes(.{ accepted, accepted_create, rejected, rejected_parts, conflict });
};

pub const session_stop_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.session_stop).reply_type ++ "\",\"answer\":{\"status\":";
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session ++ command_observation_reply.selection ++ .{"}"} ++ command_observation_reply.completion ++ .{"}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = SessionStopRejection }, "\"},\"completion\":{\"status\":\"unavailable\"}}" };
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"},\"completion\":{\"status\":\"unavailable\"}}" };
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const session_archive_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.session_archive).reply_type ++ "\",\"answer\":{\"status\":";
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session ++ command_observation_reply.archived ++ .{"}"} ++ command_observation_reply.completion ++ .{"}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = SessionArchiveRejection }, "\"},\"completion\":{\"status\":\"unavailable\"}}" };
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"},\"completion\":{\"status\":\"unavailable\"}}" };
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const session_pin_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.session_pin).reply_type ++ "\",\"answer\":{\"status\":";
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session ++ command_observation_reply.session_pin ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = SessionPinRejection }, "\"}}" };
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"}}" };
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const session_retry_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.session_retry).reply_type ++ "\",\"answer\":{\"status\":";
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ mutation_session ++ command_observation_reply.session_retry ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"", Hole{ .tag = SessionRetryRejection }, "\"}}" };
    pub const conflict = .{ head ++ "\"conflict\",\"replayed\":false,\"session\":", Hole{ .string = max_session_bytes }, ",\"code\":\"idempotency_key_conflict\"}}" };
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const model_interruption_target_shape = .{ "{\"session\":", Hole{ .string = max_session_bytes }, ",\"turn\":\"", Hole.decimal, "\",\"operation\":\"", Hole.decimal, "\"}" };

pub const model_interruption_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.model_interruption).reply_type ++ "\",\"answer\":{\"status\":";
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean, ",\"target\":" } ++ model_interruption_target_shape ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean, ",\"target\":" } ++ model_interruption_target_shape ++ .{ ",\"code\":\"", Hole{ .tag = ModelInterruptionRejection }, "\"}}" };
    pub const conflict = .{head ++ "\"conflict\",\"replayed\":false,\"target\":"} ++ model_interruption_target_shape ++ .{",\"code\":\"idempotency_key_conflict\"}}"};
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const permission_decision_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.permission_decision).reply_type ++ "\",\"answer\":{\"status\":";
    pub const target = mutation_session ++ .{ ",\"action\":\"", Hole.decimal, "\",\"decision\":\"", Hole{ .tag = PermissionDecision }, "\"" };
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ target ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean } ++ target ++ .{ ",\"code\":\"", Hole{ .tag = PermissionDecisionRejection }, "\"}}" };
    pub const conflict = .{head ++ "\"conflict\",\"replayed\":false"} ++ target ++ .{",\"code\":\"idempotency_key_conflict\"}}"};
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const action_background_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.action_background).reply_type ++ "\",\"answer\":{\"status\":";
    pub const target = action_stop_reply.target;
    pub const selection = .{ ",\"action_selection\":{\"kind\":\"", Hole{ .tag = @FieldType(@import("action_control.zig").Selection, "kind") }, "\",\"position\":\"", Hole.decimal, "\"}" };
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ target ++ selection ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean } ++ target ++ .{ ",\"code\":\"", Hole{ .tag = @import("action_control.zig").Rejection }, "\"}}" };
    pub const conflict = .{head ++ "\"conflict\",\"replayed\":false"} ++ target ++ .{",\"code\":\"idempotency_key_conflict\"}}"};
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const action_stop_reply = struct {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"" ++ command_spec.spec(.action_stop).reply_type ++ "\",\"answer\":{\"status\":";
    pub const target = mutation_session ++ .{ ",\"action\":\"", Hole.decimal, "\"" };
    pub const selection = .{ ",\"resolution_position\":", Hole.optional_id };
    pub const accepted = .{ head ++ "\"accepted\",\"replayed\":", Hole.boolean } ++ target ++ selection ++ .{"}}"};
    pub const rejected = .{ head ++ "\"rejected\",\"replayed\":", Hole.boolean } ++ target ++ .{ ",\"code\":\"", Hole{ .tag = @import("action_control.zig").Rejection }, "\"}}" };
    pub const conflict = .{head ++ "\"conflict\",\"replayed\":false"} ++ target ++ .{",\"code\":\"idempotency_key_conflict\"}}"};
    pub const max_bytes = maxShapeBytes(.{ accepted, rejected, conflict });
};

pub const action_read_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"action_read\",\"session\":", session_hole, ",\"action\":\"", Hole.decimal, "\"," };
    pub const pending = .{ "\"state\":\"", Hole{ .tag = @import("action_read.zig").PendingState }, "\",\"final\":null" };
    pub const final = .{ "\"state\":\"resolved\",\"final\":{\"position\":\"", Hole.decimal, "\",\"code\":", Hole{ .string = max_code_bytes }, ",\"content\":", Hole{ .json = ContentValueJson }, ",\"window\":{\"offset\":\"", Hole.decimal, "\",\"next\":\"", Hole.decimal, "\",\"more\":", Hole.boolean, ",\"text\":", Hole{ .string = content_window_bytes }, "}}" };
    pub const without_window = .{ "\"state\":\"resolved\",\"final\":{\"position\":\"", Hole.decimal, "\",\"code\":", Hole{ .string = max_code_bytes }, ",\"content\":", Hole{ .json = AvailableContentJson }, ",\"window\":null}" };
    pub const item = .{ "{\"ordinal\":\"", Hole.decimal, "\",\"key\":", Hole{ .string = 128 }, ",\"published_at\":\"", Hole.decimal, "\",\"content\":", Hole{ .json = AvailableContentJson }, ",\"text\":", Hole{ .optional_string = @import("action_read.zig").page_bytes }, "}" };
    pub const values_head = ",\"values\":{\"items\":";
    pub const values_tail = .{ ",\"next\":\"", Hole.decimal, "\",\"more\":", Hole.boolean, "}}" };
    pub const max_bytes = maxShapeBytes(.{ head ++ pending, head ++ final, head ++ without_window }) + values_head.len + 2 + jsonListBytes(@import("action_read.zig").page_items, shapeBytes(item) - 6 * @import("action_read.zig").page_bytes) + 6 * @import("action_read.zig").page_bytes + shapeBytes(values_tail);
};

pub const MessageUnknownOutcome = message_observation.MessageUnknownOutcome;

pub const MessageRecoveryJson = struct {
    calls: []const MessageUnknownOutcome,
    more: bool,

    pub const head = .{"{\"unknown_outcomes\":["};
    pub const item = .{ "{\"action\":\"", Hole.decimal, "\",\"operation\":\"", Hole.decimal, "\",\"call\":\"", Hole.decimal, "\",\"description\":", Hole{ .optional_string = max_tool_description_bytes }, ",\"at\":\"", Hole.decimal, "\"}" };
    pub const tail = .{ "],\"more\":", Hole.boolean, "}" };
    pub const max_json_bytes = shapeBytes(head) + message_recovery_limit * shapeBytes(item) + message_recovery_limit - 1 + shapeBytes(tail);

    pub fn writeJson(self: *const MessageRecoveryJson, out: *std.Io.Writer) !void {
        std.debug.assert(self.calls.len <= message_recovery_limit);
        try writeShape(out, head, .{});
        for (self.calls, 0..) |call, index| {
            if (index != 0) try out.writeAll(",");
            try writeShape(out, item, .{ call.action_id, call.operation_id, call.call, if (call.description) |text| text.slice() else null, call.at });
        }
        try writeShape(out, tail, .{self.more});
    }
};

pub const command_observation_reply = struct {
    const prefix = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"command_observation\",\"key\":";
    pub const absent = .{ prefix, Hole{ .string = max_key_bytes }, ",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"absent\"}}" };
    pub const not_modified = .{ prefix, Hole{ .string = max_key_bytes }, ",\"delta\":\"not_modified\",\"since\":", Hole{ .string = change_ring.SessionToken.max_bytes }, "}" };
    pub fn head(comptime kind: CommandKind) struct { []const u8, Hole, []const u8, Hole, []const u8, Hole, []const u8, Hole } {
        return .{ prefix, .{ .string = max_key_bytes }, ",\"delta\":\"full\",\"since\":", .{ .optional_string = change_ring.SessionToken.max_bytes }, ",\"observation\":{\"status\":\"", .{ .tag = CommandObservationStatus }, "\",\"kind\":\"" ++ @tagName(kind) ++ "\",\"target\":", .{ .string = max_session_bytes } };
    }
    pub fn statusHead(comptime kind: CommandKind, comptime status: CommandObservationStatus) struct { []const u8, Hole, []const u8, Hole, []const u8, Hole } {
        const shape = head(kind);
        return .{ shape[0], shape[1], shape[2], shape[3], shape[4] ++ @tagName(status) ++ shape[6], shape[7] };
    }
    pub const code = .{ ",\"code\":", Hole{ .string = max_code_bytes } };
    const revision_head = .{ ",\"revision\":\"", Hole.decimal };
    pub const revision = revision_head ++ .{ "\",\"created\":", Hole.boolean };
    pub const existing_revision = revision_head ++ .{"\",\"created\":false"};
    pub const revision_with_choice = existing_revision ++ ChatChoiceJson.member;
    pub const input = .{ ",\"input\":", Hole{ .json = AvailableMessageInputJson } };
    pub const state = .{ ",\"state\":\"", Hole{ .tag = MessageRequestState }, "\"" };
    pub const queue = .{ ",\"queue\":{\"admission\":\"", Hole.decimal, "\",\"admitted_at\":\"", Hole.decimal, "\"}" };
    pub const binding = .{ ",\"binding\":{\"turn\":\"", Hole.decimal, "\",\"operation\":\"", Hole.decimal, "\",\"attempt\":\"", Hole.decimal, "\"}" };
    pub const completed = .{ ",\"result\":{\"status\":\"completed\",\"text\":", Hole{ .json = AvailableTextJson }, "}" };
    pub const cancelled = .{ ",\"result\":{\"status\":\"cancelled\",\"code\":", Hole{ .string = max_code_bytes }, "}" };
    pub const failed = .{ ",\"result\":{\"status\":\"failed\",\"code\":", Hole{ .string = max_code_bytes }, "}" };
    pub const work_base = .{ ",\"work\":{\"state\":", Hole{ .json = WorkStateJson }, ",\"first_action\":", Hole.optional_id };
    pub const work = work_base ++ SessionWork.extra_fields ++ .{"}"};
    pub const recovery = .{ ",\"recovery\":", Hole{ .json = MessageRecoveryJson } };

    const queued_state = .{",\"state\":\"queued\""};
    const processing_state = .{",\"state\":\"processing\""};
    const permission_state = .{",\"state\":\"waiting_for_permission\""};
    pub const message_rejected = .{",\"state\":\"rejected\""};
    const completed_state = .{",\"state\":\"completed\""};
    const failed_state = .{",\"state\":\"failed\""};
    const cancelled_state = .{",\"state\":\"cancelled\""};
    pub const permission_work = .{ ",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"", Hole.decimal, "\"},\"first_action\":", Hole.optional_id } ++ SessionWork.extra_fields ++ .{"}"};
    pub const message_accepted = .{
        queued_state ++ input ++ queue ++ work,
        processing_state ++ input ++ queue ++ binding ++ work,
        processing_state ++ input ++ queue ++ binding ++ work ++ recovery,
        permission_state ++ input ++ queue ++ permission_work,
        permission_state ++ input ++ queue ++ binding ++ permission_work,
        permission_state ++ input ++ queue ++ binding ++ permission_work ++ recovery,
        cancelled_state ++ input ++ queue ++ cancelled,
        completed_state ++ input ++ queue ++ binding ++ completed,
        completed_state ++ input ++ queue ++ binding ++ completed ++ recovery,
        cancelled_state ++ input ++ queue ++ binding ++ cancelled,
        cancelled_state ++ input ++ queue ++ binding ++ cancelled ++ recovery,
        failed_state ++ input ++ queue ++ binding ++ failed,
        failed_state ++ input ++ queue ++ binding ++ failed ++ recovery,
    };
    pub const selection = .{ ",\"selection\":{\"turn\":", Hole.optional_id, ",\"admission_cutoff\":\"", Hole.decimal, "\"}" };
    pub const archived = .{ ",\"archived\":", Hole.boolean };
    pub const completion = .{ ",\"completion\":{\"status\":\"", Hole{ .tag = SessionStopCompletion }, "\"}" };
    pub const session_stop = selection ++ completion;
    pub const session_pin = .{ ",\"pinned\":", Hole.boolean };
    pub const session_retry = .{ ",\"retry_offer\":\"", Hole.decimal, "\"" };
    pub const session_archive = archived ++ completion;
    pub const model_interruption = .{",\"interruption_target\":"} ++ model_interruption_target_shape;
    pub const permission_decision = .{ ",\"permission_target\":{\"action\":\"", Hole.decimal, "\",\"decision\":\"", Hole{ .tag = PermissionDecision }, "\"}" };
    pub const action_target = .{ ",\"action_target\":{\"action\":\"", Hole.decimal, "\"}" };
    pub const action_selection = action_background_reply.selection;
    pub const action_stop = action_stop_reply.selection;
    pub const tail = .{"}}"};

    pub fn maxBytes(comptime kind: CommandKind) usize {
        @setEvalBranchQuota(30_000);
        const body = maxShapeBytes(command_spec.spec(kind).Observation.shapes(Protocol).values);
        return shapeBytes(head(kind)) + shapeBytes(code) + body + shapeBytes(tail);
    }

    pub const max_bytes = blk: {
        var bytes: usize = @max(shapeBytes(absent), shapeBytes(not_modified));
        for (std.meta.tags(CommandKind)) |kind| bytes = @max(bytes, maxBytes(kind));
        break :blk bytes;
    };
};

pub const ErrorType = enum { invocation_error, observation_error, busy, unsupported, host_unavailable, result_unavailable, action_unavailable, activity_unavailable, failed_response_unavailable, parts_unavailable };
pub const error_reply = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"", Hole{ .tag = ErrorType }, "\",\"code\":", Hole{ .string = max_code_bytes }, "}" };
pub const max_control_error_response_bytes = shapeBytes(error_reply);

pub const max_mutation_response_bytes = blk: {
    var bytes: usize = max_control_error_response_bytes;
    for (std.meta.tags(CommandKind)) |kind| bytes = @max(bytes, command_spec.spec(kind).Reply(Protocol).max_bytes);
    break :blk bytes;
};

pub const UsageWindow = struct { used_percent: f64, minutes: u64, reset_at: ?u64 };

pub const UsageReading = struct { observed_at: u64, primary: ?UsageWindow, secondary: ?UsageWindow };

pub const max_usage_percent: f64 = 1_000_000;

const usage_percent_bytes = 24;

fn usagePercent(used: f64) f64 {
    if (!(used > 0)) return 0;
    return @min(used, max_usage_percent);
}

pub const UsageWindowJson = struct {
    value: UsageWindow,

    pub const openapi_name = "UsageWindow";
    pub const json_shape = .{ "{\"used_percent\":", Hole{ .string = usage_percent_bytes }, ",\"minutes\":\"", Hole.decimal, "\",\"reset_at\":", Hole.optional_id, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const UsageWindowJson, out: *std.Io.Writer) !void {
        var text: [usage_percent_bytes]u8 = undefined;
        const percent = std.fmt.bufPrint(&text, "{d:.1}", .{usagePercent(self.value.used_percent)}) catch unreachable;
        try writeShape(out, json_shape, .{ percent, self.value.minutes, self.value.reset_at });
    }
};

pub const UsageWindowWire = struct { used_percent: []const u8, minutes: []const u8, reset_at: ?[]const u8 = null };

pub const UsageReadingJson = struct {
    value: UsageReading,

    pub const openapi_name = "UsageReading";
    pub const json_shape = .{ "{\"observed_at\":\"", Hole.decimal, "\",\"primary\":", Hole{ .optional_json = UsageWindowJson }, ",\"secondary\":", Hole{ .optional_json = UsageWindowJson }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const UsageReadingJson, out: *std.Io.Writer) !void {
        const reading = self.value;
        try writeShape(out, json_shape, .{
            reading.observed_at,
            if (reading.primary) |window| UsageWindowJson{ .value = window } else null,
            if (reading.secondary) |window| UsageWindowJson{ .value = window } else null,
        });
    }
};

pub const host_info_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"host_info\",\"store\":", Hole{ .string = max_store_bytes }, ",\"instance\":\"", Hole{ .hex = @typeInfo(InstanceId).array.len }, "\",\"active_capacity\":\"", Hole.decimal, "\",\"intake_capacity\":\"", Hole.decimal, "\",\"descriptor_limit\":\"", Hole{ .text = Hole.maxBytes(.decimal) }, "\",\"started_at\":\"", Hole.decimal, "\",\"custody_occupied\":\"", Hole.decimal, "\",\"paused\":", Hole.boolean };
    pub const doublewrite = .{ ",\"innodb_doublewrite\":", Hole{ .string = 32 } };
    pub const settings_digest = .{ ",\"settings_digest\":\"", Hole{ .hex = 32 }, "\"" };
    pub const connections_head = ",\"capabilities\":{\"bash\":true,\"connections\":[";
    pub const connection_entry = .{ "{\"name\":\"", Hole{ .text = @import("connection.zig").max_name_bytes }, "\",\"label\":", Hole{ .string = @import("connection.zig").max_label_bytes }, ",\"route\":\"", Hole{ .tag = Route }, "\",\"account\":", Hole{ .optional_json = AccountEmailJson }, ",\"usage\":", Hole{ .optional_json = UsageReadingJson }, "}" };
    pub const connections_tail = "]}}";
    pub const max_bytes = shapeBytes(head) + shapeBytes(doublewrite) + shapeBytes(settings_digest) + shapeBytes(.{connections_head}) +
        provider_route.max_served * shapeBytes(connection_entry) + (provider_route.max_served - 1) + shapeBytes(.{connections_tail});
};
pub const max_host_info_response_bytes: usize = host_info_reply.max_bytes;

pub const model_list_reply = struct {
    pub const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"model_list\",\"connections\":";
    const field = ",\"catalog_status\":\"";
    pub const tail = .{ field, Hole{ .tag = model_list.CatalogStatus }, "\"}" };
    pub const max_bytes = maxBytes(@import("model_catalog.zig").shipped);

    pub fn suffix(status: model_list.CatalogStatus) []const u8 {
        return switch (status) {
            inline else => |value| field ++ @tagName(value) ++ "\"}",
        };
    }

    pub fn maxBytes(facts: []const @import("model_catalog.zig").Entry) usize {
        return head.len + model_list.providersBytes(facts) + shapeBytes(tail);
    }
};
pub const ModelRefreshStatus = @import("model_observation.zig").Status;
pub const ModelRefreshCause = @import("model_observation.zig").Cause;
pub const model_refresh_reply = struct {
    pub const head = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"model_refresh\",\"connections\":";
    pub const tail = .{ ",\"instance\":\"", Hole{ .hex = @typeInfo(InstanceId).array.len }, "\",\"generation\":\"", Hole.decimal, "\",\"status\":\"", Hole{ .tag = ModelRefreshStatus }, "\",\"cause\":\"", Hole{ .tag = ModelRefreshCause }, "\"" } ++ model_list_reply.tail;
    pub fn maxBytes(facts: []const @import("model_catalog.zig").Entry) usize {
        return head.len + model_list.providersBytes(facts) + shapeBytes(tail);
    }
};
pub const tools_reload_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"tools_reload_reply\",\"instance\":\"", Hole{ .hex = @typeInfo(InstanceId).array.len }, "\",\"asked\":[" };
    pub const entry = .{ "{\"server\":", Hole{ .string = @import("tool_record.zig").max_server_bytes }, ",\"generation\":\"", Hole.decimal, "\"}" };
    pub const tail = "]}";
    pub fn maxBytes(servers: usize) usize {
        return shapeBytes(head) + jsonListBytes(servers, shapeBytes(entry)) + tail.len;
    }
};
pub const tools_status_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"tools_status\",\"instance\":\"", Hole{ .hex = @typeInfo(InstanceId).array.len }, "\",\"servers\":[" };
    pub const entry = .{ "{\"server\":", Hole{ .string = @import("tool_record.zig").max_server_bytes }, ",\"state\":\"", Hole{ .tag = @import("mcp/relist.zig").State }, "\",\"last\":\"", Hole{ .tag = @import("mcp/relist.zig").Last }, "\",\"finished\":\"", Hole.decimal, "\",\"tools\":\"", Hole.decimal, "\",\"left_out\":\"", Hole.decimal, "\",\"listen\":\"", Hole{ .tag = @import("mcp/listen.zig").State }, "\"}" };
    pub const tail = "]}";
    pub fn maxBytes(servers: usize) usize {
        return shapeBytes(head) + jsonListBytes(servers, shapeBytes(entry)) + tail.len;
    }
};
pub const host_stop_ack = "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"host_stop_reply\",\"status\":\"acknowledged\"}";
pub const host_drain_reply = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"host_stop_reply\",\"status\":\"draining\",\"until_unix_ms\":\"", Hole.decimal, "\"}" };
pub const host_pause_reply = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"host_pause_reply\",\"paused\":", Hole.boolean, "}" };
pub const max_response_bytes = @max(@max(max_mutation_response_bytes, max_host_info_response_bytes), @max(@max(host_stop_ack.len, shapeBytes(host_drain_reply)), shapeBytes(host_pause_reply)));
comptime {
    std.debug.assert(configuration_reply.max_bytes <= max_response_bytes);
    std.debug.assert(message_reply.max_bytes <= max_response_bytes);
}

pub const max_diagnostic_buffer_bytes = blk: {
    var bytes: usize = max_control_error_response_bytes;
    for (std.meta.tags(CommandKind)) |kind| {
        const reply = command_spec.spec(kind).Reply(Protocol);
        bytes = @max(bytes, maxShapeBytes(.{ reply.accepted, reply.rejected, reply.conflict }));
        if (@hasDecl(reply, "accepted_skills")) bytes = @max(bytes, shapeBytes(reply.accepted_skills));
    }
    break :blk @max(@max(bytes, max_host_info_response_bytes), @max(@max(host_stop_ack.len, shapeBytes(host_drain_reply)), shapeBytes(host_pause_reply)));
};

pub const JsonOut = struct {
    writer: *std.Io.Writer,

    pub fn append(self: JsonOut, value: []const u8) error{BufferTooLarge}!void {
        self.writer.writeAll(value) catch return error.BufferTooLarge;
    }

    pub fn appendFmt(self: JsonOut, comptime format: []const u8, args: anytype) error{BufferTooLarge}!void {
        self.writer.print(format, args) catch return error.BufferTooLarge;
    }

    pub fn appendShape(self: JsonOut, comptime shape: anytype, args: anytype) error{BufferTooLarge}!void {
        writeShape(self.writer, shape, args) catch return error.BufferTooLarge;
    }

    pub fn appendJsonString(self: JsonOut, value: []const u8) error{BufferTooLarge}!void {
        std.json.Stringify.encodeJsonString(value, .{}, self.writer) catch return error.BufferTooLarge;
    }
};

pub fn FixedJsonBuffer(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn render(self: *@This(), comptime renderer: anytype, args: anytype) !void {
            var writer = std.Io.Writer.fixed(self.bytes[self.len..]);
            try @call(.auto, renderer, .{JsonOut{ .writer = &writer }} ++ args);
            self.len += writer.end;
        }

        pub fn append(self: *@This(), value: []const u8) error{BufferTooLarge}!void {
            return self.render(JsonOut.append, .{value});
        }

        pub fn appendFmt(self: *@This(), comptime format: []const u8, args: anytype) error{BufferTooLarge}!void {
            return self.render(JsonOut.appendFmt, .{ format, args });
        }

        pub fn appendShape(self: *@This(), comptime shape: anytype, args: anytype) error{BufferTooLarge}!void {
            comptime if (shapeBytes(shape) > capacity) @compileError("this buffer is too small for the widest value of the shape");
            return self.render(JsonOut.appendShape, .{ shape, args });
        }

        pub fn appendJsonString(self: *@This(), value: []const u8) error{BufferTooLarge}!void {
            return self.render(JsonOut.appendJsonString, .{value});
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const RequestBuffer = FixedJsonBuffer(max_client_request_bytes);
pub const ResponseBuffer = FixedJsonBuffer(max_response_bytes);
pub const DiagnosticBuffer = FixedJsonBuffer(max_diagnostic_buffer_bytes);
pub const CommandObservationBuffer = FixedJsonBuffer(command_observation_reply.max_bytes);

const TestCustody = struct {
    pub const File = struct {};
    pub const Budget = struct {};
    pub const Io = void;
    pub fn release(_: ?File, _: ?Budget, _: u64, _: Io) void {}
};
const Tested = Requests(TestCustody);
const relist = @import("mcp/relist.zig");

fn parseForTest(parser: *Tested.Parser) !Tested.Request {
    var request: Tested.Request = undefined;
    try parser.parse(&request);
    return request;
}

test "Host JSON content type ignores parameters and requires the complete media type" {
    for ([_]struct { value: []const u8, json: bool }{
        .{ .value = "application/json", .json = true },
        .{ .value = "application/json; charset=utf-8", .json = true },
        .{ .value = "Application/JSON;CHARSET=\"UTF-8\"", .json = true },
        .{ .value = "application/json \t;\tcharset=iso-8859-1", .json = true },
        .{ .value = "application/json; x=\"a;\\\"b\"; charset=utf-8", .json = true },
        .{ .value = "application/json;; charset=\"\";", .json = true },
        .{ .value = "", .json = false },
        .{ .value = "text/json; charset=utf-8", .json = false },
        .{ .value = "application/jsonp; charset=utf-8", .json = false },
        .{ .value = "application/json, text/plain", .json = false },
        .{ .value = "application/json; charset", .json = false },
        .{ .value = "application/json; charset =utf-8", .json = false },
        .{ .value = "application/json; charset=", .json = false },
        .{ .value = "application/json; charset=\"utf-8", .json = false },
        .{ .value = "application/json; charset=\"utf-8\"x", .json = false },
        .{ .value = "application/json; charset=\"a\r\"", .json = false },
        .{ .value = "application/json; charset=utf-8, text/plain", .json = false },
    }) |case| {
        try std.testing.expectEqual(case.json, isJsonContentType(case.value));
    }
}

test "semantic digest distinguishes omission, null, and value" {
    var omitted = Tested.ConfigureCommand{};
    try omitted.session.set("s");
    var null_schema = omitted;
    null_schema.configuration.output_schema.state = .explicit_null;
    var value_schema = omitted;
    value_schema.configuration.output_schema.state = .value;
    value_schema.configuration.output_schema.digest = @splat(1);
    try std.testing.expect(!std.mem.eql(u8, &omitted.semanticDigest(), &null_schema.semanticDigest()));
    try std.testing.expect(!std.mem.eql(u8, &null_schema.semanticDigest(), &value_schema.semanticDigest()));
    var efforts: [4]Tested.ConfigureCommand = @splat(omitted);
    efforts[1].configuration.reasoning_effort.state = .explicit_null;
    efforts[2].configuration.reasoning_effort.state = .value;
    try efforts[2].configuration.reasoning_effort.value.set("none");
    efforts[3].configuration.reasoning_effort.state = .value;
    try efforts[3].configuration.reasoning_effort.value.set("high");
    for (efforts, 0..) |command, index| {
        for (efforts[0..index]) |previous|
            try std.testing.expect(!std.mem.eql(u8, &command.semanticDigest(), &previous.semanticDigest()));
    }
}

test "Request Store borrow remains in its active union payload" {
    var requests = [_]Tested.Request{
        .{ .configure = .{} },
        .{ .message = .{} },
        .{ .session_stop = .{} },
        .{ .session_archive = .{} },
        .{ .model_interruption = .{} },
        .{ .observe_command = .{} },
        .{ .read_result = .{} },
        .{ .inspect_session = .{} },
    };
    for (&requests) |*request| switch (request.*) {
        inline else => |*payload| {
            try payload.store.set("x");
            const borrowed = request.store();
            try std.testing.expect(
                @intFromPtr(borrowed.ptr) == @intFromPtr(&payload.store.bytes[0]),
            );
            payload.store.bytes[0] = 'y';
            try std.testing.expectEqualStrings("y", borrowed);
        },
    };
}

test "every request renders as JSON with all of its optional members and with none" {
    const text: []const u8 = "v";
    const no_text: ?[]const u8 = null;
    const id: u64 = 1;
    const some_id: ?u64 = 1;
    const no_id: ?u64 = null;
    const reference: [session_id_bytes]u8 = @splat('a');
    const digest: [32]u8 = @splat(0xab);
    const instance: InstanceId = @splat(0xab);
    const kinds = ActivityPage.Kinds.full;
    const direction: @FieldType(ActivityPage, "direction") = .backward;
    const owner: OwnerJson = .{ .owner = .{ .message = 1 } };
    const page = activity_page_request;
    const search = activity_search_request;
    const inspect = inspect_session_request;
    const list = list_sessions_request;
    const message = message_request;
    const object = .{"{}"};
    const array = .{"[]"};
    const string = .{"\"v\""};
    const rows = .{
        .{ session_stop_request, .{ text, text, text } },
        .{ session_archive_request.all, .{ text, text, text, true } },
        .{ session_archive_request.head ++ session_archive_request.tail, .{ text, text, text } },
        .{ session_retry_request, .{ text, text, text, id } },
        .{ session_pin_request.all, .{ text, text, text, true } },
        .{ session_pin_request.head ++ session_pin_request.tail, .{ text, text, text } },
        .{ model_interruption_request, .{ text, text, text, id, id } },
        .{ permission_decision_request, .{ text, text, text, id, PermissionDecision.allow_once } },
        .{ action_background_request, .{ text, text, text, id } },
        .{ action_stop_request, .{ text, text, text, id } },
        .{ action_publish_request, .{ text, text, text, text } },
        .{ app_call_claim_request, .{ text, text, id, id, text, digest } },
        .{ app_call_result_request, .{ text, text, std.meta.tags(AppCallOutcome)[0], text } },
        .{ history_import_begin_request, .{ text, text, text, text, text, id } },
        .{ history_import_item_request, .{ text, text, id, id, text } },
        .{ history_import_seal_request, .{ text, id, id } },
        .{ observe_command_request.all, .{ text, text, @as(?[]const u8, text) } },
        .{ observe_command_request.all, .{ text, text, no_text } },
        .{ observe_command_request.head ++ observe_command_request.tail, .{ text, text } },
        .{ host_info_request, .{text} },
        .{ host_pause_request, .{ text, true } },
        .{ host_stop_request, .{text} },
        .{ host_drain_request, .{ text, id } },
        .{ skill_suggestions_session_request, .{ text, text, text } },
        .{ skill_suggestions_workspace_request, .{ text, text, text } },
        .{ model_list_request, .{text} },
        .{ model_snapshot_request, .{text} },
        .{ model_refresh_request, .{ text, text } },
        .{ model_resolve_request, .{ text, text, text } },
        .{ model_observe_request, .{ text, text, instance, id } },
        .{ mcp_manage.head ++ object ++ .{"}"}, .{text} },
        .{ tools_reload_request.all, .{text} },
        .{ tools_reload_request.named, .{ text, text } },
        .{ tools_status_request, .{text} },
        .{ read_result_request, .{ text, text } },
        .{ inspect.head ++ inspect.tail, .{ text, text } },
        .{ inspect.head ++ inspect.since ++ inspect.tail, .{ text, text, @as(?[]const u8, text) } },
        .{ inspect.head ++ inspect.since ++ inspect.tail, .{ text, text, no_text } },
        .{ inspect.head ++ inspect.profile ++ inspect.tail, .{ text, text } },
        .{ inspect.head ++ inspect.failed_response ++ inspect.tail, .{ text, text, FailedResponsePart.metadata, id, id } },
        .{ list.all, .{ text, @as(?[]const u8, text), SessionArchiveFilter.archived, id, text, id, reference[0..] } },
        .{ list.head ++ list.tail, .{ text, no_text } },
        .{ list.head ++ list.archived_archive ++ list.cursor ++ list.window ++ list.tail, .{ text, no_text, id, text, id } },
        .{ read_action_request.all, .{ text, text, id, id, id } },
        .{ read_action_request.head ++ read_action_request.tail, .{ text, text, id } },
        .{ read_action_arguments_request, .{ text, text, id } },
        .{ read_action_call_id_request, .{ text, text, id } },
        .{ diagnostics_request.one, .{ text, text, std.meta.tags(diagnostic_key.Owner)[0], id, id } },
        .{ diagnostics_request.list, .{ text, text, @as(?[]const u8, text) } },
        .{ diagnostics_request.list, .{ text, text, no_text } },
        .{ session_search_request.head ++ session_search_request.start, .{ text, text, std.enums.EnumSet(session_search.Kind).full, std.meta.tags(session_search.Archive)[0], id } },
        .{ session_search_request.head ++ session_search_request.continuation, .{ text, text } },
        .{ search.all, .{ text, text, text, kinds, some_id, some_id, id } },
        .{ search.all, .{ text, text, text, kinds, no_id, no_id, id } },
        .{ search.head ++ search.tail, .{ text, text, text } },
        .{ page.all, .{ text, text, some_id, id, some_id, direction, kinds, id, ActivityPage.View.expanded, @as(?[]const u8, text) } },
        .{ page.head ++ page.tail, .{ text, text, no_id, id, no_id, direction, kinds, id } },
        .{ public_parts_request, .{ text, text, owner } },
        .{ public_part_content_request.all, .{ text, text, owner, id, id } },
        .{ public_part_content_request.head ++ public_part_content_request.tail, .{ text, text, owner, id, id } },
        .{ activity_content_request.all, .{ text, text, id, id, id } },
        .{ activity_content_request.head ++ activity_content_request.tail, .{ text, text, id, id } },
        .{ configure_request.head ++ object ++ configure_request.reload_skills ++ configure_request.require_model ++ configure_request.preset ++ configure_request.tail, .{ text, text, text, text } },
        .{ configure_request.head ++ object ++ configure_request.tail, .{ text, text, text } },
        .{ message.head ++ message.configuration ++ object ++ message.text ++ string ++ message.text_tail ++ message.require_model ++ message.tail, .{ text, text, text } },
        .{ message.head ++ message.parts ++ array ++ message.require_model ++ message.tail, .{ text, text, text } },
        .{ message.head ++ message.text ++ string ++ message.text_tail ++ message.tail, .{ text, text, text } },
    };
    inline for (rows, 0..) |row, index| {
        errdefer std.debug.print("row {d}\n", .{index});
        var buffer: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try writeShape(&out, row[0], row[1]);
        try std.testing.expect(try std.json.validate(std.testing.allocator, out.buffered()));
    }
}

test "every JSON hole renders its widest value at exactly its bound" {
    const Choice = enum { no, longest };
    const max = std.math.maxInt(u64);
    const nested: WorkInterruptJson = .{ .turn = max, .operation = max };
    const rows = .{
        .{ Hole.boolean, false },
        .{ Hole.decimal, @as(u64, max) },
        .{ Hole.optional_id, @as(?u64, max) },
        .{ Hole{ .tag = Choice }, Choice.longest },
        .{ Hole{ .optional_tag = Choice }, @as(?Choice, .longest) },
        .{ Hole{ .tag_set = Choice }, std.enums.EnumSet(Choice).full },
        .{ Hole{ .string = 3 }, "\x01\x01\x01" },
        .{ Hole{ .optional_string = 3 }, @as(?[]const u8, "\x01\x01\x01") },
        .{ Hole{ .text = 3 }, "abc" },
        .{ Hole{ .hex = 2 }, [2]u8{ 0xff, 0xff } },
        .{ Hole{ .json = WorkInterruptJson }, nested },
        .{ Hole{ .optional_json = WorkInterruptJson }, @as(?WorkInterruptJson, nested) },
    };
    comptime for (std.meta.tags(std.meta.Tag(Hole))) |kind| {
        for (rows) |row| {
            if (row[0] == kind) break;
        } else @compileError("no widest value for JSON hole " ++ @tagName(kind));
    };
    inline for (rows) |row| {
        var buffer: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try writeShape(&out, .{row[0]}, .{row[1]});
        try std.testing.expectEqual(comptime Hole.maxBytes(row[0]), out.end);
    }
}

fn expectWidest(value: anytype) !void {
    const T = @TypeOf(value);
    var buffer: [T.max_json_bytes]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try value.writeJson(&out);
    try std.testing.expectEqual(T.max_json_bytes, out.end);
}

test "tool lines, hosted actions and left-out lists fit their hand-written bounds" {
    const max = std.math.maxInt(u64);
    var line: ToolLine = .{ .link = .{ .at = 1, .peer = .{ .session = .{}, .label = .{} } } };
    try line.words.set(&@as([max_tool_description_bytes]u8, @splat(1)));
    try line.link.?.peer.session.set(&@as([max_session_bytes]u8, @splat(1)));
    try line.link.?.peer.label.set(&@as([max_label_bytes]u8, @splat(1)));
    try expectWidest(ToolLineJson{ .value = line });

    const text: content_value.Reference = .{ .length = max, .digest = @splat(0xff) };
    const Action = @import("hosted_action.zig").HostedAction;
    var longest = std.meta.tags(Action)[0];
    for (std.meta.tags(Action)) |kind| if (@tagName(kind).len > @tagName(longest).len) {
        longest = kind;
    };
    var hosted: ActivityItem.HostedAction = .{ .kind = longest, .targets_total = max, .pattern = .{ .text = text } };
    while (hosted.targets.len < HostedActionJson.max_served) try hosted.targets.append(.{ .text = text });
    try expectWidest(HostedActionJson{ .value = hosted });

    const references: [session_list_page_size]change_ring.Id = @splat(@splat('z'));
    var buffer: [LeftOutJson.max_json_bytes]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try (LeftOutJson{ .references = &references }).writeJson(&out);
}

test "fixed JSON buffers preserve control bytes and enforce capacity" {
    var response: ResponseBuffer = .{};
    try response.appendJsonString("\x00\x1f\"\\\n\r\t\x08\x0c\xc3\xa9");
    try std.testing.expectEqualStrings("\"\\u0000\\u001f\\\"\\\\\\n\\r\\t\\b\\f\xc3\xa9\"", response.slice());
    response.len = response.bytes.len - 2;
    try response.appendJsonString("");
    try std.testing.expectEqual(response.bytes.len, response.len);
    try std.testing.expectError(error.BufferTooLarge, response.appendJsonString("x"));
}

test "an activity page names its kinds once each, in order, and a limit from 1 to 16" {
    const cases = [_]struct { body: []const u8, view: ActivityPage.View = .raw, failure: ?anyerror = null }{
        .{ .body = "[\"admission\",\"user\",\"assistant\",\"tool_result\",\"hosted_call\",\"turn_ended\",\"stop\",\"received\",\"session_changed\"],\"limit\":\"1\",\"view\":\"grouped\"", .view = .grouped },
        .{ .body = "[\"admission\",\"user\",\"assistant\",\"tool_result\",\"hosted_call\",\"turn_ended\",\"stop\",\"received\",\"session_changed\"],\"limit\":\"1\",\"view\":\"expanded\"", .view = .expanded },
        .{ .body = "[\"admission\"],\"limit\":\"1\",\"view\":\"grouped\"", .failure = error.InvalidCursor },
        .{ .body = "[\"user\"],\"limit\":\"1\",\"view\":\"fold\"", .failure = error.InvalidCursor },
        .{ .body = "[\"admission\"],\"limit\":\"1\"" },
        .{ .body = "[\"admission\",\"received\"],\"limit\":\"16\"" },
        .{ .body = "[\"received\",\"approval_requested\"],\"limit\":\"1\"" },
        .{ .body = "[\"received\",\"admission\"],\"limit\":\"1\"", .failure = error.InvalidJsonShape },
        .{ .body = "[\"user\",\"user\"],\"limit\":\"1\"", .failure = error.InvalidJsonShape },
        .{ .body = "[\"unknown\"],\"limit\":\"1\"", .failure = error.InvalidCursor },
        .{ .body = "[],\"limit\":\"1\"", .failure = error.InvalidCursor },
        .{ .body = "[\"user\"],\"limit\":\"0\"", .failure = error.InvalidCursor },
        .{ .body = "[\"user\"],\"limit\":\"17\"", .failure = error.InvalidCursor },
        .{ .body = "[\"user\"],\"limit\":\"256\"", .failure = error.InvalidCursor },
    };
    for (cases) |case| {
        var buffer: [512]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_page\",\"store\":\"s\",\"session\":\"x\",\"end\":null,\"position\":\"0\",\"ordinal\":null,\"direction\":\"forward\",\"kinds\":{s}}}", .{case.body});
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
        } else {
            const request = try parseForTest(&parser);
            try std.testing.expect(request == .activity_page);
            try std.testing.expectEqual(case.view, request.activity_page.view);
        }
    }
}

test "configuration token heuristics and effort parse sparsely and bind idempotency" {
    const longest_label: [max_label_bytes]u8 = @splat('x');
    const overlong_label: [max_label_bytes + 1]u8 = @splat('x');
    const cases = [_]struct { fields: []const u8, field: ?[]const u8 = null, value: ?[]const u8 = null, failure: ?anyerror = null }{
        .{ .fields = "" },
        .{ .fields = "\"compactAt\":100000", .field = "compaction_trigger", .value = "100000" },
        .{ .fields = "\"outputReservation\":16384", .field = "output_reservation", .value = "16384" },
        .{ .fields = "\"compactAt\":0", .field = "compaction_trigger", .value = "0" },
        .{ .fields = "\"outputReservation\":9223372036854775808", .field = "output_reservation", .value = "9223372036854775808" },
        .{ .fields = "\"compactAt\":null", .field = "compaction_trigger" },
        .{ .fields = "\"outputReservation\":null", .field = "output_reservation" },
        .{ .fields = "\"compactAt\":\"100000\"", .failure = error.InvalidJsonShape },
        .{ .fields = "\"compactAt\":123456789012345678901", .failure = error.ValueTooLong },
        .{ .fields = "\"compactAt\":01", .failure = error.InvalidJsonShape },
        .{ .fields = "\"compactAt\":1.5", .failure = error.InvalidJsonShape },
        .{ .fields = "\"compactAt\":1e3", .failure = error.InvalidJsonShape },
        .{ .fields = "\"context_capacity\":null", .failure = error.UnexpectedField },
        .{ .fields = "\"outputReservation\":null,\"outputReservation\":null", .failure = error.UnexpectedField },
        .{ .fields = "\"effort\":\"high\"", .field = "reasoning_effort", .value = "high" },
        .{ .fields = "\"effort\":\"none\"", .field = "reasoning_effort", .value = "none" },
        .{ .fields = "\"effort\":null", .field = "reasoning_effort" },
        .{ .fields = "\"effort\":\"ultra\"", .field = "reasoning_effort", .value = "ultra" },
        .{ .fields = "\"effort\":null,\"effort\":null", .failure = error.UnexpectedField },
        .{ .fields = "\"label\":\"Review PR 412\"", .field = "label", .value = "Review PR 412" },
        .{ .fields = "\"label\":null", .field = "label" },
        .{ .fields = "\"label\":\"" ++ longest_label ++ "\"", .field = "label", .value = &longest_label },
        .{ .fields = "\"label\":\"" ++ overlong_label ++ "\"", .failure = error.ValueTooLong },
        .{ .fields = "\"label\":null,\"label\":null", .failure = error.UnexpectedField },
    };
    var omitted_digest: [32]u8 = undefined;
    for (cases, 0..) |case, index| {
        var buffer: [2048]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"store\",\"key\":\"key\",\"session\":\"session\",\"configuration\":{{{s}}}}}", .{case.fields});
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const command = (try parseForTest(&parser)).configure;
        inline for (.{ "compaction_trigger", "output_reservation", "reasoning_effort", "label" }) |name| {
            if (case.field != null and std.mem.eql(u8, case.field.?, name)) {
                const field = @field(command.configuration, name);
                if (case.value) |value| try std.testing.expectEqualStrings(value, field.value.slice()) else try std.testing.expectEqual(FieldState.explicit_null, field.state);
            }
        }
        const digest = command.semanticDigest();
        if (index == 0) omitted_digest = digest else try std.testing.expect(!std.mem.eql(u8, &omitted_digest, &digest));
    }
}

test "configuration provider value preserves exact spelling and omission" {
    const cases = [_]struct { field: []const u8, expected: ?[]const u8, suffix: []const u8 = "", failure: ?anyerror = null }{
        .{ .field = "", .expected = null },
        .{ .field = "\"codex\"", .expected = "codex" },
        .{ .field = "\"c\\u006fdex\"", .expected = "codex" },
        .{ .field = "\"codex\"", .expected = "codex", .suffix = ",\"require_model\":true" },
        .{ .field = "\"Codex\"", .expected = "Codex" },
        .{ .field = "\"other\"", .expected = "other" },
        .{ .field = "\"anthropic\"", .expected = "anthropic" },
        .{ .field = "\"12345678901234567\"", .expected = null, .failure = error.ValueTooLong },
        .{ .field = "null", .expected = null, .failure = error.InvalidFieldState },
    };
    var omitted_digest: [32]u8 = undefined;
    var codex_digest: [32]u8 = undefined;
    for (cases, 0..) |case, index| {
        var buffer: [1024]u8 = undefined;
        const json = try std.fmt.bufPrint(
            &buffer,
            "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"store\",\"key\":\"key\",\"session\":\"session\",\"configuration\":{{{s}{s}}}{s}}}",
            .{ if (case.field.len == 0) "" else "\"connection\":", case.field, case.suffix },
        );
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const request = try parseForTest(&parser);
        try std.testing.expectEqual(index == 3, request.configure.require_model);
        const field = request.configure.configuration.provider;
        if (case.expected) |value| {
            try std.testing.expectEqual(FieldState.value, field.state);
            try std.testing.expectEqualStrings(value, field.value.slice());
        } else try std.testing.expectEqual(FieldState.omitted, field.state);
        const digest = request.configure.semanticDigest();
        if (index == 0) omitted_digest = digest else if (index == 1) codex_digest = digest;
        if (index == 2) try std.testing.expectEqualSlices(u8, &codex_digest, &digest);
        if (index > 2) try std.testing.expect(!std.mem.eql(u8, &codex_digest, &digest));
    }
    try std.testing.expect(!std.mem.eql(u8, &omitted_digest, &codex_digest));
}

test "configuration tools and loaded tools are tool names, sorted, each once" {
    const cases = [_]struct { value: []const u8, names: []const u8 = "", count: u8 = 0, failure: ?anyerror = null }{
        .{ .value = "[]" },
        .{ .value = "[\"bash\"]", .names = "bash", .count = 1 },
        .{ .value = "[\"web_search\"]", .names = "web_search", .count = 1 },
        .{ .value = "[\"bash\",\"web_search\"]", .names = "bash web_search", .count = 2 },
        .{ .value = "[\"b\\u0061sh\"]", .names = "bash", .count = 1 },
        .{ .value = "[\"edit\"]", .names = "edit", .count = 1 },
        .{ .value = "[\"Bash\",\"bash\"]", .names = "Bash bash", .count = 2 },
        .{ .value = "[\"bash\",\"edit\"]", .names = "bash edit", .count = 2 },
        .{ .value = "[\"\"]", .failure = error.InvalidToolName },
        .{ .value = "[\"web search\"]", .failure = error.InvalidToolName },
        .{ .value = "[\"bash.v2\"]", .failure = error.InvalidToolName },
        .{ .value = "[\"" ++ @as([65]u8, @splat('x')) ++ "\"]", .failure = error.InvalidToolName },
        .{ .value = "[\"bash\",\"bash\"]", .failure = error.InvalidJsonShape },
        .{ .value = "[\"web_search\",\"bash\"]", .names = "bash web_search", .count = 2 },
        .{ .value = "[\"bash\",\"web_search\",\"bash\"]", .failure = error.InvalidJsonShape },
    };
    inline for (.{ "tools", "loaded_tools" }) |field_name| {
        for (cases) |case| {
            var buffer: [1024]u8 = undefined;
            const spec_name = if (comptime std.mem.eql(u8, field_name, "loaded_tools")) "loadedTools" else "tools";
            const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"store\",\"key\":\"key\",\"session\":\"session\",\"configuration\":{{\"" ++ spec_name ++ "\":{s}}}}}", .{case.value});
            var source: MetadataSource = .{ .input = json };
            var parser = Tested.Parser{ .source = &source };
            if (case.failure) |failure| {
                try std.testing.expectError(failure, parseForTest(&parser));
            } else {
                const request = try parseForTest(&parser);
                try std.testing.expectEqual(case.count, @field(request.configure.configuration, field_name).count);
                try std.testing.expectEqualStrings(case.names, @field(request.configure.configuration, field_name).names.slice());
            }
        }
    }
}

test "a tools list holds at most 128 names and 4096 name bytes" {
    var names: [max_tools + 1][3]u8 = undefined;
    var many: ToolsField = .{ .state = .value };
    for (&names, 0..) |*name, index| {
        name.* = .{ 'a' + @as(u8, @intCast(index / 26 / 26)), 'a' + @as(u8, @intCast(index / 26 % 26)), 'a' + @as(u8, @intCast(index % 26)) };
        if (index < max_tools) try many.append(name) else try std.testing.expectError(error.InvalidJsonShape, many.append(name));
    }
    try std.testing.expectEqual(@as(u8, max_tools), many.count);

    var long: ToolsField = .{ .state = .value };
    var name: [max_tool_name_bytes]u8 = @splat('a');
    for (0..max_tool_list_name_bytes / max_tool_name_bytes) |index| {
        name[name.len - 1] = 'A' + @as(u8, @intCast(index % 26));
        name[name.len - 2] = 'A' + @as(u8, @intCast(index / 26));
        try long.append(&name);
    }
    try std.testing.expectEqual(@as(usize, max_tool_list_name_bytes) + long.count - 1, long.names.len);
    try std.testing.expectError(error.InvalidJsonShape, long.append("z"));
    var iterator = long.iterator();
    var seen: usize = 0;
    while (iterator.next()) |each| : (seen += 1) try std.testing.expectEqual(max_tool_name_bytes, each.len);
    try std.testing.expectEqual(@as(usize, long.count), seen);
}

test "Session inspection selects a closed report profile or exact failed response stream" {
    const cases = [_]struct { json: []const u8, expected: ?ReportProfile, failed_response: ?FailedResponseExport = null }{
        .{
            .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"store\",\"session\":\"session\"}",
            .expected = .current,
        },
        .{
            .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"store\",\"session\":\"session\",\"profile\":\"full\"}",
            .expected = .full,
        },
        .{
            .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"store\",\"session\":\"session\",\"profile\":\"current\"}",
            .expected = null,
        },
        .{
            .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"store\",\"session\":\"session\",\"failed_response\":\"body\",\"operation\":\"106\",\"attempt\":\"1\"}",
            .expected = .current,
            .failed_response = .{ .operation = 106, .attempt = 1, .part = .body },
        },
        .{
            .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"store\",\"session\":\"session\",\"failed_response\":\"metadata\",\"operation\":\"42\",\"attempt\":\"3\"}",
            .expected = .current,
            .failed_response = .{ .operation = 42, .attempt = 3, .part = .metadata },
        },
    };
    for (cases) |case| {
        var source: MetadataSource = .{ .input = case.json };
        var parser = Tested.Parser{ .source = &source };
        if (case.expected) |expected| {
            const request = try parseForTest(&parser);
            try std.testing.expectEqual(expected, request.inspect_session.profile);
            try std.testing.expectEqual(case.failed_response, request.inspect_session.failed_response);
        } else {
            try std.testing.expectError(error.UnknownReportProfile, parseForTest(&parser));
        }
    }
}

test "Session listing wire distinguishes all, exact workspace, continuation, since and invalid cursor" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"before\":\"0\"";
    const since = ",\"since\":\"abababababababababababababababab.42\"";
    const Case = struct { json: []const u8, workspace: ?[]const u8 = null, archive: SessionArchiveFilter = .active, before: u64 = 0, since: ?u64 = null, through: ?u64 = null, failure: ?anyerror = null };
    const cases = [_]Case{
        .{ .json = head ++ "}" },
        .{ .json = head ++ ",\"archive\":\"active\"}" },
        .{ .json = head ++ ",\"archive\":\"archived\"}", .archive = .archived },
        .{ .json = head ++ ",\"archive\":\"all\"}", .archive = .all },
        .{ .json = head ++ ",\"archive\":\"archiving\"}", .failure = error.InvalidArchiveFilter },
        .{ .json = head ++ ",\"archive\":null}", .failure = error.InvalidJsonShape },

        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":\"/a\\u0001b\",\"before\":\"12\"}", .workspace = "/a\x01b", .before = 12 },
        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"before\":\"9223372036854775808\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ since ++ "}", .since = 42 },
        .{ .json = head ++ since ++ ",\"through\":\"48\",\"after_reference\":\"k7m2qx\"}", .since = 42, .through = 48 },
        .{ .json = head ++ since ++ ",\"through\":\"42\",\"after_reference\":\"k7m2qx\"}", .since = 42, .through = 42 },
        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"before\":\"12\"" ++ since ++ "}", .failure = error.InvalidCursor },
        .{ .json = head ++ since ++ ",\"through\":\"41\",\"after_reference\":\"k7m2qx\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ since ++ ",\"through\":\"48\",\"after_reference\":\"k7m2qX\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ since ++ ",\"through\":\"48\",\"after_reference\":\"k7m2q\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"since\":\"ABABABABABABABABABABABABABABABAB.42\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"since\":\"abababababababababababababababab.042\"}", .failure = error.InvalidCursor },
    };
    for (cases) |case| {
        var source: MetadataSource = .{ .input = case.json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const request = (try parseForTest(&parser)).list_sessions;
        try std.testing.expectEqual(case.archive, request.archive);
        try std.testing.expectEqual(case.before, request.before);
        if (case.workspace) |workspace| try std.testing.expectEqualStrings(workspace, request.workspace.?.slice()) else try std.testing.expect(request.workspace == null);
        try std.testing.expectEqual(case.since, if (request.since) |token| token.generation else null);
        if (request.since) |token| try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xab)), &token.instance);
        try std.testing.expectEqual(case.through, if (request.changed) |changed| changed.through else null);
        if (request.changed) |changed| try std.testing.expectEqualStrings("k7m2qx", &changed.after_reference);
    }
}

test "Archived window wire: the window and its row limit decode both ways, refuse other combinations, and rows and tails encode" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"archive\":\"archived\",\"before\":\"0\"";
    const Case = struct { json: []const u8, window: ?session_list.ArchivedWindow = null, failure: ?anyerror = null };
    const cases = [_]Case{
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"12\"}", .window = .{ .cursor = .head, .rows = 12 } },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"1\"}", .window = .{ .cursor = .head, .rows = 1 } },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"40\"}", .window = .{ .cursor = .head, .rows = session_list.max_window_rows } },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"0\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"41\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"256\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"head\",\"limit\":\"012\"}", .failure = error.InvalidIdentity },
        .{ .json = head ++ ",\"window\":\"head\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"tail\",\"limit\":\"12\"}", .window = .{ .cursor = .tail, .rows = 12 } },
        .{ .json = head ++ ",\"window\":\"below:12\",\"limit\":\"12\"}", .window = .{ .cursor = .{ .below = 12 }, .rows = 12 } },
        .{ .json = head ++ ",\"window\":\"above:9223372036854775807\",\"limit\":\"12\"}", .window = .{ .cursor = .{ .above = std.math.maxInt(i64) }, .rows = 12 } },
        .{ .json = head ++ ",\"window\":\"below:0\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"below:012\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"below:\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"sideways:4\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"window\":\"above:9223372036854775808\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"archive\":\"active\",\"before\":\"0\",\"window\":\"head\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":\"/a\",\"archive\":\"archived\",\"before\":\"0\",\"window\":\"head\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"list_sessions\",\"store\":\"s\",\"workspace\":null,\"archive\":\"archived\",\"before\":\"12\",\"window\":\"head\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
        .{ .json = head ++ ",\"since\":\"abababababababababababababababab.42\",\"window\":\"head\",\"limit\":\"12\"}", .failure = error.InvalidCursor },
    };
    for (cases) |case| {
        var source: MetadataSource = .{ .input = case.json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const request = (try parseForTest(&parser)).list_sessions;
        try std.testing.expectEqualDeep(case.window, request.window);
    }

    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    const cursors = [_]session_list.ArchivedCursor{ .head, .tail, .{ .below = 77 }, .{ .above = 1 } };
    for (cursors, 0..) |cursor, at| {
        const rows: u8 = @intCast(1 + at * 13);
        out.end = 0;
        var text: [session_list.archived_cursor_text_bytes]u8 = undefined;
        try writeShape(&out, list_sessions_request.head ++ list_sessions_request.archive ++ list_sessions_request.cursor ++ list_sessions_request.window ++ list_sessions_request.tail, .{
            "s", @as(?[]const u8, null), SessionArchiveFilter.archived, @as(u64, 0), session_list.formatArchivedCursor(cursor, &text), @as(u64, rows),
        });
        var source: MetadataSource = .{ .input = out.buffered() };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).list_sessions;
        try std.testing.expectEqualDeep(session_list.ArchivedWindow{ .cursor = cursor, .rows = rows }, request.window.?);
    }

    var row_buffer: [512]u8 = undefined;
    var row_out = std.Io.Writer.fixed(&row_buffer);
    const digest: [32]u8 = @splat(0);
    const row: ArchivedRow.Fields = .{
        .reference = "k7m2qx",
        .archive_seq = 42,
        .stopped_at = 1700,
        .label = null,
        .first = .{ .position = 3, .admission = 7, .admitted_at = 90, .sender = null, .content = .{ .value = .{ .text = .{ .length = 5, .digest = digest } } } },
        .first_prefix = "hello",
    };
    try row.writeJson(&row_out);
    try std.testing.expectEqualStrings(
        "{\"reference\":\"k7m2qx\",\"archive_seq\":\"42\",\"stopped_at\":\"1700\",\"label\":null,\"first\":{\"position\":\"3\",\"admission\":\"7\",\"admitted_at\":\"90\",\"sender\":null,\"content\":{\"type\":\"text\",\"bytes\":\"5\",\"sha256\":\"" ++
            @as([64]u8, @splat('0')) ++ "\"}},\"first_prefix\":\"hello\",\"unreadable\":false}",
        row_out.buffered(),
    );
    comptime std.debug.assert(ArchivedRow.Fields.max_json_bytes <= session_list.ArchivedRow.max_json_bytes);
}

test "a client command cannot take a key Rui keeps for its own commands" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_stop\",\"store\":\"s\",\"key\":";
    const cases = [_]struct { key: []const u8, failure: ?anyerror }{
        .{ .key = "\"rui.core/stop/abcdef/ghjkmn/3\"", .failure = error.ReservedCommandKey },
        .{ .key = "\"rui.core/message_agent/1\"", .failure = error.ReservedCommandKey },
        .{ .key = "\"rui.core\"", .failure = null },
        .{ .key = "\"my/rui.core/stop\"", .failure = null },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{s}{s},\"session\":\"peer\"}}", .{ head, case.key });
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| try std.testing.expectError(failure, parseForTest(&parser)) else _ = try parseForTest(&parser);
    }
}

test "optional setting replay binds the field even for equal content and clears" {
    const clear = Tested.ContentField{ .state = .explicit_null };
    const object = Tested.ContentField{ .state = .value, .length = 2, .digest = contentDigest("{}") };
    const list = Tested.ContentField{ .state = .value, .length = 2, .digest = contentDigest("[]") };
    const inputs = [_]Tested.Configuration{
        .{},
        .{ .app_tools = clear },
        .{ .compaction_instructions = clear },
        .{ .metadata = clear },
        .{ .app_tools = clear, .metadata = clear },
        .{ .app_tools = clear, .compaction_instructions = clear },
        .{ .compaction_instructions = clear, .metadata = clear },
        .{ .compaction_instructions = object },
        .{ .metadata = object },
        .{ .app_tools = list },
        .{ .compaction_instructions = list },
    };
    var identities: [inputs.len]struct { configure: [32]u8, message: [32]u8, preset: [32]u8 } = undefined;
    for (&inputs, &identities, 0..) |*input, *identity, i| {
        var configure: Tested.ConfigureCommand = .{ .configuration = input.*, .preset = .{} };
        try configure.preset.?.set("base");
        const message: Tested.MessageCommand = .{ .configuration = input.* };
        identity.* = .{ .configure = configure.semanticDigest(), .message = message.semanticDigest(), .preset = configure.presetRequestDigest() };
        for (identities[0..i]) |prior| {
            try std.testing.expect(!std.mem.eql(u8, &prior.configure, &identity.configure));
            try std.testing.expect(!std.mem.eql(u8, &prior.message, &identity.message));
            try std.testing.expect(!std.mem.eql(u8, &prior.preset, &identity.preset));
        }
    }
}

test "optional setting replay keeps unambiguous historical bindings" {
    var configure: Tested.ConfigureCommand = .{};
    configure.configuration.loaded_tools = try .of(&.{"bash"});
    try std.testing.expectEqualStrings("8b02372a4df8752f17af4502c50ef12d2dd153cedfaba3d98d98d46a5b4911d7", &std.fmt.bytesToHex(configure.semanticDigest(), .lower));
    const clear = Tested.ContentField{ .state = .explicit_null };
    configure.configuration = .{ .app_tools = clear, .compaction_instructions = clear, .metadata = clear };
    try std.testing.expectEqualStrings("8f252bccf74b92504fb9d7a5d8d02bbc5657562a3965f88ac150aca650ea1f85", &std.fmt.bytesToHex(configure.semanticDigest(), .lower));
    inline for (.{ "app_tools", "compaction_instructions", "metadata" }) |name| {
        var pair = configure;
        @field(pair.configuration, name).state = .omitted;
        try std.testing.expect(!std.mem.eql(u8, "e31c739b3f31a957bb8e3b17bf07691c405e813ef274f01b4d6d5847d26c32a9", &std.fmt.bytesToHex(pair.semanticDigest(), .lower)));
        var single: Tested.ConfigureCommand = .{};
        @field(single.configuration, name) = clear;
        try std.testing.expect(!std.mem.eql(u8, "a252baeac1b69d43cc8e3064e97176e030ad643cf15e65b7ab055e5feda1b4c0", &std.fmt.bytesToHex(single.semanticDigest(), .lower)));
    }
}

test "omitted loaded tools preserve pre-T4a Configure and creating Message digests" {
    var configure: Tested.ConfigureCommand = .{};
    try std.testing.expectEqualStrings("e983bd4a7dce4a1ec777d065815928f654ac824dc57a57b397b8f78e7a4ede3a", &std.fmt.bytesToHex(configure.semanticDigest(), .lower));
    var message: Tested.MessageCommand = .{ .configuration = .{} };
    message.text = .{ .state = .value, .length = 2, .digest = contentDigest("go") };
    try std.testing.expectEqualStrings("6a5d7d992947a0b1aa248f637301465737871a6f69a24c3f0d9f027bce889f7d", &std.fmt.bytesToHex(message.semanticDigest(), .lower));
    const previous = configure.semanticDigest();
    configure.configuration.loaded_tools = try .of(&.{});
    try std.testing.expect(!std.mem.eql(u8, &previous, &configure.semanticDigest()));
    const empty = configure.semanticDigest();
    configure.configuration.loaded_tools = try .of(&.{"bash"});
    try std.testing.expect(!std.mem.eql(u8, &empty, &configure.semanticDigest()));
}

test "SessionRow borrowed fields preserve offered tool names" {
    const fields: SessionRow.Fields = .{
        .reference = "peer",
        .workspace = "/w",
        .provider = connection.Name.parse("codex").?,
        .model = "model",
        .tools = "[\"bash\",\"offered_tool\"]",
        .permission_mode = .ask,
        .parent = null,
        .label = null,
        .created_at = 1,
        .state_change_at = 1,
        .subtree_state_change_at = 1,
        .descendant_count = 0,
        .descendant_needs_you_count = 0,
        .revision = 0,
        .end = 0,
        .first_message = null,
        .work = &.{},
        .peers = &.{},
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try fields.writeJson(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"tools\":[\"bash\",\"offered_tool\"]") != null);
    try std.testing.expect(out.written().len <= SessionRow.max_json_bytes);
}

test "protocol sparse creation preserves all omitted settings independent of field order" {
    const fields = .{
        .{ "\"model\":\"model\"", "model" },
        .{ "\"compactAt\":null", "compaction_trigger" },
        .{ "\"tools\":[]", "tools" },
        .{ "\"loadedTools\":[]", "loaded_tools" },
        .{ "\"permissionMode\":\"ask\"", "permission_mode" },
        .{ "\"effort\":null", "reasoning_effort" },
    };
    const members = [_][]const u8{ fields[0][0], fields[1][0], fields[2][0], fields[3][0], fields[4][0], fields[5][0] };
    inline for (.{ "configure", "message" }) |kind| {
        for (0..64) |present| {
            for ([_]bool{ false, true }) |reverse| {
                var buffer: [2048]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buffer);
                try writer.writeAll("{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"" ++ kind ++ "\",\"store\":\"s\",\"key\":\"k\",\"configuration\":{");
                var comma = false;
                for (0..members.len) |index| {
                    const field = if (reverse) members.len - index - 1 else index;
                    if (present & (@as(usize, 1) << @intCast(field)) == 0) continue;
                    if (comma) try writer.writeByte(',');
                    try writer.writeAll(members[field]);
                    comma = true;
                }
                try writer.writeAll("},\"session\":\"\"");
                if (comptime std.mem.eql(u8, kind, "message"))
                    try writer.writeAll(",\"text\":{\"state\":\"value\",\"value\":\"\"}");
                try writer.writeByte('}');
                var source: MetadataSource = .{ .input = writer.buffered() };
                const captured: Tested.ContentField = .{ .state = .value, .length = 3, .digest = contentDigest("abc") };
                var parser: Tested.Parser = .{ .source = &source, .captured = &.{captured} };
                const request = try parseForTest(&parser);
                const configuration = if (comptime std.mem.eql(u8, kind, "message")) &request.message.configuration.? else &request.configure.configuration;
                inline for (fields, 0..) |field, index| {
                    const expected: FieldState = if (present & (@as(usize, 1) << index) == 0) .omitted else if (index == 1 or index == 5) .explicit_null else .value;
                    const name = field[1];
                    try std.testing.expectEqual(expected, @field(configuration, name).state);
                }
            }
        }
    }
}

test "activity search wire validates query and paired backward cursor" {
    const cases = [_]struct { fields: []const u8, failure: ?anyerror = null }{
        .{ .fields = "\"query\":\"start_agent\"" },
        .{ .fields = "\"query\":\"雪\",\"before_position\":\"1\",\"before_ordinal\":\"0\",\"kinds\":[\"call\"],\"limit\":\"1\"" },
        .{ .fields = "\"query\":\"\"", .failure = error.InvalidCursor },
        .{ .fields = "\"query\":\"x\",\"before_position\":\"0\"", .failure = error.InvalidCursor },
        .{ .fields = "\"query\":\"x\",\"before_ordinal\":\"0\"", .failure = error.InvalidCursor },
        .{ .fields = "\"query\":\"x\",\"kinds\":[]", .failure = error.InvalidCursor },
        .{ .fields = "\"query\":\"x\",\"limit\":\"17\"", .failure = error.InvalidCursor },
        .{ .fields = "\"query\":\"x\",\"query\":\"y\"", .failure = error.UnexpectedField },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_search\",\"store\":\"s\",\"session\":\"x\",{s}}}", .{case.fields});
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
        } else {
            const request = try parseForTest(&parser);
            try std.testing.expect(request == .activity_search);
        }
    }
}

test "WIR-1 wire_object_grammar" {
    const v = "{\"version\":\"" ++ wire_version ++ "\",";
    const message = v ++ "\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",";
    const inspect = v ++ "\"kind\":\"inspect_session\",\"store\":\"s\",\"session\":\"peer\",";
    const content = v ++ "\"kind\":\"activity_content\",\"store\":\"s\",\"session\":\"peer\",";
    const configure = v ++ "\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"peer\",\"configuration\":{";
    const since = "\"since\":\"abababababababababababababababab.42.k7m2qx\"";
    const value = "{\"state\":\"value\",\"value\":\"\"}";
    const i64_past = "\"9223372036854775808\"";
    const cases = [_]struct { json: []const u8, failure: ?anyerror = null, route: ?Kind = null }{
        .{ .json = "{\"version\":\"" ++ other_wire_version ++ "\",\"kind\":\"host_info\",\"store\":\"s\"}", .failure = error.WrongWireVersion },
        .{ .json = v ++ "\"kind\":\"host_info\",\"store\":\"s\"}" },
        .{ .json = v ++ "\"kind\":\"host_info\"}", .failure = error.MissingField },
        .{ .json = "{\"kind\":\"host_info\",\"store\":\"s\"}", .failure = error.MissingField },
        .{ .json = v ++ "\"store\":\"s\"}", .failure = error.MissingField },
        .{ .json = v ++ "\"kind\":\"host_info\",\"store\":\"s\"}", .failure = error.RouteKindMismatch, .route = .host_stop },
        .{ .json = v ++ "\"kind\":\"host_info\",\"store\":\"s\"}", .route = .host_info },
        .{ .json = "{\"text\":" ++ value ++ ",\"configuration\":{\"instructions\":\"\"" ++ ",\"outputSchema\":[]" ++ "}," ++ "\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\"}", .failure = error.UnexpectedField },
        .{ .json = configure ++ "\"instructions\":\"\"" ++ ",\"outputSchema\":[]" ++ "}}" },
        .{ .json = configure ++ "\"instructions\":\"\"" ++ ",\"instructions\":\"\"" ++ "}}", .failure = error.UnexpectedField },
        .{ .json = message ++ "\"text\":" ++ value ++ "}" },
        .{ .json = message ++ "\"text\":" ++ value ++ ",\"configuration\":{}}", .failure = error.UnexpectedField },
        .{ .json = message ++ "\"text\":" ++ value ++ ",\"require_model\":true}" },
        .{ .json = message ++ "\"skill\":\"review\"}", .failure = error.UnexpectedField },
        .{ .json = message ++ "\"sender_handle\":null}", .failure = error.UnexpectedField },
        .{ .json = inspect ++ since ++ "}" },
        .{ .json = inspect ++ since ++ ",\"profile\":\"full\"}", .failure = error.UnexpectedField },
        .{ .json = inspect ++ since ++ ",\"failed_response\":\"body\",\"operation\":\"1\",\"attempt\":\"1\"}", .failure = error.UnexpectedField },
        .{ .json = inspect ++ "\"failed_response\":\"body\",\"operation\":\"9223372036854775807\",\"attempt\":\"9223372036854775807\"}" },
        .{ .json = inspect ++ "\"failed_response\":\"body\",\"operation\":\"0\",\"attempt\":\"1\"}", .failure = error.InvalidTarget },
        .{ .json = inspect ++ "\"failed_response\":\"body\",\"operation\":\"1\",\"attempt\":\"0\"}", .failure = error.InvalidTarget },
        .{ .json = inspect ++ "\"failed_response\":\"body\",\"operation\":" ++ i64_past ++ ",\"attempt\":\"1\"}", .failure = error.InvalidTarget },
        .{ .json = inspect ++ "\"failed_response\":\"body\",\"operation\":\"1\",\"attempt\":" ++ i64_past ++ "}", .failure = error.InvalidTarget },
        .{ .json = inspect ++ "\"operation\":\"1\"}", .failure = error.UnexpectedField },
        .{ .json = inspect ++ "\"profile\":\"full\",\"failed_response\":\"body\",\"operation\":\"1\",\"attempt\":\"1\"}", .failure = error.UnexpectedField },
        .{ .json = content ++ "\"position\":\"1\",\"ordinal\":\"0\"}" },
        .{ .json = content ++ "\"position\":\"0\",\"ordinal\":\"0\"}", .failure = error.InvalidCursor },
        .{ .json = content ++ "\"position\":" ++ i64_past ++ ",\"ordinal\":\"0\"}", .failure = error.InvalidCursor },
        .{ .json = content ++ "\"position\":\"1\",\"ordinal\":" ++ i64_past ++ "}", .failure = error.InvalidCursor },
        .{ .json = configure ++ "\"model\":\"m\"}}" },
        .{ .json = configure ++ "\"model\":{\"state\":\"value\"}}}", .failure = error.InvalidJsonShape },
        .{ .json = configure ++ "\"model\":{\"state\":\"omitted\",\"value\":\"m\"}}}", .failure = error.InvalidJsonShape },
        .{ .json = configure ++ "\"model\":{\"value\":\"m\"}}}", .failure = error.InvalidJsonShape },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}: {s}\n", .{ index, case.json });
        var source: MetadataSource = .{ .input = case.json };
        var parser: Tested.Parser = .{ .source = &source, .expected_kind = case.route, .captured = &.{ .{}, .{}, .{} } };
        if (case.failure) |failure| try std.testing.expectError(failure, parseForTest(&parser)) else _ = try parseForTest(&parser);
    }
    try publicPartSelectorGrammar();
}

test "creation leaves a missing model to the Host and refuses a null model while require_model and sparse updates retain their rules" {
    inline for (.{ "configure", "message" }) |kind| {
        inline for (.{ false, true }) |require_model| {
            inline for (.{ "", "\"model\":null", "\"model\":\"\"", "\"model\":\"custom\"" }, 0..) |member, model| {
                const json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"" ++ kind ++ "\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"require_model\":" ++
                    (if (require_model) "true" else "false") ++ ",\"configuration\":{" ++ member ++ "}" ++
                    (if (comptime std.mem.eql(u8, kind, "message")) ",\"text\":{\"state\":\"value\",\"value\":\"\"}" else "") ++ "}";
                var source: MetadataSource = .{ .input = json };
                const captured: Tested.ContentField = .{ .state = .value, .length = 3, .digest = contentDigest("abc") };
                var parser: Tested.Parser = .{ .source = &source, .captured = &.{captured} };
                if (model == 1) {
                    try std.testing.expectError(error.InvalidFieldState, parseForTest(&parser));
                } else if (model == 0) {
                    const request = try parseForTest(&parser);
                    const configuration = if (comptime std.mem.eql(u8, kind, "message")) &request.message.configuration.? else &request.configure.configuration;
                    try std.testing.expectEqual(FieldState.omitted, configuration.model.state);
                } else {
                    const request = try parseForTest(&parser);
                    const configuration = if (comptime std.mem.eql(u8, kind, "message")) &request.message.configuration.? else &request.configure.configuration;
                    try std.testing.expectEqual(FieldState.value, configuration.model.state);
                    try std.testing.expectEqualStrings(if (model == 2) "" else "custom", configuration.model.value.slice());
                    try std.testing.expectEqual(require_model, if (comptime std.mem.eql(u8, kind, "message")) request.message.require_model else request.configure.require_model);
                }
            }
        }
    }
    var source: MetadataSource = .{ .input = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"configuration\":{}}" };
    var parser: Tested.Parser = .{ .source = &source };
    const update = try parseForTest(&parser);
    try std.testing.expectEqual(FieldState.omitted, update.configure.configuration.model.state);
}

test "presets allow partial creating configure in either field order" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",";
    for ([_][]const u8{
        head ++ "\"configuration\":{},\"preset\":\"review\"}",
        head ++ "\"preset\":\"review\",\"configuration\":{\"effort\":null}}",
        head ++ "\"preset\":\"review\",\"configuration\":{},\"require_model\":true}",
    }, 0..) |json, index| {
        var source: MetadataSource = .{ .input = json };
        var parser: Tested.Parser = .{ .source = &source };
        const request = try parseForTest(&parser);
        try std.testing.expectEqualStrings("review", request.configure.preset.?.slice());
        try std.testing.expectEqual(index == 2, request.configure.require_model);
        try std.testing.expectEqual(if (index == 1) FieldState.explicit_null else FieldState.omitted, request.configure.configuration.reasoning_effort.state);
    }
}

test "Session reader since is optional nullable and rejects invalid tokens" {
    const heads = [_][]const u8{
        "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"observe_command\",\"store\":\"s\",\"key\":\"k\"",
        "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"activity_page\",\"store\":\"s\",\"session\":\"k7m2qx\",\"end\":null,\"position\":\"0\",\"ordinal\":null,\"direction\":\"forward\",\"kinds\":[\"admission\"],\"limit\":\"16\"",
        "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"inspect_session\",\"store\":\"s\",\"session\":\"k7m2qx\"",
    };
    const cases = [_]struct { suffix: []const u8, generation: ?u64 = null, failure: ?anyerror = null }{
        .{ .suffix = "}" },
        .{ .suffix = ",\"since\":null}" },
        .{ .suffix = ",\"since\":\"abababababababababababababababab.42.k7m2qx\"}", .generation = 42 },
        .{ .suffix = ",\"since\":\"abababababababababababababababab.042.k7m2qx\"}", .failure = error.InvalidSince },
        .{ .suffix = ",\"since\":\"abababababababababababababababab.42\"}", .failure = error.InvalidSince },
        .{ .suffix = ",\"since\":17}", .failure = error.InvalidSince },
    };
    for (heads) |head| for (cases) |case| {
        var input: [512]u8 = undefined;
        const json = try std.fmt.bufPrint(&input, "{s}{s}", .{ head, case.suffix });
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
        } else {
            const parsed = try parseForTest(&parser);
            const since = switch (parsed) {
                .observe_command => |request| request.since,
                .activity_page => |request| request.since,
                .inspect_session => |request| request.since,
                else => unreachable,
            };
            if (case.generation) |generation| {
                try std.testing.expectEqual(generation, since.?.generation);
                try std.testing.expectEqualStrings("k7m2qx", &since.?.session);
            } else try std.testing.expect(since == null);
        }
    };
}

test "Command observation repeat shape is bounded independently of full replies" {
    var out: CommandObservationBuffer = .{};
    const token = "abababababababababababababababab.42.k7m2qx";
    try out.appendShape(command_observation_reply.not_modified, .{ "k", token });
    try std.testing.expectEqualStrings("{\"version\":\"" ++ wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"not_modified\",\"since\":\"" ++ token ++ "\"}", out.slice());
    try std.testing.expect(shapeBytes(command_observation_reply.not_modified) < command_observation_reply.maxBytes(.message));
    try std.testing.expect(shapeBytes(command_observation_reply.absent) < command_observation_reply.maxBytes(.message));
}

test "session archive parses default intent and rejects malformed controls" {
    const prefix = "{\"version\":\"" ++ wire_version ++ "\",\"store\":\"s\",\"kind\":\"session_archive\",\"key\":\"k\",\"session\":\"k7m2qx\"";
    inline for (.{
        .{ "}", true },
        .{ ",\"archived\":true}", true },
        .{ ",\"archived\":false}", false },
    }) |case| {
        const bytes = prefix ++ case[0];
        var source: MetadataSource = .{ .input = bytes };
        var parser: Tested.Parser = .{ .source = &source };
        const request = try parseForTest(&parser);
        try std.testing.expectEqual(case[1], request.session_archive.archived);
        try std.testing.expectEqualStrings("k7m2qx", request.session_archive.session.slice());
    }
    inline for (.{
        .{ ",\"archived\":null}", error.InvalidJsonShape },
        .{ ",\"archived\":\"false\"}", error.InvalidJsonShape },
        .{ ",\"archived\":true,\"archived\":false}", error.UnexpectedField },
        .{ ",\"extra\":false}", error.UnexpectedField },
    }) |case| {
        const bytes = prefix ++ case[0];
        var source: MetadataSource = .{ .input = bytes };
        var parser: Tested.Parser = .{ .source = &source };
        try std.testing.expectError(case[1], parseForTest(&parser));
    }
}

test "session archive digest binds the domain session and intent not transport identity" {
    var command: SessionArchiveCommand = .{};
    try command.session.set("k7m2qx");
    const digest = command.semanticDigest();
    try command.key.set("another");
    try command.store.set("elsewhere");
    try std.testing.expectEqualSlices(u8, &digest, &command.semanticDigest());
    command.archived = false;
    try std.testing.expect(!std.mem.eql(u8, &digest, &command.semanticDigest()));
    command.archived = true;
    try command.session.set("p9q8rs");
    try std.testing.expect(!std.mem.eql(u8, &digest, &command.semanticDigest()));
    var stop: SessionStopCommand = .{};
    try stop.session.set("k7m2qx");
    try std.testing.expect(!std.mem.eql(u8, &digest, &stop.semanticDigest()));
}

test "skills native wire preserves explicit reload intent and has no skill request field" {
    const reload = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"configuration\":{},\"reload_skills\":true}";
    var source: MetadataSource = .{ .input = reload };
    var parser: Tested.Parser = .{ .source = &source };
    const request = try parseForTest(&parser);
    try std.testing.expect(request.configure.reload_skills);
    const digest = request.configure.semanticDigest();
    var plain = request.configure;
    plain.reload_skills = false;
    try std.testing.expect(!std.mem.eql(u8, &digest, &plain.semanticDigest()));
    const message = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"message\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",";
    for ([_][]const u8{ message ++ "\"skill\":\"demo\"}", message ++ "\"skills\":[\"demo\"]}" }) |removed| {
        source = .{ .input = removed };
        parser = .{ .source = &source };
        try std.testing.expectError(error.UnexpectedField, parseForTest(&parser));
    }
}

test "inline skills leave every existing canonical mutation digest unchanged" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"store\":\"s\",\"key\":\"old\",";
    const Case = struct { body: []const u8, digest: []const u8 };
    const cases = [_]Case{
        .{ .body = head ++ "\"kind\":\"configure\",\"session\":\"k7m2qx\",\"configuration\":{}}", .digest = "db4015965f28197d8bfae4b13f61edb8b1047904643d764a7cc8ce10f9680e30" },
        .{ .body = head ++ "\"kind\":\"configure\",\"session\":\"k7m2qx\",\"configuration\":{},\"reload_skills\":true}", .digest = "14764e8bb9e20125961c2b950bac15e919dfc6653fe2cc7359b027faa0ee89b5" },
        .{ .body = head ++ "\"kind\":\"message\",\"session\":\"k7m2qx\",\"text\":{\"state\":\"value\",\"value\":\"\"}}", .digest = "8d3fdad56d92ab61dc23c434c660689e1f34c4faef3ce2a7cab6031b25c9b601" },
        .{ .body = head ++ "\"kind\":\"session_stop\",\"session\":\"k7m2qx\"}", .digest = "f8e8c1514a14cc72fe18bad111508cffa2b5b55812f6ba2deaed959740940d48" },
        .{ .body = head ++ "\"kind\":\"session_archive\",\"session\":\"k7m2qx\",\"archived\":true}", .digest = "ab777e65fc2476bbadf1d8eb793e2bf4d7d3bd49334bd79b4ca15a0f0c536d6b" },
        .{ .body = head ++ "\"kind\":\"session_archive\",\"session\":\"k7m2qx\",\"archived\":false}", .digest = "07e24427f9ec75478b887d3d2e5bd3a072bcc57a587c6d0826eb5bf0f6aa86df" },
        .{ .body = head ++ "\"kind\":\"model_interruption\",\"target\":{\"session\":\"k7m2qx\",\"turn\":\"7\",\"operation\":\"9\"}}", .digest = "0fd58dfc4f6ddff0f7f9da78e88e4fa50d596a623e161646c0c5082ba4350bf4" },
        .{ .body = head ++ "\"kind\":\"permission_decision\",\"session\":\"k7m2qx\",\"action\":\"11\",\"decision\":\"allow_once\"}", .digest = "58a41dbeb05f94c0a10bf02ec6dc5bf3b39a50dbfa4af591364f001c4008be79" },
    };
    for (cases) |case| {
        var source: MetadataSource = .{ .input = case.body };
        const captured: Tested.ContentField = .{ .state = .value, .length = 3, .digest = contentDigest("abc") };
        var parser: Tested.Parser = .{ .source = &source, .captured = &.{captured} };
        const request = try parseForTest(&parser);
        const digest = switch (request) {
            .configure => |*command| command.semanticDigest(),
            .message => |*command| command.semanticDigest(),
            .session_stop => |*command| command.semanticDigest(),
            .session_archive => |*command| command.semanticDigest(),
            .model_interruption => |*command| command.semanticDigest(),
            .permission_decision => |*command| command.semanticDigest(),
            else => unreachable,
        };
        try std.testing.expectEqualStrings(case.digest, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "Session settings configure digest golden" {
    var command: Tested.ConfigureCommand = .{};
    try command.session.set("k7m2qx");
    try std.testing.expectEqualStrings("db4015965f28197d8bfae4b13f61edb8b1047904643d764a7cc8ce10f9680e30", &std.fmt.bytesToHex(command.semanticDigest(), .lower));
    command.require_model = true;
    const c = &command.configuration;
    c.workspace.state = .value;
    try c.workspace.value.set("/tmp/workspace");
    c.provider.state = .value;
    try c.provider.value.set("openai");
    c.model.state = .value;
    try c.model.value.set("gpt-5");
    c.instructions = .{ .state = .value, .length = 3, .digest = contentDigest("abc") };
    c.tools = try command_input.ToolsField.of(&.{ "bash", "find_tools" });
    c.loaded_tools = try command_input.ToolsField.of(&.{"bash"});
    c.permission_mode.state = .value;
    try c.permission_mode.value.set("ask");
    c.output_schema = .{ .state = .value, .length = 2, .digest = contentDigest("{}") };
    c.compaction_trigger.state = .value;
    try c.compaction_trigger.value.set("12345");
    c.output_reservation.state = .explicit_null;
    c.reasoning_effort.state = .value;
    try c.reasoning_effort.value.set("high");
    c.label.state = .value;
    try c.label.value.set("Golden Session");
    try std.testing.expectEqualStrings("46c2a9eafbd26d33d6584f2758bad73383b642adf2b6d1655dea294136399522", &std.fmt.bytesToHex(command.semanticDigest(), .lower));
}

test "Session settings preserve omitted and nullable wire states for every field" {
    inline for (.{
        .{ "workspace", "workspace", false },
        .{ "provider", "connection", false },
        .{ "model", "model", false },
        .{ "instructions", "instructions", false },
        .{ "tools", "tools", false },
        .{ "loaded_tools", "loadedTools", false },
        .{ "permission_mode", "permissionMode", false },
        .{ "output_schema", "outputSchema", true },
        .{ "compaction_trigger", "compactAt", true },
        .{ "output_reservation", "outputReservation", true },
        .{ "reasoning_effort", "effort", true },
        .{ "label", "label", true },
        .{ "compaction_instructions", "compactionInstructions", true },
        .{ "metadata", "metadata", true },
    }) |case| {
        inline for (.{ false, true }) |is_null| {
            const member = if (is_null) "\"" ++ case[1] ++ "\":null" else "";
            const json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"k7m2qx\",\"configuration\":{" ++ member ++ "}}";
            var source: MetadataSource = .{ .input = json };
            var parser: Tested.Parser = .{ .source = &source };
            if (is_null and !case[2]) {
                try std.testing.expectError(error.InvalidFieldState, parseForTest(&parser));
            } else {
                const request = try parseForTest(&parser);
                const name = case[0];
                try std.testing.expectEqual(if (is_null) FieldState.explicit_null else FieldState.omitted, @field(request.configure.configuration, name).state);
            }
        }
    }
}

test "creation parsers leave Workspace completeness to Host admission" {
    inline for (.{
        .{ "configure", "" },
        .{ "configure", ",\"preset\":\"review\"" },
        .{ "message", ",\"text\":{\"state\":\"value\",\"value\":\"\"}" },
    }) |surface| {
        inline for (.{ "", "\"tools\":[]", "\"tools\":[\"bash\"]" }) |members| {
            const json = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"" ++ surface[0] ++ "\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"require_model\":true,\"configuration\":{\"model\":\"model\"" ++ (if (members.len == 0) "" else ",") ++ members ++ "}" ++ surface[1] ++ "}";
            var source: MetadataSource = .{ .input = json };
            const captured: Tested.ContentField = .{ .state = .value, .length = 3, .digest = contentDigest("abc") };
            var parser: Tested.Parser = .{ .source = &source, .captured = &.{captured} };
            const request = try parseForTest(&parser);
            const configuration = if (comptime std.mem.eql(u8, surface[0], "message")) &request.message.configuration.? else &request.configure.configuration;
            try std.testing.expectEqual(FieldState.omitted, configuration.workspace.state);
            try std.testing.expectEqual(FieldState.value, configuration.model.state);
            if (comptime std.mem.eql(u8, surface[0], "message")) {
                try std.testing.expect(request.message.require_model);
            } else try std.testing.expect(request.configure.require_model);
            try std.testing.expectEqual(if (members.len == 0) FieldState.omitted else FieldState.value, configuration.tools.state);
        }
    }
}

test "parent spec relation parses creation without a workspace and rejects null or duplicate fields" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"k\",\"session\":\"\",\"configuration\":{";
    const required = "\"model\":\"model-a\",\"effort\":null,\"compactAt\":1000,\"tools\":[\"bash\"],\"permissionMode\":\"ask\"";
    inline for (.{ "\"parent\":\"k7m2qx\"," ++ required, required ++ ",\"parent\":\"k7m2qx\"" }) |members| {
        var source: MetadataSource = .{ .input = head ++ members ++ "}}" };
        var parser: Tested.Parser = .{ .source = &source };
        const request = try parseForTest(&parser);
        try std.testing.expectEqualStrings("k7m2qx", request.configure.configuration.parent.value.slice());
        try std.testing.expectEqual(FieldState.omitted, request.configure.configuration.workspace.state);
        try std.testing.expectEqual(FieldState.omitted, request.configure.configuration.provider.state);
    }
    inline for (.{
        .{ required ++ ",\"parent\":null", error.InvalidFieldState },
        .{ required ++ ",\"parent\":\"k7m2qx\",\"parent\":\"k7m2qx\"", error.UnexpectedField },
    }) |case| {
        var source: MetadataSource = .{ .input = head ++ case[0] ++ "}}" };
        var parser: Tested.Parser = .{ .source = &source };
        try std.testing.expectError(case[1], parseForTest(&parser));
    }
}

test "session pin parser requires an explicit desired value and binds semantic replay" {
    const prefix = "{\"version\":\"" ++ wire_version ++ "\",\"store\":\"s\",\"kind\":\"session_pin\",\"key\":\"k\",\"session\":\"k7m2qx\"";
    inline for (.{ .{ ",\"pinned\":true}", true }, .{ ",\"pinned\":false}", false } }) |case| {
        var source: MetadataSource = .{ .input = prefix ++ case[0] };
        var parser: Tested.Parser = .{ .source = &source };
        const request = try parseForTest(&parser);
        try std.testing.expectEqual(case[1], request.session_pin.pinned);
    }
    inline for (.{ "}", ",\"pinned\":null}", ",\"pinned\":\"false\"}", ",\"pinned\":true,\"pinned\":false}", ",\"archived\":true}" }) |tail| {
        var source: MetadataSource = .{ .input = prefix ++ tail };
        var parser: Tested.Parser = .{ .source = &source };
        if (parseForTest(&parser)) |_| return error.TestExpectedInvalidPin else |_| {}
    }
    var pin: SessionPinCommand = .{};
    try pin.session.set("k7m2qx");
    const digest = pin.semanticDigest();
    try pin.key.set("another");
    try pin.store.set("elsewhere");
    try std.testing.expectEqualSlices(u8, &digest, &pin.semanticDigest());
    pin.pinned = false;
    try std.testing.expect(!std.mem.eql(u8, &digest, &pin.semanticDigest()));
    pin.pinned = true;
    try pin.session.set("rhvzwc");
    try std.testing.expect(!std.mem.eql(u8, &digest, &pin.semanticDigest()));
    var archive: SessionArchiveCommand = .{};
    try archive.session.set("k7m2qx");
    try std.testing.expect(!std.mem.eql(u8, &digest, &archive.semanticDigest()));
}

test "Session retry requires a positive canonical offer from the displayed failure" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_retry\",\"store\":\"s\",\"key\":\"key\",\"session\":\"k7m2qx\"";
    inline for (.{ "1", "9007199254740993", "18446744073709551615" }) |id| {
        var source: MetadataSource = .{ .input = head ++ ",\"retry_offer\":\"" ++ id ++ "\"}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).session_retry;
        try std.testing.expectEqual(try std.fmt.parseInt(u64, id, 10), request.retry_offer);
    }
    inline for (.{ "}", ",\"retry_offer\":0}", ",\"retry_offer\":\"0\"}", ",\"retry_offer\":\"01\"}", ",\"retry_offer\":\"18446744073709551616\"}", ",\"retry_offer\":\"1\",\"retry_offer\":\"2\"}" }) |tail| {
        var source: MetadataSource = .{ .input = head ++ tail };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expect(std.meta.isError(parseForTest(&parser)));
    }
}

test "Action read request preserves canonical identity and optional cursor" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"read_action\",\"store\":\"s\",\"session\":\"k7m2qx\",\"action\":\"42\"";
    inline for (.{ "}", ",\"offset\":\"0\"}", ",\"offset\":\"16383\"}" }, .{ 0, 0, 16383 }) |tail, offset| {
        var source: MetadataSource = .{ .input = head ++ tail };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).read_action;
        try std.testing.expectEqual(@as(u64, 42), request.action_id);
        try std.testing.expectEqual(@as(u64, offset), request.offset);
        try std.testing.expectEqual(@as(u64, 0), request.after);
        try std.testing.expectEqualStrings("k7m2qx", request.session.slice());
    }
    {
        var source: MetadataSource = .{ .input = head ++ ",\"offset\":\"9\",\"after\":\"16\"}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).read_action;
        try std.testing.expectEqual(@as(u64, 9), request.offset);
        try std.testing.expectEqual(@as(u64, 16), request.after);
    }
    {
        var source: MetadataSource = .{ .input = head ++ ",\"after\":\"18446744073709551615\",\"offset\":\"0\"}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).read_action;
        try std.testing.expectEqual(std.math.maxInt(u64), request.after);
        try std.testing.expectEqual(@as(u64, 0), request.offset);
    }
    inline for (.{ ",\"after\":\"01\"}", ",\"after\":\"-1\"}", ",\"after\":\"18446744073709551616\"}" }) |tail| {
        var source: MetadataSource = .{ .input = head ++ tail };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expectError(error.InvalidIdentity, parseForTest(&parser));
    }
    inline for (.{ ",\"offset\":\"01\"}", ",\"offset\":\"-1\"}", ",\"offset\":\"18446744073709551616\"}" }) |tail| {
        var source: MetadataSource = .{ .input = head ++ tail };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expectError(error.InvalidIdentity, parseForTest(&parser));
    }
}

test "Action promotion parses one owned target and binds semantic replay" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"action_background\",\"store\":\"s\",\"key\":\"promote\",\"session\":\"k7m2qx\",\"action\":";
    var source: MetadataSource = .{ .input = head ++ "\"42\"}" };
    var parser = Tested.Parser{ .source = &source };
    var command = (try parseForTest(&parser)).action_background;
    try std.testing.expectEqual(@as(u64, 42), command.action_id);
    try std.testing.expectEqualStrings("k7m2qx", command.session.slice());
    const digest = command.semanticDigest();
    try command.key.set("another-key");
    try command.store.set("another-store");
    try std.testing.expectEqualSlices(u8, &digest, &command.semanticDigest());
    command.action_id = 43;
    try std.testing.expect(!std.mem.eql(u8, &digest, &command.semanticDigest()));
    command.action_id = 42;
    try command.session.set("rhvzwc");
    try std.testing.expect(!std.mem.eql(u8, &digest, &command.semanticDigest()));
    inline for (.{ "\"01\"}", "\"-1\"}", "\"18446744073709551616\"}" }) |tail| {
        var invalid: MetadataSource = .{ .input = head ++ tail };
        var invalid_parser = Tested.Parser{ .source = &invalid };
        try std.testing.expectError(error.InvalidIdentity, parseForTest(&invalid_parser));
    }
}

test "configuration preferences parse sparsely and bind idempotency" {
    const cases = [_]struct { fields: []const u8, failure: ?anyerror = null }{
        .{ .fields = "" },
        .{ .fields = "\"preferences\":{}" },
        .{ .fields = "\"preferences\":{\"reasoning_effort\":\"high\"}" },
        .{ .fields = "\"preferences\":{\"permission_mode\":\"ask\",\"reasoning_effort\":\"low\"}" },
        .{ .fields = "\"preferences\":{\"reasoning_effort\":\"12345678901234567\"}", .failure = error.ValueTooLong },
        .{ .fields = "\"preferences\":null", .failure = error.InvalidJsonShape },
        .{ .fields = "\"preferences\":{\"reasoning_effort\":null}", .failure = error.InvalidJsonShape },
        .{ .fields = "\"preferences\":{\"other\":\"x\"}", .failure = error.UnexpectedField },
        .{ .fields = "\"preferences\":{\"permission_mode\":\"ask\",\"permission_mode\":\"ask\"}", .failure = error.UnexpectedField },
        .{ .fields = "\"preferences\":{},\"preferences\":{}", .failure = error.UnexpectedField },
    };
    var digests: [4][32]u8 = undefined;
    for (cases, 0..) |case, index| {
        var buffer: [1024]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"configure\",\"store\":\"store\",\"key\":\"key\",\"session\":\"session\",\"configuration\":{{{s}}}}}", .{case.fields});
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const command = (try parseForTest(&parser)).configure;
        digests[index] = command.semanticDigest();
        for (digests[0..index]) |prior| try std.testing.expect(!std.mem.eql(u8, &prior, &digests[index]));
        if (index == 0) try std.testing.expect(command.configuration.preferences == null) else {
            const preferences = command.configuration.preferences.?;
            try std.testing.expectEqual(if (index >= 2) FieldState.value else FieldState.omitted, preferences.reasoning_effort.state);
            try std.testing.expectEqual(if (index == 3) FieldState.value else FieldState.omitted, preferences.permission_mode.state);
        }
    }
}

test "diagnostic buffer retains the noncreation response bound" {
    try std.testing.expect(max_diagnostic_buffer_bytes < max_response_bytes);
    try std.testing.expect(max_diagnostic_buffer_bytes >= max_host_info_response_bytes);
    try std.testing.expect(max_diagnostic_buffer_bytes >= max_control_error_response_bytes);
    inline for (comptime std.meta.tags(CommandKind)) |kind| {
        const reply = comptime command_spec.spec(kind).Reply(Protocol);
        try std.testing.expect(max_diagnostic_buffer_bytes >= shapeBytes(reply.accepted));
        try std.testing.expect(max_diagnostic_buffer_bytes >= shapeBytes(reply.rejected));
        try std.testing.expect(max_diagnostic_buffer_bytes >= shapeBytes(reply.conflict));
        if (@hasDecl(reply, "accepted_skills")) try std.testing.expect(max_diagnostic_buffer_bytes >= shapeBytes(reply.accepted_skills));
    }
}

fn publicPartSelectorGrammar() !void {
    const Owner = content_value.Owner;
    const owners = [_]struct { json: []const u8, failure: ?anyerror = null, owner: Owner = .{ .message = 1 } }{
        .{ .json = "{\"message\":\"1\"}" },
        .{ .json = " { \"action\" : \"9223372036854775807\" } ", .owner = .{ .action = std.math.maxInt(i64) } },
        .{ .json = "{\"message\":\"0\"}", .failure = error.InvalidTarget },
        .{ .json = "{\"action\":\"9223372036854775808\"}", .failure = error.InvalidTarget },
        .{ .json = "{\"message\":\"01\"}", .failure = error.InvalidIdentity },
        .{ .json = "{\"message\":1}", .failure = error.InvalidJsonShape },
        .{ .json = "{\"turn\":\"1\"}", .failure = error.InvalidTarget },
        .{ .json = "{}", .failure = error.MissingField },
        .{ .json = "{\"message\":\"1\",\"action\":\"2\"}", .failure = error.UnexpectedField },
        .{ .json = "{\"message\":\"1\",\"message\":\"2\"}", .failure = error.UnexpectedField },
        .{ .json = "\"message\"", .failure = error.InvalidJsonShape },
        .{ .json = "null", .failure = error.InvalidJsonShape },
    };
    const Tail = struct { fields: []const u8, failure: ?anyerror = null, part: u32 = 0, start: u64 = 0, stream: bool = false };
    const tails = [_]Tail{
        .{ .fields = ",\"part\":\"0\",\"start\":\"0\"" },
        .{ .fields = ",\"start\":\"4096\",\"part\":\"1499\"", .part = 1499, .start = 4096 },
        .{ .fields = ",\"part\":\"2\",\"start\":\"0\",\"stream\":true", .part = 2, .stream = true },
        .{ .fields = ",\"part\":\"1500\",\"start\":\"0\"", .failure = error.InvalidCursor },
        .{ .fields = ",\"part\":\"2\",\"start\":\"1\",\"stream\":true", .failure = error.InvalidCursor },
        .{ .fields = ",\"part\":\"2\",\"start\":\"0\",\"stream\":false", .failure = error.InvalidJsonShape },
        .{ .fields = ",\"part\":\"00\",\"start\":\"0\"", .failure = error.InvalidIdentity },
        .{ .fields = ",\"part\":\"0\"", .failure = error.MissingField },
        .{ .fields = ",\"start\":\"0\"", .failure = error.MissingField },
        .{ .fields = ",\"part\":\"0\",\"start\":\"0\",\"part\":\"1\"", .failure = error.UnexpectedField },
        .{ .fields = ",\"part\":\"0\",\"start\":\"0\",\"ordinal\":\"0\"", .failure = error.UnexpectedField },
    };
    for (owners) |owner| {
        var buffer: [512]u8 = undefined;
        for ([_][]const u8{ "", ",\"part\":\"0\"" }, 0..) |extra, index| {
            const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"public_parts\",\"store\":\"s\",\"owner\":{s},\"session\":\"k7m2qx\"{s}}}", .{ owner.json, extra });
            var source: MetadataSource = .{ .input = json };
            var parser = Tested.Parser{ .source = &source };
            var failure_expected: ?anyerror = owner.failure;
            if (failure_expected == null and index == 1) failure_expected = error.UnexpectedField;
            if (failure_expected) |failure| {
                try std.testing.expectError(failure, parseForTest(&parser));
                continue;
            }
            const parsed = (try parseForTest(&parser)).public_parts;
            try std.testing.expect(std.meta.eql(owner.owner, parsed.owner));
            try std.testing.expectEqualStrings("k7m2qx", parsed.session.slice());
            var wrong_source: MetadataSource = .{ .input = json };
            var wrong_parser = Tested.Parser{ .source = &wrong_source, .expected_kind = .public_part_content };
            try std.testing.expectError(error.RouteKindMismatch, parseForTest(&wrong_parser));
        }
        for (tails) |tail| {
            const json = try std.fmt.bufPrint(&buffer, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"public_part_content\",\"store\":\"s\",\"session\":\"k7m2qx\",\"owner\":{s}{s}}}", .{ owner.json, tail.fields });
            var source: MetadataSource = .{ .input = json };
            var parser = Tested.Parser{ .source = &source };
            const failure_expected: ?anyerror = if (owner.failure != null) owner.failure else tail.failure;
            if (failure_expected) |failure| {
                try std.testing.expectError(failure, parseForTest(&parser));
                continue;
            }
            const parsed = (try parseForTest(&parser)).public_part_content;
            try std.testing.expect(std.meta.eql(owner.owner, parsed.owner));
            try std.testing.expectEqual(tail.part, parsed.part);
            try std.testing.expectEqual(tail.start, parsed.start);
            try std.testing.expectEqual(tail.stream, parsed.stream);
            var wrong_source: MetadataSource = .{ .input = json };
            var wrong_parser = Tested.Parser{ .source = &wrong_source, .expected_kind = .public_parts };
            try std.testing.expectError(error.RouteKindMismatch, parseForTest(&wrong_parser));
        }
    }
    var body: RequestBuffer = .{};
    try body.appendShape(public_part_content_request.all, .{ "s", "k7m2qx", OwnerJson{ .owner = .{ .action = 42 } }, @as(u64, 7), @as(u64, 0) });
    var source: MetadataSource = .{ .input = body.slice() };
    var parser = Tested.Parser{ .source = &source };
    const written = (try parseForTest(&parser)).public_part_content;
    try std.testing.expect(std.meta.eql(Owner{ .action = 42 }, written.owner) and written.part == 7 and written.stream);
}

test "MCP tool reload and status requests round-trip, with an optional server name" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_reload\",\"store\":\"s\"";
    {
        var source: MetadataSource = .{ .input = head ++ "}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).tools_reload;
        try std.testing.expectEqualStrings("s", request.store.slice());
        try std.testing.expect(request.server == null);
    }
    {
        var source: MetadataSource = .{ .input = head ++ ",\"server\":\"docs\"}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).tools_reload;
        try std.testing.expectEqualStrings("docs", request.server.?.slice());
    }
    {
        var source: MetadataSource = .{ .input = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_reload\",\"store\":\"s\",\"server\":\"docs\",\"server\":\"x\"}" };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expectError(error.UnexpectedField, parseForTest(&parser));
    }
    {
        var source: MetadataSource = .{ .input = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_status\",\"store\":\"s\"}" };
        var parser = Tested.Parser{ .source = &source };
        const request = (try parseForTest(&parser)).tools_status;
        try std.testing.expectEqualStrings("s", request.store.slice());
    }
    {
        var source: MetadataSource = .{ .input = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"tools_status\",\"store\":\"s\",\"server\":\"docs\"}" };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expectError(error.UnexpectedField, parseForTest(&parser));
    }
    var named: FixedJsonBuffer(tools_reload_request.max_bytes) = .{};
    try named.appendShape(tools_reload_request.named, .{ "s", "docs" });
    try std.testing.expect(try std.json.validate(std.testing.allocator, named.slice()));
    var all: FixedJsonBuffer(tools_reload_request.max_bytes) = .{};
    try all.appendShape(tools_reload_request.all, .{"s"});
    try std.testing.expect(try std.json.validate(std.testing.allocator, all.slice()));
    var status: FixedJsonBuffer(max_tools_status_request_bytes) = .{};
    try status.appendShape(tools_status_request, .{"s"});
    try std.testing.expect(try std.json.validate(std.testing.allocator, status.slice()));
    try std.testing.expect(max_tools_reload_request_bytes >= named.len and max_tools_reload_request_bytes >= all.len);
}

test "MCP tool reload and status replies bound one entry per configured server" {
    const servers = 2;
    const name_bytes: [@import("tool_record.zig").max_server_bytes]u8 = @splat('s');
    const longest_name: []const u8 = &name_bytes;
    var reply: FixedJsonBuffer(tools_reload_reply.maxBytes(servers)) = .{};
    try reply.appendShape(tools_reload_reply.head, .{@as(InstanceId, @splat(0xab))});
    for (0..servers) |index| {
        if (index != 0) try reply.append(",");
        try reply.appendShape(tools_reload_reply.entry, .{ longest_name, std.math.maxInt(u64) });
    }
    try reply.append(tools_reload_reply.tail);
    try std.testing.expect(try std.json.validate(std.testing.allocator, reply.slice()));

    var status: FixedJsonBuffer(tools_status_reply.maxBytes(servers)) = .{};
    try status.appendShape(tools_status_reply.head, .{@as(InstanceId, @splat(0xab))});
    for (0..servers) |index| {
        if (index != 0) try status.append(",");
        try status.appendShape(tools_status_reply.entry, .{ longest_name, relist.State.waiting, relist.Last.failed, std.math.maxInt(u64), std.math.maxInt(u32), std.math.maxInt(u32), @import("mcp/listen.zig").State.unsupported });
    }
    try status.append(tools_status_reply.tail);
    try std.testing.expect(try std.json.validate(std.testing.allocator, status.slice()));
    try std.testing.expect(tools_status_reply.maxBytes(2) > tools_status_reply.maxBytes(1));
}

test "model list refresh and observation require unambiguous selectors" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"model_list\",\"store\":\"s\"";
    const cases = [_]struct { suffix: []const u8, failure: ?anyerror = null }{
        .{ .suffix = "}" },
        .{ .suffix = ",\"mode\":\"refresh\",\"connection\":\"alpha\"}" },
        .{ .suffix = ",\"mode\":\"resolve\",\"connection\":\"alpha\",\"model\":\"x\"}" },
        .{ .suffix = ",\"mode\":\"resolve\",\"connection\":\"alpha\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"resolve\",\"model\":\"x\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"resolve\",\"connection\":\"alpha\",\"model\":\"a b\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"list\",\"model\":\"x\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"resolve\",\"connection\":\"alpha\",\"model\":\"x\",\"generation\":\"3\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"observe\",\"connection\":\"alpha\",\"instance\":\"abababababababababababababababab\",\"generation\":\"1\"}" },
        .{ .suffix = ",\"mode\":\"refresh\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"mode\":\"observe\",\"connection\":\"alpha\"}", .failure = error.InvalidIdentity },
        .{ .suffix = ",\"connection\":\"alpha\"}", .failure = error.UnexpectedField },
        .{ .suffix = ",\"mode\":\"refresh\",\"connection\":\"alpha\",\"generation\":\"1\"}", .failure = error.InvalidIdentity },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        const json = try std.fmt.bufPrint(&buf, "{s}{s}", .{ head, case.suffix });
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |err| try std.testing.expectError(err, parseForTest(&parser)) else _ = try parseForTest(&parser);
    }
}

test "diagnostics requests separate exact subjects from page cursors" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"diagnostics\",\"store\":\"s\",\"session\":\"k7m2qx\",";
    const exact = "\"owner\":\"model\",\"id\":\"9\",\"occurrence\":\"1\"";
    const cases = [_]struct { json: []const u8, one: bool = false, failure: ?anyerror = null }{
        .{ .json = head ++ exact ++ "}", .one = true },
        .{ .json = head ++ "\"cursor\":null}" },
        .{ .json = head ++ exact ++ ",\"cursor\":null}", .failure = error.UnexpectedField },
        .{ .json = head ++ "\"owner\":\"model\",\"id\":\"9\"}", .failure = error.MissingField },
        .{ .json = head ++ "\"owner\":\"attempted\",\"id\":\"9\",\"occurrence\":\"0\"}", .failure = error.InvalidCursor },
    };
    for (cases) |case| {
        var source: MetadataSource = .{ .input = case.json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, parseForTest(&parser));
            continue;
        }
        const request = (try parseForTest(&parser)).diagnostics.request;
        try std.testing.expectEqualStrings("k7m2qx", request.session.slice());
        if (case.one) {
            try std.testing.expectEqual(9, request.selector.one.model.operation);
            try std.testing.expectEqual(1, request.selector.one.model.attempt);
        } else try std.testing.expect(request.selector.list == null);
    }
}

test "session search checks fresh bounds after distinguishing continuations" {
    const Case = struct { limit: u64, failure: ?anyerror = null };
    for ([_]Case{
        .{ .limit = 1 },
        .{ .limit = session_search.max_hits },
        .{ .limit = 0, .failure = error.InvalidQuery },
        .{ .limit = session_search.max_hits + 1, .failure = error.InvalidQuery },
        .{ .limit = 255, .failure = error.InvalidQuery },
        .{ .limit = 256, .failure = error.InvalidQuery },
    }) |case| {
        for ([_][]const u8{ "query", "cursor" }) |key| {
            var text: [256]u8 = undefined;
            const json = try std.fmt.bufPrint(&text, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_search\",\"store\":\"s\",\"limit\":\"{d}\",\"{s}\":\"parser\"}}", .{ case.limit, key });
            var source: MetadataSource = .{ .input = json };
            var parser = Tested.Parser{ .source = &source };
            const failure: ?anyerror = if (std.mem.eql(u8, key, "cursor")) error.InvalidCursor else case.failure;
            if (failure) |err| {
                try std.testing.expectError(err, parseForTest(&parser));
            } else {
                try std.testing.expectEqual(case.limit, (try parseForTest(&parser)).session_search.request.start.limit);
            }
        }
    }
}

test "session search accepts a start or a cursor without mixing them" {
    const cases = [_]struct { suffix: []const u8, failure: ?anyerror = null }{
        .{ .suffix = ",\"limit\":\"3\",\"kinds\":[\"call\",\"user\"],\"query\":\"parser\"}" },
        .{ .suffix = ",\"cursor\":\"opaque\"}" },
        .{ .suffix = ",\"cursor\":\"opaque\",\"query\":\"parser\"}", .failure = error.InvalidCursor },
        .{ .suffix = ",\"query\":\"parser\",\"limit\":\"0\"}", .failure = error.InvalidQuery },
        .{ .suffix = ",\"query\":\"parser\",\"kinds\":[]}", .failure = error.InvalidQuery },
        .{ .suffix = ",\"query\":\"parser\",\"kinds\":[\"user\",\"user\"]}", .failure = error.InvalidJsonShape },
        .{ .suffix = ",\"query\":\"\"}", .failure = error.InvalidQuery },
    };
    for (cases) |case| {
        var text: [1024]u8 = undefined;
        const json = try std.fmt.bufPrint(&text, "{{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"session_search\",\"store\":\"s\"{s}", .{case.suffix});
        var source: MetadataSource = .{ .input = json };
        var parser = Tested.Parser{ .source = &source };
        if (case.failure) |failure| try std.testing.expectError(failure, parseForTest(&parser)) else {
            const request = (try parseForTest(&parser)).session_search.request;
            switch (request) {
                .start => |start| {
                    try std.testing.expectEqualStrings("parser", start.query.slice());
                    try std.testing.expect(start.kinds.eql(.initMany(&.{ .user, .call })));
                    try std.testing.expectEqual(@as(u8, 3), start.limit);
                },
                .continue_from => |cursor| try std.testing.expectEqualStrings("opaque", cursor.slice()),
            }
        }
    }
}

test "MCP management requires exactly one command object" {
    const head = "{\"version\":\"" ++ wire_version ++ "\",\"kind\":\"mcp_manage\",\"store\":\"s\"";
    inline for (.{
        .{ "}", error.MissingField },
        .{ ",\"command\":[]}", error.InvalidJsonShape },
        .{ ",\"command\":{},\"command\":{}}", error.UnexpectedField },
        .{ ",\"command\":{},\"other\":true}", error.UnexpectedField },
    }) |case| {
        var source: MetadataSource = .{ .input = head ++ case[0] };
        var parser = Tested.Parser{ .source = &source };
        try std.testing.expectError(case[1], parseForTest(&parser));
    }
}

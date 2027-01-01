const session_origin = @import("session_origin.zig");
const compaction_writer = @import("compaction_writer.zig");
const std = @import("std");
const operation_effort = @import("operation_effort.zig");
const session_settings = @import("../../session_settings.zig");
const codecs = @import("../../codecs.zig");
const command_reply = @import("../../command_reply.zig");
const command_input = @import("../../command_input.zig");
const configuration_defaults = @import("../../configuration_defaults.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const configure_shape = @import("../../configure_shape.zig");
const configuration_apply = @import("../../configuration_apply.zig");
const workspace_path = @import("../../workspace_path.zig");
const provider_route = @import("../../provider_route.zig");
const required_settings = @import("../../required_settings.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const saved_label = @import("../../saved_label.zig");
const tool_name = @import("../../tool_name.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const cli_value = @import("../../cli_value.zig");
const provider_name = @import("../../provider_name.zig");
const connection = @import("../../connection.zig");
const session_id = @import("../../session_id.zig");
const content_custody = @import("../../content_custody.zig");
const model_catalog = @import("../../model_catalog.zig");
const model_facts = @import("model_facts.zig");
const model_capability = @import("../../model_capability.zig");
const model_effort = @import("../../model_effort.zig");
const product_defaults = @import("../../product_defaults.zig");
const tool_defs = @import("../../tool_record.zig");
const store_core = @import("../Store.zig");
const command_domain = @import("command.zig");
const session_metadata = @import("../../session_metadata.zig");
const content_domain = @import("content.zig");
const model_settlement_domain = @import("model_settlement.zig");
const tool_set = @import("tool_set.zig");
const tool_offer = @import("tool_offer.zig");
const app_tools = @import("../../tool_record.zig").app_tools;
const skills_domain = @import("skills.zig");
const history_import_domain = @import("history_import.zig");
const rsql = @import("../rsql.zig");
const session_state = @import("../../session_state.zig");
const store_access = @import("../access.zig");
const saved_configuration = @import("saved_configuration.zig");
const creation_domain = @import("creation.zig");
pub const CurrentConfiguration = saved_configuration.CurrentConfiguration;
pub const permissionMode = saved_configuration.permissionMode;
pub const checkSaved = saved_configuration.checkSaved;
const Faults = store_core.Faults;
const StoredAnswer = command_domain.StoredAnswer;

pub const AcceptedConfiguration = command_reply.AcceptedConfiguration;

pub const RejectedConfiguration = command_reply.RejectedConfiguration;

pub const PresetDecision = struct {
    request_digest: [32]u8,
    rejection: ?Rejection = null,

    pub const Rejection = @import("../../configure_gate.zig").PresetRejection;
};

pub const ConfigureReply = command_reply.ConfigureReply;

pub fn missingToolMessage(host_tool_set: *const tool_defs.HostToolSet, code: anytype, tools: *const command_input.ToolsField) ?tool_defs.HostToolSet.MissingTool {
    switch (code) {
        .unknown_tool, .mcp_server_unavailable => {},
        else => return null,
    }
    var names = tools.iterator();
    while (names.next()) |name| {
        switch (host_tool_set.resolve(name)) {
            .found, .matched, .app => {},
            .unknown_tool, .mcp_server_unavailable => return host_tool_set.missingTool(name),
        }
    }
    return null;
}

fn permissionModeCode(mode: []const u8) u8 {
    return if (std.mem.eql(u8, mode, "ask")) 0 else 1;
}

pub const SessionFacts = struct {
    provider: connection.Name,
    model: Bounded(model_capability.max_model_bytes) = .{},
    permission_mode: u8,
    revision: u64,
    next_position: u64,
    compaction_trigger: ?u64 = null,
    output_reservation: ?u64 = null,
    reasoning_effort: ?model_capability.ReasoningEffort = null,
    created_at: u64,
};

pub const ConfigurationContentAction = enum(u2) {
    preserve,
    import_requested,
    default_empty,
    clear,
};

pub const OutputSchemaAction = enum(u2) {
    preserve,
    import_requested,
    clear,
};

pub const ConfigurationUpdatePlan = union(enum) {
    rejected: configuration_admission.Rejection,
    update: packed struct {
        instructions: ConfigurationContentAction,
        output_schema: OutputSchemaAction,
        compaction_instructions: OutputSchemaAction,
        metadata: configuration_apply.MetadataAction,
    },
};

const configurationTokens = configuration_admission.configurationTokens;
const tokenCount = configuration_admission.tokenCount;

pub fn configurationBeforeWorkspace(
    selected_facts: []const model_catalog.Entry,
    codec: ?provider_name.Codec,
    current: ?*const CurrentConfiguration,
    requested: anytype,
) ?configuration_admission.Rejection {
    if (requested.compaction_trigger.state == .explicit_null) return .invalid_compaction_trigger;
    const compact_at = if (requested.compaction_trigger.state == .value)
        tokenCount(requested.compaction_trigger.value.slice(), false) catch return .invalid_compaction_trigger
    else if (current) |existing|
        existing.compaction_trigger
    else
        null;
    _ = configurationTokens(requested.output_reservation, null, true) catch return .invalid_output_reservation;
    if (requested.provider.state == .value) _ = connection.Name.parse(requested.provider.value.slice()) orelse return .unknown_connection;
    if (requested.label.state == .value and !tool_presentation.validLabel(requested.label.value.slice())) return .invalid_label;
    const model = if (requested.model.state == .value) requested.model.value.slice() else current.?.model.slice();
    if (compact_at) |tokens| if (model_catalog.find(selected_facts, model)) |known| {
        if (known.context_window) |window| if (tokens > window) return .compact_at_too_large;
    };
    if (compact_at) |tokens| if (tokens > std.math.maxInt(i64)) return .invalid_compaction_trigger;
    const retained_effort = if (current) |existing| effectiveReasoningEffort(existing) else null;
    const effort = switch (requested.reasoning_effort.state) {
        .omitted => retained_effort,
        .explicit_null => null,
        .value => std.meta.stringToEnum(model_capability.ReasoningEffort, requested.reasoning_effort.value.slice()) orelse
            return .unsupported_reasoning_effort,
    };
    if (!model_capability.admitsReasoningEffort(selected_facts, codec, model, effort)) return .unsupported_reasoning_effort;
    if (current) |existing| {
        const saved = model_effort.Selection.of(existing.model.slice(), retained_effort);
        if (!saved.canChangeTo(.of(model, effort))) return .effort_requires_new_session;
    }
    if (requested.reasoning_effort.state == .explicit_null and retained_effort != null) return .unsupported_reasoning_effort;
    return null;
}

pub fn effectiveReasoningEffort(current: anytype) ?model_capability.ReasoningEffort {
    return current.reasoning_effort orelse current.previous_reasoning_effort;
}

/// SQLite: a unary plus keeps a column from constraining an index.
fn hasEffortRefusalSql(comptime revision: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session_revision refusal WHERE refusal.session_ref=" ++ revision ++ ".session_ref AND refusal.refused_position IS NOT NULL AND +refusal.revision<=" ++ revision ++ ".revision)";
}

pub fn reasoningEffortOverrideSql(comptime revision: []const u8) []const u8 {
    return "CASE WHEN " ++ hasEffortRefusalSql(revision) ++ " THEN " ++ operation_effort.sourceOverrideSql(revision ++ ".session_ref", operation_effort.choiceRevisionSql(revision)) ++ " ELSE " ++ revision ++ ".reasoning_effort END";
}

pub fn previousReasoningEffortSql(comptime revision: []const u8) []const u8 {
    return "CASE WHEN " ++ revision ++ ".reasoning_effort IS NULL OR " ++ hasEffortRefusalSql(revision) ++ " THEN (SELECT " ++ operation_effort.effectiveSql("legacy") ++ " FROM model_call legacy @index(model_call_admission) WHERE legacy.session_ref=" ++ revision ++ ".session_ref AND legacy.settings_revision<=" ++ revision ++ ".revision ORDER BY legacy.session_ref DESC,legacy.admission_position DESC LIMIT 1) END";
}

pub fn planConfigurationUpdate(
    current: ?*const CurrentConfiguration,
    requested: anytype,
    workspace_matches: ?bool,
    next: *CurrentConfiguration,
) ConfigurationUpdatePlan {
    const created = current == null;
    if (requested.workspace.state == .value) {
        const matches = workspace_matches orelse unreachable;
        if (current != null and !matches) return .{ .rejected = .workspace_is_immutable };
    } else {
        std.debug.assert(workspace_matches == null);
    }
    if (current) |existing| {
        if (existing.revision == std.math.maxInt(i64)) {
            return .{ .rejected = .revision_exhausted };
        }
    }

    if (requested.provider.state == .value) next.provider = connection.Name.parse(requested.provider.value.slice()).?;
    if (requested.model.state == .value) next.model = requested.model.value;
    if (requested.permission_mode.state == .value) {
        next.permission_mode = permissionModeCode(requested.permission_mode.value.slice());
    }
    next.revision = if (created) 1 else current.?.revision + 1;
    next.compaction_trigger = configurationTokens(requested.compaction_trigger, next.compaction_trigger, false) catch unreachable;
    next.output_reservation = configurationTokens(requested.output_reservation, next.output_reservation, true) catch unreachable;
    switch (requested.reasoning_effort.state) {
        .omitted => {},
        .explicit_null => next.reasoning_effort = null,
        .value => next.reasoning_effort = std.meta.stringToEnum(model_capability.ReasoningEffort, requested.reasoning_effort.value.slice()).?,
    }
    switch (requested.label.state) {
        .omitted => {},
        .explicit_null => next.label = null,
        .value => next.label = requested.label.value,
    }

    return .{ .update = .{
        .instructions = switch (requested.instructions.state) {
            .value => .import_requested,
            .omitted, .explicit_null => if (created) .default_empty else .preserve,
        },
        .output_schema = switch (requested.output_schema.state) {
            .value => .import_requested,
            .explicit_null => .clear,
            .omitted => if (created) .clear else .preserve,
        },
        .compaction_instructions = switch (requested.compaction_instructions.state) {
            .value => .import_requested,
            .explicit_null => .clear,
            .omitted => if (created) .clear else .preserve,
        },
        .metadata = configuration_apply.metadataAction(created, requested.metadata.state),
    } };
}

pub noinline fn configureDigest(
    command: *const content_custody.ConfigureCommand,
    preset: ?*const PresetDecision,
    saved: *const command_domain.saved_command.Result,
    digest: *[32]u8,
) void {
    if (preset) |decision| {
        const saved_preset_refusal = if (saved.*) |*row|
            !row.accepted and std.meta.stringToEnum(PresetDecision.Rejection, row.code.slice()) != null
        else
            false;
        if (decision.rejection != null or saved_preset_refusal) {
            digest.* = decision.request_digest;
            return;
        }
    }
    digest.* = command.semanticDigest();
}

pub const ToolSets = struct { set: u64, loaded: ?u64 };

pub const Applied = struct {
    session: Bounded(session_id.max_reference_bytes),
    head: rsql.SessionHead,
    revision: u64,
    codec: ?provider_name.Codec = null,
    instructions_id: ?u64,
    output_schema_id: ?u64,
    instructions_updated: bool,
    changes: std.EnumSet(session_settings.SessionField) = .empty,
    settings: union(enum) { whole: *const CurrentConfiguration, tools: *const ToolSets },

    fn changedFields(applied: *const Applied) ?u64 {
        var fields: u64 = 0;
        var changed = applied.changes.iterator();
        while (changed.next()) |field| fields |= @as(u64, 1) << @backingInt(field);
        return if (fields == 0) null else fields;
    }
};

const Settings = struct {
    provider: connection.Name,
    model: Bounded(model_capability.max_model_bytes),
    instructions_id: ?u64,
    tool_set_id: u64,
    discover_mcp: ?bool,
    follow_defaults: ?bool,
    loaded_tool_set_id: ?u64,
    permission_mode: u8,
    output_schema_id: ?u64,
    compaction_trigger: ?u64,
    output_reservation: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    label: ?Bounded(tool_presentation.max_label_bytes),
    app_tool_set_id: ?u64,
    compaction_instructions_id: ?u64,
    metadata_id: ?u64,

    fn of(current: *const CurrentConfiguration) Settings {
        return .{
            .provider = current.provider,
            .model = current.model,
            .instructions_id = current.instructions_id,
            .tool_set_id = current.tool_set_id,
            .discover_mcp = current.discover_mcp,
            .follow_defaults = current.follow_defaults,
            .loaded_tool_set_id = current.loaded_tool_set_id,
            .permission_mode = current.permission_mode,
            .output_schema_id = current.output_schema_id,
            .compaction_trigger = current.compaction_trigger,
            .output_reservation = current.output_reservation,
            .reasoning_effort = current.reasoning_effort,
            .label = current.label,
            .app_tool_set_id = current.app_tool_set_id,
            .compaction_instructions_id = current.compaction_instructions_id,
            .metadata_id = current.metadata_id,
        };
    }

    fn changed(before: *const Settings, after: *const CurrentConfiguration) std.EnumSet(session_settings.SessionField) {
        var fields: std.EnumSet(session_settings.SessionField) = .empty;
        inline for (session_settings.entries) |entry| {
            if (comptime entry.changeable) {
                const name = comptime settingsField(entry);
                const old = @field(before, name);
                const next = @field(after, name);
                const same = switch (entry.kind) {
                    .text => if (entry.nullable)
                        (if (old) |value| (if (next) |other| value.eql(other.slice()) else false) else next == null)
                    else
                        old.eql(next.slice()),
                    .choice, .content, .tools, .decimal_policy, .app_tools => std.meta.eql(old, next),
                };
                fields.setPresent(@field(session_settings.SessionField, entry.field), !same);
            }
        }
        if (before.discover_mcp != after.discover_mcp or (before.follow_defaults == true) != (after.follow_defaults == true)) fields.insert(.tools);
        return fields;
    }
};

fn settingsField(comptime entry: session_settings.Entry) []const u8 {
    return switch (entry.kind) {
        .content => entry.field ++ "_id",
        else => entry.column,
    };
}

pub const creation_hint = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM command WHERE command_key=?1) AS replay," ++ session_origin.pathForReference("?2") ++ " AS workspace",
    .Args = struct { key: []const u8, parent: []const u8 },
    .Row = struct { replay: bool, workspace: *Bounded(workspace_path.max_bytes) },
    .cardinality = .optional,
});

const ParentSettings = struct { head: rsql.SessionHead, birth_id: rsql.Positive, permission_mode: u8, tool_set_id: u64, tool_mode: u64, app_lane: *Bounded(session_id.bytes), importing: bool, lane_apps: bool };

fn parentSettings(comptime local: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("parent") ++ ",parent.birth_id,head.permission_mode,head.tool_set_id," ++ tool_set.modeSql("parent") ++ " AS tool_mode,parent.app_lane," ++
            history_import_domain.importingSql("parent.session_ref") ++ " AS importing," ++
            (if (local) "head.app_tool_set_id IS NOT NULL" else "EXISTS(SELECT 1 FROM session lane" ++ rsql.headRevisionSql("lane", "lane_head") ++ "WHERE lane.session_ref=parent.app_lane AND lane_head.app_tool_set_id IS NOT NULL)") ++ " AS lane_apps FROM session parent" ++ rsql.headRevisionSql("parent", "head") ++ "JOIN session_state parent_state ON parent_state.session_ref=parent.session_ref WHERE parent.session_ref=?1 " ++
            "AND parent.archive_seq IS NULL",
        .Args = struct { session: []const u8 },
        .Row = ParentSettings,
        .cardinality = .optional,
    });
}

pub const ParentFailure = struct {
    code: configuration_admission.Rejection,
    tool: ?[]const u8 = null,

    fn from(failure: configuration_defaults.ParentRefusal) ParentFailure {
        return switch (failure) {
            .tools_not_in_parent => |name| .{ .code = .tools_not_in_parent, .tool = name },
            .permission_mode_wider_than_parent => .{ .code = .permission_mode_wider_than_parent },
        };
    }

    pub fn forConfigure(failure: ParentFailure, buffer: []u8, creating: bool) []const u8 {
        if (creating) return failure.text(buffer, "created");
        return switch (failure.code) {
            .tools_not_in_parent => std.fmt.bufPrint(buffer, "spec.tools: {s}. " ++ session_settings.child_tool_limit, .{failure.tool.?}) catch unreachable,
            .permission_mode_wider_than_parent => "spec.permissionMode: " ++ session_settings.child_permission_limit,
            else => unreachable,
        };
    }

    pub fn text(failure: ParentFailure, buffer: []u8, comptime effect: []const u8) []const u8 {
        return switch (failure.code) {
            .tools_not_in_parent => std.fmt.bufPrint(buffer, "spec.tools: {s} is not one of your tools. Nothing was " ++ effect ++ ".", .{failure.tool.?}) catch unreachable,
            .permission_mode_wider_than_parent => "spec.permissionMode: you ask before running commands, so your agents ask too. Nothing was " ++ effect ++ ".",
            .parent_workspace_forbidden => "spec.workspace is not a child setting",
            else => unreachable,
        };
    }
};

fn prepareParent(a: anytype, reference: []const u8, reads: *ConfigurationReads, local: bool) void {
    reads.inherits_parent = true;
    reads.inherited = .{ .head = undefined, .birth_id = undefined, .permission_mode = undefined, .tool_set_id = undefined, .tool_mode = undefined, .app_lane = &reads.parent_lane, .importing = undefined, .lane_apps = undefined };
    switch (local) {
        inline else => |only_parent| a.readInto(parentSettings(only_parent), .{ .session = reference }, &reads.inherited, &reads.parent_found),
    }
}

const birth_grant = rsql.Read(.{
    .sql = "SELECT permission_mode,tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1",
    .Args = struct { session: []const u8 },
    .Row = struct { permission_mode: u8, tool_set_id: u64 },
    .cardinality = .optional,
});

const Grant = struct {
    birth: birth_grant.Row = undefined,
    found: store_access.Found = .missing,
    names: std.ArrayList(u8) = .empty,
    invalid: bool = false,

    fn project(self: *Grant, a: anytype, tools: u64, apps: u64, mode: u64) !void {
        self.names = .initBuffer(try a.declarationArena().alloc(u8, tool_set.max_offered_names_bytes));
        tool_offer.project(a, tools, null, apps, 0, mode, self);
    }

    pub fn visit(self: *Grant, row: *const tool_offer.OfferedRecord) bool {
        if (row.owner == .rui and row.name.eql(@import("../../codecs/responses_clock.zig").name)) return true;
        if (self.names.items.len != 0) self.names.appendBounded(',') catch return self.fail();
        self.names.appendSliceBounded(row.name.slice()) catch return self.fail();
        return true;
    }

    fn fail(self: *Grant) bool {
        self.invalid = true;
        return false;
    }
};

fn preferences(configuration: *const content_custody.Configuration) configuration_defaults.Preferences {
    const saved = if (configuration.preferences) |*value| value else return .{};
    return .{
        .reasoning_effort = if (saved.reasoning_effort.state == .value) saved.reasoning_effort.value.slice() else null,
        .permission_mode = if (saved.permission_mode.state == .value) saved.permission_mode.value.slice() else null,
    };
}

pub const ParentCreation = enum { attached_agent, standalone_agent, configure };

pub fn checkParent(configuration: *const content_custody.Configuration, reads: *ConfigurationReads) ?configuration_admission.Rejection {
    if (!reads.inherits_parent) return null;
    if (!reads.parent_found.get()) return .unknown_session;
    if (reads.inherited.importing) return .session_importing;
    if (configure_shape.modelRejection(&configuration.model)) |code| return code;
    if (configuration.model.state != .value) return null;
    if (configuration.workspace.state != .omitted) {
        reads.parent_failure = .{ .code = .parent_workspace_forbidden };
        return .parent_workspace_forbidden;
    }
    reads.creator = configuration.parent.value.slice()[0..session_id.bytes].*;
    return null;
}

const ConfigurationView = struct {
    workspace: *const @FieldType(content_custody.Configuration, "workspace"),
    provider: *const @FieldType(content_custody.Configuration, "provider"),
    model: *const @FieldType(content_custody.Configuration, "model"),
    instructions: *const @FieldType(content_custody.Configuration, "instructions"),
    tools: *const @FieldType(content_custody.Configuration, "tools"),
    loaded_tools: *const @FieldType(content_custody.Configuration, "loaded_tools"),
    permission_mode: *const @FieldType(content_custody.Configuration, "permission_mode"),
    output_schema: *const @FieldType(content_custody.Configuration, "output_schema"),
    compaction_trigger: *const @FieldType(content_custody.Configuration, "compaction_trigger"),
    output_reservation: *const @FieldType(content_custody.Configuration, "output_reservation"),
    reasoning_effort: *const @FieldType(content_custody.Configuration, "reasoning_effort"),
    label: *const @FieldType(content_custody.Configuration, "label"),
    compaction_instructions: *const @FieldType(content_custody.Configuration, "compaction_instructions"),
    metadata: *const @FieldType(content_custody.Configuration, "metadata"),
    parent: *const @FieldType(content_custody.Configuration, "parent"),

    fn init(self: *ConfigurationView, configuration: *const content_custody.Configuration) void {
        inline for (@typeInfo(ConfigurationView).@"struct".field_names) |field| @field(self, field) = &@field(configuration, field);
    }
};

pub const ConfigurationReads = struct {
    configuration: ConfigurationView = undefined,
    defaults: configuration_defaults.Resolved = undefined,
    next: CurrentConfiguration,
    validated: ValidatedConfiguration = undefined,
    step: union(enum) { validating: Validating, applying: ApplyState } = undefined,
    applied: Applied = undefined,
    found: store_access.Found = .missing,
    reference: [session_id.bytes]u8 = undefined,
    origin: creation_domain.Origin = undefined,
    origin_found: store_access.Found = .missing,
    candidate: creation_domain.reference_taken.Result = undefined,
    publication: Publication = undefined,
    instructions: content_domain.Import = undefined,
    output_schema: content_domain.Import = undefined,
    compaction_instructions: content_domain.Import = undefined,
    metadata: content_domain.Import = undefined,
    empty: content_domain.Import = content_domain.empty_content,
    pair: ?content_domain.Pair = null,
    tools: ?tool_set.Selection = null,
    loaded_tools: ?tool_set.Selection = null,
    saved_tools: command_input.ToolsField = undefined,
    saved_loaded: command_input.ToolsField = undefined,
    creator: ?[session_id.bytes]u8 = null,
    inherits_parent: bool = false,
    inherited: ParentSettings = undefined,
    parent_lane: Bounded(session_id.bytes) = .{},
    parent_found: store_access.Found = .missing,
    grant: Grant = .{},
    compaction_choice: struct { row: compaction_choice.Row = undefined, found: store_access.Found = .missing } = .{},
    compaction_choice_before: ?bool = null,
    compaction_choice_after: ?bool = null,
    parent_failure: ?ParentFailure = null,
    missing: ?required_settings.Missing = null,
    apps: tool_set.AppSet = .{},
    lane: tool_set.LaneApps = .{},
    host: tool_set.RequestedHost = undefined,
    lane_tools: tool_defs.HostToolSet = .{ .records = &.{}, .digests = &.{} },
    fresh: struct { row: fresh_selection_read.Row = undefined, found: store_access.Found = .missing, checked: bool = false } = .{},

    pub fn registerBirth(reads: *const ConfigurationReads, r: anytype, sender: Birth, child: *const Birth, attached: bool) !void {
        const parent = &reads.inherited;
        if (!std.mem.eql(u8, &parent.head.ref, &sender.ref) or sender.seq != parent.birth_id.get()) return error.CorruptStore;
        if (!attached) return;
        @import("session_child.zig").Children.register(r, &parent.head.ref, &child.ref, child.seq);
        (try r.positions(parent.head)).event(.child_started);
    }

    pub fn servesProvider(reads: *const ConfigurationReads, served: *const provider_route.Served, configuration: *const content_custody.Configuration) bool {
        return reads.connectionRefusal(served, configuration) == null;
    }

    pub const ConnectionRefusal = union(enum) {
        unknown: connection.Name,
        unavailable: connection.Name,
    };

    pub fn connectionRefusal(reads: *const ConfigurationReads, served: *const provider_route.Served, configuration: *const content_custody.Configuration) ?ConnectionRefusal {
        const saved: ?connection.Name = if (reads.found.get())
            reads.next.provider
        else
            null;
        const provider = if (configuration.provider.state == .value)
            connection.Name.parse(configuration.provider.value.slice()) orelse return null
        else
            saved orelse required_settings.resolveProvider(null, served) orelse return null;
        if (served.route(provider.slice()) != .unserved) return null;
        for (served.configured) |*entry| if (entry.value.name.eql(provider)) return .{ .unavailable = provider };
        return .{ .unknown = provider };
    }

    pub fn checkHost(reads: *const ConfigurationReads) !void {
        _ = try reads.host.checked();
    }

    pub fn hostMissingTool(reads: *const ConfigurationReads, code: anytype, requested: *const command_input.ToolsField) ?tool_defs.HostToolSet.MissingTool {
        return missingToolMessage(reads.host.checked() catch unreachable, code, requested);
    }

    pub fn missingTool(reads: *const ConfigurationReads, code: anytype) ?tool_defs.HostToolSet.MissingTool {
        return missingToolMessage(&reads.lane_tools, code, reads.configuration.tools);
    }

    fn instructionsValue(reads: *ConfigurationReads, configuration: *const content_custody.Configuration) *content_domain.Import {
        return if (configuration.instructions.state == .value) &reads.instructions else &reads.empty;
    }
};

test "a model-requiring command names its requested connection, else its saved Session's, else the Host's one" {
    const all = provider_route.builtIns(.endpoint);
    const none: provider_route.Served = .{};
    const Case = struct { requested: ?[]const u8 = null, saved: ?[]const u8 = null, served: ?*const provider_route.Served = null, want: bool };
    const cases = [_]Case{
        .{ .requested = "openai", .want = true },
        .{ .requested = "ghost", .want = false },
        .{ .requested = "not a name", .want = true },
        .{ .requested = "openai", .saved = "ghost", .want = true },
        .{ .requested = "ghost", .saved = "codex", .want = false },
        .{ .saved = "codex", .want = true },
        .{ .saved = "ghost", .want = false },
        .{ .want = true },
        .{ .served = &none, .want = false },
    };
    for (cases) |case| {
        var reads: ConfigurationReads = .{ .next = .{} };
        if (case.saved) |name| {
            reads.found = .found;
            reads.next.provider = connection.Name.parse(name).?;
        }
        var configuration: content_custody.Configuration = .{};
        if (case.requested) |name| {
            configuration.provider.state = .value;
            try configuration.provider.value.set(name);
        }
        try std.testing.expectEqual(case.want, reads.servesProvider(case.served orelse &all, &configuration));
    }
}

pub fn compactsWith(codec: provider_name.Codec, host_compacts: bool) bool {
    return host_compacts or codecs.compacts(codec);
}

test "a Session compacts on every codec, with or without its instructions" {
    for (std.enums.values(provider_name.Codec)) |codec| {
        try std.testing.expect(compactsWith(codec, compaction_writer.hostWrote(false, codec, true)));
        try std.testing.expect(compactsWith(codec, compaction_writer.hostWrote(false, codec, false)));
    }
}

pub fn compacts(current: *const CurrentConfiguration) bool {
    return compactsWith(current.codec, compaction_writer.hostWrote(false, current.codec, current.compaction_instructions_id != null));
}

const saved_session = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT session.provider,head.codec,head.model,head.instructions_content_id AS instructions_id,head.tool_set_id,head.loaded_tool_set_id,head.permission_mode," ++
        "head.output_schema_content_id AS output_schema_id,session.revision,(SELECT state.next_position FROM session_state state WHERE state.session_ref=session.session_ref) AS next_position,head.compaction_trigger,head.output_reservation," ++
        reasoningEffortOverrideSql("head") ++ " AS reasoning_effort,session.label,session.created_at,session.parent_ref,head.app_tool_set_id,session.app_lane,head.compaction_instructions_content_id AS compaction_instructions_id,head.metadata_content_id AS metadata_id," ++ previousReasoningEffortSql("head") ++ " AS previous_reasoning_effort,session.discover_mcp,session.follow_defaults FROM session" ++
        rsql.headRevisionSql("session", "head") ++ "WHERE session.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = CurrentConfiguration,
    .cardinality = .optional,
});

const advance_publication = rsql.Write(.{
    .sql = "UPDATE session_publication SET last_seq=last_seq+?1 WHERE slot=1 AND last_seq>=0 AND last_seq<=?2",
    .Args = struct { count: u64, limit: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const publication_end = rsql.Read(.{
    .sql = "SELECT last_seq FROM session_publication WHERE slot=1",
    .Args = struct {},
    .Row = struct { last_seq: rsql.Positive },
    .cardinality = .one,
});

pub const CreatedSeq = struct { value: u64 };

pub const Publication = struct {
    count: u64,
    end: publication_end.Result,

    pub fn allocate(batch: *Publication, a: anytype, count: u64) !void {
        if (count == 0 or count > std.math.maxInt(i64)) return error.CorruptStore;
        batch.count = count;
        a.write(advance_publication, .{ .count = count, .limit = std.math.maxInt(i64) - count });
        a.read(publication_end, .{}, &batch.end);
    }

    pub fn at(batch: *const Publication, ordinal: u64) !CreatedSeq {
        const last = batch.end.last_seq.get();
        if (last < batch.count or ordinal >= batch.count) return error.CorruptStore;
        return .{ .value = last - batch.count + 1 + ordinal };
    }
};

const insert_session = rsql.Write(.{
    .sql = "INSERT INTO session(session_ref,revision," ++
        "provider,label,birth_id,parent_ref,creator_ref,app_lane,discover_mcp,parent_birth,follow_defaults,created_seq) " ++
        "VALUES(@session(?1),1,?2,?3,?4,?5,?6,COALESCE(?7,@session(?1)),?8,?9,?10,?11)",
    .Args = struct {
        session: rsql.SessionHead,
        provider: connection.Name,
        label: ?[]const u8,
        birth_id: u64,
        parent: ?Bounded(session_id.bytes),
        creator: ?Bounded(session_id.bytes),
        lane: ?Bounded(session_id.bytes),
        discover_mcp: ?bool,
        parent_birth: ?u64,
        follow_defaults: ?bool,
        created_seq: u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn insertSession(a: anytype, head: rsql.SessionHead, creation: *const Creation, created_seq: CreatedSeq) void {
    const next = creation.settings;
    const parent = creation.parent;
    a.created(head, if (parent == null) .idle else .in_tree);
    a.write(insert_session, .{
        .session = head,
        .provider = next.provider,
        .label = if (next.label) |*label| label.slice() else null,
        .birth_id = creation.birth.seq,
        .created_seq = created_seq.value,
        .parent = if (parent) |*value| Bounded(session_id.bytes).from(&value.ref) catch unreachable else null,
        .parent_birth = if (parent) |value| value.seq else null,
        .creator = if (creation.creator) |*reference| Bounded(session_id.bytes).from(reference) catch unreachable else null,
        .lane = creation.lane,
        .discover_mcp = next.discover_mcp,
        .follow_defaults = next.follow_defaults,
    });
    a.write(insert_state, .{ .session = head, .detail = if (parent == null) session_state.detail.idle_text else session_state.detail.tree_text, .offer_key = if (creation.offer) |offer| offer.key else null, .offer_set = if (creation.offer) |offer| offer.set else null });
}

const insert_state = rsql.Write(.{
    .sql = "INSERT INTO session_state(session_ref,next_position,open_turn_id,open_operation_id,detail,offer_key,offer_set) VALUES(@session(?1),1,NULL,NULL,?2,?3,?4)",
    .Args = struct { session: rsql.SessionHead, detail: []const u8, offer_key: ?u64, offer_set: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const compaction_choice = rsql.Read(.{
    .sql = "SELECT compaction_default_derived AS default_derived FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { default_derived: ?bool },
    .cardinality = .optional,
});

const update_compaction_choice = rsql.Write(.{
    .sql = "UPDATE session SET compaction_default_derived=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, default_derived: bool },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn writeCompactionChoice(a: anytype, head: rsql.SessionHead, before: ?bool, after: ?bool) void {
    if (after == before) return;
    a.write(update_compaction_choice, .{ .session = head, .default_derived = after orelse unreachable });
}

const update_session = rsql.Write(.{
    .sql = "UPDATE session SET revision=?2,provider=?3,label=?4,discover_mcp=?5,follow_defaults=?6 WHERE session_ref=@session(?1)",
    .Args = struct {
        session: rsql.SessionHead,
        revision: u64,
        provider: connection.Name,
        label: ?[]const u8,
        discover_mcp: ?bool,
        follow_defaults: ?bool,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.SessionUpdateFailed } },
});

pub const update_session_sql = update_session.sql;

const insert_revision = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO session_revision(session_ref,revision,command_key,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,app_tool_set_id," ++
        "permission_mode,output_schema_content_id,provider,codec,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision," ++
        "compaction_instructions_content_id,metadata_content_id,changed_fields,change_position,changed_at) " ++
        "SELECT s.session_ref,s.revision,?2,CASE WHEN ?6 THEN ?13 ELSE prior.model END,CASE WHEN ?6 THEN ?14 ELSE prior.instructions_content_id END,?3,?11 AS tool_set_id,?12 AS loaded_tool_set_id," ++
        "CASE WHEN ?6 THEN ?15 ELSE prior.app_tool_set_id END,CASE WHEN ?6 THEN ?16 ELSE prior.permission_mode END," ++
        "CASE WHEN ?6 THEN ?17 ELSE prior.output_schema_content_id END,s.provider," ++
        "CASE WHEN ?5 IS NULL THEN prior.codec ELSE ?5 END," ++
        "CASE WHEN ?6 THEN ?18 ELSE prior.compaction_trigger END,CASE WHEN ?6 THEN ?19 ELSE prior.output_reservation END," ++
        "CASE WHEN ?6 THEN ?20 ELSE prior.reasoning_effort END,s.label,CASE WHEN s.revision=1 OR ?4 THEN s.revision ELSE prior.effort_source_revision END," ++
        "CASE WHEN ?6 THEN ?7 ELSE prior.compaction_instructions_content_id END," ++
        "CASE WHEN ?6 THEN ?8 ELSE prior.metadata_content_id END," ++
        "?9,?10,CASE WHEN ?9 IS NULL THEN NULL ELSE @now END FROM session s " ++
        "LEFT JOIN session_revision prior ON prior.session_ref=s.session_ref AND prior.revision=?21 WHERE s.session_ref=@session(?1)",
    .Args = struct {
        session: rsql.SessionHead,
        command_key: []const u8,
        instructions_updated: bool,
        effort_choice: bool,
        codec: ?[]const u8,
        carries_beside: bool,
        compaction_instructions_id: ?u64,
        metadata_id: ?u64,
        changed_fields: ?u64,
        change_position: ?u64,
        tool_set_id: u64,
        loaded_tool_set_id: ?u64,
        model: []const u8,
        instructions_id: ?u64,
        app_tool_set_id: ?u64,
        permission_mode: u8,
        output_schema_id: ?u64,
        compaction_trigger: ?u64,
        output_reservation: ?u64,
        reasoning_effort: ?model_capability.ReasoningEffort,
        prior_revision: u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn readSaved(a: anytype, session_ref: []const u8, current: *CurrentConfiguration, found: *store_access.Found) void {
    a.readInto(saved_session, .{ .session = session_ref }, current, found);
}

pub noinline fn prepareConfiguration(a: anytype, session: []const u8, configuration: *const content_custody.Configuration, reads: *ConfigurationReads, host: *const store_core.HostTools, local_parent: bool, missing: ?required_settings.Missing) !void {
    reads.* = .{ .missing = missing, .next = .{} };
    const creating = session.len == 0;
    reads.configuration.init(configuration);
    reads.host.prepare(a, host, &configuration.tools);
    if (creating) {
        if (configuration.parent.state == .value) prepareParent(a, configuration.parent.value.slice(), reads, local_parent);
    } else {
        readSaved(a, session, &reads.next, &reads.found);
        if (configuration.tools.state == .value or configuration.permission_mode.state == .value) {
            a.readInto(birth_grant, .{ .session = session }, &reads.grant.birth, &reads.grant.found);
        }
    }
    const instructions: ?*content_domain.Import = if (configuration.instructions.state == .value) requested: {
        reads.instructions = content_domain.sealedIdentity(&configuration.instructions);
        break :requested &reads.instructions;
    } else if (creating) &reads.empty else null;
    const output_schema: ?*content_domain.Import = if (configuration.output_schema.state == .value) requested: {
        reads.output_schema = content_domain.sealedIdentity(&configuration.output_schema);
        break :requested &reads.output_schema;
    } else null;
    if (instructions != null and output_schema != null) {
        reads.pair = .{ .first = null, .second = null };
        content_domain.lookupPair(a, instructions.?, output_schema.?, &reads.pair.?);
    } else if (instructions orelse output_schema) |value| content_domain.lookup(a, value);
    if (configuration.compaction_instructions.state == .value) {
        reads.compaction_instructions = content_domain.sealedIdentity(&configuration.compaction_instructions);
        content_domain.lookup(a, &reads.compaction_instructions);
    }
    if (configuration.metadata.state == .value) {
        reads.metadata = content_domain.sealedIdentity(&configuration.metadata);
        content_domain.lookup(a, &reads.metadata);
    }
}

const select_loaded = "(?2=1 AND head.loaded_tool_set_id IS NOT NULL AND NOT " ++ tool_set.missingDiscoverySql("head.loaded_tool_set_id", "?3") ++ ")";

const selected_names = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool.name,ht.tool_record_id IS NOT NULL AS available,coalesce(ht.remote_name,'') AS remote_name,coalesce(ht.owner,'rui') AS owner,coalesce(ht.server,'') AS server,coalesce(ht.replay,'') AS replay,coalesce(ht.restart_limit,0) AS restart_limit,coalesce(ht.wait_ms,0) AS wait_ms,hd.digest AS description,hs.digest AS input_schema " ++
        "FROM session s" ++ rsql.headRevisionSql("s", "head") ++ "JOIN tool_set_member member ON member.tool_set_id IN (head.tool_set_id,head.loaded_tool_set_id,?3) JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        "LEFT JOIN tool_record ht ON ht.tool_record_id=" ++ tool_set.installedRecordSql("tool", "?3") ++
        " AND (s.app_lane=s.session_ref OR tool.owner<>'mcp' OR ht.tool_record_id=tool.tool_record_id) " ++
        content_domain.Field.join("hd", "ht.description_content_id") ++ content_domain.Field.join("hs", "ht.input_schema_content_id") ++
        "WHERE s.session_ref=?1 AND " ++
        tool_set.effectiveSql(
            "tool",
            "(CASE WHEN " ++ select_loaded ++ " THEN head.loaded_tool_set_id ELSE head.tool_set_id END)",
            "?3",
            "(CASE WHEN " ++ select_loaded ++ " THEN 0 ELSE " ++ tool_set.modeSql("s") ++ " END)",
        ) ++ " " ++
        "AND NOT " ++ tool_defs.sql.retired("tool.owner", "tool.name") ++
        " AND (ht.tool_record_id IS NOT NULL OR tool.owner='app' OR tool.owner='mcp' OR " ++ tool_defs.sql.privateRead("tool.owner", "tool.name") ++ ") ORDER BY tool.name",
    .Args = struct { session: []const u8, loaded: bool = false, host: u64 },
    .Row = struct { name: Bounded(tool_defs.max_name_bytes), available: bool, remote_name: Bounded(tool_defs.max_remote_bytes), owner: tool_defs.Owner, server: Bounded(tool_defs.max_server_bytes), replay: Bounded(6), restart_limit: u64, wait_ms: u64, description: ?[32]u8, input_schema: ?[32]u8 },
    .cardinality = .each,
});

const NameSelection = struct {
    host: ?*tool_set.RequestedHost = null,
    names: *command_input.ToolsField,
    filter: ?*const command_input.ToolsField = null,
    invalid: bool = false,

    fn init(names: *command_input.ToolsField, filter: ?*const command_input.ToolsField) NameSelection {
        names.* = .{ .state = .value };
        return .{ .names = names, .filter = filter };
    }

    fn queue(self: *NameSelection, a: anytype, args: selected_names.Args) void {
        a.readEach(selected_names, args, tool_name.max_tools + 1, self);
    }

    pub fn visit(self: *NameSelection, row: *const selected_names.Row) bool {
        if (!self.keep(row.name.slice())) return false;
        if (self.host) |host| host.appendSaved(self.names, row) catch return self.fail();
        return true;
    }

    fn fail(self: *NameSelection) bool {
        self.invalid = true;
        return false;
    }

    fn keep(self: *NameSelection, name: []const u8) bool {
        if (self.filter) |filter| if (!filter.contains(name)) return true;
        self.names.append(name) catch return self.fail();
        return true;
    }
};

fn loadedToolsRejection(tools: *const command_input.ToolsField, loaded: *const command_input.ToolsField) ?configuration_admission.Rejection {
    var names = loaded.iterator();
    while (names.next()) |name| if (!tools.contains(name)) return .loaded_tools_not_in_tools;
    if (loaded.count < tools.count and !loaded.contains(configuration_defaults.discovery_tool)) return .loaded_tools_unreachable;
    return null;
}

fn loadedTools(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    const requested = &reads.configuration;
    const creating = request.session.len == 0;
    if (requested.loaded_tools.state != .value and
        (creating or requested.tools.state != .value or reads.next.loaded_tool_set_id == null)) return finishValidation(request, reads);
    const v = &reads.step.validating;
    v.tools = if (creating or requested.tools.state == .value) requested.tools else &reads.saved_tools;
    if (requested.loaded_tools.state == .value) {
        v.loaded = requested.loaded_tools;
        return selectLoaded(a, request, reads);
    }
    v.names = NameSelection.init(&reads.saved_loaded, v.tools);
    v.names.queue(a, .{ .session = request.session, .host = reads.host.id, .loaded = true });
    return .{ .round = .saved_loaded };
}

fn selectLoaded(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    const v = &reads.step.validating;
    if (loadedToolsRejection(v.tools, v.loaded)) |rejection| {
        if (rejection == .loaded_tools_unreachable and
            reads.configuration.tools.state == .value and
            reads.configuration.loaded_tools.state == .omitted)
        {
            return finishValidation(request, reads);
        }
        return .{ .rejected = rejection };
    }
    const selecting_tools = request.session.len == 0 or reads.configuration.tools.state == .value;
    if (v.loaded.count == v.tools.count and (selecting_tools or reads.next.follow_defaults != true)) return finishValidation(request, reads);
    if (selecting_tools) {
        reads.loaded_tools = tool_set.Selection.of(&reads.lane_tools, v.loaded, try request.declarations.create(tool_set.SelectionDetail)) orelse return error.CorruptStore;
        tool_set.lookupSelection(a, &reads.loaded_tools.?);
        return .{ .round = .loaded };
    }
    reads.lane_tools.requested = null;
    request.saved.* = reads.host.savedSelection(v.loaded);
    if (reads.next.follow_defaults == true)
        request.saved.queueWithDefaults(a, reads.next.tool_set_id, request.tools.set_id)
    else
        request.saved.queue(a, reads.next.tool_set_id);
    return .{ .round = .loaded_source };
}

fn savedNames(reads: *const ConfigurationReads) error{CorruptStore}!void {
    if (reads.step.validating.names.invalid) return error.CorruptStore;
}

pub const targetRejection = configure_shape.targetRejection;

pub const ValidatedConfiguration = struct {
    content_actions: @FieldType(ConfigurationUpdatePlan, "update"),
    before: ?Settings,
};

pub const LegacyWorkspace = union(enum) { parent: []const u8, supplied: []const u8 };

pub const Request = struct {
    io: std.Io,
    tools: *const store_core.HostTools,
    served: *const provider_route.Served,
    session: []const u8,
    configuration: *const content_custody.Configuration,
    initial_skills: ?*const skills_domain.Initial,
    saved: *tool_set.SavedSelection,
    declarations: std.mem.Allocator,
    parent_creation: ParentCreation = .configure,
    legacy_workspace: ?LegacyWorkspace = null,
    reserved_ref: ?[session_id.bytes]u8 = null,
    app_offer: ?tool_set.AppOffer = null,
    receipt: ?*command_reply.CreationConfiguration = null,
};

pub const ValidationRound = enum { saved_tools, lane, declaration_host, model, saved_loaded, loaded_source, loaded };

pub const Validation = union(enum) {
    round: ValidationRound,
    rejected: configuration_admission.Rejection,
    ready: *const ValidatedConfiguration,
};

const Validating = struct {
    model: model_facts.Model,
    destination: configuration_admission.Destination,
    tool_capabilities: configuration_defaults.ToolCapabilities,
    workspace_matches: ?bool,
    tools: *const command_input.ToolsField,
    loaded: *const command_input.ToolsField,
    names: NameSelection,
};

pub fn validateStep(a: anytype, request: *const Request, reads: *ConfigurationReads, ran: ?ValidationRound) !Validation {
    try reads.checkHost();
    const at = ran orelse return validateRequest(a, request, reads);
    switch (at) {
        .saved_tools => {
            try savedNames(reads);
            return prepareLane(a, request, reads);
        },
        .lane => return validateLane(a, request, reads),
        .declaration_host => return afterDeclaration(a, request, reads),
        .model => return validateModel(a, request, reads),
        .saved_loaded => {
            try savedNames(reads);
            reads.step.validating.loaded = &reads.saved_loaded;
            return selectLoaded(a, request, reads);
        },
        .loaded_source => {
            reads.loaded_tools = try request.saved.selection(try request.declarations.create(tool_set.SelectionDetail));
            tool_set.lookupSelection(a, &reads.loaded_tools.?);
            return .{ .round = .loaded };
        },
        .loaded => return finishValidation(request, reads),
    }
}

test "a saved configuration for a report reads its label as one line and fails without an instructions id" {
    var current: CurrentConfiguration = .{
        .model = .{ .len = 0 },
        .instructions_id = 1,
        .revision = 1,
        .created_at = 1,
        .tool_set_id = 1,
        .label = try Bounded(tool_presentation.max_label_bytes).from("two\nlines"),
    };
    try current.checkForReport();
    try std.testing.expectEqualStrings("two lines", current.label.?.slice());

    current.instructions_id = null;
    try std.testing.expectError(error.CorruptStore, current.checkForReport());
}

fn metadataRejection(request: *const Request) !?configuration_admission.Rejection {
    const field = &request.configuration.metadata;
    if (field.length > session_metadata.max_bytes) return .invalid_metadata;
    const bytes = try declarationBytes(request.io, field, request.declarations);
    return if (try session_metadata.valid(request.declarations, bytes)) null else .invalid_metadata;
}

fn declareAppTools(request: *const Request, reads: *ConfigurationReads) !?configuration_admission.Rejection {
    if (isChild(request, reads)) return .app_tools_on_child;
    const field = &request.configuration.app_tools;
    if (field.length > app_tools.max_document_bytes) return .app_tools_too_large;
    const bytes = try declarationBytes(request.io, field, request.declarations);
    const declaration = switch (app_tools.parse(request.declarations, bytes)) {
        .refused => |refusal| return switch (refusal) {
            inline else => |tag| @field(configuration_admission.Rejection, @tagName(tag)),
        },
        .declared => |declared| declared,
    };
    for (declaration.records) |*record| if ((try reads.host.checked()).hasHost(record.name)) return .app_tool_host_clash;
    reads.apps.declaration = declaration;
    return null;
}

fn isChild(request: *const Request, reads: *const ConfigurationReads) bool {
    if (request.session.len == 0) return reads.inherits_parent;
    const lane = reads.next.app_lane orelse return false;
    return !std.mem.eql(u8, lane.slice(), request.session);
}

fn declarationBytes(io: std.Io, field: *const content_custody.ContentField, arena: std.mem.Allocator) ![]const u8 {
    if (field.borrowedBytes()) |bytes| return bytes;
    const range = field.sealedRange() orelse return error.MissingContentCustody;
    const bytes = try arena.alloc(u8, @intCast(range.length));
    const read = try range.file.readPositionalAll(io, bytes, range.offset);
    if (read != bytes.len) return error.ContentChanged;
    return bytes;
}

fn validateRequest(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    const session = request.session;
    const configuration = &reads.configuration;
    const creating = session.len == 0;
    const shape: configure_shape.Shape = .{
        .session = session,
        .preferences = request.configuration.preferences != null,
        .permission_mode = configuration.permission_mode,
        .model = configuration.model,
    };
    if (configure_shape.shapeRejection(shape)) |rejection| return .{ .rejected = rejection };
    if (configuration.output_schema.state == .value) {
        const valid = if (configuration.output_schema.borrowedBytes()) |bytes|
            try model_settlement_domain.validateJsonBytes(bytes)
        else
            try model_settlement_domain.validateJsonFile(request.io, configuration.output_schema);
        if (!valid) return .{ .rejected = .invalid_output_schema };
    }

    if (reads.pair) |*rows| content_domain.foundPair(rows, reads.instructionsValue(request.configuration), &reads.output_schema);
    const next = &reads.next;
    if (reads.found.get()) try checkSaved(next);
    const target: configure_shape.Target = .{ .creating = creating, .found = reads.found.get(), .parent = configuration.parent.state != .omitted };
    if (configure_shape.targetSessionRejection(target)) |rejection| return .{ .rejected = rejection };
    reads.lane = .{};
    if (creating and reads.inherits_parent and reads.parent_found.get()) {
        if (request.app_offer) |offer| {
            if (!reads.parent_lane.eql(&offer.lane)) return error.CorruptStore;
            reads.inherited.lane_apps = offer.set_id != null;
        } else if (request.reserved_ref != null and !reads.parent_lane.eql(&reads.inherited.head.ref)) return error.MissingAppLaneOffer;
    }
    if (creating) if (checkParent(request.configuration, reads)) |code| return .{ .rejected = code };
    const basis = switch (configuration_admission.connectionBasis(.{
        .saved = if (creating) null else next.savedConnection(),
        .provider = configuration.provider,
        .model = configuration.model.state == .value,
    }, request.served)) {
        .missing => |missing| {
            reads.missing = if (reads.missing) |initial| .{ .bits = missing.bits | initial.bits } else missing;
            return .{ .rejected = .missing_settings };
        },
        .rejected => |rejection| return .{ .rejected = rejection },
        .basis => |basis| basis,
    };
    if (reads.missing != null) return .{ .rejected = .missing_settings };
    const destination = switch (configuration_admission.chooseProvider(.{
        .compaction_trigger = configuration.compaction_trigger,
        .output_reservation = configuration.output_reservation,
        .provider = configuration.provider,
        .model = if (configuration.model.state == .value) configuration.model.value.slice() else next.model.slice(),
        .effort = if (!creating and configuration.reasoning_effort.state == .omitted)
            effectiveReasoningEffort(next)
        else
            configuration_defaults.requestedEffort(configuration.reasoning_effort, preferences(request.configuration)),
    }, basis, request.served)) {
        .rejected => |code| return .{ .rejected = code },
        .chosen => |chosen| chosen,
    };
    reads.step = .{ .validating = undefined };
    const v = &reads.step.validating;
    v.destination = destination;
    v.tools = configuration.tools;
    if (creating) next.provider = destination.provider;
    if (creating or configuration.tools.state == .value) return prepareLane(a, request, reads);

    const recheck = destination.change == .connection or destination.codec != next.codec;
    if (!recheck and configuration.loaded_tools.state != .value) return prepareLane(a, request, reads);
    v.names = NameSelection.init(&reads.saved_tools, null);
    if (recheck) {
        reads.host.borrow(&reads.saved_tools);
        v.names.host = &reads.host;
        v.tools = &reads.saved_tools;
    }
    v.names.queue(a, .{ .session = session, .host = reads.host.id });
    return .{ .round = .saved_tools };
}

fn prepareLane(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    const creating = request.session.len == 0;
    if (creating and reads.inherits_parent and request.configuration.tools.state == .omitted) {
        try reads.grant.project(a, reads.inherited.tool_set_id, 0, reads.inherited.tool_mode);
        return .{ .round = .lane };
    }
    if (request.configuration.app_tools.state == .value) return validateLane(a, request, reads);
    if (!namesLaneTool(try reads.host.checked(), reads.step.validating.tools)) return validateLane(a, request, reads);
    if (request.app_offer) |offer| {
        reads.lane.queueOffer(a, offer, request.tools.set_id);
        return .{ .round = .lane };
    }
    const app_lane: ?[]const u8 = if (reads.next.app_lane) |*ref| ref.slice() else null;
    if (configure_shape.laneToCheck(creating, reads.parent_lane.slice(), app_lane)) |ref| reads.lane.queue(a, ref, request.tools.set_id);
    return .{ .round = .lane };
}

fn namesLaneTool(host_tool_set: *const tool_defs.HostToolSet, tools: *const @FieldType(content_custody.Configuration, "tools")) bool {
    if (tools.state != .value) return false;
    var names = tools.iterator();
    while (names.next()) |name| if (!host_tool_set.hasHost(name)) return true;
    return false;
}

fn validateLane(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    try reads.lane.check();
    const configuration = &reads.configuration;
    const destination = &reads.step.validating.destination;
    if (request.configuration.app_tools.state == .value) if (try declareAppTools(request, reads)) |code| return .{ .rejected = code };
    const declared_apps: []const tool_defs.Record = if (reads.apps.declaration) |declared| declared.records else &.{};
    if (tool_defs.requiredRead(destination.codec) != null) {
        for ([_]*const command_input.ToolsField{ configuration.tools, configuration.loaded_tools }) |field| {
            var names = field.iterator();
            while (names.next()) |name| if (codecs.reservedName(destination.codec, name)) return .{ .rejected = .model_not_allowed };
        }
        for (declared_apps) |app| if (codecs.reservedName(destination.codec, app.name)) return .{ .rejected = .app_tool_host_clash };
    }
    if (declared_apps.len != 0 and reads.host.checkDeclaration(a, declared_apps)) {
        return .{ .round = .declaration_host };
    }
    return afterDeclaration(a, request, reads);
}

fn afterDeclaration(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    if (reads.host.clash) return .{ .rejected = .app_tool_host_clash };
    const configuration = &reads.configuration;
    const creating = request.session.len == 0;
    if (request.configuration.metadata.state == .value) if (try metadataRejection(request)) |code| return .{ .rejected = code };
    reads.lane_tools = if (reads.apps.declaration) |*declaration| declaredLaneTools(try reads.host.checked(), declaration) else reads.lane.view(try reads.host.checked());
    if (isChild(request, reads) and configuration.tools.state == .value) {
        if (creating) {
            try reads.grant.project(a, reads.inherited.tool_set_id, reads.lane.set, reads.inherited.tool_mode);
        } else {
            if (!reads.grant.found.get()) return error.CorruptStore;
            try reads.grant.project(a, reads.grant.birth.tool_set_id, reads.lane.set, tool_set.child_mode);
        }
    }
    const v = &reads.step.validating;
    const destination = &v.destination;
    v.tool_capabilities = .{
        .catalog_provider = destination.binding.provider,
        .tool_result_images = codecs.toolResultImages(destination.codec),
        .can_read_images = @import("../../os/read_image_file.zig").available,
        .web_search = destination.runsTool("web_search"),
    };
    if (creating and configuration.tools.state == .omitted) {
        configuration_defaults.installedProfile(destination.model, v.tool_capabilities, &reads.lane_tools, &reads.saved_tools);
        configuration.tools = &reads.saved_tools;
    }
    var offer = configuration_defaults.selectionToRead(creating, configuration.tools, destination.model, v.tool_capabilities);
    if (creating and reads.inherits_parent and request.configuration.tools.state == .omitted) {
        if (reads.grant.invalid) return error.CorruptStore;
        const limited = try request.declarations.create(command_input.ToolsField);
        limited.* = .{ .state = .value };
        var defaults = offer.?.iterator();
        while (defaults.next()) |name| {
            if (configuration_defaults.listsName(reads.grant.names.items, name)) try limited.append(name);
        }
        offer = limited;
        configuration.tools = limited;
        v.tools = limited;
    }
    if (tool_defs.requiredRead(destination.codec)) |record| {
        const host = &reads.lane_tools;
        var at: usize = 0;
        while (at < host.records.len and std.mem.order(u8, host.records[at].name, record.name) == .lt) at += 1;
        host.records = try std.mem.concat(request.declarations, tool_defs.Record, &.{ host.records[0..at], record[0..1], host.records[at..] });
        host.digests = try std.mem.concat(request.declarations, [32]u8, &.{ host.digests[0..at], &.{tool_defs.recordDigest(record)}, host.digests[at..] });
        if (offer) |selected| {
            const required = try request.declarations.create(command_input.ToolsField);
            required.* = selected.*;
            required.insert(record.name) catch return .{ .rejected = .model_not_allowed };
            offer = required;
        }
        if (configuration.loaded_tools.state == .value) {
            const loaded = try request.declarations.create(command_input.ToolsField);
            loaded.* = configuration.loaded_tools.*;
            loaded.insert(record.name) catch return .{ .rejected = .model_not_allowed };
            configuration.loaded_tools = loaded;
        }
    }
    if (offer) |selected| {
        reads.tools = tool_set.Selection.of(&reads.lane_tools, selected, try request.declarations.create(tool_set.SelectionDetail));
        if (reads.tools) |*tools| tool_set.lookupSelection(a, tools);
    }
    v.model = .{};
    v.model.read(a, v.tool_capabilities.catalog_provider, destination.model);
    if (!creating and configuration.workspace.state == .value) a.readInto(session_origin.existing, .{ .session = request.session }, &reads.origin, &reads.origin_found);
    if (request.legacy_workspace) |input| switch (input) {
        .parent => |reference| {
            if (!creating or !reads.inherits_parent or !std.mem.eql(u8, reference, &reads.inherited.head.ref)) return error.CorruptStore;
            a.readInto(session_origin.existing, .{ .session = reference }, &reads.origin, &reads.origin_found);
        },
        .supplied => {},
    };
    if (!creating) a.readInto(compaction_choice, .{ .session = request.session }, &reads.compaction_choice.row, &reads.compaction_choice.found);
    return .{ .round = .model };
}

fn declaredLaneTools(host: *const tool_defs.HostToolSet, declaration: *const app_tools.Declaration) tool_defs.HostToolSet {
    return .{
        .records = host.records,
        .digests = host.digests,
        .requested = host.requested,
        .unavailable = host.unavailable,
        .apps = declaration.records,
        .app_digests = declaration.digests,
    };
}

fn authority(request: *const Request, reads: *ConfigurationReads) !?configuration_defaults.Parent {
    if (!isChild(request, reads)) return null;
    if (request.session.len != 0 and request.configuration.tools.state != .value and request.configuration.permission_mode.state != .value) return null;
    if (reads.grant.invalid) return error.CorruptStore;
    if (request.session.len != 0 and !reads.grant.found.get()) return error.CorruptStore;
    const mode = if (request.session.len == 0) reads.inherited.permission_mode else reads.grant.birth.permission_mode;
    return .{ .tools = reads.grant.names.items, .permission_mode = try permissionMode(mode) };
}

fn validateModel(a: anytype, request: *const Request, reads: *ConfigurationReads) !Validation {
    const io = request.io;
    const configuration = &reads.configuration;
    const creating = request.session.len == 0;
    const v = &reads.step.validating;
    const next = &reads.next;
    const current_configuration: ?*const CurrentConfiguration = if (reads.found.get()) next else null;
    reads.compaction_choice_before = if (reads.compaction_choice.found == .found) reads.compaction_choice.row.default_derived else null;
    const codec = v.destination.codec;
    reads.defaults = configuration_defaults.resolve(v.model.facts(), .{
        .creating = creating,
        .parent = try authority(request, reads),
        .direct_provider = v.destination.binding.direct,
        .codec = codec,
        .model = v.destination.model,
        .tool_capabilities = v.tool_capabilities,
        .tools = configuration.tools,
        .loaded_tools = configuration.loaded_tools,
        .permission_mode = configuration.permission_mode,
        .reasoning_effort = configuration.reasoning_effort,
        .compaction_trigger = configuration.compaction_trigger,
        .compaction_default_derived = reads.compaction_choice_before,
        .switching = v.destination.change == .connection,
        .previous_model = if (current_configuration) |current| current.model.slice() else null,
        .preferences = preferences(request.configuration),
    });
    reads.configuration.permission_mode = &reads.defaults.permission_mode;
    reads.configuration.reasoning_effort = &reads.defaults.reasoning_effort;
    reads.configuration.compaction_trigger = &reads.defaults.compaction_trigger;
    reads.compaction_choice_after = reads.defaults.compaction_default_derived;
    if (configurationBeforeWorkspace(v.model.facts(), codec, current_configuration, configuration)) |rejection| {
        return .{ .rejected = rejection };
    }

    if (v.tools.state == .value) if (v.destination.toolsRejection(&reads.lane_tools, v.tools)) |code| return .{ .rejected = code };
    if (reads.defaults.parent_refusal) |failure| {
        reads.parent_failure = ParentFailure.from(failure);
        return .{ .rejected = reads.parent_failure.?.code };
    }
    reads.configuration.tools = if (reads.tools) |offer| offer.names else reads.defaults.tools;
    reads.configuration.loaded_tools = reads.defaults.loaded_tools;

    v.workspace_matches = switch (configuration_admission.workspaceCheck(creating, reads.inherits_parent, configuration.workspace.state, reads.found.get())) {
        .keep => null,
        .adopt_inherited => null,
        .compare => if (reads.origin_found.get()) sameWorkspace(io, configuration.workspace.value.slice(), reads.origin.workspace.slice()) catch return .{ .rejected = .invalid_workspace } else false,
        .adopt_requested => adopted: {
            var workspace: Bounded(workspace_path.max_bytes) = .{};
            validateWorkspace(io, configuration.workspace.value.slice(), &workspace) catch return .{ .rejected = .invalid_workspace };
            reads.origin_found = .found;
            reads.origin = .{ .workspace = workspace, .workspace_digest = store_core.workspaceDigest(workspace.slice()), .workspace_key = 0 };
            break :adopted true;
        },
    };

    return loadedTools(a, request, reads);
}

fn finishValidation(request: *const Request, reads: *ConfigurationReads) Validation {
    const configuration = &reads.configuration;
    const next = &reads.next;
    const created = !reads.found.get();
    const current_configuration: ?*const CurrentConfiguration = if (reads.found.get()) next else null;
    reads.validated.before = if (created) null else .of(next);
    const content_actions = switch (planConfigurationUpdate(
        current_configuration,
        configuration,
        reads.step.validating.workspace_matches,
        next,
    )) {
        .rejected => |rejection| return .{ .rejected = rejection },
        .update => |actions| actions,
    };

    if (request.session.len == 0) if (request.initial_skills) |captured| if (captured.* == .unavailable) return .{ .rejected = .skills_unavailable };

    const destination = &reads.step.validating.destination;
    if (!destination.binding.allowsModel(next.model.slice())) return .{ .rejected = .model_not_allowed };
    const codec = destination.codec;
    reads.applied.codec = if (created or next.codec != codec) codec else null;
    next.codec = codec;
    reads.validated.content_actions = content_actions;
    return .{ .ready = &reads.validated };
}

pub const ApplyRound = enum { payload, app_set, app_texts, app_records, tool_claims, creation, catalog, publication };

pub const Applying = union(enum) {
    round: ApplyRound,
    accepted: *const Applied,
    frozen: *const Creation,
};

const ApplyState = struct {
    workspace: session_origin.workspace_key.Result,
    catalog: ?skills_domain.Saving,
    creation: Creation,
};

pub const Birth = saved_configuration.Birth;

pub const Creation = struct {
    birth: Birth,
    origin: ?*const creation_domain.Origin = null,
    settings: *const CurrentConfiguration,
    parent: ?Birth,
    creator: ?[session_id.bytes]u8,
    lane: ?Bounded(session_id.bytes),
    offer: ?tool_offer.Stored,
    compaction_choice: ?bool,
    catalog: ?skills_domain.Entry,
    supplied_instructions: bool,

    pub fn of(request: *const creation_domain.Request) Creation {
        return .{
            .birth = request.birth(),
            .origin = if (request.origin) |*origin| origin else null,
            .settings = &request.settings,
            .parent = request.parent(),
            .creator = request.creator,
            .lane = request.settings.app_lane,
            .offer = request.offer,
            .compaction_choice = request.compaction_choice,
            .supplied_instructions = request.supplied_instructions,
            .catalog = if (request.catalog) |catalog| .{ .catalog_content_id = catalog.catalog_content_id, .content_id = catalog.content_id, .text = catalog.text } else null,
        };
    }

    pub const Caller = struct {
        sender: Birth,
        outbox_id: u64,
        source: creation_domain.Source,
        command_key: []const u8,
        input_digest: [32]u8,
        task_content_id: ?u64 = null,
        action: ?creation_domain.Action = null,
        captures: []const creation_domain.Capture = &.{},
    };

    pub fn reservation(creation: *const Creation, arena: std.mem.Allocator, caller: Caller) !*const creation_domain.Request {
        const request = try arena.create(creation_domain.Request);
        request.* = .{
            .key = .{ .sender = caller.sender, .target = creation.birth, .outbox_id = caller.outbox_id },
            .source = caller.source,
            .command_key = try .from(caller.command_key),
            .input_digest = caller.input_digest,
            .origin = if (creation.origin) |origin| origin.* else null,
            .settings = creation.settings.*,
            .creator = creation.creator,
            .offer = creation.offer,
            .compaction_choice = creation.compaction_choice,
            .supplied_instructions = creation.supplied_instructions,
            .catalog = if (creation.catalog) |entry| .{ .catalog_content_id = entry.catalog_content_id, .content_id = entry.content_id, .text = entry.text } else null,
            .task_content_id = caller.task_content_id,
            .action = caller.action,
            .captures = caller.captures,
        };
        request.settings.app_lane = creation.lane;
        if (!std.meta.eql(request.parent(), creation.parent)) return error.CorruptStore;
        return request;
    }

    pub fn head(creation: *const Creation) rsql.SessionHead {
        return .{ .ref = creation.birth.ref, .next_position = .of(1) };
    }

    pub fn install(creation: *const Creation, a: anytype, sequence: CreatedSeq) !rsql.SessionHead {
        const session = creation.head();
        insertSession(a, session, creation, sequence);
        if (creation.origin) |origin| {
            try session_origin.validate(origin.workspace.slice(), origin.workspace_digest, origin.workspace_key, sequence.value);
            a.write(session_origin.insert, .{ .birth_id = creation.birth.seq, .created_seq = sequence.value, .workspace = origin.workspace.slice(), .digest = origin.workspace_digest, .workspace_key = origin.workspace_key });
        }
        writeCompactionChoice(a, session, null, creation.compaction_choice);
        if (creation.catalog) |*entry| try entry.insert(a, session, 1);
        return session;
    }
};

const receipt_max_members = std.fmt.comptimePrint("{d}", .{@import("../../tool_name.zig").max_tools});
pub fn receiptNamesSql(comptime set: []const u8) []const u8 {
    return "(SELECT @list(tool.name) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=" ++ set ++ " AND member.ordinal>=0 AND member.ordinal<" ++ receipt_max_members ++ ")";
}
pub fn receiptRowsSql(comptime set: []const u8) []const u8 {
    return "(SELECT count(*) FROM tool_set_member member WHERE member.tool_set_id=" ++ set ++ " AND member.ordinal>=0 AND member.ordinal<" ++ receipt_max_members ++ ")";
}
pub fn receiptInvalidOrdinalSql(comptime set: []const u8) []const u8 {
    return "(EXISTS(SELECT 1 FROM tool_set_member member WHERE member.tool_set_id=" ++ set ++ " AND member.ordinal<0) OR EXISTS(SELECT 1 FROM tool_set_member member WHERE member.tool_set_id=" ++ set ++ " AND member.ordinal>=" ++ receipt_max_members ++ "))";
}

const fresh_selection_read = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT coalesce(" ++ receiptNamesSql("configured.tool_set_id") ++ ",'') AS tools," ++
        "coalesce(" ++ receiptNamesSql("loaded.tool_set_id") ++ ",'') AS loaded_tools," ++
        "configured.member_count AS tools_count,loaded.member_count AS loaded_count," ++
        receiptRowsSql("configured.tool_set_id") ++ " AS tools_rows," ++ receiptRowsSql("loaded.tool_set_id") ++ " AS loaded_rows," ++
        receiptInvalidOrdinalSql("configured.tool_set_id") ++ " AS tools_invalid," ++ receiptInvalidOrdinalSql("loaded.tool_set_id") ++ " AS loaded_invalid " ++
        "FROM tool_set configured JOIN tool_set loaded ON loaded.tool_set_id=?2 WHERE configured.tool_set_id=?1",
    .Args = struct { tools: u64, loaded: u64 },
    .Row = struct {
        tools: *Bounded(tool_set.max_names_bytes),
        loaded_tools: *Bounded(tool_set.max_names_bytes),
        tools_count: u64,
        loaded_count: u64,
        tools_rows: u64,
        loaded_rows: u64,
        tools_invalid: bool,
        loaded_invalid: bool,
    },
    .cardinality = .optional,
});

fn prepareFreshSelection(row: *fresh_selection_read.Row, out: *command_reply.CreationConfiguration) void {
    row.* = .{ .tools = &out.tools, .loaded_tools = &out.loaded_tools, .tools_count = undefined, .loaded_count = undefined, .tools_rows = undefined, .loaded_rows = undefined, .tools_invalid = undefined, .loaded_invalid = undefined };
}

fn checkSelectedNames(actual: *const Bounded(tool_set.max_names_bytes), expected: *const command_input.ToolsField) !void {
    var wanted = expected.iterator();
    if (actual.len != 0) {
        var each = std.mem.splitScalar(u8, actual.slice(), ',');
        while (each.next()) |name| {
            const value = wanted.next() orelse return error.CorruptStore;
            if (!std.mem.eql(u8, name, value)) return error.CorruptStore;
        }
    }
    if (wanted.next() != null) return error.CorruptStore;
}

pub const FrozenSelection = struct {
    row: fresh_selection_read.Row = undefined,
    found: store_access.Found = .missing,
    workspace: session_origin.workspace_key.Result = null,

    pub fn read(self: *FrozenSelection, r: anytype, request: *const creation_domain.Request, out: *command_reply.CreationConfiguration) void {
        const settings = &request.settings;
        if (request.origin) |*origin| r.read(session_origin.workspace_key, .{ .digest = origin.workspace_digest, .workspace = origin.workspace.slice() }, &self.workspace);
        prepareFreshSelection(&self.row, out);
        r.readInto(fresh_selection_read, .{ .tools = settings.tool_set_id, .loaded = settings.loaded_tool_set_id orelse settings.tool_set_id }, &self.row, &self.found);
    }

    pub fn finish(self: *FrozenSelection, request: *const creation_domain.Request, out: *command_reply.CreationConfiguration) !void {
        if (!self.found.get()) return error.CorruptStore;
        try checkSelection(&self.row);
        try receiptSettings(&request.settings, out);
        if (request.origin) |*origin| {
            const row = self.workspace orelse return error.CorruptStore;
            if ((row.workspace_key orelse return error.CorruptStore).get() != origin.workspace_key) return error.CorruptStore;
            out.workspace = origin.workspace;
        }
    }
};

fn checkSelection(row: *const fresh_selection_read.Row) !void {
    if (row.tools_invalid or row.loaded_invalid or row.tools_count != row.tools_rows or row.loaded_count != row.loaded_rows) return error.CorruptStore;
    try receiptNames(row.tools, row.tools_count, row.tools);
    try receiptNames(row.loaded_tools, row.loaded_count, row.loaded_tools);
}

fn checkFreshSelection(row: *const fresh_selection_read.Row, reads: *const ConfigurationReads) !void {
    try checkSelection(row);
    const tools = if (reads.tools) |*selection| selection.names else return error.CorruptStore;
    const loaded = if (reads.loaded_tools) |*selection| selection.names else tools;
    try checkSelectedNames(row.tools, tools);
    try checkSelectedNames(row.loaded_tools, loaded);
}

pub noinline fn receiptNames(names: *const Bounded(tool_set.max_names_bytes), count: u64, out: *Bounded(tool_set.max_names_bytes)) !void {
    var sorted: command_input.ToolsField = .{ .state = .value };
    if (names.len != 0) {
        var each = std.mem.splitScalar(u8, names.slice(), ',');
        while (each.next()) |name| sorted.insert(name) catch return error.CorruptStore;
    }
    if (sorted.count != count) return error.CorruptStore;
    for (sorted.names.bytes[0..sorted.names.len]) |*byte| if (byte.* == ' ') {
        byte.* = ',';
    };
    out.* = sorted.names;
}

test "creation receipt names reject empty segments and sort valid names" {
    var input: Bounded(tool_set.max_names_bytes) = .{};
    var output: Bounded(tool_set.max_names_bytes) = .{};
    try input.set("z,a");
    try receiptNames(&input, 2, &output);
    try std.testing.expectEqualStrings("a,z", output.slice());
    for ([_][]const u8{ ",foo", "foo,", "foo,,bar", "foo,foo" }) |invalid| {
        try input.set(invalid);
        try std.testing.expectError(error.CorruptStore, receiptNames(&input, 2, &output));
    }
    input.len = 0;
    try receiptNames(&input, 0, &output);
    try std.testing.expectEqual(@as(usize, 0), output.len);
    try std.testing.expectError(error.CorruptStore, receiptNames(&input, 1, &output));
}

fn creationReceipt(reads: *const ConfigurationReads, out: *command_reply.CreationConfiguration) !void {
    try receiptSettings(&reads.next, out);
    if (reads.origin_found.get()) out.workspace = reads.origin.workspace;
    const tools = if (reads.tools) |*selection| selection.names else return error.CorruptStore;
    const loaded = if (reads.loaded_tools) |*selection| selection.names else tools;
    out.tools = tools.names;
    out.loaded_tools = loaded.names;
    for (out.tools.bytes[0..out.tools.len]) |*byte| if (byte.* == ' ') {
        byte.* = ',';
    };
    for (out.loaded_tools.bytes[0..out.loaded_tools.len]) |*byte| if (byte.* == ' ') {
        byte.* = ',';
    };
}

fn receiptSettings(next: *const CurrentConfiguration, out: *command_reply.CreationConfiguration) !void {
    out.connection = next.provider;
    out.model = next.model;
    out.reasoning_effort = next.reasoning_effort;
    out.workspace = .{};
    out.permission_mode = try permissionMode(next.permission_mode);
    out.compaction_trigger = next.compaction_trigger orelse model_capability.default_compaction_trigger;
}

pub fn applyStep(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads, ran: ?ApplyRound) !Applying {
    const receipt = if (request.session.len == 0) request.receipt else null;
    if (receipt != null and ran == .creation and !reads.fresh.checked) {
        if (!reads.fresh.found.get()) return error.CorruptStore;
        try checkFreshSelection(&reads.fresh.row, reads);
        reads.fresh.checked = true;
    }
    const step = try applyRound(a, request, faults, reads, ran);
    if (receipt) |out| switch (step) {
        .round => |round| if (round == .creation and !reads.fresh.checked) {
            const selection = if (request.reserved_ref != null) try request.declarations.create(command_reply.CreationConfiguration) else out;
            prepareFreshSelection(&reads.fresh.row, selection);
            a.readInto(fresh_selection_read, .{ .tools = reads.next.tool_set_id, .loaded = reads.next.loaded_tool_set_id orelse reads.next.tool_set_id }, &reads.fresh.row, &reads.fresh.found);
        },
        .accepted => try creationReceipt(reads, out),
        .frozen => {},
    };
    return step;
}

fn applyRound(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads, ran: ?ApplyRound) !Applying {
    switch (ran orelse .payload) {
        .payload => {
            inline for (.{ "instructions", "output_schema", "compaction_instructions", "metadata" }) |name| {
                if (@field(reads.validated.content_actions, name) == .import_requested and
                    try content_domain.ContentCopy.pageSealed(a, request.io, @field(reads.configuration, name), &@field(reads, name), faults)) return .{ .round = .payload };
            }
            return applyContent(a, request, faults, reads);
        },
        .app_set, .app_records => return applyContent(a, request, faults, reads),
        .app_texts => switch (try reads.apps.saving.importTexts(a)) {
            .more => return .{ .round = .app_texts },
            .lookup => return .{ .round = .app_records },
            .done => return applyContent(a, request, faults, reads),
        },
        .tool_claims => return applyClaimed(a, request, faults, reads),
        .creation => {
            if (reads.candidate.taken) return drawReference(a, request.io, reads);
            return prepareCatalog(a, request, faults, reads);
        },
        .catalog => return finishCreation(a, request, faults, reads),
        .publication => return publishCreation(a, reads),
    }
}

fn prepareCatalog(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads) !Applying {
    reads.step.applying.catalog = try skills_domain.Saving.initial(request.initial_skills);
    if (reads.step.applying.catalog) |*saving| {
        saving.queue(a);
        return .{ .round = .catalog };
    }
    return finishCreation(a, request, faults, reads);
}

fn applyContent(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads) !Applying {
    const creating = request.session.len == 0;
    const next = &reads.next;
    const apps = &reads.apps;
    switch (apps.phase) {
        .idle => {
            if (creating) if (tool_defs.requiredRead(next.codec)) |record| {
                apps.phase = .required;
                apps.saving = .{ .records = record[0..1] };
                apps.saving.lookup(a);
                return .{ .round = .app_texts };
            };
            apps.phase = .declaring;
        },
        .required => {
            try apps.saving.insert(a);
            apps.phase = .declaring;
        },
        .looking => {
            if (apps.set) |row| {
                apps.set_id = row.tool_set_id.get();
                apps.phase = .done;
            } else {
                apps.phase = .{ .saving = null };
                apps.saving = .{ .records = apps.declaration.?.records };
                apps.saving.lookup(a);
                return .{ .round = .app_texts };
            }
        },
        .saving => try apps.saving.insert(a),
        .declaring, .done => unreachable,
    }
    if (apps.phase == .declaring) {
        if (apps.declaration) |*declaration| if (declaration.records.len != 0) {
            apps.phase = .looking;
            apps.digest = tool_set.toolSetDigest(&declaration.toolSet());
            tool_set.lookupHostToolSet(a, &apps.digest, &apps.set);
            return .{ .round = .app_set };
        };
        apps.phase = .done;
    }
    const tools = if (reads.tools) |*selection| selection else null;
    const loaded = if (reads.loaded_tools) |*selection| selection else null;
    if (try tool_set.claimConfiguration(a, &reads.apps, tools, loaded, request.declarations)) return .{ .round = .tool_claims };
    return applyClaimed(a, request, faults, reads);
}

fn applyClaimed(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads) !Applying {
    const io = request.io;
    const session = request.session;
    const configuration = &reads.configuration;
    const creating = session.len == 0;
    const created = !reads.found.get();
    const next = &reads.next;
    const content_actions = reads.validated.content_actions;
    if (reads.apps.phase == .saving) {
        reads.apps.set_id = try tool_set.insertAppToolSet(a, &reads.apps, request.declarations);
        if (reads.tools) |*selection| selection.reuse(&reads.apps);
        if (reads.loaded_tools) |*selection| selection.reuse(&reads.apps);
    }
    reads.step = .{ .applying = undefined };
    const applied = &reads.applied;
    applied.instructions_id = null;
    switch (content_actions.instructions) {
        .preserve => {},
        .import_requested => {
            applied.instructions_id = try content_domain.importSealed(a, io, configuration.instructions, &reads.instructions, faults);
            next.instructions_id = applied.instructions_id.?;
        },
        .default_empty => next.instructions_id = try content_domain.singleChunk(a, &reads.empty, ""),
        .clear => next.instructions_id = null,
    }
    applied.output_schema_id = null;
    switch (content_actions.output_schema) {
        .preserve => {},
        .import_requested => {
            applied.output_schema_id = try content_domain.importSealed(a, io, configuration.output_schema, &reads.output_schema, faults);
            next.output_schema_id = applied.output_schema_id.?;
        },
        .clear => next.output_schema_id = null,
    }
    switch (content_actions.compaction_instructions) {
        .preserve => {},
        .import_requested => next.compaction_instructions_id = try content_domain.importSealed(a, io, configuration.compaction_instructions, &reads.compaction_instructions, faults),
        .clear => next.compaction_instructions_id = null,
    }
    switch (content_actions.metadata) {
        .preserve => {},
        .import_requested => next.metadata_id = try content_domain.importSealed(a, io, configuration.metadata, &reads.metadata, faults),
        .clear => next.metadata_id = null,
    }
    const writes = configuration_apply.toolSetWrites(tool_set.Selection, .{
        .creating = creating,
        .tools = configuration.tools.state,
        .loaded_tools = configuration.loaded_tools.state,
        .app_tools = request.configuration.app_tools.state,
        .declares_apps = reads.apps.declaration != null,
        .declared_set = reads.apps.set_id,
        .lane_set = reads.lane.set,
    }, reads.loaded_tools);
    if (writes.tools) {
        const use_defaults = creating and !reads.inherits_parent and request.configuration.tools.state == .omitted;
        next.follow_defaults = use_defaults;
        next.discover_mcp = use_defaults;
        const tools = &(reads.tools orelse return error.CorruptStore);
        next.tool_set_id = try tool_set.finishSelection(a, tools, request.tools.set_id, writes.app_set, tool_defs.requiredRead(next.codec));
    }
    switch (writes.loaded) {
        .select => |*loaded| next.loaded_tool_set_id = try tool_set.finishSelection(a, loaded, next.tool_set_id, if (next.follow_defaults == true) request.tools.set_id else writes.app_set, null),
        .clear => next.loaded_tool_set_id = if (next.follow_defaults == true and request.configuration.loaded_tools.state == .value) next.tool_set_id else null,
        .keep => {},
    }
    if (writes.app_tools) next.app_tool_set_id = reads.apps.set_id;
    if (created) {
        std.debug.assert(next.revision == 1);
        if (request.reserved_ref) |ref| {
            if (!reads.inherits_parent or !reads.parent_found.get()) return error.CorruptStore;
            reads.reference = ref;
            reads.candidate = .{ .taken = false };
            if (request.receipt != null) return .{ .round = .creation };
            return prepareCatalog(a, request, faults, reads);
        }
        return drawReference(a, io, reads);
    }
    const head: rsql.SessionHead = .{ .ref = session[0..session_id.bytes].*, .next_position = .of(next.next_position) };
    a.write(update_session, .{
        .session = head,
        .revision = next.revision,
        .provider = next.provider,
        .label = if (next.label) |*label| label.slice() else null,
        .discover_mcp = next.discover_mcp,
        .follow_defaults = next.follow_defaults,
    });
    writeCompactionChoice(a, head, reads.compaction_choice_before, reads.compaction_choice_after);
    try accept(reads, head, session);
    if (applied.revision > 1 and applied.instructions_updated) {
        (try a.positions(head)).event(.{ .instructions_added = reads.instructions.length });
    }
    return .{ .accepted = applied };
}

fn drawReference(a: anytype, io: std.Io, reads: *ConfigurationReads) !Applying {
    try a.rootReference(io, &reads.reference);
    a.read(creation_domain.reference_taken, .{ .reference = try .from(&reads.reference) }, &reads.candidate);
    return .{ .round = .creation };
}

fn finishCreation(a: anytype, request: *const Request, faults: Faults, reads: *ConfigurationReads) !Applying {
    const creation = &reads.step.applying.creation;
    const catalog = if (reads.step.applying.catalog) |*saving| try saving.save(a, faults) orelse return .{ .round = .catalog } else null;
    creation.* = try freeze(a, request, catalog, reads);
    if (request.reserved_ref != null) return .{ .frozen = creation };
    if (reads.inherits_parent) return error.CorruptStore;
    try reads.publication.allocate(a, 1);
    if (creation.origin) |origin| a.read(session_origin.workspace_key, .{ .digest = origin.workspace_digest, .workspace = origin.workspace.slice() }, &reads.step.applying.workspace);
    return .{ .round = .publication };
}

fn publishCreation(a: anytype, reads: *ConfigurationReads) !Applying {
    const creation = &reads.step.applying.creation;
    const sequence = try reads.publication.at(0);
    if (reads.origin_found.get()) reads.origin.workspace_key = if (reads.step.applying.workspace) |row| (row.workspace_key orelse return error.CorruptStore).get() else sequence.value;
    const head = try creation.install(a, sequence);
    try accept(reads, head, &creation.birth.ref);
    return .{ .accepted = &reads.applied };
}

fn freeze(a: anytype, request: *const Request, catalog: ?skills_domain.Entry, reads: *ConfigurationReads) !Creation {
    const lane_apps = if (reads.inherits_parent) reads.inherited.lane_apps else reads.next.app_tool_set_id != null;
    const mode: u64 = if (reads.inherits_parent) tool_set.child_mode else @intFromBool(reads.next.follow_defaults == true);
    const attached = reads.creator != null and request.parent_creation != .standalone_agent;
    return .{
        .birth = .{ .ref = reads.reference, .seq = try a.identity(.birth_id) },
        .origin = if (reads.origin_found.get()) &reads.origin else null,
        .settings = &reads.next,
        .parent = if (attached) .{ .ref = reads.creator.?, .seq = reads.inherited.birth_id.get() } else null,
        .creator = reads.creator,
        .lane = if (reads.inherits_parent) reads.parent_lane else null,
        .offer = tool_offer.created(reads.next.tool_set_id, reads.next.loaded_tool_set_id, request.tools.set_id, lane_apps, mode),
        .compaction_choice = reads.compaction_choice_after,
        .supplied_instructions = reads.configuration.instructions.state == .value,
        .catalog = catalog,
    };
}

fn accept(reads: *ConfigurationReads, head: rsql.SessionHead, target: []const u8) !void {
    const applied = &reads.applied;
    const created = !reads.found.get();
    applied.session = .{};
    try applied.session.set(target);
    applied.head = head;
    applied.revision = reads.next.revision;
    applied.instructions_updated = created or reads.configuration.instructions.state == .value;
    applied.changes = if (reads.validated.before) |*saved| saved.changed(&reads.next) else .empty;
    applied.settings = .{ .whole = &reads.next };
}

pub noinline fn queueConfiguredCommand(
    a: anytype,
    applied: *const Applied,
    key: []const u8,
    kind: cli_value.CommandKind,
    digest: *const [32]u8,
    primary_content_id: ?u64,
    secondary_content_id: ?u64,
    answer: *const StoredAnswer,
) !void {
    try command_domain.queueCommand(a, key, kind, applied.session.slice(), digest, primary_content_id, secondary_content_id, answer, .{});
    const changed_fields = applied.changedFields();
    const change_position = if (changed_fields != null) try (try a.positions(applied.head)).take(1) else null;
    const kept: CurrentConfiguration = .{};
    const whole = switch (applied.settings) {
        .whole => |current| current,
        .tools => &kept,
    };
    const tools: ToolSets = switch (applied.settings) {
        .whole => |current| .{ .set = current.tool_set_id, .loaded = current.loaded_tool_set_id },
        .tools => |sets| sets.*,
    };
    a.write(insert_revision, .{
        .session = applied.head,
        .command_key = key,
        .instructions_updated = applied.instructions_updated,
        .effort_choice = applied.changes.contains(.model) or applied.changes.contains(.reasoning_effort),
        .codec = if (applied.codec) |codec| @tagName(codec) else null,
        .carries_beside = applied.settings == .whole,
        .compaction_instructions_id = whole.compaction_instructions_id,
        .metadata_id = whole.metadata_id,
        .changed_fields = changed_fields,
        .change_position = change_position,
        .tool_set_id = tools.set,
        .loaded_tool_set_id = tools.loaded,
        .model = whole.model.slice(),
        .instructions_id = whole.instructions_id,
        .app_tool_set_id = whole.app_tool_set_id,
        .permission_mode = whole.permission_mode,
        .output_schema_id = whole.output_schema_id,
        .compaction_trigger = whole.compaction_trigger,
        .output_reservation = whole.output_reservation,
        .reasoning_effort = whole.reasoning_effort,
        .prior_revision = @max(applied.revision, 2) - 1,
    });
}

noinline fn sameWorkspace(io: std.Io, supplied: []const u8, existing: []const u8) !bool {
    var canonical: Bounded(workspace_path.max_bytes) = .{ .len = 0 };
    try validateWorkspace(io, supplied, &canonical);
    return canonical.eql(existing);
}

fn validateWorkspace(io: std.Io, supplied: []const u8, destination: *Bounded(workspace_path.max_bytes)) !void {
    if (!std.fs.path.isAbsolute(supplied)) return error.WorkspaceMustBeAbsolute;
    if (std.mem.indexOfScalar(u8, supplied, 0) != null) return error.InvalidWorkspace;
    var directory = try std.Io.Dir.cwd().openDir(io, supplied, .{});
    defer directory.close(io);
    destination.len = 0;
    const length = try directory.realPath(io, &destination.bytes);
    if (!std.unicode.utf8ValidateSlice(destination.bytes[0..length])) return error.InvalidUtf8;
    destination.len = length;
}

fn columnMentions(sql: []const u8, column: []const u8) usize {
    var tokens = std.mem.tokenizeAny(u8, sql, " (),=.\n\t");
    var count: usize = 0;
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, column)) count += 1;
    }
    return count;
}

test "Session settings cover every hand-written Store SQL and schema projection" {
    const schema = @import("../schema.zig");
    var buffer: [16 * 1024]u8 = undefined;
    var missing: std.Io.Writer = .fixed(&buffer);
    inline for (session_settings.entries) |entry| {
        if (comptime entry.beside) {
            var found = false;
            for (schema.tables) |table| {
                if (!std.mem.eql(u8, table.name, "session_revision")) continue;
                for (table.columns) |column| {
                    if (std.mem.eql(u8, column.name, entry.column)) found = true;
                }
            }
            if (!found) try missing.print("{s}: schema.session_revision.{s}\n", .{ entry.field, entry.column });
            if (columnMentions(insert_revision.sql, entry.column) == 0) try missing.print("{s}: insert_revision.{s}\n", .{ entry.field, entry.column });
            if (comptime !@hasField(CurrentConfiguration, settingsField(entry)))
                try missing.print("{s}: CurrentConfiguration.{s}\n", .{ entry.field, settingsField(entry) });
            continue;
        }
        if (comptime std.mem.eql(u8, entry.column, "workspace")) {
            try std.testing.expectEqual(1, columnMentions(session_origin.insert.sql, entry.column));
            try std.testing.expectEqual(0, columnMentions(insert_session.sql, entry.column));
            try std.testing.expectEqual(0, columnMentions(saved_session.sql, entry.column));
            continue;
        }
        const session_holds = comptime for (.{ "provider", "label", "parent_ref" }) |column| {
            if (std.mem.eql(u8, column, entry.column)) break true;
        } else false;
        inline for (.{ "session", "session_revision" }) |table_name| {
            const revision = comptime std.mem.eql(u8, table_name, "session_revision");
            var found = !session_holds and !revision;
            for (schema.tables) |table| {
                if (!std.mem.eql(u8, table.name, table_name)) continue;
                for (table.columns) |column| {
                    if (std.mem.eql(u8, column.name, entry.column)) found = true;
                }
            }
            if (!found) try missing.print("{s}: schema.{s}.{s}\n", .{ entry.field, table_name, entry.column });
        }
        inline for (.{
            .{ "saved_session", saved_session.sql, @as(usize, 1) },
            .{ "insert_revision (INSERT and SELECT)", insert_revision.sql, @as(usize, 2) },
        }) |site| {
            if (columnMentions(site[1], entry.column) < site[2])
                try missing.print("{s}: {s}.{s}\n", .{ entry.field, site[0], entry.column });
        }
        if (comptime std.mem.eql(u8, entry.field, "provider") or std.mem.eql(u8, entry.field, "label")) {
            if (columnMentions(insert_session.sql, entry.column) == 0 or columnMentions(update_session.sql, entry.column) == 0)
                try missing.print("{s}: session write.{s}\n", .{ entry.field, entry.column });
        }
        if (comptime !@hasField(CurrentConfiguration, settingsField(entry)))
            try missing.print("{s}: CurrentConfiguration.{s}\n", .{ entry.field, settingsField(entry) });
    }
    try std.testing.expectEqualStrings("", missing.buffered());
}

test "pinning the same tool set changes tools only when following defaults" {
    var current: CurrentConfiguration = .{ .provider = connection.Name.parse("openai").?, .tool_set_id = 1, .follow_defaults = true };
    const following = Settings.of(&current);
    current.follow_defaults = null;
    const legacy = Settings.of(&current);
    current.follow_defaults = false;
    try std.testing.expect(following.changed(&current).contains(.tools));
    try std.testing.expect(!legacy.changed(&current).contains(.tools));
}

test "Session settings changed detects each mutable value without comparing bounded tails" {
    var current: CurrentConfiguration = .{ .provider = connection.Name.parse("openai").?, .tool_set_id = 1 };
    try current.model.set("gpt-5");
    current.label = .{};
    try current.label.?.set("label");
    const before = Settings.of(&current);
    inline for (.{
        session_settings.SessionField.model,
        session_settings.SessionField.instructions,
        session_settings.SessionField.tools,
        session_settings.SessionField.loaded_tools,
        session_settings.SessionField.permission_mode,
        session_settings.SessionField.output_schema,
        session_settings.SessionField.compaction_trigger,
        session_settings.SessionField.output_reservation,
        session_settings.SessionField.reasoning_effort,
        session_settings.SessionField.label,
        session_settings.SessionField.compaction_instructions,
        session_settings.SessionField.metadata,
    }) |field| {
        var next = current;
        switch (field) {
            .model => try next.model.set("gpt-5.5"),
            .instructions => next.instructions_id = 1,
            .tools => next.tool_set_id = 2,
            .loaded_tools => next.loaded_tool_set_id = 1,
            .permission_mode => next.permission_mode = 1,
            .output_schema => next.output_schema_id = 2,
            .compaction_trigger => next.compaction_trigger = 1000,
            .output_reservation => next.output_reservation = 10,
            .reasoning_effort => next.reasoning_effort = .high,
            .label => try next.label.?.set("renamed"),
            .compaction_instructions => next.compaction_instructions_id = 3,
            .metadata => next.metadata_id = 4,
            else => unreachable,
        }
        const changed = before.changed(&next);
        try std.testing.expectEqual(@as(usize, 1), changed.count());
        try std.testing.expect(changed.contains(field));
    }
    current.label.?.bytes[current.label.?.len] = 123;
    try std.testing.expectEqual(@as(usize, 0), before.changed(&current).count());
}

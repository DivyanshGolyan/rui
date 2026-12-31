const std = @import("std");
const provider_route = @import("provider_route.zig");
const model_catalog = @import("model_catalog.zig");
const session_settings = @import("session_settings.zig");
const tool_name = @import("tool_name.zig");
const tool_record = @import("tool_record.zig");
const app_tools = @import("tool_record.zig").app_tools;
const protocol = @import("protocol.zig");
const command_spec = @import("command_spec.zig");
const wire_request = @import("wire_request.zig");
const model_list = @import("model_list.zig");
const store = @import("store.zig");
const session_report_reply = @import("session_report_reply.zig");
const activity_reply = @import("activity_reply.zig");
const protocol_reply = @import("protocol_reply.zig");
const host_settings = @import("host_settings.zig");
const start_report = @import("start_report.zig");
const core_tools = @import("core_tools.zig");
const session_list = @import("session_list.zig");
const caller_error = @import("caller_error.zig");
const caller_rejection = @import("caller_rejection.zig");
const turn_ending = @import("turn_ending.zig");
const Hole = protocol.Hole;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const Route = struct {
    path: []const u8,
    kind: protocol.Kind,
    summary: []const u8,
    variants: []const Variant,
    reply: Reply,
    conflict: ?Reply = null,
};

const Variant = struct {
    schema: *const fn (*Document) anyerror!Value,
    example: *const fn (*std.Io.Writer, bool) anyerror!void,
};

const archived_cursor_pattern = "^(head|tail|(below|above):[1-9][0-9]{0,18})$";
const archived_limit_pattern = "^([1-9]|[1-3][0-9]|40)$";
comptime {
    std.debug.assert(session_list.max_window_rows == 40);
}
const live_list_deltas = .{ "not_modified", "changed", "full" };

fn windowVariant(comptime shape: anytype, comptime examples: anytype) Variant {
    const S = struct {
        const value = shape;
        fn schema(d: *Document) anyerror!Value {
            var built = try d.shapeSchema(value);
            const window = built.object.getPtr("properties").?.object.getPtr("window").?;
            try window.object.put(d.arena, "pattern", .{ .string = archived_cursor_pattern });
            const limit = built.object.getPtr("properties").?.object.getPtr("limit").?;
            try limit.object.put(d.arena, "pattern", .{ .string = archived_limit_pattern });
            return built;
        }
        fn example(out: *std.Io.Writer, optional: bool) anyerror!void {
            return writeExampleWith(out, value, examples, optional);
        }
    };
    return .{ .schema = S.schema, .example = S.example };
}

fn deltaReply(comptime shapes: anytype, comptime deltas: anytype) Reply {
    const S = struct {
        fn schema(d: *Document) anyerror!Value {
            var values: [shapes.len]Value = undefined;
            inline for (shapes, deltas, 0..) |shape, allowed, index| {
                values[index] = try d.shapeSchema(shape);
                const delta = values[index].object.getPtr("properties").?.object.getPtr("delta").?;
                var names: std.json.Array = .init(d.arena);
                inline for (allowed) |name| try names.append(.{ .string = name });
                try delta.object.put(d.arena, "enum", .{ .array = names });
            }
            return d.anyOf(&values);
        }
    };
    return .{ .json = S.schema };
}

fn variant(comptime shape: anytype, comptime examples: anytype) Variant {
    const S = struct {
        const value = shape;
        fn schema(d: *Document) anyerror!Value {
            return d.shapeSchema(value);
        }
        fn example(out: *std.Io.Writer, optional: bool) anyerror!void {
            return writeExampleWith(out, value, examples, optional);
        }
    };
    return .{ .schema = S.schema, .example = S.example };
}

const Reply = union(enum) {
    json: *const fn (*Document) anyerror!Value,
    bytes,
    text,
    report,
};

fn jsonReply(comptime shapes: anytype) Reply {
    const S = struct {
        fn schema(d: *Document) anyerror!Value {
            var values: [shapes.len]Value = undefined;
            inline for (shapes, 0..) |shape, index| values[index] = try d.shapeSchema(shape);
            return d.anyOf(&values);
        }
    };
    return .{ .json = S.schema };
}

const CommandSchema = struct {
    pub const Wire = protocol;
    pub const Configuration = configurationShape("Configuration");
    pub const Content = ContentSchema;
    pub const Parts = PartsSchema;
    pub const Optional = optionalMember;
};

fn commandRoute(comptime kind: protocol.CommandKind) Route {
    const facts = command_spec.spec(kind);
    return .{
        .path = facts.route,
        .kind = @field(protocol.Kind, @tagName(kind)),
        .summary = facts.summary,
        .variants = if (comptime kind == .message)
            &.{ variant(facts.Request.schema(CommandSchema).shape, facts.Request.examples), variant(facts.Request.partsSchema(CommandSchema).shape, facts.Request.examples) }
        else
            &.{variant(facts.Request.schema(CommandSchema).shape, facts.Request.examples)},
        .reply = jsonReply(facts.replyShapes(protocol).values),
        .conflict = jsonReply(.{facts.Reply(protocol).conflict}),
    };
}

pub const routes = [_]Route{
    .{
        .path = "/v1/host-info",
        .kind = .host_info,
        .summary = "The Host's identity, capacity and provider routes. Also the readiness probe.",
        .variants = &.{variant(protocol.host_info_request, .{})},
        .reply = jsonReply(.{protocol.host_info_reply.head ++ .{ Optional(protocol.host_info_reply.doublewrite), Optional(protocol.host_info_reply.settings_digest) } ++ .{ protocol.host_info_reply.connections_head, ListOf(ConnectionEntry), protocol.host_info_reply.connections_tail }}),
    },
    .{
        .path = "/v1/control/host-stop",
        .kind = .host_stop,
        .summary = "Stops the Host, or with drain_seconds holds new Turns and stops once running work ends or the bound passes.",
        .variants = &.{ variant(protocol.host_stop_request, .{}), variant(protocol.host_drain_request, .{}) },
        .reply = jsonReply(.{ .{protocol.host_stop_ack}, protocol.host_drain_reply }),
    },
    .{
        .path = "/v1/control/host-pause",
        .kind = .host_pause,
        .summary = "Holds every new Turn while paused, or releases them. Running work continues.",
        .variants = &.{variant(protocol.host_pause_request, .{})},
        .reply = jsonReply(.{protocol.host_pause_reply}),
    },
    commandRoute(.configure),
    commandRoute(.message),
    commandRoute(.session_stop),
    commandRoute(.session_retry),
    commandRoute(.session_archive),
    commandRoute(.session_pin),
    commandRoute(.model_interruption),
    commandRoute(.permission_decision),
    commandRoute(.action_background),
    commandRoute(.action_stop),
    .{
        .path = "/v1/action-publish",
        .kind = .action_publish,
        .summary = "Publishes one value from the running Action identified by its sender handle.",
        .variants = &.{variant(protocol.action_publish_request, .{})},
        .reply = jsonReply(.{protocol.action_publish_reply}),
    },
    .{
        .path = "/v1/app-call-claim",
        .kind = .app_call_claim,
        .summary = "Claims the oldest ready call in a lane made against a tool the app serves, for the app's open line. If no call matches, mismatch names a waiting tool with a different definition. A retry with the same line and claim answers the call that claim holds. Read its arguments with /v1/read-action-arguments.",
        .variants = &.{variant(protocol.app_call_claim_request_head ++ .{ServedAppTools} ++ .{"]}"}, .{.{ 1, "\"k7m2qx\"" }})},
        .reply = jsonReply(.{ protocol.app_call_claim_reply, protocol.app_call_mismatch_reply }),
    },
    .{
        .path = "/v1/app-call-result",
        .kind = .app_call_result,
        .summary = "Answers a claimed call. `settled` is false when the handle no longer holds the call.",
        .variants = &.{variant(protocol.app_call_result_request, .{.{ 1, "\"0000000100000001000000000000000a\"" }})},
        .reply = jsonReply(.{protocol.app_call_result_reply}),
    },
    .{
        .path = "/v1/history-import-begin",
        .kind = .history_import_begin,
        .summary = "Binds a fresh Session to one foreign conversation, or answers the import already bound to it. Send items from `next_ordinal` on; `transcript_version` is the hub version their reader writes, and only 1 is read.",
        .variants = &.{variant(protocol.history_import_begin_request, .{.{ 1, "\"k7m2qx\"" }})},
        .reply = jsonReply(.{protocol.history_import_begin_reply}),
    },
    .{
        .path = "/v1/history-import-item",
        .kind = .history_import_item,
        .summary = "Lands one `transcript/1` item of an open import at `ordinal`. A 200 means it landed; an item re-sent after a crash lands what is still missing. Every rule the item breaks and every Store refusal answers 409 with that rule's own name.",
        .variants = &.{variant(protocol.history_import_item_request, .{.{ 1, "\"k7m2qx\"" }})},
        .reply = jsonReply(.{protocol.history_import_item_reply}),
    },
    .{
        .path = "/v1/history-import-seal",
        .kind = .history_import_seal,
        .summary = "Ends an import once `item_count` items have landed. `sealed` is false when another count landed, and the import stays open.",
        .variants = &.{variant(protocol.history_import_seal_request, .{})},
        .reply = jsonReply(.{protocol.history_import_seal_reply}),
    },
    .{
        .path = "/v1/read-action",
        .kind = .read_action,
        .summary = "Reads one Session-owned Action's status and one bounded final-result window without waiting or consuming it.",
        .variants = &.{variant(protocol.read_action_request.head ++ .{ Optional(protocol.read_action_request.offset), Optional(protocol.read_action_request.after) } ++ protocol.read_action_request.tail, .{})},
        .reply = jsonReply(.{ protocol.action_read_reply.head ++ protocol.action_read_reply.pending ++ actionValuesShape(), protocol.action_read_reply.head ++ protocol.action_read_reply.final ++ actionValuesShape(), protocol.action_read_reply.head ++ protocol.action_read_reply.without_window ++ actionValuesShape() }),
    },
    .{
        .path = "/v1/observe-command",
        .kind = .observe_command,
        .summary = "What became of the command sent with this key.",
        .variants = &.{variant(protocol.observe_command_request.head ++ .{Optional(protocol.observe_command_request.since)} ++ protocol.observe_command_request.tail, .{})},
        .reply = .{ .json = observationSchema },
    },
    .{
        .path = "/v1/read-result",
        .kind = .read_result,
        .summary = "The answer text of the Message sent with this key.",
        .variants = &.{variant(protocol.read_result_request, .{})},
        .reply = .text,
    },
    .{
        .path = "/v1/read-action-call-id",
        .kind = .read_action_call_id,
        .summary = "The provider's call id of one Action.",
        .variants = &.{variant(protocol.read_action_call_id_request, .{})},
        .reply = .text,
    },
    .{
        .path = "/v1/read-action-arguments",
        .kind = .read_action_arguments,
        .summary = "The arguments of one Action.",
        .variants = &.{variant(protocol.read_action_arguments_request, .{})},
        .reply = .text,
    },
    .{
        .path = "/v1/inspect-session",
        .kind = .inspect_session,
        .summary = "A Session's report, or one failed provider response.",
        .variants = &.{
            variant(protocol.inspect_session_request.head ++ .{Optional(protocol.inspect_session_request.since)} ++ protocol.inspect_session_request.tail, .{}),
            variant(protocol.inspect_session_request.head ++ protocol.inspect_session_request.profile ++ protocol.inspect_session_request.tail, .{}),
            variant(protocol.inspect_session_request.head ++ protocol.inspect_session_request.failed_response ++ protocol.inspect_session_request.tail, .{}),
        },
        .reply = .report,
    },
    .{
        .path = "/v1/list-sessions",
        .kind = .list_sessions,
        .summary = "One page of Sessions, newest first, or what changed since a token. `through` and `after_reference` appear together, only with `since`. A full walk starts with zero `before`, and token reads keep it zero. `window` reads one page of Archived Sessions, newest archive first. It requires `archive` = `archived`, no `since`, and zero `before`.",
        .variants = &.{
            variant(protocol.list_sessions_request.head ++ .{
                Optional(protocol.list_sessions_request.archive),
            } ++ protocol.list_sessions_request.cursor ++ .{
                Optional(protocol.list_sessions_request.since),
                Optional(protocol.list_sessions_request.through),
                Optional(protocol.list_sessions_request.after_reference),
            } ++ protocol.list_sessions_request.tail, .{ .{ 2, "0" }, .{ 3, since_example }, .{ 5, "\"aaaaaa\"" } }),
            windowVariant(protocol.list_sessions_request.head ++ protocol.list_sessions_request.archived_archive ++
                protocol.list_sessions_request.cursor ++ protocol.list_sessions_request.window ++ protocol.list_sessions_request.tail, .{ .{ 1, "0" }, .{ 2, "below:12" }, .{ 3, "12" } }),
        },
        .reply = deltaReply(.{
            protocol.session_list_reply.head ++ .{ListOf(protocol.SessionRow)} ++ protocol.session_list_reply.full_tail,
            protocol.session_list_reply.head ++ .{ListOf(protocol.SessionRow)} ++ protocol.session_list_reply.changed_tail,
            protocol.session_list_reply.head ++ .{ListOf(protocol.SessionRow)} ++ protocol.session_list_reply.last_tail,
            protocol.session_list_reply.head ++ .{ListOf(protocol.ArchivedRow.Fields)} ++ protocol.session_list_reply.window_tail,
        }, .{ live_list_deltas, live_list_deltas, live_list_deltas, .{"window"} }),
    },
    .{
        .path = "/v1/diagnostics",
        .kind = .diagnostics,
        .summary = "Read one failure or a page of safe diagnostic facts for a Session.",
        .variants = &.{ variant(protocol.diagnostics_request.one, .{}), variant(protocol.diagnostics_request.list, .{}) },
        .reply = jsonReply(.{diagnostic_wire.page_head ++ .{BoundedListOf(diagnostic_wire.row_shape, @import("diagnostic_read.zig").Page.capacity, false)} ++ diagnostic_wire.page_tail}),
    },
    .{
        .path = "/v1/session-search",
        .kind = .session_search,
        .summary = "Search Session labels and public Session Activity, or continue from an opaque cursor.",
        .variants = &.{
            variant(protocol.session_search_request.head ++ protocol.session_search_request.query ++ .{
                Optional(protocol.session_search_request.kinds),
                Optional(protocol.session_search_request.archive),
                Optional(protocol.session_search_request.limit),
            } ++ .{"}"}, .{}),
            variant(protocol.session_search_request.head ++ protocol.session_search_request.continuation, .{}),
        },
        .reply = jsonReply(.{search_wire.page_head ++ .{BoundedListOf(SearchHit, @import("session_search.zig").max_hits, false)} ++ search_wire.page_tail}),
    },
    .{
        .path = "/v1/public-parts",
        .kind = .public_parts,
        .summary = "The complete certified, ordered part list of a Message or Action Resolution parts value, addressed by its owner in the Session.",
        .variants = &.{variant(protocol.public_parts_request, .{.{ 2, "{\"message\":\"1\"}" }})},
        .reply = jsonReply(.{protocol.public_parts_reply.head ++ .{ListOf(PublicPart)} ++ protocol.public_parts_reply.tail}),
    },
    .{
        .path = "/v1/public-part-content",
        .kind = .public_part_content,
        .summary = "The exact bytes of one part of an owner's parts value, framed as activity content.",
        .variants = &.{variant(protocol.public_part_content_request.head ++ .{Optional(protocol.public_part_content_request.stream)} ++ protocol.public_part_content_request.tail, .{ .{ 2, "{\"action\":\"1\"}" }, .{ 4, "0" } })},
        .reply = .bytes,
    },
    .{
        .path = "/v1/activity-search",
        .kind = .activity_search,
        .summary = "Search public Session activity newest first with bounded snippets.",
        .variants = &.{variant(protocol.activity_search_request.head ++ .{
            Optional(protocol.activity_search_request.kinds),
            Optional(protocol.activity_search_request.before_position),
            Optional(protocol.activity_search_request.before_ordinal),
            Optional(protocol.activity_search_request.limit),
        } ++ protocol.activity_search_request.tail, .{})},
        .reply = jsonReply(.{activity_reply.search_reply.head ++ .{ListOf(ActivitySearchItem)} ++ activity_reply.search_reply.tail}),
    },
    .{
        .path = "/v1/activity-page",
        .kind = .activity_page,
        .summary = "One page of a Session's activity feed, with its work and queue at the page's boundary.",
        .variants = &.{variant(protocol.activity_page_request.head ++ .{ Optional(protocol.activity_page_request.view), Optional(protocol.activity_page_request.since) } ++ protocol.activity_page_request.tail, .{})},
        .reply = jsonReply(.{ activity_reply.page_reply.head ++ .{ListOf(activity_reply.RowJson)} ++ activity_reply.page_reply.tail, activity_reply.page_reply.unchanged }),
    },
    .{
        .path = "/v1/activity-content",
        .kind = .activity_content,
        .summary = "The content of one activity row.",
        .variants = &.{variant(protocol.activity_content_request.head ++ .{Optional(protocol.activity_content_request.field)} ++ protocol.activity_content_request.tail, .{})},
        .reply = .bytes,
    },
    .{
        .path = "/v1/model-list",
        .kind = .model_list,
        .summary = "List discovered models or resolve a single connection and model without discovery.",
        .variants = &.{ variant(protocol.model_list_request, .{}), variant(protocol.model_snapshot_request, .{}), variant(protocol.model_refresh_request, .{}), variant(protocol.model_observe_request, .{}), variant(protocol.model_resolve_request, .{}) },
        .reply = jsonReply(.{ .{ protocol.model_list_reply.head, ListOf(ModelListEntry) } ++ protocol.model_list_reply.tail, .{ protocol.model_refresh_reply.head, ListOf(ModelListEntry) } ++ protocol.model_refresh_reply.tail }),
    },
    .{
        .path = protocol.mcp_manage.path,
        .kind = .mcp_manage,
        .summary = "Manage the Host's MCP servers. Add and update take a full server configuration. Reload without a name refreshes all servers.",
        .variants = &.{variant(protocol.mcp_manage.head ++ .{ McpCommand, "}" }, .{})},
        .reply = .{ .json = mcpManagementSchema },
    },
    .{
        .path = "/v1/control/tools-reload",
        .kind = .tools_reload,
        .summary = "Asks the Host to list one MCP server, or every configured server, again. Each reply names the generation asked; tools-status reports when it has landed.",
        .variants = &.{ variant(protocol.tools_reload_request.all, .{}), variant(protocol.tools_reload_request.named, .{}) },
        .reply = jsonReply(.{protocol.tools_reload_reply.head ++ .{ListOf(protocol.tools_reload_reply.entry)} ++ .{protocol.tools_reload_reply.tail}}),
    },
    .{
        .path = "/v1/tools-status",
        .kind = .tools_status,
        .summary = "Each configured MCP server's list state, last outcome, finished generation and tool count.",
        .variants = &.{variant(protocol.tools_status_request, .{})},
        .reply = jsonReply(.{protocol.tools_status_reply.head ++ .{ListOf(protocol.tools_status_reply.entry)} ++ .{protocol.tools_status_reply.tail}}),
    },
};

const since_example = "00000000000000000000000000000000.1";

comptime {
    @setEvalBranchQuota(10_000);
    for (std.meta.tags(protocol.Kind)) |kind| {
        var count = 0;
        for (routes) |route| count += @intFromBool(route.kind == kind);
        if (count != 1) @compileError("one route per request kind: " ++ @tagName(kind));
    }
}

fn Optional(comptime shape: anytype) type {
    return struct {
        pub const optional_shape = shape;
        pub const member_name = blk: {
            const first = shape[0];
            const start = if (std.mem.startsWith(u8, first, ",\"")) 2 else if (std.mem.startsWith(u8, first, "\"")) 1 else @compileError("optional member must start with a quoted name");
            const end = std.mem.indexOfScalarPos(u8, first, start, '"').?;
            break :blk first[start..end];
        };
    };
}

fn isOptional(comptime part: anytype) bool {
    return @TypeOf(part) == type and @hasDecl(part, "optional_shape");
}

fn actionValuesShape() @TypeOf(.{protocol.action_read_reply.values_head} ++ .{BoundedListOf(protocol.action_read_reply.item, @import("action_read.zig").page_items, false)} ++ protocol.action_read_reply.values_tail) {
    return .{protocol.action_read_reply.values_head} ++ .{BoundedListOf(protocol.action_read_reply.item, @import("action_read.zig").page_items, false)} ++ protocol.action_read_reply.values_tail;
}

const diagnostic_wire = @import("diagnostic_wire.zig");
const search_wire = @import("session_search_reply.zig");
const SearchWitness = struct {
    pub const openapi_shape = search_wire.witness_head ++ .{BoundedListOf(search_wire.highlight_shape, @import("session_search.zig").max_highlights, false)} ++ .{"]}"};
};
const SearchHit = struct {
    pub const openapi_shape = search_wire.hit_head ++ .{BoundedListOf(search_wire.highlight_shape, @import("session_search.zig").max_highlights, false)} ++ .{"],\"witnesses\":["} ++ .{BoundedListOf(SearchWitness, @import("session_search.zig").max_terms, false)} ++ .{"]}"};
};

const ServedAppTools = struct {
    pub const is_list = true;
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "array" }, .items = try d.shapeSchema(protocol.app_call_served_tool), .minItems = Value{ .integer = 1 }, .maxItems = Value{ .integer = protocol.max_app_call_served } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try writeExampleWith(out, protocol.app_call_served_tool, .{}, false);
    }
};

const PublicPart = struct {
    pub const openapi_name = "PublicPart";
    pub const openapi_shapes = .{ protocol.public_parts_reply.text, protocol.public_parts_reply.image };
};

fn ListOf(comptime item: anytype) type {
    return struct {
        pub const is_list = true;
        pub fn openapi_inline(d: *Document) !Value {
            const items = if (@TypeOf(item) == type) try d.typeRef(item) else try d.shapeSchema(item);
            return d.object(.{ .type = Value{ .string = "array" }, .items = items });
        }
    };
}

fn BoundedListOf(comptime item: anytype, comptime capacity: usize, comptime unique: bool) type {
    return struct {
        pub const is_list = true;
        pub fn openapi_example(out: *std.Io.Writer) !void {
            try out.writeAll("[]");
        }
        pub fn openapi_inline(d: *Document) !Value {
            const items = if (@TypeOf(item) == type) try d.typeRef(item) else try d.shapeSchema(item);
            return d.object(.{ .type = Value{ .string = "array" }, .items = items, .maxItems = Value{ .integer = capacity }, .uniqueItems = Value{ .bool = unique } });
        }
    };
}

const PartMimeSchema = struct {
    pub fn openapi_inline(d: *Document) !Value {
        var names: std.json.Array = .init(d.arena);
        for (@import("input_media.zig").Format.all) |format| try names.append(.{ .string = format.mime() });
        return d.object(.{ .type = Value{ .string = "string" }, .@"enum" = Value{ .array = names } });
    }
};

const ImageDataSchema = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "string" }, .contentEncoding = Value{ .string = "base64" } });
    }
};

const InputPartSchema = struct {
    pub const openapi_shapes = .{
        .{ "{\"type\":\"text\",\"text\":", ContentSchema, "}" },
        .{ "{\"type\":\"image\",\"mime\":", PartMimeSchema, ",\"data\":", ImageDataSchema, "}" },
    };
};

const PartsSchema = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "array" }, .items = try d.typeRef(InputPartSchema), .minItems = Value{ .integer = 1 }, .maxItems = Value{ .integer = @import("input_parts.zig").max_parts } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("[{\"type\":\"text\",\"text\":\"x\"}]");
    }
};

const ContentSchema = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "string" }, .description = Value{ .string = "Text of any length, saved as content." } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("\"x\"");
    }
};

fn Plain(comptime value: anytype, comptime allow_null: bool) type {
    return struct {
        pub fn openapi_inline(d: *Document) !Value {
            const schema = if (@TypeOf(value) == type) try d.typeRef(value) else try d.holeSchema(value, false);
            return if (allow_null) d.nullable(schema) else schema;
        }
        pub fn openapi_example(out: *std.Io.Writer) !void {
            if (@TypeOf(value) == type) try value.openapi_example(out) else try writeHoleExample(out, value, false);
        }
    };
}

const TokenCount = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "integer" }, .minimum = Value{ .integer = 0 } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("1");
    }
};

const Tool = protocol.BuiltInTool;

const ToolNameList = ToolNameListOf(false);

const AppToolNameList = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{
            .type = Value{ .string = "array" },
            .items = try toolName(d),
            .maxItems = Value{ .integer = app_tools.max_records },
            .uniqueItems = Value{ .bool = true },
            .@"x-rui-max-bytes" = Value{ .integer = protocol.max_tool_list_name_bytes },
            .description = Value{ .string = "None repeated; the names' bytes total at most x-rui-max-bytes. Current: the app tools this Session's lane declares. Full revision: the app tools that revision itself declared (empty on a child)." },
        });
    }
};

fn ToolNameListOf(comptime offered: bool) type {
    return struct {
        pub fn openapi_inline(d: *Document) !Value {
            return d.object(.{
                .type = Value{ .string = "array" },
                .items = try toolName(d),
                .maxItems = Value{ .integer = if (offered) tool_name.max_offered_tools else protocol.max_tools },
                .uniqueItems = Value{ .bool = true },
                .@"x-rui-max-bytes" = Value{ .integer = if (offered) tool_name.max_offered_list_name_bytes else protocol.max_tool_list_name_bytes },
                .description = Value{ .string = if (offered)
                    "None repeated; the names' bytes total at most x-rui-max-bytes. The effective tool offer frozen at this Operation's admission."
                else
                    "None repeated; the names' bytes total at most x-rui-max-bytes. Each must be a tool the Host offers." },
            });
        }
        pub fn openapi_example(out: *std.Io.Writer) !void {
            try out.print("[\"{s}\"]", .{@tagName(std.meta.tags(Tool)[0])});
        }
    };
}

fn toolName(d: *Document) !Value {
    return d.object(.{
        .type = Value{ .string = "string" },
        .pattern = Value{ .string = std.fmt.comptimePrint("^[A-Za-z0-9_-]{{1,{d}}}$", .{protocol.max_tool_name_bytes}) },
    });
}

fn configurationShape(comptime name: []const u8) type {
    return struct {
        pub const openapi_name = name;
        pub const openapi_shape = .{"{"} ++ configurationMembers(0).shape;
    };
}

const PreferencesShape = struct {
    pub const openapi_shape = .{ "{", Optional(.{ "\"reasoning_effort\":\"", Hole{ .tag = protocol.ReasoningEffort }, "\"" }), Optional(.{ ",\"permission_mode\":\"", Hole{ .tag = protocol.PermissionMode }, "\"" }), "}" };
};

fn configurationMembers(comptime index: usize) type {
    if (index == session_settings.spec_entries.len) return struct {
        const shape = .{ Optional(.{ ",\"preferences\":", PreferencesShape }), "}" };
    };
    const entry = session_settings.spec_entries[index];
    const value = switch (entry.kind) {
        .text, .choice => |capacity| Plain(Hole{ .string = capacity }, entry.nullable),
        .decimal_policy => Plain(TokenCount, entry.nullable),
        .tools => Plain(ToolNameList, entry.nullable),
        .content => Plain(if (entry.json_object) SchemaObject else Content, entry.nullable),
        .app_tools => Plain(AppToolList, entry.nullable),
    };
    const member = .{ (if (index == 0) "" else ",") ++ "\"" ++ entry.spec ++ "\":", value };
    return struct {
        const shape = .{Optional(member)} ++ configurationMembers(index + 1).shape;
    };
}

const app_tool_record_schema = std.fmt.comptimePrint(
    "{{\"type\":\"object\",\"properties\":{{" ++
        "\"name\":{{\"type\":\"string\",\"pattern\":\"^[A-Za-z0-9_-]{{1,{d}}}$\"}}," ++
        "\"description\":{{\"type\":\"string\",\"minLength\":1,\"x-rui-max-bytes\":{d}}}," ++
        "\"input_schema\":{{\"type\":\"object\",\"additionalProperties\":true}}," ++
        "\"replay\":{{\"type\":\"string\",\"enum\":[\"safe\",\"unsafe\"]}}," ++
        "\"restart_limit\":{{\"type\":\"integer\",\"minimum\":0,\"maximum\":{d}}}," ++
        "\"wait_ms\":{{\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}}}}}," ++
        "\"required\":[\"name\",\"description\",\"input_schema\"],\"additionalProperties\":false}}",
    .{
        tool_name.max_bytes,
        @import("tool_presentation.zig").max_description_bytes,
        tool_record.max_app_restart_limit,
        tool_record.min_app_wait_ms,
        tool_record.max_app_wait_ms,
    },
);

const AppToolList = struct {
    pub fn openapi_inline(d: *Document) !Value {
        const item = try std.json.parseFromSliceLeaky(Value, d.arena, app_tool_record_schema, .{});
        return d.object(.{ .type = Value{ .string = "array" }, .items = item, .maxItems = Value{ .integer = app_tools.max_records } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("[]");
    }
};

const McpCommand = struct {
    pub fn openapi_inline(d: *Document) !Value {
        const name = try d.boundedString(host_settings.max_mcp_name_bytes);
        return d.anyOf(&.{
            try d.record(.{ .operation = try d.constant("list") }, &.{}),
            try d.record(.{ .operation = try d.constant("reload"), .name = name }, &.{"name"}),
            try d.record(.{ .operation = try d.enumeration(enum { get, enable, disable, remove, sign_out }, false), .name = name }, &.{}),
            try d.record(.{ .operation = try d.constant("sign_in"), .name = name, .scope = try d.wireSchema([]const u8) }, &.{"scope"}),
            try d.record(.{ .operation = try d.enumeration(enum { add, update }, false), .name = name, .config = try d.ref("McpServerConfig") }, &.{}),
        });
    }

    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("{\"operation\":\"list\"}");
    }
};

fn mcpManagementSchema(d: *Document) !Value {
    const text = try d.wireSchema([]const u8);
    const count = try d.object(.{ .type = Value{ .string = "integer" }, .minimum = Value{ .integer = 0 } });
    const server = try d.record(.{
        .name = try d.boundedString(host_settings.max_mcp_name_bytes),
        .enabled = try d.wireSchema(bool),
        .transport = try d.enumeration(enum { http, stdio }, false),
        .url = text,
        .command = text,
        .status = try d.enumeration(enum { connected, connecting, disconnected, disabled, authentication_required }, false),
        .auth = text,
        .tools = count,
        .left_out = count,
        .tool_names = try d.arrayOf(text),
        .config = try SchemaObject.openapi_inline(d),
        .@"error" = text,
    }, &.{ "url", "command", "tool_names", "config", "error" });
    return d.record(.{
        .version = try d.wireVersion(),
        .type = try d.constant(protocol.mcp_manage.reply_type),
        .servers = try d.arrayOf(server),
        .authorization_url = text,
        .@"error" = text,
    }, &.{ "authorization_url", "error" });
}

const SchemaObject = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "object" }, .additionalProperties = Value{ .bool = true } });
    }
    pub fn openapi_example(out: *std.Io.Writer) !void {
        try out.writeAll("{}");
    }
};

const Configuration = configurationShape("Configuration");
const Content = ContentSchema;
const optionalMember = Optional;

const ConnectionEntry = struct {
    pub const openapi_shape = protocol.host_info_reply.connection_entry;
};

const ModelListEntry = struct {
    const connection = @import("connection.zig");
    const model = .{
        "{\"id\":",             Hole{ .string = protocol.max_model_bytes },
        ",\"known\":",          Hole.boolean,
        ",\"refused\":",        BoundedListOf(.{ "\"", Hole{ .text = connection.max_name_bytes }, "\"" }, connection.max_served, true),
        ",\"context_window\":", Hole{ .optional_json = TokenCount },
        ",\"efforts\":",        Hole{ .tag_set = model_catalog.ReasoningEffort },
        "}",
    };
    pub const openapi_shape = .{
        "{\"connection\":\"",       Hole{ .text = connection.max_name_bytes },
        "\",\"source\":\"",         Hole{ .tag = model_list.Source },
        "\",\"catalog_provider\":", Hole{ .optional_string = model_catalog.max_provider_bytes },
        ",\"models\":",             ListOf(model),
        "}",
    };
};

const ToolNames = struct {
    pub fn openapi_inline(d: *Document) !Value {
        return ToolNameList.openapi_inline(d);
    }
};

fn observationSchema(d: *Document) anyerror!Value {
    const o = protocol.command_observation_reply;
    var kinds: [std.meta.tags(protocol.CommandKind).len + 2]Value = undefined;
    kinds[0] = try d.shapeSchema(o.absent);
    kinds[kinds.len - 1] = try d.shapeSchema(o.not_modified);
    inline for (comptime std.meta.tags(protocol.CommandKind), 1..) |kind, index| {
        const observation = command_spec.spec(kind).Observation;
        const accepted = observation.accepted(protocol).values;
        const rejected = observation.rejected(protocol).values;
        var variants: [accepted.len + rejected.len]Value = undefined;
        inline for (accepted, 0..) |body, at| {
            variants[at] = try d.shapeSchema(tuple(o.statusHead(kind, .accepted)) ++ body ++ o.tail);
        }
        inline for (rejected, accepted.len..) |body, at| {
            variants[at] = try d.shapeSchema(tuple(o.statusHead(kind, .rejected)) ++ o.code ++ body ++ o.tail);
        }
        kinds[index] = try d.anyOf(&variants);
    }
    return d.anyOf(&kinds);
}

const SettingsSchema = struct {
    document: *Document,
    groups: std.ArrayList(host_settings.Group) = .empty,
    values: ObjectMap = .empty,

    pub fn group(self: *SettingsSchema, fact: host_settings.Group) !void {
        try self.groups.append(self.document.arena, fact);
    }

    pub fn leaf(self: *SettingsSchema, fact: host_settings.Leaf) !void {
        try self.values.put(self.document.arena, fact.pattern, try self.document.settingsLeaf(fact));
    }

    fn child(self: *SettingsSchema, parent: []const u8, name: []const u8) !Value {
        const at = try std.fmt.allocPrint(self.document.arena, "{s}{s}{s}", .{ parent, if (parent.len == 0) "" else ".", name });
        return self.values.get(at) orelse error.MissingSettingsSchema;
    }

    fn finish(self: *SettingsSchema) !Value {
        const d = self.document;
        var index = self.groups.items.len;
        while (index > 0) {
            index -= 1;
            const fact = self.groups.items[index];
            var value: Value = undefined;
            switch (fact.kind) {
                .named => {
                    value = try d.object(.{
                        .type = Value{ .string = "object" },
                        .additionalProperties = try self.child(fact.pattern, "*"),
                        .propertyNames = try d.object(.{
                            .pattern = Value{ .string = try std.fmt.allocPrint(d.arena, "^[{s}]{{1,{d}}}(?![\\s\\S])", .{
                                if (fact.name_format.? == .preset) "a-z0-9_-" else "A-Za-z0-9_-", fact.name_max_bytes.?,
                            }) },
                        }),
                    });
                },
                .object, .providers, .one_adapter => {
                    var properties: ObjectMap = .empty;
                    var alternatives: std.json.Array = .init(d.arena);
                    for (fact.keys) |key| {
                        const item = try self.child(fact.pattern, key);
                        try properties.put(d.arena, key, item);
                        if (fact.kind == .one_adapter) try alternatives.append(try d.singleProperty(key, item));
                    }
                    value = if (fact.kind == .one_adapter)
                        try d.object(.{ .oneOf = Value{ .array = alternatives } })
                    else
                        try d.object(.{
                            .type = Value{ .string = "object" },
                            .properties = Value{ .object = properties },
                            .additionalProperties = Value{ .bool = false },
                        });
                },
            }
            if (fact.max_entries) |maximum| try value.object.put(d.arena, "maxProperties", try d.unsigned(maximum));
            if (fact.min_entries != 0) try value.object.put(d.arena, "minProperties", try d.unsigned(fact.min_entries));
            try value.object.put(d.arena, "description", .{ .string = fact.doc });
            if (fact.nullable) value = try d.nullable(value);
            try self.values.put(d.arena, fact.pattern, value);
        }
        return self.values.get("").?;
    }
};

pub const Document = struct {
    arena: std.mem.Allocator,
    schemas: ObjectMap,

    pub fn init(arena: std.mem.Allocator) Document {
        return .{ .arena = arena, .schemas = .empty };
    }

    fn object(d: *Document, fields: anytype) !Value {
        var map: ObjectMap = .empty;
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| try map.put(d.arena, name, @field(fields, name));
        return .{ .object = map };
    }

    fn array(d: *Document, items: []const Value) !Value {
        var list: std.json.Array = .init(d.arena);
        try list.appendSlice(items);
        return .{ .array = list };
    }

    fn ref(d: *Document, name: []const u8) !Value {
        return d.object(.{ .@"$ref" = Value{ .string = try std.fmt.allocPrint(d.arena, "#/components/schemas/{s}", .{name}) } });
    }

    fn nullable(d: *Document, schema: Value) !Value {
        return d.anyOf(&.{ schema, try d.object(.{ .type = Value{ .string = "null" } }) });
    }

    fn anyOf(d: *Document, alternatives: []const Value) !Value {
        var distinct: std.ArrayList(Value) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        for (alternatives) |alternative| {
            const text = try std.json.Stringify.valueAlloc(d.arena, alternative, .{});
            for (texts.items) |seen| {
                if (std.mem.eql(u8, seen, text)) break;
            } else {
                try distinct.append(d.arena, alternative);
                try texts.append(d.arena, text);
            }
        }
        if (distinct.items.len == 1) return distinct.items[0];
        return d.object(.{ .anyOf = try d.array(distinct.items) });
    }

    fn typeRef(d: *Document, comptime T: type) !Value {
        if (T == @import("required_settings.zig").Missing) return d.object(.{
            .type = Value{ .string = "array" },
            .items = try d.enumeration(@import("required_settings.zig").Setting, false),
            .minItems = Value{ .integer = 1 },
            .maxItems = Value{ .integer = @typeInfo(@import("required_settings.zig").Setting).@"enum".field_names.len },
            .uniqueItems = Value{ .bool = true },
        });
        if (@hasDecl(T, "openapi_inline")) return T.openapi_inline(d);
        if (@hasDecl(T, "openapi_list")) return d.object(.{ .type = Value{ .string = "array" }, .items = try d.typeRef(T.openapi_list) });
        if (@hasDecl(T, "openapi_references")) return BoundedListOf(.{protocol.Hole{ .string = protocol.session_id_bytes }}, protocol.session_list_page_size, true).openapi_inline(d);
        if (@hasDecl(T, "openapi_tools")) return ToolNameList.openapi_inline(d);
        if (@hasDecl(T, "openapi_offered_tools")) return ToolNameListOf(true).openapi_inline(d);
        if (@hasDecl(T, "openapi_app_tool_names")) return AppToolNameList.openapi_inline(d);
        if (@hasDecl(T, "openapi_tool_name")) return toolName(d);
        if (@hasDecl(T, "openapi_content")) return Content.openapi_inline(d);
        const name = comptime componentName(T);
        if (!d.schemas.contains(name)) {
            try d.schemas.put(d.arena, name, .null);
            try d.schemas.put(d.arena, name, try d.typeSchema(T));
        }
        return d.ref(name);
    }

    fn typeSchema(d: *Document, comptime T: type) !Value {
        if (@hasDecl(T, "openapi_shape")) {
            return d.shapeSchema(T.openapi_shape);
        }
        if (@hasDecl(T, "openapi_shapes")) {
            var values: [T.openapi_shapes.len]Value = undefined;
            inline for (T.openapi_shapes, 0..) |shape, index| values[index] = try d.shapeSchema(shape);
            return d.anyOf(&values);
        }
        if (T == protocol.HostedActionJson) return d.shapeSchema(T.head ++ .{BoundedListOf(protocol.AvailableTextJson, T.max_served, false)} ++ T.tail);
        if (T == protocol.MessageRecoveryJson) {
            const Calls = struct {
                pub const is_list = true;
                pub fn openapi_inline(document: *Document) !Value {
                    return document.object(.{
                        .type = Value{ .string = "array" },
                        .items = try document.shapeSchema(protocol.MessageRecoveryJson.item),
                        .maxItems = Value{ .integer = protocol.message_recovery_limit },
                    });
                }
            };
            return d.shapeSchema(T.head ++ .{Calls} ++ T.tail);
        }
        if (T == activity_reply.CallActivityJson) return d.shapeSchema(T.head ++ .{ListOf(T.entry_shape)} ++ T.tail);
        if (T == activity_reply.RowJson) return d.anyOf(&.{ try d.typeRef(activity_reply.ItemJson), try d.shapeSchema(T.steps) });
        if (T == activity_reply.ItemJson) {
            const kinds = comptime std.meta.tags(protocol.ActivityItem.Kind);
            var values: [kinds.len]Value = undefined;
            inline for (kinds, 0..) |kind, index| {
                values[index] = try d.shapeSchema(tuple(T.head(kind)) ++ @field(T.value_shapes, @tagName(kind)) ++ T.tail);
                if (kind == .model_call) try values[index].object.put(d.arena, "description", .{ .string = "One resolved model Operation at its admission position. Timings describe the FINAL attempt only: latency_ms is request sent to resolution; first_event_ms is request sent to the first HTTP response event (including an interim head), not the first token. Missing evidence, usage or timings is null. A resolution may become visible within a previously captured end (D219)." });
            }
            return d.anyOf(&values);
        }
        if (T == protocol.SessionRow) return d.shapeSchemaWith(T.json_shape, ToolNames);
        if (@hasDecl(T, "json_shape")) return d.shapeSchema(T.json_shape);
        @compileError("no wire schema for " ++ @typeName(T));
    }

    fn unsigned(d: *Document, number: u64) !Value {
        return .{ .number_string = try std.fmt.allocPrint(d.arena, "{d}", .{number}) };
    }

    fn singleProperty(d: *Document, name: []const u8, schema: Value) !Value {
        var properties: ObjectMap = .empty;
        try properties.put(d.arena, name, schema);
        return d.object(.{
            .type = Value{ .string = "object" },
            .properties = Value{ .object = properties },
            .required = try d.array(&.{.{ .string = name }}),
            .additionalProperties = Value{ .bool = false },
        });
    }

    fn record(d: *Document, fields: anytype, comptime optional: []const []const u8) !Value {
        var properties: ObjectMap = .empty;
        var required: std.json.Array = .init(d.arena);
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
            try properties.put(d.arena, name, @field(fields, name));
            const listed = comptime for (optional) |field| {
                if (std.mem.eql(u8, field, name)) break true;
            } else false;
            if (!listed) try required.append(.{ .string = name });
        }
        return d.object(.{
            .type = Value{ .string = "object" },
            .properties = Value{ .object = properties },
            .required = Value{ .array = required },
            .additionalProperties = Value{ .bool = false },
        });
    }

    fn constant(d: *Document, text: []const u8) !Value {
        return d.object(.{ .@"const" = Value{ .string = text } });
    }

    fn arrayOf(d: *Document, items: Value) !Value {
        return d.object(.{ .type = Value{ .string = "array" }, .items = items });
    }

    fn connectionSchema(d: *Document) !Value {
        const connection = @import("connection.zig");
        const text = try d.object(.{ .type = Value{ .string = "string" } });
        const identifier = try d.boundedString(connection.max_identifier_bytes);
        const family = try d.enumeration(connection.Family, false);
        const key_source = try d.object(.{ .oneOf = try d.array(&.{
            try d.record(.{ .kind = try d.constant("saved") }, &.{}),
            try d.record(.{ .kind = try d.constant("file"), .path = text }, &.{}),
            try d.record(.{ .kind = try d.constant("env"), .name = text }, &.{}),
            try d.record(.{ .kind = try d.constant("command"), .command = text }, &.{}),
        }) });
        const link = try d.record(.{ .name = identifier, .from = try d.object(.{ .oneOf = try d.array(&.{
            try d.record(.{ .kind = try d.constant("literal"), .value = text }, &.{}),
            try d.record(.{ .kind = try d.constant("host_id") }, &.{}),
        }) }) }, &.{});
        const credential = try d.object(.{ .oneOf = try d.array(&.{
            try d.record(.{
                .kind = try d.constant("oauth"),
                .authorize_url = text,
                .token_url = text,
                .client_id = try d.anyOf(&.{ text, try d.record(.{ .issued_at_sign_in = text }, &.{}) }),
                .scopes = text,
                .required_scope = text,
                .audience = text,
                .link = try d.arrayOf(link),
            }, &.{}),
            try d.record(.{ .kind = try d.constant("openai-device"), .client_id = text, .audience = text }, &.{}),
            try d.record(.{ .kind = try d.constant("key"), .source = key_source, .placement = try d.enumeration(connection.Key.Placement, false) }, &.{}),
            try d.record(.{ .kind = try d.constant("none") }, &.{}),
        }) });
        const header = try d.record(.{ .name = identifier, .from = try d.object(.{ .oneOf = try d.array(&.{
            try d.record(.{ .kind = try d.constant("claim"), .name = identifier }, &.{}),
            try d.record(.{ .kind = try d.constant("literal"), .value = text }, &.{}),
        }) }) }, &.{});
        const refusal = try d.record(.{
            .status = try d.object(.{ .type = Value{ .string = "integer" }, .minimum = Value{ .integer = 400 }, .maximum = Value{ .integer = 599 } }),
            .body_contains = try d.boundedString(connection.max_refusal_body_bytes),
            .means = try d.enumeration(connection.RefusalRule.Means, false),
        }, &.{});
        const format = try d.record(.{
            .family = family,
            .dialect = try d.enumValues(connection.configurable_codecs, false),
            .path = text,
            .web_search = try d.object(.{ .type = Value{ .string = "boolean" } }),
        }, &.{"path"});
        var formats = try d.arrayOf(format);
        try formats.object.put(d.arena, "minItems", .{ .integer = 1 });
        const assignment = try d.record(.{ .models = try d.anyOf(&.{ try d.constant("all"), try d.arrayOf(text) }), .family = family }, &.{});
        const models = try d.record(.{
            .list = try d.enumeration(connection.Models.List, false),
            .allow = try d.arrayOf(text),
            .catalog_provider = try d.boundedString(model_catalog.max_provider_bytes),
        }, &.{ "allow", "catalog_provider" });
        return d.record(.{
            .name = try d.boundedString(connection.max_name_bytes),
            .label = try d.boundedString(connection.max_label_bytes),
            .base_url = text,
            .credential = credential,
            .headers = try d.arrayOf(header),
            .refusals = try d.arrayOf(refusal),
            .formats = formats,
            .assign = try d.arrayOf(assignment),
            .models = models,
        }, &.{});
    }

    fn boundedString(d: *Document, maximum: usize) !Value {
        return d.object(.{
            .type = Value{ .string = "string" },
            .maxLength = try d.unsigned(maximum),
            .@"x-maxBytes" = try d.unsigned(maximum),
        });
    }

    fn osBytes(d: *Document, maximum: ?usize, pattern: []const u8, hex_maximum: ?usize) !Value {
        const text = if (maximum) |bound| try d.boundedString(bound) else try d.object(.{ .type = Value{ .string = "string" } });
        var hex = if (hex_maximum) |bound| try d.boundedString(bound) else try d.object(.{ .type = Value{ .string = "string" } });
        try hex.object.put(d.arena, "pattern", .{ .string = pattern });
        var value = try d.object(.{
            .oneOf = try d.array(&.{ text, try d.singleProperty("hex", hex) }),
            .@"x-rui-kind" = Value{ .string = "bytes" },
        });
        if (maximum == null) try value.object.put(d.arena, "x-rui-native-path-limit", .{ .bool = true });
        return value;
    }

    fn settingsLeaf(d: *Document, leaf: host_settings.Leaf) !Value {
        const fact = leaf.json_schema;
        var value: Value = undefined;
        if (fact.secret_sources.len != 0) {
            var alternatives: std.json.Array = .init(d.arena);
            for (fact.secret_sources) |source| {
                const schema = if (std.mem.eql(u8, source, "env"))
                    try d.osBytes(fact.source_env_max_bytes.?, host_settings.Schema.os_bytes_pattern, 2 * fact.source_env_max_bytes.?)
                else if (std.mem.eql(u8, source, "file"))
                    try d.osBytes(if (fact.source_file_native_path_limit) null else fact.source_file_max_bytes.?, host_settings.Schema.os_bytes_pattern, if (fact.source_file_native_path_limit) null else 2 * fact.source_file_max_bytes.?)
                else if (std.mem.eql(u8, source, "value"))
                    try d.boundedString(fact.max_bytes.?)
                else if (std.mem.eql(u8, source, "owner"))
                    try d.object(.{ .@"const" = Value{ .bool = true } })
                else
                    return error.UnknownSecretSource;
                var alternative = try d.singleProperty(source, schema);
                if (std.mem.eql(u8, source, "value")) try alternative.object.put(d.arena, "description", .{ .string = "Literal secret; accepted only from a pipe, never from a settings file." });
                try alternatives.append(alternative);
            }
            value = try d.object(.{ .oneOf = Value{ .array = alternatives } });
        } else if (fact.hex_object) |hex| {
            value = try d.osBytes(if (fact.native_path_limit) null else fact.max_bytes.?, hex.pattern, if (fact.native_path_limit) null else hex.max_length);
        } else if (fact.type == .array) {
            value = try d.object(.{
                .type = Value{ .string = "array" },
                .maxItems = try d.unsigned(fact.max_items.?),
                .items = try d.boundedString(fact.item_max_bytes.?),
            });
        } else if (fact.format != null and std.mem.eql(u8, fact.format.?, "agent-spec")) {
            value = try d.ref("AgentSpec");
        } else if (fact.format != null and std.mem.eql(u8, fact.format.?, "connection-list")) {
            try d.schemas.put(d.arena, "Connection", try d.connectionSchema());
            value = try d.object(.{
                .type = Value{ .string = "array" },
                .maxItems = try d.unsigned(fact.set_capacity.?),
                .items = try d.ref("Connection"),
            });
        } else {
            value = try d.object(.{ .type = Value{ .string = @tagName(fact.type) } });
            if (fact.max_bytes) |maximum| value = try d.boundedString(maximum);
            if (fact.min) |minimum| try value.object.put(d.arena, "minimum", try d.unsigned(minimum));
            if (fact.max) |maximum| try value.object.put(d.arena, "maximum", try d.unsigned(maximum));
            if (fact.choices.len != 0) {
                var names: std.json.Array = .init(d.arena);
                for (fact.choices) |name| try names.append(.{ .string = name });
                try value.object.put(d.arena, "enum", .{ .array = names });
            }
        }
        if (fact.format) |format| try value.object.put(d.arena, "format", .{ .string = format });
        try value.object.put(d.arena, "description", .{ .string = leaf.doc });
        if (fact.nullable) value = try d.nullable(value);
        if (fact.secret_sources.len != 0) try value.object.put(d.arena, "x-rui-kind", .{ .string = "secret" });
        if (fact.hex_object != null) try value.object.put(d.arena, "x-rui-kind", .{ .string = "bytes" });
        if (fact.native_path_limit) try value.object.put(d.arena, "x-rui-native-path-limit", .{ .bool = true });
        return value;
    }

    fn wireSchema(d: *Document, comptime T: type) anyerror!Value {
        return switch (@typeInfo(T)) {
            .bool => d.object(.{ .type = Value{ .string = "boolean" } }),
            .int => d.object(.{ .type = Value{ .string = "integer" } }),
            .@"enum" => d.enumeration(T, false),
            .optional => |optional| d.nullable(try d.wireSchema(optional.child)),
            .pointer => |pointer| if (pointer.size == .slice and pointer.child == u8)
                d.object(.{ .type = Value{ .string = "string" } })
            else if (pointer.size == .slice)
                d.object(.{ .type = Value{ .string = "array" }, .items = try d.wireSchema(pointer.child) })
            else
                @compileError("not a JSON wire slice: " ++ @typeName(T)),
            .@"struct" => |fields| blk: {
                var properties: ObjectMap = .empty;
                var required: std.json.Array = .init(d.arena);
                inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, Field, attrs| {
                    const schema = try d.wireSchema(Field);
                    try properties.put(d.arena, name, schema);
                    if (attrs.default_value_ptr == null) try required.append(.{ .string = name });
                }
                break :blk d.object(.{
                    .type = Value{ .string = "object" },
                    .properties = Value{ .object = properties },
                    .required = Value{ .array = required },
                    .additionalProperties = Value{ .bool = false },
                });
            },
            else => @compileError("not a JSON wire type: " ++ @typeName(T)),
        };
    }

    fn settingsSchemas(d: *Document) !void {
        const start_agent = try std.json.parseFromSliceLeaky(Value, d.arena, core_tools.start_agent_schema, .{});
        var spec = start_agent.object.get("properties").?.object.get("spec").?;
        var required: std.json.Array = .init(d.arena);
        inline for (session_settings.entries) |entry| {
            if (entry.create == .must_value) try required.append(.{ .string = entry.spec });
        }
        try spec.object.put(d.arena, "required", .{ .array = required });
        const spec_properties = spec.object.getPtr("properties").?;
        _ = spec_properties.object.orderedRemove("connection");
        try spec_properties.object.put(d.arena, "connection", try d.boundedString(@import("connection.zig").max_name_bytes));
        try d.schemas.put(d.arena, "AgentSpec", spec);
        var visitor: SettingsSchema = .{ .document = d };
        try host_settings.schema(&visitor);
        try d.schemas.put(d.arena, "HostSettings", try visitor.finish());
        try d.schemas.put(d.arena, "McpServerConfig", try visitor.child("tools.mcp", "*"));
        try d.schemas.put(d.arena, "StartError", try d.wireSchema(struct {
            rui_start_error: struct { code: start_report.StartError, message: []const u8 },
        }));
    }

    pub fn shapeSchema(d: *Document, comptime shape: anytype) !Value {
        return d.shapeSchemaWith(shape, null);
    }

    fn shapeSchemaWith(d: *Document, comptime shape: anytype, comptime Raw: ?type) !Value {
        var text: std.Io.Writer.Allocating = .init(d.arena);
        var holes: std.ArrayList(Value) = .empty;
        var lists: std.ArrayList(bool) = .empty;
        try d.appendShape(shape, Raw, &text, &holes, &lists);
        const json = try std.json.parseFromSliceLeaky(Value, d.arena, text.written(), .{});
        var schema = try d.fromJson(json, holes.items, lists.items);
        inline for (shape) |part| {
            if (comptime isOptional(part)) {
                const required = &schema.object.getPtr("required").?.array;
                for (required.items, 0..) |field, index| {
                    if (std.mem.eql(u8, field.string, part.member_name)) {
                        _ = required.orderedRemove(index);
                        break;
                    }
                }
            }
        }
        return schema;
    }

    fn appendShape(d: *Document, comptime shape: anytype, comptime Raw: ?type, text: *std.Io.Writer.Allocating, holes: *std.ArrayList(Value), lists: *std.ArrayList(bool)) anyerror!void {
        inline for (shape, 0..) |part, index| {
            if (comptime isOptional(part)) {
                try d.appendShape(part.optional_shape, Raw, text, holes, lists);
            } else if (comptime isLiteral(part)) {
                try text.writer.writeAll(part);
            } else {
                const quoted = comptime isQuoted(shape, index);
                if (quoted) {
                    try text.writer.print("@H{d}@", .{holes.items.len});
                } else try text.writer.print("\"@H{d}@\"", .{holes.items.len});
                if (comptime @TypeOf(part) == type) {
                    try holes.append(d.arena, try d.typeRef(part));
                    try lists.append(d.arena, @hasDecl(part, "is_list"));
                } else if (comptime !quoted and @as(Hole, part) == .text) {
                    const R = Raw orelse @compileError("raw JSON text needs its schema named with shapeSchemaWith");
                    try holes.append(d.arena, try d.typeRef(R));
                    try lists.append(d.arena, false);
                } else {
                    try holes.append(d.arena, try d.holeSchema(part, quoted));
                    try lists.append(d.arena, false);
                }
            }
        }
    }

    fn fromJson(d: *Document, json: Value, holes: []const Value, lists: []const bool) !Value {
        switch (json) {
            .object => |source| {
                var properties: ObjectMap = .empty;
                var required: std.json.Array = .init(d.arena);
                for (source.keys(), source.values()) |name, value| {
                    const versioned = std.mem.eql(u8, name, "version") and value == .string and std.mem.eql(u8, value.string, protocol.wire_version);
                    try properties.put(d.arena, name, if (versioned) try d.wireVersion() else try d.fromJson(value, holes, lists));
                    try required.append(.{ .string = name });
                }
                return d.object(.{
                    .type = Value{ .string = "object" },
                    .properties = Value{ .object = properties },
                    .required = Value{ .array = required },
                    .additionalProperties = Value{ .bool = false },
                });
            },
            .array => |source| {
                if (source.items.len == 1) if (marker(source.items[0])) |index| if (lists[index]) return holes[index];
                if (source.items.len == 0) return d.object(.{ .type = Value{ .string = "array" }, .maxItems = Value{ .integer = 0 } });
                var items: std.json.Array = .init(d.arena);
                for (source.items) |item| try items.append(try d.fromJson(item, holes, lists));
                return d.object(.{
                    .type = Value{ .string = "array" },
                    .prefixItems = Value{ .array = items },
                    .items = Value{ .bool = false },
                    .minItems = Value{ .integer = @intCast(source.items.len) },
                });
            },
            .string => |text| {
                if (marker(json)) |index| return holes[index];
                if (std.mem.indexOf(u8, text, "@H") != null) return error.HoleInsideText;
                return d.object(.{ .@"const" = json });
            },
            .bool, .integer => return d.object(.{ .@"const" = json }),
            .null => return d.object(.{ .type = Value{ .string = "null" } }),
            else => return error.UnexpectedJson,
        }
    }

    fn holeSchema(d: *Document, comptime hole: Hole, comptime quoted: bool) !Value {
        if (quoted) return switch (hole) {
            .decimal => d.decimal(),
            .tag => |T| d.enumeration(T, false),
            .text => |bytes| d.object(.{ .type = Value{ .string = "string" }, .@"x-rui-max-bytes" = Value{ .integer = bytes } }),
            .hex => |bytes| d.object(.{ .type = Value{ .string = "string" }, .pattern = Value{ .string = std.fmt.comptimePrint("^[0-9a-f]{{{d}}}$", .{2 * bytes}) } }),
            else => @compileError("a quoted hole renders text: " ++ @tagName(hole)),
        };
        return switch (hole) {
            .boolean => d.object(.{ .type = Value{ .string = "boolean" } }),
            .optional_id => d.nullable(try d.decimal()),
            .tag_set => |T| d.object(.{
                .type = Value{ .string = "array" },
                .items = try d.enumeration(T, false),
                .uniqueItems = Value{ .bool = true },
                .description = Value{ .string = "Each at most once, in the order the enum lists them." },
            }),
            .optional_tag => |T| d.enumeration(T, true),
            .string => |bytes| d.string(bytes),
            .optional_string => |bytes| d.nullable(try d.string(bytes)),
            .json => |T| d.typeRef(T),
            .optional_json => |T| d.nullable(try d.typeRef(T)),
            .decimal, .tag, .hex => @compileError("this hole renders inside a JSON string: " ++ @tagName(hole)),
            .text => unreachable,
        };
    }

    fn wireVersion(d: *Document) !Value {
        if (!d.schemas.contains("WireVersion")) try d.schemas.put(d.arena, "WireVersion", try d.object(.{
            .type = Value{ .string = "string" },
            .pattern = Value{ .string = std.fmt.comptimePrint("^[0-9a-f]{{{d}}}$", .{protocol.wire_version.len}) },
            .description = Value{ .string = std.fmt.comptimePrint("The first {d} hex digits of SHA-256 over this document's bytes. Any other version is refused.", .{protocol.wire_version.len}) },
        }));
        return d.ref("WireVersion");
    }

    fn decimal(d: *Document) !Value {
        if (!d.schemas.contains("Decimal")) try d.schemas.put(d.arena, "Decimal", try d.object(.{
            .type = Value{ .string = "string" },
            .pattern = Value{ .string = "^(0|[1-9][0-9]*)$" },
            .description = Value{ .string = "An unsigned 64-bit integer in decimal." },
        }));
        return d.ref("Decimal");
    }

    fn string(d: *Document, comptime bytes: usize) !Value {
        return d.object(.{
            .type = Value{ .string = "string" },
            .maxLength = Value{ .integer = bytes },
            .@"x-rui-max-bytes" = Value{ .integer = bytes },
        });
    }

    fn enumeration(d: *Document, comptime T: type, comptime allow_null: bool) !Value {
        return d.enumValues(std.meta.tags(T), allow_null);
    }

    fn enumValues(d: *Document, comptime tags: anytype, comptime allow_null: bool) !Value {
        var names: std.json.Array = .init(d.arena);
        inline for (tags) |tag| try names.append(.{ .string = @tagName(tag) });
        if (allow_null) {
            try names.append(.null);
            return d.object(.{ .@"enum" = Value{ .array = names } });
        }
        return d.object(.{ .type = Value{ .string = "string" }, .@"enum" = Value{ .array = names } });
    }

    pub fn build(d: *Document) !Value {
        var paths: ObjectMap = .empty;
        var request_schemas: [routes.len]Value = undefined;
        for (&routes, 0..) |*route, index| {
            var variants: std.ArrayList(Value) = .empty;
            for (route.variants) |each| try variants.append(d.arena, try each.schema(d));
            request_schemas[index] = try d.anyOf(variants.items);
        }
        for (&routes, request_schemas) |*route, request_schema| {
            const base = try pascal(d.arena, @tagName(route.kind));
            const request_name = try std.fmt.allocPrint(d.arena, "{s}Request", .{base});
            try d.schemas.put(d.arena, request_name, request_schema);
            var responses: ObjectMap = .empty;
            switch (route.reply) {
                .json => |schema| {
                    const reply_name = try std.fmt.allocPrint(d.arena, "{s}Reply", .{base});
                    try d.schemas.put(d.arena, reply_name, try schema(d));
                    try responses.put(d.arena, "200", try d.response("The reply.", "application/json", try d.ref(reply_name)));
                },
                .bytes => try responses.put(d.arena, "200", try d.contentResponse(route.kind == .public_part_content)),
                .text => try responses.put(d.arena, "200", try d.response("The content, as text.", "text/plain", try d.object(.{ .type = Value{ .string = "string" } }))),
                .report => {
                    var content: ObjectMap = .empty;
                    const reply_name = try std.fmt.allocPrint(d.arena, "{s}Reply", .{base});
                    const shapes = session_report_reply.shapes;
                    try d.schemas.put(d.arena, reply_name, try d.anyOf(&.{
                        try d.shapeSchema(shapes.current),
                        try d.shapeSchema(shapes.full),
                        try d.shapeSchema(shapes.missing_current),
                        try d.shapeSchema(shapes.missing_full),
                    }));
                    try content.put(d.arena, "application/json", try d.object(.{ .schema = try d.ref(reply_name) }));
                    try content.put(d.arena, "application/octet-stream", try d.object(.{ .schema = try d.binary() }));
                    try responses.put(d.arena, "200", try d.object(.{
                        .description = Value{ .string = "The Session report, or, for a failed response export, that response's bytes." },
                        .content = Value{ .object = content },
                    }));
                },
            }
            if (route.conflict) |conflict| {
                const conflict_name = try std.fmt.allocPrint(d.arena, "{s}ConflictReply", .{base});
                try d.schemas.put(d.arena, conflict_name, try conflict.json(d));
                try responses.put(d.arena, "409", try d.response("The key was used before with different input (the conflict reply), or the request names another Store or Host instance (a refusal).", "application/json", try d.anyOf(&.{ try d.ref(conflict_name), try d.ref("ErrorReply") })));
            }
            try responses.put(d.arena, "default", try d.response("A refusal or failure.", "application/json", try d.ref("ErrorReply")));
            var route_parameters: std.json.Array = .init(d.arena);
            try route_parameters.append(try d.object(.{ .@"$ref" = Value{ .string = "#/components/parameters/WireVersion" } }));
            const instance = if (route.kind == .host_stop) "HostInstanceRequired" else "HostInstance";
            try route_parameters.append(try d.object(.{ .@"$ref" = Value{ .string = try std.fmt.allocPrint(d.arena, "#/components/parameters/{s}", .{instance}) } }));
            const operation = try d.object(.{
                .operationId = Value{ .string = try camel(d.arena, @tagName(route.kind)) },
                .summary = Value{ .string = route.summary },
                .parameters = Value{ .array = route_parameters },
                .requestBody = try d.object(.{
                    .required = Value{ .bool = true },
                    .content = try d.object(.{ .@"application/json" = try d.object(.{ .schema = try d.ref(request_name) }) }),
                }),
                .responses = Value{ .object = responses },
            });
            try paths.put(d.arena, route.path, try d.object(.{ .post = operation }));
        }
        try d.schemas.put(d.arena, "ErrorReply", try d.shapeSchema(protocol.error_reply));
        try d.settingsSchemas();
        d.schemas.sort(SortKeys{ .keys = d.schemas.keys() });
        return d.object(.{
            .openapi = Value{ .string = "3.1.0" },
            .info = try d.object(.{
                .title = Value{ .string = "Rui Host" },
                .version = Value{ .string = "rui" },
                .description = Value{ .string = description },
            }),
            .paths = Value{ .object = paths },
            .components = try d.object(.{
                .schemas = Value{ .object = d.schemas },
                .parameters = try d.parameters(),
            }),
        });
    }

    fn binary(d: *Document) !Value {
        return d.object(.{ .type = Value{ .string = "string" }, .format = Value{ .string = "binary" } });
    }

    fn contentResponse(d: *Document, part: bool) !Value {
        const text = if (part)
            "A window of the part from the requested offset, or the remainder when streaming."
        else
            "The complete activity content. Stored content includes both headers. Tool set exports omit both.";
        var reply = try d.response(text, "application/octet-stream", try d.binary());
        try reply.object.put(d.arena, "headers", try d.object(.{
            .@"X-Rui-Content-Bytes" = try d.contentHeader("Total byte length of the content.", part),
            .@"X-Rui-Next-Offset" = try d.contentHeader("Exclusive byte offset after this response. Equals X-Rui-Content-Bytes at the end.", part),
        }));
        return reply;
    }

    fn contentHeader(d: *Document, text: []const u8, required: bool) !Value {
        return d.object(.{
            .description = Value{ .string = text },
            .required = Value{ .bool = required },
            .schema = try d.decimal(),
        });
    }

    fn response(d: *Document, text: []const u8, media: []const u8, schema: Value) !Value {
        var content: ObjectMap = .empty;
        try content.put(d.arena, media, try d.object(.{ .schema = schema }));
        return d.object(.{ .description = Value{ .string = text }, .content = Value{ .object = content } });
    }

    fn parameters(d: *Document) !Value {
        return d.object(.{
            .WireVersion = try d.object(.{
                .name = Value{ .string = "X-Rui-Wire-Version" },
                .in = Value{ .string = "header" },
                .required = Value{ .bool = true },
                .description = Value{ .string = "The Host's wire version. Any other version is refused." },
                .schema = try d.wireVersion(),
            }),
            .HostInstance = try d.object(.{
                .name = Value{ .string = "X-Rui-Host-Instance" },
                .in = Value{ .string = "header" },
                .required = Value{ .bool = false },
                .description = Value{ .string = "The Host instance (from host-info) the request is meant for; a different instance refuses it." },
                .schema = try d.object(.{ .type = Value{ .string = "string" }, .pattern = Value{ .string = std.fmt.comptimePrint("^[0-9a-f]{{{d}}}$", .{2 * @typeInfo(protocol.InstanceId).array.len}) } }),
            }),
            .HostInstanceRequired = try d.object(.{
                .name = Value{ .string = "X-Rui-Host-Instance" },
                .in = Value{ .string = "header" },
                .required = Value{ .bool = true },
                .description = Value{ .string = "The Host instance (from host-info) the request is meant for; a different instance refuses it, and a request without it is refused." },
                .schema = try d.object(.{ .type = Value{ .string = "string" }, .pattern = Value{ .string = std.fmt.comptimePrint("^[0-9a-f]{{{d}}}$", .{2 * @typeInfo(protocol.InstanceId).array.len}) } }),
            }),
        });
    }
};

const description =
    \\The Rui Host's local protocol: HTTP/1.1 over the Unix socket of a running Host, one POST per request, generated from the Host's own wire types.
    \\
    \\Request bodies list their fields in the order this document lists them; the Host refuses another order. Numbers that may exceed 2^53 travel as decimal strings. String bounds are in UTF-8 bytes (`x-rui-max-bytes`).
;

const SortKeys = struct {
    keys: []const []const u8,
    pub fn lessThan(ctx: SortKeys, a: usize, b: usize) bool {
        return std.mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
    }
};

fn tuple(comptime shape: anytype) TupleFrom(shape, 0) {
    return tupleFrom(shape, 0);
}

fn tupleFrom(comptime shape: anytype, comptime index: usize) TupleFrom(shape, index) {
    @setEvalBranchQuota(100_000);
    if (index == shape.len) return .{};
    return .{shape[index]} ++ tupleFrom(shape, index + 1);
}

fn TupleFrom(comptime shape: anytype, comptime index: usize) type {
    @setEvalBranchQuota(100_000);
    if (index == shape.len) return @TypeOf(.{});
    return @TypeOf(.{shape[index]} ++ tupleFrom(shape, index + 1));
}

fn isLiteral(comptime part: anytype) bool {
    return @typeInfo(@TypeOf(part)) == .pointer;
}

fn isQuoted(comptime shape: anytype, comptime index: usize) bool {
    if (index == 0 or index + 1 >= shape.len) return false;
    const before = shape[index - 1];
    const after = shape[index + 1];
    if (!isLiteral(before) or !isLiteral(after)) return false;
    return before.len != 0 and before[before.len - 1] == '"' and after.len != 0 and after[0] == '"';
}

fn marker(json: Value) ?usize {
    const text = switch (json) {
        .string => |text| text,
        else => return null,
    };
    if (text.len < 4 or !std.mem.startsWith(u8, text, "@H") or text[text.len - 1] != '@') return null;
    return std.fmt.parseInt(usize, text[2 .. text.len - 1], 10) catch null;
}

fn componentName(comptime T: type) []const u8 {
    if (@hasDecl(T, "openapi_name")) return T.openapi_name;
    const full = @typeName(T);
    const start = if (std.mem.indexOfScalar(u8, full, '.')) |dot| dot + 1 else 0;
    var name: []const u8 = "";
    for (full[start..]) |byte| {
        if (byte != '.') name = name ++ .{byte};
    }
    return name;
}

fn pascal(arena: std.mem.Allocator, snake: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = true;
    for (snake) |byte| {
        if (byte == '_') {
            upper = true;
            continue;
        }
        try out.append(arena, if (upper) std.ascii.toUpper(byte) else byte);
        upper = false;
    }
    return out.items;
}

fn camel(arena: std.mem.Allocator, snake: []const u8) ![]const u8 {
    const name = try pascal(arena, snake);
    const out = try arena.dupe(u8, name);
    out[0] = std.ascii.toLower(out[0]);
    return out;
}

fn writeExampleWith(out: *std.Io.Writer, comptime shape: anytype, comptime examples: anytype, optional: bool) anyerror!void {
    return writeExampleFrom(out, shape, examples, optional, 0);
}

fn holeCount(comptime shape: anytype) usize {
    comptime var count = 0;
    inline for (shape) |part| {
        if (comptime isOptional(part)) {
            count += comptime holeCount(part.optional_shape);
        } else if (comptime !isLiteral(part)) count += 1;
    }
    return count;
}

fn writeExampleFrom(out: *std.Io.Writer, comptime shape: anytype, comptime examples: anytype, optional: bool, comptime first_hole: usize) anyerror!void {
    comptime var hole_index = first_hole;
    inline for (shape, 0..) |part, index| {
        if (comptime isOptional(part)) {
            if (optional) try writeExampleFrom(out, part.optional_shape, examples, optional, hole_index);
            hole_index += comptime holeCount(part.optional_shape);
        } else if (comptime isLiteral(part)) {
            try out.writeAll(part);
        } else {
            const override = comptime blk: {
                for (examples) |pair| if (pair[0] == hole_index) break :blk pair;
                break :blk .{ 0, @as(?[]const u8, null) };
            };
            hole_index += 1;
            const json: ?[]const u8 = if (comptime override.len == 3) (if (optional) override[1] else override[2]) else override[1];
            if (json) |value| {
                try out.writeAll(value);
            } else if (comptime @TypeOf(part) == type) {
                if (@hasDecl(part, "openapi_example")) {
                    try part.openapi_example(out);
                } else try writeExampleWith(out, part.openapi_shape, .{}, optional);
            } else try writeHoleExample(out, part, comptime isQuoted(shape, index));
        }
    }
}

fn writeHoleExample(out: *std.Io.Writer, comptime hole: Hole, comptime quoted: bool) !void {
    if (quoted) return switch (hole) {
        .decimal => out.writeAll("1"),
        .tag => |T| out.writeAll(@tagName(std.meta.tags(T)[0])),
        .text => out.writeAll("x"),
        .hex => |bytes| out.writeAll(&@as([2 * bytes]u8, @splat('0'))),
        else => @compileError("a quoted hole renders text"),
    };
    return switch (hole) {
        .boolean => out.writeAll("false"),
        .optional_id => out.writeAll("\"1\""),
        .tag_set => |T| out.print("[\"{s}\"]", .{@tagName(std.meta.tags(T)[0])}),
        .optional_tag => |T| out.print("\"{s}\"", .{@tagName(std.meta.tags(T)[0])}),
        .string => out.writeAll("\"s\""),
        .optional_string, .optional_json => out.writeAll("null"),
        else => @compileError("no example for this hole: " ++ @tagName(hole)),
    };
}

pub fn render(gpa: std.mem.Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    const value = try document.build();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn renderRejections(gpa: std.mem.Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sentences: ObjectMap = .empty;
    var updates: ObjectMap = .empty;
    inline for (caller_rejection.rejection_enums) |E| inline for (comptime std.meta.tags(E)) |tag| {
        const code = caller_rejection.fromProtocol(tag);
        try sentences.put(arena.allocator(), @tagName(tag), .{ .string = caller_error.facts(code).says });
        if (caller_error.updateFacts(code)) |edit| try updates.put(arena.allocator(), @tagName(tag), .{ .string = edit.says });
    };
    sentences.sort(SortKeys{ .keys = sentences.keys() });
    updates.sort(SortKeys{ .keys = updates.keys() });
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("// Generated from src/caller_error.zig and src/protocol.zig by `zig build openapi`. Do not edit.\n" ++
        "export const REJECTION_SENTENCES: Readonly<Record<string, string>> = ");
    try std.json.Stringify.value(Value{ .object = sentences }, .{ .whitespace = .indent_tab }, &out.writer);
    try out.writer.writeAll(";\n\nexport const UPDATE_REJECTION_SENTENCES: Readonly<Record<string, string>> = ");
    try std.json.Stringify.value(Value{ .object = updates }, .{ .whitespace = .indent_tab }, &out.writer);
    try out.writer.writeAll(";\n\nexport const ERROR_TYPES = [\n");
    for (std.meta.tags(protocol.ErrorType)) |kind| {
        try out.writer.print("\t\"{s}\",\n", .{@tagName(kind)});
    }
    try out.writer.writeAll("] as const;\n");
    return out.toOwnedSlice();
}

pub fn renderSessionUpdate(gpa: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("// Generated from src/session_settings.zig by `zig build openapi`. Do not edit.\n" ++
        "export const SESSION_UPDATE_FIELDS = [\n");
    inline for (session_settings.spec_entries) |entry| {
        if (entry.changeable) try out.writer.print("\t\"{s}\",\n", .{entry.spec});
    }
    try out.writer.writeAll("] as const;\n");
    return out.toOwnedSlice();
}

pub fn renderTurnEndings(gpa: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("// Generated from src/turn_ending.zig and src/output_rejection.zig by `zig build openapi`. Do not edit.\n" ++
        "/** What each Turn ending means to a person: it finished, it was stopped, or it failed. */\n" ++
        "export const ENDING_SIGN = {\n");
    inline for (comptime std.meta.tags(turn_ending.TurnEnding)) |ending| {
        try out.writer.print("\t\"{s}\": \"{s}\",\n", .{ @tagName(ending), @tagName(ending.sign()) });
    }
    try out.writer.writeAll("} as const;\n\nexport const DECODER_REASONS = [\n");
    for (std.meta.tags(@import("output_rejection.zig").Reason)) |reason| {
        try out.writer.print("\t\"{s}\",\n", .{@tagName(reason)});
    }
    try out.writer.writeAll("] as const;\n");
    return out.toOwnedSlice();
}

pub fn renderHostEnvironment(gpa: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("// Generated from src/tls_client/environment.zig by `zig build openapi`. Do not edit.\n" ++
        "/** The environment variables a Host's transport reads: its https proxy, no-proxy list and OpenSSL trust store. */\n" ++
        "export const TRANSPORT_ENVIRONMENT = [");
    inline for (@import("transport_environment").all, 0..) |name, index| {
        if (index != 0) try out.writer.writeAll(", ");
        try out.writer.print("\"{s}\"", .{name});
    }
    try out.writer.writeAll("] as const;\n");
    return out.toOwnedSlice();
}

test "clients/ts/src/host-environment.ts is what the transport reads" {
    const emitted = try renderHostEnvironment(std.testing.allocator);
    defer std.testing.allocator.free(emitted);
    if (!std.mem.eql(u8, emitted, @embedFile("host-environment.ts"))) {
        std.debug.print("clients/ts/src/host-environment.ts is stale: run `zig build openapi` and commit it.\n", .{});
        return error.StaleHostEnvironment;
    }
}

test "clients/ts/src/session-update.ts lists the changeable Session settings" {
    const emitted = try renderSessionUpdate(std.testing.allocator);
    defer std.testing.allocator.free(emitted);
    if (!std.mem.eql(u8, emitted, @embedFile("session-update.ts"))) {
        std.debug.print("clients/ts/src/session-update.ts is stale: run `zig build openapi` and commit it.\n", .{});
        return error.StaleSessionUpdate;
    }
}

test "clients/ts/src/turn-endings.ts is what the Turn endings emit" {
    const emitted = try renderTurnEndings(std.testing.allocator);
    defer std.testing.allocator.free(emitted);
    if (!std.mem.eql(u8, emitted, @embedFile("turn-endings.ts"))) {
        std.debug.print("clients/ts/src/turn-endings.ts is stale: run `zig build openapi` and commit it.\n", .{});
        return error.StaleTurnEndings;
    }
}

test "clients/ts/src/rejections.ts is what the caller catalog emits" {
    const emitted = try renderRejections(std.testing.allocator);
    defer std.testing.allocator.free(emitted);
    if (!std.mem.eql(u8, emitted, @embedFile("rejections.ts"))) {
        std.debug.print("clients/ts/src/rejections.ts is stale: run `zig build openapi` and commit it.\n", .{});
        return error.StaleRejections;
    }
}

test "openapi.json is what the wire types emit" {
    const emitted = try render(std.testing.allocator);
    defer std.testing.allocator.free(emitted);
    const checked_in = @embedFile("openapi.json");
    if (!std.mem.eql(u8, emitted, checked_in)) {
        std.debug.print("openapi.json is stale: run `zig build openapi` and commit it.\n", .{});
        return error.StaleOpenApi;
    }
}

test "the wire version is the hash of openapi.json" {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("openapi.json"), &digest, .{});
    var hex: [protocol.wire_version.len]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{digest[0 .. hex.len / 2]});
    try std.testing.expectEqualStrings(&hex, protocol.wire_version);
}

test "Full frozen offers have their own limits while Current and revision settings keep configuration limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    const current = document.schemas.get("domainreportCurrentJsonSettings").?.object.get("properties").?.object;
    const revision = document.schemas.get("domainreport_full_shapeFullRevision").?.object.get("properties").?.object;
    const operation = document.schemas.get("domainreport_full_shapeFullOperation").?.object.get("properties").?.object;
    const offered = operation.get("offered_tools").?;
    try std.testing.expectEqual(@as(i64, tool_name.max_offered_tools), offered.object.get("maxItems").?.integer);
    try std.testing.expectEqual(@as(i64, tool_name.max_offered_list_name_bytes), offered.object.get("x-rui-max-bytes").?.integer);
    var sample: [tool_name.max_offered_tools + 1]Value = undefined;
    for (&sample, 0..) |*value, index| value.* = .{ .string = try std.fmt.allocPrint(document.arena, "tool{d}", .{index}) };
    const configured_names = try document.array(sample[0..tool_name.max_tools]);
    const offered_names = try document.array(sample[0..tool_name.max_offered_tools]);
    const too_many = try document.array(&sample);
    try std.testing.expect(conforms(document.schemas, offered, offered_names));
    try std.testing.expect(!conforms(document.schemas, offered, too_many));
    for ([_]ObjectMap{ current, revision }) |settings| {
        try std.testing.expect(!settings.contains("workspace"));
        for ([_][]const u8{ "tools", "loaded_tools" }) |field| {
            const schema = settings.get(field).?;
            try std.testing.expectEqual(@as(i64, protocol.max_tools), schema.object.get("maxItems").?.integer);
            try std.testing.expectEqual(@as(i64, protocol.max_tool_list_name_bytes), schema.object.get("x-rui-max-bytes").?.integer);
            try std.testing.expect(conforms(document.schemas, schema, configured_names));
            try std.testing.expect(!conforms(document.schemas, schema, offered_names));
        }
    }
}

test "WIR-4 published_wire_shapes" {
    try publishedRequestSchemas();
    try publishedRequestExamples();
    try publishedReplyExamples();
    try publishedResponseRoutes();
}

fn publishedRequestSchemas() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    for (routes) |route| {
        const name = try std.fmt.allocPrint(arena.allocator(), "{s}Request", .{try pascal(arena.allocator(), @tagName(route.kind))});
        const schema = document.schemas.get(name).?.object;
        switch (route.kind) {
            .inspect_session, .message => try std.testing.expect(schema.contains("anyOf")),
            .model_list => {
                const Mode = @FieldType(@FieldType(wire_request.Request, "model_list"), "mode");
                var missing: std.enums.EnumSet(Mode) = .full;
                const variants = schema.get("anyOf") orelse return error.MissingVariants;
                for (variants.array.items) |item| {
                    const fields = item.object.get("properties").?.object;
                    const mode: Mode = if (fields.get("mode")) |tag| std.meta.stringToEnum(Mode, tag.object.get("const").?.string).? else .list;
                    try std.testing.expect(missing.contains(mode));
                    missing.remove(mode);
                }
                try std.testing.expectEqual(0, missing.count());
            },
            .list_sessions, .session_search, .diagnostics, .host_stop, .tools_reload => {
                try std.testing.expectEqual(@as(usize, 2), route.variants.len);
                try std.testing.expect(schema.contains("anyOf"));
            },
            else => {
                try std.testing.expectEqual(@as(usize, 1), route.variants.len);
                try std.testing.expectEqualStrings("object", schema.get("type").?.string);
                try std.testing.expect(!schema.contains("anyOf"));
            },
        }
    }
    const configure = document.schemas.get("ConfigureRequest").?.object;
    try std.testing.expect(!configure.get("properties").?.object.contains("reload_skills"));
    for ([_][]const u8{ "Configuration", "AgentSpec" }) |name| {
        const properties = document.schemas.get(name).?.object.get("properties").?.object;
        try std.testing.expect(properties.contains("connection"));
        try std.testing.expect(!properties.contains("workspace"));
    }
    const list = document.schemas.get("ListSessionsRequest").?.object.get("anyOf").?.array;
    for (list.items) |variant_schema| {
        const properties = variant_schema.object.get("properties").?.object;
        try std.testing.expect(!properties.contains("workspace"));
    }
    for ([_][]const u8{ "require_model", "preset" }) |optional| {
        try std.testing.expect(configure.get("properties").?.object.contains(optional));
        for (configure.get("required").?.array.items) |required| try std.testing.expect(!std.mem.eql(u8, optional, required.string));
    }
}

fn publishedRequestExamples() !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    var prng = std.Random.DefaultPrng.init(0x727569);
    for (&routes) |*route| {
        for (route.variants, 0..) |each, index| {
            const schema = try each.schema(&document);
            for ([_]bool{ true, false }) |optional| {
                var body: std.Io.Writer.Allocating = .init(allocator);
                try each.example(&body.writer, optional);
                const json = try std.json.parseFromSliceLeaky(Value, allocator, body.written(), .{});
                const expected = if (optional) schema.object.get("properties").?.object.count() else schema.object.get("required").?.array.items.len;
                try std.testing.expectEqual(expected, json.object.count());
                try std.testing.expect(conforms(document.schemas, schema, json));
                try parseRequestExample(route, index, body.written(), root[0..root_len]);

                const order = try allocator.alloc(usize, json.object.count());
                for (order, 0..) |*slot, position| slot.* = position;
                prng.random().shuffle(usize, order);
                var unchanged = true;
                for (order, 0..) |slot, position| unchanged = unchanged and slot == position;
                if (unchanged and order.len > 1) std.mem.swap(usize, &order[0], &order[order.len - 1]);
                var shuffled: std.Io.Writer.Allocating = .init(allocator);
                try shuffled.writer.writeByte('{');
                for (order, 0..) |slot, position| {
                    if (position != 0) try shuffled.writer.writeByte(',');
                    try std.json.Stringify.value(json.object.keys()[slot], .{}, &shuffled.writer);
                    try shuffled.writer.writeByte(':');
                    try std.json.Stringify.value(json.object.values()[slot], .{}, &shuffled.writer);
                }
                try shuffled.writer.writeByte('}');
                try parseRequestExample(route, index, shuffled.written(), root[0..root_len]);
            }
        }
    }
}

fn parseRequestExample(route: *const Route, index: usize, bytes: []const u8, scratch_path: []const u8) !void {
    const io = std.testing.io;
    var used = std.atomic.Value(u64).init(0);
    var retained: ?@import("named_scratch.zig").Owner = null;
    var ingress: wire_request.Ingress = undefined;
    ingress.init(std.testing.allocator, .{
        .io = io,
        .content_length = bytes.len,
        .scratch_path = scratch_path,
        .request_number = 1,
        .retained_scratch = &retained,
        .scratch_budget = .{ .used = &used, .limit = 1024 * 1024 },
        .expected_kind = route.kind,
    });
    defer ingress.deinit();
    ingress.feed(bytes) catch |err| return report(route, index, bytes, err);
    const request = ingress.finish() catch |err| return report(route, index, bytes, err);
    try std.testing.expectEqual(route.kind, std.meta.activeTag(request.*));
    try request.removeTemporaryContent(io);
}

fn settingsSample(d: *Document, pattern: []const u8, value: Value) !Value {
    const dot = std.mem.indexOfScalar(u8, pattern, '.');
    const key = pattern[0 .. dot orelse pattern.len];
    var fields: ObjectMap = .empty;
    try fields.put(d.arena, if (std.mem.eql(u8, key, "*")) "sample" else key, if (dot) |at| try settingsSample(d, pattern[at + 1 ..], value) else value);
    return .{ .object = fields };
}

fn checkSettingsPreset(gpa: std.mem.Allocator, spec: ObjectMap) error{OutOfMemory}!?[]const u8 {
    const configuration = try gpa.create(wire_request.Configuration);
    defer gpa.destroy(configuration);
    configuration.* = .{};
    return switch (try core_tools.parseAgentSpec(gpa, spec, configuration)) {
        .accepted => null,
        .rejected => |reason| reason,
    };
}

fn applySettingsSample(d: *Document, pattern: []const u8, value: Value, accepted: bool) !void {
    const sample = if (pattern.len == 0) value else try settingsSample(d, pattern, value);
    const schema = d.schemas.get("HostSettings").?;
    const text = try std.json.Stringify.valueAlloc(d.arena, sample, .{});
    errdefer std.debug.print("settings schema witness {s}: {s}\n", .{ pattern, text });
    try std.testing.expectEqual(accepted, conforms(d.schemas, schema, sample));
    const settings = try std.testing.allocator.create(host_settings.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    if (accepted) {
        try host_settings.apply(settings, d.arena, text, .pipe, .{ .preset = checkSettingsPreset, .host_field = @import("provider.zig").hostField }, &failure);
        var output: std.Io.Writer.Allocating = .init(d.arena);
        try host_settings.write(settings, &output.writer);
        const written = try std.json.parseFromSliceLeaky(Value, d.arena, output.written(), .{ .parse_numbers = false });
        try std.testing.expect(conforms(d.schemas, schema, written));
    } else {
        try std.testing.expectError(error.SettingsInvalid, host_settings.apply(settings, d.arena, text, .pipe, .{ .preset = checkSettingsPreset, .host_field = @import("provider.zig").hostField }, &failure));
    }
}

test "HostSettings schema derives every leaf and closed container from settings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    var visitor: SettingsSchema = .{ .document = &document };
    try host_settings.schema(&visitor);
    _ = try visitor.finish();
    try std.testing.expectEqual(host_settings.groups.len, visitor.groups.items.len);
    for (host_settings.leaves) |leaf| {
        const sample = try std.json.parseFromSliceLeaky(Value, document.arena, leaf.sample_json, .{});
        try applySettingsSample(&document, leaf.pattern, sample, true);
        try std.testing.expect(visitor.values.contains(leaf.pattern));
        if (leaf.json_schema.min) |minimum| {
            try applySettingsSample(&document, leaf.pattern, try document.unsigned(minimum), true);
            if (minimum > 0) try applySettingsSample(&document, leaf.pattern, try document.unsigned(minimum - 1), false);
        }
        if (leaf.json_schema.max) |maximum| {
            try applySettingsSample(&document, leaf.pattern, try document.unsigned(maximum), true);
            const over = Value{ .number_string = try std.fmt.allocPrint(document.arena, "{d}", .{@as(u128, maximum) + 1}) };
            try applySettingsSample(&document, leaf.pattern, over, false);
        }
    }
    for (host_settings.groups) |group| {
        if (group.kind == .named) {
            const child = if (group.name_format.? == .preset) sample: {
                const pattern = try std.fmt.allocPrint(document.arena, "{s}.*", .{group.pattern});
                for (host_settings.leaves) |leaf| if (std.mem.eql(u8, leaf.pattern, pattern))
                    break :sample try std.json.parseFromSliceLeaky(Value, document.arena, leaf.sample_json, .{});
                return error.MissingSettingsSample;
            } else try document.object(.{});
            for ([_][]const u8{ "", "bad.name", "sample\n" }) |name| {
                var entries: ObjectMap = .empty;
                try entries.put(document.arena, name, child);
                try applySettingsSample(&document, group.pattern, .{ .object = entries }, false);
            }
            var entries: ObjectMap = .empty;
            for (0..if (group.max_entries) |max| max + 1 else 17) |index| try entries.put(document.arena, try std.fmt.allocPrint(document.arena, "entry{d}", .{index}), child);
            try applySettingsSample(&document, group.pattern, .{ .object = entries }, group.max_entries == null);
        } else {
            var unknown: ObjectMap = .empty;
            try unknown.put(document.arena, "unknown", .{ .bool = true });
            try applySettingsSample(&document, group.pattern, .{ .object = unknown }, false);
            if (group.kind == .one_adapter) {
                try applySettingsSample(&document, group.pattern, try document.object(.{}), false);
                var adapters: ObjectMap = .empty;
                for (group.keys) |name| try adapters.put(document.arena, name, try document.object(.{}));
                if (group.keys.len > 1) try applySettingsSample(&document, group.pattern, .{ .object = adapters }, false);
            }
        }
    }
}

test "HostSettings schema preserves OS bytes and exactly one secret source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    for (host_settings.leaves) |leaf| {
        if (leaf.json_schema.hex_object != null) {
            const schema = try document.settingsLeaf(leaf);
            try std.testing.expectEqualStrings("bytes", schema.object.get("x-rui-kind").?.string);
            const bytes_schema = schema.object.get("anyOf").?.array.items[0];
            const text_schema = bytes_schema.object.get("oneOf").?.array.items[0];
            const hex_schema = bytes_schema.object.get("oneOf").?.array.items[1].object.get("properties").?.object.get("hex").?;
            if (leaf.json_schema.native_path_limit) {
                try std.testing.expect(schema.object.get("x-rui-native-path-limit").?.bool);
                try std.testing.expect(!text_schema.object.contains("maxLength"));
                try std.testing.expect(!hex_schema.object.contains("maxLength"));
            } else {
                try std.testing.expect(!schema.object.contains("x-rui-native-path-limit"));
                try std.testing.expectEqual(@as(f128, @floatFromInt(leaf.json_schema.max_bytes.?)), numeric(text_schema.object.get("maxLength").?));
                try std.testing.expectEqual(@as(f128, @floatFromInt(leaf.json_schema.hex_object.?.max_length)), numeric(hex_schema.object.get("maxLength").?));
            }
            for ([_][]const u8{ "\"/tmp/example\"", "{\"hex\":\"2f746d702fff\"}" }) |text| {
                const value = try std.json.parseFromSliceLeaky(Value, document.arena, text, .{});
                try applySettingsSample(&document, leaf.pattern, value, true);
            }
            for ([_][]const u8{ "{\"hex\":\"f\"}", "{\"hex\":\"FF\"}", "{\"hex\":\"ff\\n\"}", "{\"hex\":\"2f\",\"extra\":true}", "{}" }) |text| {
                const value = try std.json.parseFromSliceLeaky(Value, document.arena, text, .{});
                try applySettingsSample(&document, leaf.pattern, value, false);
            }
        }
        if (!leaf.secret) continue;
        const secret_schema = try document.settingsLeaf(leaf);
        try std.testing.expectEqualStrings("secret", secret_schema.object.get("x-rui-kind").?.string);
        const sources = secret_schema.object.get("anyOf").?.array.items[0].object.get("oneOf").?.array.items;
        for (sources) |source| {
            const properties = source.object.get("properties").?.object;
            if (properties.get("file")) |file| try std.testing.expect(file.object.get("x-rui-native-path-limit").?.bool);
            if (properties.get("env")) |env| {
                const text = env.object.get("oneOf").?.array.items[0];
                try std.testing.expectEqual(@as(f128, @floatFromInt(leaf.json_schema.source_env_max_bytes.?)), numeric(text.object.get("maxLength").?));
            }
        }
        for ([_][]const u8{
            "{\"env\":\"TOKEN\"}",                   "{\"env\":{\"hex\":\"544fff\"}}", "{\"file\":\"/tmp/key\"}",
            "{\"file\":{\"hex\":\"2f746d702fff\"}}", "{\"owner\":true}",               "null",
        }) |text| {
            const value = try std.json.parseFromSliceLeaky(Value, document.arena, text, .{});
            try applySettingsSample(&document, leaf.pattern, value, true);
        }
        const literal = if (std.mem.eql(u8, leaf.json_schema.format.?, "mysql-login-source"))
            "{\"value\":\"mysql://user:password@localhost/database\"}"
        else
            "{\"value\":\"secret-example\"}";
        try applySettingsSample(&document, leaf.pattern, try std.json.parseFromSliceLeaky(Value, document.arena, literal, .{}), true);
        for ([_][]const u8{ "{}", "{\"owner\":false}", "{\"value\":\"key\",\"env\":\"TOKEN\"}", "{\"env\":{\"hex\":\"ff\",\"extra\":true}}" }) |text| {
            const value = try std.json.parseFromSliceLeaky(Value, document.arena, text, .{});
            try applySettingsSample(&document, leaf.pattern, value, false);
        }
    }
    inline for (std.meta.tags(start_report.StartError)) |code| {
        const line = try std.json.Stringify.valueAlloc(document.arena, .{ .rui_start_error = .{ .code = code, .message = "refused" } }, .{});
        const value = try std.json.parseFromSliceLeaky(Value, document.arena, line, .{});
        try std.testing.expect(conforms(document.schemas, document.schemas.get("StartError").?, value));
    }
}

test "Connection schema accepts what the connection parser accepts and refuses each shape it refuses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    const pattern = for (host_settings.leaves) |leaf| {
        const format = leaf.json_schema.format orelse continue;
        if (std.mem.eql(u8, format, "connection-list")) break leaf.pattern;
    } else return error.MissingConnectionLeaf;
    const connection = @import("connection.zig");
    const schema = document.schemas.get("Connection").?;
    const base =
        \\{"name": "gateway", "label": "Gateway", "base_url": "https://gateway.example/v1",
        \\ "credential": {"kind": "key", "source": {"kind": "saved"}, "placement": "bearer"},
        \\ "headers": [], "refusals": [],
        \\ "formats": [{"family": "responses", "dialect": "openai-responses/3", "web_search": false}],
        \\ "assign": [], "models": {"list": "openai"}}
    ;
    const keyless =
        \\{"name": "local", "label": "Local", "base_url": "http://localhost:8800/v1", "credential": {"kind": "none"},
        \\ "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "open-responses/1", "web_search": false}],
        \\ "assign": [], "models": {"list": "openai"}}
    ;
    const device =
        \\{"name": "device", "label": "Device", "base_url": "https://chatgpt.com/backend-api/codex",
        \\ "credential": {"kind": "openai-device", "client_id": "c", "audience": "https://chatgpt.com/backend-api/codex"},
        \\ "headers": [{"name": "x-account", "from": {"kind": "claim", "name": "account_id"}}], "refusals": [],
        \\ "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": true}], "assign": [], "models": {"list": "catalog"}}
    ;
    const oauth_issued =
        \\{"name": "signed", "label": "Signed", "base_url": "https://api.openai.com/v1",
        \\ "credential": {"kind": "oauth", "authorize_url": "https://auth.openai.com/oauth/authorize", "token_url": "https://auth.openai.com/oauth/token",
        \\  "client_id": {"issued_at_sign_in": "https://auth.openai.com/register"}, "scopes": "read write", "required_scope": "write",
        \\  "audience": "https://api.openai.com/v1", "link": [{"name": "team", "from": {"kind": "literal", "value": "t"}}, {"name": "host", "from": {"kind": "host_id"}}]},
        \\ "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "openai-responses/3", "web_search": true}],
        \\ "assign": [], "models": {"list": "chatgpt_plan"}}
    ;
    const cases = [_]struct { whole: []const u8 = "", from: []const u8 = "", to: []const u8 = "", accepted: bool }{
        .{ .accepted = true },
        .{ .from = "{\"kind\": \"saved\"}, \"placement\": \"bearer\"", .to = "{\"kind\": \"file\", \"path\": \"/k\"}, \"placement\": \"x-api-key\"", .accepted = true },
        .{ .from = "{\"kind\": \"saved\"}", .to = "{\"kind\": \"env\", \"name\": \"GATEWAY_KEY\"}", .accepted = true },
        .{ .from = "{\"kind\": \"saved\"}", .to = "{\"kind\": \"command\", \"command\": \"pass gateway\"}", .accepted = true },
        .{ .whole = keyless, .accepted = true },
        .{ .whole = device, .accepted = true },
        .{ .whole = oauth_issued, .accepted = true },
        .{ .whole = oauth_issued, .from = "{\"issued_at_sign_in\": \"https://auth.openai.com/register\"}", .to = "\"c\"", .accepted = true },
        .{ .whole = oauth_issued, .from = "{\"issued_at_sign_in\": \"https://auth.openai.com/register\"}", .to = "{\"issued_at_sign_in\": \"r\", \"extra\": 1}", .accepted = false },
        .{ .from = "\"headers\": [], \"refusals\": []", .to = "\"headers\": [{\"name\": \"x-team\", \"from\": {\"kind\": \"literal\", \"value\": \"a\"}}], \"refusals\": [{\"status\": 403, \"body_contains\": \"x\", \"means\": \"key_rejected\"}]", .accepted = true },
        .{ .from = "\"web_search\": false}],\n \"assign\": [], \"models\": {\"list\": \"openai\"}", .to = "\"path\": \"/responses\", \"web_search\": true}],\n \"assign\": [{\"models\": \"all\", \"family\": \"responses\"}, {\"models\": [\"gpt-*\"], \"family\": \"responses\"}], \"models\": {\"list\": \"catalog\", \"allow\": [\"gpt-*\"]}", .accepted = true },
        .{ .from = "\"openai-responses/3\"", .to = "\"openai-responses/9\"", .accepted = false },
        .{ .from = "\"headers\": [],", .to = "\"headers\": [], \"extra\": 1,", .accepted = false },
        .{ .from = ", \"models\": {\"list\": \"openai\"}", .to = "", .accepted = false },
        .{ .from = "\"kind\": \"key\"", .to = "\"kind\": \"keyless\"", .accepted = false },
        .{ .from = "\"bearer\"", .to = "\"basic\"", .accepted = false },
        .{ .from = "{\"kind\": \"saved\"}", .to = "{\"kind\": \"saved\", \"path\": \"/k\"}", .accepted = false },
        .{ .from = "\"refusals\": []", .to = "\"refusals\": [{\"status\": 200, \"body_contains\": \"x\", \"means\": \"key_rejected\"}]", .accepted = false },
        .{ .from = "\"Gateway\"", .to = "\"ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNO\"", .accepted = false },
        .{ .from = "\"gateway\"", .to = "\"gateway-name-too-long\"", .accepted = false },
        .{ .from = "\"headers\": []", .to = "\"headers\": [{\"name\": \"x-team\", \"from\": {\"kind\": \"env\"}}]", .accepted = false },
        .{ .from = "\"assign\": []", .to = "\"assign\": [{\"models\": \"everything\", \"family\": \"responses\"}]", .accepted = false },
        .{ .from = "[{\"family\": \"responses\", \"dialect\": \"openai-responses/3\", \"web_search\": false}]", .to = "[]", .accepted = false },
        .{ .from = ", \"web_search\": false", .to = "", .accepted = false },
    };
    for (cases) |case| {
        const start = if (case.whole.len == 0) base else case.whole;
        const text = if (case.from.len == 0) start else try std.mem.replaceOwned(u8, document.arena, start, case.from, case.to);
        if (case.from.len != 0) try std.testing.expect(!std.mem.eql(u8, text, start));
        errdefer std.debug.print("connection schema witness: {s}\n", .{text});
        const parsed = try connection.parse(document.arena, text, @import("provider.zig").hostField);
        try std.testing.expectEqual(case.accepted, parsed == .ok);
        try std.testing.expectEqual(case.accepted, conforms(document.schemas, schema, try std.json.parseFromSliceLeaky(Value, document.arena, text, .{})));
    }
    try applySettingsSample(&document, pattern, try document.array(&.{try std.json.parseFromSliceLeaky(Value, document.arena, base, .{})}), true);
    inline for (comptime std.meta.tags(connection.Codec)) |dialect| {
        const family = comptime @tagName(connection.codecFamily(dialect));
        const format = "{\"family\": \"" ++ family ++ "\", \"dialect\": \"" ++ @tagName(dialect) ++ "\", \"web_search\": false}";
        const text = try std.mem.replaceOwned(u8, document.arena, base, "{\"family\": \"responses\", \"dialect\": \"openai-responses/3\", \"web_search\": false}", format);
        const accepted = connection.configurable(dialect);
        try std.testing.expectEqual(accepted, try connection.parse(document.arena, text, @import("provider.zig").hostField) == .ok);
        try std.testing.expectEqual(accepted, conforms(document.schemas, schema, try std.json.parseFromSliceLeaky(Value, document.arena, text, .{})));
    }
}

fn report(route: *const Route, index: usize, bytes: []const u8, err: anyerror) anyerror {
    std.debug.print("{s} variant {d} refused with {s}: {s}\n", .{ route.path, index, @errorName(err), bytes });
    return err;
}

fn conforms(schemas: ObjectMap, schema: Value, json: Value) bool {
    if (schema == .bool) return schema.bool;
    const rules = schema.object;
    if (rules.get("$ref")) |target| {
        const name = target.string["#/components/schemas/".len..];
        return conforms(schemas, schemas.get(name).?, json);
    }
    if (rules.get("oneOf")) |alternatives| {
        var count: usize = 0;
        for (alternatives.array.items) |alternative| if (conforms(schemas, alternative, json)) {
            count += 1;
        };
        if (count != 1) return false;
    }
    if (rules.get("anyOf")) |alternatives| {
        for (alternatives.array.items) |alternative| if (conforms(schemas, alternative, json)) return true;
        return false;
    }
    if (rules.get("const")) |expected| return equal(expected, json);
    if (rules.get("enum")) |names| {
        for (names.array.items) |name| if (equal(name, json)) return true;
        return false;
    }
    if (json == .string) if (rules.get("pattern")) |pattern| if (!matches(pattern.string, json.string)) return false;
    const type_rule = rules.get("type") orelse return true;
    if (type_rule == .array) {
        for (type_rule.array.items) |kind| if (conformsKind(schemas, rules, kind.string, json)) return true;
        return false;
    }
    return conformsKind(schemas, rules, type_rule.string, json);
}

fn conformsKind(schemas: ObjectMap, rules: ObjectMap, kind: []const u8, json: Value) bool {
    if (std.mem.eql(u8, kind, "integer")) {
        if (json != .integer and json != .number_string) return false;
        const number = numeric(json);
        if (rules.get("minimum")) |minimum| if (number < numeric(minimum)) return false;
        if (rules.get("maximum")) |maximum| if (number > numeric(maximum)) return false;
        return true;
    }
    if (std.mem.eql(u8, kind, "null")) return json == .null;
    if (std.mem.eql(u8, kind, "boolean")) return json == .bool;
    if (std.mem.eql(u8, kind, "string")) {
        if (json != .string) return false;
        if (rules.get("maxLength")) |limit| if (@as(f128, @floatFromInt(std.unicode.utf8CountCodepoints(json.string) catch return false)) > numeric(limit)) return false;
        return true;
    }
    if (std.mem.eql(u8, kind, "array")) {
        if (json != .array) return false;
        if (rules.get("maxItems")) |limit| if (@as(f128, @floatFromInt(json.array.items.len)) > numeric(limit)) return false;
        if (rules.get("minItems")) |limit| if (@as(f128, @floatFromInt(json.array.items.len)) < numeric(limit)) return false;
        if (rules.get("prefixItems")) |prefix| {
            if (json.array.items.len != prefix.array.items.len) return false;
            for (prefix.array.items, json.array.items) |item_schema, item| if (!conforms(schemas, item_schema, item)) return false;
            return true;
        }
        if (rules.get("items")) |item_schema| for (json.array.items) |item| if (!conforms(schemas, item_schema, item)) return false;
        return true;
    }
    if (std.mem.eql(u8, kind, "object")) {
        if (json != .object) return false;
        if (rules.get("maxProperties")) |limit| if (@as(f128, @floatFromInt(json.object.count())) > numeric(limit)) return false;
        if (rules.get("minProperties")) |limit| if (@as(f128, @floatFromInt(json.object.count())) < numeric(limit)) return false;
        if (rules.get("propertyNames")) |name_schema| for (json.object.keys()) |name| if (!conforms(schemas, name_schema, .{ .string = name })) return false;
        const properties = if (rules.get("properties")) |props| props.object else ObjectMap.empty;
        for (json.object.keys(), json.object.values()) |name, value| {
            const property = properties.get(name) orelse rules.get("additionalProperties") orelse continue;
            if (!conforms(schemas, property, value)) return false;
        }
        if (rules.get("required")) |required| for (required.array.items) |name| if (!json.object.contains(name.string)) return false;
        return true;
    }
    return false;
}

fn numeric(value: Value) f128 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| @floatCast(number),
        .number_string => |text| std.fmt.parseFloat(f128, text) catch unreachable,
        else => unreachable,
    };
}

fn equal(a: Value, b: Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |value| b == .bool and b.bool == value,
        .integer => |value| b == .integer and b.integer == value,
        .string => |value| b == .string and std.mem.eql(u8, b.string, value),
        else => false,
    };
}

fn matches(pattern: []const u8, text: []const u8) bool {
    if (std.mem.eql(u8, pattern, "^(0|[1-9][0-9]*)$")) {
        if (text.len == 0 or (text.len > 1 and text[0] == '0')) return false;
        for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
        return true;
    }
    if (std.mem.eql(u8, pattern, host_settings.Schema.os_bytes_pattern)) {
        if (text.len % 2 != 0) return false;
        for (text) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
        return true;
    }
    if (std.mem.eql(u8, pattern, archived_limit_pattern)) {
        if (text.len == 0 or text.len > 2 or text[0] == '0') return false;
        for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
        const rows = std.fmt.parseInt(usize, text, 10) catch unreachable;
        return rows <= session_list.max_window_rows;
    }
    if (std.mem.eql(u8, pattern, archived_cursor_pattern)) return if (session_list.parseArchivedCursor(text)) |_| true else |_| false;
    const lower_name = std.mem.startsWith(u8, pattern, "^[a-z0-9_-]{1,");
    if (lower_name or std.mem.startsWith(u8, pattern, "^[A-Za-z0-9_-]{1,")) {
        const begin = std.mem.indexOfScalar(u8, pattern, ',').? + 1;
        const end = std.mem.indexOfScalarPos(u8, pattern, begin, '}').?;
        const maximum = std.fmt.parseInt(usize, pattern[begin..end], 10) catch unreachable;
        if (text.len == 0 or text.len > maximum) return false;
        for (text) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
            if (lower_name and std.ascii.isUpper(byte)) return false;
        }
        return true;
    }
    const length = std.fmt.parseInt(usize, pattern["^[0-9a-f]{".len .. pattern.len - "}$".len], 10) catch unreachable;
    if (text.len != length) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    return true;
}

test "the Archived window limit pattern admits exactly 1 to the page bound" {
    for ([_][]const u8{ "", "0", "00", "01", "+1", "-1", " 1", "41", "99", "100", "18446744073709551615" }) |text| {
        try std.testing.expect(!matches(archived_limit_pattern, text));
    }
    var rows: usize = 1;
    var text: [2]u8 = undefined;
    while (rows <= session_list.max_window_rows) : (rows += 1) {
        const written = try std.fmt.bufPrint(&text, "{d}", .{rows});
        try std.testing.expect(matches(archived_limit_pattern, written));
    }
}

test "action read replies conform to the published schema" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var document: Document = .init(a);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ReadActionReply").?;
    var out: std.Io.Writer.Allocating = .init(a);
    const action_read = @import("action_read.zig");
    const host_reply = @import("host_reply.zig");
    const action = try a.create(action_read.Read);
    action.* = .{ .session = .{}, .action_id = 1, .status = .{ .pending = .queued } };
    try action.session.set("k7m2qx");
    for ([_]bool{ false, true }) |populated| {
        action.values.count = if (populated) 2 else 0;
        action.values.next = if (populated) 18 else 0;
        action.values.more = populated;
        if (populated) {
            action.values.items[0] = .{ .ordinal = 17, .key = .{}, .published_at = 1_700_000_000, .content = .{ .value = .{ .text = .{ .length = 3, .digest = protocol.contentDigest("雪") } } }, .start = 0, .length = 3 };
            try action.values.items[0].key.set("key");
            action.values.items[1] = .{ .ordinal = 18, .key = .{}, .published_at = 1_700_000_001, .content = .unavailable, .start = 3, .length = 0 };
            try action.values.items[1].key.set("gone");
            @memcpy(action.values.bytes[0..3], "雪");
            action.values.length = 3;
        }
        for (std.enums.values(action_read.PendingState)) |state| {
            action.status = .{ .pending = state };
            try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
            const json = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
            try std.testing.expect(conforms(schemas, schema, json));
            out.clearRetainingCapacity();
        }
        action.status = .{ .resolved = .{
            .resolution = .{ .position = 2, .code = .{}, .content = .{ .value = .{ .text = .{ .length = 0, .digest = protocol.contentDigest("") } } } },
            .window = .{ .offset = 0, .next = 0, .more = false, .text = .{} },
        } };
        try action.status.resolved.resolution.code.set("succeeded");
        try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
        const json = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
        try std.testing.expect(conforms(schemas, schema, json));
        out.clearRetainingCapacity();
        var resolution = action.status.resolved.resolution;
        for ([_]protocol.content_value.Available{ .{ .value = .{ .parts = .{ .identity = .{ .length = 0, .digest = protocol.contentDigest("") }, .owner = .{ .action = 1 } } } }, .unavailable }) |content| {
            resolution.content = content;
            action.status = .{ .resolved_without_window = resolution };
            try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
            const unwindowed_json = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
            try std.testing.expect(conforms(schemas, schema, unwindowed_json));
            out.clearRetainingCapacity();
        }
    }
}

fn publishedReplyExamples() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const Case = struct {
        fn check(all: ObjectMap, name: []const u8, text: []const u8, a: std.mem.Allocator) !void {
            const json = try std.json.parseFromSliceLeaky(Value, a, text, .{});
            if (!conforms(all, all.get(name).?, json)) {
                std.debug.print("{s} does not conform: {s}\n", .{ name, text });
                return error.Nonconforming;
            }
        }
        schemas: ObjectMap,
        allocator: std.mem.Allocator,

        pub fn report(self: @This(), bytes: []const u8) !void {
            try check(self.schemas, "InspectSessionReply", bytes, self.allocator);
        }
    };
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);

    const reply = @import("command_reply.zig");
    const host_reply = @import("host_reply.zig");
    const renderRetry = host_reply.renderMutationReply(.session_retry);
    for ([_]struct { reply: reply.SessionRetryReply, schema: []const u8 }{
        .{ .reply = .{ .accepted = .{ .replayed = false, .retry_offer = std.math.maxInt(u64) } }, .schema = "SessionRetryReply" },
        .{ .reply = .{ .rejected = .{ .replayed = false, .code = .retry_unavailable } }, .schema = "SessionRetryReply" },
        .{ .reply = .conflict, .schema = "SessionRetryConflictReply" },
    }) |retry| {
        try renderRetry(.{ .writer = &out.writer }, "k7m2qx", retry.reply);
        try Case.check(schemas, retry.schema, out.written(), a);
        out.clearRetainingCapacity();
    }
    const action_read = @import("action_read.zig");
    const action = try a.create(action_read.Read);
    action.* = .{ .session = .{}, .action_id = 1, .status = .{ .pending = .queued } };
    try action.session.set("k7m2qx");
    for (std.enums.values(action_read.PendingState)) |state| {
        action.status = .{ .pending = state };
        try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
        try Case.check(schemas, "ReadActionReply", out.written(), a);
        out.clearRetainingCapacity();
    }
    const empty: protocol.content_value.Reference = .{ .length = 0, .digest = protocol.contentDigest("") };
    var resolution: action_read.Resolution = .{ .position = 2, .code = .{}, .content = .{ .value = .{ .text = empty } } };
    try resolution.code.set("succeeded");
    action.status = .{ .resolved = .{ .resolution = resolution, .window = .{ .offset = 0, .next = 0, .more = false, .text = .{} } } };
    try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
    try Case.check(schemas, "ReadActionReply", out.written(), a);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"content\":{\"type\":\"text\",\"bytes\":\"0\",") != null);
    out.clearRetainingCapacity();
    resolution.content = .{ .value = .{ .parts = .{ .identity = empty, .owner = .{ .action = 1 } } } };
    action.status = .{ .resolved_without_window = resolution };
    try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
    try Case.check(schemas, "ReadActionReply", out.written(), a);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"owner\":{\"action\":\"1\"}") != null);
    out.clearRetainingCapacity();
    resolution.content = .unavailable;
    action.status = .{ .resolved_without_window = resolution };
    try host_reply.renderActionRead(.{ .writer = &out.writer }, action);
    try Case.check(schemas, "ReadActionReply", out.written(), a);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"content\":{\"type\":\"unavailable\"},\"window\":null") != null);
    out.clearRetainingCapacity();
    var configured: reply.ConfigureReply = .{ .rejected = .{ .replayed = false, .code = .mcp_server_unavailable } };
    var host_tool_set = @import("tools.zig").built_in_tool_set;
    host_tool_set.configured_servers = &.{"notes"};
    configured.rejected.message = host_tool_set.missingTool("lookup");
    try host_reply.renderConfigureReply(.{ .writer = &out.writer }, "", configured);
    try Case.check(schemas, "ConfigureReply", out.written(), a);
    out.clearRetainingCapacity();
    var message_session: @FieldType(reply.AcceptedMessage, "session") = .{};
    try message_session.set("k7m2qx");
    const message_content: reply.ContentReference = .{ .length = 4, .digest = protocol.contentDigest("task") };
    for ([_]@import("input_parts.zig").Form{ .bytes, .parts }) |form| {
        const content: protocol.content_value.Value = switch (form) {
            .bytes => .{ .text = message_content },
            .parts => .{ .parts = .{ .identity = message_content, .owner = .{ .message = 1 } } },
        };
        for ([_]reply.MessageReply{
            .{ .accepted = .{ .replayed = false, .session = message_session, .admission_id = 1, .content = content } },
            .{ .rejected = .{ .form = form, .replayed = false, .code = .mcp_server_unavailable, .message = configured.rejected.message, .content = message_content } },
        }) |message| {
            try host_reply.renderMessageReply(.{ .writer = &out.writer }, message_session.slice(), message);
            try Case.check(schemas, "MessageReply", out.written(), a);
            var wire = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
            const input = &wire.object.getPtr("input").?.object;
            if (message == .accepted and form == .parts) {
                const owner = &input.getPtr("owner").?.object;
                const admission = owner.fetchOrderedRemove("message").?.value;
                try std.testing.expect(!conforms(schemas, schemas.get("MessageReply").?, wire));
                try owner.put(a, "action", admission);
                try std.testing.expect(!conforms(schemas, schemas.get("MessageReply").?, wire));
            } else {
                const owner = try std.json.parseFromSliceLeaky(Value, a, "{\"message\":\"1\"}", .{});
                try input.put(a, "owner", owner);
                try std.testing.expect(!conforms(schemas, schemas.get("MessageReply").?, wire));
            }
            out.clearRetainingCapacity();
        }
    }

    const ids = "gpt-6.1-sol\nmy\"model\n";
    try out.writer.writeAll(protocol.model_list_reply.head);
    try model_list.writeProviders(&out.writer, model_catalog.shipped, &.{
        .{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .catalog },
        .{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = ids } } },
    }, model_list.unrefused);
    try out.writer.writeAll(protocol.model_list_reply.suffix(.validated));
    try Case.check(schemas, "ModelListReply", out.written(), a);

    out.clearRetainingCapacity();
    var facts: protocol.ActivityFacts = .{ .end = 9, .count = 4, .aggregates = .{ .as_of = 9 } };
    const three: protocol.content_value.Reference = .{ .length = 3, .digest = @splat(1) };
    const read_image = try protocol.ToolLine.plain("Read image");
    facts.items[0] = .{ .position = 1, .at = 7, .value = .{ .admission = .{ .admission = 1, .key = .{}, .turn = null, .state = .queued, .content = .{ .value = .{ .text = three } }, .admitted_at = 7 } } };
    facts.items[1] = .{ .position = 2, .ordinal = 1, .at = 8, .value = .{ .turn_ended = .{ .session = .{ .bytes = "k7m2qx".*, .len = 6 }, .turn = 1, .operation = 1, .ending = @fromBackingInt(@intCast(0)), .code = .{}, .content = null } } };
    facts.items[2] = .{ .position = 3, .at = 8, .value = .{ .user = .{ .admission = 2, .key = .{}, .turn = 2, .state = .applied, .content = .{ .value = .{ .parts = .{ .identity = three, .owner = .{ .message = 2 } } } }, .admitted_at = 8 } } };
    facts.items[3] = .{ .position = 4, .ordinal = 1, .at = 8, .value = .{ .tool_result = .{ .content = .{ .value = .{ .parts = .{ .identity = three, .owner = .{ .action = std.math.maxInt(i64) } } } }, .presentation = .{ .line = read_image, .code = .succeeded, .sign = .finished, .publication_position = 4 }, .call = 1, .input = .unavailable } } };
    facts.work.work.state = .{ .failed = .{ .since = 3, .code = .{}, .resets_at = 4 } };
    facts.work.work.turn = std.math.maxInt(i64);
    facts.work.work.operation = 1;
    facts.work.work.actions.retry_offer = facts.work.work.turn;
    try activity_reply.writePage(&out.writer, &facts);
    try Case.check(schemas, "ActivityPageReply", out.written(), a);
    for ([_][]const u8{ "{\"type\":\"text\",\"bytes\":\"3\",", "\"owner\":{\"message\":\"2\"}}", "\"owner\":{\"action\":\"9223372036854775807\"}}" }) |member| {
        try std.testing.expect(std.mem.indexOf(u8, out.written(), member) != null);
    }
    var values: protocol.ActivityFacts = .{ .end = 9, .count = 3, .aggregates = .{ .as_of = 9 }, .work = .{ .work = .{ .state = .{ .idle = .{ .since = 1 } } }, .revision = 1 } };
    values.items[0] = facts.items[0];
    values.items[1] = facts.items[2];
    values.items[2] = facts.items[3];
    var encoded: std.Io.Writer.Allocating = .init(a);
    try activity_reply.writePage(&encoded.writer, &values);
    const decoded = try protocol_reply.ActivityPage.parse(encoded.written(), .{});
    for (values.items[0..3], decoded.facts.items[0..3]) |want, got| try std.testing.expectEqualDeep(want.value, got.value);

    out.clearRetainingCapacity();
    const row: protocol.SessionRow = .{ .tools = try .of(&.{}), .label = .{} };
    try protocol.writeShape(&out.writer, protocol.session_list_reply.head, .{});
    try row.writeJson(&out.writer);
    try protocol.writeShape(&out.writer, protocol.session_list_reply.last_tail, .{ protocol.LeftOutJson{ .references = &.{"aaaaaa".*} }, protocol.ListDelta.full, "x" });
    try Case.check(schemas, "ListSessionsReply", out.written(), a);

    const parts_reply = protocol.public_parts_reply;
    for ([_]protocol.content_value.Owner{ .{ .message = 1 }, .{ .action = std.math.maxInt(i64) } }) |owner| {
        out.clearRetainingCapacity();
        try protocol.writeShape(&out.writer, parts_reply.head, .{ "k7m2qx", protocol.ContentValueJson{ .value = .{ .parts = .{ .identity = .{ .length = 99, .digest = @splat(2) }, .owner = owner } } } });
        try protocol.writeShape(&out.writer, parts_reply.text, .{ @as(u64, 0), @as(u64, 0), @as([32]u8, @splat(3)) });
        try out.writer.writeAll(",");
        try protocol.writeShape(&out.writer, parts_reply.image, .{ @as(u64, 1), "image/png", @as(u64, 1), @as(u64, 1), @as(?[]const u8, "cat \"雪\".png"), @as(u64, 67), @as([32]u8, @splat(4)) });
        try out.writer.writeAll(",");
        try protocol.writeShape(&out.writer, parts_reply.image, .{ @as(u64, 2), "image/jpeg", @as(u64, std.math.maxInt(u32)), @as(u64, 2), @as(?[]const u8, null), @as(u64, 5), @as([32]u8, @splat(5)) });
        try protocol.writeShape(&out.writer, parts_reply.tail, .{});
        try Case.check(schemas, "PublicPartsReply", out.written(), a);
    }
    const unknown = try std.mem.replaceOwned(u8, a, out.written(), "\"type\":\"text\"", "\"type\":\"audio\"");
    try std.testing.expect(!conforms(schemas, schemas.get("PublicPartsReply").?, try std.json.parseFromSliceLeaky(Value, a, unknown, .{})));

    try store.checkSessionReportsForTesting(Case{ .schemas = schemas, .allocator = a });
}

test "only replayed creation replies can carry a historical workspace" {
    const reply = @import("command_reply.zig");
    const host_reply = @import("host_reply.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    _ = try document.build();
    var session: @FieldType(reply.AcceptedMessage, "session") = .{};
    try session.set("k7m2qx");
    var config: reply.CreationConfiguration = .{
        .connection = @import("connection.zig").Name.parse("codex").?,
        .model = .{},
        .reasoning_effort = null,
        .tools = .{},
        .loaded_tools = .{},
        .permission_mode = .ask,
        .compaction_trigger = null,
    };
    try config.model.set("m");
    const input: protocol.content_value.Value = .{ .text = .{ .length = 1, .digest = protocol.contentDigest("a") } };
    for ([_]bool{ false, true }) |historical| {
        if (historical) {
            config.workspace = .{};
            try config.workspace.?.set("/old");
        }
        for ([_]protocol.CommandKind{ .configure, .message }) |kind| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            const response = protocol.JsonOut{ .writer = &out.writer };
            switch (kind) {
                .configure => try host_reply.renderConfigureReply(response, "", .{ .accepted = .{ .replayed = historical, .session = session, .revision = 1, .created = true, .configuration = &config } }),
                .message => try host_reply.renderMessageReply(response, "", .{ .accepted = .{ .replayed = historical, .session = session, .admission_id = 1, .configuration = &config, .content = input } }),
                else => unreachable,
            }
            const schema = document.schemas.get(if (kind == .configure) "ConfigureReply" else "MessageReply").?;
            var json = try std.json.parseFromSliceLeaky(Value, allocator, out.written(), .{});
            const answer = &json.object.getPtr("answer").?.object;
            try std.testing.expectEqual(historical, answer.get("configuration").?.object.contains("workspace"));
            try std.testing.expect(conforms(document.schemas, schema, json));
            try answer.put(allocator, "replayed", .{ .bool = !historical });
            try std.testing.expectEqual(!historical, conforms(document.schemas, schema, json));
        }
    }
}

test "Host information has one schema with an omittable bounded diagnostic" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    const schema = document.schemas.get("HostInfoReply").?;
    try std.testing.expect(!schema.object.contains("anyOf"));
    try std.testing.expectEqualStrings("object", schema.object.get("type").?.string);
    const properties = schema.object.get("properties").?.object;
    const capabilities = properties.get("capabilities").?.object.get("properties").?.object;
    try std.testing.expect(capabilities.contains("connections"));
    try std.testing.expect(!capabilities.contains("bash"));
    const diagnostic = properties.get("innodb_doublewrite").?.object;
    try std.testing.expectEqualStrings("string", diagnostic.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 32), diagnostic.get("maxLength").?.integer);
    try std.testing.expectEqual(@as(i64, protocol.max_store_bytes), properties.get("store").?.object.get("maxLength").?.integer);
    const digest_schema = properties.get("settings_digest").?.object;
    try std.testing.expectEqualStrings("string", digest_schema.get("type").?.string);
    try std.testing.expectEqualStrings("^[0-9a-f]{64}$", digest_schema.get("pattern").?.string);
    for (schema.object.get("required").?.array.items) |required|
        try std.testing.expect(!std.mem.eql(u8, "innodb_doublewrite", required.string) and !std.mem.eql(u8, "settings_digest", required.string));

    const host_reply = @import("host_reply.zig");
    const stores = [_][]const u8{ "/sqlite", "0123456789abcdef0123456789abcdef", &@as([protocol.max_store_bytes]u8, @splat('s')) };
    for (stores) |selector| {
        for ([_]?[]const u8{ null, "OFF", &@as([32]u8, @splat(1)) }) |doublewrite| {
            var response: protocol.ResponseBuffer = .{};
            try response.render(host_reply.renderHostInfo, .{host_reply.HostInfo{
                .store = selector,
                .instance = @splat(1),
                .active_capacity = 2,
                .intake_capacity = 100,
                .descriptor_soft_limit = 1024,
                .started_at = 1792918800,
                .custody_occupied = 0,
                .paused = false,
                .connections = &.{},
                .doublewrite = doublewrite,
                .settings_digest = null,
            }});
            var json = try std.json.parseFromSliceLeaky(Value, arena.allocator(), response.slice(), .{});
            try std.testing.expect(conforms(document.schemas, schema, json));
            try std.testing.expectEqual(doublewrite != null, json.object.contains("innodb_doublewrite"));
            try json.object.put(arena.allocator(), "innodb_doublewrite", .null);
            try std.testing.expect(!conforms(document.schemas, schema, json));
            try json.object.put(arena.allocator(), "innodb_doublewrite", .{ .string = &@as([33]u8, @splat('x')) });
            try std.testing.expect(!conforms(document.schemas, schema, json));
        }
    }
    var digested: protocol.ResponseBuffer = .{};
    try digested.render(host_reply.renderHostInfo, .{host_reply.HostInfo{
        .store = "/sqlite",
        .instance = @splat(1),
        .active_capacity = 2,
        .intake_capacity = 100,
        .descriptor_soft_limit = 1024,
        .started_at = 1792918800,
        .custody_occupied = 0,
        .paused = false,
        .connections = &.{},
        .doublewrite = null,
        .settings_digest = @splat(0xaa),
    }});
    var digested_json = try std.json.parseFromSliceLeaky(Value, arena.allocator(), digested.slice(), .{});
    try std.testing.expect(conforms(document.schemas, schema, digested_json));
    try std.testing.expect(digested_json.object.contains("settings_digest"));
    try digested_json.object.put(arena.allocator(), "settings_digest", .null);
    try std.testing.expect(!conforms(document.schemas, schema, digested_json));
}

test "work state schema and reader require exactly the fields of each variant" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const schema = try document.typeSchema(protocol.WorkStateJson);
    const states = try std.json.parseFromSliceLeaky(Value, allocator,
        \\[
        \\  {"kind":"idle","since":"1"},
        \\  {"kind":"pending","since":"2"},
        \\  {"kind":"working","since":"3"},
        \\  {"kind":"approval","since":"4"},
        \\  {"kind":"stopping","since":"5"},
        \\  {"kind":"finished","since":"6"},
        \\  {"kind":"working","since":"7","compaction":true},
        \\  {"kind":"retrying","since":"8","due_at_ms":"9000","cause":"busy","attempt":"1"},
        \\  {"kind":"tool","since":"9","description":null,"running":"1","approvals":"0"},
        \\  {"kind":"tool","since":"9","call":"0","description":"Build","running":"2","approvals":"1"},
        \\  {"kind":"failed","since":"10","code":"busy","resets_at":null},
        \\  {"kind":"failed","since":"11","code":"provider_quota","resets_at":"12"},
        \\  {"kind":"stopped","since":"13","cause":"stop"}
        \\]
    , .{});
    var fields: ObjectMap = .empty;
    for (states.array.items) |state| {
        const text = try std.json.Stringify.valueAlloc(allocator, state, .{});
        errdefer std.debug.print("work state: {s}\n", .{text});
        try std.testing.expect(conforms(document.schemas, schema, state));
        const read = try std.json.parseFromSliceLeaky(protocol_reply.JsonWorkState, allocator, text, .{});
        try std.testing.expectEqualStrings(text, try std.json.Stringify.valueAlloc(allocator, read, .{}));
        for (state.object.keys(), state.object.values()) |name, value| try fields.put(allocator, name, value);
    }
    for ([_][]const u8{ "retrying", "tool", "failed", "stopped" }) |kind| {
        const bare = try document.object(.{ .kind = Value{ .string = kind }, .since = Value{ .string = "1" } });
        try rejectWorkState(&document, schema, bare);
    }
    for (states.array.items) |state| {
        const kind = state.object.get("kind").?.string;
        for (fields.keys(), fields.values()) |name, value| {
            const optional = (std.mem.eql(u8, kind, "working") and std.mem.eql(u8, name, "compaction")) or
                (std.mem.eql(u8, kind, "tool") and std.mem.eql(u8, name, "call"));
            var changed: Value = .{ .object = try state.object.clone(allocator) };
            if (!optional) {
                if (!changed.object.orderedRemove(name)) try changed.object.put(allocator, name, value);
                try rejectWorkState(&document, schema, changed);
            }
            if (state.object.contains(name) and (std.mem.eql(u8, name, "description") or std.mem.eql(u8, name, "resets_at"))) continue;
            try changed.object.put(allocator, name, .null);
            try rejectWorkState(&document, schema, changed);
        }
    }
}

fn rejectWorkState(document: *Document, schema: Value, state: Value) !void {
    const text = try std.json.Stringify.valueAlloc(document.arena, state, .{});
    errdefer std.debug.print("unexpected work state: {s}\n", .{text});
    try std.testing.expect(std.meta.isError(std.json.parseFromSliceLeaky(protocol_reply.JsonWorkState, document.arena, text, .{})));
    try std.testing.expect(!conforms(document.schemas, schema, state));
}

test "Command observation schema and decoder require the payload for each outcome" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    _ = try document.build();
    const schema = document.schemas.get("ObserveCommandReply").?;
    const examples = protocol_reply.testing_observations;
    inline for (examples.cases) |case| {
        const head = examples.prefix ++ "\"kind\":\"" ++ case[0] ++ "\",\"status\":";
        try checkObservation(&document, schema, head ++ "\"accepted\"" ++ case[1] ++ "}}", true);
        try checkObservation(&document, schema, head ++ "\"rejected\",\"code\":\"unknown_session\"" ++ case[2] ++ "}}", true);
        try checkObservation(&document, schema, head ++ "\"accepted\"}}", false);
        try checkObservation(&document, schema, head ++ "\"rejected\"" ++ case[2] ++ "}}", false);
        if (case[2].len != 0) try checkObservation(&document, schema, head ++ "\"rejected\",\"code\":\"unknown_session\"}}", false);
        try checkObservation(&document, schema, head ++ "\"absent\"}}", false);
    }
    const pin = examples.prefix ++ "\"kind\":\"session_pin\",\"status\":";
    inline for (.{ "7", "null", "\"false\"" }) |value| {
        try checkObservation(&document, schema, pin ++ "\"accepted\",\"pinned\":" ++ value ++ "}}", false);
    }
    try checkObservation(&document, schema, pin ++ "\"rejected\",\"code\":\"unknown_session\",\"pinned\":false}}", false);
    try checkObservation(&document, schema, pin ++ "\"accepted\",\"code\":\"skills_reloaded\",\"pinned\":false}}", false);
    try checkObservation(&document, schema, examples.prefix ++ "\"kind\":\"action_stop\",\"status\":\"accepted\",\"action_target\":{\"action\":\"29\"}}}", false);
    const reload = examples.prefix ++ "\"kind\":\"configure\",\"status\":\"accepted\",\"code\":\"skills_reloaded\",\"revision\":\"3\",\"created\":";
    try checkObservation(&document, schema, reload ++ "false}}", true);
    try checkObservation(&document, schema, reload ++ "true}}", false);
}

fn checkObservation(document: *Document, schema: Value, text: []const u8, valid: bool) !void {
    errdefer std.debug.print("command observation: {s}\n", .{text});
    const parsed = protocol_reply.CommandObservation.parse(.{ .status = 200, .body = text }, "k");
    if (valid) {
        _ = try parsed;
    } else try std.testing.expectError(error.InvalidObservation, parsed);
    const json = try std.json.parseFromSliceLeaky(Value, document.arena, text, .{});
    try std.testing.expectEqual(valid, conforms(document.schemas, schema, json));
}

test "Message observation schema requires Host state and bounds recovery" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ObserveCommandReply").?;
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\",\"delta\":\"full\",\"since\":null,\"observation\":{";
    const head = prefix ++ "\"status\":\"accepted\",\"kind\":\"message\",\"target\":\"k7m2qx\",";
    const input = "\"input\":{\"type\":\"text\",\"bytes\":\"1\",\"sha256\":\"" ++ "0000000000000000000000000000000000000000000000000000000000000000" ++ "\"},\"queue\":{\"admission\":\"1\",\"admitted_at\":\"2\"}";
    const binding = ",\"binding\":{\"turn\":\"3\",\"operation\":\"4\",\"attempt\":\"1\"}";
    const recovery = ",\"recovery\":{\"unknown_outcomes\":[{\"action\":\"5\",\"operation\":\"4\",\"call\":\"0\",\"description\":null,\"at\":\"6\"}],\"more\":false}";
    const cases = .{
        prefix ++ "\"status\":\"rejected\",\"kind\":\"message\",\"target\":\"k7m2qx\",\"code\":\"unknown_session\",\"state\":\"rejected\"}}",
        head ++ "\"state\":\"queued\"," ++ input ++ ",\"work\":{\"state\":{\"kind\":\"pending\",\"since\":\"2\"},\"first_action\":null,\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null,\"retry_offer\":null}}}}",
        head ++ "\"state\":\"waiting_for_permission\"," ++ input ++ ",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"2\"},\"first_action\":\"5\",\"actions\":{\"stop\":true,\"interrupt\":null,\"decide\":\"5\",\"retry_offer\":null}}}}",
        head ++ "\"state\":\"processing\"," ++ input ++ binding ++ ",\"work\":{\"state\":{\"kind\":\"working\",\"since\":\"2\"},\"first_action\":null,\"actions\":{\"stop\":true,\"interrupt\":null,\"decide\":null,\"retry_offer\":null}}" ++ recovery ++ "}}",
        head ++ "\"state\":\"completed\"," ++ input ++ binding ++ ",\"result\":{\"status\":\"completed\",\"text\":{\"type\":\"text\",\"bytes\":\"0\",\"sha256\":\"" ++ "0000000000000000000000000000000000000000000000000000000000000000" ++ "\"}}" ++ recovery ++ "}}",
        head ++ "\"state\":\"failed\"," ++ input ++ binding ++ ",\"result\":{\"status\":\"failed\",\"code\":\"failed\"}" ++ recovery ++ "}}",
        head ++ "\"state\":\"cancelled\"," ++ input ++ binding ++ ",\"result\":{\"status\":\"cancelled\",\"code\":\"cancelled\"}" ++ recovery ++ "}}",
    };
    inline for (cases) |text| {
        const value = try std.json.parseFromSliceLeaky(Value, allocator, text, .{});
        try std.testing.expect(conforms(schemas, schema, value));
    }
    const deleted = head ++ "\"state\":\"completed\",\"input\":{\"type\":\"unavailable\"},\"queue\":{\"admission\":\"1\",\"admitted_at\":\"2\"}" ++ binding ++ ",\"result\":{\"status\":\"completed\",\"text\":{\"type\":\"unavailable\"}}}}";
    try std.testing.expect(conforms(schemas, schema, try std.json.parseFromSliceLeaky(Value, allocator, deleted, .{})));
    var parts_answer = try std.json.parseFromSliceLeaky(Value, allocator, cases[4], .{});
    const answer = &parts_answer.object.getPtr("observation").?.object.getPtr("result").?.object.getPtr("text").?.object;
    try answer.put(allocator, "type", .{ .string = "parts" });
    try answer.put(allocator, "owner", try std.json.parseFromSliceLeaky(Value, allocator, "{\"message\":\"1\"}", .{}));
    try std.testing.expect(!conforms(schemas, schema, parts_answer));
    var queued = try std.json.parseFromSliceLeaky(Value, allocator, cases[1], .{});
    const queued_facts = &queued.object.getPtr("observation").?.object;
    const queued_input = &queued_facts.getPtr("input").?.object;
    try queued_input.put(allocator, "type", .{ .string = "parts" });
    try std.testing.expect(!conforms(schemas, schema, queued));
    try queued_input.put(allocator, "owner", try std.json.parseFromSliceLeaky(Value, allocator, "{\"action\":\"1\"}", .{}));
    try std.testing.expect(!conforms(schemas, schema, queued));
    try queued_input.put(allocator, "owner", try std.json.parseFromSliceLeaky(Value, allocator, "{\"message\":\"1\"}", .{}));
    try std.testing.expect(conforms(schemas, schema, queued));
    var rejected = try std.json.parseFromSliceLeaky(Value, allocator, cases[0], .{});
    try rejected.object.getPtr("observation").?.object.put(allocator, "input", queued_facts.get("input").?);
    try std.testing.expect(!conforms(schemas, schema, rejected));
    try queued_facts.put(allocator, "status", .{ .string = "rejected" });
    try std.testing.expect(!conforms(schemas, schema, queued));

    for ([_][]const u8{"actions"}) |name| {
        var missing = try std.json.parseFromSliceLeaky(Value, allocator, cases[1], .{});
        const work = &missing.object.getPtr("observation").?.object.getPtr("work").?.object;
        _ = work.orderedRemove(name);
        try std.testing.expect(!conforms(schemas, schema, missing));
    }
    const missing_state = try std.json.parseFromSliceLeaky(Value, allocator, prefix ++ "\"status\":\"rejected\",\"kind\":\"message\",\"target\":\"k7m2qx\"}}", .{});
    try std.testing.expect(!conforms(schemas, schema, missing_state));

    const calls: [protocol.message_recovery_limit]protocol.MessageUnknownOutcome = @splat(.{ .action_id = 1, .operation_id = 2, .call = 0, .at = 3 });
    var out: std.Io.Writer.Allocating = .init(allocator);
    try (protocol.MessageRecoveryJson{ .calls = &calls, .more = true }).writeJson(&out.writer);
    var value = try std.json.parseFromSliceLeaky(Value, allocator, out.written(), .{});
    const recovery_schema = schemas.get("MessageRecoveryJson").?;
    try std.testing.expect(conforms(schemas, recovery_schema, value));
    const outcomes = &value.object.getPtr("unknown_outcomes").?.array;
    try outcomes.append(outcomes.items[0]);
    try std.testing.expect(!conforms(schemas, recovery_schema, value));
}

fn publishedResponseRoutes() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    const built = try document.build();
    const paths = built.object.get("paths").?.object;
    try std.testing.expect(!paths.contains("/v1/skill-suggestions"));
    const parameters = built.object.get("components").?.object.get("parameters").?.object;
    try std.testing.expect(!parameters.contains("EnvironmentBytes"));
    const message = paths.get("/v1/message").?.object.get("post").?.object.get("parameters").?.array;
    try std.testing.expectEqual(@as(usize, 2), message.items.len);
    const mutations = [_]protocol.CommandKind{ .configure, .message, .session_stop, .session_retry, .session_archive, .session_pin, .model_interruption, .permission_decision, .action_background, .action_stop };
    for (mutations) |kind| {
        const responses = paths.get(kind.route()).?.object.get("post").?.object.get("responses").?.object;
        try std.testing.expect(responses.contains("409"));
        try std.testing.expect(responses.get("200").?.object.get("content").?.object.contains("application/json"));
    }
    const media = [_]struct { path: []const u8, type: []const u8 }{
        .{ .path = "/v1/read-result", .type = "text/plain" },
        .{ .path = "/v1/read-action-call-id", .type = "text/plain" },
        .{ .path = "/v1/read-action-arguments", .type = "text/plain" },
        .{ .path = "/v1/activity-content", .type = "application/octet-stream" },
        .{ .path = "/v1/inspect-session", .type = "application/json" },
        .{ .path = "/v1/inspect-session", .type = "application/octet-stream" },
    };
    for (media) |each| {
        const responses = paths.get(each.path).?.object.get("post").?.object.get("responses").?.object;
        try std.testing.expect(responses.get("200").?.object.get("content").?.object.contains(each.type));
    }
    for ([_]struct { path: []const u8, required: ?bool }{
        .{ .path = "/v1/public-part-content", .required = true },
        .{ .path = "/v1/activity-content", .required = false },
        .{ .path = "/v1/inspect-session", .required = null },
    }) |case| {
        const response = paths.get(case.path).?.object.get("post").?.object.get("responses").?.object.get("200").?.object;
        const headers = response.get("headers");
        for ([_][]const u8{ "X-Rui-Content-Bytes", "X-Rui-Next-Offset" }) |name| {
            const header = if (headers) |fields| fields.object.get(name) else null;
            try std.testing.expectEqual(case.required != null, header != null);
            if (header) |value| {
                try std.testing.expectEqual(case.required.?, value.object.get("required").?.bool);
                try std.testing.expectEqualStrings("#/components/schemas/Decimal", value.object.get("schema").?.object.get("$ref").?.string);
            }
        }
    }
    const stop = paths.get("/v1/control/host-stop").?.object.get("post").?.object.get("parameters").?.array;
    var required = false;
    for (stop.items) |parameter| {
        if (std.mem.endsWith(u8, parameter.object.get("$ref").?.string, "/HostInstanceRequired")) required = true;
    }
    try std.testing.expect(required);
}

const ActivitySearchItem = struct {
    pub const openapi_shape = activity_reply.SearchMatchJson.head ++ .{ ListOf(activity_reply.SearchHitJson), "]}" };
};

test "Configure choice Host replies conform and decode with their request binding" {
    const host = @import("host_reply.zig");
    const client = @import("protocol_reply.zig");
    const reply = @import("command_reply.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const session = try protocol.Bounded(protocol.max_session_bytes).from("k7m2qx");
    const Choice = @import("chat_choice.zig").Choice;
    const Check = struct {
        fn choice(expected: Choice, decoded: Choice) !void {
            try std.testing.expectEqualStrings(expected.connection.slice(), decoded.connection.slice());
            try std.testing.expectEqualStrings(expected.model.slice(), decoded.model.slice());
            try std.testing.expectEqual(expected.effort, decoded.effort);
        }
    };
    var choice: Choice = .{
        .connection = @import("connection.zig").Name.parse("marlin-2").?,
        .model = try .from("model/\"quoted\"-superseded"),
    };
    try choice.model.set("model/\"quoted\"");
    var out: std.Io.Writer.Allocating = .init(allocator);
    for ([_]?protocol.ReasoningEffort{ null, .high }) |effort| {
        choice.effort = effort;
        try host.renderConfigureReply(.{ .writer = &out.writer }, session.slice(), .{ .accepted = .{
            .replayed = effort != null,
            .session = session,
            .revision = 37,
            .choice = choice,
        } });
        const mutation: client.CommandReply = .{ .status = 200, .body = out.written() };
        const direct = try client.decodeMutationReply(mutation, session.slice(), .configure).answer;
        try std.testing.expectEqual(effort != null, direct.replayed);
        try std.testing.expectEqual(@as(u64, 37), direct.result.accepted.configure.revision);
        try Check.choice(choice, direct.result.accepted.configure.choice.?);
        try std.testing.expectError(error.RequestBindingMismatch, client.decodeMutationReply(mutation, "09azvw", .configure).answer);
        try std.testing.expectError(error.RequestBindingMismatch, client.decodeMutationReply(mutation, "", .configure).answer);
        const direct_json = try std.json.parseFromSliceLeaky(Value, allocator, out.written(), .{});
        try std.testing.expect(conforms(schemas, schemas.get("ConfigureReply").?, direct_json));
        out.clearRetainingCapacity();

        const observation: reply.CommandObservation = .{ .status = .accepted, .target = session, .kind = .{ .configure = .{ .revision = 37, .choice = choice } } };
        try host.renderFullCommandObservation(.{ .writer = &out.writer }, "k", &observation, "abababababababababababababababab.42.k7m2qx");
        const full: client.CommandReply = .{ .status = 200, .body = out.written() };
        const facts = (try client.ObservationReply.parse(full, "k", null)).observation.facts;
        try std.testing.expectEqualStrings(session.slice(), facts.target.?.slice());
        try std.testing.expectEqual(@as(?u64, 37), facts.revision);
        try Check.choice(choice, facts.choice.?);
        try std.testing.expectError(error.RequestBindingMismatch, client.ObservationReply.parse(full, "other", null));
        const observed_json = try std.json.parseFromSliceLeaky(Value, allocator, out.written(), .{});
        try std.testing.expect(conforms(schemas, schemas.get("ObserveCommandReply").?, observed_json));
        out.clearRetainingCapacity();
        try host.renderFullCommandObservation(.{ .writer = &out.writer }, "k", &observation, "abababababababababababababababab.42.09azvw");
        try std.testing.expectError(error.RequestBindingMismatch, client.ObservationReply.parse(.{ .status = 200, .body = out.written() }, "k", null));
        out.clearRetainingCapacity();
    }
}

test "Command observation schema requires full metadata or a token-only repeat" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ObserveCommandReply").?;
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"command_observation\",\"key\":\"k\"";
    const cases = .{
        .{ prefix ++ ",\"delta\":\"full\",\"since\":null,\"observation\":{\"status\":\"absent\"}}", true },
        .{ prefix ++ ",\"delta\":\"not_modified\",\"since\":\"abababababababababababababababab.42.k7m2qx\"}", true },
        .{ prefix ++ ",\"observation\":{\"status\":\"absent\"}}", false },
        .{ prefix ++ ",\"delta\":\"not_modified\",\"since\":null}", false },
        .{ prefix ++ ",\"delta\":\"not_modified\",\"since\":\"token\",\"observation\":{\"status\":\"absent\"}}", false },
    };
    inline for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, allocator, case[0], .{});
        try std.testing.expectEqual(case[1], conforms(schemas, schema, value));
    }
}

test "Activity schema distinguishes full pages and token-only repeats" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ActivityPageReply").?;
    const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"activity_page\"";
    const cases = .{
        .{ prefix ++ ",\"delta\":\"not_modified\",\"since\":\"abababababababababababababababab.42.k7m2qx\"}", true },
        .{ prefix ++ ",\"delta\":\"not_modified\",\"since\":null}", false },
        .{ prefix ++ ",\"delta\":\"not_modified\"}", false },
        .{ prefix ++ ",\"delta\":\"full\",\"since\":null}", false },
    };
    inline for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, allocator, case[0], .{});
        try std.testing.expectEqual(case[1], conforms(schemas, schema, value));
    }
}

test "Activity schema requires a typed origin on a Message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ActivityItem").?;
    const prefix = "{\"position\":\"7\",\"ordinal\":\"0\",\"at\":\"1\",\"value\":{\"received\":{\"admission\":\"1\",\"key\":\"k\",\"turn\":null,\"state\":\"queued\",\"admitted_at\":\"1\",\"content\":{\"type\":\"text\",\"bytes\":\"0\",\"sha256\":\"abababababababababababababababababababababababababababababababab\"}";
    const cases = .{
        .{ prefix ++ ",\"origin\":{\"peer\":{\"session\":\"absent\",\"label\":null}}}}}", true },
        .{ prefix ++ ",\"origin\":{\"person\":{}}}}}", true },
        .{ prefix ++ ",\"origin\":{\"action\":\"4\"}}}}", true },
        .{ prefix ++ ",\"origin\":{\"server_event\":{}}}}}", true },
        .{ prefix ++ "}}}", false },
        .{ prefix ++ ",\"sender\":null}}}", false },
        .{ prefix ++ ",\"origin\":null}}}", false },
        .{ prefix ++ ",\"origin\":{}}}}", false },
        .{ prefix ++ ",\"origin\":{\"person\":true}}}}", false },
        .{ prefix ++ ",\"origin\":{\"peer\":null}}}}", false },
        .{ prefix ++ ",\"origin\":{\"peer\":{\"session\":\"absent\"}}}}}", false },
        .{ prefix ++ ",\"origin\":{\"action\":4}}}}", false },
        .{ prefix ++ ",\"origin\":{\"person\":{},\"action\":\"4\"}}}}", false },
    };
    inline for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, allocator, case[0], .{});
        try std.testing.expectEqual(case[1], conforms(schemas, schema, value));
    }
}

test "catalog full report schema represents turnless catalog source facts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var document: Document = .init(arena.allocator());
    const shape = try document.shapeSchema(session_report_reply.FullJson.Conversation.json_shape);
    const json = try std.json.parseFromSliceLeaky(
        Value,
        arena.allocator(),
        "{\"ordinal\":\"1\",\"position\":\"1\",\"kind\":\"settings\",\"turn\":null,\"source_admission\":null,\"source_revision\":null,\"source_catalog_position\":\"1\",\"source_skill_position\":null,\"source_operation\":null,\"content\":{\"type\":\"text\",\"bytes\":\"12\",\"sha256\":\"" ++ @as([64]u8, @splat('0')) ++ "\"}}",
        .{},
    );
    try std.testing.expect(conforms(document.schemas, shape, json));
}

test "model_call Activity schema requires nullable metrics and final attempt description" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    const built = try document.build();
    const schemas = built.object.get("components").?.object.get("schemas").?.object;
    const schema = schemas.get("ActivityItem").?;
    const row = "{\"position\":\"4\",\"ordinal\":\"0\",\"at\":\"7\",\"value\":{\"model_call\":{\"operation\":\"3\",\"model\":\"requested\",\"served_model\":null,\"input_tokens\":null,\"output_tokens\":null,\"cached_tokens\":null,\"latency_ms\":\"0\",\"first_event_ms\":null,\"status\":\"cancelled\",\"attempts\":\"2\",\"tools\":null}}}";
    const parsed = try std.json.parseFromSliceLeaky(Value, allocator, row, .{});
    try std.testing.expect(conforms(schemas, schema, parsed));
    inline for (.{ "operation", "served_model", "input_tokens", "output_tokens", "cached_tokens", "latency_ms", "first_event_ms", "tools" }) |field| {
        var missing = try std.json.parseFromSliceLeaky(Value, allocator, row, .{});
        _ = missing.object.getPtr("value").?.object.getPtr("model_call").?.object.swapRemove(field);
        try std.testing.expect(!conforms(schemas, schema, missing));
    }
    var found = false;
    for (schema.object.get("anyOf").?.array.items) |variant_schema| {
        if (variant_schema.object.get("description")) |row_description| {
            try std.testing.expect(std.mem.indexOf(u8, row_description.string, "FINAL attempt") != null);
            try std.testing.expect(std.mem.indexOf(u8, row_description.string, "first HTTP response event") != null);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "MCP management schema requires the fields for each operation and allows redacted get replies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var document: Document = .init(allocator);
    _ = try document.build();
    const schemas = document.schemas;
    const command = schemas.get("McpManageRequest").?.object.get("properties").?.object.get("command").?;
    for ([_]struct { []const u8, bool }{
        .{ "{\"operation\":\"reload\"}", true },
        .{ "{\"operation\":\"get\"}", false },
        .{ "{\"operation\":\"sign_in\",\"name\":\"docs\"}", true },
        .{ "{\"operation\":\"add\",\"name\":\"docs\"}", false },
        .{ "{\"operation\":\"update\",\"name\":\"docs\",\"config\":{\"url\":\"https://example.org\"}}", true },
        .{ "{\"operation\":\"remove\",\"name\":\"docs\",\"config\":{}}", false },
    }) |case| try std.testing.expectEqual(case[1], conforms(schemas, command, try std.json.parseFromSliceLeaky(Value, allocator, case[0], .{})));
    const reply = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"mcp_management\",\"servers\":[" ++
        \\{"name":"docs","enabled":true,"transport":"http","status":"connected","auth":"none","tools":2,"left_out":0,"config":{"owner":true,"url":null}}]}
    ;
    try std.testing.expect(conforms(schemas, schemas.get("McpManageReply").?, try std.json.parseFromSliceLeaky(Value, allocator, reply, .{})));
}

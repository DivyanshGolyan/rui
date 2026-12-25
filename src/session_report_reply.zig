const std = @import("std");
const first_line = @import("first_line.zig");
const built_in_tool = @import("built_in_tool.zig");
const cli_value = @import("cli_value.zig");
const content_value = @import("content_value.zig");
const idempotency_key = @import("idempotency_key.zig");
const model_capability = @import("model_capability.zig");
const mutation_answer = @import("mutation_answer.zig");
const outcome_code = @import("outcome_code.zig");
const protocol = @import("protocol.zig");
const provider_name = @import("provider_name.zig");
const session_archive = @import("session_archive.zig");
const session_id = @import("session_id.zig");
const session_report = @import("session_report.zig");
const tool_name = @import("tool_name.zig");
const tool_presentation = @import("tool_presentation.zig");
const workspace_path = @import("workspace_path.zig");
const wire_version = @import("wire_version.zig").wire_version;
const H = protocol.Hole;

pub fn Reply(comptime Capture: type) type {
    return struct {
        capture: *Capture,
        execution: session_report.Execution,
        actions: u64 = 0,
        rejected_calls: u64 = 0,
        rows: Rows = .{},
        tools_json: [tool_name.max_offered_names_json_bytes]u8 = undefined,

        pub fn init(reply: *@This(), capture: *Capture, execution: session_report.Execution) void {
            reply.* = .{ .capture = capture, .execution = execution };
        }

        pub fn restartCurrent(reply: *@This()) !void {
            try reply.capture.rewind();
            reply.init(reply.capture, reply.execution);
        }

        pub fn missing(reply: *@This(), profile: cli_value.ReportProfile) !void {
            try reply.envelope(profile);
            try reply.capture.append(missing_text);
        }

        pub fn current(reply: *@This(), profile: cli_value.ReportProfile, values: *const session_report.Current) !void {
            reply.actions = values.actions;
            reply.rejected_calls = values.rejected_calls;
            try reply.envelope(profile);
            try reply.capture.append(session_text);
            try appendShape(reply.capture, CurrentJson.Settings.head, .{
                values.reference,
                values.parent,
                values.workspace,
                values.provider.slice(),
                values.model,
                values.compaction_trigger,
                values.context_estimate,
                values.output_reservation,
                values.compaction_trigger_override,
                values.output_reservation_override,
                values.reasoning_effort,
                values.reasoning_effort_override,
                values.revision,
            });
            try reply.appendTools(values.tools);
            try reply.capture.append(CurrentJson.Settings.loaded_tools);
            try reply.appendTools(values.loaded_tools);
            try reply.capture.append(CurrentJson.Settings.app_tools);
            try reply.appendTools(values.app_tools);
            try appendShape(reply.capture, CurrentJson.Settings.tail, .{
                values.permission_mode,
                available(values.instructions),
                if (values.output_schema) |content| available(content) else null,
                values.label,
                if (values.compaction_instructions) |content| available(content) else null,
                if (values.metadata) |content| available(content) else null,
                values.created_at,
            });
            try appendShape(reply.capture, after_settings, .{ values.archive_state, values.pending_messages });
            const work: protocol.SessionWork = .fromCore(values.work);
            try appendShape(reply.capture, CurrentJson.Work.head, work.args());
            if (values.latest_outcome) |outcome| {
                try appendShape(reply.capture, CurrentJson.Outcome.json_shape, outcomeArgs(outcome));
            } else try reply.capture.append("null");
            try reply.capture.append(CurrentJson.Work.tail);
            const peers: protocol.PeerFacts = .{ .from_person_at = values.peers.from_person_at };
            try appendShape(reply.capture, after_work, .{
                peers,
                if (values.first_message) |first| protocol.FirstMessage.fromCore(first) else null,
                values.selected_message,
            });
        }

        const Rows = struct {
            count: usize = 0,

            fn separate(rows: *Rows, capture: *Capture) !void {
                if (rows.count != 0) try capture.append(",");
                rows.count += 1;
            }
        };

        pub fn open(reply: *@This(), list: session_report.List) !void {
            reply.rows = .{};
            switch (list) {
                .recent_messages => try reply.capture.append("["),
                .unresolved_actions => try appendShape(reply.capture, .{ "],\"actions\":{\"count\":\"", H.decimal, "\",\"unresolved\":[" }, .{reply.actions}),
                .resolved_actions => try reply.capture.append("],\"resolved\":["),
                .rejected_calls => try appendShape(reply.capture, .{ "]},\"rejected_calls\":{\"count\":\"", H.decimal, "\",\"items\":[" }, .{reply.rejected_calls}),
                .actionable_permissions => try reply.capture.append("]},\"actionable_permissions\":["),
                .background_actions => try reply.capture.append("],\"background_actions\":["),
            }
        }

        pub fn row(reply: *@This(), values: *const session_report.Row) !void {
            try reply.rows.separate(reply.capture);
            const capture = reply.capture;
            switch (values.*) {
                .recent_messages => |recent| try appendShape(capture, CurrentJson.Recent.json_shape, .{ recent.turn, recent.message, recent.outcome }),
                .unresolved_actions => |action| {
                    try appendShape(capture, CurrentJson.Unresolved.head ++ .{H{ .json = ReportedTool }} ++ CurrentJson.Unresolved.authorization, .{
                        action.action,
                        action.parent_operation,
                        action.call_ordinal,
                        ReportedTool{ .name = action.tool },
                        action.permission_revision,
                        action.authorization,
                        available(action.call_id),
                    });
                    if (action.server) |server| try appendShape(capture, CurrentJson.Unresolved.server, .{ToolName{ .name = server }});
                    try appendShape(capture, CurrentJson.Unresolved.tail, .{ available(action.arguments), presentation(action.presentation) });
                },
                .resolved_actions => |action| try appendShape(capture, CurrentJson.Resolved.json_shape, .{
                    action.action,
                    action.parent_operation,
                    action.call_ordinal,
                    action.code,
                    action.acceptance_position,
                    available(action.result),
                    presentation(action.presentation),
                }),
                .rejected_calls => |call| try appendShape(capture, CurrentJson.Rejected.json_shape, .{
                    call.parent_operation,
                    call.call_ordinal,
                    call.code,
                    call.acceptance_position,
                    available(call.result),
                    available(call.name),
                    available(call.call_id),
                    available(call.arguments),
                    presentation(call.presentation),
                }),
                .actionable_permissions => |action| try appendShape(capture, CurrentJson.Actionable.json_shape, .{ action.action, action.permission_revision }),
                .background_actions => |action| {
                    try appendShape(capture, CurrentJson.Background.head ++ .{H{ .json = ReportedTool }}, .{ action.action, ReportedTool{ .name = action.tool } });
                    if (action.server) |server| try appendShape(capture, CurrentJson.Background.server, .{ToolName{ .name = server }});
                    try appendShape(capture, CurrentJson.Background.tail, .{
                        presentation(action.presentation),
                        action.attempted_at,
                        action.background_at,
                        action.values,
                        if (action.latest_value) |value| CurrentJson.BackgroundValue{ .ordinal = value.ordinal, .published_at = value.published_at, .text = available(value.text), .line = value.line.slice() } else null,
                    });
                },
            }
        }

        pub fn end(reply: *@This()) !void {
            try reply.capture.append("]");
        }

        pub fn fullOpen(reply: *@This(), list: session_report.FullList) !void {
            reply.rows = .{};
            try reply.capture.append(switch (list) {
                .session_revisions => ",\"full\":{\"session_revisions\":[",
                inline else => |tag| "],\"" ++ @tagName(tag) ++ "\":[",
            });
        }

        pub fn fullRow(reply: *@This(), values: *const session_report.FullRow, text: anytype) !void {
            if (values.* != .revision_contents) try reply.rows.separate(reply.capture);
            switch (values.*) {
                .revision => |*revision| try reply.writeRevision(revision),
                .revision_contents => |*contents| try writeRevisionContents(reply.capture, contents, text),
                .message => |*message| try writeMessage(reply.capture, message, text),
                .conversation => |*entry| try writeConversation(reply.capture, entry),
                .turn => |*turn| try writeTurn(reply.capture, turn),
                .operation => |*operation| try reply.writeOperation(operation, text),
                .call => |*call| try writeCall(reply.capture, call, text),
                .action => |*action| try writeAction(reply.capture, action, text),
                .decision => |*decision| try appendShape(reply.capture, FullJson.Decision.json_shape, .{ decision.command_key, decision.action, decision.decision, status(decision.accepted), decision.code }),
                .stop => |*stop| try appendShape(reply.capture, FullJson.Stop.json_shape, .{ stop.command_key, status(stop.accepted), stop.code, stop.selected_turn, stop.admission_cutoff }),
                .interruption => |*interruption| try appendShape(reply.capture, FullJson.Interruption.json_shape, .{ interruption.command_key, status(interruption.accepted), interruption.code, interruption.turn, interruption.operation }),
                .result => |*result| try writeResult(reply.capture, result, text),
            }
        }

        pub fn writeTextWindow(reply: *@This(), bytes: []const u8) !void {
            try (TextSink(*Capture){ .capture = reply.capture }).write(bytes);
        }

        pub fn fullEnd(reply: *@This()) !void {
            try reply.capture.append("]}");
        }

        fn writeRevision(reply: *@This(), revision: *const session_report.Revision) !void {
            const shape = FullJson.Revision;
            try appendShape(reply.capture, shape.head, .{
                revision.revision,
                revision.command_key,
                revision.workspace,
                revision.provider.slice(),
                revision.model,
                revision.compaction_trigger,
                revision.output_reservation,
                revision.reasoning_effort,
                revision.label,
            });
            try reply.appendTools(revision.tools);
            try reply.capture.append(shape.loaded_tools);
            try reply.appendTools(revision.loaded_tools);
            try reply.capture.append(shape.app_tools);
            try reply.appendTools(revision.app_tools);
            try appendShape(reply.capture, shape.permission_mode, .{revision.permission_mode});
        }

        fn writeOperation(reply: *@This(), operation: *const session_report.Operation, text: anytype) !void {
            const shape = FullJson.Operation;
            try appendShape(reply.capture, shape.head, .{ operation.operation, operation.turn });
            if (operation.resolution) |resolution| {
                try appendShape(reply.capture, FullJson.Resolution.head, .{resolution.code});
                try writeAvailableText(reply.capture, resolution.content, text);
                try reply.capture.append(FullJson.Resolution.tail);
            } else try reply.capture.append("null");
            try appendShape(reply.capture, shape.tail, .{ operation.interrupted_by, operation.settings_revision, operation.request_id, operation.reasoning_effort });
            try reply.appendTools(operation.offered_tools);
            try reply.capture.append("}");
        }

        pub fn tail(reply: *@This()) !void {
            const execution = reply.execution;
            try appendShape(reply.capture, shapes.tail_text ++ ExecutionJson.json_shape ++ .{"}"}, .{ execution.dispatch_fenced, execution.custody_occupied, execution.scratch_used_bytes });
        }

        fn envelope(reply: *@This(), profile: cli_value.ReportProfile) !void {
            try reply.capture.append(switch (profile) {
                .current => shapes.current_head[0],
                .full => shapes.head[0],
            });
            try reply.capture.append(@tagName(profile));
        }

        fn appendTools(reply: *@This(), names: []const []const u8) !void {
            var tools = std.Io.Writer.fixed(&reply.tools_json);
            try tool_name.writeNamesJson(&tools, names);
            try reply.capture.append(tools.buffered());
        }
    };
}

pub fn appendShape(capture: anytype, comptime shape: anytype, args: anytype) !void {
    var buffer: [256]u8 = undefined;
    var sink = capture.sink(&buffer);
    protocol.writeShape(&sink.interface, shape, args) catch return sink.failure.?;
    sink.interface.flush() catch return sink.failure.?;
}

fn writeRevisionContents(capture: anytype, contents: *const session_report.RevisionContents, text: anytype) !void {
    try capture.append(",\"instructions\":");
    try writeRevisionContent(capture, &contents.instructions, text);
    try capture.append(",\"output_schema\":");
    if (contents.output_schema) |*content| try writeRevisionContent(capture, content, text) else try capture.append("null");
    try capture.append("}");
}

inline fn writeRevisionContent(capture: anytype, content: *const session_report.RevisionContent, text: anytype) !void {
    switch (content.*) {
        .text => |value| try writeText(capture, value, text),
        .owned_by => |owned| try writeOwnedReference(capture, owned.text, owned.owner),
        .unavailable => try appendShape(capture, protocol.AvailableContentJson.unavailable_shape, .{}),
    }
}

noinline fn writeOwnedReference(capture: anytype, value: session_report.Text, owner: session_report.Owner) !void {
    try appendShape(capture, FullJson.OwnedReference.json_shape, .{ value.length, value.digest, owner.revision, owner.field });
}

fn writeText(capture: anytype, value: session_report.Text, text: anytype) !void {
    try appendShape(capture, FullJson.Inline.head, .{ value.length, value.digest });
    try text.stream(value, TextSink(@TypeOf(capture)){ .capture = capture });
    try capture.append(FullJson.Inline.tail);
}

fn writeAvailableText(capture: anytype, value: ?session_report.AvailableText, text: anytype) !void {
    switch (value orelse return capture.append("null")) {
        .text => |content| try writeText(capture, content, text),
        .unavailable => try appendShape(capture, protocol.AvailableContentJson.unavailable_shape, .{}),
    }
}

fn writeStored(capture: anytype, value: session_report.Stored, text: anytype) !void {
    switch (value) {
        .text => |content| try writeText(capture, content, text),
        .parts => |parts| try appendShape(capture, .{H{ .json = Reference }}, .{Reference{ .value = .{ .parts = parts } }}),
        .unavailable => try appendShape(capture, protocol.AvailableContentJson.unavailable_shape, .{}),
    }
}

fn TextSink(comptime Capture: type) type {
    return struct {
        capture: Capture,

        pub fn write(sink: @This(), bytes: []const u8) !void {
            var buffer: [256]u8 = undefined;
            var writer = sink.capture.sink(&buffer);
            std.json.Stringify.encodeJsonStringChars(bytes, .{}, &writer.interface) catch return writer.failure.?;
            writer.interface.flush() catch return writer.failure.?;
        }
    };
}

fn writeMessage(capture: anytype, message: *const session_report.Message, text: anytype) !void {
    const shape = FullJson.Message;
    try appendShape(capture, shape.head, .{ message.admission, message.command_key });
    try writeStored(capture, message.content, text);
    switch (message.application) {
        .applied => |applied| {
            try appendShape(capture, shape.application, .{ applied.turn, session_report.Application.applied, @as(?FullJson.Exclusion, null) });
            if (applied.outcome) |outcome| {
                try appendShape(capture, FullJson.Outcome.json_shape, outcomeArgs(outcome));
            } else try capture.append("null");
        },
        .pending => try appendShape(capture, shape.application ++ .{"null"}, .{ @as(?u64, null), session_report.Application.pending, @as(?FullJson.Exclusion, null) }),
        .excluded => |stop| try appendShape(capture, shape.application ++ .{"null"}, .{ @as(?u64, null), session_report.Application.excluded, @as(?FullJson.Exclusion, .{ .command_key = stop }) }),
    }
    try capture.append("}");
}

fn writeConversation(capture: anytype, entry: *const session_report.Conversation) !void {
    try appendShape(capture, FullJson.Conversation.json_shape, .{
        entry.ordinal,
        entry.position,
        entry.kind,
        entry.turn,
        entry.source_admission,
        entry.source_revision,
        entry.source_catalog_position,
        entry.source_skill_position,
        entry.source_operation,
        protocol.AvailableContentJson{ .value = entry.content },
    });
}

fn writeTurn(capture: anytype, turn: *const session_report.Turn) !void {
    try appendShape(capture, FullJson.Turn.head, .{ turn.turn, turn.first_admission, turn.input_cutoff, turn.operation });
    if (turn.outcome) |outcome| {
        try appendShape(capture, FullJson.Outcome.json_shape, outcomeArgs(outcome));
    } else try capture.append("null");
    try capture.append("}");
}

fn writeCall(capture: anytype, call: *const session_report.Call, text: anytype) !void {
    const shape = FullJson.Call;
    try appendShape(capture, shape.head, .{ call.operation, call.call_ordinal, call.item_ordinal, call.rejection, call.acceptance_position });
    try writeAvailableText(capture, call.name, text);
    try capture.append(shape.call_id);
    try writeAvailableText(capture, call.call_id, text);
    try capture.append(shape.arguments);
    try writeAvailableText(capture, call.arguments, text);
    try capture.append(shape.rejection_result);
    try writeAvailableText(capture, call.rejection_result, text);
    try capture.append("}");
}

fn writeAction(capture: anytype, action: *const session_report.Action, text: anytype) !void {
    const shape = FullJson.Action;
    try appendShape(capture, shape.head, .{ action.action, action.parent_operation, action.call_ordinal, action.permission_revision, action.permission, action.resolution });
    if (action.result) |result| try writeStored(capture, result, text) else try capture.append("null");
    try appendShape(capture, shape.tail, .{action.acceptance_position});
}

fn writeResult(capture: anytype, result: *const session_report.Result, text: anytype) !void {
    const shape = FullJson.Result;
    try appendShape(capture, shape.head, .{ result.operation, result.call_ordinal, result.acceptance_position });
    try writeAvailableText(capture, result.call_id, text);
    try appendShape(capture, shape.code, .{result.code});
    try writeStored(capture, result.result, text);
    try capture.append("}");
}

const Status = enum { accepted, rejected };

fn status(accepted: bool) Status {
    return if (accepted) .accepted else .rejected;
}

fn available(content: content_value.Available) protocol.AvailableContentJson {
    return .{ .value = content };
}

fn outcomeArgs(outcome: session_report.Outcome) struct { []const u8, ?protocol.AvailableContentJson } {
    return .{ outcome.code, if (outcome.content) |content| available(content) else null };
}

fn presentation(value: tool_presentation.ToolPresentation) protocol.ToolPresentationJson {
    return .{ .value = value };
}

const session_text = "\",\"session\":";
const missing_text = "\",\"session\":null,\"pending_messages\":\"0\",\"execution\":{\"status\":\"unavailable\",\"reason\":\"session_not_found\"}}";

const after_settings = .{ ",\"archive_state\":\"", H{ .tag = session_archive.State }, "\",\"pending_messages\":\"", H.decimal, "\",\"work\":" };

const after_work = .{ ",\"peers\":", H{ .json = protocol.PeerFacts }, ",\"first_message\":", H{ .optional_json = protocol.FirstMessage }, ",\"selected_message\":", H{ .optional_string = idempotency_key.max_bytes }, ",\"recent_messages\":" };

pub const shapes = struct {
    const head = .{"{\"version\":\"" ++ wire_version ++ "\",\"type\":\"session_report\",\"profile\":\""};
    const current_head = .{"{\"version\":\"" ++ wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\""};
    const facts = .{ session_text, H{ .json = CurrentJson.Settings } } ++ after_settings ++ .{H{ .json = CurrentJson.Work }} ++ after_work ++
        .{ ListOf(CurrentJson.Recent), ",\"actions\":", H{ .json = CurrentJson.Actions }, ",\"rejected_calls\":", H{ .json = CurrentJson.RejectedCalls }, ",\"actionable_permissions\":", ListOf(CurrentJson.Actionable), ",\"background_actions\":", ListOf(CurrentJson.Background) };
    const tail_text = .{",\"execution\":"};
    pub const tail = tail_text ++ .{ H{ .json = ExecutionJson }, "}" };
    pub const current = current_head ++ .{"current"} ++ facts ++ tail;
    pub const full = head ++ .{"full"} ++ facts ++ .{ ",\"full\":", H{ .json = FullJson } } ++ tail;
    pub const missing_current = current_head ++ .{"current" ++ missing_text};
    pub const missing_full = head ++ .{"full" ++ missing_text};
};

fn ListOf(comptime T: type) type {
    return struct {
        pub const openapi_list = T;
    };
}

pub const ExecutionJson = struct {
    pub const openapi_name = "domainreportExecutionJson";
    pub const json_shape = .{ "{\"status\":\"partial\",\"dispatch_fenced\":", H.boolean, ",\"custody_occupied\":\"", H.decimal, "\",\"scratch_used_bytes\":\"", H.decimal, "\",\"unavailable\":[\"structured_output\"]}" };
};

const Reference = protocol.ContentValueJson;

pub const ToolName = struct {
    name: []const u8,

    pub const openapi_tool_name = true;
    pub const max_json_bytes = tool_name.max_bytes + 2;

    pub fn writeJson(self: *const ToolName, out: *std.Io.Writer) !void {
        std.debug.assert(tool_name.valid(self.name));
        try out.writeByte('"');
        try out.writeAll(self.name);
        try out.writeByte('"');
    }
};

pub const ReportedTool = struct {
    name: ?[]const u8,

    pub const max_json_bytes = @max(ToolName.max_json_bytes, protocol.shapeBytes(protocol.AvailableContentJson.unavailable_shape));

    pub fn writeJson(self: *const ReportedTool, out: *std.Io.Writer) !void {
        const name = self.name orelse return protocol.writeShape(out, protocol.AvailableContentJson.unavailable_shape, .{});
        try (ToolName{ .name = name }).writeJson(out);
    }
};

pub const CurrentJson = struct {
    const ToolNames = struct {
        pub const openapi_tools = true;
    };
    const AppToolNames = struct {
        pub const openapi_app_tool_names = true;
    };
    pub const Settings = struct {
        pub const openapi_name = "domainreportCurrentJsonSettings";
        const head = .{
            "{\"reference\":",                     H{ .string = session_id.max_reference_bytes },
            ",\"parent\":",                        H{ .optional_string = session_id.bytes },
            ",\"workspace\":",                     H{ .string = workspace_path.max_bytes },
            ",\"connection\":\"",                  H{ .text = @import("connection.zig").max_name_bytes },
            "\",\"model\":",                       H{ .string = model_capability.max_model_bytes },
            ",\"compaction_trigger\":",            H.optional_id,
            ",\"context_estimate\":",              H.optional_id,
            ",\"output_reservation\":\"",          H.decimal,
            "\",\"compaction_trigger_override\":", H.optional_id,
            ",\"output_reservation_override\":",   H.optional_id,
            ",\"reasoning_effort\":",              H{ .optional_tag = model_capability.ReasoningEffort },
            ",\"reasoning_effort_override\":",     H{ .optional_tag = model_capability.ReasoningEffort },
            ",\"revision\":\"",                    H.decimal,
            "\",\"tools\":",
        };
        const loaded_tools = ",\"loaded_tools\":";
        const tail = .{
            ",\"permission_mode\":\"",       H{ .tag = cli_value.PermissionMode },
            "\",\"instructions\":",          H{ .json = protocol.AvailableContentJson },
            ",\"output_schema\":",           H{ .optional_json = protocol.AvailableContentJson },
            ",\"label\":",                   H{ .optional_string = tool_presentation.max_label_bytes },
            ",\"compaction_instructions\":", H{ .optional_json = protocol.AvailableContentJson },
            ",\"metadata\":",                H{ .optional_json = protocol.AvailableContentJson },
            ",\"created_at\":\"",            H.decimal,
            "\"}",
        };
        const app_tools = ",\"app_tools\":";
        pub const json_shape = head ++ .{ ToolNames, loaded_tools, ToolNames, app_tools, AppToolNames } ++ tail;
    };
    pub const Outcome = struct {
        pub const openapi_name = "domainreportCurrentJsonOutcome";
        pub const json_shape = .{ "{\"code\":", H{ .string = outcome_code.max_bytes }, ",\"content\":", H{ .optional_json = protocol.AvailableContentJson }, "}" };
    };
    pub const Work = struct {
        pub const openapi_name = "domainreportCurrentJsonWork";
        const head = .{"{"} ++ protocol.SessionWork.fields ++ .{",\"latest_outcome\":"};
        const tail = "}";
        pub const json_shape = head ++ .{ H{ .optional_json = Outcome }, tail };
    };
    pub const Recent = struct {
        pub const openapi_name = "domainreportCurrentJsonRecent";
        pub const json_shape = .{ "{\"turn\":\"", H.decimal, "\",\"message\":", H{ .string = idempotency_key.max_bytes }, ",\"outcome\":", H{ .string = outcome_code.max_bytes }, "}" };
    };
    pub const Unresolved = struct {
        pub const openapi_name = "domainreportCurrentJsonUnresolved";
        const head = .{ "{\"action\":\"", H.decimal, "\",\"parent_operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"tool\":" };
        const authorization = .{ ",\"permission_revision\":\"", H.decimal, "\",\"authorization\":\"", H{ .tag = session_report.Authorization }, "\",\"call_id\":", H{ .json = protocol.AvailableContentJson } };
        const server = .{ ",\"server\":", H{ .json = ToolName } };
        const tail = .{ ",\"arguments\":", H{ .json = protocol.AvailableContentJson }, ",\"presentation\":", H{ .json = protocol.ToolPresentationJson }, "}" };
        pub const openapi_shapes = .{
            head ++ .{ "\"", H{ .tag = built_in_tool.ReportedBuiltIn }, "\"" } ++ authorization ++ tail,
            head ++ .{H{ .json = ToolName }} ++ authorization ++ server ++ tail,
            head ++ protocol.AvailableContentJson.unavailable_shape ++ authorization ++ tail,
        };
    };
    pub const Resolved = struct {
        pub const openapi_name = "domainreportCurrentJsonResolved";
        const max_code_bytes = maxTagBytes(tool_presentation.ToolPresentation.Code);
        pub const json_shape = .{ "{\"action\":\"", H.decimal, "\",\"parent_operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"code\":", H{ .string = max_code_bytes }, ",\"acceptance_position\":\"", H.decimal, "\",\"result\":", H{ .json = protocol.AvailableContentJson }, ",\"presentation\":", H{ .json = protocol.ToolPresentationJson }, "}" };
    };
    pub const Rejected = struct {
        pub const openapi_name = "domainreportCurrentJsonRejected";
        pub const json_shape = .{ "{\"parent_operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"code\":", H{ .string = 32 }, ",\"acceptance_position\":\"", H.decimal, "\",\"result\":", H{ .json = protocol.AvailableContentJson }, ",\"name\":", H{ .json = protocol.AvailableContentJson }, ",\"call_id\":", H{ .json = protocol.AvailableContentJson }, ",\"arguments\":", H{ .json = protocol.AvailableContentJson }, ",\"presentation\":", H{ .json = protocol.ToolPresentationJson }, "}" };
    };
    pub const Actions = struct {
        pub const openapi_name = "domainreportCurrentJsonActions";
        pub const json_shape = .{ "{\"count\":\"", H.decimal, "\",\"unresolved\":", ListOf(Unresolved), ",\"resolved\":", ListOf(Resolved), "}" };
    };
    pub const RejectedCalls = struct {
        pub const openapi_name = "domainreportCurrentJsonRejectedCalls";
        pub const json_shape = .{ "{\"count\":\"", H.decimal, "\",\"items\":", ListOf(Rejected), "}" };
    };
    pub const Background = struct {
        pub const openapi_name = "domainreportCurrentJsonBackground";
        const head = .{ "{\"action\":\"", H.decimal, "\",\"tool\":" };
        const server = .{ ",\"server\":", H{ .json = ToolName } };
        const tail = .{
            ",\"presentation\":",    H{ .json = protocol.ToolPresentationJson },
            ",\"attempted_at\":",    H.optional_id,
            ",\"background_at\":\"", H.decimal,
            "\",\"values\":\"",      H.decimal,
            "\",\"latest_value\":",  H{ .optional_json = BackgroundValue },
            "}",
        };
        pub const openapi_shapes = .{
            head ++ .{ "\"", H{ .tag = built_in_tool.ReportedBuiltIn }, "\"" } ++ tail,
            head ++ .{H{ .json = ToolName }} ++ server ++ tail,
            head ++ protocol.AvailableContentJson.unavailable_shape ++ tail,
        };
    };
    pub const BackgroundValue = struct {
        ordinal: u64,
        published_at: u64,
        text: protocol.AvailableContentJson,
        line: []const u8,

        pub const openapi_name = "domainreportCurrentJsonBackgroundValue";
        pub const json_shape = .{ "{\"ordinal\":\"", H.decimal, "\",\"published_at\":\"", H.decimal, "\",\"text\":", H{ .json = protocol.AvailableContentJson }, ",\"line\":", H{ .string = first_line.max_line_bytes }, "}" };
        pub const max_json_bytes = protocol.shapeBytes(json_shape);

        pub fn writeJson(self: *const BackgroundValue, out: *std.Io.Writer) !void {
            try protocol.writeShape(out, json_shape, .{ self.ordinal, self.published_at, self.text, self.line });
        }
    };
    pub const Actionable = struct {
        pub const openapi_name = "domainreportCurrentJsonActionable";
        pub const json_shape = .{ "{\"action\":\"", H.decimal, "\",\"permission_revision\":\"", H.decimal, "\"}" };
    };
};

fn maxTagBytes(comptime T: type) usize {
    var bytes: usize = 0;
    for (std.meta.tags(T)) |tag| bytes = @max(bytes, @tagName(tag).len);
    return bytes;
}

pub const FullJson = struct {
    pub const openapi_name = "domainreport_full_shapeFull";
    pub const json_shape = .{
        "{\"session_revisions\":",    ListOf(Revision),
        ",\"messages\":",             ListOf(Message),
        ",\"conversation\":",         ListOf(Conversation),
        ",\"turns\":",                ListOf(Turn),
        ",\"model_operations\":",     ListOf(Operation),
        ",\"tool_calls\":",           ListOf(Call),
        ",\"actions\":",              ListOf(Action),
        ",\"permission_decisions\":", ListOf(Decision),
        ",\"session_stops\":",        ListOf(Stop),
        ",\"model_interruptions\":",  ListOf(Interruption),
        ",\"tool_results\":",         ListOf(Result),
        "}",
    };

    const Text = struct {
        pub const openapi_content = true;
    };
    const Tools = struct {
        pub const openapi_tools = true;
    };
    const OfferedTools = struct {
        pub const openapi_offered_tools = true;
    };
    const AppToolNames = struct {
        pub const openapi_app_tool_names = true;
    };
    pub const Inline = struct {
        pub const openapi_name = "domainreport_full_shapeFullInline";
        const head = .{ "{\"type\":\"text\",\"bytes\":\"", H.decimal, "\",\"sha256\":\"", H{ .hex = 32 }, "\",\"text\":\"" };
        const tail = "\"}";
        pub const json_shape = .{ "{\"type\":\"text\",\"bytes\":\"", H.decimal, "\",\"sha256\":\"", H{ .hex = 32 }, "\",\"text\":", Text, "}" };
    };
    pub const AvailableInline = struct {
        pub const openapi_name = "domainreport_full_shapeFullAvailableInline";
        pub const openapi_shapes = .{ Inline.json_shape, protocol.AvailableContentJson.unavailable_shape };
    };
    pub const OwnedReference = struct {
        pub const json_shape = .{ "{\"bytes\":\"", H.decimal, "\",\"sha256\":\"", H{ .hex = 32 }, "\",\"owner\":{\"revision\":\"", H.decimal, "\",\"field\":\"", H{ .tag = session_report.RevisionField }, "\"}}" };
    };
    pub const RevisionContent = struct {
        pub const openapi_name = "domainreport_full_shapeFullRevisionContent";
        pub const openapi_shapes = .{ Inline.json_shape, OwnedReference.json_shape, protocol.AvailableContentJson.unavailable_shape };
    };
    pub const Stored = struct {
        pub const openapi_name = "domainreport_full_shapeFullStored";
        pub const openapi_shapes = .{ Inline.json_shape, protocol.ContentValueJson.parts_shape, protocol.AvailableContentJson.unavailable_shape };
    };
    pub const Revision = struct {
        pub const openapi_name = "domainreport_full_shapeFullRevision";
        const head = .{
            "{\"revision\":\"",         H.decimal,
            "\",\"command_key\":",      H{ .string = idempotency_key.max_bytes },
            ",\"workspace\":",          H{ .string = workspace_path.max_bytes },
            ",\"connection\":\"",       H{ .text = @import("connection.zig").max_name_bytes },
            "\",\"model\":",            H{ .string = model_capability.max_model_bytes },
            ",\"compaction_trigger\":", H.optional_id,
            ",\"output_reservation\":", H.optional_id,
            ",\"reasoning_effort\":",   H{ .optional_tag = model_capability.ReasoningEffort },
            ",\"label\":",              H{ .optional_string = tool_presentation.max_label_bytes },
            ",\"tools\":",
        };
        const loaded_tools = ",\"loaded_tools\":";
        const app_tools = ",\"app_tools\":";
        const permission_mode = .{ ",\"permission_mode\":\"", H{ .tag = cli_value.PermissionMode }, "\"" };
        const contents = .{ ",\"instructions\":", H{ .json = RevisionContent }, ",\"output_schema\":", H{ .optional_json = RevisionContent }, "}" };
        pub const json_shape = head ++ .{ Tools, loaded_tools, Tools, app_tools, AppToolNames } ++ permission_mode ++ contents;
    };
    pub const Outcome = struct {
        pub const openapi_name = "domainreport_full_shapeFullOutcome";
        pub const json_shape = .{ "{\"code\":", H{ .string = outcome_code.max_bytes }, ",\"content\":", H{ .optional_json = protocol.AvailableContentJson }, "}" };
    };
    pub const Resolution = struct {
        pub const openapi_name = "domainreport_full_shapeFullResolution";
        const head = .{ "{\"code\":", H{ .string = outcome_code.max_bytes }, ",\"content\":" };
        const tail = "}";
        pub const json_shape = head ++ .{ H{ .optional_json = AvailableInline }, tail };
    };
    pub const Exclusion = struct {
        command_key: []const u8,

        pub const openapi_name = "domainreport_full_shapeFullExclusion";
        pub const json_shape = .{ "{\"code\":\"session_stopped\",\"command_key\":", H{ .string = idempotency_key.max_bytes }, "}" };
        pub const max_json_bytes = protocol.shapeBytes(Exclusion.json_shape);

        pub fn writeJson(self: *const Exclusion, out: *std.Io.Writer) !void {
            try protocol.writeShape(out, Exclusion.json_shape, .{self.command_key});
        }
    };
    pub const Message = struct {
        pub const openapi_name = "domainreport_full_shapeFullMessage";
        const head = .{ "{\"admission\":\"", H.decimal, "\",\"command_key\":", H{ .string = idempotency_key.max_bytes }, ",\"content\":" };
        const application = .{ ",\"turn\":", H.optional_id, ",\"application\":\"", H{ .tag = session_report.Application }, "\",\"exclusion\":", H{ .optional_json = Exclusion }, ",\"outcome\":" };
        pub const json_shape = head ++ .{H{ .json = Stored }} ++ application ++ .{ H{ .optional_json = Outcome }, "}" };
    };
    pub const Conversation = struct {
        pub const openapi_name = "domainreport_full_shapeFullConversation";
        pub const json_shape = .{ "{\"ordinal\":\"", H.decimal, "\",\"position\":\"", H.decimal, "\",\"kind\":\"", H{ .tag = session_report.EntryKind }, "\",\"turn\":", H.optional_id, ",\"source_admission\":", H.optional_id, ",\"source_revision\":", H.optional_id, ",\"source_catalog_position\":", H.optional_id, ",\"source_skill_position\":", H.optional_id, ",\"source_operation\":", H.optional_id, ",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
    };
    pub const Turn = struct {
        pub const openapi_name = "domainreport_full_shapeFullTurn";
        const head = .{ "{\"turn\":\"", H.decimal, "\",\"first_admission\":\"", H.decimal, "\",\"input_cutoff\":\"", H.decimal, "\",\"operation\":\"", H.decimal, "\",\"outcome\":" };
        pub const json_shape = head ++ .{ H{ .optional_json = Outcome }, "}" };
    };
    pub const Operation = struct {
        pub const openapi_name = "domainreport_full_shapeFullOperation";
        const head = .{ "{\"operation\":\"", H.decimal, "\",\"turn\":\"", H.decimal, "\",\"resolution\":" };
        const tail = .{ ",\"interrupted_by\":", H{ .optional_string = idempotency_key.max_bytes }, ",\"settings_revision\":\"", H.decimal, "\",\"request_id\":", H{ .optional_string = 256 }, ",\"reasoning_effort\":", H{ .optional_tag = model_capability.ReasoningEffort }, ",\"offered_tools\":" };
        pub const json_shape = head ++ .{H{ .optional_json = Resolution }} ++ tail ++ .{ OfferedTools, "}" };
    };
    pub const Call = struct {
        pub const openapi_name = "domainreport_full_shapeFullCall";
        const head = .{ "{\"operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"item_ordinal\":\"", H.decimal, "\",\"rejection\":", H{ .optional_string = 32 }, ",\"acceptance_position\":", H.optional_id, ",\"name\":" };
        const call_id = ",\"call_id\":";
        const arguments = ",\"arguments\":";
        const rejection_result = ",\"rejection_result\":";
        pub const json_shape = head ++ .{ H{ .json = AvailableInline }, call_id, H{ .json = AvailableInline }, arguments, H{ .json = AvailableInline }, rejection_result, H{ .optional_json = AvailableInline }, "}" };
    };
    pub const Action = struct {
        pub const openapi_name = "domainreport_full_shapeFullAction";
        const head = .{ "{\"action\":\"", H.decimal, "\",\"parent_operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"permission_revision\":\"", H.decimal, "\",\"permission\":\"", H{ .tag = session_report.Permission }, "\",\"resolution\":", H{ .optional_string = session_report.max_action_resolution_bytes }, ",\"result\":" };
        const tail = .{ ",\"acceptance_position\":", H.optional_id, "}" };
        pub const json_shape = head ++ .{H{ .optional_json = Stored }} ++ tail;
    };
    pub const Decision = struct {
        pub const openapi_name = "domainreport_full_shapeFullDecision";
        pub const json_shape = .{ "{\"command_key\":", H{ .string = idempotency_key.max_bytes }, ",\"action\":", H{ .string = 20 }, ",\"decision\":\"", H{ .tag = mutation_answer.PermissionDecision }, "\",\"status\":\"", H{ .tag = Status }, "\",\"code\":", H{ .string = 96 }, "}" };
    };
    pub const Stop = struct {
        pub const openapi_name = "domainreport_full_shapeFullStop";
        pub const json_shape = .{ "{\"command_key\":", H{ .string = idempotency_key.max_bytes }, ",\"status\":\"", H{ .tag = Status }, "\",\"code\":", H{ .string = 96 }, ",\"selected_turn\":", H.optional_id, ",\"admission_cutoff\":", H.optional_id, "}" };
    };
    pub const Interruption = struct {
        pub const openapi_name = "domainreport_full_shapeFullInterruption";
        pub const json_shape = .{ "{\"command_key\":", H{ .string = idempotency_key.max_bytes }, ",\"status\":\"", H{ .tag = Status }, "\",\"code\":", H{ .string = 96 }, ",\"turn\":", H{ .string = 20 }, ",\"operation\":", H{ .string = 20 }, "}" };
    };
    pub const Result = struct {
        pub const openapi_name = "domainreport_full_shapeFullResult";
        const head = .{ "{\"operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"acceptance_position\":\"", H.decimal, "\",\"call_id\":" };
        const code = .{ ",\"code\":", H{ .string = 32 }, ",\"result\":" };
        pub const json_shape = head ++ .{H{ .json = AvailableInline }} ++ code ++ .{ H{ .json = Stored }, "}" };
    };
};

const TestText = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,
    pub fn append(self: *@This(), part: []const u8) error{}!void {
        @memcpy(self.bytes[self.len..][0..part.len], part);
        self.len += part.len;
    }
    fn take(self: *@This()) []const u8 {
        defer self.len = 0;
        return self.bytes[0..self.len];
    }
    const Sink = struct {
        text: *TestText,
        failure: ?error{} = null,
        interface: std.Io.Writer,
        fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const out: *Sink = @alignCast(@fieldParentPtr("interface", interface));
            out.text.append(interface.buffer[0..interface.end]) catch unreachable;
            interface.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                out.text.append(bytes) catch unreachable;
                written += bytes.len;
            }
            for (0..splat) |_| {
                out.text.append(data[data.len - 1]) catch unreachable;
                written += data[data.len - 1].len;
            }
            return written;
        }
    };
    pub fn sink(self: *@This(), buffer: []u8) Sink {
        return .{ .text = self, .interface = .{ .vtable = &.{ .drain = Sink.drain }, .buffer = buffer } };
    }
};

test "the widest tool name reaches the bound of a tool name and a reported tool" {
    const name: [tool_name.max_bytes]u8 = @splat('n');
    var buffer: [ReportedTool.max_json_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try (ToolName{ .name = &name }).writeJson(&out);
    try std.testing.expectEqual(ToolName.max_json_bytes, out.end);
    out = std.Io.Writer.fixed(&buffer);
    try (ReportedTool{ .name = &name }).writeJson(&out);
    try std.testing.expectEqual(ReportedTool.max_json_bytes, out.end);
}

test "CM-84 report lists put a comma between rows, none before a list's first row, and none before revision contents" {
    const execution: session_report.Execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 };
    const recent: session_report.Row = .{ .recent_messages = .{ .turn = 1, .message = "m", .outcome = "o" } };
    const decision: session_report.FullRow = .{ .decision = .{ .command_key = "k", .action = "a", .decision = .deny, .accepted = true, .code = "c" } };
    const owned: session_report.RevisionContent = .{ .owned_by = .{ .text = .{ .id = 1, .length = 0, .digest = @splat(0) }, .owner = .{ .revision = 1, .field = .instructions } } };
    const contents: session_report.FullRow = .{ .revision_contents = .{ .instructions = owned, .output_schema = .unavailable } };
    const recent_json = "{\"turn\":\"1\",\"message\":\"m\",\"outcome\":\"o\"}";
    const decision_json = "{\"command_key\":\"k\",\"action\":\"a\",\"decision\":\"deny\",\"status\":\"accepted\",\"code\":\"c\"}";
    const contents_json = ",\"instructions\":{\"bytes\":\"0\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"owner\":{\"revision\":\"1\",\"field\":\"instructions\"}},\"output_schema\":{\"type\":\"unavailable\"}}";
    const NoText = struct {
        pub fn stream(_: @This(), _: session_report.Text, _: anytype) !void {
            unreachable;
        }
    };
    for ([_]usize{ 0, 1, 2 }) |count| {
        var text: TestText = .{};
        var reply: Reply(TestText) = undefined;
        reply.init(&text, execution);
        for ([_]session_report.List{ .recent_messages, .resolved_actions }) |list| {
            try reply.open(list);
            for (0..count) |_| try reply.row(&recent);
        }
        for ([_]session_report.FullList{ .permission_decisions, .session_stops }) |list| {
            try reply.fullOpen(list);
            for (0..count) |_| {
                try reply.fullRow(&decision, NoText{});
                try reply.fullRow(&contents, NoText{});
            }
        }
        try reply.fullEnd();
        var want: TestText = .{};
        for ([_][]const u8{ "[", "],\"resolved\":[" }) |opener| {
            try want.append(opener);
            for (0..count) |index| {
                if (index != 0) try want.append(",");
                try want.append(recent_json);
            }
        }
        for ([_][]const u8{ "],\"permission_decisions\":[", "],\"session_stops\":[" }) |opener| {
            try want.append(opener);
            for (0..count) |index| {
                if (index != 0) try want.append(",");
                try want.append(decision_json ++ contents_json);
            }
        }
        try want.append("]}");
        try std.testing.expectEqualStrings(want.take(), text.take());
    }
}

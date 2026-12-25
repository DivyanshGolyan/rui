const std = @import("std");
const protocol = @import("protocol.zig");
const activity_facts = @import("activity_facts.zig");
const ActivityRow = @import("activity_window.zig").Row;
const activity_read = @import("activity_read.zig");
const change_ring = @import("change_ring.zig");
const skill_reference = @import("skill_reference.zig");
const wire_version = @import("wire_version.zig").wire_version;

const Diagnostic = @import("diagnostic_wire.zig").RowJson;
const H = protocol.Hole;
const TimerSourceJson = struct {
    value: activity_facts.TimerSource,
    pub const openapi_name = "TimerSource";
    pub const json_shape = .{ "{\"action_id\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"settings_revision\":\"", H.decimal, "\"}" };
    pub const max_json_bytes = protocol.shapeBytes(json_shape);

    pub fn writeJson(self: TimerSourceJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.value.action_id, self.value.ordinal, self.value.settings_revision });
    }
};
const writeShape = protocol.writeShape;
const shapeBytes = protocol.shapeBytes;
const jsonListBytes = protocol.jsonListBytes;
const ContentValueJson = protocol.ContentValueJson;
const OriginJson = protocol.OriginJson;
const ToolPresentationJson = protocol.ToolPresentationJson;
const Item = activity_facts.Item;
const Page = activity_facts.Page;
const Search = activity_facts.Search;

fn optionalText(value: anytype) ?[]const u8 {
    return if (value.*) |*text| text.slice() else null;
}

pub const max_page_bytes = page_reply.max_bytes;
pub const max_search_bytes = search_reply.max_bytes;

pub const ItemJson = struct {
    item: *const Item,

    pub const openapi_name = "ActivityItem";

    pub fn head(comptime kind: Item.Kind) struct { []const u8, H, []const u8, H, []const u8, H, []const u8 } {
        return .{ "{\"position\":\"", .decimal, "\",\"ordinal\":\"", .decimal, "\",\"at\":\"", .decimal, "\",\"value\":{\"" ++ @tagName(kind) ++ "\":" };
    }
    pub const tail = .{"}}"};
    const call_details = .{ ",\"description\":", H{ .optional_string = activity_read.CallText.max_description_bytes }, ",\"tool\":", H{ .optional_string = activity_read.CallText.max_tool_bytes }, ",\"server\":", H{ .optional_string = activity_read.CallText.max_server_bytes } };
    pub const value_shapes = struct {
        const message = .{ "{\"admission\":\"", H.decimal, "\",\"key\":", H{ .string = protocol.max_key_bytes }, ",\"turn\":", H.optional_id, ",\"state\":\"", H{ .tag = @FieldType(Item.Message, "state") }, "\",\"admitted_at\":\"", H.decimal, "\",\"origin\":", H{ .json = OriginJson }, ",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
        pub const admission = message;
        pub const user = message;
        pub const received = message;
        pub const assistant = .{ "{\"content\":", H{ .json = protocol.AvailableContentJson }, ",\"final\":", H.boolean, "}" };
        pub const call = .{ "{\"operation\":\"", H.decimal, "\",\"turn\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\",\"action\":", H.optional_id, ",\"rejection\":", H{ .optional_tag = protocol.ProposalRejection }, ",\"fields\":[", H{ .json = protocol.AvailableContentJson }, ",", H{ .json = protocol.AvailableContentJson }, ",", H{ .json = protocol.AvailableContentJson }, "]" } ++ call_details ++ .{"}"};
        pub const tool_result = .{ "{\"content\":", H{ .json = protocol.AvailableContentJson }, ",\"presentation\":", H{ .json = ToolPresentationJson }, ",\"call\":\"", H.decimal, "\",\"input\":", H{ .json = protocol.AvailableContentJson }, ",\"diagnostic\":", H{ .optional_json = Diagnostic }, "}" };
        pub const hosted_call = .{ "{\"presentation\":", H{ .json = ToolPresentationJson }, ",\"action\":", H{ .json = protocol.HostedActionJson }, "}" };
        pub const turn_ended = .{ "{\"session\":", H{ .string = protocol.session_id_bytes }, ",\"turn\":\"", H.decimal, "\",\"operation\":\"", H.decimal, "\",\"ending\":\"", H{ .tag = protocol.TurnEnding }, "\",\"code\":", H{ .string = protocol.max_code_bytes }, ",\"content\":", H{ .optional_json = protocol.AvailableContentJson }, ",\"report\":", H{ .optional_json = protocol.FailureReportJson }, ",\"timer_source\":", H{ .optional_json = TimerSourceJson }, ",\"chatgpt\":", H.boolean, ",\"diagnostic\":", H{ .optional_json = Diagnostic }, "}" };
        pub const stop = .{ "{\"key\":", H{ .string = protocol.max_key_bytes }, ",\"turn\":", H.optional_id, ",\"cutoff\":\"", H.decimal, "\",\"completion\":\"", H{ .tag = protocol.SessionStopCompletion }, "\"}" };
        pub const approval_requested = .{ "{\"session\":", H{ .string = protocol.session_id_bytes }, ",\"action\":\"", H.decimal, "\",\"operation\":\"", H.decimal, "\",\"call_ordinal\":\"", H.decimal, "\"" } ++ call_details ++ .{"}"};
        pub const session_changed = .{ "{\"revision\":\"", H.decimal, "\",\"field\":\"", H{ .tag = protocol.SessionField }, "\",\"report\":", H{ .optional_json = protocol.FailureReportJson }, ",\"provider\":", H{ .optional_string = @import("connection.zig").max_name_bytes }, "}" };
        pub const instruction = .{ "{\"turn\":", H.optional_id, ",\"revision\":", H.optional_id, ",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
        pub const agents_md = .{ "{\"turn\":\"", H.decimal, "\",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
        pub const skill = .{ "{\"admission\":\"", H.decimal, "\",\"turn\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"name\":", H{ .string = skill_reference.max_name_bytes }, ",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
        pub const reasoning = .{ "{\"operation\":\"", H.decimal, "\",\"part\":\"", H{ .tag = Item.ReasoningPart }, "\",\"content\":", H{ .json = protocol.AvailableContentJson }, "}" };
        pub const compacted = .{ "{\"operation\":\"", H.decimal, "\",\"dropped\":\"", H.decimal, "\",\"summary\":", H{ .optional_json = protocol.AvailableContentJson }, "}" };
        pub const model_call = .{ "{\"operation\":\"", H.decimal, "\",\"model\":", H{ .string = protocol.max_model_bytes }, ",\"served_model\":", H{ .optional_string = protocol.max_model_bytes }, ",\"input_tokens\":", H.optional_id, ",\"output_tokens\":", H.optional_id, ",\"cached_tokens\":", H.optional_id, ",\"latency_ms\":", H.optional_id, ",\"first_event_ms\":", H.optional_id, ",\"status\":", H{ .string = protocol.max_code_bytes }, ",\"attempts\":\"", H.decimal, "\",\"tools\":", H{ .optional_json = protocol.ToolSetJson }, "}" };
    };
    pub const max_json_bytes = blk: {
        @setEvalBranchQuota(10_000);
        var bytes = 0;
        for (std.meta.tags(Item.Kind)) |kind| {
            const name = @tagName(kind);
            bytes = @max(bytes, shapeBytes(head(kind)) + shapeBytes(@field(value_shapes, name)));
        }
        break :blk bytes + shapeBytes(tail);
    };

    pub fn writeJson(self: *const ItemJson, out: *std.Io.Writer) !void {
        const item = self.item;
        switch (item.value) {
            inline else => |_, kind| try writeShape(out, head(kind), .{ item.position, item.ordinal, item.at }),
        }
        switch (item.value) {
            inline .admission, .user, .received => |message, tag| {
                const name = @tagName(tag);
                try writeShape(out, @field(value_shapes, name), .{
                    message.admission,   message.key.slice(),                   message.turn,                                              message.state,
                    message.admitted_at, OriginJson{ .value = message.origin }, protocol.AvailableContentJson{ .value = message.content },
                });
            },
            .approval_requested => |request| try writeShape(out, value_shapes.approval_requested, .{ request.session.slice(), request.action, request.operation, request.call_ordinal, optionalText(&request.description), optionalText(&request.tool), optionalText(&request.server) }),
            .session_changed => |change| try writeShape(out, value_shapes.session_changed, .{ change.revision, change.field, protocol.FailureReportJson.optional(change.report), if (change.provider) |name| name.slice() else null }),
            .instruction => |instruction| try writeShape(out, value_shapes.instruction, .{ instruction.turn, instruction.revision, protocol.AvailableContentJson{ .value = instruction.content } }),
            .agents_md => |agents_md| try writeShape(out, value_shapes.agents_md, .{ agents_md.turn, protocol.AvailableContentJson{ .value = agents_md.content } }),
            .skill => |skill| try writeShape(out, value_shapes.skill, .{ skill.admission, skill.turn, skill.ordinal, skill.name.slice(), protocol.AvailableContentJson{ .value = skill.content } }),
            .reasoning => |reasoning| try writeShape(out, value_shapes.reasoning, .{ reasoning.operation, reasoning.part, protocol.AvailableContentJson{ .value = reasoning.content } }),
            .compacted => |compacted| try writeShape(out, value_shapes.compacted, .{ compacted.operation, compacted.dropped, if (compacted.summary) |summary| protocol.AvailableContentJson{ .value = summary } else null }),
            .model_call => |call| try writeShape(out, value_shapes.model_call, .{ call.operation, call.model.slice(), if (call.served_model) |model| model.slice() else null, call.input_tokens, call.output_tokens, call.cached_tokens, call.latency_ms, call.first_event_ms, call.status.slice(), call.attempts, if (call.tools) |tools| protocol.ToolSetJson{ .value = tools } else null }),
            .assistant => |assistant| try writeShape(out, value_shapes.assistant, .{ protocol.AvailableContentJson{ .value = assistant.content }, assistant.final }),
            .tool_result => |result| try writeShape(out, value_shapes.tool_result, .{ protocol.AvailableContentJson{ .value = result.content }, ToolPresentationJson{ .value = result.presentation }, result.call, protocol.AvailableContentJson{ .value = result.input }, Diagnostic.optional(result.diagnostic) }),
            .hosted_call => |hosted| try writeShape(out, value_shapes.hosted_call, .{ ToolPresentationJson{ .value = hosted.presentation }, protocol.HostedActionJson{ .value = hosted.action } }),
            .call => |call| {
                comptime std.debug.assert(call.fields.len == 3);
                var fields: [3]protocol.AvailableContentJson = undefined;
                for (call.fields, &fields) |field, *content| content.* = .{ .value = if (field) |found| .{ .value = .{ .text = .{ .length = found.length, .digest = found.digest } } } else .unavailable };
                try writeShape(out, value_shapes.call, .{ call.operation, call.turn, call.call_ordinal, call.action, call.rejection, fields[0], fields[1], fields[2], optionalText(&call.description), optionalText(&call.tool), optionalText(&call.server) });
            },
            .turn_ended => |ended| try writeShape(out, value_shapes.turn_ended, .{ ended.session.slice(), ended.turn, ended.operation, ended.ending, ended.code.slice(), if (ended.content) |content| protocol.AvailableContentJson{ .value = content } else null, protocol.FailureReportJson.optional(ended.report), if (ended.timer_source) |source| TimerSourceJson{ .value = source } else null, ended.chatgpt, Diagnostic.optional(ended.diagnostic) }),
            .stop => |stop| try writeShape(out, value_shapes.stop, .{ stop.key.slice(), stop.turn, stop.cutoff, stop.completion }),
        }
        try writeShape(out, tail, .{});
    }
};

pub const CallActivityJson = struct {
    value: *const activity_facts.CallActivity,

    pub const openapi_name = "CallActivity";
    pub const head = .{ "{\"total\":\"", H.decimal, "\",\"entries\":[" };
    pub const entry_shape = .{ "{\"operation\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"presentation\":", H{ .json = ToolPresentationJson }, "}" };
    pub const tail = .{"]}"};
    pub const max_json_bytes = shapeBytes(head) + jsonListBytes(@typeInfo(@FieldType(activity_facts.CallActivity, "entries")).array.len, shapeBytes(entry_shape)) + shapeBytes(tail);

    pub fn writeJson(self: *const CallActivityJson, out: *std.Io.Writer) !void {
        const activity = self.value;
        try writeShape(out, head, .{activity.total});
        for (activity.entries[0..activity.count], 0..) |entry, index| {
            if (index != 0) try out.writeByte(',');
            try writeShape(out, entry_shape, .{ entry.operation, entry.ordinal, ToolPresentationJson{ .value = entry.presentation } });
        }
        try writeShape(out, tail, .{});
    }
};

pub const QueuedJson = struct {
    value: *const activity_facts.Queued,

    pub const openapi_name = "Queued";
    pub const json_shape = .{ "{\"count\":\"", H.decimal, "\",\"oldest_position\":\"", H.decimal, "\",\"newest_admission\":\"", H.decimal, "\",\"newest_position\":\"", H.decimal, "\",\"newest_content\":", H{ .optional_json = protocol.AvailableContentJson }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const QueuedJson, out: *std.Io.Writer) !void {
        const queued = self.value;
        try writeShape(out, json_shape, .{ queued.count, queued.oldest_position, queued.newest_admission, queued.newest_position, if (queued.newest_content) |value| protocol.AvailableContentJson{ .value = value } else null });
    }
};

pub const AggregatesJson = struct {
    value: *const activity_facts.Aggregates,

    pub const openapi_name = "Aggregates";
    pub const json_shape = .{ "{\"as_of\":\"", H.decimal, "\",\"call_activity\":", H{ .json = CallActivityJson }, ",\"queued\":", H{ .json = QueuedJson }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const AggregatesJson, out: *std.Io.Writer) !void {
        const aggregates = self.value;
        try writeShape(out, json_shape, .{ aggregates.as_of, CallActivityJson{ .value = &aggregates.call_activity }, QueuedJson{ .value = &aggregates.queued } });
    }
};

pub const PageWorkJson = struct {
    value: *const activity_facts.PageWork,

    pub const openapi_name = "PageWork";
    pub const json_shape = .{ "{\"creator\":", H{ .optional_string = protocol.session_id_bytes }, ",\"read_version\":\"", H{ .text = change_ring.Token.max_bytes }, "\"," } ++ protocol.SessionWork.fields ++ .{ ",\"revision\":\"", H.decimal, "\",\"workspace\":", H{ .string = protocol.max_workspace_bytes }, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const PageWorkJson, out: *std.Io.Writer) !void {
        var token_buffer: [change_ring.Token.max_bytes]u8 = undefined;
        const work: protocol.SessionWork = .fromCore(self.value.work);
        try writeShape(out, json_shape, .{ if (self.value.creator) |*creator| creator.slice() else null, self.value.read_version.format(&token_buffer) } ++ work.args() ++ .{ self.value.revision, self.value.workspace.slice() });
    }
};

pub const RowJson = struct {
    pub const openapi_name = "ActivityRow";
    pub const steps = .{ "{\"position\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"at\":\"", H.decimal, "\",\"value\":{\"steps\":{\"last_position\":\"", H.decimal, "\",\"last_ordinal\":\"", H.decimal, "\",\"last_at\":\"", H.decimal, "\",\"count\":\"", H.decimal, "\"}}}" };
    pub const max_json_bytes = @max(ItemJson.max_json_bytes, shapeBytes(steps));

    fn write(row: ActivityRow, out: *std.Io.Writer) !void {
        switch (row) {
            .item => |item| try (ItemJson{ .item = item }).writeJson(out),
            .steps => |range| try writeShape(out, steps, .{ range.first.position, range.first.ordinal, range.first_at, range.last.position, range.last.ordinal, range.last_at, range.count }),
        }
    }
};

pub const page_reply = struct {
    pub const head = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"activity_page\",\"end\":\"", H.decimal, "\",\"direction\":\"", H{ .tag = @FieldType(activity_read.ActivityPage, "direction") }, "\",\"items\":[" };
    pub const tail = .{ "],\"more\":", H.boolean, ",\"aggregates\":", H{ .optional_json = AggregatesJson }, ",\"work\":", H{ .json = PageWorkJson }, ",\"delta\":\"full\",\"since\":", H{ .optional_string = change_ring.SessionToken.max_bytes }, "}" };
    pub const unchanged = .{ "{\"version\":\"" ++ wire_version ++ "\",\"type\":\"activity_page\",\"delta\":\"not_modified\",\"since\":", H{ .string = change_ring.SessionToken.max_bytes }, "}" };
    pub const max_bytes = shapeBytes(head) + jsonListBytes(activity_read.ActivityPage.items, RowJson.max_json_bytes) + shapeBytes(tail);
};

pub fn writePage(out: *std.Io.Writer, page: *const Page) !void {
    var token_buffer: [change_ring.SessionToken.max_bytes]u8 = undefined;
    const token = if (page.token) |value| value.format(&token_buffer) else null;
    if (page.not_modified) return writeShape(out, page_reply.unchanged, .{token.?});
    try writeFullPage(out, page, token);
}

pub fn writeFullPage(out: *std.Io.Writer, page: *const Page, token: ?[]const u8) !void {
    try writeShape(out, page_reply.head, .{ page.end, page.direction });
    for (0..ActivityRow.count(page)) |index| {
        if (index != 0) try out.writeByte(',');
        try RowJson.write(ActivityRow.at(page, index), out);
    }
    try writeShape(out, page_reply.tail, .{ page.more, if (page.aggregates) |*aggregates| AggregatesJson{ .value = aggregates } else null, PageWorkJson{ .value = &page.work }, token });
}

pub const SearchHitJson = struct {
    value: *const Search.Hit,

    pub const openapi_name = "ActivitySearchFactsHit";
    pub const json_shape = .{ "{\"snippet\":", H{ .string = 160 }, ",\"offset\":\"", H.decimal, "\",\"length\":\"", H.decimal, "\",\"part\":", H.optional_id, "}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const SearchHitJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.value.snippet.slice(), self.value.offset, self.value.length, if (self.value.part) |part| @as(?u64, part) else null });
    }
};

pub const SearchCursorJson = struct {
    value: Search.Cursor,

    pub const openapi_name = "ActivitySearchFactsCursor";
    pub const json_shape = .{ "{\"position\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\"}" };
    pub const max_json_bytes = shapeBytes(json_shape);

    pub fn writeJson(self: *const SearchCursorJson, out: *std.Io.Writer) !void {
        try writeShape(out, json_shape, .{ self.value.position, self.value.ordinal });
    }
};

pub const SearchMatchJson = struct {
    value: *const Search.Match,

    pub const head = .{ "{\"position\":\"", H.decimal, "\",\"ordinal\":\"", H.decimal, "\",\"kind\":\"", H{ .tag = activity_read.Kind }, "\",\"hits\":[" };
    pub const max_json_bytes = shapeBytes(head) + jsonListBytes(@typeInfo(@FieldType(Search.Match, "hits")).array.len, SearchHitJson.max_json_bytes) + 2;

    pub fn writeJson(self: *const SearchMatchJson, out: *std.Io.Writer) !void {
        const match = self.value;
        try writeShape(out, head, .{ match.position, match.ordinal, match.kind });
        for (match.hits[0..match.count], 0..) |*hit, index| {
            if (index != 0) try out.writeByte(',');
            try (SearchHitJson{ .value = hit }).writeJson(out);
        }
        try out.writeAll("]}");
    }
};

pub const search_reply = struct {
    pub const head = .{"{\"version\":\"" ++ wire_version ++ "\",\"type\":\"activity_search\",\"items\":["};
    pub const tail = .{ "],\"next\":", H{ .optional_json = SearchCursorJson }, "}" };
    pub const max_bytes = shapeBytes(head) + jsonListBytes(@typeInfo(@FieldType(Search, "items")).array.len, SearchMatchJson.max_json_bytes) + shapeBytes(tail);
};

pub fn writeSearch(out: *std.Io.Writer, search: *const Search) !void {
    try writeShape(out, search_reply.head, .{});
    for (search.items[0..search.count], 0..) |*match, index| {
        if (index != 0) try out.writeByte(',');
        try (SearchMatchJson{ .value = match }).writeJson(out);
    }
    try writeShape(out, search_reply.tail, .{if (search.next) |next| SearchCursorJson{ .value = next } else null});
}

test "activity search reply bounds preserve snippets and nullable continuation" {
    var facts: Search = .{};
    facts.count = 1;
    facts.items[0] = .{ .position = 9, .ordinal = 2, .kind = .call, .count = 1 };
    facts.items[0].hits[0] = .{ .offset = 1, .length = 3 };
    try facts.items[0].hits[0].snippet.set("\"雪\n");
    facts.next = .{ .position = 8, .ordinal = 0 };
    var buffer: [max_search_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try writeSearch(&out, &facts);
    try std.testing.expectEqualStrings("{\"version\":\"" ++ wire_version ++ "\",\"type\":\"activity_search\",\"items\":[{\"position\":\"9\",\"ordinal\":\"2\",\"kind\":\"call\",\"hits\":[{\"snippet\":\"\\\"雪\\n\",\"offset\":\"1\",\"length\":\"3\",\"part\":null}]}],\"next\":{\"position\":\"8\",\"ordinal\":\"0\"}}", out.buffered());
    facts.count = 0;
    facts.next = null;
    out = std.Io.Writer.fixed(&buffer);
    try writeSearch(&out, &facts);
    try std.testing.expectEqualStrings("{\"version\":\"" ++ wire_version ++ "\",\"type\":\"activity_search\",\"items\":[],\"next\":null}", out.buffered());
}

test "a search match of widest hits fits its bound" {
    const max = std.math.maxInt(u64);
    var kind = std.meta.tags(activity_read.Kind)[0];
    for (std.meta.tags(activity_read.Kind)) |other| if (@tagName(other).len > @tagName(kind).len) {
        kind = other;
    };
    var match: Search.Match = .{ .position = max, .ordinal = max, .kind = kind, .count = @typeInfo(@FieldType(Search.Match, "hits")).array.len };
    for (&match.hits) |*hit| {
        hit.* = .{ .offset = max, .length = max, .part = std.math.maxInt(@typeInfo(@FieldType(Search.Hit, "part")).optional.child) };
        try hit.snippet.set(&@as([160]u8, @splat(1)));
    }
    var buffer: [SearchMatchJson.max_json_bytes]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try (SearchMatchJson{ .value = &match }).writeJson(&out);
}

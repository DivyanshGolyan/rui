const std = @import("std");
const facts = @import("activity_facts.zig");
const tool_presentation = @import("tool_presentation.zig");
const utf8_validation = @import("utf8_validation.zig");
const Bounded = @import("bounded.zig").Bounded;

pub const Note = Bounded(tool_presentation.max_description_bytes);

pub const Head = union(enum) { done: ?Note, tool };

pub const Tool = struct { name: ?Name, presentation: tool_presentation.ToolPresentation };

pub const Name = struct { read: []const u8, length: u64 };

pub const unavailable_name = "(name unavailable)";

pub fn writeHead(out: *std.Io.Writer, item: *const facts.Item) error{ WriteFailed, CorruptStore }!Head {
    try out.print("{d}.{d} {s}", .{ item.position, item.ordinal, @tagName(item.value) });
    switch (item.value) {
        .admission, .user, .received => |message| switch (message.origin) {
            .action => |action| try out.print(" Action {d}", .{action}),
            .peer => |sender| try out.print(" {s}", .{sender.session.slice()}),
            .person => try out.writeAll(" person"),
            .server_event => try out.writeAll(" server"),
        },
        .call, .tool_result => return .tool,
        .hosted_call => |*hosted| if (hosted.presentation.line) |*line| return .{ .done = line.description() orelse return error.CorruptStore },
        .reasoning => |reasoning| try out.print(" {s}", .{@tagName(reasoning.part)}),
        .assistant, .instruction, .skill, .agents_md, .turn_ended, .stop, .approval_requested, .session_changed, .compacted, .model_call => {},
    }
    return .{ .done = null };
}

pub fn writeTool(out: *std.Io.Writer, tool: *const Tool) std.Io.Writer.Error!?Note {
    try writeName(out, tool.name);
    const line = tool.presentation.line orelse return null;
    return line.description();
}

pub fn writeName(out: *std.Io.Writer, value: ?Name) std.Io.Writer.Error!void {
    if (value) |name| {
        const shown = utf8_validation.wholePrefix(name.read) orelse name.read[0..0];
        try out.print(" {s}", .{shown});
        if (shown.len < name.length) try out.writeAll(@import("first_line.zig").ellipsis);
    } else try out.writeAll(" " ++ unavailable_name);
}

pub fn writeEnd(out: *std.Io.Writer, note: ?Note) std.Io.Writer.Error!void {
    if (note) |description| try out.print(": {s}", .{description.slice()});
    try out.writeByte('\n');
}

pub fn preview(bytes: []const u8) []const u8 {
    const line = bytes[0 .. std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len];
    return utf8_validation.wholePrefix(line) orelse "";
}

fn testMessage(origin: facts.Item.Origin) facts.Item.Message {
    return .{ .admission = 7, .key = .{}, .turn = null, .state = .applied, .content = .unavailable, .admitted_at = 0, .origin = origin };
}

fn testPresentation(line: ?tool_presentation.Line) tool_presentation.ToolPresentation {
    return .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = null };
}

test "an outline head names the entry, then its origin, reasoning part or hosted note, and leaves a tool's name to the tool" {
    var peer: facts.NamedPeer = .{ .session = .{} };
    try peer.session.set("abcdef");
    try peer.label.set("secret label");
    const searched = try tool_presentation.Line.plain("searched the web");
    var overflowing: tool_presentation.Line = .{ .link = .{ .at = 0, .peer = .{ .session = .{} } } };
    try overflowing.link.?.peer.session.set("abcdef");
    overflowing.words.len = tool_presentation.max_description_bytes;
    @memset(overflowing.words.bytes[0..tool_presentation.max_description_bytes], 'w');
    const hosted: facts.Item.HostedAction = .{ .kind = .search };
    const Case = struct { value: facts.Item.Value, text: []const u8, note: error{CorruptStore}!?[]const u8 };
    const cases = [_]Case{
        .{ .value = .{ .admission = testMessage(.person) }, .text = "3.1 admission person", .note = null },
        .{ .value = .{ .user = testMessage(.{ .action = 4 }) }, .text = "3.1 user Action 4", .note = null },
        .{ .value = .{ .received = testMessage(.{ .peer = peer }) }, .text = "3.1 received abcdef", .note = null },
        .{ .value = .{ .admission = testMessage(.server_event) }, .text = "3.1 admission server", .note = null },
        .{ .value = .{ .reasoning = .{ .operation = 1, .part = .summary, .content = .unavailable } }, .text = "3.1 reasoning summary", .note = null },
        .{ .value = .{ .reasoning = .{ .operation = 1, .part = .text, .content = .unavailable } }, .text = "3.1 reasoning text", .note = null },
        .{ .value = .{ .assistant = .{ .content = .unavailable } }, .text = "3.1 assistant", .note = null },
        .{ .value = .{ .hosted_call = .{ .presentation = testPresentation(null), .action = hosted } }, .text = "3.1 hosted_call", .note = null },
        .{ .value = .{ .hosted_call = .{ .presentation = testPresentation(searched), .action = hosted } }, .text = "3.1 hosted_call", .note = "searched the web" },
        .{ .value = .{ .hosted_call = .{ .presentation = testPresentation(overflowing), .action = hosted } }, .text = "3.1 hosted_call", .note = error.CorruptStore },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var buffer: [128]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        const item: facts.Item = .{ .position = 3, .ordinal = 1, .at = 0, .value = case.value };
        const want = case.note catch |err| {
            try std.testing.expectError(err, writeHead(&out, &item));
            try std.testing.expectEqualStrings(case.text, out.buffered());
            continue;
        };
        const note = (try writeHead(&out, &item)).done;
        try std.testing.expectEqualDeep(want, if (note) |words| words.slice() else null);
        try std.testing.expectEqualStrings(case.text, out.buffered());
    }
    for ([_]facts.Item.Kind{ .call, .tool_result }) |kind| {
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        const value: facts.Item.Value = switch (kind) {
            .call => .{ .call = .{ .position = 3, .operation = 1, .turn = 1, .call_ordinal = 0, .action = null, .rejection = null, .fields = .{ null, null, null } } },
            else => .{ .tool_result = .{ .content = .unavailable, .presentation = testPresentation(null), .call = 2, .input = .unavailable } },
        };
        const item: facts.Item = .{ .position = 3, .ordinal = 1, .at = 0, .value = value };
        try std.testing.expectEqual(Head.tool, try writeHead(&out, &item));
        try std.testing.expectEqualStrings(if (kind == .call) "3.1 call" else "3.1 tool_result", out.buffered());
    }
}

test "a tool's outline shows its name's whole characters, marks a cut name, says when the name is gone, and notes its line" {
    const line = try tool_presentation.Line.plain("ran tests");
    const Case = struct { name: ?Name, line: ?tool_presentation.Line, text: []const u8, note: ?[]const u8 };
    const cases = [_]Case{
        .{ .name = null, .line = null, .text = " (name unavailable)", .note = null },
        .{ .name = null, .line = line, .text = " (name unavailable)", .note = "ran tests" },
        .{ .name = .{ .read = "bash", .length = 4 }, .line = null, .text = " bash", .note = null },
        .{ .name = .{ .read = "bash", .length = 4 }, .line = line, .text = " bash", .note = "ran tests" },
        .{ .name = .{ .read = "bash", .length = 9 }, .line = null, .text = " bash…", .note = null },
        .{ .name = .{ .read = "ab\xc3", .length = 3 }, .line = null, .text = " ab…", .note = null },
        .{ .name = .{ .read = "\xff\xff\xff\xff", .length = 4 }, .line = null, .text = " …", .note = null },
        .{ .name = .{ .read = "", .length = 0 }, .line = null, .text = " ", .note = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        const tool: Tool = .{ .name = case.name, .presentation = testPresentation(case.line) };
        const note = try writeTool(&out, &tool);
        try std.testing.expectEqualStrings(case.text, out.buffered());
        try std.testing.expectEqualDeep(case.note, if (note) |words| words.slice() else null);
    }
}

test "an outline line ends with its note when it has one" {
    const Case = struct { note: ?[]const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .note = null, .text = "\n" },
        .{ .note = "", .text = ": \n" },
        .{ .note = "ran tests", .text = ": ran tests\n" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try writeEnd(&out, if (case.note) |words| try Note.from(words) else null);
        try std.testing.expectEqualStrings(case.text, out.buffered());
    }
}

test "an outline preview is the first line of the bytes, cut back to whole characters" {
    const Case = struct { bytes: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .bytes = "", .want = "" },
        .{ .bytes = "one line", .want = "one line" },
        .{ .bytes = "first\nsecond", .want = "first" },
        .{ .bytes = "first\r\nsecond", .want = "first" },
        .{ .bytes = "\nsecond", .want = "" },
        .{ .bytes = "caf\xc3", .want = "caf" },
        .{ .bytes = "caf\xc3\xa9\nx", .want = "café" },
        .{ .bytes = "\xff\xff\xff\xff", .want = "" },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqualStrings(case.want, preview(case.bytes));
    }
}

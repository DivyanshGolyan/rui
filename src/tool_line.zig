const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const HostedAction = @import("hosted_action.zig").HostedAction;
const saved_label = @import("saved_label.zig");
const session_id = @import("session_id.zig");
const tool_presentation = @import("tool_presentation.zig");
const tool_proposal = @import("tool_proposal.zig");
const utf8_validation = @import("utf8_validation.zig");
const first_line = @import("first_line.zig");

pub const max_bytes = tool_presentation.max_description_bytes;
pub const Description = Bounded(max_bytes);

pub const Call = union(enum) {
    bash: []const u8,
    shell: []const u8,
    curr_time,
    find_tools,
    configure_mcp_server,
    list_mcp_servers,
    list_models,
    message_agent: []const u8,
    read_image,
    read_transcript: ?Bounded(session_id.bytes),
    search_sessions: []const u8,
    skill,
    start_agent,
    stop_action,
    watch_github,
    watch_github_pr,
    web_search: WebSearchCall,
    timer,
};

pub const WebSearchCall = struct {
    action: HostedAction,
    target: []const u8 = "",
    pattern: []const u8 = "",

    pub const excerpt_bytes = 2 * max_bytes;
};

pub const Facts = struct {
    name: []const u8,
    rejection: ?tool_proposal.Rejection = null,
    label: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    subject_label: ?Bounded(saved_label.max_label_bytes) = null,
};

pub fn of(facts: Facts) tool_presentation.Line.Error!?tool_presentation.Line {
    const tool = std.meta.stringToEnum(std.meta.Tag(Call), facts.name);
    if (!served(tool, facts)) return null;
    const words = saved_label.callWords(facts.label orelse "");
    const call: Call = switch (tool orelse .web_search) {
        .bash => .{ .bash = words.slice() },
        .shell => .{ .shell = words.slice() },
        .curr_time => if (facts.label) |label| return tool_presentation.Line.ofSaved(label) else .curr_time,
        .find_tools => .find_tools,
        .configure_mcp_server => .configure_mcp_server,
        .list_mcp_servers => .list_mcp_servers,
        .list_models => .list_models,
        .message_agent => .{ .message_agent = if (facts.subject) |id| (if (id.len > session_id.bytes) return error.InvalidLine else id) else "" },
        .read_image => .read_image,
        .read_transcript => .{ .read_transcript = if (facts.subject) |id| Bounded(session_id.bytes).from(id) catch return error.InvalidLine else null },
        .search_sessions => .{ .search_sessions = words.slice() },
        .skill => .skill,
        .start_agent => .start_agent,
        .stop_action => .stop_action,
        .watch_github => .watch_github,
        .watch_github_pr => .watch_github_pr,
        .timer => .timer,
        .web_search => return tool_presentation.Line.ofSaved(facts.label.?),
    };
    var line = try lineOf(call);
    if (line.link != null) if (saved_label.labelWords(facts.subject_label)) |peer| try line.setLabel(peer.slice());
    return line;
}

fn served(tool: ?std.meta.Tag(Call), facts: Facts) bool {
    const rejected = facts.rejection != null;
    return switch (tool orelse .web_search) {
        .web_search, .search_sessions => facts.label != null,
        .bash, .shell => facts.label != null or !rejected,
        .message_agent => facts.subject != null or !rejected,
        .find_tools, .read_transcript, .skill => true,
        .curr_time, .configure_mcp_server, .list_mcp_servers, .list_models, .start_agent, .stop_action => facts.rejection != .unknown_tool,
        .read_image, .watch_github, .watch_github_pr, .timer => !rejected,
    };
}

fn lineOf(call: Call) tool_presentation.Line.Error!tool_presentation.Line {
    const Line = tool_presentation.Line;
    return switch (call) {
        .bash, .shell, .search_sessions => |label| Line.plain(label),
        .message_agent => |id| if (id.len == 0) Line.plain("Message an agent") else Line.linked("Message ", id, ""),
        .curr_time => Line.plain("Read UTC time"),
        .find_tools => Line.plain("Find tools"),
        .configure_mcp_server => Line.plain("Configure an MCP server"),
        .list_mcp_servers => Line.plain("List MCP servers"),
        .list_models => Line.plain("List models"),
        .read_image => Line.plain("Read an image"),
        .read_transcript => |id| if (id) |target| Line.linked("Read ", target.slice(), "'s transcript") else Line.plain("Read own transcript"),
        .skill => Line.plain("Use skills"),
        .stop_action => Line.plain("Stop an Action"),
        .start_agent => Line.plain("Start an agent"),
        .watch_github => Line.plain("Watch GitHub"),
        .watch_github_pr => Line.plain("Watch a GitHub pull request"),
        .timer => Line.plain("Set a recurring timer"),
        .web_search => |search| Line.plain(describeWebSearch(search).slice()),
    };
}

pub fn ofHosted(action: HostedAction, target: []const u8, pattern: []const u8) Description {
    return describeWebSearch(.{ .action = action, .target = target, .pattern = pattern });
}

fn describeWebSearch(call: WebSearchCall) Description {
    var target_text: Excerpt = .{};
    var pattern_text: Excerpt = .{};
    target_text.read(call.target);
    pattern_text.read(call.pattern);
    var page = target_text.slice();
    if (call.action == .open_page or call.action == .find_in_page) {
        for ([_][]const u8{ "https://", "http://" }) |scheme| if (std.ascii.startsWithIgnoreCase(page, scheme)) {
            page = page[scheme.len..];
            break;
        };
        if (std.ascii.startsWithIgnoreCase(page, "www.")) page = page[4..];
    }
    const quoted = target_text.slice();
    const found = pattern_text.slice();
    var out: Description = .{};
    switch (call.action) {
        .search => if (quoted.len != 0) compose(&out, &.{ "Search “", "”" }, &.{quoted}) else compose(&out, &.{"Search the web"}, &.{}),
        .open_page => if (page.len != 0) compose(&out, &.{ "Open ", "" }, &.{page}) else compose(&out, &.{"Open a page"}, &.{}),
        .find_in_page => if (found.len != 0 and page.len != 0)
            compose(&out, &.{ "Find “", "” in ", "" }, &.{ found, page })
        else if (found.len != 0)
            compose(&out, &.{ "Find “", "”" }, &.{found})
        else if (page.len != 0)
            compose(&out, &.{ "Find in ", "" }, &.{page})
        else
            compose(&out, &.{"Find in a page"}, &.{}),
        .none => compose(&out, &.{"Search the web"}, &.{}),
    }
    return out;
}

const Excerpt = struct {
    bytes: [WebSearchCall.excerpt_bytes]u8 = undefined,
    len: usize = 0,

    fn read(self: *Excerpt, bytes: []const u8) void {
        const raw = bytes[0..@min(bytes.len, WebSearchCall.excerpt_bytes)];
        const valid = utf8_validation.wholePrefix(raw) orelse return;
        var scalars = std.unicode.Utf8View.initUnchecked(valid).iterator();
        var space = false;
        while (scalars.nextCodepointSlice()) |encoded| {
            const scalar = std.unicode.utf8Decode(encoded) catch unreachable;
            const blank = scalar < 0x20 or scalar == 0x7f or switch (scalar) {
                ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
                else => false,
            };
            if (blank) {
                space = self.len != 0;
                continue;
            }
            if (space) self.append(" ");
            space = false;
            self.append(encoded);
        }
    }

    fn append(self: *Excerpt, encoded: []const u8) void {
        @memcpy(self.bytes[self.len..][0..encoded.len], encoded);
        self.len += encoded.len;
    }

    fn slice(self: *const Excerpt) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn compose(out: *Description, comptime literals: []const []const u8, values: []const []const u8) void {
    std.debug.assert(literals.len == values.len + 1 or (values.len == 0 and literals.len == 1));
    comptime var fixed: usize = 0;
    inline for (literals) |literal| fixed += literal.len;
    const room = out.bytes.len - fixed;
    var widths: [2]usize = .{ 0, 0 };
    switch (values.len) {
        0 => {},
        1 => widths[0] = @min(values[0].len, room),
        2 => {
            widths[1] = @min(values[1].len, @max(room / 2, room -| values[0].len));
            widths[0] = @min(values[0].len, room - widths[1]);
        },
        else => unreachable,
    }
    var writer = std.Io.Writer.fixed(&out.bytes);
    inline for (literals, 0..) |literal, index| {
        writer.writeAll(literal) catch unreachable;
        if (index < values.len) first_line.write(&writer, values[index], widths[@min(index, widths.len - 1)]) catch unreachable;
    }
    out.len = writer.end;
}

test "TPR-4 a web search call's description says what it did, on one line, within the bound" {
    @setEvalBranchQuota(10_000);
    const repeat = struct {
        fn of(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
            comptime {
                var result: [text.len * count]u8 = undefined;
                for (0..count) |index| @memcpy(result[index * text.len ..][0..text.len], text);
                const final = result;
                return &final;
            }
        }
    }.of;
    const Case = struct { action: HostedAction, target: ?[]const u8 = null, pattern: ?[]const u8 = null, expected: []const u8 };
    const long = (comptime repeat("a", 220));
    for ([_]Case{
        .{ .action = .search, .target = "zig 0.17 release notes", .expected = "Search “zig 0.17 release notes”" },
        .{ .action = .search, .target = " \n\t ", .expected = "Search the web" },
        .{ .action = .search, .expected = "Search the web" },
        .{ .action = .search, .target = (comptime repeat("a", 183)) ++ " bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .expected = "Search “" ++ (comptime repeat("a", 183)) ++ "…”" },
        .{ .action = .none, .target = "ignored", .expected = "Search the web" },
        .{ .action = .search, .target = "  two\r\nlines\u{2028}here  ", .expected = "Search “two lines here”" },
        .{ .action = .open_page, .target = "https://www.ziglang.org/download/", .expected = "Open ziglang.org/download/" },
        .{ .action = .open_page, .target = "HTTP://example.com", .expected = "Open example.com" },
        .{ .action = .open_page, .expected = "Open a page" },
        .{ .action = .find_in_page, .target = "https://ziglang.org/notes", .pattern = "Io.Writer", .expected = "Find “Io.Writer” in ziglang.org/notes" },
        .{ .action = .find_in_page, .pattern = "Io.Writer", .expected = "Find “Io.Writer”" },
        .{ .action = .find_in_page, .target = "ziglang.org", .expected = "Find in ziglang.org" },
        .{ .action = .find_in_page, .expected = "Find in a page" },
        .{ .action = .search, .target = long, .expected = "Search “" ++ (comptime repeat("a", 184)) ++ "…”" },
        .{ .action = .search, .target = "a" ++ (comptime repeat("é", 110)), .expected = "Search “a" ++ (comptime repeat("é", 91)) ++ "…”" },
        .{ .action = .find_in_page, .target = long, .pattern = long, .expected = "Find “" ++ (comptime repeat("a", 90)) ++ "…” in " ++ (comptime repeat("a", 89)) ++ "…" },
        .{ .action = .find_in_page, .target = long, .pattern = "x", .expected = "Find “x” in " ++ (comptime repeat("a", 181)) ++ "…" },
        .{ .action = .search, .target = "\xff\xfe\xfd\xfc", .expected = "Search the web" },
        .{ .action = .search, .target = "q\xe2\x82", .expected = "Search “q”" },
    }) |case| {
        const description = describeWebSearch(.{ .action = case.action, .target = case.target orelse "", .pattern = case.pattern orelse "" });
        try std.testing.expectEqualStrings(case.expected, description.slice());
        try std.testing.expect(description.slice().len <= max_bytes);
    }
}

test "TPR-4 a saved call's line is derived from its tool, label and subject, and a call no tool served keeps the words it was given" {
    var peer = Bounded(saved_label.max_label_bytes){};
    try peer.set("Review the WAL");
    const long_label: [max_bytes]u8 = @splat('x');
    const long_subject: [session_id.bytes + 1]u8 = @splat('x');
    const Case = struct { facts: Facts, plain: ?[]const u8, peer: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .facts = .{ .name = "shell", .label = "Open shell" }, .plain = "Open shell" },
        .{ .facts = .{ .name = "bash", .label = "Run parser tests" }, .plain = "Run parser tests" },
        .{ .facts = .{ .name = "bash", .label = "  Run\nparser   tests " }, .plain = "Run parser tests" },
        .{ .facts = .{ .name = "bash", .label = &long_label }, .plain = &long_label },
        .{ .facts = .{ .name = "bash" }, .plain = saved_label.fallback_words },
        .{ .facts = .{ .name = "bash", .label = " \n" }, .plain = saved_label.fallback_words },
        .{ .facts = .{ .name = "curr_time" }, .plain = "Read UTC time" },
        .{ .facts = .{ .name = "curr_time", .label = "Check office hours" }, .plain = "Check office hours" },
        .{ .facts = .{ .name = "curr_time", .rejection = .unknown_tool }, .plain = null },
        .{ .facts = .{ .name = "find_tools" }, .plain = "Find tools" },
        .{ .facts = .{ .name = "find_tools", .label = "ignored", .subject = "abc123" }, .plain = "Find tools" },
        .{ .facts = .{ .name = "message_agent", .subject = "abc123" }, .plain = "Message abc123", .peer = "abc123" },
        .{ .facts = .{ .name = "message_agent", .subject = "abc123", .subject_label = peer }, .plain = "Message Review the WAL", .peer = "abc123" },
        .{ .facts = .{ .name = "message_agent" }, .plain = "Message an agent" },
        .{ .facts = .{ .name = "read_image" }, .plain = "Read an image" },
        .{ .facts = .{ .name = "read_transcript" }, .plain = "Read own transcript" },
        .{ .facts = .{ .name = "read_transcript", .subject = "zzzzzz" }, .plain = "Read zzzzzz's transcript", .peer = "zzzzzz" },
        .{ .facts = .{ .name = "read_transcript", .subject = "zzzzzz", .subject_label = peer }, .plain = "Read Review the WAL's transcript", .peer = "zzzzzz" },
        .{ .facts = .{ .name = "search_sessions", .label = "Search sessions" }, .plain = "Search sessions" },
        .{ .facts = .{ .name = "search_sessions", .label = "Investigate ticket" }, .plain = "Investigate ticket" },
        .{ .facts = .{ .name = "search_sessions" }, .plain = null },
        .{ .facts = .{ .name = "skill" }, .plain = "Use skills" },
        .{ .facts = .{ .name = "stop_action" }, .plain = "Stop an Action" },
        .{ .facts = .{ .name = "start_agent" }, .plain = "Start an agent" },
        .{ .facts = .{ .name = "watch_github" }, .plain = "Watch GitHub" },
        .{ .facts = .{ .name = "watch_github_pr" }, .plain = "Watch a GitHub pull request" },
        .{ .facts = .{ .name = "find_docs", .label = "Find the install page" }, .plain = "Find the install page" },
        .{ .facts = .{ .name = "mcp__docs__find", .label = "mcp__docs__find" }, .plain = "mcp__docs__find" },
        .{ .facts = .{ .name = "mcp__docs__find", .label = "  " }, .plain = saved_label.fallback_words },
        .{ .facts = .{ .name = "app_tool" }, .plain = null },
        .{ .facts = .{ .name = "bash", .label = "Run", .rejection = .unknown_tool }, .plain = "Run" },
        .{ .facts = .{ .name = "bash", .label = "Run", .rejection = .invalid_arguments }, .plain = "Run" },
        .{ .facts = .{ .name = "bash", .rejection = .invalid_arguments }, .plain = null },
        .{ .facts = .{ .name = "message_agent", .rejection = .invalid_arguments }, .plain = null },
        .{ .facts = .{ .name = "message_agent", .subject = "abc123", .rejection = .unknown_tool }, .plain = "Message abc123", .peer = "abc123" },
        .{ .facts = .{ .name = "read_transcript", .rejection = .unknown_tool }, .plain = "Read own transcript" },
        .{ .facts = .{ .name = "find_tools", .rejection = .invalid_arguments }, .plain = "Find tools" },
        .{ .facts = .{ .name = "skill", .rejection = .unknown_tool }, .plain = "Use skills" },
        .{ .facts = .{ .name = "stop_action", .rejection = .invalid_arguments }, .plain = "Stop an Action" },
        .{ .facts = .{ .name = "start_agent", .rejection = .invalid_arguments }, .plain = "Start an agent" },
        .{ .facts = .{ .name = "stop_action", .rejection = .unknown_tool }, .plain = null },
        .{ .facts = .{ .name = "read_image", .rejection = .invalid_arguments }, .plain = null },
        .{ .facts = .{ .name = "watch_github", .rejection = .unknown_tool }, .plain = null },
        .{ .facts = .{ .name = "watch_github_pr", .rejection = .unknown_tool }, .plain = null },
        .{ .facts = .{ .name = "mcp__docs__find", .label = "mcp__docs__find", .rejection = .invalid_arguments }, .plain = "mcp__docs__find" },
        .{ .facts = .{ .name = "app_tool", .rejection = .invalid_arguments }, .plain = null },
        .{ .facts = .{ .name = "no_such_tool", .rejection = .unknown_tool }, .plain = null },
    };
    for (cases) |case| {
        const line = try of(case.facts) orelse {
            try std.testing.expect(case.plain == null);
            continue;
        };
        try std.testing.expect(line.valid());
        var out: [2 * max_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try line.writePlain(&writer);
        try std.testing.expectEqualStrings(case.plain.?, writer.buffered());
        try std.testing.expectEqual(case.peer != null, line.link != null);
        if (case.peer) |id| try std.testing.expectEqualStrings(id, line.link.?.peer.session.slice());
    }
    try std.testing.expectError(error.InvalidLine, of(.{ .name = "message_agent", .subject = "bad\nid" }));
    try std.testing.expectError(error.InvalidLine, of(.{ .name = "message_agent", .subject = &long_subject }));
    try std.testing.expectError(error.InvalidLine, of(.{ .name = "read_transcript", .subject = &long_subject }));
}

test "TPR-4 every tool decides over its whole domain whether a saved call serves a description" {
    const Rule = enum {
        always,
        unless_rejected,
        unless_the_tool_was_unknown,
        with_a_label,
        with_a_label_or_no_rejection,
        with_a_subject_or_no_rejection,

        fn serves(self: @This(), rejection: ?tool_proposal.Rejection, label: ?[]const u8, subject: ?[]const u8) bool {
            return switch (self) {
                .always => true,
                .unless_rejected => rejection == null,
                .unless_the_tool_was_unknown => rejection != .unknown_tool,
                .with_a_label => label != null,
                .with_a_label_or_no_rejection => label != null or rejection == null,
                .with_a_subject_or_no_rejection => subject != null or rejection == null,
            };
        }
    };
    const rules = [_]struct { name: []const u8, rule: Rule }{
        .{ .name = "bash", .rule = .with_a_label_or_no_rejection },
        .{ .name = "shell", .rule = .with_a_label_or_no_rejection },
        .{ .name = "curr_time", .rule = .unless_the_tool_was_unknown },
        .{ .name = "find_tools", .rule = .always },
        .{ .name = "configure_mcp_server", .rule = .unless_the_tool_was_unknown },
        .{ .name = "list_mcp_servers", .rule = .unless_the_tool_was_unknown },
        .{ .name = "list_models", .rule = .unless_the_tool_was_unknown },
        .{ .name = "message_agent", .rule = .with_a_subject_or_no_rejection },
        .{ .name = "read_image", .rule = .unless_rejected },
        .{ .name = "read_transcript", .rule = .always },
        .{ .name = "search_sessions", .rule = .with_a_label },
        .{ .name = "skill", .rule = .always },
        .{ .name = "start_agent", .rule = .unless_the_tool_was_unknown },
        .{ .name = "stop_action", .rule = .unless_the_tool_was_unknown },
        .{ .name = "timer", .rule = .unless_rejected },
        .{ .name = "watch_github", .rule = .unless_rejected },
        .{ .name = "watch_github_pr", .rule = .unless_rejected },
        .{ .name = "web_search", .rule = .with_a_label },
        .{ .name = "mcp__docs__find", .rule = .with_a_label },
        .{ .name = "app_tool", .rule = .with_a_label },
    };
    comptime {
        for (std.meta.fieldNames(std.meta.Tag(Call))) |tool| {
            for (rules) |entry| {
                if (std.mem.eql(u8, entry.name, tool)) break;
            } else @compileError("no serving rule for " ++ tool);
        }
    }
    for (rules) |entry| {
        for ([_]?tool_proposal.Rejection{ null, .unknown_tool, .invalid_arguments }) |rejection| {
            for ([_]?[]const u8{ null, "Saved words" }) |label| for ([_]?[]const u8{ null, "k7m2qx" }) |subject| {
                const facts: Facts = .{ .name = entry.name, .rejection = rejection, .label = label, .subject = subject };
                const expected = entry.rule.serves(rejection, label, subject);
                errdefer std.debug.print("name={s} rejection={s} label={s} subject={s}\n", .{
                    entry.name,
                    if (rejection) |value| @tagName(value) else "none",
                    label orelse "none",
                    subject orelse "none",
                });
                try std.testing.expectEqual(expected, served(std.meta.stringToEnum(std.meta.Tag(Call), entry.name), facts));
                const line = try of(facts);
                try std.testing.expectEqual(expected, line != null);
                if (line) |shown| try std.testing.expect(shown.valid());
            };
        }
    }
    for ([_]?tool_proposal.Rejection{ null, .unknown_tool, .invalid_arguments }) |rejection| {
        const line = (try of(.{ .name = "mcp__docs__find", .label = "mcp__docs__find", .rejection = rejection })).?;
        var out: [2 * max_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try line.writePlain(&writer);
        try std.testing.expectEqualStrings("mcp__docs__find", writer.buffered());
    }
}

const std = @import("std");
const duration_text = @import("duration_text.zig");
const more_lines = @import("more_lines.zig");
const Caps = @import("terminal.zig").Caps;
const tool_fold = @import("tool_fold.zig");
const tool_input = @import("tool_input.zig");
const bash_display = @import("bash_display.zig");
const client = @import("client.zig");
const protocol_reply = @import("protocol_reply.zig");
const protocol = @import("protocol.zig");
const activity_read = @import("activity_read.zig");
const FeedRole = @import("activity_window.zig").FeedRole;
const content_value = @import("content_value.zig");
const value_reads = @import("value_reads.zig");
const Text = @import("TerminalText.zig");
const row_text = @import("testing/row_text.zig");
const Renderer = @import("AnswerRenderer.zig");
pub const Destination = Renderer.Destination;
const tools = @import("tools.zig");
const tool_record = @import("tool_record.zig");
const failure_class = @import("failure_class.zig");
const marks = @import("marks.zig");
const tool_presentation = @import("tool_presentation.zig");
const saved_label = @import("saved_label.zig");
const work_line = @import("work_line.zig");
const unicode = @import("terminal_unicode");

pub const Style = enum {
    user,
    quiet,
    attention,
    failure,
    normal,

    fn fromTone(tone: marks.Tone) Style {
        return switch (tone) {
            .ink => .user,
            .normal => .normal,
            .quiet => .quiet,
            .attention => .attention,
            .failure => .failure,
        };
    }

    pub fn code(self: Style, colour: bool) []const u8 {
        if (!colour) return "";
        return switch (self) {
            .user => "\x1b[94m",
            .quiet => "\x1b[90m",
            .attention => "\x1b[33m",
            .failure => "\x1b[91m",
            .normal => "\x1b[39m",
        };
    }
};

pub const Mark = struct {
    pub const body = "\x1b[2m";
    pub const summary = "\x1b[2;8m";
    pub const sidenote = "\x1b[8m";
    pub const reset = "\x1b[0m";
};

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(time: *const c_long, result: *Tm) ?*Tm;

extern "c" fn mktime(time: *Tm) c_long;

pub fn localMidnights(second: u64) [4]u64 {
    const utc = second - second % 86400;
    var result = [4]u64{ utc +| 86400, utc, utc -| 86400, utc -| 7 * 86400 };
    const time = std.math.cast(c_long, second) orelse return result;
    var local: Tm = undefined;
    if (localtime_r(&time, &local) == null) return result;
    for ([_]c_int{ 1, 0, -1, -7 }, &result) |offset, *start| {
        var date = local;
        date.hour = 0;
        date.min = 0;
        date.sec = 0;
        date.mday += offset;
        date.isdst = -1;
        start.* = @intCast(@max(0, mktime(&date)));
    }
    return result;
}

test "sidebar local calendar rolls the group boundaries forward at midnight" {
    const now = 1_800_000_000;
    const days = localMidnights(now);
    try std.testing.expect(days[1] <= now and now < days[0]);
    try std.testing.expect(days[3] < days[2] and days[2] < days[1]);
    const next = localMidnights(days[0]);
    try std.testing.expectEqual(days[0], next[1]);
    try std.testing.expectEqual(days[1], next[2]);
}

pub fn clock(second: u64, buffer: *[5]u8) ?[]const u8 {
    const time = std.math.cast(c_long, second) orelse return null;
    var local: Tm = undefined;
    if (localtime_r(&time, &local) == null) return null;
    return std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(local.hour)), @as(u8, @intCast(local.min)) }) catch unreachable;
}

pub fn userPrefix(sink: anytype, admitted_at: u64) !void {
    var buffer: [5]u8 = undefined;
    const time = clock(admitted_at, &buffer) orelse return;
    try sink.feed(Mark.sidenote);
    try sink.feed(time);
    try sink.feed(Mark.reset);
}

test "peer Message headers name the sender on one dim line with time concealed" {
    const Sink = struct {
        bytes: [1024]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    var saved: [256:0]u8 = undefined;
    const previous: ?[:0]const u8 = if (getenv("TZ")) |value| copy: {
        const zone = std.mem.span(value);
        if (zone.len > saved.len) return error.SkipZigTest;
        @memcpy(saved[0..zone.len], zone);
        saved[zone.len] = 0;
        break :copy saved[0..zone.len :0];
    } else null;
    defer {
        _ = if (previous) |value| setenv("TZ", value, 1) else unsetenv("TZ");
        tzset();
    }
    try std.testing.expectEqual(@as(c_int, 0), setenv("TZ", "UTC0", 1));
    tzset();
    var peer: protocol.NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    const S = Mark.summary;
    const N = Mark.sidenote;
    const R = Mark.reset;
    const L = peerLink;
    var sink: Sink = .{};
    try peerLine(&sink, peer, 1_800_000_000);
    try std.testing.expectEqualStrings(S ++ "← Received message from " ++ comptime L("9f8e7d", "9f8e7d") ++ N ++ "08:00" ++ R ++ "\n", sink.bytes[0..sink.length]);
    var named = peer;
    try named.label.set("Review\x1b[2m the WAL");
    var group: Sink = .{};
    try peerLine(&group, named, 1_800_000_000);
    try std.testing.expectEqualStrings(S ++ "← Received message from " ++ comptime L("9f8e7d", "Review\\x1b[2m the WAL") ++ N ++ "08:00" ++ R ++ "\n", group.bytes[0..group.length]);
}

fn peerLink(comptime id: []const u8, comptime name: []const u8) []const u8 {
    return Text.link_open ++ Text.session_link ++ id ++ Text.link_end ++ "\x1b[4m" ++ name ++ Text.link_close ++ Mark.reset ++ Mark.summary;
}

pub const peer_prefix = "← Received message from ";

pub fn peerLine(sink: anytype, peer: protocol.NamedPeer, admitted_at: u64) !void {
    try sink.feed(Mark.summary);
    try sink.feed(peer_prefix);
    try peerName(sink, peer, Mark.summary);
    var buffer: [5]u8 = undefined;
    if (clock(admitted_at, &buffer)) |time| {
        try sink.feed(Mark.sidenote);
        try sink.feed(time);
    }
    try sink.feed(Mark.reset ++ "\n");
}

fn peerName(sink: anytype, peer: protocol.NamedPeer, resume_style: []const u8) !void {
    const id = peer.session.slice();
    const linked = id.len != 0 and for (id) |byte| {
        if (byte <= ' ' or byte >= 0x7f or byte == '\\') break false;
    } else true;
    if (linked) {
        try sink.feed(Text.link_open ++ Text.session_link);
        try sink.feed(id);
        try sink.feed(Text.link_end ++ "\x1b[4m");
    }
    var escaped: Escaped(@TypeOf(sink)) = .{ .sink = sink, .text = .{ .mode = .label } };
    try escaped.feed(peer.name());
    try escaped.finish();
    if (linked) {
        try sink.feed(Text.link_close ++ Mark.reset);
        try sink.feed(resume_style);
    }
}

pub const Collapsed = struct {
    position: u64,
    ordinal: u64,
    content: content_value.Value,
    part: ?tool_fold.Side = null,

    pub fn at(self: Collapsed) value_reads.At {
        return .{ .position = self.position, .ordinal = self.ordinal };
    }
};

pub fn writeCollapsed(sink: anytype, value: Collapsed, bytes: []const u8) !void {
    std.debug.assert(std.mem.startsWith(u8, bytes, Mark.summary) and @import("ConversationViewport.zig").startsWithMark(bytes[Mark.summary.len..]));
    if (comptime std.meta.hasMethod(@TypeOf(sink), "collapsedSummary")) {
        try sink.collapsedSummary(value, bytes);
    } else try sink.feed(bytes);
}

pub const collapse_bytes = 1024;
const collapse_nonblank = 4;
const collapse_lines = 12;
const preview_lines = 2;
const preview_bytes = 200;

fn blank(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r';
}

pub fn UserBody(comptime Sink: type) type {
    return struct {
        const Self = @This();
        const Target = if (@typeInfo(Sink) == .pointer) Sink else *Sink;
        out: Sink,
        escaped: Escaped(Target),
        markdown: ?*Answer(Target) = null,
        length: u64,
        whole: bool,
        received: u64 = 0,
        small: [collapse_bytes]u8 = undefined,
        line: [256]u8 = undefined,
        line_bytes: u64 = 0,
        line_blank: bool = true,
        shown: usize = 0,
        nonblank: u64 = 0,

        pub fn init(self: *Self, sink: Sink, length: u64, whole: bool) !void {
            self.* = .{ .out = sink, .escaped = undefined, .length = length, .whole = whole };
            self.escaped = .{ .sink = self.output(), .text = .{ .mode = .multiline }, .authored = true };
            try self.output().feed(Mark.body);
        }

        fn output(self: *Self) Target {
            return if (@typeInfo(Sink) == .pointer) self.out else &self.out;
        }

        fn writeText(self: *Self, bytes: []const u8) !void {
            if (self.markdown) |answer| return answer.feed(bytes);
            try self.escaped.feed(bytes);
        }

        fn finishText(self: *Self) !void {
            if (self.markdown) |answer| return answer.finish();
            try self.escaped.finish();
        }

        pub fn feed(self: *Self, bytes: []const u8) anyerror!void {
            self.received += bytes.len;
            if (self.received > self.length) return error.ContentLengthMismatch;
            if (self.whole) return self.writeText(bytes);
            if (self.length <= collapse_bytes) {
                @memcpy(self.small[self.received - bytes.len ..][0..bytes.len], bytes);
                return;
            }
            try self.scan(bytes);
        }

        pub fn finish(self: *Self) anyerror!bool {
            return self.finishTarget(null);
        }

        pub fn finishMessage(self: *Self, target: ?Collapsed) anyerror!bool {
            return self.finishTarget(target);
        }

        fn endsInCode(self: *const Self) bool {
            const answer = self.markdown orelse return false;
            return answer.renderer.destination == .viewport and answer.renderer.endsInCode();
        }

        fn finishTarget(self: *Self, target: ?Collapsed) anyerror!bool {
            if (self.received != self.length) return error.ContentLengthMismatch;
            var collapsed = false;
            if (self.whole) {
                try self.finishText();
                if (target) |value| {
                    if (!self.endsInCode()) try Text.writeBody(self.output(), "\n");
                    try writeCollapsed(self.output(), value, Mark.summary ++ more_lines.mark ++ " show less" ++ Mark.reset);
                    try self.output().feed(Mark.reset);
                    collapsed = true;
                }
            } else if (self.length <= collapse_bytes and !collapses(self.small[0..self.length])) {
                try self.writeText(self.small[0..beforeBlankLines(self.small[0..self.length])]);
                try self.finishText();
            } else {
                if (self.length <= collapse_bytes) try self.scan(self.small[0..self.length]);
                try self.endLine();
                try self.finishText();
                const code = self.endsInCode();
                if (self.shown != 0 and !code) try Text.writeBody(self.output(), "\n");
                var count: [96]u8 = undefined;
                const hidden = self.nonblank - self.shown;
                var line: [more_lines.max_marker_bytes]u8 = undefined;
                const label = if (code) more_lines.mark ++ " Show full code" else if (hidden == 0) more_lines.mark else more_lines.marker(&line, hidden);
                const summary = try std.fmt.bufPrint(&count, Mark.summary ++ "{s}" ++ Mark.reset, .{label});
                if (target) |value| {
                    try writeCollapsed(self.output(), value, summary);
                    try self.output().feed(Mark.reset);
                } else try self.output().feed(summary);
                collapsed = true;
            }
            if (!collapsed) try self.output().feed(Mark.reset);
            return collapsed;
        }

        fn scan(self: *Self, bytes: []const u8) !void {
            for (bytes) |byte| {
                if (byte == '\n') {
                    try self.endLine();
                    continue;
                }
                if (!blank(byte)) self.line_blank = false;
                if (self.shown == preview_lines) continue;
                if (self.line_bytes < self.line.len) {
                    self.line[@intCast(self.line_bytes)] = byte;
                } else if (self.markdown) |answer| {
                    if (self.line_bytes == self.line.len) self.scanPreview(&self.line);
                    answer.renderer.previewSource(&.{byte}, 0);
                }
                self.line_bytes += 1;
            }
        }

        fn previewCut(bytes: []const u8) usize {
            return if (bytes.len <= preview_bytes) bytes.len else graphemeCut(bytes, preview_bytes);
        }

        fn scanPreview(self: *Self, bytes: []const u8) void {
            if (self.markdown) |answer| answer.renderer.previewSource(bytes, previewCut(bytes));
        }

        fn endLine(self: *Self) !void {
            defer {
                self.line_bytes = 0;
                self.line_blank = true;
            }
            if (self.line_blank) return;
            self.nonblank += 1;
            if (self.shown == preview_lines) return;
            const kept = self.line[0..@intCast(@min(self.line_bytes, self.line.len))];
            if (self.line_bytes <= self.line.len) self.scanPreview(kept);
            if (self.markdown) |answer| answer.renderer.previewSource("\n", 0);
            if (self.shown != 0) try self.writeText("\n");
            self.shown += 1;
            const cut = previewCut(kept);
            try self.writeText(kept[0..cut]);
            if (cut != kept.len) {
                const ellipsis = @import("first_line.zig").ellipsis;
                if (self.markdown) |answer| {
                    try answer.feed(ellipsis);
                } else {
                    try self.escaped.finish();
                    try self.output().feed(Mark.reset ++ Mark.summary ++ ellipsis ++ Mark.reset ++ Mark.body);
                }
            }
        }
    };
}

fn collapses(bytes: []const u8) bool {
    var nonblank: usize = 0;
    var first: ?usize = null;
    var last: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var index: usize = 0;
    while (lines.next()) |line| : (index += 1) {
        for (line) |byte| {
            if (blank(byte)) continue;
            nonblank += 1;
            if (first == null) first = index;
            last = index;
            break;
        }
    }
    return nonblank > collapse_nonblank or (first != null and last - first.? + 1 > collapse_lines);
}

fn beforeBlankLines(bytes: []const u8) usize {
    var end: usize = 0;
    var start: usize = 0;
    while (start <= bytes.len) {
        const stop = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        for (bytes[start..stop]) |byte| if (!blank(byte)) {
            end = stop;
            break;
        };
        start = stop + 1;
    }
    return end;
}

fn graphemeCut(bytes: []const u8, limit: usize) usize {
    var cut: usize = 0;
    var clusters = unicode.graphemeIterator(bytes);
    while (clusters.next()) |cluster| {
        if (cluster.start + cluster.len > limit) break;
        cut = cluster.start + cluster.len;
    }
    return cut;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn tzset() void;

test "a Message's time is the local hour and minute of its Host second" {
    var saved: [256:0]u8 = undefined;
    const previous: ?[:0]const u8 = if (getenv("TZ")) |value| copy: {
        const zone = std.mem.span(value);
        if (zone.len > saved.len) return error.SkipZigTest;
        @memcpy(saved[0..zone.len], zone);
        saved[zone.len] = 0;
        break :copy saved[0..zone.len :0];
    } else null;
    defer {
        _ = if (previous) |value| setenv("TZ", value, 1) else unsetenv("TZ");
        tzset();
    }
    var buffer: [5]u8 = undefined;
    for ([_]struct { zone: [*:0]const u8, time: []const u8 }{
        .{ .zone = "UTC0", .time = "08:00" },
        .{ .zone = "IST-5:30", .time = "13:30" },
        .{ .zone = "PST8", .time = "00:00" },
    }) |case| {
        try std.testing.expectEqual(@as(c_int, 0), setenv("TZ", case.zone, 1));
        tzset();
        try std.testing.expectEqualStrings(case.time, clock(1_800_000_000, &buffer).?);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), clock(std.math.maxInt(u64), &buffer));
}

fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    comptime {
        var result: [text.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(result[index * text.len ..][0..text.len], text);
        const final = result;
        return &final;
    }
}

test "folded code previews offer expansion and only expanded blocks carry a copy target" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
    };
    for ([_][]const u8{ "\n", "intro\n" }) |start| for ([_]bool{ false, true }) |whole| {
        var storage: [256]u8 = undefined;
        const input = try std.fmt.bufPrint(&storage, "{s}> ```zig\n> first\n>\n> second\n> third\n> ```", .{start});
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var sink: Sink = .{ .out = &output.writer };
        var answer: Answer(*Sink) = undefined;
        answer.init(&sink, "", false, .{ .viewport = .wcwidth });
        var body: UserBody(*Sink) = undefined;
        try body.init(&sink, input.len, whole);
        body.markdown = &answer;
        for (input) |byte| try body.feed(&.{byte});
        _ = try body.finish();
        var marker: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&marker);
        try (Text.CodeHeader{ .line = if (whole) 1 else null, .language = "zig" }).write(&writer);
        const shown = output.written();
        try std.testing.expect(std.mem.indexOf(u8, shown, writer.buffered()) != null);
        try std.testing.expectEqual(!whole, std.mem.indexOf(u8, shown, "Show full code") != null);
        try std.testing.expectEqual(whole or start.len == 1, std.mem.indexOf(u8, shown, "first") != null);
        try std.testing.expectEqual(whole, std.mem.indexOf(u8, shown, "third") != null);
    };
}

test "shared message Markdown preserves user folds and leaves tool data literal at narrow and wide widths" {
    const vaxis = @import("vaxis");
    const Viewport = @import("ConversationViewport.zig");
    const Sink = struct {
        document: Viewport.Sized(4096, true) = .{},
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
        pub fn body(self: *@This(), bytes: []const u8) !void {
            try self.feed(Text.body_on);
            try self.feed(bytes);
            try self.feed(Text.body_off);
        }
    };
    const source = "**bold**\n*em* `code`\nthree\nfour\n[docs](https://example.org)";
    const target: Collapsed = .{ .position = 7, .ordinal = 0, .content = .{ .text = .{ .length = source.len, .digest = @splat(1) } } };
    for ([_]u16{ 12, 80 }) |width| for ([_]bool{ false, true }) |opened| for ([_]bool{ false, true }) |user| {
        var sink: Sink = .{};
        var folded: UserBody(*Sink) = undefined;
        var answer: Answer(*Sink) = undefined;
        if (user) try sink.feed(Text.user_message_on);
        try folded.init(&sink, source.len, opened);
        if (user) {
            answer.init(&sink, "", true, .{ .viewport = .wcwidth });
            folded.markdown = &answer;
        }
        for (0..source.len) |i| try folded.feed(source[i..][0..1]);
        try std.testing.expect(try folded.finishMessage(target));
        try sink.feed("\n");
        if (user) try sink.feed(Text.user_message_off);
        try sink.document.prepare();
        const text = try sink.document.messageText(std.testing.allocator, 0, sink.document.text().len);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.startsWith(u8, text, if (user) "bold\nem code\n" else "**bold**\n*em* `code`\n"));
        try std.testing.expectEqual(opened, std.mem.indexOf(u8, text, "docs") != null);
        try std.testing.expectEqual(opened and !user, std.mem.indexOf(u8, text, "https://example.org") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, if (opened) "┄ show less" else "┄ 3 more lines") != null);
        var cells: [80 * 24]vaxis.Cell = @splat(.{});
        var screen: vaxis.Screen = .{ .width = width, .height = 24, .width_method = .unicode, .buf = &cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 24, .screen = &screen };
        const drawn = sink.document.draw(window, .{}, true, true, .{}, .{});
        try std.testing.expect(drawn.rows >= 3);
        var emphasized = false;
        for (cells[0 .. @as(usize, width) * 24]) |cell| {
            if (!cell.style.italic) continue;
            try std.testing.expect(std.mem.eql(u8, cell.char.grapheme, "e") or std.mem.eql(u8, cell.char.grapheme, "m"));
            emphasized = true;
        }
        try std.testing.expectEqual(user, emphasized);
    };
}

test "shared message Markdown keeps a leading table inside the timestamped user band" {
    const Viewport = @import("ConversationViewport.zig");
    const vaxis = @import("vaxis");
    const Sink = struct {
        document: Viewport.Sized(1024, true) = .{},
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
    };
    var sink: Sink = .{};
    try sink.feed(Text.user_message_on);
    try userPrefix(&sink, 1);
    try sink.feed(Mark.body ++ Text.body_on);
    var answer: Answer(*Sink) = undefined;
    answer.init(&sink, "", true, .{ .viewport = .wcwidth });
    try answer.feed("| A | B |\n| --- | --- |\n| 1 | 2 |");
    try answer.finish();
    try sink.feed("\n" ++ Text.body_off ++ Mark.reset ++ Text.user_message_off);
    try sink.document.prepare();
    try std.testing.expectEqual(@as(?usize, 5), sink.document.tableStart(0));
    try std.testing.expect(sink.document.saidAt(0) == .sent);
    for ([_]u16{ 20, 80 }) |width| {
        var cells: [80 * 12]vaxis.Cell = @splat(.{});
        var screen: vaxis.Screen = .{ .width = width, .height = 12, .width_method = .unicode, .buf = &cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 12, .screen = &screen };
        const drawn = sink.document.draw(window, .{}, true, true, .{}, .{ .user_band = .{ .index = 42 } });
        try std.testing.expectEqual(@as(usize, 7), drawn.rows);
        var found = false;
        for (cells[0 .. @as(usize, width) * 12]) |cell| {
            if (!std.mem.eql(u8, cell.char.grapheme, "2")) continue;
            try std.testing.expectEqual(vaxis.Color{ .index = 42 }, cell.style.bg);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "a long user Message opened in place shows all of its lines and ends in the mark that closes it" {
    const Sink = struct {
        bytes: [4096]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const text = "1\n2\n3\n4\n5\n6";
    const target: Collapsed = .{ .position = 7, .ordinal = 0, .content = .{ .text = .{ .length = text.len, .digest = @splat(1) } } };
    for ([_]bool{ false, true }) |opened| {
        var sink: Sink = .{};
        var body: UserBody(*Sink) = undefined;
        try body.init(&sink, text.len, opened);
        try body.feed(text);
        try std.testing.expect(try body.finishMessage(target));
        const shown = sink.bytes[0..sink.length];
        try std.testing.expectEqual(opened, std.mem.indexOf(u8, shown, "6") != null);
        try std.testing.expectEqual(opened, std.mem.indexOf(u8, shown, "┄ show less") != null);
        try std.testing.expectEqual(!opened, std.mem.indexOf(u8, shown, "┄ 4 more lines") != null);
    }
}

test "a long user Message shows two non-blank lines and what it hides" {
    const Sink = struct {
        bytes: [4096]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const B = Mark.body;
    const S = Mark.summary;
    const R = Mark.reset;
    const cut = R ++ S ++ "…" ++ R ++ B;
    const a = @as([255]u8, @splat('a'));
    const x = @as([1100]u8, @splat('x'));
    const lines = comptime repeat("line\n", 29) ++ "line";
    const five = comptime repeat("\n", 5);
    const six = comptime repeat("\n", 6);
    const twenty = comptime repeat("\n", 20);
    const more = comptime repeat("\nline", 29);
    const Case = struct { input: []const u8, whole: bool = false, output: []const u8 };
    for ([_]Case{
        .{ .input = a ++ "\n" ++ a ++ "\n" ++ a ++ "\n" ++ a ++ "a", .output = B ++ a ++ "\n" ++ a ++ "\n" ++ a ++ "\n" ++ a ++ "a" ++ R },
        .{ .input = "1\n2\n3\n4\n5", .output = B ++ "1\n2\n" ++ S ++ "┄ 3 more lines" ++ R },
        .{ .input = "a" ++ six ++ "b" ++ five ++ "c", .output = B ++ "a" ++ six ++ "b" ++ five ++ "c" ++ R },
        .{ .input = "a" ++ six ++ "b" ++ six ++ "c", .output = B ++ "a\nb\n" ++ S ++ "┄ 1 more line" ++ R },
        .{ .input = twenty ++ "a\n \t\r\n", .output = B ++ twenty ++ "a" ++ R },
        .{ .input = "a\r\n", .output = B ++ "a\\x0d" ++ R },
        .{ .input = x[0..1025], .output = B ++ x[0..200] ++ cut ++ "\n" ++ S ++ "┄" ++ R },
        .{ .input = "\x01" ++ a[0..197] ++ "😀" ++ x[0..900], .output = B ++ "\\x01" ++ a[0..197] ++ cut ++ "\n" ++ S ++ "┄" ++ R },
        .{ .input = a[0..199] ++ "e\u{301}" ++ x[0..900], .output = B ++ a[0..199] ++ cut ++ "\n" ++ S ++ "┄" ++ R },
        .{ .input = a[0..200] ++ "\n" ++ x[0..900], .output = B ++ a[0..200] ++ "\n" ++ x[0..200] ++ cut ++ "\n" ++ S ++ "┄" ++ R },
        .{ .input = "\n \nfirst\n\nsecond\nthird\n" ++ x ++ "\n\n", .output = B ++ "first\nsecond\n" ++ S ++ "┄ 2 more lines" ++ R },
        .{ .input = lines, .whole = true, .output = B ++ "line" ++ more ++ R },
    }) |case| {
        for ([_]usize{ 0, 1, case.input.len / 2, case.input.len }) |split| {
            var sink: Sink = .{};
            var body: UserBody(*Sink) = undefined;
            try body.init(&sink, case.input.len, case.whole);
            try body.feed(case.input[0..split]);
            try body.feed(case.input[split..]);
            try std.testing.expectEqual(std.mem.indexOf(u8, case.output, "┄") != null, try body.finish());
            try std.testing.expectEqualStrings(case.output, sink.bytes[0..sink.length]);
        }
    }
    var sink: Sink = .{};
    var body: UserBody(*Sink) = undefined;
    try body.init(&sink, 3, false);
    try std.testing.expectError(error.ContentLengthMismatch, body.feed("abcd"));
}

fn toolState(presentation: protocol.ToolPresentation) struct { mark: marks.Mark, glyph: []const u8, suffix: []const u8, style: Style } {
    const suffix: []const u8 = switch (presentation.code) {
        inline else => |code| if (comptime code.words()) |words| " · " ++ words else "",
    };
    const mark = markOf(presentation.sign);
    const shown = marks.marks.get(mark);
    return .{ .mark = mark, .glyph = shown.unicode, .suffix = suffix, .style = Style.fromTone(shown.tone) };
}

fn markOf(sign: protocol.ToolPresentation.Sign) marks.Mark {
    return switch (sign) {
        .needs_you => .needs_you,
        .active => .active,
        .finished => .finished,
        .sent => .sent,
        .failed => .failed,
        .stopped => .stopped,
    };
}

test "list rows share chat heading marks except unmarked finished Sessions" {
    const overview = @import("overview_view.zig");
    const Case = struct {
        mark: marks.Mark,
        state: overview.WorkState,
        colour: overview.Colour,
        tool: ?protocol.ToolPresentation.Code,
    };
    const cases = [_]Case{
        .{ .mark = .needs_you, .state = .{ .approval = .{ .since = 1 } }, .colour = .attention, .tool = .pending_permission },
        .{ .mark = .active, .state = .{ .working = .{ .since = 1 } }, .colour = .ink, .tool = .unresolved },
        .{ .mark = .queued, .state = .{ .pending = .{ .since = 1 } }, .colour = .quiet, .tool = null },
        .{ .mark = .waiting, .state = .{ .idle = .{ .since = 1 } }, .colour = .normal, .tool = null },
        .{ .mark = .finished, .state = .{ .finished = .{ .since = 1 } }, .colour = .mark, .tool = .succeeded },
        .{ .mark = .failed, .state = .{ .failed = .{ .since = 1, .code = .{}, .resets_at = null } }, .colour = .failure, .tool = .failed },
        .{ .mark = .stopped, .state = .{ .stopped = .{ .since = 1, .cause = .stop } }, .colour = .normal, .tool = .denied },
    };
    const Sink = struct {
        bytes: [128]u8 = undefined,
        length: usize = 0,

        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    try std.testing.expect(overview.Mark == marks.Mark);
    var seen: std.enums.EnumSet(marks.Mark) = .empty;
    for (cases) |case| {
        seen.insert(case.mark);
        const shared = marks.marks.get(case.mark);
        var state: overview.State = undefined;
        const storage: *overview.Storage = try .create(std.testing.allocator);
        defer storage.destroy(std.testing.allocator);
        state.init(storage, .{ .home = "/home" });
        try overview.testPolling(&state, 100_000, .{ .instance = @splat(7), .started_at = 1, .slots = 1, .slots_in_use = 0 });
        _ = try overview.step(&state, .{ .list = .{ .page = .{
            .rows = &.{.{ .reference = "k7m2qx".*, .read_version = .{ .instance = @splat(7), .generation = 1 }, .state_change_at = 1, .subtree_state_change_at = 1, .descendant_count = 0, .descendant_needs_you_count = 0, .provider = @import("connection.zig").Name.parse("codex").?, .label = "Work", .state = case.state, .first = .{ .position = 1, .admission = 1, .sender = null, .content = .{ .text = .{ .length = 4, .digest = @splat(1) } } } }},
            .answer = .{ .delta = .full, .since = .{ .instance = @splat(7), .generation = 1 } },
        } } });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_]bool{ true, false }) |unicode_script| {
            const caps: Caps = .{ .unicode = unicode_script, .depth = .none };
            try std.testing.expect(!overview.Lines.spins(&state, 0, caps));
            const row = (try overview.Lines.at(arena.allocator(), &state, 0, 80, caps, 4)).?.segments;
            try std.testing.expectEqualStrings(" ", row[0].text);
            const list_mark = if (case.state == .finished) marks.marks.get(.none) else shared;
            try std.testing.expectEqualStrings(if (unicode_script) list_mark.unicode else list_mark.ascii, row[1].text);
            try std.testing.expectEqual(case.colour, row[1].style.colour);
        }
        if (case.tool) |code| {
            var heading: Sink = .{};
            try toolHeading(.{ .line = null, .code = code, .sign = tool_presentation.signOf(code, .done), .publication_position = null }, &heading, false);
            const shown = row_text.visible(heading.bytes[0..heading.length]);
            const end = std.mem.indexOfScalar(u8, shown, ' ').?;
            try std.testing.expectEqualStrings(shared.unicode, shown[0..end]);
        }
    }
    var states: std.enums.EnumSet(marks.Mark) = .full;
    states.remove(.newer);
    states.remove(.none);
    states.remove(.sent);
    try std.testing.expect(seen.eql(states));
}

fn leader(sink: anytype, mark: marks.Mark, glyph: []const u8, colour: bool) !void {
    try sink.feed(if (mark == .needs_you) Text.quoted_leader_on else Text.leader_on);
    try sink.feed(Style.fromTone(marks.marks.get(mark).tone).code(colour));
    try sink.feed(glyph);
    try sink.feed(Text.leader_off);
    try sink.feed(Style.normal.code(colour));
}

pub fn toolHeading(presentation: protocol.ToolPresentation, sink: anytype, colour: bool) !void {
    return toolHeadingWith(presentation, sink, colour, null);
}

fn toolExplanation(failure: ?ErrorCopy) ?ErrorCopy {
    const copy = failure orelse return null;
    const row = copy.explanation.row orelse return copy;
    const evidence = row.evidence orelse return copy;
    if (!row.settled or row.claimed or row.retry_due_ms != null) return copy;
    switch (evidence.capture) {
        .unknown, .inapplicable, .empty, .complete => {},
        else => return copy,
    }
    const plain: @TypeOf(evidence) = .{ .primary = .{ .effect = .answered }, .capture = evidence.capture };
    return if (std.meta.eql(evidence, plain)) null else copy;
}

fn toolHeadingWith(presentation: protocol.ToolPresentation, sink: anytype, colour: bool, failure: ?ErrorCopy) !void {
    const state = toolState(presentation);
    try leader(sink, state.mark, state.glyph, colour);
    try sink.feed(" ");
    var indented: Indented(@TypeOf(sink)) = .{ .sink = sink };
    try writeLine(&indented, presentation.line, Mark.summary);
    if (toolExplanation(failure)) |copy| {
        var buffer: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try copy.explanation.write(&writer, .conversation);
        try indented.feed(" · ");
        try indented.feed(writer.buffered());
    } else try indented.feed(state.suffix);
    try indented.finish();
    try sink.feed("\n");
}

fn writeLine(sink: anytype, line: ?protocol.ToolLine, resume_style: []const u8) !void {
    const shown = line orelse {
        var escaped: Escaped(@TypeOf(sink)) = .{ .sink = sink, .text = .{ .mode = .label } };
        try escaped.feed(saved_label.fallback_words);
        try escaped.finish();
        return;
    };
    var walk = shown.parts();
    while (walk.next()) |part| switch (part) {
        .words => |words| {
            var escaped: Escaped(@TypeOf(sink)) = .{ .sink = sink, .text = .{ .mode = .label } };
            try escaped.feed(words);
            try escaped.finish();
        },
        .peer => |peer| try peerName(sink, peer.*, resume_style),
    };
}

pub const Live = struct {
    pub const Entry = protocol.CallActivity.Entry;
    entries: [protocol.CallActivity.max_entries]Entry = undefined,
    count: usize = 0,
    total: u64 = 0,

    pub fn init(facts: protocol.CallActivity) Live {
        return .{ .entries = facts.entries, .count = facts.count, .total = facts.total };
    }

    pub const line_bytes = Text.max_bytes_per_byte * protocol.max_tool_description_bytes + 96;
    comptime {
        std.debug.assert(marks.marks.get(.active).unicode.len + " ".len + work_line.max_clock_bytes <= line_bytes - Text.max_bytes_per_byte * protocol.max_tool_description_bytes);
    }

    pub fn line(self: *const Live, index: usize, buffer: *[line_bytes]u8, running: []const u8) ![]const u8 {
        const entry = self.entries[index];
        const state = toolState(entry.presentation);
        var writer = std.Io.Writer.fixed(buffer);
        try writer.print("{s} ", .{state.glyph});
        var text: Text = .{ .mode = .label };
        if (entry.presentation.line) |shown| {
            var walk = shown.parts();
            while (walk.next()) |part| try text.feed(&writer, switch (part) {
                .words => |words| words,
                .peer => |peer| peer.name(),
            });
        } else try text.feed(&writer, saved_label.fallback_words);
        try text.finish(&writer);
        try writer.writeAll(state.suffix);
        try writer.writeAll(running);
        return writer.buffered();
    }

    pub fn style(self: *const Live, index: usize) Style {
        return toolState(self.entries[index].presentation).style;
    }
};

pub fn Indented(comptime Sink: type) type {
    return struct {
        sink: Sink,
        prefix: []const u8 = "  ",
        marks_empty: bool = false,
        line_start: bool = false,
        sgr: bool = false,
        pub fn feed(self: *@This(), bytes: []const u8) anyerror!void {
            try self.write(bytes, false);
        }
        pub fn body(self: *@This(), bytes: []const u8) anyerror!void {
            try self.write(bytes, true);
        }
        fn emit(self: *@This(), bytes: []const u8, authored: bool) !void {
            const sink = if (@typeInfo(Sink) == .pointer) self.sink else &self.sink;
            if (authored) try Text.writeBody(sink, bytes) else try sink.feed(bytes);
        }
        fn write(self: *@This(), bytes: []const u8, authored: bool) anyerror!void {
            var storage: [4096]u8 = undefined;
            var out = std.Io.Writer.fixed(&storage);
            for (bytes) |byte| {
                if (out.end == storage.len) {
                    try self.emit(out.buffered(), authored);
                    out.end = 0;
                }
                if (self.line_start and (byte != '\n' or self.marks_empty)) {
                    try self.emit(out.buffered(), authored);
                    out.end = 0;
                    try self.sink.feed(if (byte == '\n') std.mem.trimEnd(u8, self.prefix, " ") else self.prefix);
                    if (byte != '\n') self.line_start = false;
                }
                if (self.sgr or byte == 0x1b) {
                    self.sgr = byte != 'm';
                } else if (byte == '\n') self.line_start = true;
                try out.writeByte(byte);
            }
            if (out.end != 0) try self.emit(out.buffered(), authored);
        }
        pub fn finish(self: *@This()) !void {
            if (self.sgr) return error.IncompleteRenderedText;
            if (!self.marks_empty or !self.line_start) return;
            try self.sink.feed(std.mem.trimEnd(u8, self.prefix, " "));
            self.line_start = false;
        }
    };
}

test "hanging indentation survives split windows and trusted styles" {
    const Sink = struct {
        bytes: [128]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const input = "first\n\x1b[1msecond\x1b[0m\n\nthird";
    for (0..input.len + 1) |split| {
        var sink: Sink = .{};
        var presentation: Indented(*Sink) = .{ .sink = &sink };
        try presentation.feed(input[0..split]);
        try presentation.feed(input[split..]);
        try presentation.finish();
        try std.testing.expectEqualStrings("first\n  \x1b[1msecond\x1b[0m\n\n  third", sink.bytes[0..sink.length]);
    }
}

fn writeTimeLimit(out: anytype, milliseconds: u64) !void {
    var buffer: [duration_text.max_exact_bytes]u8 = undefined;
    return out.feed(duration_text.exactMs(&buffer, milliseconds));
}

pub const content_mark = Text.quoted_leader_on ++ "│" ++ Text.leader_off ++ " ";
const command_mark = Text.quoted_leader_on ++ "$" ++ Text.leader_off ++ " ";

pub const ActionTool = struct {
    name: protocol.Bounded(protocol.max_tool_name_bytes),
    description: protocol.Bounded(protocol.max_tool_description_bytes),
    server: ?protocol.Bounded(64) = null,

    pub fn runner(self: *const ActionTool) !tools.Runner {
        if (!protocol.validToolName(self.name.slice())) return error.InvalidObservation;
        if (self.server) |server| {
            if (!protocol.validToolName(server.slice())) return error.InvalidObservation;
            const record: tools.Record = .{ .name = self.name.slice(), .owner = .mcp, .server = server.slice() };
            return tool_record.runnerOf(&record);
        }
        return tool_record.storedRunner(self.name.slice()) orelse error.InvalidObservation;
    }
};

pub fn actionToolFromCapture(observed: *const protocol_reply.Current, io: std.Io, scratch: std.Io.File, action: u64) !?ActionTool {
    const Selection = struct {
        action: u64,
        selected: ?ActionTool = null,
        actionable: bool = false,
        pub fn visit(self: *@This(), attention: protocol_reply.Current.Attention) !void {
            switch (attention) {
                .actionable => |row| if (row.action.value == self.action) {
                    self.actionable = true;
                },
                .unresolved => |row| if (row.action.value == self.action and row.authorization.value == .pending) {
                    if (self.selected != null) return error.InvalidObservation;
                    const name = row.tool.name() orelse return;
                    var tool: ActionTool = .{ .name = .{}, .description = (row.presentation.value.line orelse return error.InvalidObservation).description() orelse return error.InvalidObservation };
                    try tool.name.set(name);
                    if (row.server.value) |server| {
                        tool.server = .{};
                        try tool.server.?.set(server.slice());
                    }
                    self.selected = tool;
                },
                else => {},
            }
        }
    };
    var selection: Selection = .{ .action = action };
    try observed.traverse(io, scratch, &selection);
    return if (selection.actionable) selection.selected else null;
}

fn actionToolWith(reads: client.SessionReads, action: u64, scratch: std.Io.File) !?ActionTool {
    const observed = try currentWith(reads, scratch);
    return actionToolFromCapture(&observed, reads.io(), scratch, action);
}

pub fn permission(requests: client.Requests, store: []const u8, session: []const u8, action: u64, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, workspace: []const u8) !bool {
    return permissionWith(client.SessionReads.selected(requests, store, session), action, scratch, sink, colour, unicode_script, workspace);
}

pub fn permissionWith(reads: client.SessionReads, action: u64, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, workspace: []const u8) !bool {
    const tool = try actionToolWith(reads, action, scratch) orelse return false;
    try permissionForToolWith(reads, action, scratch, sink, colour, unicode_script, &tool, workspace);
    return true;
}

fn permissionForToolWith(reads: client.SessionReads, action: u64, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, tool: *const ActionTool, workspace: []const u8) !void {
    const io = reads.io();
    try io.vtable.fileSeekTo(io.userdata, scratch, 0);
    try scratch.setLength(io, 0);
    var reply: client.ReplyBuffer = .{};
    const result = try reads.readActionArguments(action, scratch, &reply);
    if (result == .command) {
        const failure = reads.captureReadFailure(result.command) catch {
            try protocol_reply.checkCanonicalFailure(result.command);
            return error.ActionReadFailed;
        };
        if (failure.err() == error.CanonicalStoreFailure) return error.CanonicalStoreFailure;
        return error.ActionReadFailed;
    }
    return renderPermissionArguments(io, scratch, sink, colour, unicode_script, tool, workspace);
}

const ArgumentSource = struct {
    reader: *std.Io.Reader,
    pub fn peek(self: *@This()) !?u8 {
        return self.reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => null,
            else => return err,
        };
    }
    pub fn take(self: *@This()) !u8 {
        return self.reader.takeByte();
    }
};

pub fn renderPermissionArguments(io: std.Io, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, tool: *const ActionTool, workspace: []const u8) !void {
    switch (try tool.runner()) {
        .bash => return request(io, scratch, sink, colour, unicode_script, workspace),
        .core => {
            const row = tool_record.activeRow(tool.name.slice()) orelse return error.InvalidObservation;
            if (!tool_record.asksFirst(row.record)) return error.InvalidObservation;
        },
        .mcp, .read_image, .github_pr_watch, .timer, .app => {},
        .provider, .imported => return error.InvalidObservation,
    }
    return toolRequest(io, scratch, sink, colour, unicode_script, tool);
}

pub fn bashCommand(io: std.Io, scratch: std.Io.File, tool: *const ActionTool, buffer: []u8) !?[]const u8 {
    if (try tool.runner() != .bash) return null;
    var read_buffer: [4096]u8 = undefined;
    var reader = scratch.reader(io, &read_buffer);
    var source: ArgumentSource = .{ .reader = &reader.interface };
    const Leading = struct {
        bytes: []u8,
        len: usize = 0,
        pub fn writeAll(sink: *@This(), bytes: []const u8) !void {
            const kept = @min(sink.bytes.len - sink.len, bytes.len);
            @memcpy(sink.bytes[sink.len..][0..kept], bytes[0..kept]);
            sink.len += kept;
        }
    };
    var leading: Leading = .{ .bytes = buffer };
    const shown = tools.writeBashCommand(&source, &leading) catch |err| {
        if (tools.isBashDescriptorError(err)) return null;
        return err;
    };
    return if (shown) buffer[0..leading.len] else null;
}

fn permissionMark(sink: anytype, colour: bool, unicode_script: bool) !void {
    const mark = marks.marks.get(.needs_you);
    try leader(sink, .needs_you, if (unicode_script) mark.unicode else mark.ascii, colour);
}

fn toolRequest(io: std.Io, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, tool: *const ActionTool) !void {
    var buffer: [4096]u8 = undefined;
    var reader = scratch.reader(io, &buffer);
    try sink.feed("\n");
    try permissionMark(sink, colour, unicode_script);
    var indented: Indented(@TypeOf(sink)) = .{ .sink = sink };
    if (tool.description.len != 0) {
        try indented.feed(" ");
        var label: Escaped(@TypeOf(&indented)) = .{ .sink = &indented, .text = .{ .mode = .label } };
        try label.feed(tool.description.slice());
        try label.finish();
    }
    try indented.feed("\nTool: ");
    try indented.feed(tool.name.slice());
    if (tool.server) |server| {
        try indented.feed("\nServer: ");
        try indented.feed(server.slice());
    }
    try indented.feed("\nArguments:\n");
    var lines: Indented(*Indented(@TypeOf(sink))) = .{ .sink = &indented, .prefix = content_mark, .marks_empty = true, .line_start = true };
    var escaped: Escaped(@TypeOf(&lines)) = .{ .sink = &lines, .text = .{ .mode = .multiline } };
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try escaped.feed(bytes);
        reader.interface.toss(bytes.len);
    }
    try escaped.finish();
    try lines.finish();
    try indented.feed("\n");
    try indented.finish();
}

fn request(io: std.Io, scratch: std.Io.File, sink: anytype, colour: bool, unicode_script: bool, workspace: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var reader = scratch.reader(io, &buffer);
    var source: ArgumentSource = .{ .reader = &reader.interface };
    const arguments = try tools.inspectBashArguments(&source) orelse return error.InvalidBashArguments;
    try reader.seekTo(0);
    try sink.feed("\n");
    try permissionMark(sink, colour, unicode_script);
    var indented: Indented(@TypeOf(sink)) = .{ .sink = sink };
    if (arguments.description.len != 0) {
        try indented.feed(" ");
        var label: Escaped(@TypeOf(&indented)) = .{ .sink = &indented, .text = .{ .mode = .label } };
        try label.feed(arguments.description.slice());
        try label.finish();
    }
    try indented.feed("\nin ");
    var folder: Escaped(@TypeOf(&indented)) = .{ .sink = &indented, .text = .{ .mode = .label } };
    try folder.feed(workspace);
    try folder.finish();
    try indented.feed("\n" ++ command_mark);
    var command: Indented(*Indented(@TypeOf(sink))) = .{ .sink = &indented, .prefix = content_mark, .marks_empty = true };
    var escaped: Escaped(@TypeOf(&command)) = .{ .sink = &command, .text = .{ .mode = .multiline } };
    if (!try tools.writeBashCommand(&source, &escaped)) return error.InvalidBashArguments;
    try escaped.finish();
    try command.finish();
    if (arguments.timeout_ms) |timeout| {
        try indented.feed("\nTime limit: ");
        try writeTimeLimit(&indented, timeout);
    }
    if (arguments.stdin_present) {
        try reader.seekTo(0);
        try indented.feed("\nstdin:\n");
        var lines: Indented(*Indented(@TypeOf(sink))) = .{ .sink = &indented, .prefix = content_mark, .marks_empty = true, .line_start = true };
        var input: Escaped(@TypeOf(&lines)) = .{ .sink = &lines, .text = .{ .mode = .multiline } };
        if (!try tools.writeBashStdin(&source, &input)) return error.InvalidBashArguments;
        try input.finish();
        try lines.finish();
    }
    try indented.feed("\n");
    try indented.finish();
}

test "permission cards reject non-asking built-ins, providers and unknown tools before drawing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    try scratch.writePositionalAll(std.testing.io, "{}", 0);
    const NoOutput = struct {
        pub fn feed(_: @This(), _: []const u8) !void {
            return error.UnexpectedCard;
        }
    };
    for ([_][]const u8{ "list_mcp_servers", "curr_time", "web_search", "unknown_tool" }) |name| {
        const tool: ActionTool = .{ .name = try .from(name), .description = .{} };
        try std.testing.expectError(error.InvalidObservation, renderPermissionArguments(std.testing.io, scratch, NoOutput{}, false, true, &tool, "/w"));
    }
}

test "APPROVAL-1 permission headings use the shared glyph and tone in both scripts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    const Sink = struct {
        bytes: [2048]u8 = undefined,
        len: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };
    const Case = struct { name: []const u8, server: ?[]const u8 = null, arguments: []const u8 };
    for ([_]Case{
        .{ .name = "bash", .arguments = "{\"description\":\"Probe\",\"cmd\":\"true\",\"stdin\":null,\"timeout_ms\":null}" },
        .{ .name = "read_image", .arguments = "{\"path\":\"image.png\"}" },
        .{ .name = "fetch_page", .server = "docs", .arguments = "{}" },
        .{ .name = "watch_github", .server = "notes", .arguments = "{}" },
        .{ .name = "list_mcp_servers", .server = "docs", .arguments = "{}" },
    }) |case| for ([_]bool{ false, true }) |unicode_script| for ([_]bool{ false, true }) |colour| {
        var tool: ActionTool = .{ .name = .{}, .description = .{} };
        try tool.name.set(case.name);
        try tool.description.set("Probe");
        if (case.server) |server| {
            tool.server = .{};
            try tool.server.?.set(server);
            try std.testing.expectEqual(tools.Runner.mcp, try tool.runner());
        }
        try scratch.setLength(std.testing.io, 0);
        try scratch.writePositionalAll(std.testing.io, case.arguments, 0);
        var sink: Sink = .{};
        try renderPermissionArguments(std.testing.io, scratch, &sink, colour, unicode_script, &tool, "/w");
        var expected: [64]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&expected, "\n{s}{s}{s} Probe\n", .{
            if (colour) "\x1b[33m" else "",
            if (unicode_script) "●" else "?",
            if (colour) "\x1b[39m" else "",
        });
        try std.testing.expect(std.mem.startsWith(u8, row_text.visible(sink.bytes[0..sink.len]), prefix));
    };
}

test "an Action's command and stdin lines carry the content mark, so neither can pass for a field" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    const Sink = struct {
        bytes: [512]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const Case = struct { arguments: []const u8, expected: []const u8 };
    for ([_]Case{
        .{
            .arguments = "{\"description\":\"Probe\",\"cmd\":\"echo a\\nTime limit: 1 min\\n\\nstdin:\",\"stdin\":null,\"timeout_ms\":null}",
            .expected = "\n● Probe\n  in /w\n  $ echo a\n  │ Time limit: 1 min\n  │\n  │ stdin:\n",
        },
        .{
            .arguments = "{\"description\":\"Probe\",\"cmd\":\"cat\",\"stdin\":\"Time limit: 1 min\\nx\",\"timeout_ms\":5000}",
            .expected = "\n● Probe\n  in /w\n  $ cat\n  Time limit: 5s\n  stdin:\n  │ Time limit: 1 min\n  │ x\n",
        },
        .{
            .arguments = "{\"description\":\"Probe\",\"cmd\":\"cat\",\"stdin\":\"x\\n\",\"timeout_ms\":null}",
            .expected = "\n● Probe\n  in /w\n  $ cat\n  stdin:\n  │ x\n  │\n",
        },
        .{
            .arguments = "{\"cmd\":\"true\"}",
            .expected = "\n●\n  in /w\n  $ true\n",
        },
        .{
            .arguments = "{\"description\":\" \\n \",\"cmd\":\"true\"}",
            .expected = "\n●\n  in /w\n  $ true\n",
        },
    }) |case| {
        try scratch.setLength(std.testing.io, 0);
        try scratch.writePositionalAll(std.testing.io, case.arguments, 0);
        var sink: Sink = .{};
        _ = try request(std.testing.io, scratch, &sink, false, true, "/w");
        try std.testing.expectEqualStrings(case.expected, row_text.visible(sink.bytes[0..sink.length]));
    }
}

test "an Action's card shows the Session's exact Workspace above the command" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    try scratch.writePositionalAll(std.testing.io, "{\"description\":\"Probe\",\"cmd\":\"zig build\"}", 0);
    const Sink = struct {
        bytes: [512]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const Case = struct { workspace: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .workspace = "/home/d/code/rui", .expected = "\n● Probe\n  in /home/d/code/rui\n  $ zig build\n" },
        .{ .workspace = "/w \"x\"\x1b[2J", .expected = "\n● Probe\n  in /w \"x\"\\x1b[2J\n  $ zig build\n" },
    }) |case| {
        var sink: Sink = .{};
        try request(std.testing.io, scratch, &sink, false, true, case.workspace);
        try std.testing.expectEqualStrings(case.expected, row_text.visible(sink.bytes[0..sink.length]));
    }
}

pub fn current(requests: client.Requests, store: []const u8, session: []const u8, scratch: std.Io.File) !protocol_reply.Current {
    return currentWith(client.SessionReads.selected(requests, store, session), scratch);
}

pub fn currentWith(reads: client.SessionReads, scratch: std.Io.File) !protocol_reply.Current {
    const io = reads.io();
    try scratch.setLength(io, 0);
    const Capture = struct {
        io: std.Io,
        file: std.Io.File,
        offset: u64 = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.file.writePositionalAll(self.io, bytes, self.offset);
            self.offset += bytes.len;
        }
    };
    var capture: Capture = .{ .io = io, .file = scratch };
    var reply: client.ReplyBuffer = .{};
    const report = try reads.inspectCurrent(&capture, &reply);
    return switch (try protocol_reply.CurrentReply.decode(io, scratch, reads.sessionId(), report)) {
        .current => |value| value,
        .unconfigured => error.SessionNotConfigured,
        .failure => |failure| reads.failRead(failure),
    };
}

pub fn Escaped(comptime Sink: type) type {
    return struct {
        sink: Sink,
        text: Text,
        authored: bool = false,
        storage: [256]u8 = undefined,
        used: usize = 0,
        fn emit(self: *@This(), bytes: []const u8) !void {
            const sink = if (@typeInfo(Sink) == .pointer) self.sink else &self.sink;
            if (self.authored) try Text.writeBody(sink, bytes) else try sink.feed(bytes);
        }
        pub fn writeAll(self: *@This(), bytes: []const u8) anyerror!void {
            try self.feed(bytes);
        }
        pub fn feed(self: *@This(), bytes: []const u8) anyerror!void {
            var out = std.Io.Writer.fixed(&self.storage);
            out.end = self.used;
            for (bytes) |byte| {
                if (self.storage.len - out.end < 16) {
                    try self.emit(out.buffered());
                    out.end = 0;
                }
                try self.text.feed(&out, &.{byte});
            }
            self.used = out.end;
        }
        pub fn finish(self: *@This()) anyerror!void {
            var out = std.Io.Writer.fixed(&self.storage);
            out.end = self.used;
            if (self.storage.len - out.end < 16) {
                try self.emit(out.buffered());
                out.end = 0;
            }
            try self.text.finish(&out);
            if (out.end != 0) try self.emit(out.buffered());
            self.used = 0;
        }
    };
}

pub fn Answer(comptime Sink: type) type {
    return struct {
        sink: Sink,
        storage: [4096]u8 = undefined,
        writer: std.Io.Writer,
        renderer: Renderer,
        failure: ?anyerror = null,
        drew: bool = false,
        pub fn init(self: *@This(), sink: Sink, home: []const u8, colour: bool, destination: Destination) void {
            self.start(sink, .{ .home = home, .colour = colour, .destination = destination }, false, null);
        }
        fn initActivity(self: *@This(), sink: Sink, format: Format, item: *const protocol.ActivityItem, commands: ?*Commands) void {
            self.start(sink, format, item.value == .assistant, commands);
        }
        fn start(self: *@This(), sink: Sink, format: Format, assistant: bool, commands: ?*Commands) void {
            self.* = .{ .sink = sink, .writer = undefined, .renderer = undefined };
            self.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &self.storage };
            self.renderer = .{
                .out = &self.writer,
                .citations = Renderer.citationFilter(format.destination, assistant),
                .commands = commands,
                .home = format.home,
                .colour = format.colour,
                .destination = format.destination,
                .diagrams = if (@typeInfo(Sink) == .pointer and @hasDecl(@TypeOf(sink.*), "diagramCapture")) sink.diagramCapture() else null,
            };
        }
        pub fn feed(self: *@This(), bytes: []const u8) anyerror!void {
            if (self.failure) |err| return err;
            self.renderer.feed(bytes) catch |err| return self.failure orelse err;
            self.writer.flush() catch |err| return self.failure orelse err;
        }
        pub fn finish(self: *@This()) anyerror!void {
            if (self.failure) |err| return err;
            self.renderer.finish() catch |err| return self.failure orelse err;
            self.writer.flush() catch |err| return self.failure orelse err;
        }
        fn forward(self: *@This(), bytes: []const u8) std.Io.Writer.Error!void {
            if (bytes.len == 0) return;
            self.drew = true;
            const sink = if (@typeInfo(Sink) == .pointer) self.sink else &self.sink;
            Text.writeBody(sink, bytes) catch |err| {
                self.failure = err;
                return error.WriteFailed;
            };
        }
        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", writer);
            try self.forward(writer.buffered());
            writer.end = 0;
            var consumed: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try self.forward(bytes);
                consumed += bytes.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| try self.forward(last);
            return consumed + last.len * splat;
        }
    };
}

test "answer table columns align in the viewport for every negotiated width and escaped cluster" {
    const vaxis = @import("vaxis");
    const Viewport = @import("ConversationViewport.zig");
    const input = "| Value | X |\n| --- | --- |\n" ++
        "| **\u{200b}** | X |\n| 雪 | X |\n| 🧑‍🌾 | X |\n" ++
        "| 🧑‍🧑‍🧑‍🧑‍🧑 | X |\n| \u{feff} | X |\n| \u{ad} | X |\n" ++
        "| \u{301} | X |\n| \x01 | X |\n| \x1b | X |\n| \u{202e} | X |\n" ++
        "| e\u{301} | X |\n| \u{600} | X |\n| `a\tb` | X |\n" ++
        "| e" ++ "\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}" ++ " | X |\n";
    const Sink = struct {
        document: *Viewport.Sized(4096, true),
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
    };
    for (std.enums.values(Viewport.Method)) |method| for ([_]bool{ false, true }) |colour| {
        for (0..input.len + 1) |split| {
            var document: Viewport.Sized(4096, true) = .{ .width_method = method };
            var answer: Answer(Sink) = undefined;
            answer.init(.{ .document = &document }, "", colour, .{ .viewport = method });
            try answer.feed(input[0..split]);
            try answer.feed(input[split..]);
            try answer.finish();
            try document.prepare();
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "\\u{200b}") != null);
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "\\u{feff}") != null);
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "\\x01") != null);
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "\\x1b") != null);
            try std.testing.expect(std.mem.indexOf(u8, document.text(), "\\u202e") != null);
            var cells: [120 * 32]vaxis.Cell = @splat(.{});
            var screen: vaxis.Screen = .{ .width = 120, .height = 32, .width_method = method, .buf = &cells };
            const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 32, .screen = &screen };
            const drawn = document.draw(window, .{}, true, colour, .{}, .{});
            errdefer std.debug.print("method={s} colour={} split={d} text={s}\n", .{ @tagName(method), colour, split, document.text() });
            try std.testing.expectEqual(@as(usize, 31), drawn.rows);
            var column: ?u16 = null;
            for (0..15) |index| {
                const row = 1 + 2 * index;
                var found: ?u16 = null;
                for (0..120) |col| if (std.mem.eql(u8, screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme, "X")) {
                    try std.testing.expect(found == null);
                    found = @intCast(col);
                };
                try std.testing.expect(found != null);
                errdefer std.debug.print("row={d} marker={?d} wanted={?d}\n", .{ row, found, column });
                if (column) |wanted| try std.testing.expectEqual(wanted, found.?) else column = found;
            }
        }
    };
}

fn testAnswer(out: *std.Io.Writer, destination: Destination, colour: bool) !void {
    const Sink = struct {
        output: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.output.writeAll(bytes);
        }
    };
    var answer: Answer(Sink) = undefined;
    answer.init(.{ .output = out }, "", colour, destination);
    for ("`name`\n| A |\n| --- |\n| B |\n```zig\ncode\n\n```\n") |byte| try answer.feed(&.{byte});
    try answer.finish();
}

test "answer adapters pass NO_COLOR through inline names tables and fenced code" {
    for ([_]Destination{ .terminal, .{ .viewport = .wcwidth } }) |destination| for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try testAnswer(&output.writer, destination, colour);
        const bytes = output.written();
        try std.testing.expectEqual(destination == .terminal and colour, std.mem.indexOf(u8, bytes, "\x1b[94m") != null);
        try std.testing.expectEqual(colour, std.mem.indexOf(u8, bytes, "\x1b[90m") != null);
        for ([_][]const u8{ Text.inline_code, Text.CodeTone.plain.code(), Text.full_width_on, Text.full_width_off }) |mark| {
            try std.testing.expectEqual(destination == .viewport, std.mem.indexOf(u8, bytes, mark) != null);
        }
        if (!colour and destination == .terminal) try std.testing.expectEqualStrings("name\n  A\n  B\n  code\n  \n", bytes);
    };
}

test "answer adapters keep a block's source line after a rendered table" {
    const Viewport = @import("ConversationViewport.zig");
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try testAnswer(&output.writer, .{ .viewport = .wcwidth }, colour);
        var view: Viewport.Sized(512, true) = .{};
        try view.append(output.written());
        try view.prepare();
        const prefix = "name\n\tA\tB\n";
        try std.testing.expect(std.mem.startsWith(u8, view.text(), prefix));
        const header = view.codeHeader(prefix.len).?;
        try std.testing.expectEqual(4, header.line.?);
        try std.testing.expectEqualStrings("zig", header.language);
        try std.testing.expectEqualStrings("code\n\n", view.text()[view.nextLine(prefix.len).?..]);
    }
}

fn print(sink: anytype, comptime format: []const u8, args: anytype) !void {
    var storage: [256]u8 = undefined;
    try sink.feed(try std.fmt.bufPrint(&storage, format, args));
}

pub const Labels = enum {
    none,
    excluded,
    excluded_and_queued,

    pub fn lasting(held: bool) Labels {
        return if (held) .excluded_and_queued else .excluded;
    }
};

pub const MessageLabel = struct { mark: ?marks.Mark = null, text: []const u8 };

pub fn messageLabel(state: @FieldType(protocol.ActivityItem.Message, "state"), labels: Labels) ?MessageLabel {
    if (labels == .none) return null;
    return switch (state) {
        .applied => null,
        .queued => if (labels == .excluded_and_queued) .{ .text = "Queued" } else null,
        .excluded => .{ .mark = .queued, .text = " not sent" },
    };
}

test "a queued Message is labelled only while work under way holds it" {
    const working: protocol.WorkState = .{ .working = .{ .since = 1 } };
    const starting: protocol.WorkState = .{ .pending = .{ .since = 1 } };
    try std.testing.expect(messageLabel(.queued, .lasting(starting.holdsQueue())) == null);
    try std.testing.expectEqualStrings("Queued", messageLabel(.queued, .lasting(working.holdsQueue())).?.text);
    try std.testing.expectEqualStrings(" not sent", messageLabel(.excluded, .lasting(false)).?.text);
    try std.testing.expect(messageLabel(.applied, .excluded_and_queued) == null);
    inline for (.{ .queued, .excluded, .applied }) |state| try std.testing.expect(messageLabel(state, .none) == null);
}

fn labelRow(sink: anytype, label: MessageLabel, colour: bool) !void {
    if (label.mark) |mark| try leader(sink, mark, "◌", colour);
    try print(sink, "{s}{s}{s}\n", .{ Style.quiet.code(colour), label.text, Style.normal.code(colour) });
}

const Shown = enum {
    collapsed,
    in_place,
    whole,

    fn of(fold: Fold) Shown {
        return if (fold == .open) .in_place else .collapsed;
    }

    fn opened(self: Shown) bool {
        return self != .collapsed;
    }

    fn mark(self: Shown, target: Collapsed) ?Collapsed {
        return if (self == .whole) null else target;
    }
};

const Commands = Renderer.Commands;
const skill_reference = @import("skill_reference.zig");

pub const Captures = struct {
    allocator: std.mem.Allocator,
    page: *const protocol.ActivityFacts,
    filtered: bool,
    extra: ?protocol.ActivityFacts = null,
    first: u64 = 0,

    const Lookup = union(enum) { absent, missing, skill: *const protocol.ActivityItem.Skill };

    fn lookup(page: *const protocol.ActivityFacts, position: u64, filtered: bool) Lookup {
        if (position > page.end) return .absent;
        var covered = false;
        for (page.items[0..page.count]) |*item| {
            if (item.position > position) covered = true;
            if (item.position == position) return switch (item.value) {
                .skill => |*skill| .{ .skill = skill },
                else => .absent,
            };
        }
        return if (!filtered and (covered or (page.direction == .forward and !page.more))) .absent else .missing;
    }

    fn next(self: *Captures, reads: client.SessionReads, position: u64, last: u64) !?*const protocol.ActivityItem.Skill {
        switch (lookup(self.page, position, self.filtered)) {
            .absent => return null,
            .skill => |skill| return skill,
            .missing => {},
        }
        if (self.extra) |*extra| if (position >= self.first and position <= extra.end) switch (lookup(extra, position, false)) {
            .absent => return null,
            .skill => |skill| return skill,
            .missing => {},
        };
        const previous = if (self.extra) |*extra| extra.work.read_version else self.page.work.read_version;
        var end = @min(self.page.end, last, position + protocol.ActivityPage.items - 1);
        for (self.page.items[0..self.page.count]) |*known| {
            if (known.position > position) end = @min(end, known.position - 1);
        }
        self.first = position;
        self.extra = switch (try reads.activityPage(.{ .position = position - 1, .end = end, .kinds = .initOne(.skill) })) {
            .page => |page| page.facts,
            .failure => |failure| return reads.failRead(failure),
        };
        const version = self.extra.?.work.read_version;
        if (!std.mem.eql(u8, &previous.instance, &version.instance) or version.generation < previous.generation) return error.InvalidActivityPage;
        return switch (lookup(&self.extra.?, position, false)) {
            .skill => |skill| skill,
            else => null,
        };
    }

    fn upperBound(buffered: ?[]const u8) usize {
        const bytes = buffered orelse return skill_reference.max_entries;
        var scanner: skill_reference.References = .{};
        var count: usize = 0;
        for (bytes) |byte| {
            if (scanner.feed(byte) != null) count += 1;
        }
        return @min(skill_reference.max_entries, count + @as(usize, @intFromBool(scanner.finish() != null)));
    }

    fn collect(self: *Captures, reads: client.SessionReads, item: *const protocol.ActivityItem, commands: *Commands, buffered: ?[]const u8) !void {
        if (item.value != .user) return;
        const user = item.value.user;
        if (user.origin != .person or user.state != .applied or user.turn == null) return;
        const limit = upperBound(buffered);
        for (1..limit + 1) |ordinal| {
            const skill = try self.next(reads, item.position + ordinal, item.position + limit) orelse break;
            if (skill.admission != user.admission or skill.turn != user.turn.? or skill.ordinal != ordinal) break;
            try commands.add(self.allocator, skill.name.slice());
        }
    }
};

const Format = struct {
    captures: ?*Captures = null,
    colour: bool,
    home: []const u8,
    destination: Destination,
};

fn imageStrip(display: *const value_reads.Display, sink: anytype) !void {
    if (comptime std.meta.hasMethod(@TypeOf(sink), "imageMode")) sink.imageMode(display.images);
    const list = display.tiledParts() orelse return;
    if (comptime std.meta.hasMethod(@TypeOf(sink), "imageTiles")) try sink.imageTiles(list);
    try sink.feed(Text.tiles_on);
}

fn messageWith(reads: client.SessionReads, scratch: std.Io.File, item: protocol.ActivityItem, value: protocol.ActivityItem.Message, labels: Labels, tiles: bool, shown_as: Shown, sink: anytype, format: Format) !void {
    if (messageLabel(value.state, labels)) |label| try labelRow(sink, label, format.colour);
    switch (value.origin) {
        .peer => |sender| return peerLine(sink, sender, value.admitted_at),
        .person, .action, .server_event => {},
    }
    const display: ?value_reads.Display = switch (value.content) {
        .value => |shown| try open(reads, scratch, item, shown, tiles),
        .unavailable => null,
    };
    if (comptime std.meta.hasMethod(@TypeOf(sink), "userMessage")) try sink.userMessage(true);
    if (display) |*opened| try imageStrip(opened, sink);
    try userPrefix(sink, value.admitted_at);
    switch (value.content) {
        .value => |shown| {
            const block: Collapsed = .{ .position = item.position, .ordinal = item.ordinal, .content = shown };
            const opened = display orelse unreachable;
            var body: UserBody(@TypeOf(sink)) = undefined;
            try body.init(sink, opened.length, shown_as.opened());
            var answer: Answer(@TypeOf(body.output())) = undefined;
            var commands: Commands = .{};
            defer if (format.captures) |captures| commands.deinit(captures.allocator);
            const buffered = !body.whole and body.length <= collapse_bytes;
            if (buffered) try stream(reads, &opened, &body);
            if (value.origin == .person) {
                if (format.captures) |captures| try captures.collect(reads, &item, &commands, if (buffered) body.small[0..body.received] else null);
                answer.initActivity(body.output(), format, &item, if (commands.count != 0) &commands else null);
                body.markdown = &answer;
            }
            if (!buffered) try stream(reads, &opened, &body);
            if (try body.finishMessage(shown_as.mark(block))) {
                try sink.feed("\n");
            } else if (!body.endsInCode()) try Text.writeBody(sink, "\n");
        },
        .unavailable => try sink.feed(unavailable_body),
    }
    if (comptime std.meta.hasMethod(@TypeOf(sink), "userMessage")) try sink.userMessage(false);
}

pub const unavailable_body = Mark.body ++ Mark.summary ++ unavailable_words ++ Mark.reset ++ "\n";
pub const unavailable_words = "content unavailable";

fn open(reads: client.SessionReads, scratch: std.Io.File, item: protocol.ActivityItem, value: content_value.Value, tiles: bool) !value_reads.Display {
    return switch (try value_reads.Display.openActivity(reads, item.position, item.ordinal, value, tiles, scratch)) {
        .display => |display| display,
        .failure => |failure| reads.failRead(failure),
    };
}

fn stream(reads: client.SessionReads, display: *const value_reads.Display, target: anytype) !void {
    if (try display.streamBound(target)) |failure| return reads.failRead(failure);
}

pub fn toolResult(presentation: protocol.ToolPresentation, sink: anytype, colour: bool) !void {
    return toolHeadingWith(presentation, sink, colour, null);
}

test "SUI-125 a tool heading draws its line's words, a linked Session and the mark its sign names" {
    const Sink = struct {
        bytes: [1024]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const link = Text.link_open ++ Text.session_link ++ "k7m2qx" ++ Text.link_end ++ "\x1b[4m";
    const resume_style = Text.link_close ++ Mark.reset ++ Mark.summary;
    const Case = struct { before: []const u8, after: []const u8, label: []const u8, code: protocol.ToolPresentation.Code, completion: tool_presentation.Completion, expected: []const u8 };
    const cases = [_]Case{
        .{ .before = "Messaged ", .after = "", .label = "", .code = .succeeded, .completion = .sent, .expected = "→ Messaged " ++ link ++ "k7m2qx" ++ resume_style },
        .{ .before = "Messaged ", .after = "", .label = "Review\x1b[2m the WAL", .code = .succeeded, .completion = .sent, .expected = "→ Messaged " ++ link ++ "Review\\x1b[2m the WAL" ++ resume_style },
        .{ .before = "Messaged ", .after = "", .label = "", .code = .failed, .completion = .sent, .expected = "× Messaged " ++ link ++ "k7m2qx" ++ resume_style },
        .{ .before = "Messaged ", .after = "", .label = "", .code = .succeeded, .completion = .done, .expected = "✓ Messaged " ++ link ++ "k7m2qx" ++ resume_style },
        .{ .before = "Read ", .after = "'s transcript", .label = "", .code = .timed_out, .completion = .done, .expected = "× Read " ++ link ++ "k7m2qx" ++ resume_style ++ "'s transcript · timed out" },
    };
    inline for (cases) |case| {
        var line = try protocol.ToolLine.linked(case.before, "k7m2qx", case.after);
        if (case.label.len != 0) try line.setLabel(case.label);
        const presentation = try tool_presentation.ToolPresentation.of(line, case.code, case.completion, null);
        var sink: Sink = .{};
        try toolResult(presentation, &sink, false);
        try std.testing.expectEqualStrings(case.expected ++ "\n", row_text.visible(sink.bytes[0..sink.length]));
    }
}

test "error copy keeps plain answered tools compact but shows causes and execution uncertainty" {
    const Evidence = @import("diagnostic.zig").Evidence;
    const row: @import("diagnostic_read.zig").Row = .{ .subject = .{ .action = .{ .id = 2, .occurrence = 1, .edge = .attempted } }, .observed_at = 1, .evidence = .{ .primary = .{ .effect = .answered } } };
    var copy: ErrorCopy = .{ .session = "k7m2qx".*, .explanation = presentation_failure.describe(row, .{}) };
    try std.testing.expect(toolExplanation(copy) == null);
    for ([_]Evidence{
        .{ .primary = .{ .cause = .{ .transport = .timeout } } },
        .{ .primary = .{ .effect = .possible } },
        .{ .primary = .{ .effect = .excluded } },
        .{ .primary = .{ .effect = .committed } },
        .{ .primary = .{ .effect = .answered, .status = 503 } },
        .{ .primary = .{ .effect = .answered }, .cleanup = .interrupted },
    }) |evidence| {
        copy.explanation.row.?.evidence = evidence;
        try std.testing.expect(toolExplanation(copy) != null);
    }
}

test "SUI-125 tool headings show each outcome without exit fields" {
    const Sink = struct {
        bytes: [1024]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    const cases = .{
        .{ protocol.ToolPresentation.Code.unresolved, "◝ Tool call" },
        .{ protocol.ToolPresentation.Code.pending_permission, "● Tool call" },
        .{ protocol.ToolPresentation.Code.background, "✓ Tool call · background" },
        .{ protocol.ToolPresentation.Code.succeeded, "✓ Tool call" },
        .{ protocol.ToolPresentation.Code.failed, "× Tool call" },
        .{ protocol.ToolPresentation.Code.timed_out, "× Tool call · timed out" },
        .{ protocol.ToolPresentation.Code.indeterminate, "× Tool call · may have run" },
        .{ protocol.ToolPresentation.Code.storage_failed, "× Tool call · output lost" },
        .{ protocol.ToolPresentation.Code.spawn_failed, "× Tool call · could not start" },
        .{ protocol.ToolPresentation.Code.cancelled, "▪ Tool call" },
        .{ protocol.ToolPresentation.Code.infrastructure_shutdown, "× Tool call · may have run" },
        .{ protocol.ToolPresentation.Code.denied, "▪ Tool call · denied" },
        .{ protocol.ToolPresentation.Code.unknown_tool, "× Tool call · rejected" },
        .{ protocol.ToolPresentation.Code.invalid_arguments, "× Tool call · rejected" },
    };
    try std.testing.expectEqual(std.enums.values(protocol.ToolPresentation.Code).len, cases.len);
    inline for (cases) |case| {
        for ([_]bool{ false, true }) |colour| {
            var sink: Sink = .{};
            const presentation: protocol.ToolPresentation = .{ .line = null, .code = case[0], .sign = tool_presentation.signOf(case[0], .done), .publication_position = null };
            try toolResult(presentation, &sink, colour);
            var expected: Sink = .{};
            const glyph_end = std.mem.indexOfScalar(u8, case[1], ' ').?;
            if (colour) try expected.feed(switch (case[0]) {
                .unresolved => "\x1b[94m",
                .pending_permission => "\x1b[33m",
                .succeeded, .background => "\x1b[90m",
                .denied, .cancelled => "\x1b[39m",
                else => "\x1b[91m",
            });
            try expected.feed(case[1][0..glyph_end]);
            if (colour) try expected.feed("\x1b[39m");
            try expected.feed(case[1][glyph_end..]);
            try expected.feed("\n");
            try std.testing.expectEqualStrings(expected.bytes[0..expected.length], row_text.visible(sink.bytes[0..sink.length]));
            try std.testing.expectEqual(case[0] == .succeeded, tight(.{ .tool_result = .{ .content = .{ .value = .{ .text = .{ .length = 0, .digest = @splat(0) } } }, .presentation = presentation, .call = 1, .input = .unavailable } }));
            try std.testing.expectEqual(case[0] == .succeeded, tight(.{ .hosted_call = .{ .presentation = presentation, .action = .{ .kind = .search } } }));
        }
    }
}

const Ending = struct {
    mark: marks.Mark,
    words: []const u8,
    place: ?[]const u8 = null,
    agent: ?[]const u8 = null,
};

fn ending(sink: anytype, end: Ending, colour: bool) !void {
    try leader(sink, end.mark, marks.marks.get(end.mark).unicode, colour);
    try sink.feed(" ");
    if (end.agent) |agent| {
        try sink.feed("Agent ");
        var name: Escaped(@TypeOf(sink)) = .{ .sink = sink, .text = .{ .mode = .label } };
        try name.feed(agent);
        try name.finish();
        try sink.feed(if (end.mark == .stopped) " " else " · ");
    }
    try sink.feed(end.words);
    if (end.place) |place| {
        try sink.feed(Style.quiet.code(colour));
        try sink.feed(" · ");
        try sink.feed(place);
        try sink.feed(Style.normal.code(colour));
    }
    try sink.feed("\n");
}

fn switched(sink: anytype, change: protocol.ActivityItem.SessionChanged, colour: bool) !void {
    const name = change.provider orelse return;
    try leader(sink, .sent, marks.marks.get(.sent).unicode, colour);
    try sink.feed(Style.quiet.code(colour));
    try sink.feed(" Switched to ");
    try sink.feed(name.slice());
    try sink.feed(Style.normal.code(colour));
    try sink.feed("\n");
}

test "SUI-187 a change of connection draws one quiet line naming it and no other change draws a row" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
        pub fn excluding(_: *@This(), _: u64) void {}
    };
    const work = @import("connection.zig").Name.parse("work").?;
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    for ([_]struct { bool, []const u8 }{
        .{ false, "→ Switched to work\n" },
        .{ true, "\x1b[90m→\x1b[39m\x1b[90m Switched to work\x1b[39m\n" },
    }) |case| {
        out.end = 0;
        const item: protocol.ActivityItem = .{ .position = 3, .at = 1, .value = .{ .session_changed = .{ .revision = 2, .field = .provider, .provider = work } } };
        try std.testing.expect(!try render(undefined, "unused", "k7m2qx", undefined, null, item, false, &sink, case[0], "", .{ .viewport = .wcwidth }, .none, false));
        try std.testing.expectEqualStrings(case[1], row_text.visible(out.buffered()));
    }
    out.end = 0;
    inline for (comptime std.enums.values(protocol.SessionField)) |field| {
        if (field == .provider) continue;
        const item: protocol.ActivityItem = .{ .position = 3, .at = 1, .value = .{ .session_changed = .{ .revision = 2, .field = field } } };
        for ([_]bool{ false, true }) |colour| try std.testing.expect(!try render(undefined, "unused", "k7m2qx", undefined, null, item, false, &sink, colour, "", .{ .viewport = .wcwidth }, .none, false));
    }
    try std.testing.expectEqual(@as(usize, 0), out.end);
}

const presentation_failure = @import("failure_presentation.zig");

pub const ErrorCopy = struct {
    session: [@import("session_id.zig").bytes]u8,
    explanation: presentation_failure.Explanation,
    previous_failure: ?u64 = null,
    failed_updates: u16 = 1,

    pub const count_text = "{d} failed timer updates in this part of the conversation";

    pub fn write(self: ErrorCopy, writer: *std.Io.Writer) !void {
        if (self.failed_updates > 1) try writer.print(count_text ++ ". Latest update:\n", .{self.failed_updates});
        try self.explanation.writeCopy(writer, self.session);
    }
};

fn workEnded(sink: anytype, ended: protocol.TurnEnding, code: []const u8, provider: ?@import("connection.zig").Name, explanation: ?presentation_failure.Explanation, colour: bool) !void {
    const cause = marks.cause(code, provider);
    if (explanation) |safe| if (safe.row != null or safe.timer_update) {
        var buffer: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try safe.write(&writer, .conversation);
        return ending(sink, .{ .mark = .failed, .words = writer.buffered() }, colour);
    };
    try ending(sink, .{ .mark = if (ended.sign() == .stopped) .stopped else .failed, .words = ended.words() orelse cause.words, .place = cause.place }, colour);
}

fn agentEnded(sink: anytype, agent: []const u8, ended: protocol.TurnEnding, code: []const u8, colour: bool) !void {
    const stopped = ended.sign() == .stopped;
    try ending(sink, .{ .mark = if (stopped) .stopped else .failed, .words = if (stopped) "stopped" else marks.cause(code, null).words, .agent = agent }, colour);
}

test "a descendant's ending names the agent without codes or advice" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
    };
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    try agentEnded(&sink, "9f8e7d", .provider_refused, "provider_http_401", false);
    try agentEnded(&sink, "9f8e7d", .interrupted, "cancelled", false);
    try agentEnded(&sink, "bad\x1b[2J", .failed, "malformed_provider_output", false);
    try std.testing.expectEqualStrings("× Agent 9f8e7d · Sign-in expired\n▪ Agent 9f8e7d stopped\n× Agent bad\\x1b[2J · The model's reply didn't come through\n", row_text.visible(out.buffered()));
}

test "an ended Turn shows one plain cause line for every failure class, and its provider's usage place for quota" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
    };
    const cases = .{
        .{ "provider_policy", null, "× Refused by the provider" },
        .{ "provider_quota", null, "× Out of quota · Settings" },
        .{ "provider_quota", @import("connection.zig").Name.parse("codex"), "× Out of quota · Settings" },
        .{ "provider_quota", @import("connection.zig").Name.parse("openai"), "× Out of quota · Settings" },
        .{ "provider_quota", @import("connection.zig").Name.parse("chatgpt"), "× Out of quota · Manage usage: https://chatgpt.com/settings/usage" },
        .{ "provider_plan", null, "× Model not in plan · Settings" },
        .{ "provider_plan", @import("connection.zig").Name.parse("chatgpt"), "× Model not in plan · Settings" },
        .{ "provider_model_unavailable", null, "× Model not served" },
        .{ "provider_http_401", null, "× Sign-in expired · Settings" },
        .{ "provider_http_401", @import("connection.zig").Name.parse("chatgpt"), "× Sign-in expired · Settings" },
        .{ "provider_authentication_backend_failed", null, "× Rui couldn't get credentials for the provider" },
        .{ "provider_api_key_rejected", null, "× API key rejected · Settings" },
        .{ "ResourceExceeded", null, "× Context full" },
        .{ "provider_tls_verification_failed", null, "× Provider unreachable" },
        .{ "retry_exhausted", null, "× Retries ran out" },
        .{ "cancelled", null, "▪ Stopped" },
        .{ "provider_http_400", null, "× Provider refused the request" },
        .{ "unknown\x1b[2J", null, "× That didn't work" },
        .{ "unsupported_provider_output", null, "× Rui doesn't support this reply format" },
        .{ "malformed_provider_output", null, "× The model's reply didn't come through" },
    };
    var seen: std.enums.EnumSet(failure_class.Class) = .empty;
    inline for (cases) |case| {
        seen.insert(failure_class.of(case[0]));
        var buffer: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        var sink: Sink = .{ .out = &out };
        try workEnded(&sink, if (comptime std.mem.eql(u8, case[0], "cancelled")) .interrupted else .failed, case[0], case[1], null, false);
        try std.testing.expectEqualStrings(case[2] ++ "\n", row_text.visible(out.buffered()));
    }
    try std.testing.expect(seen.eql(.full));
}

test "turn and agent ending marks use their table tones" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
    };
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    try workEnded(&sink, .failed, "malformed_provider_output", null, null, true);
    try workEnded(&sink, .interrupted, "cancelled", null, null, true);
    try agentEnded(&sink, "9f8e7d", .failed, "malformed_provider_output", true);
    try agentEnded(&sink, "9f8e7d", .interrupted, "cancelled", true);
    try std.testing.expectEqualStrings("\x1b[91m×\x1b[39m The model's reply didn't come through\n" ++
        "\x1b[39m▪\x1b[39m Stopped\n" ++
        "\x1b[91m×\x1b[39m Agent 9f8e7d · The model's reply didn't come through\n" ++
        "\x1b[39m▪\x1b[39m Agent 9f8e7d stopped\n", row_text.visible(out.buffered()));
}

test "error copy renders only safe facts and includes a command only for a scoped occurrence" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
        pub fn excluding(_: *@This(), _: u64) void {}
    };
    var item: protocol.ActivityItem = .{ .position = 20, .at = 1, .value = .{ .turn_ended = .{
        .session = .{ .bytes = "k7m2qx".*, .len = 6 },
        .turn = 8,
        .operation = 9,
        .ending = .failed,
        .code = .{},
        .content = null,
        .report = .ofMessage("private-message\x1b[2J"),
    } } };
    const ended = &item.value.turn_ended;
    try ended.code.set("provider_http_400");
    try ended.report.code.text.set("private-code");
    var buffer: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    const reads = client.SessionReads.selected(undefined, "unused", "k7m2qx");
    try std.testing.expect(Projection.from(&item.value, "zzzzzz").row.error_copy == null);
    const legacy = try renderWith(reads, undefined, null, item, false, &sink, false, "", .{ .viewport = .unicode }, .none, false, null);
    try std.testing.expectEqualStrings("× Provider refused the request\n", row_text.visible(out.buffered()));
    out.end = 0;
    try legacy.error_copy.?.write(&out);
    try std.testing.expectEqualStrings("Provider refused the request.", out.buffered());
    out.end = 0;
    try ended.code.set("malformed_provider_output");
    ended.diagnostic = .{ .subject = .{ .model = .{ .operation = 9, .attempt = 1 } }, .observed_at = 86400, .evidence = .{ .primary = .{ .cause = .{ .provider = .malformed_output }, .effect = .answered, .status = 200 } } };
    for ([_]?@import("diagnostic_read.zig").DecoderReason{ null, .IncompleteProviderOutput }) |reason| {
        ended.diagnostic.?.decoder_reason = reason;
        const rendered = try renderWith(reads, undefined, null, item, false, &sink, false, "", .{ .viewport = .unicode }, .none, false, null);
        const expected = if (reason == null) "Rui couldn't read the provider's reply. HTTP 200." else "Rui couldn't read the provider's reply (IncompleteProviderOutput). HTTP 200.";
        try std.testing.expect(std.mem.indexOf(u8, row_text.visible(out.buffered()), expected) != null);
        out.end = 0;
        try rendered.error_copy.?.write(&out);
        try std.testing.expect(std.mem.startsWith(u8, out.buffered(), expected));
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "private-") == null);
        out.end = 0;
    }
    ended.timer_update = true;
    ended.chatgpt = true;
    try ended.code.set(failure_class.authentication_backend_failed);
    ended.diagnostic = .{ .subject = .{ .model = .{ .operation = 9, .attempt = 1 } }, .observed_at = 86400, .evidence = .{ .primary = .{ .cause = .{ .credential = .unknown }, .effect = .excluded } } };
    const typed = try renderWith(reads, undefined, null, item, false, &sink, false, "", .{ .viewport = .unicode }, .none, false, null);
    try std.testing.expect(std.mem.startsWith(u8, row_text.visible(out.buffered()), "× Timer update · Rui couldn't authenticate with ChatGPT."));
    try typed.error_copy.?.write(&out);
    try std.testing.expect(!std.mem.containsAtLeast(u8, out.buffered(), 1, "private-"));
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "rui diagnostics show --session k7m2qx --operation 9 --attempt 1"));
}

test "an ending's place is quiet and joined after its words" {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.out.writeAll(bytes);
        }
    };
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var sink: Sink = .{ .out = &out };
    try workEnded(&sink, .provider_refused, "provider_http_401", null, null, true);
    try std.testing.expectEqualStrings("\x1b[91m×\x1b[39m Sign-in expired\x1b[90m · Settings\x1b[39m\n", row_text.visible(out.buffered()));
    out.end = 0;
    try ending(&sink, .{ .mark = .failed, .words = "Cause", .place = "Place" }, false);
    try std.testing.expectEqualStrings("× Cause · Place\n", row_text.visible(out.buffered()));
}

pub const Fold = union(enum) {
    none,
    closed,
    open: tool_fold.Parts,

    pub fn toolRow(self: Fold, has_content: bool) ToolRow {
        return .{
            .marker = !has_content,
            .foldable = has_content and self != .none,
            .parts = if (has_content and self == .open) self.open else null,
        };
    }
};

const ToolRow = struct { marker: bool, foldable: bool, parts: ?tool_fold.Parts };

test "a tool row marks itself bare without content, and with content folds where rows fold and opens its parts" {
    const Case = struct { fold: Fold, has_content: bool, expected: ToolRow };
    const both: tool_fold.Parts = .{ .input = true, .output = true };
    const cases = [_]Case{
        .{ .fold = .none, .has_content = false, .expected = .{ .marker = true, .foldable = false, .parts = null } },
        .{ .fold = .closed, .has_content = false, .expected = .{ .marker = true, .foldable = false, .parts = null } },
        .{ .fold = .{ .open = both }, .has_content = false, .expected = .{ .marker = true, .foldable = false, .parts = null } },
        .{ .fold = .none, .has_content = true, .expected = .{ .marker = false, .foldable = false, .parts = null } },
        .{ .fold = .closed, .has_content = true, .expected = .{ .marker = false, .foldable = true, .parts = null } },
        .{ .fold = .{ .open = .{} }, .has_content = true, .expected = .{ .marker = false, .foldable = true, .parts = .{} } },
        .{ .fold = .{ .open = both }, .has_content = true, .expected = .{ .marker = false, .foldable = true, .parts = both } },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, case.fold.toolRow(case.has_content));
}

const FeedActivity = union(enum) {
    result: *const protocol.ActivityItem.ToolResult,
    hosted: *const protocol.ToolPresentation,
    peer: *const protocol.ActivityItem.Message,

    fn from(value: *const protocol.ActivityItem.Value, role: FeedRole) ?FeedActivity {
        return switch (value.*) {
            .tool_result => |*result| .{ .result = result },
            .hosted_call => |*hosted| .{ .hosted = &hosted.presentation },
            .received => |*received| if (role == .step) .{ .peer = received } else null,
            else => null,
        };
    }

    fn tool(self: FeedActivity) ?*const protocol.ToolPresentation {
        return switch (self) {
            .result => |result| &result.presentation,
            .hosted => |presentation| presentation,
            .peer => null,
        };
    }

    fn tight(self: FeedActivity) bool {
        const presentation = self.tool() orelse return true;
        return presentation.code.packs();
    }

    fn write(self: FeedActivity, reads: client.SessionReads, scratch: std.Io.File, item: *const protocol.ActivityItem, sink: anytype, format: Format, fold: Fold, tiles: bool, failure: ?ErrorCopy) !void {
        const row = fold.toolRow(self != .hosted);
        if (self == .result and fold == .none) switch (self.result.content) {
            .value => |value| {
                const Discard = struct {
                    pub fn feed(_: *@This(), _: []const u8) !void {}
                };
                var discard: Discard = .{};
                const display = try open(reads, scratch, item.*, value, false);
                try stream(reads, &display, &discard);
            },
            .unavailable => {},
        };
        if (row.marker) try sink.feed(tool_fold.row_marker);
        if (row.foldable) try sink.feed(tool_fold.heading_marker);
        if (self.tool()) |presentation| {
            try toolHeadingWith(presentation.*, sink, format.colour, failure);
        } else {
            try peerLine(sink, self.peer.origin.peer, self.peer.admitted_at);
        }
        switch (self) {
            .hosted => {},
            .result => |result| if (row.parts) |parts| {
                try toolPart(reads, scratch, .{ .position = result.call, .ordinal = 0 }, item.*, .input, result.input, parts.input, false, sink);
                try toolPart(reads, scratch, .{ .position = item.position, .ordinal = item.ordinal }, item.*, .output, result.content, parts.output, tiles, sink);
            },
            .peer => |received| if (fold != .closed) try renderAnswer(reads, scratch, item.*, received.content, tiles, sink, format),
        }
    }
};

fn toolPart(reads: client.SessionReads, scratch: std.Io.File, at: value_reads.At, item: protocol.ActivityItem, side: tool_fold.Side, shown: content_value.Available, whole: bool, tiles: bool, sink: anytype) !void {
    var lines: PartLines(@TypeOf(sink)) = .{ .sink = sink, .side = side };
    const value = switch (shown) {
        .value => |value| value,
        .unavailable => {
            try partLabel(sink, side);
            try lines.feed(Mark.body ++ Mark.summary ++ unavailable_words ++ Mark.reset);
            return lines.finish();
        },
    };
    const display = switch (try value_reads.Display.openActivity(reads, at.position, at.ordinal, value, tiles, scratch)) {
        .display => |display| display,
        .failure => |failure| return reads.failRead(failure),
    };
    var text: PartText = .{ .heading = headingWords(&item) };
    try text.read(reads, &display, side);
    if (text.empty()) return;
    const long = text.long();
    const target: Collapsed = .{ .position = item.position, .ordinal = item.ordinal, .content = value, .part = side };
    try partLabel(sink, side);
    if (side == .output) try imageStrip(&display, sink);
    var body: UserBody(*PartLines(@TypeOf(sink))) = undefined;
    try body.init(&lines, text.length, whole and long);
    try text.feedTo(reads, &display, &body);
    _ = if (long) try body.finishMessage(target) else try body.finish();
    try lines.finish();
}

fn partLabel(sink: anytype, side: tool_fold.Side) !void {
    try sink.feed(side.marker());
    try sink.feed(Text.gutter ++ Mark.summary);
    try sink.feed(switch (side) {
        .input => "Input",
        .output => "Output",
    });
    try sink.feed(Mark.reset ++ "\n");
}

const PartText = struct {
    heading: []const u8 = "",
    length: usize = 0,
    shape: Shape = .stored,
    small: SmallPart = .{},

    const Shape = enum {
        stored,
        arguments,
        printed,

        fn of(side: tool_fold.Side, shaped: bool) Shape {
            if (!shaped) return .stored;
            return switch (side) {
                .input => .arguments,
                .output => .printed,
            };
        }
    };

    fn empty(self: *const PartText) bool {
        return self.shape == .arguments and self.length == 0;
    }

    fn read(self: *PartText, reads: client.SessionReads, display: *const value_reads.Display, side: tool_fold.Side) !void {
        var measure: Measure = .{};
        const shaped = switch (side) {
            .input => try flatLength(reads, display, self.heading, &measure),
            .output => shaped: {
                try printedLength(reads, display, &measure);
                break :shaped true;
            },
        };
        self.shape = .of(side, shaped);
        if (self.shape == .stored) {
            self.length = display.length;
            if (self.length <= collapse_bytes) try self.pass(reads, display, &self.small);
            return;
        }
        self.length = measure.count;
        if (self.length <= collapse_bytes) self.small = measure.small;
    }

    fn long(self: *const PartText) bool {
        return self.length > collapse_bytes or collapses(self.small.bytes[0..self.small.length]);
    }

    fn feedTo(self: *const PartText, reads: client.SessionReads, display: *const value_reads.Display, target: anytype) !void {
        if (self.length <= collapse_bytes) return target.feed(self.small.bytes[0..self.small.length]);
        try self.pass(reads, display, target);
    }

    fn pass(self: *const PartText, reads: client.SessionReads, display: *const value_reads.Display, target: anytype) !void {
        switch (self.shape) {
            .stored => try stream(reads, display, target),
            .arguments => {
                var lines: tool_input.Lines(@TypeOf(target)) = .{ .sink = target, .heading = self.heading };
                try stream(reads, display, &lines);
                try lines.finish();
            },
            .printed => {
                var lines: bash_display.Lines(@TypeOf(target)) = .{ .sink = target };
                try stream(reads, display, &lines);
                try lines.finish();
            },
        }
    }
};

test "a tool part shows arguments for a shaped input, printed lines for a shaped output, stored bytes otherwise, and hides only empty arguments" {
    const Row = struct { side: tool_fold.Side, shaped: bool, length: usize, shape: PartText.Shape, empty: bool };
    for ([_]Row{
        .{ .side = .input, .shaped = true, .length = 0, .shape = .arguments, .empty = true },
        .{ .side = .input, .shaped = true, .length = 1, .shape = .arguments, .empty = false },
        .{ .side = .input, .shaped = false, .length = 0, .shape = .stored, .empty = false },
        .{ .side = .input, .shaped = false, .length = 4, .shape = .stored, .empty = false },
        .{ .side = .output, .shaped = true, .length = 0, .shape = .printed, .empty = false },
        .{ .side = .output, .shaped = true, .length = 4, .shape = .printed, .empty = false },
        .{ .side = .output, .shaped = false, .length = 0, .shape = .stored, .empty = false },
    }) |row| {
        const text: PartText = .{ .shape = .of(row.side, row.shaped), .length = row.length };
        try std.testing.expectEqual(row.shape, text.shape);
        try std.testing.expectEqual(row.empty, text.empty());
    }
}

const Measure = struct {
    count: usize = 0,
    small: SmallPart = .{},

    pub fn feed(self: *Measure, bytes: []const u8) !void {
        if (self.count + bytes.len <= collapse_bytes) try self.small.feed(bytes);
        self.count += bytes.len;
    }
};

fn printedLength(reads: client.SessionReads, display: *const value_reads.Display, measure: *Measure) !void {
    var lines: bash_display.Lines(*Measure) = .{ .sink = measure };
    try stream(reads, display, &lines);
    try lines.finish();
}

fn flatLength(reads: client.SessionReads, display: *const value_reads.Display, heading: []const u8, measure: *Measure) !bool {
    const Probe = struct {
        lines: tool_input.Lines(*Measure),
        refused: bool = false,

        pub fn feed(self: *@This(), bytes: []const u8) !void {
            if (self.refused) return;
            self.lines.feed(bytes) catch {
                self.refused = true;
            };
        }
    };
    var probe: Probe = .{ .lines = .{ .sink = measure, .heading = heading } };
    try stream(reads, display, &probe);
    if (probe.refused) return false;
    probe.lines.finish() catch return false;
    return true;
}

fn headingWords(item: *const protocol.ActivityItem) []const u8 {
    const result = switch (item.value) {
        .tool_result => |*result| result,
        else => return "",
    };
    const line = if (result.presentation.line) |*line| line else return "";
    return if (line.link == null) line.words.slice() else "";
}

const SmallPart = struct {
    bytes: [collapse_bytes]u8 = undefined,
    length: usize = 0,

    pub fn feed(self: *SmallPart, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.length) return error.ContentLengthMismatch;
        @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
    }
};

fn PartLines(comptime Sink: type) type {
    return struct {
        sink: Sink,
        side: tool_fold.Side,
        line_start: bool = true,
        pending: usize = 0,

        pub fn feed(self: *@This(), bytes: []const u8) anyerror!void {
            return self.write(bytes, false);
        }

        pub fn body(self: *@This(), bytes: []const u8) anyerror!void {
            return self.write(bytes, true);
        }

        pub fn collapsedSummary(self: *@This(), value: Collapsed, bytes: []const u8) !void {
            try self.flush(@min(self.pending, 1));
            if (self.line_start) try self.sink.feed(self.side.marker());
            self.line_start = false;
            try writeCollapsed(self.sink, value, bytes);
        }

        pub fn finish(self: *@This()) !void {
            try self.flush(@intFromBool(self.pending != 0 or !self.line_start));
        }

        fn start(self: *@This()) !void {
            if (!self.line_start) return;
            try self.sink.feed(self.side.marker());
            try self.sink.feed(Text.gutter);
            self.line_start = false;
        }

        fn flush(self: *@This(), count: usize) !void {
            for (0..count) |_| {
                if (self.line_start) try self.sink.feed(self.side.marker());
                try self.sink.feed("\n");
                self.line_start = true;
            }
            self.pending = 0;
        }

        fn write(self: *@This(), bytes: []const u8, authored: bool) anyerror!void {
            var rest = bytes;
            while (rest.len != 0) {
                if (rest[0] == '\n') {
                    self.pending += 1;
                    rest = rest[1..];
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "\x1b[")) if (std.mem.indexOfScalar(u8, rest, 'm')) |m| {
                    if (authored) try Text.writeBody(self.sink, rest[0 .. m + 1]) else try self.sink.feed(rest[0 .. m + 1]);
                    rest = rest[m + 1 ..];
                    continue;
                };
                try self.flush(self.pending);
                try self.start();
                const end = std.mem.indexOfAnyPos(u8, rest, 1, "\n\x1b") orelse rest.len;
                if (authored) try Text.writeBody(self.sink, rest[0..end]) else try self.sink.feed(rest[0..end]);
                rest = rest[end..];
            }
        }
    };
}

pub const Rendered = struct {
    error_copy: ?ErrorCopy = null,
    tight: bool,
    joins_group: bool,
};

const Projection = struct {
    role: FeedRole,
    activity: ?FeedActivity,
    row: Rendered,

    fn failure(value: *const protocol.ActivityItem.Value, session: []const u8) ?ErrorCopy {
        switch (value.*) {
            .tool_result => |*tool| {
                if (tool.presentation.sign != .failed) return null;
                const diagnostic = tool.diagnostic orelse return null;
                if (!@import("session_id.zig").valid(session)) return null;
                return .{ .session = session[0..@import("session_id.zig").bytes].*, .explanation = presentation_failure.describe(diagnostic, .{}) };
            },
            .turn_ended => |*ended| {
                if (ended.ending.sign() != .failed or !std.mem.eql(u8, ended.session.slice(), session)) return null;
                const context: presentation_failure.Context = .{ .legacy_code = ended.code.slice(), .timer_update = ended.timer_update, .chatgpt = ended.chatgpt };
                return .{ .session = ended.session.bytes, .explanation = if (ended.diagnostic) |d| presentation_failure.describe(d, context) else presentation_failure.legacy(context) };
            },
            else => return null,
        }
    }

    fn from(value: *const protocol.ActivityItem.Value, session: ?[]const u8) Projection {
        const role = FeedRole.of(value);
        const activity = FeedActivity.from(value, role);
        const error_copy = if (session) |id| failure(value, id) else null;
        return .{
            .role = role,
            .activity = activity,
            .row = .{
                .tight = if (activity) |a| a.tight() else switch (value.*) {
                    .admission, .received, .user => |message_| message_.origin == .peer,
                    else => false,
                },
                .error_copy = error_copy,
                .joins_group = role == .step,
            },
        };
    }
};

pub fn tight(value: protocol.ActivityItem.Value) bool {
    return Projection.from(&value, null).row.tight;
}

pub fn gap(above: bool, below: bool, tool_pair: bool) bool {
    return !(tool_pair or (above and below));
}

pub fn render(requests: client.Requests, store: []const u8, session: []const u8, scratch: std.Io.File, provider: ?@import("connection.zig").Name, item: protocol.ActivityItem, held: bool, sink: anytype, colour: bool, home: []const u8, destination: Destination, fold: Fold, tiles: bool) !bool {
    _ = try renderWith(client.SessionReads.selected(requests, store, session), scratch, provider, item, held, sink, colour, home, destination, fold, tiles, null);
    return false;
}

pub fn renderWith(reads: client.SessionReads, scratch: std.Io.File, provider: ?@import("connection.zig").Name, item: protocol.ActivityItem, held: bool, sink: anytype, colour: bool, home: []const u8, destination: Destination, fold: Fold, tiles: bool, captures: ?*Captures) !Rendered {
    _ = held;
    const format: Format = .{ .captures = captures, .colour = colour, .home = home, .destination = destination };
    const projection = Projection.from(&item.value, reads.sessionId());
    const row = projection.row;
    if (projection.role == .hidden or projection.role == .watched) return row;
    if (projection.activity) |activity| {
        try activity.write(reads, scratch, &item, sink, format, fold, tiles, row.error_copy);
        return row;
    }
    switch (item.value) {
        .admission => unreachable,
        .received, .user => |value| try messageWith(reads, scratch, item, value, .none, tiles, .of(fold), sink, format),
        .assistant => |assistant| try renderAnswer(reads, scratch, item, assistant.content, false, sink, format),
        .tool_result, .hosted_call => unreachable,
        .turn_ended => |ended| {
            if (!std.mem.eql(u8, ended.session.slice(), reads.sessionId())) {
                try agentEnded(sink, ended.session.slice(), ended.ending, ended.code.slice(), colour);
            } else {
                try workEnded(sink, ended.ending, ended.code.slice(), provider, if (row.error_copy) |copy| copy.explanation else null, colour);
            }
        },
        .stop => |stop| {
            const excluded = try excludedAtStop(reads, scratch, item, sink, format);
            if (stop.turn == null) {
                if (excluded) try sink.feed("\n");
                try ending(sink, .{ .mark = .stopped, .words = protocol.TurnEnding.stopped.words().? }, colour);
            }
        },
        .session_changed => |change| try switched(sink, change, colour),
        inline .call, .approval_requested, .compacted, .model_call, .instruction, .skill, .agents_md, .reasoning => |_, kind| comptime std.debug.assert(activity_read.roleOf(kind) == .detail),
    }
    return row;
}

fn renderAnswer(reads: client.SessionReads, scratch: std.Io.File, item: protocol.ActivityItem, shown: content_value.Available, tiles: bool, sink: anytype, format: Format) !void {
    switch (shown) {
        .value => |value| {
            var answer: Answer(@TypeOf(sink)) = undefined;
            answer.initActivity(sink, format, &item, null);
            const display = try open(reads, scratch, item, value, tiles);
            try imageStrip(&display, sink);
            try stream(reads, &display, &answer);
            try answer.finish();
            if (answer.drew or value == .parts) try Text.writeBody(sink, "\n");
        },
        .unavailable => try sink.feed(unavailable_body),
    }
}

fn excludedAtStop(reads: client.SessionReads, scratch: std.Io.File, stop: protocol.ActivityItem, sink: anytype, format: Format) !bool {
    if (stop.value.stop.cutoff == 0) return false;
    var cursor: protocol_reply.ActivityCursor = .{ .end = stop.position - 1, .direction = .backward, .kinds = .initOne(.admission) };
    var first: ?u64 = null;
    search: while (true) {
        const page = switch (try reads.activityPage(cursor)) {
            .page => |page| page,
            .failure => |failure| return reads.failRead(failure),
        };
        for (page.facts.items[0..page.facts.count]) |item| switch (stop.value.stop.reach(item.value.admission)) {
            .after => {},
            .settled => break :search,
            .excluded => first = item.position,
        };
        cursor = page.continuation() orelse break;
    }
    const lowest = first orelse return false;
    sink.excluding(lowest);
    var wrote = false;
    cursor = .{ .end = stop.position - 1, .position = lowest - 1, .kinds = .initOne(.admission) };
    while (true) {
        const page = switch (try reads.activityPage(cursor)) {
            .page => |page| page,
            .failure => |failure| return reads.failRead(failure),
        };
        for (page.facts.items[0..page.facts.count]) |item| {
            var value = item.value.admission;
            if (!stop.value.stop.lists(value)) continue;
            value.state = .excluded;
            if (wrote) try sink.feed("\n");
            wrote = true;
            try messageWith(reads, scratch, item, value, .lasting(false), false, .whole, sink, format);
            if (@hasDecl(std.meta.Child(@TypeOf(sink)), "excludedMessage")) sink.excludedMessage(value.key.slice());
        }
        cursor = page.continuation() orelse return wrote;
    }
}

test "hosted calls draw as adjacent tool rows across outcomes" {
    const Sink = struct {
        bytes: [512]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    var joined: Sink = .{};
    var above: ?bool = null;
    for ([_]struct { []const u8, protocol.ToolPresentation.Code, []const u8 }{
        .{ "Search “zig 0.17”", .succeeded, "✓ Search “zig 0.17”\n" },
        .{ "Open ziglang.org/x", .succeeded, "✓ Open ziglang.org/x\n" },
        .{ "Find “Io” in ziglang.org/x", .failed, "× Find “Io” in ziglang.org/x\n" },
        .{ "Search the web", .succeeded, "✓ Search the web\n" },
    }) |call| {
        const presentation: protocol.ToolPresentation = .{ .line = try protocol.ToolLine.plain(call[0]), .code = call[1], .sign = tool_presentation.signOf(call[1], .done), .publication_position = 1 };
        var row: Sink = .{};
        try toolResult(presentation, &row, false);
        try std.testing.expectEqualStrings(call[2], row_text.visible(row.bytes[0..row.length]));
        const below = tight(.{ .hosted_call = .{ .presentation = presentation, .action = .{ .kind = .search } } });
        if (above) |value| if (gap(value, below, true)) try joined.feed("\n");
        try joined.feed(row.bytes[0..row.length]);
        above = below;
    }
    try std.testing.expectEqualStrings(
        "✓ Search “zig 0.17”\n✓ Open ziglang.org/x\n× Find “Io” in ziglang.org/x\n✓ Search the web\n",
        row_text.visible(joined.bytes[0..joined.length]),
    );
}

test "read_image and GitHub watch approvals display the exact arguments without a server" {
    const Case = struct { name: []const u8, description: []const u8, arguments: []const u8 };
    for ([_]Case{
        .{ .name = "read_image", .description = "Read image", .arguments = "{\"path\":\"image.png\"}" },
        .{ .name = "watch_github", .description = "Watch GitHub", .arguments = "{\"describe\":{}}" },
        .{ .name = "watch_github_pr", .description = "Watch a GitHub pull request", .arguments = "{\"url\":\"https://github.com/org/repo/pull/42\"}" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
        defer scratch.close(std.testing.io);
        try scratch.writePositionalAll(std.testing.io, case.arguments, 0);
        const Sink = struct {
            bytes: [2048]u8 = undefined,
            length: usize = 0,
            pub fn feed(self: *@This(), text: []const u8) !void {
                @memcpy(self.bytes[self.length..][0..text.len], text);
                self.length += text.len;
            }
        };
        var sink: Sink = .{};
        var tool: ActionTool = .{ .name = .{}, .description = .{}, .server = null };
        try tool.name.set(case.name);
        try tool.description.set(case.description);
        try renderPermissionArguments(std.testing.io, scratch, &sink, false, true, &tool, "/w");
        const rendered = sink.bytes[0..sink.length];
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Tool: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, case.name) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, case.arguments) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Server:") == null);
    }
}

test "MCP approval uses the saved description and renders exact arguments with Allow once and Deny" {
    const Screen = @import("SessionScreen.zig");
    const Consent = @import("session_consent.zig");
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    const action = try tmp.dir.createFile(std.testing.io, "action", .{ .read = true });
    defer action.close(std.testing.io);
    const Sink = struct {
        file: std.Io.File,
        offset: u64 = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.file.writePositionalAll(std.testing.io, bytes, self.offset);
            self.offset += bytes.len;
        }
    };
    var tool: ActionTool = .{ .name = .{}, .description = .{}, .server = .{} };
    try tool.name.set("fetch_page");
    try tool.server.?.set("docs");
    const Case = struct { arguments: []const u8, description: []const u8 };
    for ([_]Case{
        .{ .arguments = "{}", .description = "fetch_page" },
        .{ .arguments = " { \"q\" : [1, null] } ", .description = "Fetch saved page" },
        .{ .arguments = "{\"rui_call_description\":\"Fetch \\u00e9\\npage\",\"url\":\"https://example.test\"}", .description = "Fetch saved é page" },
        .{ .arguments = "{\"rui_call_description\":\"" ++ @as([200]u8, @splat('a')) ++ "\"}", .description = &@as([200]u8, @splat('a')) },
        .{ .arguments = "{\"rui_call_description\":\"" ++ @as([201]u8, @splat('a')) ++ "\"}", .description = "fetch_page" },
    }) |case| {
        try tool.description.set(case.description);
        try scratch.setLength(std.testing.io, 0);
        try scratch.writePositionalAll(std.testing.io, case.arguments, 0);
        try action.setLength(std.testing.io, 0);
        var sink: Sink = .{ .file = action };
        try renderPermissionArguments(std.testing.io, scratch, &sink, false, true, &tool, "/w");
        var rendered: [2048]u8 = undefined;
        const count = try action.readPositionalAll(std.testing.io, &rendered, 0);
        var heading: [256]u8 = undefined;
        const visible = row_text.visible(rendered[0..count]);
        try std.testing.expect(std.mem.startsWith(u8, visible, try std.fmt.bufPrint(&heading, "\n● {s}\n", .{case.description})));
        try std.testing.expect(std.mem.indexOf(u8, visible, "\n  Tool: fetch_page\n  Server: docs\n  Arguments:\n  │ ") != null);
        try std.testing.expect(std.mem.indexOf(u8, visible, case.arguments) != null);
        try std.testing.expect(std.mem.indexOf(u8, visible, "\n  $ ") == null);
        screen.releaseAction();
        screen.consent = null;
        try screen.adopt(std.testing.io, action, 7, true);
        try std.testing.expect(screen.consent.?.presentation == .complete);
        var pending = screen.consent.?;
        var projection = Consent.project(pending, .{ .action_page = true }, false);
        try std.testing.expect(Consent.offered(pending, projection.approval).? == .allow_once);
        pending.highlight = .deny;
        projection = Consent.project(pending, .{ .action_page = true }, false);
        try std.testing.expect(Consent.offered(pending, projection.approval).? == .deny);
    }
}

test "only a Bash Action names a command for its row, whatever another tool's arguments look like" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    var bash: ActionTool = .{ .name = .{}, .description = .{} };
    try bash.name.set("bash");
    var mcp: ActionTool = .{ .name = .{}, .description = .{}, .server = .{} };
    try mcp.name.set("run");
    try mcp.server.?.set("shell");
    var other: ActionTool = .{ .name = .{}, .description = .{} };
    try other.name.set("web_search");
    const arguments = "{\"cmd\":\"rm -rf build\\nzig build\",\"description\":\"Clean and build\"}";
    try scratch.writePositionalAll(std.testing.io, arguments, 0);
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("rm -rf b", (try bashCommand(std.testing.io, scratch, &bash, &buffer)).?);
    var wide: [64]u8 = undefined;
    try std.testing.expectEqualStrings("rm -rf build\nzig build", (try bashCommand(std.testing.io, scratch, &bash, &wide)).?);
    try std.testing.expectEqual(null, try bashCommand(std.testing.io, scratch, &mcp, &wide));
    try std.testing.expectEqual(null, try bashCommand(std.testing.io, scratch, &other, &wide));
    try scratch.setLength(std.testing.io, 0);
    try scratch.writePositionalAll(std.testing.io, "{\"description\":\"No command\"}", 0);
    try std.testing.expectEqual(null, try bashCommand(std.testing.io, scratch, &bash, &wide));
}

test "MCP approval marks argument lines escapes controls and refuses a viewport preview" {
    const Screen = @import("SessionScreen.zig");
    const Consent = @import("session_consent.zig");
    const Viewport = @import("ConversationViewport.zig");
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(std.testing.io, "arguments", .{ .read = true });
    defer scratch.close(std.testing.io);
    const action = try tmp.dir.createFile(std.testing.io, "action", .{ .read = true });
    defer action.close(std.testing.io);
    const Sink = struct {
        file: std.Io.File,
        offset: u64 = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.file.writePositionalAll(std.testing.io, bytes, self.offset);
            self.offset += bytes.len;
        }
    };
    var tool: ActionTool = .{ .name = .{}, .description = .{}, .server = .{} };
    try tool.name.set("fetch_page");
    try tool.server.?.set("docs");
    try tool.description.set("Saved \x1b[2J");
    const prefix = "{\n\"rui_call_description\":\"Fetch \\u001b[2J\",\n\"body\":\"";
    try scratch.writePositionalAll(std.testing.io, prefix, 0);
    try scratch.writePositionalAll(std.testing.io, "‮", prefix.len);
    var at: u64 = prefix.len + "‮".len;
    const fill: [4096]u8 = @splat('a');
    while (at < Viewport.capacity + 4096) : (at += fill.len) try scratch.writePositionalAll(std.testing.io, &fill, at);
    try scratch.writePositionalAll(std.testing.io, "\"\n}", at);
    var sink: Sink = .{ .file = action };
    try renderPermissionArguments(std.testing.io, scratch, &sink, false, true, &tool, "/w");
    var beginning: [512]u8 = undefined;
    const count = try action.readPositionalAll(std.testing.io, &beginning, 0);
    const shown = row_text.visible(beginning[0..count]);
    try std.testing.expect(std.mem.startsWith(u8, shown, "\n● Saved \\x1b[2J\n"));
    try std.testing.expect(std.mem.indexOf(u8, shown, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "‮") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\n  │ \"rui_call_description\"") != null);
    try std.testing.expect(sink.offset > Viewport.capacity);
    try screen.adopt(std.testing.io, action, 9, true);
    try std.testing.expect(screen.consent.?.presentation == .preview);
    const projection = Consent.project(screen.consent, .{ .action_page = true }, false);
    try std.testing.expect(projection.approval == .preview);
    try std.testing.expect(Consent.offered(screen.consent, projection.approval) == null);
}

test "SUI-176 every row that starts with a glyph tags it, and only a row that asks the person or shows command text is quoted" {
    const vaxis = @import("vaxis");
    const Viewport = @import("ConversationViewport.zig");
    const Document = Viewport.Sized(1024, true);
    const Sink = struct {
        document: *Document,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
    };
    const words = "one two three four five six";
    const Check = struct {
        fn wraps(document: *Document, quoted: bool, name: []const u8) !void {
            errdefer std.debug.print("row: {s}\n", .{name});
            if (std.mem.indexOfScalar(u8, document.text(), '\n') == null) try document.append("\n");
            try document.prepare();
            var cells: [16 * 8]vaxis.Cell = @splat(.{});
            var screen: vaxis.Screen = .{ .width = 16, .height = 8, .width_method = .unicode, .buf = &cells };
            const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 16, .height = 8, .screen = &screen };
            const drawn = document.draw(window, .{}, true, false, .{}, .{});
            try std.testing.expect(drawn.rows > 1);
            for (1..drawn.rows) |row| {
                const first = screen.readCell(0, @intCast(row)).?.char.grapheme;
                const second = screen.readCell(1, @intCast(row)).?.char.grapheme;
                try std.testing.expectEqualStrings(if (quoted) "┆" else " ", first);
                try std.testing.expectEqualStrings(" ", second);
            }
        }
    };
    for (std.enums.values(protocol.ToolPresentation.Sign)) |sign| {
        var document: Document = .{ .quotes = true };
        var sink: Sink = .{ .document = &document };
        try toolHeading(.{ .line = try protocol.ToolLine.plain(words), .code = .succeeded, .sign = sign, .publication_position = 1 }, &sink, false);
        try Check.wraps(&document, markOf(sign) == .needs_you, @tagName(sign));
    }
    for (std.enums.values(marks.Mark)) |mark| {
        if (mark == .none) continue;
        var document: Document = .{ .quotes = true };
        var sink: Sink = .{ .document = &document };
        try ending(&sink, .{ .mark = mark, .words = words }, false);
        try Check.wraps(&document, mark == .needs_you, @tagName(mark));
    }
    for ([_]bool{ false, true }) |unicode_script| {
        var document: Document = .{ .quotes = true };
        var sink: Sink = .{ .document = &document };
        try permissionMark(&sink, false, unicode_script);
        try sink.feed(" " ++ words);
        try Check.wraps(&document, true, "permission");
    }
    {
        var raw: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer raw.deinit();
        const Raw = struct {
            writer: *std.Io.Writer,
            pub fn feed(self: *@This(), bytes: []const u8) !void {
                try self.writer.writeAll(bytes);
            }
        };
        var recorder: Raw = .{ .writer = &raw.writer };
        try labelRow(&recorder, messageLabel(.excluded, .lasting(false)).?, false);
        try std.testing.expect(std.mem.startsWith(u8, raw.written(), Text.leader_on ++ "◌" ++ Text.leader_off));
        try std.testing.expectEqualStrings("◌ not sent\n", row_text.visible(raw.written()));
    }
    inline for (.{ content_mark, command_mark }) |mark| {
        var document: Document = .{ .quotes = true };
        var sink: Sink = .{ .document = &document };
        try sink.feed(mark ++ words);
        try Check.wraps(&document, true, "command text");
    }
}

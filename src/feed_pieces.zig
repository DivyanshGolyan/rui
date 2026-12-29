const std = @import("std");
const viewport = @import("ConversationViewport.zig");
const feed_window = @import("feed_window.zig");
const View = @import("session_view.zig");

const Key = feed_window.Key;
const Text = @import("TerminalText.zig");
const tool_fold = @import("tool_fold.zig");

pub const piece_bytes = 16 * 1024;
const head_line = 1024;
pub const max_head_bytes = 2 * head_line + head_reset.len;
const hard_bytes = feed_window.row_capacity - 1024 - max_head_bytes;
comptime {
    std.debug.assert(piece_bytes + Text.grid_bytes + viewport.Resume.escapes_capacity <= hard_bytes);
}
const head_reset = "\x1b[0m" ++ Text.body_off;
pub const max_pieces = 1024;
pub const max_marks = 2 * max_pieces;
const row_marks = 16;
pub const Mark = struct { at: u64, target: View.Collapsed };
pub const omitted = head_reset ++ "\n\x1b[2;8m┄ More content omitted\x1b[0m\n";

pub const Drawn = struct {
    key: Key,
    fold: View.Fold,
    colour: bool,
    width_method: @FieldType(viewport.Document, "width_method"),
    tiles: bool,
};

pub fn Pieces(comptime Row: type) type {
    return struct {
        const Self = @This();
        drawn: ?Drawn = null,
        row: Row = undefined,
        count: u32 = 0,
        starts: [max_pieces + 1]u64 = undefined,
        head_bytes: [max_pieces]u16 = undefined,
        marks: [max_marks]Mark = undefined,
        mark_count: usize = 0,

        pub fn marksIn(self: *const Self, piece: u32) []const Mark {
            const part = self.span(piece);
            var first: usize = 0;
            while (first < self.mark_count and self.marks[first].at < part.start) first += 1;
            var end = first;
            while (end < self.mark_count and self.marks[end].at < part.start + part.length) end += 1;
            return self.marks[first..end];
        }

        pub fn of(self: *const Self, drawn: Drawn) ?u32 {
            const held = self.drawn orelse return null;
            return if (std.meta.eql(held, drawn)) self.count else null;
        }

        pub fn neighbour(self: *const Self, drawn: Drawn, from: u32, forward: bool) ?u32 {
            const count = self.of(drawn) orelse return null;
            if (forward) return if (from + 1 < count) from + 1 else null;
            return if (from != 0 and from <= count) from - 1 else null;
        }

        pub fn rowOf(self: *const Self, piece: u32, at: u64) Row {
            var row = self.row;
            row.key.piece = piece;
            row.pieces = self.count;
            row.offset = at;
            row.length = self.span(piece).length;
            row.head_bytes = self.head_bytes[piece];
            const marks = self.marksIn(piece);
            const kept = marks[0..@min(marks.len, row_marks)];
            for (kept, 0..) |held, index| row.collapsed_targets[index] = held.target;
            row.collapsed_count = kept.len;
            if (piece != 0) row.images = .{};
            if (piece + 1 != self.count) row.ended_turn = null;
            return row;
        }

        pub fn span(self: *const Self, piece: u32) struct { start: u64, length: u64 } {
            std.debug.assert(piece < self.count);
            return .{ .start = self.starts[piece], .length = self.starts[piece + 1] - self.starts[piece] };
        }

        pub fn copy(self: *const Self, io: std.Io, from: std.Io.File, piece: u32, to: std.Io.File, at: u64) !Row {
            const part = self.span(piece);
            var buffer: [4096]u8 = undefined;
            var done: u64 = 0;
            while (done < part.length) {
                const wanted: usize = @intCast(@min(buffer.len, part.length - done));
                if (try from.readPositionalAll(io, buffer[0..wanted], part.start + done) != wanted) return error.TruncatedPieces;
                try to.writePositionalAll(io, buffer[0..wanted], at + done);
                done += wanted;
            }
            try to.setLength(io, at + part.length);
            return self.rowOf(piece, at);
        }

        pub const Writer = struct {
            io: std.Io,
            file: std.Io.File,
            pieces: *Self,
            drawn: Drawn,
            length: u64 = 0,
            resume_state: viewport.Resume = .{},
            scalar_left: u3 = 0,
            has_body: bool = false,
            line: Line = .{},
            line_index: u64 = 0,
            first: Line = .{},
            label: Line = .{},
            side: ?tool_fold.Side = null,
            owed: Head = .{},

            const Line = struct {
                bytes: [head_line]u8 = undefined,
                len: usize = 0,
                over: bool = false,
                at: u64 = 0,
                resumed: usize = 0,

                fn add(line: *Line, byte: u8) void {
                    if (line.len == head_line) {
                        line.over = true;
                        return;
                    }
                    line.bytes[line.len] = byte;
                    line.len += 1;
                }

                fn kept(line: *const Line) ?[]const u8 {
                    return if (line.over or line.len == 0) null else line.bytes[0..line.len];
                }
            };

            const Head = struct { first: Line = .{}, label: Line = .{} };

            pub fn begin(io: std.Io, file: std.Io.File, pieces: *Self, drawn: Drawn) Writer {
                pieces.drawn = null;
                pieces.count = 0;
                pieces.mark_count = 0;
                pieces.starts[0] = 0;
                return .{ .io = io, .file = file, .pieces = pieces, .drawn = drawn };
            }

            pub fn feed(self: *Writer, bytes: []const u8) !void {
                if (self.pieces.count == max_pieces) return;
                var from: usize = 0;
                for (bytes, 0..) |byte, index| {
                    if (self.resume_state.feed(byte) == .text) self.has_body = true;
                    self.track(byte);
                    self.line.add(byte);
                    if (byte == '\n') self.endLine(self.length + (index + 1 - from));
                    const held = self.length + (index + 1 - from) - self.pieces.starts[self.pieces.count];
                    const line_end = byte == '\n' and held >= piece_bytes;
                    const forced = held >= hard_bytes and self.scalar_left == 0;
                    if (!self.resume_state.atBoundary() or !(line_end or forced)) continue;
                    try self.write(bytes[from .. index + 1]);
                    from = index + 1;
                    if (self.has_body and self.pieces.count + 1 == max_pieces) {
                        try self.write(omitted);
                        return self.close();
                    }
                    try self.close();
                    self.owed = self.headNow();
                    var escapes: [viewport.Resume.escapes_capacity]u8 = undefined;
                    try self.write(self.resume_state.escapes(&escapes));
                    if (byte == '\n') self.line.at = self.length;
                }
                try self.write(bytes[from..]);
            }

            fn endLine(self: *Writer, end: u64) void {
                const line = self.line;
                const whole: Line = if (line.at >= self.pieces.starts[self.pieces.count]) line else .{ .over = true };
                if (self.line_index == 0) {
                    self.first = whole;
                } else if (sideOf(line.bytes[line.resumed..line.len])) |side| {
                    if (self.side != side) self.label = whole;
                    self.side = side;
                } else self.side = null;
                self.line_index += 1;
                self.line = .{ .at = end };
                var escapes: [viewport.Resume.escapes_capacity]u8 = undefined;
                for (self.resume_state.escapes(&escapes)) |byte| self.line.add(byte);
                self.line.resumed = self.line.len;
            }

            fn sideOf(line: []const u8) ?tool_fold.Side {
                if (std.mem.indexOf(u8, line, tool_fold.input_marker) != null) return .input;
                if (std.mem.indexOf(u8, line, tool_fold.output_marker) != null) return .output;
                return null;
            }

            fn headNow(self: *const Writer) Head {
                const first = self.first.kept() orelse return .{};
                if (std.mem.indexOf(u8, first, tool_fold.heading_marker) != null)
                    return .{ .first = self.first, .label = if (self.side != null) self.label else .{} };
                if (std.mem.indexOf(u8, first, Text.user_message_on) != null) return .{ .first = self.first };
                return .{};
            }

            fn close(self: *Writer) !void {
                if (!self.has_body and self.pieces.count != 0) {
                    self.length = self.pieces.starts[self.pieces.count];
                    return;
                }
                const body_end = self.length;
                try self.writeHead();
                self.pieces.head_bytes[self.pieces.count] = @intCast(self.length - body_end);
                self.pieces.count += 1;
                self.pieces.starts[self.pieces.count] = self.length;
                self.has_body = false;
            }

            fn writeHead(self: *Writer) !void {
                const first = self.owed.first.kept() orelse return;
                try self.write(head_reset);
                var line = first;
                var continued: [head_line]u8 = undefined;
                if (std.mem.indexOf(u8, line, Text.user_message_on)) |at| {
                    @memcpy(continued[0..line.len], line);
                    @memcpy(continued[at..][0..Text.user_message_resume.len], Text.user_message_resume);
                    line = continued[0..line.len];
                }
                try self.write(line);
                if (self.owed.label.kept()) |label| {
                    const label_at = self.length;
                    try self.write(label);
                    const owed = self.owed.label;
                    if (self.labelMark(owed.at, owed.at + (owed.len - owed.resumed))) |target| self.markAt(label_at, target);
                }
            }

            fn labelMark(self: *const Writer, from: u64, to: u64) ?View.Collapsed {
                for (self.pieces.marks[0..self.pieces.mark_count]) |held| {
                    if (held.at >= from and held.at < to and held.target.part != null) return held.target;
                }
                return null;
            }

            pub fn markAt(self: *Writer, at: u64, target: View.Collapsed) void {
                const marks = &self.pieces.marks;
                if (self.pieces.mark_count == max_marks) return;
                var index = self.pieces.mark_count;
                while (index > 0 and marks[index - 1].at > at) : (index -= 1) marks[index] = marks[index - 1];
                marks[index] = .{ .at = at, .target = target };
                self.pieces.mark_count += 1;
            }

            pub fn mark(self: *Writer, target: View.Collapsed) void {
                self.markAt(self.length, target);
            }

            fn track(self: *Writer, byte: u8) void {
                if (byte < 0x80) {
                    self.scalar_left = 0;
                } else if (byte & 0xc0 == 0x80) {
                    self.scalar_left -|= 1;
                } else {
                    self.scalar_left = @intCast((std.unicode.utf8ByteSequenceLength(byte) catch 1) - 1);
                }
            }

            fn write(self: *Writer, bytes: []const u8) !void {
                if (bytes.len == 0) return;
                try self.file.writePositionalAll(self.io, bytes, self.length);
                self.length += bytes.len;
            }

            pub fn finish(self: *Writer, row: Row) !void {
                try self.close();
                try self.file.setLength(self.io, self.length);
                self.pieces.drawn = self.drawn;
                self.pieces.row = row;
            }
        };
    };
}

const TestRow = struct {
    key: Key = .{ .position = 7 },
    pieces: u32 = 1,
    offset: u64 = 0,
    length: u64 = 0,
    collapsed_targets: [row_marks]View.Collapsed = undefined,
    head_bytes: u16 = 0,
    collapsed_count: usize = 0,
    ended_turn: ?u64 = 3,
    images: struct {} = .{},
};

test "feed_pieces cuts at line ends past the piece size, resumes styles, and copies each piece back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    const out = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer out.close(io);
    var pieces: Pieces(TestRow) = .{};
    const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .wcwidth, .tiles = false };
    var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
    try writer.feed(@import("TerminalText.zig").body_on ++ "\x1b[1m");
    const line: [1009]u8 = (@as([1008]u8, @splat('x')) ++ "\n").*;
    for (0..40) |_| try writer.feed(&line);
    try writer.finish(.{});
    try std.testing.expectEqual(3, pieces.of(drawn).?);
    try std.testing.expect(pieces.of(.{ .key = .{ .position = 8 }, .fold = .closed, .colour = true, .width_method = .wcwidth, .tiles = false }) == null);
    var bytes: [feed_window.row_capacity]u8 = undefined;
    for (0..3) |piece| {
        const row = try pieces.copy(io, file, @intCast(piece), out, 0);
        try std.testing.expectEqual(@as(u32, @intCast(piece)), row.key.piece);
        try std.testing.expectEqual(@as(?u64, if (piece == 2) 3 else null), row.ended_turn);
        try std.testing.expectEqual(@as(?u32, if (piece == 2) null else @as(u32, @intCast(piece + 1))), pieces.neighbour(drawn, @intCast(piece), true));
        const length: usize = @intCast(row.length);
        try std.testing.expect(length <= hard_bytes + viewport.Resume.escapes_capacity);
        try std.testing.expectEqual(length, try out.readPositionalAll(io, bytes[0..length], 0));
        try std.testing.expect(bytes[length - 1] == '\n');
        if (piece != 0) try std.testing.expect(std.mem.startsWith(u8, bytes[0..length], @import("TerminalText.zig").body_on ++ "\x1b[1mxxxx"));
    }
}

test "feed_pieces keeps one empty item and publishes only continuations with body text" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    var pieces: Pieces(TestRow) = .{};
    const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .unicode, .tiles = false };
    var empty = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
    try empty.finish(.{});
    try std.testing.expectEqual(1, pieces.of(drawn).?);
    try std.testing.expectEqual(0, pieces.rowOf(0, 0).length);

    const heading = tool_fold.heading_marker ++ "Run\n";
    const bold = "\x1b[1m";
    const body: [hard_bytes]u8 = @splat('x');
    const link = Text.link_open ++ "https://example.org" ++ Text.link_end ++ "!" ++ Text.link_close;
    for ([_]bool{ false, true }) |forced| for ([_][]const u8{ "", bold ++ heading }) |prefix| {
        const resumed = if (prefix.len == 0) @as(usize, 0) else bold.len;
        for ([_][]const u8{ "", "!", "\n", link, Text.TableMark.left.code() }) |tail| {
            var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
            try writer.feed(prefix);
            try writer.feed(body[0 .. piece_bytes - prefix.len - 1]);
            try writer.feed("\n");
            if (forced) {
                try writer.feed(body[resumed..]);
            } else {
                try writer.feed(body[resumed .. piece_bytes - 1]);
                try writer.feed("\n");
            }
            try writer.feed("\x1b[");
            try writer.feed("0m");
            try writer.feed(tail);
            try writer.finish(.{ .ended_turn = 9 });
            const last: u32 = if (tail.len == 0) 1 else 2;
            try std.testing.expectEqual(last + 1, pieces.of(drawn).?);
            try std.testing.expectEqual(null, pieces.neighbour(drawn, last, true));
            try std.testing.expectEqual(last - 1, pieces.neighbour(drawn, last, false).?);
            try std.testing.expectEqual(null, pieces.rowOf(last - 1, 0).ended_turn);
            try std.testing.expectEqual(9, pieces.rowOf(last, 0).ended_turn.?);
        }
    };
}

test "feed_pieces cuts a line too long for a row between characters, and stops at its last piece" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    var pieces: Pieces(TestRow) = .{};
    const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = false, .width_method = .wcwidth, .tiles = false };
    var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
    try writer.feed(Text.body_on);
    const wide: [2000]u8 = @bitCast(@as([1000][2]u8, @splat("é".*)));
    for (0..(max_pieces + 2) * hard_bytes / wide.len) |_| try writer.feed(&wide);
    try writer.finish(.{});
    try std.testing.expectEqual(1024, pieces.of(drawn).?);
    for (0..max_pieces - 1) |piece| {
        const part = pieces.span(@intCast(piece));
        try std.testing.expect(part.length <= hard_bytes and part.length % 2 == 0);
    }
    const last = pieces.span(max_pieces - 1);
    try std.testing.expect(last.length <= feed_window.row_capacity);
    var buffer: [feed_window.row_capacity]u8 = undefined;
    const bytes = buffer[0..try file.readPositionalAll(io, &buffer, last.start)];
    try std.testing.expectEqual(last.length, bytes.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
    var document: viewport.Sized(feed_window.row_capacity, true) = .{};
    try document.append(bytes);
    try document.prepare();
    try std.testing.expect(std.mem.endsWith(u8, document.text(), "\n┄ More content omitted\n"));
    try std.testing.expect(document.bodyAt(0));
    const notice = std.mem.indexOf(u8, document.text(), "┄").?;
    try std.testing.expectEqual(@as(?viewport.Said, null), document.saidAt(notice));
    for (notice..document.length) |at| try std.testing.expect(!document.bodyAt(at));
}

test "feed_pieces keeps split UTF-8, styles, hyperlinks and quote boundaries intact across a forced break" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    const out = try tmp.dir.createFile(io, "row", .{ .read = true });
    defer out.close(io);
    var pieces: Pieces(TestRow) = .{};
    const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .unicode, .tiles = false };
    const fill: [hard_bytes]u8 = @splat('x');
    const uri = "https://example.test/path";
    const link = Text.link_open ++ uri ++ Text.link_end ++ "go" ++ Text.link_close;
    const sample = "é💚\x1b[1m" ++ link ++ "\x1b[0m";
    for (0..sample.len + 1) |split| {
        var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
        try writer.feed(Text.body_on);
        try writer.feed(fill[0 .. hard_bytes - Text.body_on.len - split]);
        for (sample) |byte| try writer.feed(&.{byte});
        try writer.feed("tail" ++ Text.body_off ++ "outside");
        try writer.finish(.{});
        try std.testing.expectEqual(2, pieces.of(drawn).?);
        var links: usize = 0;
        var scalars: usize = 0;
        for (0..2) |piece| {
            const row = try pieces.copy(io, file, @intCast(piece), out, 0);
            var buffer: [feed_window.row_capacity]u8 = undefined;
            const bytes = buffer[0..try out.readPositionalAll(io, &buffer, 0)];
            try std.testing.expectEqual(row.length, bytes.len);
            try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
            var document: viewport.Sized(feed_window.row_capacity, true) = .{};
            try document.append(bytes);
            try document.prepare();
            const text = document.text();
            scalars += std.mem.count(u8, text, "é") + std.mem.count(u8, text, "💚");
            if (std.mem.indexOf(u8, text, "go")) |at| {
                try std.testing.expectEqualStrings(uri, document.messageWebLinkAt(at).?);
                try std.testing.expect(viewport.cellStyle(document.styles[at], true).bold);
                links += 1;
            }
            if (piece == 1) {
                const tail = std.mem.indexOf(u8, text, "tailoutside").?;
                try std.testing.expect(document.bodyAt(tail));
                try std.testing.expect(!document.bodyAt(tail + 4));
                try std.testing.expect(document.messageWebLinkAt(tail) == null);
            }
        }
        try std.testing.expectEqual(2, scalars);
        try std.testing.expectEqual(1, links);
    }
}

test "feed_pieces carries an open tool's heading and its part's label, or a message's first line, hidden at each later piece's end" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    const line: [1009]u8 = (@as([1008]u8, @splat('x')) ++ "\n").*;
    const output: View.Collapsed = .{ .position = 7, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .part = .output };
    inline for (.{ true, false }) |tool| for ([_]bool{ false, true }) |forced| {
        var pieces: Pieces(TestRow) = .{};
        const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .wcwidth, .tiles = false };
        var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
        const first = if (tool) tool_fold.heading_marker ++ "✓ Bash seq\n" else Text.user_message_on ++ "hello\n";
        try writer.feed(first);
        if (tool) {
            try writer.feed(tool_fold.input_marker ++ "  Input\n" ++ tool_fold.input_marker ++ "  command: seq\n" ++ tool_fold.output_marker);
            writer.mark(output);
            try writer.feed("▾ Output\n" ++ Text.tiles_on ++ View.Mark.body);
        }
        if (forced) {
            const body: [2 * feed_window.row_capacity]u8 = @splat('x');
            try writer.feed(&body);
            try writer.feed("\n");
        } else for (0..40) |_| {
            if (tool) try writer.feed(tool_fold.output_marker);
            try writer.feed(&line);
        }
        try writer.finish(.{});
        const count = pieces.of(drawn).?;
        try std.testing.expectEqual(3, count);
        try std.testing.expectEqual(0, pieces.rowOf(0, 0).head_bytes);
        var bytes: [feed_window.row_capacity]u8 = undefined;
        for (1..count) |i| {
            const piece: u32 = @intCast(i);
            const row = pieces.rowOf(piece, 0);
            const part = pieces.span(piece);
            const text = bytes[0..@intCast(part.length)];
            try std.testing.expectEqual(text.len, try file.readPositionalAll(io, text, part.start));
            const want = if (tool)
                head_reset ++ first ++ tool_fold.output_marker ++ "▾ Output\n"
            else
                head_reset ++ Text.user_message_resume ++ "hello\n";
            const carried = text[text.len - row.head_bytes ..];
            try std.testing.expectEqualStrings(want, carried);
            try std.testing.expectEqual(@as(usize, if (tool) 2 else 1), std.mem.count(u8, carried, "\n"));
            const marks = pieces.marksIn(piece);
            try std.testing.expectEqual(@as(usize, @intFromBool(tool)), marks.len);
            if (tool) try std.testing.expectEqual(part.start + part.length - (tool_fold.output_marker ++ "▾ Output\n").len, marks[0].at);
            try std.testing.expectEqual(@as(usize, @intFromBool(tool)), row.collapsed_count);
            if (tool) try std.testing.expectEqualDeep(output, row.collapsed_targets[0]);
        }
    };
}

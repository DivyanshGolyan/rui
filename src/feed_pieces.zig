//! A long item's rendered text, cut into pieces the feed reads one at a time as you scroll.
//! The reader renders the item once, into a file beside it; a piece read copies a piece from that file and asks the
//! Host nothing. This is runtime: it caches what the Host said and decides nothing the person chose.
const std = @import("std");
const viewport = @import("ConversationViewport.zig");
const feed_window = @import("feed_window.zig");
const View = @import("session_view.zig");

const Key = feed_window.Key;
const Text = @import("TerminalText.zig");
const tool_fold = @import("tool_fold.zig");

/// Where a piece ends once it holds this much and reaches a line end.
pub const piece_bytes = 16 * 1024;
/// Most bytes of one line a later piece carries from above it: the item's first line, or the label of the part it
/// starts in. A longer line is not carried.
const head_line = 1024;
/// Where a piece ends whatever it holds: a row's room, less the escapes the next piece opens with and the lines it carries.
const hard_bytes = feed_window.row_capacity - 1024 - 2 * head_line - head_reset.len;
/// Ends a piece's own text before the lines it carries, which start as the item does: with no style open.
const head_reset = "\x1b[0m" ++ Text.body_off;
/// Most pieces an item keeps: 16 MB of text. Its last piece says the rest was left out.
pub const max_pieces = 1024;
/// Most marks an item keeps (a part label carried into each piece takes one); marks past them are left inert.
pub const max_marks = 2 * max_pieces;
/// Most marks one row holds.
const row_marks = 16;
pub const Mark = struct { at: u64, target: View.Collapsed };
pub const omitted = "\n\x1b[2;8m┄ More content omitted\x1b[0m\n";

/// How the item was drawn: a cached text answers only a read that draws it the same way.
pub const Drawn = struct {
    key: Key,
    fold: View.Fold,
    colour: bool,
    width_method: @FieldType(viewport.Document, "width_method"),
    tiles: bool,
};

/// One item's pieces in the pieces file. Piece `n` is the file's bytes from `starts[n]` to `starts[n + 1]`.
/// `Row` is the reader's row: a piece read shows the item's row facts, as its render left them, with the piece's text.
pub fn Pieces(comptime Row: type) type {
    return struct {
        const Self = @This();
        drawn: ?Drawn = null,
        row: Row = undefined,
        count: u32 = 0,
        starts: [max_pieces + 1]u64 = undefined,
        /// Lines at the end of each piece that it carries from above it and does not show: the lines a pin holds.
        heads: [max_pieces]u2 = undefined,
        /// The marks that open or close something in place, by where they start in the file.
        marks: [max_marks]Mark = undefined,
        mark_count: usize = 0,

        /// The marks in piece `piece`, in order: a row holds them as its collapsed targets.
        pub fn marksIn(self: *const Self, piece: u32) []const Mark {
            const part = self.span(piece);
            var first: usize = 0;
            while (first < self.mark_count and self.marks[first].at < part.start) first += 1;
            var end = first;
            while (end < self.mark_count and self.marks[end].at < part.start + part.length) end += 1;
            return self.marks[first..end];
        }

        /// How many pieces the cached text of `drawn` has, or null when the cache holds another text.
        pub fn of(self: *const Self, drawn: Drawn) ?u32 {
            const held = self.drawn orelse return null;
            return if (std.meta.eql(held, drawn)) self.count else null;
        }

        /// The piece next to `from` the way a read goes, when the cache holds `drawn` and that piece exists.
        pub fn neighbour(self: *const Self, drawn: Drawn, from: u32, forward: bool) ?u32 {
            const count = self.of(drawn) orelse return null;
            if (forward) return if (from + 1 < count) from + 1 else null;
            return if (from != 0 and from <= count) from - 1 else null;
        }

        /// Piece `piece` as a row: the item's facts, its marks, and where its text will stand (`length` bytes at `at`).
        /// Only the last piece ends a turn.
        pub fn rowOf(self: *const Self, piece: u32, at: u64) Row {
            var row = self.row;
            row.key.piece = piece;
            row.pieces = self.count;
            row.offset = at;
            row.length = self.span(piece).length;
            row.head_lines = self.heads[piece];
            const marks = self.marksIn(piece);
            const kept = marks[0..@min(marks.len, row_marks)];
            for (kept, 0..) |held, index| row.collapsed_targets[index] = held.target;
            row.collapsed_count = kept.len;
            if (piece + 1 != self.count) row.ended_turn = null;
            return row;
        }

        pub fn span(self: *const Self, piece: u32) struct { start: u64, length: u64 } {
            std.debug.assert(piece < self.count);
            return .{ .start = self.starts[piece], .length = self.starts[piece + 1] - self.starts[piece] };
        }

        /// Copies piece `piece` into `to` at `at` and returns it as a row.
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

        /// Writes an item's whole rendered text into the pieces file, cutting a piece at the first line end outside a link
        /// past `piece_bytes`, or anywhere outside an escape and a character past `hard_bytes`. Each later piece opens with
        /// the escapes that resume the styles open at its cut, and ends with the lines a pin holds over it, hidden: an open
        /// tool's heading and the label of the part the piece starts in, or a sent message's first line.
        pub const Writer = struct {
            io: std.Io,
            file: std.Io.File,
            pieces: *Self,
            drawn: Drawn,
            length: u64 = 0,
            resume_state: viewport.Resume = .{},
            scalar_left: u3 = 0,
            full: bool = false,
            /// The line being fed, from the escapes that resume it; `over` once it outgrew a carried line.
            line: Line = .{},
            line_index: u64 = 0,
            first: Line = .{},
            label: Line = .{},
            side: ?tool_fold.Side = null,
            /// What the piece being written carries at its end, taken when it started.
            owed: Head = .{},

            const Line = struct {
                bytes: [head_line]u8 = undefined,
                len: usize = 0,
                over: bool = false,
                /// Where the line's own bytes start in the file, and how many escapes stand before them in `bytes`.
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
                pieces.heads[0] = 0;
                return .{ .io = io, .file = file, .pieces = pieces, .drawn = drawn };
            }

            pub fn feed(self: *Writer, bytes: []const u8) !void {
                if (self.full) return;
                var from: usize = 0;
                for (bytes, 0..) |byte, index| {
                    self.resume_state.feed(bytes[index .. index + 1]);
                    self.track(byte);
                    self.line.add(byte);
                    if (byte == '\n') self.endLine(self.length + (index + 1 - from));
                    const held = self.length + (index + 1 - from) - self.pieces.starts[self.pieces.count];
                    const line_end = byte == '\n' and held >= piece_bytes;
                    const forced = held >= hard_bytes and self.scalar_left == 0;
                    if (!self.resume_state.atBoundary() or !(line_end or forced)) continue;
                    try self.write(bytes[from .. index + 1]);
                    from = index + 1;
                    if (self.pieces.count + 1 == max_pieces) {
                        try self.write(omitted);
                        self.full = true;
                        return;
                    }
                    try self.close();
                    self.pieces.count += 1;
                    self.pieces.starts[self.pieces.count] = self.length;
                    self.pieces.heads[self.pieces.count] = 0;
                    self.owed = self.headNow();
                    var escapes: [viewport.Resume.escapes_capacity]u8 = undefined;
                    try self.write(self.resume_state.escapes(&escapes));
                    // A line cut between characters starts before its piece: `endLine` never carries it.
                    if (byte == '\n') self.line.at = self.length;
                }
                try self.write(bytes[from..]);
            }

            /// A line ended at file offset `end`: the item's first line and each part's label are kept for the pieces below.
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
                if (std.mem.startsWith(u8, line, tool_fold.input_marker)) return .input;
                if (std.mem.startsWith(u8, line, tool_fold.output_marker)) return .output;
                return null;
            }

            /// What a piece starting now carries: an open tool's heading and current part label, or a message's first line.
            fn headNow(self: *const Writer) Head {
                const first = self.first.kept() orelse return .{};
                if (std.mem.indexOf(u8, first, tool_fold.heading_marker) != null)
                    return .{ .first = self.first, .label = if (self.side != null) self.label else .{} };
                if (std.mem.indexOf(u8, first, Text.user_message_on) != null) return .{ .first = self.first };
                return .{};
            }

            /// Ends the piece being written with the lines it carries.
            fn close(self: *Writer) !void {
                const first = self.owed.first.kept() orelse return;
                try self.write(head_reset);
                var line = first;
                var continued: [head_line]u8 = undefined;
                // The carried first line continues its message: it opens no top edge.
                if (std.mem.indexOf(u8, line, Text.user_message_on)) |at| {
                    @memcpy(continued[0..line.len], line);
                    @memcpy(continued[at..][0..Text.user_message_resume.len], Text.user_message_resume);
                    line = continued[0..line.len];
                }
                try self.write(line);
                self.pieces.heads[self.pieces.count] = 1;
                if (self.owed.label.kept()) |label| {
                    const label_at = self.length;
                    try self.write(label);
                    const owed = self.owed.label;
                    if (self.labelMark(owed.at, owed.at + (owed.len - owed.resumed))) |target| self.markAt(label_at, target);
                    self.pieces.heads[self.pieces.count] = 2;
                }
                self.owed = .{};
            }

            /// The mark that opens or closes the part whose label stands in the file from `from` to `to`.
            fn labelMark(self: *const Writer, from: u64, to: u64) ?View.Collapsed {
                for (self.pieces.marks[0..self.pieces.mark_count]) |held| {
                    if (held.at >= from and held.at < to and held.target.part != null) return held.target;
                }
                return null;
            }

            /// Records a mark at `at` in the file, in order; marks past the most kept are left inert.
            pub fn markAt(self: *Writer, at: u64, target: View.Collapsed) void {
                const marks = &self.pieces.marks;
                if (self.pieces.mark_count == max_marks) return;
                var index = self.pieces.mark_count;
                while (index > 0 and marks[index - 1].at > at) : (index -= 1) marks[index] = marks[index - 1];
                marks[index] = .{ .at = at, .target = target };
                self.pieces.mark_count += 1;
            }

            /// Records a mark that starts with the next bytes fed.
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

            /// Closes the last piece; the cache then answers reads of this item with `row`'s facts.
            pub fn finish(self: *Writer, row: Row) !void {
                try self.close();
                self.pieces.count += 1;
                self.pieces.starts[self.pieces.count] = self.length;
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
    head_lines: u2 = 0,
    collapsed_count: usize = 0,
    ended_turn: ?u64 = 3,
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

test "feed_pieces cuts a line too long for a row between characters, and stops at its last piece" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    var pieces: Pieces(TestRow) = .{};
    const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = false, .width_method = .wcwidth, .tiles = false };
    var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
    const wide: [2000]u8 = @bitCast(@as([1000][2]u8, @splat("é".*)));
    for (0..(max_pieces + 2) * hard_bytes / wide.len) |_| try writer.feed(&wide);
    try writer.finish(.{});
    try std.testing.expectEqual(max_pieces, pieces.of(drawn).?);
    for (0..max_pieces - 1) |piece| {
        const part = pieces.span(@intCast(piece));
        try std.testing.expect(part.length <= hard_bytes and part.length % 2 == 0);
    }
}

test "feed_pieces carries an open tool's heading and its part's label, or a message's first line, hidden at each later piece's end" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "pieces", .{ .read = true });
    defer file.close(io);
    const line: [1009]u8 = (@as([1008]u8, @splat('x')) ++ "\n").*;
    const output: View.Collapsed = .{ .position = 7, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = false, .part = .output };
    inline for (.{ true, false }) |tool| {
        var pieces: Pieces(TestRow) = .{};
        const drawn: Drawn = .{ .key = .{ .position = 7 }, .fold = .closed, .colour = true, .width_method = .wcwidth, .tiles = false };
        var writer = Pieces(TestRow).Writer.begin(io, file, &pieces, drawn);
        const first = if (tool) tool_fold.heading_marker ++ "✓ Bash seq\n" else Text.user_message_on ++ "hello\n";
        try writer.feed(first);
        if (tool) {
            try writer.feed(tool_fold.input_marker ++ "  Input\n" ++ tool_fold.input_marker ++ "  command: seq\n" ++ tool_fold.output_marker);
            writer.mark(output);
            try writer.feed("▾ Output\n");
        }
        for (0..40) |_| {
            if (tool) try writer.feed(tool_fold.output_marker);
            try writer.feed(&line);
        }
        try writer.finish(.{});
        try std.testing.expectEqual(3, pieces.count);
        try std.testing.expectEqual(0, pieces.heads[0]);
        var bytes: [feed_window.row_capacity]u8 = undefined;
        for (1..3) |piece| {
            const part = pieces.span(@intCast(piece));
            const text = bytes[0..@intCast(part.length)];
            _ = try file.readPositionalAll(io, text, part.start);
            const want = if (tool)
                head_reset ++ first ++ tool_fold.output_marker ++ "▾ Output\n"
            else
                head_reset ++ Text.user_message_resume ++ "hello\n";
            try std.testing.expect(std.mem.endsWith(u8, text, want));
            try std.testing.expectEqual(@as(u2, if (tool) 2 else 1), pieces.heads[piece]);
            const marks = pieces.marksIn(@intCast(piece));
            try std.testing.expectEqual(@as(usize, @intFromBool(tool)), marks.len);
            if (tool) try std.testing.expectEqual(part.start + part.length - (tool_fold.output_marker ++ "▾ Output\n").len, marks[0].at);
            const row = pieces.rowOf(@intCast(piece), 0);
            try std.testing.expectEqual(pieces.heads[piece], row.head_lines);
        }
    }
}

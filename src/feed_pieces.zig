//! A long item's rendered text, cut into pieces the feed reads one at a time as you scroll.
//! The reader renders the item once, into a file beside it; a piece read copies a piece from that file and asks the
//! Host nothing. This is runtime: it caches what the Host said and decides nothing the person chose.
const std = @import("std");
const viewport = @import("ConversationViewport.zig");
const feed_window = @import("feed_window.zig");
const View = @import("session_view.zig");

const Key = feed_window.Key;

/// Where a piece ends once it holds this much and reaches a line end.
pub const piece_bytes = 16 * 1024;
/// Where a piece ends whatever it holds: a row's room, less the escapes the next piece opens with.
const hard_bytes = feed_window.row_capacity - 1024;
/// Most pieces an item keeps: 16 MB of text. Its last piece says the rest was left out.
pub const max_pieces = 1024;
/// Most marks an item keeps; marks past them are left inert.
pub const max_marks = 16;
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
        const marks = self.marksIn(piece);
        for (marks, 0..) |held, index| row.collapsed_targets[index] = held.target;
        row.collapsed_count = marks.len;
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
/// the escapes that resume the styles open at its cut.
pub const Writer = struct {
    io: std.Io,
    file: std.Io.File,
    pieces: *Self,
    drawn: Drawn,
    length: u64 = 0,
    resume_state: viewport.Resume = .{},
    scalar_left: u3 = 0,
    full: bool = false,

    pub fn begin(io: std.Io, file: std.Io.File, pieces: *Self, drawn: Drawn) Writer {
        pieces.drawn = null;
        pieces.count = 0;
        pieces.mark_count = 0;
        pieces.starts[0] = 0;
        return .{ .io = io, .file = file, .pieces = pieces, .drawn = drawn };
    }



    pub fn feed(self: *Writer, bytes: []const u8) !void {
        if (self.full) return;
        var from: usize = 0;
        for (bytes, 0..) |byte, index| {
            self.resume_state.feed(bytes[index .. index + 1]);
            self.track(byte);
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
            self.pieces.count += 1;
            self.pieces.starts[self.pieces.count] = self.length;
            var escapes: [viewport.Resume.escapes_capacity]u8 = undefined;
            try self.write(self.resume_state.escapes(&escapes));
        }
        try self.write(bytes[from..]);
    }

    /// Records a mark at `at` in the file; marks past the most kept are left inert.
    pub fn markAt(self: *Writer, at: u64, target: View.Collapsed) void {
        if (self.pieces.mark_count == max_marks) return;
        self.pieces.marks[self.pieces.mark_count] = .{ .at = at, .target = target };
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
    collapsed_targets: [max_marks]View.Collapsed = undefined,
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

//! read_transcript's rules over values: the reason a failed read gives, where a wanted entry sits in a page read
//! forward, which bytes of a joined entry a window holds, and when a window is text.
const std = @import("std");
const utf8_validation = @import("utf8_validation.zig");

/// The reason a failed read gives the model, or null when the failure is not the call's (the Store's, memory).
/// A cursor that names nothing is the `full` address's fault when the call asked for one.
pub fn failure(err: anyerror, full: bool) ?[]const u8 {
    return switch (err) {
        error.SessionNotFound => "id names an unknown Session",
        error.EntryNotFound, error.ContentNotFound => "full names no public entry",
        error.InvalidCursor => if (full) "full names no public entry" else "before must name a public entry or position in this Session",
        error.InvalidEntryText => "full entry is not valid UTF-8 text",
        error.InvalidOffset => "offset must be within the entry and on a UTF-8 character boundary",
        // Another Session's damaged rows fail this call only, never the caller's Host (#3221).
        error.SessionDamaged => "the Session's saved rows are damaged",
        else => null,
    };
}

test "a failed read names the call's mistake and leaves every other failure to the caller" {
    const Case = struct { err: anyerror, full: bool, reason: ?[]const u8 };
    const cursor = "before must name a public entry or position in this Session";
    const cases = [_]Case{
        .{ .err = error.SessionNotFound, .full = false, .reason = "id names an unknown Session" },
        .{ .err = error.EntryNotFound, .full = true, .reason = "full names no public entry" },
        .{ .err = error.ContentNotFound, .full = true, .reason = "full names no public entry" },
        .{ .err = error.InvalidCursor, .full = true, .reason = "full names no public entry" },
        .{ .err = error.InvalidCursor, .full = false, .reason = cursor },
        .{ .err = error.InvalidEntryText, .full = true, .reason = "full entry is not valid UTF-8 text" },
        .{ .err = error.InvalidOffset, .full = true, .reason = "offset must be within the entry and on a UTF-8 character boundary" },
        .{ .err = error.SessionDamaged, .full = false, .reason = "the Session's saved rows are damaged" },
        .{ .err = error.SessionDamaged, .full = true, .reason = "the Session's saved rows are damaged" },
        .{ .err = error.CorruptStore, .full = true, .reason = null },
        .{ .err = error.OutOfMemory, .full = false, .reason = null },
        .{ .err = error.ShortCanonicalRead, .full = true, .reason = null },
    };
    for (cases) |case| {
        const reason = failure(case.err, case.full);
        if (case.reason) |expected| try std.testing.expectEqualStrings(expected, reason.?) else try std.testing.expectEqual(@as(?[]const u8, null), reason);
    }
}

/// Where an item read in ascending order sits against the wanted entry: before it, the entry itself, or past it, so the
/// entry is not there.
pub fn entryOrder(position: u64, ordinal: u64, wanted_position: u64, wanted_ordinal: u64) std.math.Order {
    return switch (std.math.order(position, wanted_position)) {
        .eq => std.math.order(ordinal, wanted_ordinal),
        else => |order| order,
    };
}

test "an entry read forward sits before, at or past the wanted position and ordinal" {
    const Case = struct { position: u64, ordinal: u64, order: std.math.Order };
    // The wanted entry is 5.2.
    const cases = [_]Case{
        .{ .position = 4, .ordinal = 9, .order = .lt },
        .{ .position = 5, .ordinal = 0, .order = .lt },
        .{ .position = 5, .ordinal = 1, .order = .lt },
        .{ .position = 5, .ordinal = 2, .order = .eq },
        .{ .position = 5, .ordinal = 3, .order = .gt },
        .{ .position = 6, .ordinal = 0, .order = .gt },
        .{ .position = 6, .ordinal = 2, .order = .gt },
    };
    for (cases) |case| try std.testing.expectEqual(case.order, entryOrder(case.position, case.ordinal, 5, 2));
}

/// An entry shown as pieces one after another with a newline between each two, such as a call's name and arguments
/// or a hosted call's texts.
pub const Joined = struct {
    lengths: []const u64,

    pub fn total(self: Joined) u64 {
        var sum: u64 = 0;
        for (self.lengths, 0..) |length, index| sum += length + @intFromBool(index != 0);
        return sum;
    }

    /// The bytes from `offset`, at most `maximum` of them; an offset past the end names no byte of the entry.
    pub fn window(self: Joined, offset: u64, maximum: usize) error{InvalidOffset}!Window {
        const whole = self.total();
        if (offset > whole) return error.InvalidOffset;
        const bytes: usize = @intCast(@min(maximum, whole - offset));
        return .{ .lengths = self.lengths, .bytes = bytes, .cursor = offset, .left = bytes };
    }
};

/// A window over a joined entry, as the pieces' byte ranges and the newlines between them, in order.
pub const Window = struct {
    lengths: []const u64,
    /// How many bytes the window holds.
    bytes: usize,
    cursor: u64,
    left: usize,
    index: usize = 0,
    /// Where piece `index` starts in the joined entry.
    origin: u64 = 0,

    pub const Segment = union(enum) {
        piece: struct { index: usize, start: u64, length: usize },
        separator,
    };

    pub fn next(self: *Window) ?Segment {
        while (self.left != 0 and self.index < self.lengths.len) {
            const end = self.origin + self.lengths[self.index];
            if (self.cursor < end) {
                const length: usize = @intCast(@min(self.left, end - self.cursor));
                const start = self.cursor - self.origin;
                self.cursor += length;
                self.left -= length;
                return .{ .piece = .{ .index = self.index, .start = start, .length = length } };
            }
            // Bytes left at a piece's end are its newline: the last piece ends the entry and the window with it.
            const separated = self.cursor == end;
            self.index += 1;
            self.origin = end + 1;
            if (separated) {
                self.cursor += 1;
                self.left -= 1;
                return .separator;
            }
        }
        return null;
    }
};

test "a window over a joined entry reads each piece's range and the newlines between, from any offset" {
    const Case = struct { pieces: []const []const u8, offset: u64, maximum: usize, shown: ?[]const u8 };
    // "abc", "" and "de" join as "abc\n\nde".
    const three: []const []const u8 = &.{ "abc", "", "de" };
    const cases = [_]Case{
        .{ .pieces = three, .offset = 0, .maximum = 64, .shown = "abc\n\nde" },
        .{ .pieces = three, .offset = 1, .maximum = 64, .shown = "bc\n\nde" },
        .{ .pieces = three, .offset = 3, .maximum = 64, .shown = "\n\nde" },
        .{ .pieces = three, .offset = 4, .maximum = 64, .shown = "\nde" },
        .{ .pieces = three, .offset = 5, .maximum = 64, .shown = "de" },
        .{ .pieces = three, .offset = 6, .maximum = 64, .shown = "e" },
        .{ .pieces = three, .offset = 7, .maximum = 64, .shown = "" },
        .{ .pieces = three, .offset = 8, .maximum = 64, .shown = null },
        .{ .pieces = three, .offset = 0, .maximum = 2, .shown = "ab" },
        .{ .pieces = three, .offset = 2, .maximum = 2, .shown = "c\n" },
        .{ .pieces = three, .offset = 3, .maximum = 1, .shown = "\n" },
        .{ .pieces = three, .offset = 0, .maximum = 0, .shown = "" },
        .{ .pieces = &.{ "name", "{}" }, .offset = 4, .maximum = 64, .shown = "\n{}" },
        .{ .pieces = &.{ "name", "{}" }, .offset = 2, .maximum = 3, .shown = "me\n" },
        .{ .pieces = &.{"ab"}, .offset = 0, .maximum = 64, .shown = "ab" },
        .{ .pieces = &.{"ab"}, .offset = 2, .maximum = 64, .shown = "" },
        .{ .pieces = &.{"ab"}, .offset = 3, .maximum = 64, .shown = null },
        .{ .pieces = &.{}, .offset = 0, .maximum = 64, .shown = "" },
        .{ .pieces = &.{}, .offset = 1, .maximum = 64, .shown = null },
        .{ .pieces = &.{ "", "" }, .offset = 0, .maximum = 64, .shown = "\n" },
        .{ .pieces = &.{ "", "" }, .offset = 1, .maximum = 64, .shown = "" },
    };
    for (cases) |case| {
        var lengths: [3]u64 = undefined;
        for (case.pieces, lengths[0..case.pieces.len]) |piece, *length| length.* = piece.len;
        const joined: Joined = .{ .lengths = lengths[0..case.pieces.len] };
        var window = joined.window(case.offset, case.maximum) catch |err| {
            try std.testing.expectEqual(error.InvalidOffset, err);
            try std.testing.expectEqual(@as(?[]const u8, null), case.shown);
            continue;
        };
        var shown: [64]u8 = undefined;
        var filled: usize = 0;
        while (window.next()) |segment| {
            const bytes = switch (segment) {
                .piece => |at| case.pieces[at.index][@intCast(at.start)..][0..at.length],
                .separator => "\n",
            };
            @memcpy(shown[filled..][0..bytes.len], bytes);
            filled += bytes.len;
        }
        try std.testing.expectEqual(window.bytes, filled);
        try std.testing.expectEqualStrings(case.shown.?, shown[0..filled]);
    }
}

/// A window's text: it may not start inside a character, ends before a cut last one, and is not text when it holds
/// bytes but no whole character.
pub fn wholeText(window: []const u8) error{ InvalidOffset, InvalidEntryText }![]const u8 {
    if (window.len != 0 and window[0] & 0xc0 == 0x80) return error.InvalidOffset;
    const prefix = utf8_validation.wholePrefix(window) orelse "";
    if (window.len != 0 and prefix.len == 0) return error.InvalidEntryText;
    return prefix;
}

test "a transcript window is text that starts and ends on whole UTF-8 characters" {
    const Case = struct { window: []const u8, text: anyerror![]const u8 };
    const cases = [_]Case{
        .{ .window = "", .text = "" },
        .{ .window = "abc", .text = "abc" },
        .{ .window = "abc\xc3", .text = "abc" },
        .{ .window = "aé\xf0\x9f\x98", .text = "aé" },
        .{ .window = "aé😀", .text = "aé😀" },
        .{ .window = "\x98\x80b", .text = error.InvalidOffset },
        .{ .window = "\xa9", .text = error.InvalidOffset },
        .{ .window = "\xf0\x9f\x98", .text = error.InvalidEntryText },
        .{ .window = "\xff", .text = error.InvalidEntryText },
        .{ .window = "\xff\xfe\xfd\xfc", .text = error.InvalidEntryText },
    };
    for (cases) |case| {
        const expected = case.text catch |err| {
            try std.testing.expectError(err, wholeText(case.window));
            continue;
        };
        try std.testing.expectEqualStrings(expected, try wholeText(case.window));
    }
}

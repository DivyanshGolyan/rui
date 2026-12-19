const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_id = @import("session_id.zig");

pub const max_query_bytes = 256;
pub const max_cursor_bytes = 512;
pub const max_hits = 16;
pub const max_snippet_bytes = 160;
pub const max_terms = 8;

pub const Kind = enum { user, assistant, call, label };
pub const Kinds = std.enums.EnumSet(Kind);
pub const Archive = enum {
    all,
    active,
    archived,

    pub fn includes(archive: Archive, archived: bool) bool {
        return switch (archive) {
            .all => true,
            .active => !archived,
            .archived => archived,
        };
    }
};
pub const Query = Bounded(max_query_bytes);
pub const Cursor = Bounded(max_cursor_bytes);

pub const Request = union(enum) {
    start: Start,
    continue_from: Cursor,
};

pub const Start = struct {
    query: Query,
    kinds: Kinds = .full,
    archive: Archive = .all,
    limit: u8 = max_hits,

    pub fn validBounds(start: *const Start) bool {
        return start.query.len != 0 and start.kinds.count() != 0 and start.limit >= 1 and start.limit <= max_hits;
    }

    pub fn admits(start: *const Start, kind: Kind, archived: bool) bool {
        return start.kinds.contains(kind) and start.archive.includes(archived);
    }
};

pub const Arguments = struct {
    pub const Key = enum { query, cursor, kinds, archive, limit };
    seen: std.enums.EnumSet(Key) = .empty,
    start: Start = .{ .query = .{} },
    cursor: Cursor = .{},

    pub fn setLimit(self: *Arguments, value: i128) void {
        self.start.limit = std.math.cast(u8, value) orelse 0;
    }

    pub fn request(self: *const Arguments) error{ InvalidQuery, InvalidCursor }!Request {
        if (self.seen.contains(.cursor)) {
            if (self.seen.count() != 1 or self.cursor.len == 0) return error.InvalidCursor;
            return .{ .continue_from = self.cursor };
        }
        if (!self.seen.contains(.query) or !self.start.validBounds()) return error.InvalidQuery;
        return .{ .start = self.start };
    }
};

pub const Field = enum { text, name, description, label };

pub const Highlight = struct {
    offset: u16,
    length: u16,
};

pub const max_highlights = max_terms;

pub const Highlights = struct {
    spans: [max_highlights]Highlight = undefined,
    count: u8 = 0,

    pub fn slice(self: *const Highlights) []const Highlight {
        return self.spans[0..self.count];
    }

    pub fn of(spans: []const Highlight) Highlights {
        var result: Highlights = .{ .count = @intCast(spans.len) };
        @memcpy(result.spans[0..spans.len], spans);
        return result;
    }

    pub fn eql(self: *const Highlights, other: *const Highlights) bool {
        if (self.count != other.count) return false;
        for (self.slice(), other.slice()) |a, b| if (a.offset != b.offset or a.length != b.length) return false;
        return true;
    }

    pub fn sound(self: *const Highlights, snippet: []const u8) bool {
        if (self.count == 0) return false;
        var floor: usize = 0;
        for (self.slice()) |span| {
            const end = @as(usize, span.offset) + span.length;
            if (span.length == 0 or span.offset < floor or end > snippet.len or snippet[span.offset] & 0xc0 == 0x80 or
                (end < snippet.len and snippet[end] & 0xc0 == 0x80)) return false;
            floor = end;
        }
        return true;
    }
};

pub const Witness = struct {
    field: Field,
    part: ?u32 = null,
    byte_offset: u64,
    snippet: Bounded(max_snippet_bytes),
    highlights: Highlights,
};

pub const Hit = struct {
    session: Bounded(session_id.bytes),
    position: u64,
    ordinal: u64,
    kind: Kind,
    session_label: ?Bounded(@import("tool_presentation.zig").max_label_bytes),
    archived: bool,
    witnesses: [max_terms]Witness,
    witness_count: u8,
};

pub const Page = struct {
    status: enum { ready, building, restart, unsupported },
    hits: [max_hits]Hit,
    count: u8,
    next: ?Cursor,
    catching_up: bool,

    pub fn reset(self: *Page, status: @FieldType(Page, "status")) void {
        self.status = status;
        self.count = 0;
        self.next = null;
        self.catching_up = false;
    }
};

test "highlights are sound only when nonempty, ascending, disjoint, inside the snippet and on character edges" {
    const Case = struct { spans: []const Highlight, sound: bool };
    for ([_]Case{
        .{ .spans = &.{.{ .offset = 0, .length = 5 }}, .sound = true },
        .{ .spans = &.{ .{ .offset = 0, .length = 5 }, .{ .offset = 9, .length = 5 } }, .sound = true },
        .{ .spans = &.{ .{ .offset = 0, .length = 5 }, .{ .offset = 5, .length = 1 } }, .sound = true },
        .{ .spans = &.{}, .sound = false },
        .{ .spans = &.{.{ .offset = 0, .length = 0 }}, .sound = false },
        .{ .spans = &.{ .{ .offset = 9, .length = 5 }, .{ .offset = 0, .length = 5 } }, .sound = false },
        .{ .spans = &.{ .{ .offset = 0, .length = 5 }, .{ .offset = 4, .length = 2 } }, .sound = false },
        .{ .spans = &.{.{ .offset = 15, .length = 4 }}, .sound = false },
        .{ .spans = &.{.{ .offset = 16, .length = 1 }}, .sound = false },
        .{ .spans = &.{.{ .offset = 15, .length = 1 }}, .sound = false },
    }) |case| {
        const highlights = Highlights.of(case.spans);
        try std.testing.expectEqual(case.sound, highlights.sound("chief of staff \u{e9}"));
    }
}

test "a search admits a hit only of a kind it asked for, in the archive state it asked for" {
    const Row = struct { kinds: Kinds, archive: Archive, kind: Kind, archived: bool, admits: bool };
    const calls = Kinds.initOne(.call);
    for ([_]Row{
        .{ .kinds = .full, .archive = .all, .kind = .user, .archived = false, .admits = true },
        .{ .kinds = .full, .archive = .all, .kind = .assistant, .archived = true, .admits = true },
        .{ .kinds = .full, .archive = .active, .kind = .call, .archived = false, .admits = true },
        .{ .kinds = .full, .archive = .active, .kind = .call, .archived = true, .admits = false },
        .{ .kinds = .full, .archive = .archived, .kind = .label, .archived = true, .admits = true },
        .{ .kinds = .full, .archive = .archived, .kind = .label, .archived = false, .admits = false },
        .{ .kinds = calls, .archive = .all, .kind = .call, .archived = true, .admits = true },
        .{ .kinds = calls, .archive = .all, .kind = .user, .archived = false, .admits = false },
        .{ .kinds = calls, .archive = .active, .kind = .assistant, .archived = false, .admits = false },
        .{ .kinds = .empty, .archive = .all, .kind = .label, .archived = false, .admits = false },
    }) |row| {
        const start: Start = .{ .query = .{}, .kinds = row.kinds, .archive = row.archive };
        try std.testing.expectEqual(row.admits, start.admits(row.kind, row.archived));
    }
}

//! Host corpus search requests: Sessions found by their label, and exact public Activity hits.
const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_id = @import("session_id.zig");

pub const max_query_bytes = 256;
pub const max_cursor_bytes = 512;
pub const max_hits = 16;
pub const max_snippet_bytes = 160;
pub const max_terms = 8;

/// `label` finds a Session by its current label and points at its newest Activity; the rest are Activity publications.
pub const Kind = enum { user, assistant, call, label };
pub const Kinds = std.enums.EnumSet(Kind);
pub const Archive = enum { all, active, archived };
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
};

/// Both the Host protocol and a model tool call decode into these fields.
pub const Arguments = struct {
    pub const Key = enum { query, cursor, kinds, archive, limit };
    seen: std.enums.EnumSet(Key) = .empty,
    start: Start = .{ .query = .{} },
    cursor: Cursor = .{},

    pub fn request(self: *const Arguments) error{ InvalidQuery, InvalidCursor }!Request {
        if (self.seen.contains(.cursor)) {
            if (self.seen.count() != 1 or self.cursor.len == 0) return error.InvalidCursor;
            return .{ .continue_from = self.cursor };
        }
        if (!self.seen.contains(.query) or self.start.query.len == 0 or self.start.kinds.count() == 0 or
            self.start.limit == 0 or self.start.limit > max_hits) return error.InvalidQuery;
        return .{ .start = self.start };
    }
};

pub const Field = enum { text, name, description, label };

pub const Highlight = struct {
    offset: u16,
    length: u16,
};

pub const Witness = struct {
    field: Field,
    part: ?u32 = null,
    byte_offset: u64,
    snippet: Bounded(max_snippet_bytes),
    highlights: [1]Highlight,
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

const std = @import("std");
const read = @import("../../action_read.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const outcome_code = @import("../../outcome_code.zig");
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const content_parts = @import("content_parts.zig");
const utf8 = @import("../../utf8_validation.zig");

pub fn unstarted(comptime alias: []const u8) []const u8 {
    const prefix = if (alias.len == 0) "" else alias ++ ".";
    return prefix ++ "attempt_ordinal=0 AND " ++ prefix ++ "peer_outbox_id IS NULL";
}

pub fn inFlight(comptime alias: []const u8) []const u8 {
    const prefix = if (alias.len == 0) "" else alias ++ ".";
    return "(" ++ prefix ++ "attempt_ordinal<>0 OR " ++ prefix ++ "peer_outbox_id IS NOT NULL)";
}

pub const metadata = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.authorized," ++ inFlight("action") ++ " AS in_flight,action.acceptance_position,action.resolution_code," ++ content.Field.columns("final", "action.resolution_content_id") ++
        " FROM action_operation action JOIN session s ON s.session_ref=action.session_ref " ++ content.Field.join("final", "action.resolution_content_id") ++ "WHERE action.session_ref=?1 AND action.action_id=?2",
    .Args = struct { session: []const u8, action_id: u64 },
    .Row = struct {
        authorized: bool,
        in_flight: bool,
        acceptance_position: ?rsql.Positive,
        resolution_code: ?Bounded(outcome_code.max_bytes),
        final_ref: ?rsql.Positive,
        final_length: ?u64,
        final_digest: ?[32]u8,
        final_private: ?bool,
        final_form: ?u8,
    },
    .cardinality = .optional,
});

const next_value = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT v.ordinal,v.publication_key,v.published_at," ++ content.Field.columns("value", "v.content_id") ++ " FROM action_value v " ++ content.Field.join("value", "v.content_id") ++
        "WHERE v.action_id=?1 AND v.ordinal>?2 ORDER BY v.ordinal" ++ std.fmt.comptimePrint(" LIMIT {d}", .{read.page_items + 1}),
    .Args = struct { action_id: u64, after: u64 },
    .Row = struct { ordinal: rsql.Positive, publication_key: Bounded(128), published_at: rsql.Positive, value_ref: rsql.Positive, value_length: ?u64, value_digest: ?[32]u8, value_private: ?bool, value_form: ?u8 },
    .cardinality = .each,
});

test "published value page queries limit rows in SQLite and MySQL" {
    const limit = std.fmt.comptimePrint(" LIMIT {d}", .{read.page_items + 1});
    try std.testing.expect(std.mem.endsWith(u8, next_value.sql, limit));
    try std.testing.expect(std.mem.endsWith(u8, comptime next_value.mysql.prepared(), limit));
}

const ValueRows = struct {
    rows: [read.page_items + 1]next_value.Row = undefined,
    count: usize = 0,

    pub fn visit(self: *ValueRows, row: *const next_value.Row) bool {
        self.rows[self.count] = row.*;
        self.count += 1;
        return self.count < self.rows.len;
    }
};

const transition = @import("../transition.zig");

const Steps = transition.rounds(.{ .facts = .{.always}, .value = .{.raw}, .resolution = .{.raw} });

pub const Query = struct {
    pub const rounds = Steps;
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Ordinary = error{ ActionNotFound, InvalidCursor };
    pub const Result = void;

    page: Page,

    pub fn restart(q: *Query) void {
        q.page.values.* = .{};
        q.page.selected = null;
    }

    pub fn step(q: *Query, r: *transition.Round(Query), ran: ?rounds.At) !transition.Next(Query) {
        if (try q.page.advance(r, ran)) |at| return .{ .round = at };
        return .{ .done = {} };
    }
};

pub const Page = struct {
    request: *const read.Request,
    out: *read.Read,
    values: *ValueRows,
    selected: metadata.Result = null,

    pub fn init(arena: std.mem.Allocator, request: *const read.Request, out: *read.Read) !Page {
        const rows = try arena.create(ValueRows);
        rows.* = .{};
        return .{ .request = request, .out = out, .values = rows };
    }

    fn advance(q: *Page, a: anytype, ran: ?Steps.At) !?Steps.At {
        const request = q.request;
        const out = q.out;
        const page = &out.values;
        switch (ran orelse {
            if (request.action_id == 0 or request.action_id > std.math.maxInt(i64)) return error.ActionNotFound;
            if (request.after > std.math.maxInt(i64)) return error.InvalidCursor;
            a.read(metadata, .{ .session = request.session.slice(), .action_id = request.action_id }, &q.selected);
            a.readEach(next_value, .{ .action_id = request.action_id, .after = request.after }, read.page_items + 1, q.values);
            return .facts;
        }) {
            .facts => {
                const row = q.selected orelse return error.ActionNotFound;
                out.session = request.session;
                out.action_id = request.action_id;
                out.status = .{ .pending = if (row.in_flight) .attempted else if (row.authorized) .queued else .waiting_approval };
                page.count = 0;
                page.length = 0;
                page.next = request.after;
                page.more = false;
            },
            .value => {
                const item = &page.items[page.count - 1];
                const bytes = page.bytes[item.start..page.length];
                var check: content.DigestCheck = .{};
                if (!check.absorb(item.content.value.text, 0, bytes) or !std.unicode.utf8ValidateSlice(bytes)) return error.CorruptStore;
            },
            .resolution => {
                try finishWindow(request, &out.status.resolved);
                return null;
            },
        }
        while (page.count < q.values.count) {
            const row = q.values.rows[page.count];
            const field = try content.Field.of(row, "value");
            const available = try content_parts.publicAvailable(field, null);
            const len: usize = switch (available) {
                .unavailable => 0,
                .value => |value| if (value != .text or value.text.length > read.page_bytes) return error.CorruptStore else @intCast(value.text.length),
            };
            if (page.count == read.page_items or len > page.bytes.len - page.length) {
                page.more = true;
                break;
            }
            page.items[page.count] = .{ .ordinal = row.ordinal.get(), .key = row.publication_key, .published_at = row.published_at.get(), .content = available, .start = page.length, .length = len };
            page.count += 1;
            page.length += len;
            page.next = row.ordinal.get();
            if (len != 0) {
                try a.readRaw(field.present.content_id, 0, page.bytes[page.length - len .. page.length]);
                return .value;
            }
        }
        const final = try resolution(q.selected.?) orelse {
            if (request.offset != 0) return error.InvalidCursor;
            return null;
        };
        const saved: read.Resolution = .{ .position = final.position, .code = final.code, .content = try content_parts.publicAvailable(final.content, .{ .action = request.action_id }) };
        const reference = switch (saved.content) {
            .value => |value| switch (value) {
                .text => |reference| reference,
                .parts => null,
            },
            .unavailable => null,
        } orelse {
            if (request.offset != 0) return error.InvalidCursor;
            out.status = .{ .resolved_without_window = saved };
            return null;
        };
        if (request.offset > reference.length) return error.InvalidCursor;
        out.status = .{ .resolved = .{
            .resolution = saved,
            .window = .{ .offset = request.offset, .next = request.offset, .more = false, .text = .{ .len = 0 } },
        } };
        if (request.offset == reference.length) return null;
        const window = &out.status.resolved.window;
        window.text.len = @intCast(@min(reference.length - request.offset, window.text.bytes.len));
        try a.readRaw(final.content.present.content_id, request.offset, window.text.bytes[0..window.text.len]);
        return .resolution;
    }
};

fn finishWindow(request: *const read.Request, result: *read.Final) !void {
    const window = &result.window;
    const reference = result.resolution.content.value.text;
    const count = window.text.len;
    var check: content.DigestCheck = .{};
    if (!check.absorb(reference, request.offset, window.text.bytes[0..count])) return error.CorruptStore;
    if (count != 0 and window.text.bytes[0] & 0xc0 == 0x80) return error.InvalidCursor;
    const bytes = window.text.bytes[0..count];
    const kept = if (request.offset + count < reference.length) utf8.completePrefix(bytes) else bytes;
    if (!std.unicode.utf8ValidateSlice(kept) or (count != 0 and kept.len == 0)) return error.CorruptStore;
    window.text.len = kept.len;
    window.next = request.offset + kept.len;
    window.more = window.next < reference.length;
}

pub fn actionRead(a: anytype, request: *const read.Request, out: *read.Read) !void {
    var values: ValueRows = .{};
    var query: Page = .{ .request = request, .out = out, .values = &values };
    var ran: ?Steps.At = null;
    while (try query.advance(a, ran)) |at| {
        if (at == .facts) try a.run();
        ran = at;
    }
}

pub const SavedResolution = struct {
    position: u64,
    code: Bounded(outcome_code.max_bytes),
    content: content.Field,

    pub fn value(saved: *const SavedResolution) error{CorruptStore}!?content.Value {
        return switch (saved.content) {
            .present => |found| try found.value(),
            .unavailable => null,
        };
    }
};

fn readMetadata(a: anytype, session: []const u8, action_id: u64) !metadata.Result {
    var selected: metadata.Result = null;
    a.read(metadata, .{ .session = session, .action_id = action_id }, &selected);
    try a.run();
    return selected;
}

pub fn savedResolution(selected: metadata.Result) !?SavedResolution {
    const row = selected orelse return null;
    return try resolution(row) orelse error.CorruptStore;
}

pub fn readPublicResolution(a: anytype, session: []const u8, action_id: u64) !SavedResolution {
    const row = try readMetadata(a, session, action_id) orelse return error.ContentNotFound;
    return try resolution(row) orelse error.ContentNotFound;
}

fn resolution(row: metadata.Row) !?SavedResolution {
    const position = row.acceptance_position orelse {
        if (row.resolution_code != null or row.final_ref != null) return error.CorruptStore;
        return null;
    };
    const field = try content.Field.maybe(row, "final") orelse return error.CorruptStore;
    if (field == .present and field.present.metadata.private) return error.CorruptStore;
    return .{ .position = position.get(), .code = row.resolution_code orelse return error.CorruptStore, .content = field };
}

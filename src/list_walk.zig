const std = @import("std");
const protocol_reply = @import("protocol_reply.zig");
const view = @import("overview_view.zig");

const Self = @This();

traversal: protocol_reply.SessionTraversal = .init(null),
since_walk: bool = false,
budget_ns: i96 = frame_ns,

pub fn start(request: view.ListRequest) Self {
    var traversal: protocol_reply.SessionTraversal = .init(request.since);
    traversal.archive = request.archive;
    return .{ .traversal = traversal, .since_walk = request.since != null };
}

pub fn page(self: *Self, fetched: *const protocol_reply.SessionListPage, rows: *[view.max_page_rows]view.Listed) view.Page {
    return .of(&self.traversal, fetched, rows, self.since_walk);
}

pub const max_batch_pages = 32;
pub const frame_ns = 16 * std.time.ns_per_ms;

pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(view.Listed) = .empty,
    restarts: bool = false,
    answer: ?view.Answer = null,
    pages: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Batch {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
    }

    pub fn add(self: *Batch, next: view.Page) error{OutOfMemory}!void {
        const gpa = self.arena.allocator();
        if (next.restarts) {
            self.rows.clearRetainingCapacity();
            self.restarts = true;
        }
        try self.rows.ensureUnusedCapacity(gpa, next.rows.len);
        for (next.rows) |row| self.rows.appendAssumeCapacity(try row.dupe(gpa));
        self.answer = next.answer;
        self.pages += 1;
    }

    pub fn done(self: *const Batch, elapsed_ns: i96, budget_ns: i96) bool {
        return self.answer != null or self.pages >= max_batch_pages or elapsed_ns >= budget_ns;
    }

    pub fn page(self: *const Batch) view.Page {
        return .{ .rows = self.rows.items, .restarts = self.restarts, .answer = self.answer };
    }
};

fn testRow(reference: view.Reference, model: []const u8, label: ?[]const u8) view.Listed {
    return .{ .reference = reference, .model = model, .label = label, .provider = view.pn(.codex), .state = .{ .idle = .{ .since = 1 } }, .state_change_at = 1, .subtree_state_change_at = 1, .descendant_count = 0, .descendant_needs_you_count = 0 };
}

test "a walk batch keeps what page-by-page delivery would" {
    const last: view.Answer = .{ .delta = .full, .since = .{ .instance = @splat(1), .generation = 2 } };
    const Sent = struct { rows: []const u8, restarts: bool = false, answer: ?view.Answer = null };
    for ([_]struct { pages: []const Sent, rows: []const u8, restarts: bool = false, answer: ?view.Answer = null }{
        .{ .pages = &.{.{ .rows = "ab" }}, .rows = "ab" },
        .{ .pages = &.{ .{ .rows = "ab" }, .{ .rows = "" }, .{ .rows = "c", .answer = last } }, .rows = "abc", .answer = last },
        .{ .pages = &.{ .{ .rows = "ab" }, .{ .rows = "cd", .restarts = true }, .{ .rows = "e" } }, .rows = "cde", .restarts = true },
        .{ .pages = &.{ .{ .rows = "ab" }, .{ .rows = "", .restarts = true, .answer = last } }, .rows = "", .restarts = true, .answer = last },
    }) |case| {
        var batch: Batch = .init(std.testing.allocator);
        defer batch.deinit();
        for (case.pages) |sent| {
            var rows: [view.max_page_rows]view.Listed = undefined;
            var text: [view.max_page_rows]u8 = undefined;
            for (sent.rows, rows[0..sent.rows.len], text[0..sent.rows.len]) |name, *row, *byte| {
                byte.* = name;
                row.* = testRow(@splat(name), byte[0..1], byte[0..1]);
            }
            try batch.add(.{ .rows = rows[0..sent.rows.len], .restarts = sent.restarts, .answer = sent.answer });
            @memset(&text, '?');
        }
        const merged = batch.page();
        try std.testing.expectEqual(case.rows.len, merged.rows.len);
        for (case.rows, merged.rows) |name, row| {
            try std.testing.expectEqual(name, row.reference[0]);
            try std.testing.expectEqualStrings(&.{name}, row.model);
            try std.testing.expectEqualStrings(&.{name}, row.label.?);
        }
        try std.testing.expectEqual(case.restarts, merged.restarts);
        try std.testing.expectEqualDeep(case.answer, merged.answer);
    }
}

test "a walk batch ends at the walk's end, a frame, or its page bound" {
    var batch: Batch = .init(std.testing.allocator);
    defer batch.deinit();
    try batch.add(.{ .rows = &.{}, .answer = null });
    try std.testing.expect(!batch.done(frame_ns - 1, frame_ns));
    try std.testing.expect(batch.done(frame_ns, frame_ns));
    try std.testing.expect(batch.done(0, 0));
    for (1..max_batch_pages) |_| {
        try std.testing.expect(!batch.done(0, frame_ns));
        try batch.add(.{ .rows = &.{}, .answer = null });
    }
    try std.testing.expect(batch.done(0, frame_ns));
    batch.pages = 1;
    try batch.add(.{ .rows = &.{}, .answer = .{ .delta = .full, .since = .{ .instance = @splat(1), .generation = 1 } } });
    try std.testing.expect(batch.done(0, frame_ns));
}

test "a walk starts where the core asked" {
    const walk: Self = .start(.{ .since = null, .archive = .archived });
    try std.testing.expectEqual(.archived, walk.traversal.archive);
    try std.testing.expect(!walk.since_walk);
    try std.testing.expectEqual(null, walk.traversal.since);
}

test "a walk asks for the page after an empty one that says there is more" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const wire = "{\"version\":\"" ++ @import("protocol.zig").wire_version ++ "\",\"type\":\"session_list\",\"sessions\":[],\"delta\":\"full\",\"since\":\"00000000000000000000000000000000.1\",\"next\":{\"after\":\"3\",\"ceiling\":\"9\"}}";
    const file = try tmp.dir.createFile(io, "empty-page", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, wire, 0);
    const fetched = try protocol_reply.SessionListPage.read(io, file, wire.len, null, .{});
    var walk: Self = .start(.{ .since = null, .archive = .active });
    var rows: [view.max_page_rows]view.Listed = undefined;
    const shown = walk.page(&fetched, &rows);
    try std.testing.expectEqual(0, shown.rows.len);
    try std.testing.expectEqual(null, shown.answer);
    try std.testing.expectEqual(3, walk.traversal.cursor.after);
    try std.testing.expectEqual(9, walk.traversal.cursor.ceiling);
}

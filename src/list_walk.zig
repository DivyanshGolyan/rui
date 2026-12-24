const std = @import("std");
const protocol_reply = @import("protocol_reply.zig");
const view = @import("overview_view.zig");

const Self = @This();

traversal: protocol_reply.SessionTraversal = .init(null),
since_walk: bool = false,

pub fn start(request: view.ListRequest) Self {
    var traversal: protocol_reply.SessionTraversal = .init(request.since);
    traversal.archive = request.archive;
    return .{ .traversal = traversal, .since_walk = request.since != null };
}

pub fn page(self: *Self, fetched: *const protocol_reply.SessionListPage, rows: *[view.max_page_rows]view.Listed) view.Page {
    return .of(&self.traversal, fetched, rows, self.since_walk);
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

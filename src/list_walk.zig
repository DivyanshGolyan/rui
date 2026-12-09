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

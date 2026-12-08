//! A chat list read in progress: the overview core asks for a list (`ListRequest`), and the shell walks the
//! Host's pages with this cursor until a page answers it. Runtime bookkeeping of a running read, not a person's
//! choice: what to list and when comes from the core.
const std = @import("std");
const protocol_reply = @import("protocol_reply.zig");
const view = @import("overview_view.zig");

const Self = @This();

traversal: protocol_reply.SessionTraversal = .init(null),
/// The walk started from a since token, so a full page restarts it rather than answering it.
since_walk: bool = false,

/// Starts the walk the core asked for.
pub fn start(request: view.ListRequest) Self {
    var traversal: protocol_reply.SessionTraversal = .init(request.since);
    traversal.archive = request.archive;
    return .{ .traversal = traversal, .since_walk = request.since != null };
}

/// Folds a fetched page into the walk; the page answers the request unless more pages remain.
pub fn page(self: *Self, fetched: *const protocol_reply.SessionListPage, rows: *[view.max_page_rows]view.Listed) view.Page {
    return .of(&self.traversal, fetched, rows, self.since_walk);
}

test "a walk starts where the core asked" {
    const walk: Self = .start(.{ .since = null, .archive = .archived });
    try std.testing.expectEqual(.archived, walk.traversal.archive);
    try std.testing.expect(!walk.since_walk);
    try std.testing.expectEqual(null, walk.traversal.since);
}

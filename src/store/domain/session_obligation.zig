const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const projection = @import("obligation_projection.zig");

pub const read = rsql.Read(.{
    .sql = "SELECT (SELECT obligation_since FROM session WHERE session_ref=?1) AS owed_since," ++ backgroundSql("?1") ++ " AS background",
    .Args = struct { session: []const u8 },
    .Row = struct { owed_since: ?rsql.Positive, background: bool },
    .cardinality = .each,
});

/// A Session's own unresolved background Action is not owed work: the Session has settled and
/// the Action's final value arrives later as ordinary input. It only keeps a stop worth offering.
pub fn backgroundSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM action_operation action @index(action_operation_acceptance) WHERE action.session_ref=" ++ session ++
        " AND action.acceptance_position IS NULL AND action.background_position IS NOT NULL AND action.resolution_code IS NULL)";
}

pub const firstChildSql = projection.firstChildSql;

const Ref = Bounded(session_id.bytes);
const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
const update = rsql.ObligationProjection(.{ .sql = projection.projection_sql, .Args = Args });
// Asking for position and notification work alone still rejects a cyclic parent path.
const cycle_guard = rsql.ObligationProjection(.{
    .sql = projection.path_sql ++ "SELECT s.session_ref,s.obligation_since AS saved_since,0 AS owed_since " ++
        "FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref WHERE " ++ projection.cycle_sql,
    .Args = Args,
});
const ancestors = rsql.Read(.{
    .sql = projection.path_sql ++ "SELECT s.session_ref,s.workspace_key,s.next_position FROM session s JOIN obligation_path p ON p.session_ref=s.session_ref",
    .Args = Args,
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .each,
    .compound = true,
});

pub fn reconcile(a: anytype, changed: []const rsql.SessionHead, inputs_changed: bool) void {
    std.debug.assert(changed.len > 0 and changed.len <= 4);
    var args: Args = undefined;
    inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
        @field(args, field) = .{ .bytes = changed[@min(index, changed.len - 1)].ref, .len = session_id.bytes };
    }
    if (inputs_changed) a.write(update, args) else a.write(cycle_guard, args);
    a.readEach(ancestors, args, std.math.maxInt(u64), a);
}

pub fn hint(a: anytype, row: *const ancestors.Row) bool {
    a.obligationTouch(row.session);
    return true;
}

test "obligation projection renders one grouped MySQL frontier with the original four bindings" {
    const rendered = comptime update.mysql.prepared();
    try std.testing.expect(std.mem.startsWith(u8, rendered, "UPDATE session JOIN (SELECT session_ref,min(saved_since) AS saved_since,min(owed_since) AS owed_since FROM (WITH RECURSIVE obligation_walk("));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "SET session.obligation_since=obligation_new.owed_since WHERE (NOT (obligation_new.owed_since <=> obligation_new.saved_since))"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "WITH RECURSIVE obligation_walk("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "GROUP BY session_ref"));
    try std.testing.expectEqualDeep(@as([]const rsql.Slot, &.{ .{ .argument = 0 }, .{ .argument = 1 }, .{ .argument = 2 }, .{ .argument = 3 } }), update.mysql.slots);
    try std.testing.expectEqual(@as(usize, 0), update.session_fields.len);
    try std.testing.expect(update.guarded);
}

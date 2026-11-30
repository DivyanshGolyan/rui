const std = @import("std");
const gone = @import("../gone.zig");
const schema = @import("../schema.zig");

// A link with a gone endpoint obligates nothing (gone.zig's link_absent), so the
// pick and pending reads of a forward require both ends present. An owed stop
// needs only its child: a gone cause already reads as stopped through the row.
pub fn present(comptime column: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session link_end WHERE link_end.session_ref=" ++ column ++ ")";
}

pub fn forwardPresent(comptime alias: []const u8) []const u8 {
    return present(alias ++ ".target_ref") ++ " AND " ++ present(alias ++ ".child_ref");
}

pub fn owedStopPresent(comptime alias: []const u8) []const u8 {
    return present(alias ++ ".child_ref");
}

const link_absent = comptime blk: {
    var names: []const []const u8 = &.{};
    for (schema.tables) |table| for (table.foreign_keys) |key| {
        if (gone.outcome(table.name, key) != .link_absent) continue;
        var columns: []const u8 = "";
        for (key.columns, 0..) |column, position| columns = columns ++ (if (position == 0) "" else ",") ++ column;
        names = names ++ .{table.name ++ "(" ++ columns ++ ")->" ++ key.references};
    };
    break :blk names;
};

test "link_absent references are exactly the session link columns" {
    const want = [_][]const u8{
        "session_forward(target_ref)->session",
        "session_forward(child_ref)->session",
        "session_stop_owed(child_ref)->session",
        "session_stop_owed(cause_ref)->session",
    };
    try std.testing.expectEqual(want.len, link_absent.len);
    for (want) |name| {
        var listed = false;
        for (link_absent) |found| listed = listed or std.mem.eql(u8, found, name);
        try std.testing.expect(listed);
    }
}

const std = @import("std");
const gone = @import("../gone.zig");
const rsql = @import("../rsql.zig");
const schema = @import("../schema.zig");

pub const Kind = enum { approval, ending };

pub fn present(comptime column: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session inbox_end WHERE inbox_end.session_ref=" ++ column ++ ")";
}

const close_gone = rsql.Write(.{
    .sql = "UPDATE session_inbox SET applied_at=@now,outcome='gone' WHERE inbox_id=?1 AND applied_at=0",
    .Args = struct { inbox_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn queueGone(a: anytype, inbox_id: u64) void {
    a.write(close_gone, .{ .inbox_id = inbox_id });
}

const inbox_gone = blk: {
    var names: []const []const u8 = &.{};
    for (schema.tables) |table| for (table.foreign_keys) |key| {
        if (gone.outcome(table.name, key) != .inbox_gone) continue;
        var columns: []const u8 = "";
        for (key.columns, 0..) |column, position| columns = columns ++ (if (position == 0) "" else ",") ++ column;
        names = names ++ .{table.name ++ "(" ++ columns ++ ")->" ++ key.references};
    };
    break :blk names;
};

test "inbox_gone references are exactly the session inbox columns" {
    const want = [_][]const u8{
        "session_inbox(target_ref)->session",
        "session_inbox(source_ref)->session",
    };
    try std.testing.expectEqual(want.len, inbox_gone.len);
    for (want) |name| {
        var listed = false;
        for (inbox_gone) |found| listed = listed or std.mem.eql(u8, found, name);
        try std.testing.expect(listed);
    }
}

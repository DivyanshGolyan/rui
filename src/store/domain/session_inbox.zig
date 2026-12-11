const std = @import("std");
const gone = @import("../gone.zig");
const rsql = @import("../rsql.zig");
const schema = @import("../schema.zig");

pub const Kind = enum { approval, ending, stop };

pub fn present(comptime column: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session inbox_end WHERE inbox_end.session_ref=" ++ column ++ ")";
}

pub fn openStop(comptime prefix: []const u8) []const u8 {
    return prefix ++ "applied_at=0 AND " ++ prefix ++ "kind='stop'";
}

pub fn stopOwed(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session_inbox owed WHERE " ++ openStop("owed.") ++ " AND owed.target_ref=" ++ session ++ ")";
}

const close_gone = rsql.Write(.{
    .sql = "UPDATE session_inbox SET applied_at=@now,outcome='gone' WHERE inbox_id=?1 AND applied_at=0",
    .Args = struct { inbox_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn queueGone(a: anytype, inbox_id: u64) void {
    a.write(close_gone, .{ .inbox_id = inbox_id });
}

pub fn goneEnds(kind: Kind, target: bool, source: bool) bool {
    return !target or (kind != .stop and !source);
}

test "a signal is gone when its receiver is gone, or the origin of a forward is gone" {
    const cases = [_]struct { kind: Kind, target: bool, source: bool, gone: bool }{
        .{ .kind = .stop, .target = true, .source = true, .gone = false },
        .{ .kind = .stop, .target = true, .source = false, .gone = false },
        .{ .kind = .stop, .target = false, .source = true, .gone = true },
        .{ .kind = .stop, .target = false, .source = false, .gone = true },
        .{ .kind = .approval, .target = true, .source = true, .gone = false },
        .{ .kind = .approval, .target = true, .source = false, .gone = true },
        .{ .kind = .approval, .target = false, .source = true, .gone = true },
        .{ .kind = .ending, .target = true, .source = true, .gone = false },
        .{ .kind = .ending, .target = true, .source = false, .gone = true },
        .{ .kind = .ending, .target = false, .source = false, .gone = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.gone, goneEnds(case.kind, case.target, case.source));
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

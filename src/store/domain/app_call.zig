//! App calls: Actions whose runner is the app. A call waits as a row in `app_call`, so it holds
//! no custody record and no Active Capacity credit. Its wait limit (the frozen record's
//! `wait_ms`) runs from when it is ready: when it was written authorized, or when ask mode
//! allowed it. A call nobody answers by then settles `failed` with text naming the wait.
//! Every other path (stop, deny, background) resolves the Action as for any runner; the row's
//! deadline then passes harmlessly and the expiry in `app_call_steps.zig` clears it. This module
//! only reads and writes the row, so the Action domain may call it without a cycle.

const std = @import("std");
const rsql = @import("../rsql.zig");

const insert = rsql.Write(.{
    .sql = "INSERT INTO app_call(action_id,wait_ms,wait_until) SELECT ?1,tool.wait_ms,CASE WHEN ?4 THEN @now*1000+tool.wait_ms END " ++
        "FROM model_operation operation JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE operation.operation_id=?2 AND tool.name=?3 AND tool.owner='app'",
    .Args = struct { action_id: u64, operation_id: u64, name: []const u8, ready: bool },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

/// Writes the row beside its Action, in the transaction that writes the Action. The wait limit is the
/// frozen offer's record's, so a later declaration never changes a call already made.
pub fn record(a: anytype, action_id: u64, operation_id: u64, name: []const u8, ready: bool) void {
    a.writeCount(insert, .{ .action_id = action_id, .operation_id = operation_id, .name = name, .ready = ready }, 1);
    if (ready) noteWaits(a);
}

/// Tells the Host's deadline reader that this transaction changed a wait. A transaction that rolls
/// back only costs the Host one more read.
pub fn noteWaits(a: anytype) void {
    const T = @typeInfo(@TypeOf(a)).pointer.child;
    if (comptime @hasDecl(T, "noteAppCallWaits")) a.noteAppCallWaits() else a.store.noteAppCallWaits();
}

const next_due = rsql.Read(.{
    .sql = "SELECT wait_until FROM app_call WHERE wait_until IS NOT NULL ORDER BY wait_until LIMIT 1",
    .Args = struct {},
    .Row = struct { wait_until: u64 },
    .cardinality = .optional,
});

/// When the earliest wait ends, in Unix milliseconds; null when no call waits.
pub fn nextDue(a: anytype) !?u64 {
    var row: next_due.Result = null;
    a.read(next_due, .{}, &row);
    try a.run();
    return if (row) |found| found.wait_until else null;
}

const start_wait = rsql.Write(.{
    .sql = "UPDATE app_call SET wait_until=@now*1000+wait_ms WHERE action_id=?1 AND wait_until IS NULL",
    .Args = struct { action_id: u64 },
    .expect = .{ .at_most = 1 },
});

/// An allowed Action starts its wait now when it is an app call; any other Action has no row.
pub fn allowed(a: anytype, action_id: u64) void {
    a.write(start_wait, .{ .action_id = action_id });
    noteWaits(a);
}

pub const max_expired_text_bytes = 64;

/// The result the model reads when no app answered in time. It names the stage and the limit.
pub fn expiredText(wait_ms: u64, buffer: *[max_expired_text_bytes]u8) []const u8 {
    const Unit = struct { ms: u64, name: []const u8 };
    const units = [_]Unit{ .{ .ms = 3_600_000, .name = "hour" }, .{ .ms = 60_000, .name = "minute" }, .{ .ms = 1_000, .name = "second" } };
    for (units) |unit| if (wait_ms % unit.ms == 0) {
        const count = wait_ms / unit.ms;
        return std.fmt.bufPrint(buffer, "No app claimed this call within {d} {s}{s}.", .{ count, unit.name, if (count == 1) "" else "s" }) catch unreachable;
    };
    return std.fmt.bufPrint(buffer, "No app claimed this call within {d} ms.", .{wait_ms}) catch unreachable;
}

test "the expiry text names the wait in its largest whole unit" {
    var buffer: [max_expired_text_bytes]u8 = undefined;
    const cases = [_]struct { u64, []const u8 }{
        .{ 900_000, "No app claimed this call within 15 minutes." },
        .{ 60_000, "No app claimed this call within 1 minute." },
        .{ 3_600_000, "No app claimed this call within 1 hour." },
        .{ 7_200_000, "No app claimed this call within 2 hours." },
        .{ 90_000, "No app claimed this call within 90 seconds." },
        .{ 1_000, "No app claimed this call within 1 second." },
        .{ 1_500, "No app claimed this call within 1500 ms." },
        .{ std.math.maxInt(u64), "No app claimed this call within 18446744073709551615 ms." },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], expiredText(case[0], &buffer));
}

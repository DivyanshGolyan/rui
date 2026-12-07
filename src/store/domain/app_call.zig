//! App calls: Actions whose runner is the app. A call waits as a row in `app_call`, so it holds
//! no custody record and no Active Capacity credit. Its wait limit (the frozen record's
//! `wait_ms`) runs from when it is ready: when it was written authorized, or when ask mode
//! allowed it. A call nobody answers by then settles `failed` with text naming the wait.
//! Every other path (stop, deny, background) resolves the Action as for any runner; the row's
//! deadline then passes harmlessly and the expiry in `app_call_steps.zig` clears it. This module
//! only reads and writes the row, so the Action domain may call it without a cycle.

const std = @import("std");
const rsql = @import("../rsql.zig");

pub const handle_bytes = 32;

/// A range of claim handles, `low` inclusive and `high` exclusive.
pub const Range = struct { low: [handle_bytes]u8, high: [handle_bytes]u8 };

/// A Host instance's claimant number: the first four bytes of its instance id.
pub fn instanceNumber(instance: [16]u8) u32 {
    return std.mem.readInt(u32, instance[0..4], .big);
}

/// The claimant line a handle names, from its second 8 hex digits.
pub fn lineOf(handle: []const u8) ?u32 {
    if (handle.len != handle_bytes) return null;
    return std.fmt.parseInt(u32, handle[8..16], 16) catch null;
}

/// Whether a claimant line of this Host is still open; the Host owns the answer.
pub const OpenLine = struct {
    context: *const anyopaque,
    contains: *const fn (context: *const anyopaque, line: u64) bool,
};

/// Who holds a claimed call. Its handle is the attempt's `sender_handle`: 8 hex digits of the Host
/// instance, 8 of the claimant line, then 16 of the claim. So the settle guard checks a claimant like
/// any attempt's sender, and a line's or an instance's claims are one prefix range of the handle index.
pub const Claimant = struct {
    instance: u32,
    line: u32,

    pub fn handle(self: Claimant, claim: u64) [handle_bytes]u8 {
        var out: [handle_bytes]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>8}{x:0>8}{x:0>16}", .{ self.instance, self.line, claim }) catch unreachable;
        return out;
    }

    /// Every claim any line of this Host instance made.
    pub fn instanceRange(instance: u32) Range {
        var prefix: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&prefix, "{x:0>8}", .{instance}) catch unreachable;
        return prefixRange(&prefix);
    }

    fn prefixRange(prefix: []const u8) Range {
        var range: Range = .{ .low = @splat('0'), .high = @splat('0') };
        @memcpy(range.low[0..prefix.len], prefix);
        @memcpy(range.high[0..prefix.len], prefix);
        // 'g' sorts after every hex digit, so the range holds exactly the handles with this prefix.
        range.high[prefix.len] = 'g';
        return range;
    }
};

test "a claimant's handles name its line and fall in its instance's range, and no other instance's" {
    const claimant: Claimant = .{ .instance = 0xa1b2c3d4, .line = 7 };
    const handle = claimant.handle(0xffff_ffff_ffff_ffff);
    try std.testing.expectEqualStrings("a1b2c3d400000007ffffffffffffffff", &handle);
    const inside = struct {
        fn check(range: Range, value: []const u8) bool {
            return std.mem.order(u8, &range.low, value) != .gt and std.mem.order(u8, value, &range.high) == .lt;
        }
    }.check;
    try std.testing.expectEqual(@as(?u32, 7), lineOf(&handle));
    try std.testing.expectEqual(@as(?u32, 0xffff_ffff), lineOf(&(Claimant{ .instance = 0, .line = 0xffff_ffff }).handle(0)));
    try std.testing.expectEqual(@as(?u32, null), lineOf("a1b2c3d4"));
    try std.testing.expect(inside(Claimant.instanceRange(0xa1b2c3d4), &handle));
    try std.testing.expect(inside(Claimant.instanceRange(0xa1b2c3d4), &claimant.handle(0)));
    try std.testing.expect(!inside(Claimant.instanceRange(0xa1b2c3d5), &handle));
    try std.testing.expect(!inside(Claimant.instanceRange(0xa1b2c3d3), &handle));
}

/// What the model reads when the line that claimed a call closed before the app answered.
pub const cut_off_text = "The app's connection closed while it held this call. The app may have run it; it was not automatically repeated.";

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

pub const max_expired_text_bytes = 96;

/// Whether an app claimed the call before its wait ended.
pub const Stage = enum { unclaimed, claimed };

/// The result the model reads when no app answered in time. It names the stage and the limit.
pub fn expiredText(stage: Stage, wait_ms: u64, buffer: *[max_expired_text_bytes]u8) []const u8 {
    const lead = switch (stage) {
        .unclaimed => "No app claimed this call within",
        .claimed => "The app claimed this call but did not answer within",
    };
    const Unit = struct { ms: u64, name: []const u8 };
    const units = [_]Unit{ .{ .ms = 3_600_000, .name = "hour" }, .{ .ms = 60_000, .name = "minute" }, .{ .ms = 1_000, .name = "second" } };
    for (units) |unit| if (wait_ms % unit.ms == 0) {
        const count = wait_ms / unit.ms;
        return std.fmt.bufPrint(buffer, "{s} {d} {s}{s}.", .{ lead, count, unit.name, if (count == 1) "" else "s" }) catch unreachable;
    };
    return std.fmt.bufPrint(buffer, "{s} {d} ms.", .{ lead, wait_ms }) catch unreachable;
}

test "the expiry text names the stage and the wait in its largest whole unit" {
    var buffer: [max_expired_text_bytes]u8 = undefined;
    const cases = [_]struct { Stage, u64, []const u8 }{
        .{ .unclaimed, 900_000, "No app claimed this call within 15 minutes." },
        .{ .unclaimed, 60_000, "No app claimed this call within 1 minute." },
        .{ .unclaimed, 3_600_000, "No app claimed this call within 1 hour." },
        .{ .unclaimed, 7_200_000, "No app claimed this call within 2 hours." },
        .{ .unclaimed, 90_000, "No app claimed this call within 90 seconds." },
        .{ .unclaimed, 1_000, "No app claimed this call within 1 second." },
        .{ .unclaimed, 1_500, "No app claimed this call within 1500 ms." },
        .{ .unclaimed, std.math.maxInt(u64), "No app claimed this call within 18446744073709551615 ms." },
        .{ .claimed, 600_000, "The app claimed this call but did not answer within 10 minutes." },
        .{ .claimed, std.math.maxInt(u64), "The app claimed this call but did not answer within 18446744073709551615 ms." },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[2], expiredText(case[0], case[1], &buffer));
}

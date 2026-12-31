const std = @import("std");
const rsql = @import("../rsql.zig");

pub const handle_bytes = 32;

pub const Range = struct { low: [handle_bytes]u8, high: [handle_bytes]u8 };

fn instanceNumber(instance: [16]u8) u32 {
    return std.mem.readInt(u32, instance[0..4], .big);
}

fn lineOf(handle: []const u8) ?u32 {
    if (handle.len != handle_bytes) return null;
    return std.fmt.parseInt(u32, handle[8..16], 16) catch null;
}

pub const OpenLine = struct {
    context: *const anyopaque,
    contains: *const fn (context: *const anyopaque, line: u64) bool,

    pub fn holds(self: OpenLine, handle: []const u8) bool {
        const line = lineOf(handle) orelse return true;
        return self.contains(self.context, line);
    }
};

pub const Claimant = struct {
    instance: [16]u8,
    line: u32,

    pub fn handle(self: Claimant, claim: u64) [handle_bytes]u8 {
        var out: [handle_bytes]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>8}{x:0>8}{x:0>16}", .{ instanceNumber(self.instance), self.line, claim }) catch unreachable;
        return out;
    }

    pub fn instanceRange(instance: [16]u8) Range {
        var prefix: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&prefix, "{x:0>8}", .{instanceNumber(instance)}) catch unreachable;
        return prefixRange(&prefix);
    }

    fn prefixRange(prefix: []const u8) Range {
        var range: Range = .{ .low = @splat('0'), .high = @splat('0') };
        @memcpy(range.low[0..prefix.len], prefix);
        @memcpy(range.high[0..prefix.len], prefix);
        range.high[prefix.len] = 'f' + 1;
        return range;
    }
};

test "a claimant's handles name its line and fall in its instance's range, and no other instance's" {
    const id = struct {
        fn of(number: u32) [16]u8 {
            var out: [16]u8 = @splat(0x5a);
            std.mem.writeInt(u32, out[0..4], number, .big);
            return out;
        }
    }.of;
    const claimant: Claimant = .{ .instance = id(0xa1b2c3d4), .line = 7 };
    const handle = claimant.handle(0xffff_ffff_ffff_ffff);
    try std.testing.expectEqualStrings("a1b2c3d400000007ffffffffffffffff", &handle);
    const inside = struct {
        fn check(range: Range, value: []const u8) bool {
            return std.mem.order(u8, &range.low, value) != .gt and std.mem.order(u8, value, &range.high) == .lt;
        }
    }.check;
    try std.testing.expectEqual(@as(?u32, 7), lineOf(&handle));
    try std.testing.expectEqual(@as(?u32, 0xffff_ffff), lineOf(&(Claimant{ .instance = id(0), .line = 0xffff_ffff }).handle(0)));
    try std.testing.expectEqual(@as(?u32, null), lineOf("a1b2c3d4"));
    try std.testing.expect(inside(Claimant.instanceRange(id(0xa1b2c3d4)), &handle));
    try std.testing.expect(inside(Claimant.instanceRange(id(0xa1b2c3d4)), &claimant.handle(0)));
    try std.testing.expect(!inside(Claimant.instanceRange(id(0xa1b2c3d5)), &handle));
    try std.testing.expect(!inside(Claimant.instanceRange(id(0xa1b2c3d3)), &handle));
}

pub const cut_off_text = "The app's connection closed while it held this call. The app may have run it; it was not automatically repeated.";

pub const restart_limit_text = "The app lost this call after every restart its tool allows, so it was not run again.";

pub const CutOff = enum { indeterminate, offer_again, restart_limit };

pub fn restartWait(a: anytype, action_id: u64, session: rsql.SessionHead) !void {
    a.write(restart, .{ .action_id = action_id, .session = session, .now_ms = try a.milliseconds() });
    noteWaits(a);
}

pub fn decide(restarts_left: ?u64) CutOff {
    const left = restarts_left orelse return .indeterminate;
    return if (left > 0) .offer_again else .restart_limit;
}

test "a cut-off call is offered again only while it is safe and has restarts left" {
    try std.testing.expectEqual(CutOff.indeterminate, decide(null));
    try std.testing.expectEqual(CutOff.offer_again, decide(1));
    try std.testing.expectEqual(CutOff.offer_again, decide(16));
    try std.testing.expectEqual(CutOff.restart_limit, decide(0));
}

const offered_app = " FROM model_call operation JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
    "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
    "WHERE operation.operation_id=?2 AND operation.session_ref=action_operation.session_ref AND tool.name=?3 AND tool.owner='app')";

const insert = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE action_operation SET app_wait_ms=(SELECT tool.wait_ms" ++ offered_app ++
        ",app_wait_until=?4+(SELECT tool.wait_ms" ++ offered_app ++
        ",app_restarts_left=(SELECT CASE WHEN tool.replay='safe' THEN tool.restart_limit END" ++ offered_app ++
        " WHERE action_id=?1 AND session_ref=@session(?5) AND app_wait_ms IS NULL AND EXISTS(SELECT 1" ++ offered_app,
    .Args = struct { action_id: u64, operation_id: u64, name: []const u8, start_ms: ?u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn record(a: anytype, action_id: u64, session: rsql.SessionHead, operation_id: u64, name: []const u8, ready: bool) !void {
    a.write(insert, .{ .action_id = action_id, .operation_id = operation_id, .name = name, .start_ms = if (ready) try a.milliseconds() else null, .session = session });
    if (ready) noteWaits(a);
}

fn noteWaits(a: anytype) void {
    const T = @typeInfo(@TypeOf(a)).pointer.child;
    if (comptime @hasDecl(T, "noteAppCallWaits")) a.noteAppCallWaits() else a.lane.noteAppCallWaits();
}

const start_wait = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_wait_until=?3+app_wait_ms WHERE action_id=?1 AND session_ref=@session(?2) AND app_wait_ms IS NOT NULL AND app_wait_until IS NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead, now_ms: u64 },
    .expect = .{ .at_most = 1 },
});

pub fn allowed(a: anytype, action_id: u64, session: rsql.SessionHead) !void {
    const now = if (comptime @hasDecl(@TypeOf(a.*), "milliseconds")) try a.milliseconds() else try a.lane.transactionMilliseconds();
    a.write(start_wait, .{ .action_id = action_id, .session = session, .now_ms = now });
    noteWaits(a);
}

pub const Suspended = struct {
    const limit = 8;
    const eligible = rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT action.action_id," ++ rsql.session_head_columns ++ " FROM action_operation action @index(action_operation_open) " ++
            "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id " ++
            "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
            "WHERE action.session_ref=?1 AND action.resolved_at IS NULL AND action.action_id<=?2 AND action.app_wait_ms IS NOT NULL " ++
            "AND action.app_wait_until IS NULL AND " ++ @import("action.zig").ready_sql ++ " ORDER BY action.action_id LIMIT " ++ std.fmt.comptimePrint("{d}", .{limit}),
        .Args = struct { session: []const u8, last: u64 },
        .Row = struct { action_id: rsql.Positive, session: rsql.SessionHead },
        .cardinality = .{ .at_most = limit },
    });

    sessions: [rsql.HeadsRead.capacity]@import("../../change_ring.zig").Id = undefined,
    count: usize = 0,
    found: eligible.Result = undefined,

    pub fn advance(self: *Suspended, a: anytype, read: bool) !bool {
        if (read) {
            for (self.found.slice()) |row| try allowed(a, row.action_id.get(), row.session);
            if (self.found.len < limit) self.count -= 1;
        }
        if (self.count == 0) return false;
        a.read(eligible, .{ .session = &self.sessions[self.count - 1], .last = a.lane.host.identities().last_suspended_app }, &self.found);
        return true;
    }
};

const end_wait = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_wait_until=NULL WHERE action_id=?1 AND session_ref=@session(?2) AND app_wait_until IS NOT NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn endWait(a: anytype, action_id: u64, session: rsql.SessionHead) void {
    a.write(end_wait, .{ .action_id = action_id, .session = session });
    noteWaits(a);
}

const restart = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_restarts_left=app_restarts_left-1,app_wait_until=?3+app_wait_ms WHERE action_id=?1 AND session_ref=@session(?2) AND app_restarts_left>0",
    .Args = struct { action_id: u64, session: rsql.SessionHead, now_ms: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

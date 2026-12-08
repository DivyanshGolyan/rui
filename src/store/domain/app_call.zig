//! App calls: Actions whose runner is the app. A call waits as a row in `app_call`, so it holds
//! no custody record and no Active Capacity credit. Its wait limit (the frozen record's
//! `wait_ms`) runs from when it is ready: when it was written authorized, or when ask mode
//! allowed it. A call nobody answers by then settles `failed` with text naming the wait.
//! Every other path (stop, deny, background) resolves the Action as for any runner; the row's
//! deadline then passes harmlessly and the expiry in `app_call_steps.zig` clears it. This module
//! holds what the Action domain calls (the row's writes, the claim handle's format), so it imports
//! no Action module; the Host's steps over app calls are `app_call_steps.zig`.

const std = @import("std");
const rsql = @import("../rsql.zig");

pub const handle_bytes = 32;

/// A range of claim handles, `low` inclusive and `high` exclusive.
pub const Range = struct { low: [handle_bytes]u8, high: [handle_bytes]u8 };

/// A Host instance's claimant number: the first four bytes of its instance id.
fn instanceNumber(instance: [16]u8) u32 {
    return std.mem.readInt(u32, instance[0..4], .big);
}

/// The claimant line a handle names, from its second 8 hex digits.
fn lineOf(handle: []const u8) ?u32 {
    if (handle.len != handle_bytes) return null;
    return std.fmt.parseInt(u32, handle[8..16], 16) catch null;
}

/// Whether a claimant line of this Host is still open; the Host owns the answer.
pub const OpenLine = struct {
    context: *const anyopaque,
    contains: *const fn (context: *const anyopaque, line: u64) bool,

    /// Whether the claim behind `handle` is still held: its line is open, or the handle names no line.
    pub fn holds(self: OpenLine, handle: []const u8) bool {
        const line = lineOf(handle) orelse return true;
        return self.contains(self.context, line);
    }
};

/// Who holds a claimed call. Its handle is the attempt's `sender_handle`: 8 hex digits of the Host
/// instance, 8 of the claimant line, then 16 of the claim. So the settle guard checks a claimant like
/// any attempt's sender, and a line's or an instance's claims are one prefix range of the handle index.
pub const Claimant = struct {
    /// The Host instance id; its first four bytes name it in handles.
    instance: [16]u8,
    line: u32,

    pub fn handle(self: Claimant, claim: u64) [handle_bytes]u8 {
        var out: [handle_bytes]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>8}{x:0>8}{x:0>16}", .{ instanceNumber(self.instance), self.line, claim }) catch unreachable;
        return out;
    }

    /// Every claim any line of the Host instance with this id made.
    pub fn instanceRange(instance: [16]u8) Range {
        var prefix: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&prefix, "{x:0>8}", .{instanceNumber(instance)}) catch unreachable;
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

/// What the model reads when the line that claimed a call closed before the app answered.
pub const cut_off_text = "The app's connection closed while it held this call. The app may have run it; it was not automatically repeated.";

/// What the model reads when a replay-safe call lost its claimant once more after its last restart.
pub const restart_limit_text = "The app lost this call after every restart its tool allows, so it was not run again.";

/// What a claimed call becomes once its claimant is gone (its line closed, or its Host restarted).
/// An unsafe call ends `indeterminate`, since the app may have run it. A replay-safe one is offered
/// again under the same call id while it has restarts left, and then fails with `restart_limit_text`.
pub const CutOff = enum { indeterminate, offer_again, restart_limit };

/// Decides what a claimed call whose claimant is gone becomes, from its row's `restarts_left` (null
/// for an unsafe call). A call offered again spends one restart here, and its wait starts over.
pub fn cutOff(a: anytype, action_id: u64, session: rsql.SessionHead, restarts_left: ?u64) CutOff {
    const cut = decide(restarts_left);
    if (cut == .offer_again) {
        a.write(restart, .{ .action_id = action_id, .session = session });
        noteWaits(a);
    }
    return cut;
}

fn decide(restarts_left: ?u64) CutOff {
    const left = restarts_left orelse return .indeterminate;
    return if (left > 0) .offer_again else .restart_limit;
}

test "a cut-off call is offered again only while it is safe and has restarts left" {
    try std.testing.expectEqual(CutOff.indeterminate, decide(null));
    try std.testing.expectEqual(CutOff.offer_again, decide(1));
    try std.testing.expectEqual(CutOff.offer_again, decide(16));
    try std.testing.expectEqual(CutOff.restart_limit, decide(0));
}

/// The frozen offer's app record for the call: `tool` in each subquery. Tied to the Action's own Session.
const offered_app = " FROM model_call operation JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
    "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
    "WHERE operation.operation_id=?2 AND operation.session_ref=action_operation.session_ref AND tool.name=?3 AND tool.owner='app')";

const insert = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_wait_ms=(SELECT tool.wait_ms" ++ offered_app ++
        ",app_wait_until=CASE WHEN ?4 THEN @now*1000+(SELECT tool.wait_ms" ++ offered_app ++ " END" ++
        ",app_restarts_left=(SELECT CASE WHEN tool.replay='safe' THEN tool.restart_limit END" ++ offered_app ++
        " WHERE action_id=?1 AND session_ref=@session(?5) AND app_wait_ms IS NULL AND EXISTS(SELECT 1" ++ offered_app,
    .Args = struct { action_id: u64, operation_id: u64, name: []const u8, ready: bool, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Marks the Action an app call, in the transaction that writes the Action. The wait limit is the
/// frozen offer's record's, so a later declaration never changes a call already made.
pub fn record(a: anytype, action_id: u64, session: rsql.SessionHead, operation_id: u64, name: []const u8, ready: bool) void {
    a.write(insert, .{ .action_id = action_id, .operation_id = operation_id, .name = name, .ready = ready, .session = session });
    if (ready) noteWaits(a);
}

/// Tells the Host's deadline reader that this transaction changed a wait. A transaction that rolls
/// back only costs the Host one more read.
fn noteWaits(a: anytype) void {
    const T = @typeInfo(@TypeOf(a)).pointer.child;
    if (comptime @hasDecl(T, "noteAppCallWaits")) a.noteAppCallWaits() else a.store.noteAppCallWaits();
}

const start_wait = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_wait_until=@now*1000+app_wait_ms WHERE action_id=?1 AND session_ref=@session(?2) AND app_wait_ms IS NOT NULL AND app_wait_until IS NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .at_most = 1 },
});

/// An allowed Action starts its wait now when it is an app call; any other Action has no row.
pub fn allowed(a: anytype, action_id: u64, session: rsql.SessionHead) void {
    a.write(start_wait, .{ .action_id = action_id, .session = session });
    noteWaits(a);
}

const end_wait = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_wait_until=NULL WHERE action_id=?1 AND session_ref=@session(?2) AND app_wait_until IS NOT NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// The call's wait is over: it expired, or its Action resolved first.
pub fn endWait(a: anytype, action_id: u64, session: rsql.SessionHead) void {
    a.write(end_wait, .{ .action_id = action_id, .session = session });
    noteWaits(a);
}

const restart = rsql.Write(.{
    .sql = "UPDATE action_operation SET app_restarts_left=app_restarts_left-1,app_wait_until=@now*1000+app_wait_ms WHERE action_id=?1 AND session_ref=@session(?2) AND app_restarts_left>0",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

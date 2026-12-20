const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const action_receipt = @import("../../action_receipt.zig");
const tool_defs = @import("../../tool_record.zig");
const limits = @import("../../mcp_task_limits.zig");
const attempt = @import("../../attempt.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const action_control = @import("action_control.zig");
const content = @import("content.zig");
const change_ring = @import("../../change_ring.zig");

pub const max_task_id_bytes = limits.max_task_id_bytes;
pub const max_server_page = 32;

pub const Handle = struct {
    server: []const u8,
    task_id: []const u8,
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
};

const attempted_sql = std.fmt.comptimePrint("action.attempt_ordinal={d}", .{attempt.action_attempt_ordinal});

const hand_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",operation.turn_id,action.background_position IS NOT NULL AS background," ++
        rules.render(action.actionStopped("action", "operation")) ++ " AS stopped " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action.session_ref=?3 AND " ++ attempted_sql ++ " AND action.resolution_code IS NULL " ++
        "AND action.task_handed_at IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64, session: []const u8 },
    .Row = struct { session: rsql.SessionHead, turn_id: rsql.Positive, background: bool, stopped: bool },
    .cardinality = .optional,
});

const insert = rsql.Write(.{
    .sql = "UPDATE action_operation SET task_server=?2,task_id=?3,task_ttl_ms=?4,task_poll_interval_ms=?5,task_handed_at=@now " ++
        "WHERE action_id=?1 AND session_ref=@session(?6) AND task_handed_at IS NULL",
    .Args = struct { action_id: u64, server: []const u8, task_id: []const u8, ttl_ms: ?u64, poll_interval_ms: ?u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleActionAttemptBinding } },
});

pub fn validHandle(handle: Handle) bool {
    return handle.server.len != 0 and handle.server.len <= tool_defs.max_server_bytes and handle.task_id.len != 0 and handle.task_id.len <= max_task_id_bytes;
}

pub const HandToServer = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const HandToServer) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: action.ActionAttemptBinding, handle: Handle };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{SupersededByControl};
    pub const Guards = Ordinary || error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    facts: hand_facts.Result = undefined,
    receipt: content.Import = undefined,
    receipt_bytes: action_receipt.Bytes = undefined,
    text: []const u8 = &.{},

    pub fn step(t: *HandToServer, r: *transition.Round(HandToServer), ran: ?rounds.At) !transition.Next(HandToServer) {
        const binding = t.input.binding;
        if (ran == null) {
            r.read(hand_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = &t.input.binding.session }, &t.facts);
            t.text = action_receipt.format(binding.action_id, &t.receipt_bytes);
            t.receipt = .ofBytes(t.text, false);
            content.lookup(r, &t.receipt);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.StaleActionAttemptBinding;
        if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
        if (found.stopped) return error.SupersededByControl;
        const handle = t.input.handle;
        r.write(insert, .{ .action_id = binding.action_id, .server = handle.server, .task_id = handle.task_id, .ttl_ms = handle.ttl_ms, .poll_interval_ms = handle.poll_interval_ms, .session = found.session });
        if (!found.background) _ = try action_control.background(r, .{ .action_id = binding.action_id, .operation_id = binding.parent_operation_id, .turn_id = binding.turn_id, .session = found.session }, &t.receipt, t.text);
        return .commit;
    }

    pub fn committed(_: *const HandToServer) void {}
};

pub const Open = struct {
    binding: action.ActionAttemptBinding,
    server: Bounded(tool_defs.max_server_bytes),
    task_id: Bounded(max_task_id_bytes),
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
    handed_at: u64,
};

const open_tasks = rsql.Read(.{
    .sql = "SELECT @bytes(action.session_ref) AS session_ref,action.action_id,action.parent_operation_id,operation.turn_id,action.task_server AS server,action.task_id,action.task_ttl_ms AS ttl_ms," ++
        "action.task_poll_interval_ms AS poll_interval_ms,action.task_handed_at AS handed_at " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id>?1 AND action.task_handed_at IS NOT NULL AND action.resolution_code IS NULL AND " ++ attempted_sql ++ " ORDER BY action.action_id",
    .Args = struct { after: u64 },
    .Row = struct {
        session_ref: change_ring.Id,
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        server: Bounded(tool_defs.max_server_bytes),
        task_id: Bounded(max_task_id_bytes),
        ttl_ms: ?u64,
        poll_interval_ms: ?u64,
        handed_at: rsql.Positive,
    },
    .cardinality = .each,
});

const Page = struct {
    out: []Open,
    count: usize = 0,

    pub fn visit(page: *Page, row: *const open_tasks.Row) bool {
        page.out[page.count] = .{
            .binding = .{ .session = row.session_ref, .turn_id = row.turn_id.get(), .parent_operation_id = row.parent_operation_id.get(), .action_id = row.action_id.get() },
            .server = row.server,
            .task_id = row.task_id,
            .ttl_ms = row.ttl_ms,
            .poll_interval_ms = row.poll_interval_ms,
            .handed_at = row.handed_at.get(),
        };
        page.count += 1;
        return page.count < page.out.len;
    }
};

pub fn readOpen(a: anytype, after: u64, out: []Open) !usize {
    std.debug.assert(out.len > 0);
    var page: Page = .{ .out = out };
    a.readEach(open_tasks, .{ .after = after }, out.len, &page);
    try a.run();
    return page.count;
}

pub fn keepSmallest(out: []Open, kept: usize, row: Open) usize {
    std.debug.assert(out.len > 0 and kept <= out.len);
    var at = kept;
    if (at == out.len) {
        if (row.binding.action_id >= out[at - 1].binding.action_id) return kept;
        at -= 1;
    }
    while (at > 0 and out[at - 1].binding.action_id > row.binding.action_id) : (at -= 1) out[at] = out[at - 1];
    out[at] = row;
    return @min(kept + 1, out.len);
}

pub fn throughBound(sorted: []const Open, bound: u64) usize {
    var count: usize = 0;
    while (count < sorted.len and sorted[count].binding.action_id <= bound) count += 1;
    return count;
}

pub fn mergeLanePages(lanes: anytype, comptime read: anytype, after: u64, out: []Open, scratch: []Open) !usize {
    std.debug.assert(out.len > 0 and scratch.len >= out.len);
    const page = scratch[0..out.len];
    var cursor = after;
    var kept: usize = 0;
    while (true) {
        var bound: u64 = std.math.maxInt(u64);
        var any_full = false;
        for (lanes) |*lane| {
            const count = try read(lane, cursor, page);
            if (count == out.len) {
                any_full = true;
                bound = @min(bound, page[count - 1].binding.action_id);
            }
            for (page[0..count]) |row| {
                if (lane.homes(&row.binding.session)) kept = keepSmallest(out, kept, row);
            }
        }
        kept = throughBound(out[0..kept], bound);
        if (kept == out.len or !any_full) return kept;
        cursor = bound;
    }
}

const Entry = struct { action_id: u64, home: usize };

fn entry(action_id: u64, home: usize) Entry {
    return .{ .action_id = action_id, .home = home };
}

fn openOf(e: Entry) Open {
    var session: change_ring.Id = .{ 0, 0, 0, 0, 0, 0 };
    session[0] = @intCast(e.home);
    return .{
        .binding = .{ .session = session, .turn_id = 1, .parent_operation_id = 1, .action_id = e.action_id },
        .server = undefined,
        .task_id = undefined,
        .ttl_ms = null,
        .poll_interval_ms = null,
        .handed_at = 1,
    };
}

const ScriptedLane = struct {
    index: usize,
    rows: []const Entry,

    fn read(self: *const ScriptedLane, after: u64, page: []Open) !usize {
        var count: usize = 0;
        for (self.rows) |e| {
            if (e.action_id <= after) continue;
            if (count == page.len) break;
            page[count] = openOf(e);
            count += 1;
        }
        return count;
    }

    fn homes(self: *const ScriptedLane, session: *const change_ring.Id) bool {
        return @as(usize, session[0]) == self.index;
    }
};

fn expectMergeAll(lanes: []const []const Entry, want: []const u64, out_len: usize) !void {
    var out: [max_server_page]Open = undefined;
    var scratch: [max_server_page]Open = undefined;
    var got: [max_server_page * 4]u64 = undefined;
    var got_len: usize = 0;
    var scripted: [3]ScriptedLane = undefined;
    for (lanes, 0..) |rows, index| scripted[index] = .{ .index = index, .rows = rows };
    var after: u64 = 0;
    while (true) {
        const n = try mergeLanePages(scripted[0..lanes.len], ScriptedLane.read, after, out[0..out_len], scratch[0..out_len]);
        if (n == 0) break;
        for (out[0..n]) |row| {
            got[got_len] = row.binding.action_id;
            got_len += 1;
        }
        after = out[n - 1].binding.action_id;
    }
    try std.testing.expectEqualSlices(u64, want, got[0..got_len]);
}

const two_lanes_0 = [_]Entry{ entry(1, 0), entry(2, 1), entry(3, 0), entry(6, 0) };
const two_lanes_1 = [_]Entry{ entry(3, 0), entry(4, 1), entry(5, 1) };
const three_lanes_0 = [_]Entry{ entry(1, 0), entry(2, 1), entry(5, 2), entry(7, 0) };
const three_lanes_1 = [_]Entry{ entry(3, 1), entry(6, 2), entry(8, 1) };
const three_lanes_2 = [_]Entry{ entry(4, 2), entry(6, 2), entry(9, 2) };
const full_then_partial_0 = [_]Entry{ entry(1, 0), entry(2, 1), entry(4, 0) };
const full_then_partial_1 = [_]Entry{entry(5, 1)};
const min_bound_0 = [_]Entry{ entry(1, 0), entry(2, 1), entry(4, 0) };
const min_bound_1 = [_]Entry{ entry(5, 1), entry(7, 1) };
const alternating_0 = [_]Entry{ entry(1, 0), entry(3, 0), entry(5, 0), entry(7, 0) };
const alternating_1 = [_]Entry{ entry(2, 1), entry(4, 1), entry(6, 1), entry(8, 1) };
const no_rows = [_]Entry{};
const one_lane_1 = [_]Entry{ entry(1, 1), entry(2, 1), entry(3, 1) };
const all_stale_0 = [_]Entry{entry(1, 1)};
const all_stale_1 = [_]Entry{entry(2, 0)};

fn parityLane(comptime lane: usize) [60]Entry {
    var rows: [60]Entry = undefined;
    for (&rows, 0..) |*row, i| row.* = entry(2 * i + 2 - lane, lane);
    return rows;
}

fn parityWant() [120]u64 {
    var want: [120]u64 = undefined;
    for (&want, 0..) |*id, i| id.* = i + 1;
    return want;
}

const parity_0 = parityLane(0);
const parity_1 = parityLane(1);
const parity_want = parityWant();

const Case = struct { lanes: []const []const Entry, want: []const u64 };

const cases = [_]Case{
    .{ .lanes = &.{ &two_lanes_0, &two_lanes_1 }, .want = &.{ 1, 3, 4, 5, 6 } },
    .{ .lanes = &.{ &three_lanes_0, &three_lanes_1, &three_lanes_2 }, .want = &.{ 1, 3, 4, 6, 7, 8, 9 } },
    .{ .lanes = &.{ &full_then_partial_0, &full_then_partial_1 }, .want = &.{ 1, 4, 5 } },
    .{ .lanes = &.{ &min_bound_0, &min_bound_1 }, .want = &.{ 1, 4, 5, 7 } },
    .{ .lanes = &.{ &alternating_0, &alternating_1 }, .want = &.{ 1, 2, 3, 4, 5, 6, 7, 8 } },
    .{ .lanes = &.{ &no_rows, &no_rows }, .want = &.{} },
    .{ .lanes = &.{ &no_rows, &one_lane_1 }, .want = &.{ 1, 2, 3 } },
    .{ .lanes = &.{ &all_stale_0, &all_stale_1 }, .want = &.{} },
    .{ .lanes = &.{ &parity_0, &parity_1 }, .want = &parity_want },
};

test "mergeLanePages returns each home row once in ascending order" {
    for (cases) |case| {
        for ([_]usize{ 1, 2, max_server_page }) |out_len| {
            try expectMergeAll(case.lanes, case.want, out_len);
        }
    }
}

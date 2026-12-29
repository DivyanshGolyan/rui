const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const action_receipt = @import("../../action_receipt.zig");
const tool_defs = @import("../../tool_record.zig");
const limits = @import("../../mcp_task_limits.zig");
const attempt = @import("../../attempt.zig");
const stored_json = @import("../../stored_json.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const action = @import("action.zig");
const action_control = @import("action_control.zig");
const content = @import("content.zig");

pub const max_task_id_bytes = limits.max_task_id_bytes;
pub const max_server_page = 32;

const Stored = struct {
    v: u64,
    server: []const u8,
    id: []const u8,
    ttl_ms: ?u64 = null,
    poll_ms: ?u64 = null,
};

pub const max_stored_bytes = limits.max_stored_task_bytes;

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
    .sql = "UPDATE action_operation SET task=?2,task_handed_at=@now " ++
        "WHERE action_id=?1 AND session_ref=@session(?3) AND task_handed_at IS NULL",
    .Args = struct { action_id: u64, task: []const u8, session: rsql.SessionHead },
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
    pub const Result = u64;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{SupersededByControl};
    pub const Guards = Ordinary || error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    facts: hand_facts.Result = undefined,
    handed_at: u64 = undefined,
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
        const task = stored_json.encode(Stored{ .v = stored_json.version, .server = handle.server, .id = handle.task_id, .ttl_ms = handle.ttl_ms, .poll_ms = handle.poll_interval_ms }, try r.declarationArena().create([max_stored_bytes]u8));
        t.handed_at = try r.second();
        r.write(insert, .{ .action_id = binding.action_id, .task = task, .session = found.session });
        if (!found.background) _ = try action_control.background(r, .{ .action_id = binding.action_id, .operation_id = binding.parent_operation_id, .turn_id = binding.turn_id, .session = found.session }, &t.receipt, t.text);
        return .commit;
    }

    pub fn committed(t: *const HandToServer) Result {
        return t.handed_at;
    }
};

pub const Open = struct {
    binding: action.ActionAttemptBinding,
    server: Bounded(tool_defs.max_server_bytes),
    task_id: Bounded(max_task_id_bytes),
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
    handed_at: u64,
};

pub const open_tasks = rsql.Read(.{
    .sql = "SELECT @bytes(action.session_ref) AS session_ref,action.action_id,action.parent_operation_id,operation.turn_id,action.task," ++
        "action.task_handed_at AS handed_at " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session_state state ON state.session_ref=action.session_ref " ++
        "WHERE action.action_id>?1 AND action.task_handed_at IS NOT NULL AND action.resolution_code IS NULL AND " ++ attempted_sql ++ " ORDER BY action.action_id",
    .Args = struct { after: u64 },
    .Row = struct {
        session_ref: @import("../../change_ring.zig").Id,
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        task: Bounded(max_stored_bytes),
        handed_at: rsql.Positive,
    },
    .cardinality = .each,
});

const Page = struct {
    out: []Open,
    count: usize = 0,
    corrupt: bool = false,
    decoded: *open_tasks.Row,

    pub fn visit(page: *Page, row: *const open_tasks.Row) bool {
        page.out[page.count] = opened(row) catch {
            page.corrupt = true;
            return false;
        };
        page.count += 1;
        return page.count < page.out.len;
    }

    fn read(page: *const Page) error{CorruptStore}!usize {
        return if (page.corrupt) error.CorruptStore else page.count;
    }
};

fn opened(row: *const open_tasks.Row) error{CorruptStore}!Open {
    var scratch: stored_json.Scratch(max_stored_bytes) = undefined;
    const task = stored_json.decode(Stored, row.task.slice(), &scratch) orelse return error.CorruptStore;
    if (!validHandle(.{ .server = task.server, .task_id = task.id, .ttl_ms = task.ttl_ms, .poll_interval_ms = task.poll_ms })) return error.CorruptStore;
    var open: Open = .{
        .binding = .{ .session = row.session_ref, .turn_id = row.turn_id.get(), .parent_operation_id = row.parent_operation_id.get(), .action_id = row.action_id.get() },
        .server = .{},
        .task_id = .{},
        .ttl_ms = task.ttl_ms,
        .poll_interval_ms = task.poll_ms,
        .handed_at = row.handed_at.get(),
    };
    open.server.set(task.server) catch unreachable;
    open.task_id.set(task.id) catch unreachable;
    return open;
}

pub const OpenPage = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .tasks = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Result = usize;
    pub const Ordinary = store_core.Ordinary.none;
    after: u64,
    page: Page,
    pub fn owner(_: *const OpenPage) transition.Owner {
        return .host;
    }
    pub fn step(t: *OpenPage, r: *transition.Round(OpenPage), ran: ?rounds.At) !transition.Next(OpenPage) {
        if (ran != null) return .{ .done = try t.page.read() };
        r.readEach(open_tasks, .{ .after = t.after }, t.page.out.len, &t.page);
        return .{ .round = .tasks };
    }
};

pub fn readOpen(a: anytype, after: u64, out: []Open) !usize {
    std.debug.assert(out.len > 0);
    var decoded: open_tasks.Row = undefined;
    var page: Page = .{ .out = out, .decoded = &decoded };
    a.readEach(open_tasks, .{ .after = after }, out.len, &page);
    try a.run();
    return page.read();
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

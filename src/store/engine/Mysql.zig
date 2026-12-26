const DispatchWake = @import("../../DispatchWake.zig");
const std = @import("std");
const write_batch = @import("../write_batch.zig");
const timing = @import("../ticket_timing.zig");
const metrics = @import("mysql_metrics.zig");
const engine = @import("../engine.zig");
const Store = @import("../Store.zig");
const stderr = @import("../../stderr.zig");
const provider_route = @import("../../provider_route.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const rsql = @import("../rsql.zig");
const wire = @import("../wire/mysql_connection.zig");
const row_decoder = @import("../mysql_row.zig");
const heap_unfilled = @import("../../heap_unfilled.zig");
const literal = @import("../mysql_literal.zig");
const meter = @import("../work_meter.zig");
const prepared = @import("mysql_prepared.zig");
const content = @import("mysql_content.zig");
const mysql_open = @import("mysql_open.zig");
const pass_plan = @import("../pass_plan.zig");
const mysql_commit = @import("mysql_commit.zig");
const change_ring = @import("../../change_ring.zig");
const Mysql = @This();
const Failure = engine.Failure;
const allocator = std.heap.page_allocator;
const is_test = @import("builtin").is_test;
const track_groups = metrics.enabled or is_test;

pub const QueryShape = struct {
    controls: u64 = 0,
    prefix_only: u64 = 0,
    identity_passes: u64 = 0,
    content_queries: u64 = 0,
    reconnects: u64 = 0,
    replayed_prepares: u64 = 0,
};

state: *State,

pub const State = struct {
    connection: wire.Connection,
    ticket_probe: if (metrics.enabled) timing.Probe else void = if (metrics.enabled) .{} else {},
    counters: if (metrics.enabled) *metrics.Counters else void = undefined,
    group: if (track_groups) metrics.Group else void = if (track_groups) .{} else {},
    testing_metrics: if (is_test) metrics.Counters else void = if (is_test) .{} else {},
    testing_shape: if (is_test) QueryShape else void = if (is_test) .{} else {},
    served: *const provider_route.Served = &unserved,
    pauses: *const @import("../../connection_pause.zig").Pauses = &@import("../../connection_pause.zig").none,
    epoch: u64 = 0,
    issued: ?*const engine.Marks = null,
    independent: ?*Store.RecoveryGate = null,
    lane: Lane = 0,
    lanes: u8 = 1,
    commit_seq: u64 = 0,
    changes: i64 = 0,
    failure: ?Failure = null,
    tail: mysql_commit.Tail = .whole,
    pass_failure: ?Failure = null,
    last_error: ServerErrorText = .{},
    kinds: []row_decoder.Kind = &.{},
    column_count: usize = 0,
    statement_done: bool = false,
    long_query: bool = false,
    begin: Begin = .none,
    joined: Joined = .none,
    prefix_results: u8 = 0,
    committing: bool = false,
    commit_stood: bool = false,
    pass_settled: bool = false,
    commit_result: u8 = 0,
    inline_commit: enum { none, buffered, sent } = .none,
    commit_out: bool = false,
    sink: content.SinkState = .{},
    doublewrite: Bounded(32) = .{},
    store_id: [32]u8 = undefined,
    testing_database: if (is_test) [40]u8 else void = if (is_test) @splat(0) else {},
    testing_oracle: if (is_test) ?Store.TestingOracle else void = if (is_test) null else {},
    fence_result: u8 = 0,
    login: ?Login = null,
    target: ?wire.Connection.Login = null,
    recovery: ?Recovery = null,
    recent: Attempts = @splat(null),
    sending: ?struct { deadline: u64, interest: wire.Connection.Progress = .writable } = null,
    connection_id: u64 = 0,
    generation: u64 = 0,
    entries_bound: u8 = 0,
    entries_ended: u8 = 0,
    tail_entry: u8 = 0,
    prepares_building: prepared.Buffered = .{},
    prepares_reading: prepared.Buffered = .{},
    prepare_due: bool = false,
    io: std.Io = undefined,
    armed: bool = false,
    rerunnable: bool = false,
    replaced: bool = false,
    // MySQL: a transaction holds the undo log and row locks of everything it wrote until COMMIT.
    group_bytes: u64 = 0,
    testing_elapsed_ns: if (is_test) u64 else void = if (is_test) 0 else {},
    testing_drop_armed: if (is_test) bool else void = if (is_test) false else {},
    testing_dropped: if (is_test) bool else void = if (is_test) false else {},
    testing_pause_reload: if (is_test) bool else void = if (is_test) false else {},
    testing_hold_recovery: if (is_test) bool else void = if (is_test) false else {},
    testing_drop: if (is_test) enum { none, before_commit, after_commit, after_commit_answer, next_pass } else void = if (is_test) .none else {},

    fn endTransaction(s: *State) void {
        s.begin = .none;
        s.joined = s.joined.after(.ended);
        s.group_bytes = 0;
    }

    fn countGroupBytes(s: *State, n: usize) void {
        if (s.begin != .none) s.group_bytes +|= n;
    }
};

const Begin = enum { none, pending, buffered, sent };

const Joined = enum {
    none,
    joined,
    buffered,
    sent,

    const Event = enum { join, leave, ended, write_buffered, write_sent, batch_sent, batch_discarded };

    fn after(j: Joined, event: Event) Joined {
        return switch (event) {
            .join => .joined,
            .leave, .ended => .none,
            .write_buffered => if (j == .joined) .buffered else j,
            .write_sent => if (j == .none) .none else .sent,
            .batch_sent => if (j == .buffered) .sent else j,
            .batch_discarded => if (j == .buffered) .joined else j,
        };
    }
};
const unserved: provider_route.Served = .{};

const Login = struct {
    address: enum { unix_socket, tcp_tls, tcp_encrypted_only, tcp },
    host: Bounded(253) = .{ .len = 0 },
    port: u16 = 0,
    user: Bounded(wire.mysql.max_user_bytes) = .{ .len = 0 },
    password: Bounded(wire.mysql.max_password_bytes) = .{ .len = 0 },
    database: Bounded(64) = .{ .len = 0 },
    deadline_ms: u32,

    fn of(given: wire.Options) ?Login {
        var login: Login = .{ .address = undefined, .deadline_ms = given.deadline_ms };
        switch (given.address) {
            .unix_socket => |path| {
                login.address = .unix_socket;
                login.host.set(path) catch return null;
            },
            .tcp_tls => |t| {
                login.address = if (t.trust == .encrypted_only) .tcp_encrypted_only else .tcp_tls;
                login.host.set(t.host) catch return null;
                login.port = t.port;
            },
            .tcp => |t| {
                login.address = .tcp;
                login.host.set(t.host) catch return null;
                login.port = t.port;
            },
        }
        login.user.set(given.user) catch return null;
        login.password.set(given.password) catch return null;
        login.database.set(given.database) catch return null;
        return login;
    }

    fn options(self: *const Login) wire.Options {
        return .{
            .address = switch (self.address) {
                .unix_socket => .{ .unix_socket = self.host.slice() },
                .tcp_tls, .tcp_encrypted_only => .{ .tcp_tls = .{
                    .host = self.host.slice(),
                    .port = self.port,
                    .trust = if (self.address == .tcp_encrypted_only) .encrypted_only else .system,
                } },
                .tcp => .{ .tcp = .{ .host = self.host.slice(), .port = self.port } },
            },
            .user = self.user.slice(),
            .password = self.password.slice(),
            .database = self.database.slice(),
            .deadline_ms = self.deadline_ms,
        };
    }
};

pub const reconnect_attempts = 3;
const Attempts = [reconnect_attempts]?u64;
const window_ns = 60 * std.time.ns_per_s;

fn nextAttempt(recent: Attempts, now: u64) ?Attempts {
    if (recent[0]) |oldest| if (now -| oldest < window_ns) return null;
    return recent[1..].* ++ [1]?u64{now};
}

test "lane recovery limits starts in a rolling minute" {
    var recent: Attempts = @splat(null);
    for ([_]struct { u64, bool }{
        .{ 0, true },              .{ 1, true },             .{ 1, true },             .{ window_ns - 1, false },
        .{ window_ns, true },      .{ window_ns, false },    .{ window_ns + 1, true }, .{ window_ns + 1, true },
        .{ window_ns + 1, false }, .{ 3 * window_ns, true },
    }) |case| {
        const decision = nextAttempt(recent, case[0]);
        try std.testing.expectEqual(case[1], decision != null);
        if (decision) |times| recent = times;
    }
}

pub const ContentSink = content.ContentSink;
pub const insert_chunk = rsql.Write(.{
    .sql = "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(?1,?2,?3)",
    .Args = struct { content_id: u64, chunk_index: u64, bytes: rsql.Bytes },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const insert_head = rsql.Write(.{
    .sql = "INSERT INTO content(content_id,digest,byte_length,private,form,slot,head) VALUES(?1,?2,?3,?4,?5,?6,?7)",
    .Args = struct { content_id: u64, digest: [32]u8, length: u64, private: bool, form: u8, slot: u8, head: rsql.Bytes },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const OpenLane = struct { index: u8 = 0, count: u8 = 1, primary: ?*const State = null };

pub fn open(io: std.Io, options: wire.Options, selector: []const u8, store_options: Store.OpenOptions) !Mysql {
    return openLane(io, options, selector, store_options, .{});
}

pub fn openLane(io: std.Io, options: wire.Options, selector: []const u8, store_options: Store.OpenOptions, spec: OpenLane) !Mysql {
    const state = try createState(Login.of(options), io);
    errdefer destroyState(state);
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(state));
    state.lane = spec.index;
    state.lanes = spec.count;
    var refusal_buffer: [1024]u8 = undefined;
    var refusal = std.Io.Writer.fixed(&refusal_buffer);
    if (@import("builtin").is_test) {
        if (options.database.len >= state.testing_database.len) return error.MysqlConfigTooLong;
        @memcpy(state.testing_database[0..options.database.len], options.database);
        state.testing_oracle = store_options.testing_oracle;
    }
    var connect = options;
    if (metrics.enabled) {
        const counters = try metrics.Counters.create(io, spec.index, spec.count);
        state.counters = counters;
        connect.meter = .{ .round_trips = &counters.round_trips, .sql_bytes = &counters.sql_bytes, .query_ns = &counters.query_ns, .wait_ns = &counters.wait_ns, .io = io };
    }
    errdefer if (metrics.enabled) state.counters.destroy();
    errdefer if (is_test and refusal.end > 0) std.debug.print("MySQL refused a test Store: {s}\n", .{refusal.buffered()});
    if (state.login != null) {
        state.target = try state.connection.openRetained(connect, state.login.?.options(), &refusal);
    } else try state.connection.open(connect, &refusal);
    errdefer if (state.target) |target| target.deinit();
    state.generation = prepared.newGeneration();
    const opened = if (spec.primary) |primary|
        try mysql_open.join(&state.connection, options.database, spec.index, &primary.store_id, primary.epoch)
    else
        try mysql_open.open(&state.connection, io, .{ .database = options.database, .found_schema_version = store_options.found_schema_version, .count = spec.count }, selector);
    state.doublewrite = opened.doublewrite;
    state.store_id = opened.store_id;
    state.epoch = opened.epoch;
    state.commit_seq = opened.commit_seq;
    state.connection_id = opened.connection_id;
    return .{ .state = state };
}

fn createState(login: ?Login, io: std.Io) error{OutOfMemory}!*State {
    const state = try heap_unfilled.createUnfilled(allocator, State);
    heap_unfilled.initUnfilled(state, .{ .login = login, .io = io }, &.{"connection"});
    return state;
}

fn destroyState(state: *State) void {
    allocator.rawFree(std.mem.asBytes(state), .of(State), @returnAddress());
}

fn touchOracle(self: *const Mysql) Store.TestingOracle {
    if (!is_test) @compileError("test-only touch oracle");
    return self.state.testing_oracle orelse @panic("touch oracle not installed");
}

fn testingDatabase(self: *const Mysql) []const u8 {
    return std.mem.sliceTo(&self.state.testing_database, 0);
}

fn drainClear(source: *wire.Connection) void {
    var failed = false;
    while (!source.isReady()) switch (source.next() catch @panic("touch oracle clear failed")) {
        .err => |err| {
            std.debug.print("MySQL fixture error {d}: {s}\n", .{ err.code, err.message });
            failed = true;
        },
        else => {},
    };
    if (failed) @panic("touch oracle clear failed");
}

pub fn loopPlanner(self: *const Mysql, now: i64) @import("../loop_plans.zig").Planner {
    return .{ .mysql = .{ .bound = .{ .now = now, .served = self.state.served, .pauses = self.state.pauses }, .plan = self.touchOracle().plan } };
}

pub fn clearTouchOracleForTesting(self: *Mysql) void {
    const oracle = self.touchOracle();
    oracle.lock();
    defer oracle.unlock();
    const root = oracle.connection() catch @panic("touch oracle connection failed");
    var buffer: [128]u8 = undefined;
    const sql = std.fmt.bufPrint(&buffer, "DELETE FROM {s}_oracle.touched_oracle", .{self.testingDatabase()}) catch unreachable;
    root.query(sql) catch @panic("touch oracle clear failed");
    drainClear(root);
}

const no_ring: change_ring.Ring = .{};

pub fn untouchedForTesting(self: *Mysql, touched: *const change_ring.Touched) ?change_ring.Id {
    const oracle = self.touchOracle();
    oracle.lock();
    defer oracle.unlock();
    const root = oracle.connection() catch @panic("touch oracle connection failed");
    var buffer: [160]u8 = undefined;
    const sql = std.fmt.bufPrint(&buffer, "SELECT DISTINCT session_ref FROM {s}_oracle.touched_oracle WHERE session_ref IS NOT NULL", .{self.testingDatabase()}) catch unreachable;
    root.query(sql) catch @panic("touch oracle query failed");
    const Row = struct { session: Bounded(6) };
    var columns: row_decoder.Columns(Row) = undefined;
    var missing: ?change_ring.Id = null;
    while (!root.isReady()) switch (root.next() catch @panic("touch oracle read failed")) {
        .columns => |n| columns = row_decoder.readColumns(Row, root, n) catch @panic("touch oracle columns failed"),
        .row => {
            var row: Row = undefined;
            row_decoder.decodeRow(Row, &columns, root, &row) catch @panic("touch oracle row failed");
            if (row.session.len != change_ring.id_bytes or !no_ring.mayHave(row.session.bytes[0..change_ring.id_bytes], 0, 0, .change, touched, 0)) {
                var id: change_ring.Id = @splat('?');
                @memcpy(id[0..row.session.len], row.session.slice());
                missing = id;
            }
        },
        .err => @panic("touch oracle refused"),
        else => {},
    };
    return missing;
}

pub fn close(self: *Mysql) error{StoreCloseFailed}!void {
    self.state.sink.close();
    const failed = self.state.failure != null;
    mysql_open.closeOwned(&self.state.connection);
    if (metrics.enabled) self.state.counters.destroy();
    allocator.free(self.state.kinds);
    if (self.state.target) |target| target.deinit();
    std.crypto.secureZero(u8, std.mem.asBytes(&self.state.login));
    destroyState(self.state);
    if (failed) return error.StoreCloseFailed;
}

const fences = pass_plan.fences;

pub fn check(self: *Mysql) Failure!void {
    if (self.state.failure) |err| {
        if (!fences(err)) self.state.failure = null;
        return err;
    }
}

fn lost(self: *Mysql) Failure {
    const s = self.state;
    const phase: mysql_commit.Commit = if (s.commit_stood) .stood else if (s.committing) .sent else .open;
    const decided = mysql_commit.lost(phase, s.armed);
    const err: Failure = switch (decided.failure) {
        .connection_lost => error.StoreConnectionLost,
        .commit_outcome_unknown => error.CommitOutcomeUnknown,
        .after_commit => blk: {
            s.tail = s.tail.on(.lost_after_answer, s.lanes);
            break :blk error.FailedAfterCommit;
        },
    };
    if (s.independent) |gate| if (s.recovery == null) {
        gate.block(s.io, s.lane);
        self.beginRecovery(switch (phase) {
            .open => .open,
            .sent => .sent,
            .stood => .stood,
        });
    };
    self.state.failure = err;
    self.state.rerunnable = decided.rerunnable;
    return err;
}

fn commitFailure(err: Failure) mysql_commit.Failure {
    return switch (err) {
        error.StoreConnectionLost => .connection_lost,
        error.CommitOutcomeUnknown => .commit_outcome_unknown,
        error.OwnershipLost => .ownership_lost,
        error.GroupRolledBack => .group_rolled_back,
        else => .other,
    };
}

fn commitFacts(s: *const State) mysql_commit.Facts {
    return .{
        .armed = s.armed,
        .rerunnable = s.rerunnable,
        .login = s.login != null,
        .failure = if (s.failure) |err| commitFailure(err) else null,
    };
}

pub const ServerErrorText = struct {
    code: u16 = 0,
    sql_state: [5]u8 = @splat('0'),
    bytes: [240]u8 = undefined,
    len: u8 = 0,

    pub fn printRollbackFailure(self: ServerErrorText, err: anyerror) void {
        stderr.print("rui: Store rollback failed: {s}{f}\n", .{ @errorName(err), self });
    }

    pub fn behind(self: ServerErrorText, err: anyerror) ServerErrorText {
        return if (err == error.ValueRefused) self else .{};
    }

    fn keep(self: *ServerErrorText, err: wire.mysql.ServerError) void {
        const kept = err.message[0..@min(err.message.len, self.bytes.len)];
        @memcpy(self.bytes[0..kept.len], kept);
        self.code = err.code;
        self.sql_state = err.sql_state;
        self.len = @intCast(kept.len);
    }

    pub fn format(self: ServerErrorText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.code == 0) return;
        try w.print(" (last MySQL error {d} {s}: {s})", .{ self.code, &self.sql_state, self.bytes[0..self.len] });
    }
};

pub fn lastError(self: *const Mysql) ServerErrorText {
    return self.state.last_error;
}

pub fn next(self: *Mysql) Failure!wire.mysql.Event {
    return self.state.connection.next() catch return self.lost();
}

fn serverError(self: *Mysql, err: wire.mysql.ServerError) Failure {
    self.state.last_error.keep(err);
    self.state.generation = prepared.newGeneration();
    const code = err.code;
    if (self.state.inline_commit != .none) {
        self.state.inline_commit = .none;
        self.state.committing = false;
    }
    if (code == 1213 or code == 1305) self.state.endTransaction();
    return switch (code) {
        1114, 1021 => error.CanonicalStorageFull,
        else => if (refusesValue(code)) error.ValueRefused else error.StatementFailed,
    };
}

fn refusesValue(code: u16) bool {
    return switch (code) {
        1048, 1062, 1242, 1264, 1365, 1406, 1451, 1452, 1690, 3140, 3141, 3143, 3156, 3157, 3819 => true,
        else => false,
    };
}

test "only a refused value's error code is told apart from an engine failure" {
    for ([_]u16{ 1048, 1062, 1242, 1264, 1365, 1406, 1451, 1452, 1690, 3140, 3141, 3143, 3156, 3157, 3819 }) |code| {
        try std.testing.expect(refusesValue(code));
    }
    for ([_]u16{ 1021, 1030, 1037, 1041, 1064, 1114, 1205, 1213, 1305, 2006, 2013 }) |code| {
        try std.testing.expect(!refusesValue(code));
    }
}

pub fn contentObserver(self: *Mysql) content.Observer {
    return .{ .context = self.state, .server_error = observeServerError, .content_query = observeContentQuery };
}

fn observeServerError(context: *anyopaque, err: wire.mysql.ServerError) void {
    var mysql: Mysql = .{ .state = @ptrCast(@alignCast(context)) };
    const mapped = mysql.serverError(err);
    _ = @errorName(mapped);
}

fn observeContentQuery(context: *anyopaque) void {
    if (is_test) {
        const state: *State = @ptrCast(@alignCast(context));
        state.testing_shape.content_queries += 1;
    }
}

pub fn noteIdentityPass(self: *Mysql) void {
    if (is_test) self.state.testing_shape.identity_passes += 1;
}

pub fn fits(self: *Mysql, comptime S: type, args: *const S.Args, now: i64, may_stream: bool) Failure!bool {
    try self.check();
    const bound: literal.Bound = .{ .now = now, .served = self.state.served, .pauses = self.state.pauses };
    const n = try literal.length(S.mysql, S.Args, args, bound);
    if (self.state.long_query) return false;
    const room = self.state.connection.batchRoom() -| probeBytes() -| if (self.state.begin == .pending) begin_sql.len else 0;
    if (comptime prepared.eligible(S)) {
        const s = self.state;
        const preparing = prepared.For(S).preparing(s.lane, s.generation, &s.prepares_building);
        if (!(preparing and cannotPrepare(s)) and try prepared.length(S, args, bound, &s.connection, preparing) <= room) return true;
    }
    return (may_stream and self.state.connection.batchLen() == 0) or n + 1 <= room;
}

pub const Lane = mysql_open.Lane;

pub const fence_bytes = blk: {
    var n = fence_head.len + fence_epoch.len + fence_tail.len + " WHERE lane=;".len + 3 * 20 + fence_guard.len;
    for (engine.issued_identities) |issued| n += ",=GREATEST(,)".len + 2 * issued.mark().len + 20;
    break :blk n;
};

// MySQL: FOR SHARE locks never wait for each other, but an UPDATE of the locked row waits for them.
const fence_head = "UPDATE store_lane SET commit_seq=IF(commit_seq=";
const fence_epoch = " AND (SELECT epoch FROM store WHERE slot=1 FOR SHARE)=";
const fence_tail = ",commit_seq+1,NULL)";

// MySQL: under STRICT_ALL_TABLES a NULL into a NOT NULL column fails the UPDATE with error 1048, and the
// server runs nothing after it in the message.
const fence_refused: u16 = 1048;
// MySQL: an UPDATE that matches no row is no error. ROW_COUNT() is the previous statement's count, JSON_EXTRACT
// of an empty document is error 3141, and the server runs nothing after an error in the message.
const fence_guard = "DO JSON_EXTRACT(IF(ROW_COUNT()=1,'1',''),'$');";
const guard_refused: u16 = 3141;

fn stepFenceGuard(self: *Mysql) Failure!void {
    _ = try self.stepRowGuard();
}

// MySQL: an error stops the rest of the message, COMMIT included, and leaves the transaction open.
pub fn guardRows(self: *Mysql, comptime relation: []const u8, rows: u64) bool {
    const s = self.state;
    if (s.failure != null or s.long_query) return false;
    var text: [64]u8 = undefined;
    const guard = std.fmt.bufPrint(&text, "DO JSON_EXTRACT(IF(ROW_COUNT()" ++ relation ++ "{d},'1',''),'$');", .{rows}) catch unreachable;
    if (guard.len + 1 > s.connection.batchRoom()) return false;
    const w = s.connection.batch();
    const probe = statusProbe();
    w.end -= probe.len;
    w.writeAll(guard) catch return false;
    w.writeAll(probe) catch return false;
    return true;
}

pub fn stepRowGuard(self: *Mysql) Failure!bool {
    switch (try self.next()) {
        .ok => return true,
        .err => |err| {
            const failed = self.serverError(err);
            if (err.code != guard_refused) return failed;
            return false;
        },
        else => return error.CorruptStore,
    }
}

fn writeSave(s: *State) !void {
    const w = s.connection.batch();
    try w.print(fence_head ++ "{d}" ++ fence_epoch ++ "{d}" ++ fence_tail, .{ s.commit_seq, s.epoch });
    if (s.issued) |counters| inline for (engine.issued_identities, counters) |issued, *counter| {
        const value = if (s.independent != null) @atomicLoad(u64, counter, .monotonic) else counter.*;
        try w.print("," ++ issued.mark() ++ "=GREATEST(" ++ issued.mark() ++ ",{d})", .{value - 1});
    };
    try w.print(" WHERE lane={d};" ++ fence_guard, .{s.lane});
    try s.connection.writeCommit();
}

pub fn trackIssued(self: *Mysql, counters: *const engine.Marks) void {
    self.state.issued = counters;
}

fn fenceResult(stepped: Failure!u64, code: u16) Failure!u64 {
    return stepped catch |err| if (engine.statementRefused(err) and code == fence_refused) error.OwnershipLost else err;
}

fn stepFence(self: *Mysql) Failure!void {
    const updated = self.stepWrite();
    const changed = fenceResult(updated, self.state.last_error.code) catch |err| return self.keepFailure(err);
    self.stepFenceGuard() catch |err| return self.keepFailure(err);
    if (changed != 1) return self.keepFailure(error.OwnershipLost);
}

fn keepFailure(self: *Mysql, err: Failure) Failure {
    if (err == error.OwnershipLost) self.state.failure = err;
    return if (err == error.ValueRefused) error.StatementFailed else err;
}

pub fn boundWrite(self: *Mysql, comptime S: type, rows: u64) void {
    if (comptime track_groups) self.state.group.bind(S.text, rows);
}

fn statusProbe() []const u8 {
    return if (is_test and meter.mysql()) "SHOW SESSION STATUS LIKE 'Handler_read%';" else "";
}

fn probeBytes() usize {
    return 2 * statusProbe().len;
}

pub fn bind(self: *Mysql, comptime S: type, args: *const S.Args, now: i64) Failure!void {
    try self.check();
    if (comptime S.kind == .read) {
        const n = comptime row_decoder.columnCount(S.Row);
        if (n > self.state.kinds.len) {
            const kinds = allocator.alloc(row_decoder.Kind, n) catch return error.OutOfMemory;
            allocator.free(self.state.kinds);
            self.state.kinds = kinds;
        }
    }
    try self.appendControls();
    const bound: literal.Bound = .{ .now = now, .served = self.state.served, .pauses = self.state.pauses };
    const s = self.state;
    const entry = s.entries_bound;
    const probe = statusProbe();
    if (comptime prepared.eligible(S)) {
        const preparing = prepared.For(S).preparing(s.lane, s.generation, &s.prepares_building);
        if (!(preparing and cannotPrepare(s)) and
            try prepared.length(S, args, bound, &s.connection, preparing) <= s.connection.batchRoom() -| probeBytes())
        {
            s.connection.batch().writeAll(probe) catch return error.BindFailed;
            prepared.write(S, args, bound, &s.connection, preparing, &s.prepares_building, entry) catch return error.BindFailed;
            s.connection.batch().writeAll(probe) catch return error.BindFailed;
            s.entries_bound +|= 1;
            return;
        }
    }
    try self.bindText(S, args, bound);
    s.entries_bound +|= 1;
}

fn cannotPrepare(s: *const State) bool {
    return s.prepares_building.full() or s.entries_bound == std.math.maxInt(u8);
}

fn bindText(self: *Mysql, comptime S: type, args: *const S.Args, bound: literal.Bound) Failure!void {
    const n = try literal.length(S.mysql, S.Args, args, bound);
    const probe = statusProbe();
    const needed = n + 1 + probeBytes();
    const oversized = needed > self.state.connection.batchRoom();
    if (oversized and self.state.independent != null) {
        self.state.connection.reserveBatch(needed) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StatementTooLarge => error.BindFailed,
        };
    } else if (oversized) {
        if (self.state.connection.batchLen() != 0) {
            if (is_test) self.state.testing_shape.prefix_only += 1;
            try self.startPass();
            try self.finishPass();
        }
        if (comptime S.kind != .read) self.state.joined = self.state.joined.after(.write_sent);
        const size = n + probeBytes() + @intFromBool(probe.len != 0);
        const w = self.state.connection.beginQuery(size) catch return self.lost();
        self.state.countGroupBytes(size);
        w.writeAll(probe) catch return self.lost();
        literal.write(S.mysql, S.Args, args, bound, w) catch return self.lost();
        if (probe.len != 0) {
            w.writeByte(';') catch return self.lost();
            w.writeAll(probe) catch return self.lost();
        }
        self.state.connection.endQuery() catch return self.lost();
        self.state.long_query = true;
        return;
    }
    const w = self.state.connection.batch();
    w.writeAll(probe) catch return error.BindFailed;
    literal.write(S.mysql, S.Args, args, bound, w) catch return error.BindFailed;
    w.writeByte(';') catch return error.BindFailed;
    w.writeAll(probe) catch return error.BindFailed;
    if (comptime S.kind != .read) self.state.joined = self.state.joined.after(.write_buffered);
}

const begin_sql = "START TRANSACTION;";

fn appendControls(self: *Mysql) Failure!void {
    const s = self.state;
    if (s.begin == .pending) {
        s.connection.batch().writeAll(begin_sql) catch return error.BindFailed;
        s.prefix_results += 1;
        s.begin = .buffered;
    }
}

pub fn startPass(self: *Mysql) Failure!void {
    try self.sendPass();
    try self.awaitAnswer();
    try self.receivePass();
}

pub fn awaitAnswer(self: *Mysql) Failure!void {
    const start = if (metrics.enabled) awakeNs(self.state.io) else 0;
    defer if (metrics.enabled) self.state.counters.synchronous(.answer, awakeNs(self.state.io) -| start);
    while (!try self.answered()) self.awaitProgress() catch try self.settleFailure(self.lost());
}

pub fn awaitDispatch(lanes: []const *Mysql, wait: DispatchWake.Wait) void {
    var connections: [wire.Connection.max_awaited]*wire.Connection = undefined;
    var interest = wait;
    var count: usize = 0;
    for (lanes) |lane| {
        if (lane.state.sending) |send| {
            interest.add(lane.socket(), send.interest.events(), send.deadline);
            continue;
        }
        if (lane.state.recovery) |r| {
            interest.add(lane.socket(), switch (r.phase) {
                .backoff, .release, .discard => 0,
                else => r.interest.events(),
            }, r.deadline);
            continue;
        }
        const connection = &connections[count];
        count += 1;
        if (lane.state.pass_settled) return;
        connection.* = &lane.state.connection;
        if (connection.*.arrived() catch return) return;
    }
    wire.Connection.awaitAnyReadable(connections[0..count], interest) catch {};
}

pub fn sendPass(self: *Mysql) Failure!void {
    self.sendMessage() catch |err| try self.settleFailure(err);
}

fn awaitProgress(self: *Mysql) !void {
    const send = self.state.sending orelse return self.state.connection.awaitReadable();
    var wait: DispatchWake.Wait = .{};
    wait.add(self.socket(), send.interest.events(), send.deadline);
    _ = try wait.poll();
}

fn stepBatch(self: *Mysql) Failure!bool {
    const s = self.state;
    if (s.sending) |*send| {
        send.interest = s.connection.stepSendUntil(send.deadline) catch {
            s.sending = null;
            return self.lost();
        };
        if (send.interest != .done) return false;
        s.sending = null;
        self.batchSent();
    }
    return true;
}

pub fn answered(self: *Mysql) Failure!bool {
    if (self.state.pass_settled) return true;
    if (!try self.stepBatch()) return false;
    const arrived = self.state.connection.arrived() catch {
        try self.settleFailure(self.lost());
        return true;
    };
    return arrived;
}

pub fn socket(self: *const Mysql) std.c.fd_t {
    return self.state.connection.fd;
}

pub fn receivePass(self: *Mysql) Failure!void {
    if (self.state.pass_settled) {
        self.state.pass_settled = false;
        return;
    }
    self.readPrefix() catch |err| return self.passFailed(err);
}

fn settleFailure(self: *Mysql, err: Failure) Failure!void {
    try self.passFailed(err);
    self.state.pass_settled = true;
}

fn passFailed(self: *Mysql, err: Failure) Failure!void {
    if (self.state.inline_commit != .none) return err;
    if (err == error.CommitOutcomeUnknown) return self.settleLostCommit();
    self.state.committing = false;
    self.state.commit_result = 0;
    return err;
}

fn sendMessage(self: *Mysql) Failure!void {
    try self.check();
    self.state.commit_stood = false;
    self.state.tail = self.state.tail.on(.sent, self.state.lanes);
    if (is_test and (self.state.testing_drop == .next_pass or ((self.state.commit_result != 0 or self.state.inline_commit != .none) and
        (self.state.testing_drop == .before_commit or (self.state.testing_drop_armed and self.state.armed and !self.state.testing_dropped)))))
    {
        if (self.state.testing_drop_armed and self.state.armed) {
            self.state.testing_elapsed_ns += window_ns;
            self.state.testing_dropped = true;
        }
        self.state.testing_drop = .none;
        self.state.connection.disconnect();
    }
    if (!self.state.long_query and self.state.connection.batchLen() != 0) {
        self.state.countGroupBytes(self.state.connection.batchLen());
        if (metrics.enabled and self.state.commit_result != 0) self.state.ticket_probe.mark(self.state.io, .commit_sent_ns);
        try self.sendBatch();
    }
}

fn sendBatch(self: *Mysql) Failure!void {
    const s = self.state;
    if (s.independent == null) {
        s.connection.sendBatch() catch return self.lost();
        self.batchSent();
        return;
    }
    s.connection.startBatch() catch return self.lost();
    s.sending = .{ .deadline = DispatchWake.afterMs(s.connection.deadline_ms) };
    _ = try self.stepBatch();
}

fn batchSent(self: *Mysql) void {
    self.state.prepares_building.sent(&self.state.prepares_reading, self.state.lane, self.state.generation);
    if (self.state.inline_commit == .buffered) self.state.inline_commit = .sent;
    if (is_test and self.state.inline_commit == .sent and self.state.testing_drop == .after_commit) {
        self.state.testing_drop = .none;
        while (!self.state.connection.isReady()) _ = self.state.connection.next() catch break;
        self.state.connection.disconnect();
    }
    if (self.state.begin == .buffered) self.state.begin = .sent;
    self.state.joined = self.state.joined.after(.batch_sent);
}

fn readPrefix(self: *Mysql) Failure!void {
    while (self.state.prefix_results != 0) {
        const fence = self.state.fence_result == 1;
        const commit = self.state.commit_result == 1;
        if (is_test and commit and self.state.testing_drop == .after_commit) {
            self.state.testing_drop = .none;
            _ = self.state.connection.next() catch {};
            self.state.connection.disconnect();
        }
        if (metrics.enabled and commit) self.state.ticket_probe.mark(self.state.io, .commit_reply_ns);
        if (fence) try self.stepFence() else _ = try self.stepWrite();
        if (metrics.enabled and commit) self.state.ticket_probe.mark(self.state.io, .commit_ack_ns);
        self.state.prefix_results -= 1;
        self.state.fence_result -|= 1;
        self.state.commit_result -|= 1;
        if (commit) self.committed();
    }
    self.state.statement_done = false;
    self.state.entries_ended = 0;
    self.state.prepare_due = self.state.prepares_reading.leads(0);
}

fn forgetEntries(s: *State) void {
    s.entries_bound = 0;
    s.entries_ended = 0;
    s.tail_entry = 0;
    s.prepares_building.clear();
    s.prepares_reading.clear();
    s.prepare_due = false;
}

fn stepPrepare(self: *Mysql) Failure!void {
    if (!self.state.prepare_due) return;
    self.state.prepare_due = false;
    switch (try self.next()) {
        .ok => {},
        .err => |err| {
            self.state.statement_done = true;
            return self.serverError(err);
        },
        else => return error.CorruptStore,
    }
}

pub fn drain(self: *Mysql) Failure!void {
    if (self.state.connection.lost) return self.state.failure orelse self.lost();
    while (!self.state.connection.isReady()) {
        switch (try self.next()) {
            .ok => |ok| self.state.changes +|= @intCast(@min(ok.affected_rows, std.math.maxInt(i64))),
            .err => |err| return self.serverError(err),
            else => {},
        }
    }
}
fn awakeNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
}
fn committed(self: *Mysql) void {
    const s = self.state;
    s.committing = false;
    if (track_groups) s.group.committed(if (is_test) &s.testing_metrics else s.counters, if (metrics.enabled) awakeNs(s.io) else 0);
    s.commit_stood = true;
    s.endTransaction();
    s.commit_seq += 1;
    s.armed = false;
    if (is_test) s.testing_dropped = false;
    if (is_test and s.testing_drop == .after_commit_answer) {
        s.testing_drop = .none;
        s.connection.disconnect();
    }
}

pub fn finishPass(self: *Mysql) Failure!void {
    defer {
        forgetEntries(self.state);
        self.state.commit_out = false;
        self.state.long_query = false;
        self.state.prefix_results = 0;
        self.state.fence_result = 0;
        self.state.commit_result = 0;
        self.state.committing = false;
        self.state.commit_stood = false;
    }
    const prior = self.state.pass_failure;
    self.state.pass_failure = null;
    if (self.state.tail != .lost) self.drain() catch |err| {
        if (self.state.tail != .lost) {
            if (fences(err)) return err;
            return prior orelse err;
        }
    };
    if (self.state.tail == .lost) try self.settleLostTail() else try self.check();
    if (prior) |err| return err;
}
pub fn discardBatch(self: *Mysql) Failure!void {
    if (self.state.long_query) self.finishPass() catch |err| {
        if (fences(err)) return err;
    };
    self.state.joined = self.state.joined.after(.batch_discarded);
    if (self.state.begin == .buffered) self.state.begin = .pending;
    self.state.connection.discardBatch();
    forgetEntries(self.state);
    self.state.commit_out = false;
    self.state.long_query = false;
    self.state.prefix_results = 0;
    self.state.fence_result = 0;
    self.state.commit_result = 0;
    self.state.committing = false;
    self.state.commit_stood = false;
}
pub fn discard(_: *Mysql, _: ?engine.Statement) void {}

pub fn handlerReads(self: *Mysql) Failure!u64 {
    return readHandlerStatus(&self.state.connection) catch return error.CorruptStore;
}

pub fn readHandlerStatus(source: *wire.Connection) !u64 {
    const Row = struct { name: Bounded(64), value: Bounded(32) };
    var columns: row_decoder.Columns(Row) = undefined;
    var total: u64 = 0;
    var count: usize = 0;
    while (true) switch (try source.next()) {
        .columns => |n| columns = try row_decoder.readColumns(Row, source, n),
        .row => {
            var row: Row = undefined;
            try row_decoder.decodeRow(Row, &columns, source, &row);
            total += try std.fmt.parseInt(u64, row.value.slice(), 10);
            count += 1;
        },
        .rows_end => break,
        else => return error.QueryFailed,
    };
    try std.testing.expect(count >= 7);
    return total;
}

pub fn finishMeasurement(self: *Mysql, initial: u64) Failure!u64 {
    try self.stepPrepare();
    while (!self.state.statement_done) switch (try self.next()) {
        .rows_end => self.state.statement_done = true,
        .err => |err| return self.serverError(err),
        else => {},
    };
    return try self.handlerReads() - initial;
}

pub fn nextRow(self: *Mysql) Failure!bool {
    try self.check();
    if (self.state.statement_done) return false;
    try self.stepPrepare();
    while (true) switch (try self.next()) {
        .columns => |n| {
            if (n > self.state.kinds.len) return error.CorruptStore;
            self.state.column_count = n;
            for (self.state.kinds[0..n]) |*kind| switch (try self.next()) {
                .column => |column| kind.* = row_decoder.kindOf(column),
                else => return error.CorruptStore,
            };
        },
        .row => return true,
        .rows_end => {
            self.state.statement_done = true;
            return false;
        },
        .err => |err| return self.serverError(err),
        else => return error.CorruptStore,
    };
}
pub fn decodeRow(self: *Mysql, comptime Row: type, row: *Row, heads: ?*rsql.HeadsRead) Failure!void {
    var columns: row_decoder.Columns(Row) = undefined;
    if (self.state.column_count != columns.kinds.len) return error.CorruptStore;
    @memcpy(&columns.kinds, self.state.kinds[0..columns.kinds.len]);
    row_decoder.decodeRowSeeing(Row, &columns, self, row, heads) catch |err| switch (err) {
        error.StoreConnectionLost => return error.StoreConnectionLost,
        error.FailedAfterCommit => return error.FailedAfterCommit,
        error.ProtocolViolation => return self.lost(),
        else => {
            while (self.state.connection.inRow()) _ = try self.next();
            return error.CorruptStore;
        },
    };
}
pub fn stepWrite(self: *Mysql) Failure!u64 {
    switch (try self.next()) {
        .ok => |ok| {
            self.state.statement_done = true;
            self.state.changes +|= @intCast(@min(ok.affected_rows, std.math.maxInt(i64)));
            return ok.affected_rows;
        },
        .err => |err| return self.serverError(err),
        else => return error.CorruptStore,
    }
}
pub fn endStatement(self: *Mysql) void {
    defer {
        self.state.entries_ended +|= 1;
        self.state.prepare_due = self.state.prepares_reading.leads(self.state.entries_ended);
    }
    if (!self.state.statement_done) self.stepPrepare() catch |err| {
        if (self.state.pass_failure == null and err != error.StoreConnectionLost) self.state.pass_failure = err;
    };
    if (!self.state.statement_done) {
        while (!self.state.connection.isReady()) {
            const event = self.next() catch |err| {
                self.state.failure = err;
                break;
            };
            switch (event) {
                .rows_end => break,
                .ok => |ok| {
                    self.state.changes +|= @intCast(@min(ok.affected_rows, std.math.maxInt(i64)));
                    break;
                },
                .err => |err| {
                    if (self.state.pass_failure == null) self.state.pass_failure = self.serverError(err);
                    break;
                },
                else => {},
            }
        }
    }
    self.state.statement_done = false;
}

pub fn sendRollback(self: *Mysql, which: engine.Control) Failure!bool {
    const s = self.state;
    if (s.failure) |err| {
        if (fences(err)) return err;
        s.failure = null;
    }
    s.pass_failure = null;
    try self.discardBatch();
    if (track_groups) s.group.control(which);
    switch (which) {
        .rollback => if (s.begin != .sent) {
            s.endTransaction();
            return false;
        },
        .rollback_to => {
            const wrote = s.joined == .sent;
            s.joined = s.joined.after(.leave);
            if (!wrote) return false;
        },
        else => unreachable,
    }
    if (is_test) s.testing_shape.controls += 1;
    if (s.independent != null) {
        s.connection.batch().writeAll("ROLLBACK") catch return error.BindFailed;
        try self.sendBatch();
    } else s.connection.query("ROLLBACK") catch |err| {
        self.lastError().printRollbackFailure(err);
        return self.lost();
    };
    return true;
}

pub fn receiveRollback(self: *Mysql, which: engine.Control) Failure!void {
    const s = self.state;
    _ = self.stepWrite() catch |err| {
        if (which != .rollback_to) return err;
        self.lastError().printRollbackFailure(err);
        return self.lost();
    };
    s.endTransaction();
    if (which == .rollback_to) {
        s.rerunnable = false;
        if (metrics.enabled) s.counters.group_rollbacks += 1;
        if (s.independent) |gate| {
            gate.block(s.io, s.lane);
            s.recovery = .{ .target = .open, .phase = .discard };
        }
        s.failure = error.GroupRolledBack;
        return error.GroupRolledBack;
    }
}

pub fn control(self: *Mysql, comptime which: engine.Control) Failure!void {
    if (comptime which == .rollback or which == .rollback_to) {
        if (try self.sendRollback(which)) {
            try self.awaitAnswer();
            try self.receiveRollback(which);
        }
        return;
    }
    try self.check();
    if (track_groups) {
        self.state.group.control(which);
        if (metrics.enabled and which == .begin) self.state.group.begun_ns = awakeNs(self.state.io);
    }
    switch (which) {
        .begin => {
            if (metrics.enabled) self.state.ticket_probe.begin(self.state.io);
            self.state.begin = .pending;
            self.state.last_error = .{};
            return;
        },
        .savepoint => {
            self.state.joined = self.state.joined.after(.join);
            return;
        },
        .release => {
            self.state.joined = self.state.joined.after(.leave);
            return;
        },
        else => {},
    }
    if (which == .commit) {
        if (self.state.long_query or self.state.connection.batchLen() != 0) {
            try self.startPass();
            try self.finishPass();
        }
        try self.queueCommit();
        try self.startPass();
        return self.finishPass();
    }
    unreachable;
}

pub fn noteTicketAsk(self: *Mysql) void {
    if (metrics.enabled) {
        const s = self.state;
        s.ticket_probe.ask(s.io, s.counters.query_ns, s.counters.round_trips);
    }
}

pub fn ticketGroup(self: *Mysql) ?timing.Group {
    return if (metrics.enabled) self.state.ticket_probe.group else null;
}

pub fn queueCommit(self: *Mysql) Failure!void {
    if (metrics.enabled) {
        const s = self.state;
        s.ticket_probe.request(s.io, s.counters.query_ns, s.counters.round_trips);
    }
    try self.check();
    std.debug.assert(self.state.begin != .none and self.state.commit_result == 0);
    if (self.state.long_query or self.state.connection.batchLen() != 0) return error.StatementFailed;
    try self.appendControls();
    writeSave(self.state) catch return error.BindFailed;
    self.state.fence_result = self.state.prefix_results + 1;
    self.state.prefix_results += 2;
    if (track_groups) self.state.group.sending(.separate);
    self.state.commit_result = self.state.prefix_results;
    self.state.committing = true;
    if (is_test) self.state.testing_shape.controls += 1;
}

pub inline fn noteCommitCause(self: *Mysql, offer: ?write_batch.Group, forced: write_batch.CommitCause) void {
    if (track_groups) self.state.group.cause = if (offer) |facts| write_batch.barrier(facts).? else forced;
}

pub fn commitArmed(self: *const Mysql) bool {
    return self.state.armed;
}

pub fn groupBytes(self: *const Mysql) u64 {
    return self.state.group_bytes;
}

pub fn appendCommit(self: *Mysql) bool {
    const s = self.state;
    std.debug.assert(s.inline_commit == .none);
    if (s.failure != null or s.long_query or s.commit_out or s.commit_result != 0) return false;
    if (s.begin == .none or s.begin == .pending or fence_bytes + 8 > s.connection.batchRoom()) return false;
    writeSave(s) catch return false;
    s.committing = true;
    if (track_groups) s.group.sending(.with_writes);
    s.inline_commit = .buffered;
    s.entries_bound +|= 1;
    return true;
}

pub fn commitFits(self: *const Mysql) bool {
    return fence_bytes + 8 <= self.state.connection.batchRoom();
}

pub fn markTail(self: *Mysql) void {
    self.state.tail_entry = self.state.entries_bound;
    self.state.connection.markTail();
}

pub fn dropTail(self: *Mysql) void {
    const s = self.state;
    std.debug.assert(!s.long_query);
    s.connection.dropTail();
    s.prepares_building.dropFrom(s.tail_entry);
    s.entries_bound = s.tail_entry;
}

pub fn commitSent(self: *const Mysql) bool {
    return self.state.inline_commit == .sent;
}

pub fn fenceAfterCommit(self: *Mysql) Failure {
    self.state.failure = error.FailedAfterCommit;
    return error.FailedAfterCommit;
}

pub fn commitKeptOut(self: *const Mysql) bool {
    return self.state.commit_out;
}

pub fn excusesFailure(self: *const Mysql, failure: anyerror) bool {
    return self.state.tail.excuses(failure);
}

fn settleLostTail(self: *Mysql) Failure!void {
    if (self.state.independent != null) return error.FailedAfterCommit;
    if (!self.reconnectUnsaved()) return self.state.failure orelse error.FailedAfterCommit;
    self.forgetLostTransaction();
    self.state.tail = self.state.tail.on(.proved, self.state.lanes);
}

pub fn keepCommitOut(self: *Mysql) void {
    self.state.commit_out = true;
}

pub fn stepCommit(self: *Mysql) Failure!void {
    const s = self.state;
    try self.stepFence();
    _ = try self.stepWrite();
    s.inline_commit = .none;
    self.committed();
}

pub fn settleCommit(self: *Mysql) Failure!void {
    const s = self.state;
    const state = s.inline_commit;
    s.inline_commit = .none;
    if (state == .none) return;
    if (s.failure) |err| {
        if (err != error.CommitOutcomeUnknown) return err;
        s.connection.markSentAtCommit();
        return self.settleLostCommit();
    }
    s.committing = false;
    if (state == .buffered) return;
    s.failure = error.CommitOutcomeUnknown;
    return error.CommitOutcomeUnknown;
}

fn settleLostCommit(self: *Mysql) Failure!void {
    if (self.state.independent != null) return error.CommitOutcomeUnknown;
    const s = self.state;
    const reads: ?[]const u8 = s.connection.copyCommitTail(allocator);
    defer if (reads) |text| allocator.free(text);
    const assignments: ?[]const u8 = allocator.dupe(u8, s.connection.sentAssignments()) catch null;
    defer if (assignments) |text| allocator.free(text);
    const proof = self.reconnect(.sent) catch return error.CommitOutcomeUnknown;
    s.endTransaction();
    s.long_query = false;
    s.prefix_results = 0;
    s.fence_result = 0;
    s.commit_result = 0;
    s.committing = false;
    s.pass_failure = null;
    const err: Failure = switch (proof) {
        .abandoned => unreachable,
        .saved => {
            s.failure = null;
            self.noteUnansweredChange();
            self.committed();
            return self.sendAgain(reads, assignments);
        },
        .discard => blk: {
            s.replaced = true;
            break :blk error.StoreConnectionLost;
        },
    };
    s.failure = err;
    return err;
}

fn sendAgain(self: *Mysql, reads: ?[]const u8, assignments: ?[]const u8) Failure!void {
    const s = self.state;
    s.statement_done = false;
    const text = reads orelse return self.lost();
    if (text.len == 0) return;
    const set = assignments orelse return self.lost();
    if (set.len + prepared.tailPrepareLength(text) + text.len > s.connection.batchRoom()) return self.lost();
    if (set.len != 0) @memcpy(s.connection.quietStatement(set.len), set);
    if (is_test) s.testing_shape.replayed_prepares += std.mem.count(u8, text, "PREPARE ");
    prepared.prepareTail(&s.connection, text, s.lane, s.generation);
    s.prepare_due = s.prepares_reading.leads(s.entries_ended);
    s.connection.batch().writeAll(text) catch return self.lost();
    s.connection.sendBatch() catch return self.lost();
}

pub fn defersFence(self: *const Mysql) bool {
    return mysql_commit.defers(commitFacts(self.state));
}

pub fn recover(self: *Mysql) bool {
    const s = self.state;
    defer s.replaced = false;
    switch (mysql_commit.recover(commitFacts(s), s.replaced)) {
        .no => return false,
        .reconnect => if (!self.reconnectUnsaved()) return false,
        .rerun => {},
    }
    self.forgetLostTransaction();
    return true;
}

pub fn rolledBackGroup(self: *const Mysql) bool {
    const err = self.state.failure orelse return false;
    return err == error.GroupRolledBack;
}

pub fn rewinds(self: *const Mysql) bool {
    return mysql_commit.rewind(commitFacts(self.state), self.state.replaced) != .no;
}

pub fn rewind(self: *Mysql) bool {
    const s = self.state;
    defer s.replaced = false;
    switch (mysql_commit.rewind(commitFacts(s), s.replaced)) {
        .no => return false,
        .reconnect => if (!self.reconnectUnsaved()) return false,
        .rerun => {},
    }
    self.forgetLostTransaction();
    if (metrics.enabled) s.counters.rewinds += 1;
    return true;
}

pub fn metricSample(self: *const Mysql) metrics.Sample {
    return if (metrics.enabled) self.state.counters.sample() else .{};
}

pub fn noteTransition(self: *Mysql, name: []const u8, before: metrics.Sample) void {
    if (metrics.enabled) {
        const after = self.metricSample();
        self.state.counters.ran(name, after.trips - before.trips, after.wait_ns - before.wait_ns);
    }
}

pub fn noteCohort(self: *Mysql, name: []const u8, members: usize, before: metrics.Sample) void {
    if (metrics.enabled) {
        const after = self.metricSample();
        self.state.counters.ranCohort(name, members, after.trips - before.trips, after.wait_ns - before.wait_ns);
    }
}

pub fn noteHomes(self: *Mysql, touched: *const change_ring.Touched) void {
    if (metrics.enabled) self.state.counters.homes.add(metrics.homeSpread(touched));
}

fn reconnectUnsaved(self: *Mysql) bool {
    _ = self.reconnect(.open) catch return false;
    return true;
}

fn forgetLostTransaction(self: *Mysql) void {
    const s = self.state;
    forgetEntries(s);
    s.endTransaction();
    s.sink.close();
    s.pass_settled = false;
    s.long_query = false;
    s.prefix_results = 0;
    s.fence_result = 0;
    s.pass_failure = null;
    s.statement_done = false;
    s.committing = false;
    s.commit_stood = false;
    s.commit_result = 0;
    s.inline_commit = .none;
    s.commit_out = false;
    s.rerunnable = false;
    s.failure = null;
    s.armed = false;
}

fn reclaimRequest(s: *State) mysql_open.Reclaim {
    return .{ .database = s.login.?.database.slice(), .store_id = &s.store_id, .lane = s.lane, .epoch = s.epoch, .predecessor = &s.connection_id };
}

const Recovery = struct {
    const Target = mysql_commit.Target;
    target: Target,
    attempts: u8 = 0,
    phase: enum { backoff, login, send, answer, release, discard, reload } = .backoff,
    deadline: u64 = 0,
    interest: wire.Connection.Progress = .done,
    request: mysql_open.Reclaim = undefined,

    fn send(r: *Recovery, conn: *wire.Connection) !void {
        try r.request.write(conn);
        try conn.startBatch();
        r.deadline = DispatchWake.afterMs(conn.deadline_ms);
    }

    fn retry(r: *Recovery, err: anyerror) error{OwnershipLost}!void {
        switch (err) {
            error.ConnectionLost, error.StoreConnectionLost, error.DeadlineExceeded, error.ConnectFailed => {},
            else => return error.OwnershipLost,
        }
        if (r.attempts >= reconnect_attempts) return error.OwnershipLost;
        r.deadline = DispatchWake.afterMs(1000);
    }

    fn advance(r: *Recovery, db: *Mysql, lane: anytype, stopping: bool) anyerror!?Proof {
        const s = db.state;
        const conn = &s.connection;
        errdefer r.phase = .backoff;
        if (stopping and r.target != .sent) {
            conn.disconnect();
            if (r.target == .stood) {
                db.forgetLostTransaction();
                s.tail = s.tail.on(.proved, s.lanes);
                return .saved;
            }
            r.phase = .discard;
        }
        while (true) switch (r.phase) {
            .backoff => {
                if (DispatchWake.nowNs() < r.deadline) return null;
                const boot_ns: u64 = @intCast(std.Io.Clock.boot.now(s.io).toNanoseconds());
                const now = boot_ns + if (is_test) s.testing_elapsed_ns else 0;
                s.recent = nextAttempt(s.recent, now) orelse return error.ReconnectLimit;
                r.attempts += 1;
                if (comptime @TypeOf(lane) == void) {
                    if (s.target) |old| old.deinit();
                    s.target = null;
                    s.target = try wire.Connection.Login.resolve(s.login.?.options());
                }
                if (s.target == null) return error.OwnershipLost;
                try conn.startLogin(&s.target.?);
                r.deadline = DispatchWake.afterMs(conn.deadline_ms);
                r.phase = .login;
            },
            .login => {
                if (DispatchWake.nowNs() >= r.deadline) {
                    try conn.loginWaitFailed(error.DeadlineExceeded);
                    r.deadline = DispatchWake.afterMs(conn.deadline_ms);
                }
                var buffer: [1024]u8 = undefined;
                var refusal = std.Io.Writer.fixed(&buffer);
                r.interest = try conn.stepLogin(&refusal);
                if (r.interest != .done) return null;
                s.generation = prepared.newGeneration();
                r.request = reclaimRequest(s);
                try r.send(conn);
                r.phase = .send;
            },
            .send => {
                r.interest = try conn.stepSendUntil(r.deadline);
                if (r.interest != .done) return null;
                r.deadline = DispatchWake.afterMs(conn.deadline_ms);
                r.phase = .answer;
            },
            .answer => {
                if (!try conn.arrived()) {
                    r.interest = conn.receiveInterest();
                    return null;
                }
                const owner = try r.request.receive(conn) orelse {
                    if (r.request.releaseWait()) |delay| {
                        r.phase = .release;
                        r.deadline = DispatchWake.afterMs(delay);
                        return null;
                    }
                    try r.send(conn);
                    r.phase = .send;
                    continue;
                };
                if (is_test) s.testing_shape.reconnects += 1;
                const proof = mysql_commit.prove(r.target, .{ .epoch = s.epoch, .commit_seq = s.commit_seq }, owner) orelse return error.OwnershipLost;
                if (comptime @TypeOf(lane) == void) return proof;
                if (proof == .saved and r.target == .sent) {
                    s.changes +|= 1;
                    db.committed();
                }
                s.tail = s.tail.on(.proved, s.lanes);
                if (proof == .saved) {
                    db.forgetLostTransaction();
                    return .saved;
                }
                r.phase = .discard;
            },
            .release => {
                if (DispatchWake.nowNs() < r.deadline) return null;
                try r.send(conn);
                r.phase = .send;
            },
            .discard => {
                if (comptime @TypeOf(lane) == void) unreachable;
                db.forgetLostTransaction();
                if (r.target != .discarded) lane.discardLost();
                r.target = .discarded;
                if (stopping) return .abandoned;
                r.phase = .reload;
                try lane.bindReload();
                try db.sendPass();
                if (is_test and s.testing_pause_reload) return null;
            },
            .reload => {
                if (comptime @TypeOf(lane) == void) unreachable;
                if (!try db.answered()) {
                    if (s.sending == null) {
                        r.interest = conn.receiveInterest();
                        r.deadline = conn.probe.?.deadline_ns.?;
                    }
                    return null;
                }
                try lane.receiveReload();
                return .discard;
            },
        };
    }
};

pub fn noteUnansweredChange(self: *Mysql) void {
    self.state.changes +|= 1;
}

pub fn needsRecovery(self: *const Mysql) bool {
    return self.state.recovery != null;
}

pub fn beginRecovery(self: *Mysql, target: Recovery.Target) void {
    const s = self.state;
    std.debug.assert(s.recovery == null);
    s.connection.disconnect();
    s.sending = null;
    s.recovery = .{ .target = target };
}

pub const Proof = mysql_commit.Proof;

test "lane recovery retries only transport loss and preserves the proof target" {
    for (std.enums.values(Recovery.Target)) |target| {
        for ([_]anyerror{ error.ConnectionLost, error.DeadlineExceeded, error.StoreConnectionLost, error.ConnectFailed }) |failure| {
            var r: Recovery = .{ .target = target, .attempts = 2 };
            try r.retry(failure);
            try std.testing.expect(r.phase == .backoff and r.target == target and r.attempts == 2);
            r.attempts += 1;
            try std.testing.expectError(error.OwnershipLost, r.retry(failure));
        }
        for ([_]anyerror{ error.CorruptStore, error.StatementFailed, error.LoginRefused, error.ProtocolViolation, error.StoreLocked, error.OutOfMemory, error.PredecessorPending }) |failure| {
            var r: Recovery = .{ .target = target };
            try std.testing.expectError(error.OwnershipLost, r.retry(failure));
        }
    }
}

test "lane recovery preserves the commit target through expired send cleanup" {
    const state = try createState(null, std.testing.io);
    defer destroyState(state);
    var gate: Store.RecoveryGate = .{};
    var db: Mysql = .{ .state = state };
    try state.connection.prepare(.{ .address = .{ .unix_socket = "unused" }, .user = "u", .password = "", .database = "db" });
    defer state.connection.close();
    state.independent = &gate;
    state.committing = true;
    state.sending = .{ .deadline = 0 };
    try std.testing.expectError(error.CommitOutcomeUnknown, db.answered());
    try std.testing.expectError(error.CommitOutcomeUnknown, db.finishPass());
    try std.testing.expect(state.sending == null and state.connection.lost);
    try std.testing.expectEqual(Recovery.Target.sent, state.recovery.?.target);
}

test "lane recovery keeps the attempt budget across reload send and answer loss and can stop in backoff" {
    const state = try createState(null, std.testing.io);
    defer destroyState(state);
    var db: Mysql = .{ .state = state };
    try state.connection.prepare(.{ .address = .{ .unix_socket = "unused" }, .user = "u", .password = "", .database = "db" });
    defer state.connection.close();
    const lane = try std.testing.allocator.create(Store.Lane);
    defer std.testing.allocator.destroy(lane);
    for ([_]bool{ true, false }) |sending| {
        state.recovery = .{ .target = .discarded, .phase = .reload, .attempts = 2 };
        if (sending) state.sending = .{ .deadline = DispatchWake.afterMs(1000) };
        try std.testing.expectEqual(null, try db.stepRecovery(lane, false));
        try std.testing.expect(state.recovery.?.phase == .backoff);
        try std.testing.expectEqual(2, state.recovery.?.attempts);
        try std.testing.expectEqual(Recovery.Target.discarded, state.recovery.?.target);
        try std.testing.expectEqual(null, state.sending);
        try std.testing.expectEqual(Proof.abandoned, (try db.stepRecovery(lane, true)).?);
        try std.testing.expect(!db.needsRecovery());
    }
    state.recovery = .{ .target = .discarded, .phase = .reload, .attempts = 1 };
    try std.testing.expectEqual(Proof.abandoned, (try db.stepRecovery(lane, true)).?);
    state.recovery = .{ .target = .discarded, .phase = .reload, .attempts = reconnect_attempts };
    try std.testing.expectError(error.OwnershipLost, db.stepRecovery(lane, false));
    try std.testing.expect(!db.needsRecovery());
}

test "lane shutdown keeps a proved commit and bounds an unanswered commit" {
    const state = try createState(null, std.testing.io);
    defer destroyState(state);
    var db: Mysql = .{ .state = state };
    try state.connection.prepare(.{ .address = .{ .unix_socket = "unused" }, .user = "u", .password = "", .database = "db" });
    defer state.connection.close();
    const lane = try std.testing.allocator.create(Store.Lane);
    defer std.testing.allocator.destroy(lane);
    db.beginRecovery(.stood);
    try std.testing.expectEqual(Proof.saved, (try db.stepRecovery(lane, true)).?);
    state.recovery = .{ .target = .sent, .phase = .answer, .attempts = reconnect_attempts - 1 };
    try std.testing.expectEqual(null, try db.stepRecovery(lane, true));
    try std.testing.expect(state.recovery.?.target == .sent);
    state.recovery.?.phase = .answer;
    state.recovery.?.attempts += 1;
    try std.testing.expectError(error.OwnershipLost, db.stepRecovery(lane, true));
    try std.testing.expectEqual(error.CommitOutcomeUnknown, state.failure.?);
}

pub fn stepRecovery(self: *Mysql, lane: anytype, stopping: bool) Failure!?Proof {
    const s = self.state;
    if (is_test and s.testing_hold_recovery) return null;
    const r = &s.recovery.?;
    const proof = (r.advance(self, lane, stopping) catch |err| {
        s.connection.disconnect();
        s.sending = null;
        r.retry(err) catch |terminal| {
            s.failure = if (r.target == .sent and err != error.OwnershipLost) error.CommitOutcomeUnknown else terminal;
            s.recovery = null;
            return terminal;
        };
        return null;
    }) orelse return null;
    s.sending = null;
    s.recovery = null;
    return proof;
}

fn reconnect(self: *Mysql, target: Recovery.Target) !Proof {
    const s = self.state;
    if (s.login == null) return error.StoreConnectionLost;
    const retained = s.target;
    s.target = null;
    defer {
        if (s.target) |login| login.deinit();
        s.target = retained;
    }
    self.beginRecovery(target);
    while (true) {
        if (try self.stepRecovery({}, false)) |proof| return proof;
        awaitDispatch(&.{self}, .{});
    }
}

pub fn inTransaction(self: *const Mysql) bool {
    return self.state.begin != .none;
}
pub fn inWriteTransaction(self: *const Mysql) bool {
    return self.inTransaction();
}
pub fn totalChanges(self: *const Mysql) i64 {
    return self.state.changes;
}
pub fn releaseEntry(_: *Mysql) void {}
pub fn awaitRaw(self: *Mysql) Failure!void {
    const start = if (metrics.enabled) awakeNs(self.state.io) else 0;
    defer if (metrics.enabled) self.state.counters.synchronous(.raw, awakeNs(self.state.io) -| start);
    while (!try self.rawAnswered()) self.awaitProgress() catch return self.rawLost(error.StoreConnectionLost);
}

pub fn sendRaw(self: *Mysql, id: u64, offset: u64, length: usize) Failure!void {
    try self.check();
    const conn = &self.state.connection;
    const buffered = self.state.independent != null;
    content.sendRaw(conn, id, offset, length, self.contentObserver(), buffered) catch |err| return self.rawLost(err);
    if (buffered and length != 0) try self.sendBatch();
}

pub fn rawAnswered(self: *Mysql) Failure!bool {
    if (!try self.stepBatch()) return false;
    return self.state.connection.arrived() catch self.rawLost(error.StoreConnectionLost);
}

pub fn receiveRaw(self: *Mysql, offset: u64, destination: []u8) Failure!void {
    content.receiveRaw(&self.state.connection, offset, destination, self.contentObserver()) catch |err| return self.rawLost(err);
}

fn rawLost(self: *Mysql, err: Failure) Failure {
    if (err == error.StoreConnectionLost) _ = @errorName(self.lost());
    return err;
}
pub fn openSink(self: *Mysql, id: u64, length: u64, host: content.Host) Failure!ContentSink {
    try self.check();
    return content.openSink(&self.state.sink, id, length, host);
}

pub fn chunkFits(self: *Mysql, id: u64, index: u64, n: usize, now: i64) bool {
    const controls = 384;
    if (self.state.long_query) return false;
    return content.chunkStatementBytes(id, index, n, now) + controls <= self.state.connection.batchRoom();
}

pub fn beginChunk(self: *Mysql, id: u64, index: u64, now: i64) Failure!*std.Io.Writer {
    try self.check();
    try self.appendControls();
    self.state.entries_bound +|= 1;
    const w = self.state.connection.batch();
    w.print(content.insert_prefix, .{ id, index, now, now }) catch return error.BindFailed;
    return w;
}

pub fn beginHead(self: *Mysql, row: *const engine.ContentRow, now: i64) Failure!*std.Io.Writer {
    try self.check();
    try self.appendControls();
    self.state.entries_bound +|= 1;
    const w = self.state.connection.batch();
    content.writeHeadPrefix(w, row, now) catch return error.BindFailed;
    return w;
}

pub fn queuePayload(_: *Mysql, id: u64, bytes: []const u8, host: anytype) void {
    if (bytes.len == 0) return;
    const row = host.row(id) orelse return;
    const head = bytes[0..@min(content.chunk_bytes, bytes.len)];
    if (!host.statement(insert_head, .{ .content_id = id, .digest = row.digest, .length = row.length, .private = row.private, .form = row.form, .slot = row.slot, .head = .{ .bytes = head } })) return;
    var at: usize = head.len;
    while (at < bytes.len) {
        const n = @min(content.chunk_bytes, bytes.len - at);
        if (!host.statement(insert_chunk, .{ .content_id = id, .chunk_index = at / content.chunk_bytes, .bytes = .{ .bytes = bytes[at..][0..n] } })) break;
        at += n;
    }
}

pub const Diagnostic = struct { doublewrite: Bounded(32), queries: u64, state_bytes: usize };
pub fn diagnostic(self: *const Mysql) Diagnostic {
    return .{ .doublewrite = self.state.doublewrite, .queries = self.state.connection.queries, .state_bytes = @sizeOf(State) };
}

fn refused(code: u16) wire.mysql.ServerError {
    return .{ .code = code, .sql_state = "HY000".*, .message = "refused" };
}

test "a new MySQL State starts from its defaults and leaves the send buffer unwritten" {
    const state = try createState(null, std.testing.io);
    defer destroyState(state);
    try std.testing.expectEqual(@as(u64, 0), state.epoch);
    try std.testing.expectEqual(@as(?Failure, null), state.failure);
    try std.testing.expectEqual(@as(?Login, null), state.login);
    try std.testing.expectEqual(@as(usize, 0), state.kinds.len);
    const page = std.heap.pageSize();
    const buffer = &state.connection.send_buffer;
    const start = std.mem.alignForward(usize, @intFromPtr(buffer), page);
    const end = std.mem.alignBackward(usize, @intFromPtr(buffer) + buffer.len, page);
    var residency: [1024]u8 = undefined;
    const pages = @min((end - start) / page, residency.len);
    try std.testing.expectEqual(@as(c_int, 0), std.c.mincore(@ptrFromInt(start), pages * page, &residency));
    var resident: usize = 0;
    for (residency[0..pages]) |flags| resident += flags & 1;
    try std.testing.expectEqual(@as(usize, 0), resident);
}

test "a MySQL refusal keeps the server's code and words for the failure log" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined };
    var mysql: Mysql = .{ .state = state };
    var text: [400]u8 = undefined;
    try std.testing.expectEqualStrings("", try std.fmt.bufPrint(&text, "{f}", .{mysql.lastError()}));
    try std.testing.expectEqual(error.StatementFailed, mysql.serverError(.{ .code = 1213, .sql_state = "40001".*, .message = "Deadlock found when trying to get lock" }));
    try std.testing.expectEqualStrings(" (last MySQL error 1213 40001: Deadlock found when trying to get lock)", try std.fmt.bufPrint(&text, "{f}", .{mysql.lastError()}));
    const long: [300]u8 = @splat('x');
    try std.testing.expectEqual(error.StatementFailed, mysql.serverError(.{ .code = 1064, .sql_state = "42000".*, .message = &long }));
    try std.testing.expectEqualStrings(" (last MySQL error 1064 42000: " ++ long[0..240] ++ ")", try std.fmt.bufPrint(&text, "{f}", .{mysql.lastError()}));
    state.connection.writer.end = 0;
    try mysql.control(.begin);
    try std.testing.expectEqualStrings("", try std.fmt.bufPrint(&text, "{f}", .{mysql.lastError()}));
}

test "a MySQL error is shown behind the value it refused and no other failure" {
    var text: ServerErrorText = .{};
    text.keep(.{ .code = 1062, .sql_state = "23000".*, .message = "Duplicate entry" });
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(" (last MySQL error 1062 23000: Duplicate entry)", try std.fmt.bufPrint(&buffer, "{f}", .{text.behind(error.ValueRefused)}));
    try std.testing.expectEqualStrings("", try std.fmt.bufPrint(&buffer, "{f}", .{text.behind(error.CorruptStore)}));
}

test "MySQL error mapping clears only lost transactions" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .begin = .sent };
    state.connection.large_batch = null;
    state.connection.writer.end = 0;
    var mysql: Mysql = .{ .state = state };
    try std.testing.expectEqual(error.ValueRefused, mysql.serverError(refused(1062)));
    try std.testing.expect(mysql.inTransaction());
    try std.testing.expectEqual(error.CanonicalStorageFull, mysql.serverError(refused(1114)));
    try std.testing.expectEqual(error.CanonicalStorageFull, mysql.serverError(refused(1021)));
    try std.testing.expectEqual(error.StatementFailed, mysql.serverError(refused(1213)));
    try std.testing.expect(!mysql.inTransaction());
    try mysql.control(.begin);
    try mysql.control(.rollback);
    try std.testing.expect(!mysql.inTransaction());
    try std.testing.expectEqual(@as(u64, 0), state.testing_shape.controls);
    state.begin = .sent;
    try std.testing.expectEqual(error.StatementFailed, mysql.serverError(refused(1305)));
    try std.testing.expect(!mysql.inTransaction());
}

test "MySQL unsent transaction rollbacks and an Access leaving its group with no writes sent do not contact the server" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined };
    state.connection.large_batch = null;
    state.connection.writer.end = 0;
    var mysql: Mysql = .{ .state = state };
    try mysql.control(.begin);
    try std.testing.expect(mysql.inTransaction());
    try std.testing.expect(state.begin == .pending);
    try mysql.control(.rollback);
    try std.testing.expect(!mysql.inTransaction());
    state.begin = .sent;
    try mysql.control(.savepoint);
    try mysql.control(.rollback_to);
    try std.testing.expect(mysql.inTransaction());
    try std.testing.expect(state.joined == .none);
    try mysql.control(.release);
}

test "MySQL connection loss distinguishes ambiguous commit, a loss after the commit stood, and latches first fault" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined };
    var mysql: Mysql = .{ .state = state };
    try std.testing.expectEqual(error.StoreConnectionLost, mysql.lost());
    try std.testing.expectError(error.StoreConnectionLost, mysql.check());
    state.failure = null;
    state.committing = true;
    try std.testing.expectEqual(error.CommitOutcomeUnknown, mysql.lost());
    try std.testing.expectError(error.CommitOutcomeUnknown, mysql.check());
    state.failure = null;
    state.committing = false;
    state.commit_stood = true;
    state.armed = true;
    try std.testing.expectEqual(error.FailedAfterCommit, mysql.lost());
    try std.testing.expectError(error.FailedAfterCommit, mysql.check());
    try std.testing.expect(!state.rerunnable);
    try std.testing.expect(mysql_commit.rewind(.{ .armed = true, .rerunnable = false, .login = true, .failure = commitFailure(error.FailedAfterCommit) }, false) == .no);
}

test "MySQL ordinary deferred failures report once and never block rollback" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .failure = error.StatementFailed };
    state.connection.large_batch = null;
    state.connection.writer.end = 0;
    var mysql: Mysql = .{ .state = state };
    try std.testing.expectError(error.StatementFailed, mysql.check());
    try mysql.check();
    state.failure = error.ContentWriteFailed;
    try mysql.control(.rollback);
    try std.testing.expectEqual(null, state.failure);
    state.failure = error.OwnershipLost;
    try std.testing.expectError(error.OwnershipLost, mysql.control(.rollback));
    try std.testing.expectError(error.OwnershipLost, mysql.check());
}

test "MySQL an Access joins its group with nothing written, and only a sent write makes leaving it roll the group back" {
    const cases = [_]struct { from: Joined, event: Joined.Event, to: Joined }{
        .{ .from = .none, .event = .join, .to = .joined },
        .{ .from = .none, .event = .write_buffered, .to = .none },
        .{ .from = .none, .event = .write_sent, .to = .none },
        .{ .from = .joined, .event = .write_buffered, .to = .buffered },
        .{ .from = .joined, .event = .write_sent, .to = .sent },
        .{ .from = .joined, .event = .batch_sent, .to = .joined },
        .{ .from = .buffered, .event = .batch_sent, .to = .sent },
        .{ .from = .buffered, .event = .batch_discarded, .to = .joined },
        .{ .from = .buffered, .event = .write_sent, .to = .sent },
        .{ .from = .sent, .event = .write_buffered, .to = .sent },
        .{ .from = .sent, .event = .batch_discarded, .to = .sent },
        .{ .from = .sent, .event = .leave, .to = .none },
        .{ .from = .buffered, .event = .ended, .to = .none },
    };
    for (cases) |case| try std.testing.expectEqual(case.to, case.from.after(case.event));
}

test "MySQL an Access whose group writes are only buffered leaves the group by discarding them" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .begin = .sent, .joined = .buffered };
    state.connection.settings = "";
    state.connection.settings_applied = true;
    state.connection.head = 5;
    state.connection.large_batch = null;
    state.connection.writer.end = 20;
    var mysql: Mysql = .{ .state = state };
    try std.testing.expectEqual(@as(usize, 15), state.connection.batchLen());
    try mysql.discardBatch();
    try std.testing.expect(state.joined == .joined);
    try mysql.control(.rollback_to);
    try std.testing.expect(mysql.inTransaction());
    try std.testing.expect(state.joined == .none);
    try std.testing.expectEqual(@as(usize, 0), state.connection.batchLen());
    try std.testing.expectEqual(@as(u64, 0), state.testing_shape.controls);
}

test "MySQL discarding a sent long query propagates and latches connection loss" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .long_query = true };
    state.connection.lost = true;
    var mysql: Mysql = .{ .state = state };
    try std.testing.expectError(error.StoreConnectionLost, mysql.discardBatch());
    try std.testing.expectError(error.StoreConnectionLost, mysql.check());
    try std.testing.expectError(error.StoreConnectionLost, mysql.control(.rollback));
}

test "MySQL content observer shares transaction error transitions" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .begin = .sent };
    var mysql: Mysql = .{ .state = state };
    const observer = mysql.contentObserver();
    observer.server_error(observer.context, refused(1062));
    try std.testing.expect(mysql.inTransaction());
    observer.server_error(observer.context, refused(1213));
    try std.testing.expect(!mysql.inTransaction());
    try std.testing.expect(!mysql.inWriteTransaction());
}

test "MySQL content query shape counts causes independently of wire sends" {
    const state = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined };
    var mysql: Mysql = .{ .state = state };
    const observer = mysql.contentObserver();
    observer.content_query(observer.context);
    observer.content_query(observer.context);
    try std.testing.expectEqual(@as(u64, 2), state.testing_shape.content_queries);
    try std.testing.expectEqual(@as(u64, 0), state.testing_shape.controls);
    try std.testing.expectEqual(@as(u64, 0), state.testing_shape.prefix_only);
    try std.testing.expectEqual(@as(u64, 0), state.testing_shape.identity_passes);
}

test "MySQL dispatch returns before reading a sibling when one pass has settled" {
    const settled = try createState(null, std.testing.io);
    defer destroyState(settled);
    const waiting = try createState(null, std.testing.io);
    defer destroyState(waiting);
    settled.pass_settled = true;
    var first: Mysql = .{ .state = settled };
    var second: Mysql = .{ .state = waiting };
    const settled_lanes = [_]*Mysql{ &first, &second };
    awaitDispatch(&settled_lanes, .{});
}

test {
    _ = mysql_open;
}

test "mysql encrypted-only reconnect retains the selected mode after login cleanup" {
    const url = try @import("../../mysql_url.zig").create(std.testing.allocator, "mysql://u:secret@db.example.com/db?ssl-mode=encrypted-only");
    const login = Login.of(url.options());
    url.destroy();
    try std.testing.expect(login.?.options().address.tcp_tls.trust == .encrypted_only);
}

test "mysql reconnect login owns its credentials even with ssl-ca trust" {
    var login = copied: {
        const url = try @import("../../mysql_url.zig").create(std.testing.allocator, "mysql://u:secret@db.example.com:3307/db?ssl-ca=/private/ca.pem");
        defer url.destroy();
        const login = Login.of(url.options()) orelse return error.TestUnexpectedResult;
        url.wipe();
        break :copied login;
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&login));
    const options = login.options();
    try std.testing.expectEqualStrings("db.example.com", options.address.tcp_tls.host);
    try std.testing.expectEqual(@as(u16, 3307), options.address.tcp_tls.port);
    try std.testing.expectEqualStrings("u", options.user);
    try std.testing.expectEqualStrings("secret", options.password);
    try std.testing.expectEqualStrings("db", options.database);
    try std.testing.expect(options.address.tcp_tls.trust == .system);
}

test "dispatch poll probes buffered TLS beside a lane waiting on a lock" {
    const readU64 = @import("../mysql_testing.zig").readU64;
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const port = environ.get("RUI_TEST_MYSQL_PORT") orelse {
        if ((try @import("../wire/required_engines.zig").fromEnviron(&environ)).contains(.mysql)) return error.MissingMysqlTlsPort;
        return error.SkipZigTest;
    };
    const options: wire.Options = .{
        .address = .{ .tcp_tls = .{
            .host = "127.0.0.1",
            .port = try std.fmt.parseInt(u16, port, 10),
            .trust = .{ .ca_file = environ.get("RUI_TEST_MYSQL_CA") orelse return error.MissingCa },
        } },
        .user = "root",
        .password = environ.get("RUI_TEST_MYSQL_ROOT_PASSWORD") orelse return error.MissingPassword,
        .database = "mysql",
    };
    var refusal: std.Io.Writer.Discarding = .init(&.{});
    var lane: Mysql = .{ .state = try createState(null, std.testing.io) };
    defer destroyState(lane.state);
    const connection = &lane.state.connection;
    try connection.open(options, &refusal.writer);
    defer connection.close();
    var sibling: Mysql = .{ .state = try createState(null, std.testing.io) };
    defer destroyState(sibling.state);
    const pending = &sibling.state.connection;
    try pending.open(options, &refusal.writer);
    defer pending.close();
    try connection.query("SELECT CONNECTION_ID()");
    const id = try readU64(connection);
    var buffer: [128]u8 = undefined;
    const lock = try std.fmt.bufPrint(&buffer, "SELECT GET_LOCK('dispatch-{d}', 60)", .{id});
    try connection.query(lock);
    try std.testing.expectEqual(@as(u64, 1), try readU64(connection));
    try pending.query(lock);
    try std.testing.expect(!try pending.arrived());
    var wake = try DispatchWake.init();
    defer wake.deinit();
    try connection.query("SELECT 7");
    var socket_wait: DispatchWake.Wait = .{};
    socket_wait.add(connection.fd, std.c.POLL.IN, DispatchWake.afterMs(10_000));
    try std.testing.expect(try socket_wait.poll());
    const into = connection.cipher_in[connection.cipher_len..];
    const bytes = std.c.recv(connection.fd, into.ptr, into.len, 0);
    try std.testing.expect(bytes > 0);
    connection.cipher_len += @intCast(bytes);
    const deadline = DispatchWake.afterMs(10_000);
    while (true) {
        awaitDispatch(&.{ &sibling, &lane }, wake.waitUntil(deadline));
        try std.testing.expect(DispatchWake.nowNs() < deadline);
        if (try connection.arrived()) break;
    }
    try std.testing.expect(!try pending.arrived());
    try std.testing.expectEqual(@as(u64, 7), try readU64(connection));
    try connection.query("SELECT RELEASE_ALL_LOCKS()");
    try std.testing.expectEqual(@as(u64, 1), try readU64(connection));
    try std.testing.expectEqual(@as(u64, 1), try readU64(pending));
}

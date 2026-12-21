const std = @import("std");
const Sqlite = @import("engine/Sqlite.zig");
const column_rules = @import("column_rules.zig");
const connection = @import("../connection.zig");
const schema = @import("schema.zig");
const rsql = @import("rsql.zig");
const isBounded = @import("../bounded.zig").isBounded;
pub const Mysql = @import("engine/Mysql.zig");
const wire = @import("wire/mysql_connection.zig");

pub const max_awaited = wire.Connection.max_awaited;

pub const Kind = @import("../store_target.zig").Kind;

pub const Statement = *opaque {};

pub const Control = @import("write_batch.zig").Control;

pub const ControlError = Failure;
pub const Marks = [schema.issued_identities.len]u64;
pub const issued_identities = schema.issued_identities;

pub const Failure = error{
    StoreConnectionLost,
    CommitOutcomeUnknown,
    OwnershipLost,
    GroupRolledBack,
    BindFailed,
    IntegerOutOfRange,
    StatementPrepareFailed,
    OutOfMemory,
    StatementFailed,
    CanonicalStorageFull,
    CanonicalRollbackFailed,
    CorruptStore,
    SessionOutsideLane,
    HostOutsideLane,
    ContentWriteFailed,
    ContentReadFailed,
    ContentNotFound,
    RangeOutOfBounds,
    SqliteExecFailed,
    ClockReadFailed,
    SessionPositionExhausted,
    IdentityExhausted,
    IdentityOutsideTransaction,
    IdentityReadFailed,
    TooManyPositionClaims,
    ContentNotInserted,
    ColumnRuleRefused,
    FailedAfterCommit,
};

pub const ContentRow = struct { content_id: u64, digest: [32]u8, length: u64, private: bool, form: u8, slot: u8 = 0 };

pub const ContentHost = struct {
    context: *anyopaque,
    chunk: *const fn (context: *anyopaque, id: u64, index: u64, n: usize) error{ContentWriteFailed}!*std.Io.Writer,
};

pub const Engine = union(Kind) {
    sqlite: Sqlite,
    mysql: Mysql,

    pub fn publicSelector(e: *const Engine, sqlite_selector: []const u8) []const u8 {
        return switch (e.*) {
            .sqlite => sqlite_selector,
            .mysql => |s| &s.state.store_id,
        };
    }

    pub fn serve(e: *Engine, served: *@import("../provider_route.zig").Served, gate: *const @import("../connection_pause.zig").Gate) !void {
        switch (e.*) {
            .sqlite => |*s| try s.serve(served, gate),
            .mysql => |*s| {
                s.state.served = served;
                s.state.pauses = gate.pauses;
            },
        }
    }

    pub fn prepareRollback(e: *Engine) !void {
        switch (e.*) {
            .sqlite => |*s| try s.prepareRollback(),
            .mysql => {},
        }
    }

    pub fn admissionDoublewrite(e: *const Engine) ?[]const u8 {
        return switch (e.*) {
            .sqlite => null,
            .mysql => |s| s.state.doublewrite.slice(),
        };
    }

    pub fn diagnostic(e: *Engine) @import("Store.zig").Diagnostic {
        return switch (e.*) {
            .sqlite => |*s| .{ .sqlite = s.diagnostic() },
            .mysql => |*s| .{ .mysql = s.diagnostic() },
        };
    }

    pub inline fn trackIssued(e: *Engine, next: *const Marks) void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| s.trackIssued(next),
        }
    }

    pub inline fn batches(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => true,
        };
    }

    pub inline fn contentSlot(e: *const Engine, index: u8) u8 {
        return switch (e.*) {
            .sqlite => 0,
            .mysql => index,
        };
    }

    pub inline fn noteIdentityPass(e: *Engine) void {
        if (@import("builtin").is_test) switch (e.*) {
            .sqlite => {},
            .mysql => |*s| s.noteIdentityPass(),
        };
    }

    pub inline fn fits(e: *Engine, comptime S: type, args: *const S.Args, now: i64, may_stream: bool) Failure!bool {
        return switch (e.*) {
            .sqlite => true,
            .mysql => |*s| s.fits(S, args, now, may_stream),
        };
    }

    pub inline fn startPass(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.startPass(),
        }
    }

    pub inline fn sendPass(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.sendPass(),
        }
    }

    pub inline fn answered(e: *Engine) Failure!bool {
        return switch (e.*) {
            .sqlite => true,
            .mysql => |*s| s.answered(),
        };
    }

    pub inline fn socket(e: *const Engine) ?std.c.fd_t {
        return switch (e.*) {
            .sqlite => null,
            .mysql => |*s| s.socket(),
        };
    }

    pub inline fn awaitAnswer(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.awaitAnswer(),
        }
    }

    pub inline fn receivePass(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.receivePass(),
        }
    }

    pub inline fn finishPass(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.finishPass(),
        }
    }

    pub inline fn groupBytes(e: *const Engine) u64 {
        return switch (e.*) {
            .sqlite => 0,
            .mysql => |*s| s.groupBytes(),
        };
    }

    pub inline fn commitArmed(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.commitArmed(),
        };
    }

    pub inline fn commitSent(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.commitSent(),
        };
    }

    pub inline fn fenceAfterCommit(e: *Engine) Failure {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.fenceAfterCommit(),
        };
    }

    pub inline fn boundWrite(e: *Engine, comptime S: type, rows: u64) void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| s.boundWrite(S, rows),
        }
    }

    pub inline fn guardRows(e: *Engine, comptime relation: []const u8, rows: u64) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.guardRows(relation, rows),
        };
    }

    pub inline fn stepRowGuard(e: *Engine) Failure!bool {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.stepRowGuard(),
        };
    }

    pub inline fn keepCommitOut(e: *Engine) void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| s.keepCommitOut(),
        }
    }

    pub inline fn commitKeptOut(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.commitKeptOut(),
        };
    }

    pub inline fn commitFits(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => true,
            .mysql => |*s| s.commitFits(),
        };
    }

    pub inline fn appendCommit(e: *Engine) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.appendCommit(),
        };
    }

    pub inline fn markTail(e: *Engine) void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| s.markTail(),
        }
    }

    pub inline fn dropTail(e: *Engine) void {
        switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.dropTail(),
        }
    }

    pub inline fn excusesFailure(e: *const Engine, failure: anyerror) bool {
        return switch (e.*) {
            .sqlite => false,
            .mysql => |*s| s.excusesFailure(failure),
        };
    }

    pub inline fn stepCommit(e: *Engine) Failure!void {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.stepCommit(),
        };
    }

    pub inline fn settleCommit(e: *Engine) Failure!void {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.settleCommit(),
        };
    }

    pub inline fn discardBatch(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.discardBatch(),
        }
    }

    pub inline fn statementFor(e: *Engine, comptime S: type, comptime one: bool) Failure!?Statement {
        if (one) return try e.sqlite.statementForOne(S);
        return switch (e.*) {
            .sqlite => |*s| try s.statementFor(S),
            .mysql => null,
        };
    }

    pub inline fn bind(e: *Engine, statement: ?Statement, comptime S: type, args: anytype, now: i64) Failure!void {
        if (@TypeOf(args.*) != S.Args) {
            comptime std.debug.assert(@TypeOf(args.*) == S.Args.Row and S.bound_columns.len == 0);
            return Sqlite.bindOne(statement, S, args, now);
        }
        try admit(S, args);
        return switch (e.*) {
            .sqlite => Sqlite.bind(statement, S, args, now),
            .mysql => |*s| s.bind(S, args, now),
        };
    }

    pub inline fn discard(e: *Engine, statement: ?Statement) void {
        switch (e.*) {
            .sqlite => Sqlite.discard(statement),
            .mysql => |*s| s.discard(statement),
        }
    }

    pub inline fn nextRow(e: *Engine, statement: ?Statement) Failure!bool {
        return switch (e.*) {
            .sqlite => Sqlite.nextRow(statement),
            .mysql => |*s| s.nextRow(),
        };
    }

    pub inline fn decodeRow(e: *Engine, comptime Row: type, statement: ?Statement, row: *Row, heads: ?*rsql.HeadsRead) Failure!void {
        return switch (e.*) {
            .sqlite => Sqlite.decodeRow(Row, statement, row, heads),
            .mysql => |*s| s.decodeRow(Row, row, heads),
        };
    }

    pub inline fn stepWrite(e: *Engine, statement: ?Statement) Failure!u64 {
        return switch (e.*) {
            .sqlite => |*s| s.stepWrite(statement),
            .mysql => |*s| s.stepWrite(),
        };
    }

    pub inline fn endStatement(e: *Engine, statement: ?Statement) void {
        switch (e.*) {
            .sqlite => Sqlite.endStatement(statement),
            .mysql => |*s| s.endStatement(),
        }
    }

    pub inline fn queuePayload(e: *Engine, content_id: u64, bytes: []const u8, host: anytype) void {
        switch (e.*) {
            .sqlite => |*s| s.queuePayload(content_id, bytes, host),
            .mysql => |*s| s.queuePayload(content_id, bytes, host),
        }
    }

    pub inline fn stepPayload(e: *Engine, content_id: u64, bytes: []const u8) Failure!void {
        return switch (e.*) {
            .sqlite => |*s| s.writePayload(content_id, bytes),
            .mysql => unreachable,
        };
    }

    pub inline fn chunkFits(e: *Engine, id: u64, index: u64, n: usize, now: i64) bool {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.chunkFits(id, index, n, now),
        };
    }

    pub inline fn beginChunk(e: *Engine, id: u64, index: u64, now: i64) Failure!*std.Io.Writer {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.beginChunk(id, index, now),
        };
    }

    pub inline fn beginHead(e: *Engine, row: *const ContentRow, now: i64) Failure!*std.Io.Writer {
        return switch (e.*) {
            .sqlite => unreachable,
            .mysql => |*s| s.beginHead(row, now),
        };
    }

    pub inline fn sendRaw(e: *Engine, content_id: u64, offset: u64, length: usize) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.sendRaw(content_id, offset, length),
        }
    }

    pub inline fn rawAnswered(e: *Engine) Failure!bool {
        return switch (e.*) {
            .sqlite => true,
            .mysql => |*s| s.rawAnswered(),
        };
    }

    pub inline fn awaitRaw(e: *Engine) Failure!void {
        switch (e.*) {
            .sqlite => {},
            .mysql => |*s| try s.awaitRaw(),
        }
    }

    pub inline fn receiveRaw(e: *Engine, content_id: u64, offset: u64, destination: []u8) Failure!void {
        return switch (e.*) {
            .sqlite => |*s| s.readRaw(content_id, offset, destination),
            .mysql => |*s| s.receiveRaw(offset, destination),
        };
    }

    pub inline fn openSink(e: *Engine, content_id: u64, length: u64, host: ContentHost) Failure!ContentSink {
        return switch (e.*) {
            .sqlite => |*s| .{ .sqlite = try s.openSink(content_id, length) },
            .mysql => |*s| .{ .mysql = try s.openSink(content_id, length, host) },
        };
    }

    pub inline fn dataVersion(e: *Engine) Failure!u32 {
        return switch (e.*) {
            .sqlite => |*s| s.dataVersion(),
            .mysql => 0,
        };
    }

    pub inline fn walForSyncing(e: *Engine) ?std.posix.fd_t {
        return switch (e.*) {
            .sqlite => |*s| s.openWal() catch null,
            .mysql => null,
        };
    }

    pub inline fn syncWal(e: *Engine) Failure!void {
        return switch (e.*) {
            .sqlite => |*s| s.syncWal(),
            .mysql => {},
        };
    }

    pub inline fn control(e: *Engine, comptime which: Control) ControlError!void {
        return switch (e.*) {
            .sqlite => |*s| s.control(which),
            .mysql => |*s| s.control(which),
        };
    }

    pub inline fn inTransaction(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => |*s| s.inTransaction(),
            .mysql => |*s| s.inTransaction(),
        };
    }

    pub inline fn inWriteTransaction(e: *const Engine) bool {
        return switch (e.*) {
            .sqlite => |*s| s.inWriteTransaction(),
            .mysql => |*s| s.inWriteTransaction(),
        };
    }

    pub fn lastError(e: *const Engine) Mysql.ServerErrorText {
        return switch (e.*) {
            .sqlite => .{},
            .mysql => |*s| s.lastError(),
        };
    }

    pub inline fn totalChanges(e: *const Engine) i64 {
        return switch (e.*) {
            .sqlite => |*s| s.totalChanges(),
            .mysql => |*s| s.totalChanges(),
        };
    }

    pub inline fn releaseEntry(e: *Engine) void {
        switch (e.*) {
            .sqlite => |*s| s.releaseEntry(),
            .mysql => |*s| s.releaseEntry(),
        }
    }

    pub inline fn releaseUnusedMemory(e: *Engine, comptime statements: anytype) void {
        switch (e.*) {
            .sqlite => |*s| s.releaseUnusedMemory(statements),
            .mysql => {},
        }
    }

    pub inline fn close(e: *Engine) error{StoreCloseFailed}!void {
        return switch (e.*) {
            .sqlite => |*s| s.close(),
            .mysql => |*s| s.close(),
        };
    }
};

pub fn awaitAnyFailure(lanes: []const *Engine) ?usize {
    var mysql: [max_awaited]*Mysql = undefined;
    for (lanes, mysql[0..lanes.len]) |lane, *slot| slot.* = switch (lane.*) {
        .mysql => |*s| s,
        .sqlite => unreachable,
    };
    const settled = Mysql.awaitAny(mysql[0..lanes.len]);
    return if (settled.failure != null) settled.lane else null;
}

pub const Member = struct {
    context: *anyopaque,
    advance: *const fn (*anyopaque) bool,
    answered: *const fn (*anyopaque) bool,
    awaitAnswer: *const fn (*anyopaque) void,
    lane: *Engine,

    pub fn of(comptime R: type, resumable: *R, lane: *Engine) Member {
        const Adapter = struct {
            fn advance(context: *anyopaque) bool {
                const self: *R = @ptrCast(@alignCast(context));
                return self.settled();
            }

            fn answered(context: *anyopaque) bool {
                const self: *R = @ptrCast(@alignCast(context));
                return self.answered();
            }

            fn awaitAnswer(context: *anyopaque) void {
                const self: *R = @ptrCast(@alignCast(context));
                self.awaitAnswer();
            }
        };
        return .{
            .context = resumable,
            .advance = &Adapter.advance,
            .answered = &Adapter.answered,
            .awaitAnswer = &Adapter.awaitAnswer,
            .lane = lane,
        };
    }
};

pub fn driveSet(members: []const Member) void {
    driveSetWith(members, awaitAnyFailure);
}

pub var testing_widest: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {};

pub fn driveSetWith(members: []const Member, wait: *const fn ([]const *Engine) ?usize) void {
    std.debug.assert(members.len > 0 and members.len <= max_awaited);
    if (comptime @import("builtin").is_test) testing_widest = @max(testing_widest, members.len);
    for (members, 0..) |first, i| for (members[0..i]) |earlier| std.debug.assert(earlier.lane != first.lane);
    var unfinished: [max_awaited]Member = undefined;
    @memcpy(unfinished[0..members.len], members);
    var count = members.len;
    while (count > 0) {
        var answered = false;
        var index: usize = 0;
        while (index < count) {
            const m = unfinished[index];
            if (m.advance(m.context)) {
                count -= 1;
                unfinished[index] = unfinished[count];
            } else {
                answered = answered or m.answered(m.context);
                index += 1;
            }
        }
        if (count == 0 or answered) continue;
        if (count == 1) {
            unfinished[0].awaitAnswer(unfinished[0].context);
            continue;
        }
        var lanes: [max_awaited]*Engine = undefined;
        for (unfinished[0..count], lanes[0..count]) |m, *slot| slot.* = m.lane;
        if (wait(lanes[0..count])) |failed| unfinished[failed].awaitAnswer(unfinished[failed].context);
    }
}

pub const ContentSink = union(Kind) {
    sqlite: Sqlite.ContentSink,
    mysql: Mysql.ContentSink,

    pub inline fn write(sink: ContentSink, bytes: []const u8, offset: u64) error{ ContentWriteFailed, ContentTooLarge }!void {
        return switch (sink) {
            .sqlite => |s| s.write(bytes, offset),
            .mysql => |s| s.write(bytes, offset),
        };
    }

    pub inline fn close(sink: ContentSink) void {
        switch (sink) {
            .sqlite => |s| s.close(),
            .mysql => |s| s.close(),
        }
    }
};

pub inline fn admit(comptime S: type, args: *const S.Args) error{ColumnRuleRefused}!void {
    if (comptime !@hasDecl(S, "bound_columns")) return;
    const info = @typeInfo(S.Args).@"struct";
    inline for (S.bound_columns) |bound| {
        const column = comptime schema.columnOf(bound.table, bound.column);
        const name = info.field_names[bound.arg - 1];
        const Field = info.field_types[bound.arg - 1];
        if (valueOf(Field, &@field(args, name))) |value| {
            if (!column_rules.accepts(column, value)) return error.ColumnRuleRefused;
        }
    }
    if (comptime !S.guarded) try admitRow(S, args);
}

fn admitRow(comptime S: type, args: *const S.Args) error{ColumnRuleRefused}!void {
    if (comptime S.bound_columns.len == 0) return;
    const table = comptime tableNamed(S.bound_columns[0].table);
    const names = comptime blk: {
        var out: [S.bound_columns.len][]const u8 = undefined;
        for (S.bound_columns, 0..) |bound, at| out[at] = bound.column;
        break :blk out;
    };
    const info = @typeInfo(S.Args).@"struct";
    var values: [names.len]?column_rules.Value = undefined;
    inline for (S.bound_columns, 0..) |bound, at| {
        values[at] = valueOf(info.field_types[bound.arg - 1], &@field(args, info.field_names[bound.arg - 1]));
    }
    if (!column_rules.acceptsRow(table, &names, &values)) return error.ColumnRuleRefused;
}

fn tableNamed(comptime name: []const u8) schema.Table {
    comptime {
        @setEvalBranchQuota(100_000);
        for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) return table;
        @compileError("engine: no table named " ++ name);
    }
}

fn valueOf(comptime T: type, value: *const T) ?column_rules.Value {
    if (T == []const u8) return .{ .octets = value.* };
    if (T == rsql.Bytes) return .{ .octets = value.bytes };
    if (T == rsql.Positive) return .{ .int = std.math.cast(i64, @backingInt(value.*)) orelse std.math.maxInt(i64) };
    if (T == rsql.SessionHead) return null;
    if (T == connection.Name) return .{ .octets = value.slice() };
    if (comptime isBounded(T)) return .{ .octets = value.slice() };
    return switch (@typeInfo(T)) {
        .optional => |optional| if (value.*) |*present| valueOf(optional.child, present) else .null,
        .bool => .{ .int = @intFromBool(value.*) },
        .int => .{ .int = std.math.cast(i64, value.*) orelse std.math.maxInt(i64) },
        .@"enum" => .{ .octets = @tagName(value.*) },
        .array => |array| if (array.child == u8) .{ .octets = value } else @compileError("rsql: an Args array is [n]u8"),
        else => @compileError("rsql: " ++ @typeName(T) ++ " is not a typed statement value"),
    };
}

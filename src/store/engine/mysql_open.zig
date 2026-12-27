const std = @import("std");
const wire = @import("../wire/mysql_connection.zig");
const rows = @import("../mysql_row.zig");
const literal = @import("../mysql_literal.zig");
const schema = @import("../schema.zig");
const store_path = @import("../../store_path.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const policy = @import("mysql_refusal.zig");

pub const Lane = u8;

const lane_owner_sql = "SELECT s.epoch,l.commit_seq FROM store s JOIN store_lane l ON l.lane=";

pub const Options = struct {
    database: []const u8,
    found_schema_version: ?*u32 = null,
    count: u8 = 1,
};
pub const State = struct {
    epoch: u64,
    commit_seq: u64,
    connection_id: u64,
    doublewrite: Bounded(32),
    store_id: [2 * schema.store_id_bytes]u8,
};
const FactsRow = struct {
    version: Bounded(128),
    version_comment: Bounded(256),
    read_only: bool,
    super_read_only: bool,
    flush: u64,
    sync: u64,
    bin: bool,
    bin_format: Bounded(32),
    doublewrite: Bounded(32),
    max_allowed_packet: u64,
    database: Bounded(64),
    connection_id: u64,
};

const session_settings = schema.mysql_session ++ ";";

pub fn open(conn: *wire.Connection, io: std.Io, options: Options, selector: []const u8) !State {
    errdefer closeOwned(conn);
    if (policy.namesRefusal(options.database, selector)) |failure| return failure;
    const facts = try admit(conn, options.database, 0);

    try conn.query("SELECT CAST(format AS CHAR),store_id,store_selector FROM store WHERE slot=1;" ++ comptime schema.catalogSql("DATABASE()"));
    const StoreRow = struct { format: Bounded(20), store_id: Bounded(store_path.max_bytes), store_selector: Bounded(store_path.max_bytes) };
    var store_columns = columns(StoreRow, conn) catch |err| return if (err == error.StoreSchemaMissing) olderFormat(conn, options) else err;
    var store_id: [2 * schema.store_id_bytes]u8 = undefined;
    var found_row = false;
    while (try nextRow(conn)) {
        var row: StoreRow = undefined;
        rows.decodeRow(StoreRow, &store_columns, conn, &row) catch |err| return if (err == error.CorruptStore) error.WrongStoreIdentity else err;
        const format = policy.storeRow(.{ .format = row.format.slice(), .store_id = row.store_id.slice(), .selector_matches = row.store_selector.eql(selector) }, schema.schema_version);
        if (options.found_schema_version) |out| if (format.found) |found| {
            out.* = found;
        };
        if (format.refusal) |failure| return failure;
        store_id = row.store_id.slice()[0..store_id.len].*;
        found_row = true;
    }
    const Catalog = struct { line: Bounded(2048) };
    var catalog_columns = try columns(Catalog, conn);
    var digest: u64 = 0;
    while (try nextRow(conn)) {
        var entry: Catalog = undefined;
        try rows.decodeRow(Catalog, &catalog_columns, conn, &entry);
        digest +%= schema.catalogLineDigest(entry.line.slice());
    }
    if (!schema.catalogAdmits(digest)) return error.StoreCatalogMismatch;

    const extra_lanes = options.count > 1;
    const batch = conn.batch();
    try batch.writeAll("START TRANSACTION;");
    if (!found_row) {
        store_id = schema.drawStoreId(io);
        try schema.writeStoreRow(batch, &store_id, selector);
        try batch.writeAll("UPDATE provider_model_fact SET generation=0;");
    }
    try batch.writeAll("UPDATE store SET epoch=epoch+1 WHERE slot=1;");
    if (extra_lanes) try schema.writeExtraLanes(batch, options.count);
    try batch.writeAll("UPDATE action_operation SET sender_handle=NULL WHERE sender_handle IS NOT NULL;" ++ lane_owner_sql ++ "0 WHERE s.slot=1;COMMIT");
    try conn.sendBatch();
    try expectOk(conn);
    if (!found_row) for (0..4) |_| try expectOk(conn);
    const updated = try expectOkCount(conn);
    if (extra_lanes) try expectOk(conn);
    if (updated != 1) return error.OwnershipLost;
    try expectOk(conn);
    const owner = try one(struct { epoch: u64, commit_seq: u64 }, conn);
    if (owner.epoch == 0) return error.CorruptStore;
    expectOk(conn) catch return error.CommitOutcomeUnknown;
    if (!conn.isReady()) return error.ProtocolViolation;
    return .{ .epoch = owner.epoch, .commit_seq = owner.commit_seq, .connection_id = facts.connection_id, .doublewrite = facts.doublewrite, .store_id = store_id };
}

pub fn join(conn: *wire.Connection, database: []const u8, lane: Lane, store_id: *const [2 * schema.store_id_bytes]u8, epoch: u64) !State {
    errdefer closeOwned(conn);
    const facts = try admit(conn, database, lane);
    const w = conn.batch();
    try w.print("SELECT s.store_id,s.epoch,l.commit_seq FROM store s JOIN store_lane l ON l.lane={d} WHERE s.slot=1", .{lane});
    try conn.sendBatch();
    const owner = try one(struct { store_id: Bounded(2 * schema.store_id_bytes), epoch: u64, commit_seq: u64 }, conn);
    if (!std.mem.eql(u8, owner.store_id.slice(), store_id)) return error.WrongStoreIdentity;
    if (owner.epoch != epoch) return error.OwnershipLost;
    if (!conn.isReady()) return error.ProtocolViolation;
    return .{ .epoch = epoch, .commit_seq = owner.commit_seq, .connection_id = facts.connection_id, .doublewrite = facts.doublewrite, .store_id = store_id.* };
}

fn admit(conn: *wire.Connection, database: []const u8, lane: Lane) !FactsRow {
    conn.useSettings(session_settings);
    const w = conn.batch();
    try w.writeAll(facts_sql ++ ";SELECT GET_LOCK(");
    try lockName(w, database, lane);
    try w.print(",{d})", .{dying_holder_patience_s});
    try conn.sendBatch();
    const facts = try one(FactsRow, conn);
    const lock = try one(struct { acquired: ?u64 }, conn);
    if (!facts.database.eql(database)) return error.WrongStoreIdentity;
    if (policy.lockRefusal(lock.acquired)) |failure| return failure;
    conn.limitBatch(facts.max_allowed_packet);
    if (refusal(&facts)) |failure| return failure;
    return facts;
}

fn olderFormat(conn: *wire.Connection, options: Options) anyerror {
    try conn.query("SELECT meta_value FROM store_meta WHERE meta_key='format'");
    const row = one(struct { value: Bounded(32) }, conn) catch |err| return if (err == error.CorruptStore) error.StoreSchemaMissing else err;
    const format = policy.metaFormat(row.value.slice(), schema.schema_version);
    if (options.found_schema_version) |out| if (format.found) |found| {
        out.* = found;
    };
    return format.refusal;
}

const facts_sql = "SELECT @@version,@@version_comment,@@global.read_only,@@global.super_read_only,@@global.innodb_flush_log_at_trx_commit,@@global.sync_binlog,@@global.log_bin,@@global.binlog_format,@@global.innodb_doublewrite,@@max_allowed_packet,DATABASE(),CONNECTION_ID()";

fn refusal(facts: *const FactsRow) ?policy.StartError {
    return policy.refusal(.{
        .server_version = facts.version.slice(),
        .version_comment = facts.version_comment.slice(),
        .read_only = facts.read_only,
        .super_read_only = facts.super_read_only,
        .innodb_flush_log_at_trx_commit = facts.flush,
        .sync_binlog = facts.sync,
        .log_bin = facts.bin,
        .binlog_format = facts.bin_format.slice(),
        .doublewrite = facts.doublewrite.slice(),
    });
}

pub fn releaseLock(conn: *wire.Connection) void {
    while (!conn.isReady()) _ = conn.next() catch return;
    if (conn.batchLen() != 0) return;
    conn.batch().writeAll("DO RELEASE_ALL_LOCKS()") catch return;
    conn.sendBatch() catch return;
    _ = conn.next() catch {};
}

pub fn closeOwned(conn: *wire.Connection) void {
    releaseLock(conn);
    conn.close();
}

const Owner = @import("mysql_commit.zig").Owner;

pub const Reclaim = struct {
    database: []const u8,
    store_id: *const [2 * schema.store_id_bytes]u8,
    lane: Lane,
    epoch: u64,
    predecessor: *u64,
    candidate: u64 = undefined,
    round: enum { inspect, exclude, verify, acquire } = .inspect,
    waited_ms: u32 = 0,

    pub fn write(self: Reclaim, conn: *wire.Connection) !void {
        if (self.round == .inspect) conn.useSettings(session_settings);
        const w = conn.batch();
        switch (self.round) {
            .inspect => {
                try w.writeAll(facts_sql ++ ";SELECT IS_USED_LOCK(");
                try lockName(w, self.database, self.lane);
                try w.writeAll(");SELECT epoch,store_id FROM store WHERE slot=1");
            },
            .exclude, .verify => {
                if (self.round == .exclude) try w.print("KILL {d};", .{self.predecessor.*});
                try w.writeAll("SELECT IS_USED_LOCK(");
                try lockName(w, self.database, self.lane);
                try w.writeByte(')');
            },
            .acquire => {
                try w.writeAll("SELECT GET_LOCK(");
                try lockName(w, self.database, self.lane);
                try w.print(",{d});SELECT s.store_id,s.epoch,l.commit_seq FROM store s JOIN store_lane l ON l.lane={d} WHERE s.slot=1", .{ reclaim_lock_wait_s, self.lane });
            },
        }
    }

    pub fn receive(self: *Reclaim, conn: *wire.Connection) !?Owner {
        switch (self.round) {
            .inspect => {
                const facts = try one(FactsRow, conn);
                const holder = try one(struct { id: ?u64 }, conn);
                const before = try one(struct { epoch: u64, store_id: Bounded(2 * schema.store_id_bytes) }, conn);
                if (!facts.database.eql(self.database) or !before.store_id.eql(self.store_id)) return error.WrongStoreIdentity;
                if (refusal(&facts)) |failure| return failure;
                if (before.epoch != self.epoch) return error.OwnershipLost;
                conn.limitBatch(facts.max_allowed_packet);
                self.candidate = facts.connection_id;
                try self.inspectHolder(holder.id);
            },
            .exclude, .verify => {
                if (self.round == .exclude) switch (try conn.next()) {
                    .ok => {},
                    .err => |err| {
                        if (err.code != 1094) return serverError(err.code);
                        try self.inspectHolder(self.predecessor.*);
                        return null;
                    },
                    else => return error.ProtocolViolation,
                };
                const holder = try one(struct { id: ?u64 }, conn);
                try self.inspectHolder(holder.id);
            },
            .acquire => {
                const lock = try one(struct { acquired: ?u64 }, conn);
                const owner = try one(struct { store_id: Bounded(2 * schema.store_id_bytes), epoch: u64, commit_seq: u64 }, conn);
                if (policy.lockRefusal(lock.acquired)) |failure| return failure;
                if (!owner.store_id.eql(self.store_id)) return error.WrongStoreIdentity;
                return .{ .epoch = owner.epoch, .commit_seq = owner.commit_seq };
            },
        }
        return null;
    }

    fn inspectHolder(self: *Reclaim, holder: ?u64) !void {
        if (holder) |session| {
            if (session != self.predecessor.*) return error.StoreLocked;
            self.round = switch (self.round) {
                .inspect => .exclude,
                .exclude => .verify,
                .verify => if (self.waited_ms < release_limit_ms) .verify else return error.PredecessorPending,
                .acquire => unreachable,
            };
        } else {
            self.predecessor.* = self.candidate;
            self.round = .acquire;
        }
    }

    pub fn releaseWait(self: *Reclaim) ?u32 {
        if (self.round != .verify) return null;
        const delay = std.math.clamp(self.waited_ms, first_release_check_ms, release_limit_ms - self.waited_ms);
        self.waited_ms += delay;
        return delay;
    }
};

const first_release_check_ms = 4;
const release_limit_ms = 1024;

const reclaim_lock_wait_s = 10;

// MySQL: a killed client keeps its locks until the server notices the closed connection.
const dying_holder_patience_s = 2;

// MySQL: lock names are at most 64 characters, as are database names.
pub fn lockName(w: *std.Io.Writer, database: []const u8, lane: Lane) !void {
    if (lane == 0) return text(w, database);
    try w.writeAll("SHA2(CONCAT(");
    try text(w, database);
    try w.print(",'#{d}'),224)", .{lane});
}

fn text(w: *std.Io.Writer, value: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(value)) return error.WrongStoreIdentity;
    try w.writeAll("_utf8mb4 X'");
    try literal.writeHex(w, value);
    try w.writeAll("' COLLATE utf8mb4_0900_bin");
}

fn serverError(code: u16) anyerror {
    if (wire.accessDenied(code)) return error.LoginRefused;
    return switch (code) {
        1146 => error.StoreSchemaMissing,
        1114, 1021 => error.CanonicalStorageFull,
        else => error.StatementFailed,
    };
}

fn columns(comptime Row: type, conn: *wire.Connection) !rows.Columns(Row) {
    return switch (try conn.next()) {
        .columns => |n| try rows.readColumns(Row, conn, n),
        .err => |err| serverError(err.code),
        else => error.ProtocolViolation,
    };
}

fn nextRow(conn: *wire.Connection) !bool {
    return switch (try conn.next()) {
        .row => true,
        .rows_end => false,
        .err => |err| serverError(err.code),
        else => error.ProtocolViolation,
    };
}

fn one(comptime Row: type, conn: *wire.Connection) !Row {
    const cols = try columns(Row, conn);
    if (!try nextRow(conn)) return error.CorruptStore;
    var row: Row = undefined;
    try rows.decodeRow(Row, &cols, conn, &row);
    if (try nextRow(conn)) return error.CorruptStore;
    return row;
}

fn expectOkCount(conn: *wire.Connection) !u64 {
    return switch (try conn.next()) {
        .ok => |ok| ok.affected_rows,
        .err => |err| serverError(err.code),
        else => error.ProtocolViolation,
    };
}

fn expectOk(conn: *wire.Connection) !void {
    _ = try expectOkCount(conn);
}

test "store.mysql open access denials keep the login refusal" {
    for ([_]u16{ 1044, 1045, 1130, 1698, 1142, 1143 }) |code| {
        try std.testing.expectEqual(error.LoginRefused, serverError(code));
    }
    for ([_]u16{ 1251, 1524, 1040, 1129 }) |code| {
        try std.testing.expectEqual(error.StatementFailed, serverError(code));
    }
    try std.testing.expectEqual(error.CanonicalStorageFull, serverError(1114));
    try std.testing.expectEqual(error.CanonicalStorageFull, serverError(1021));
    try std.testing.expectEqual(error.StoreSchemaMissing, serverError(1146));
    try std.testing.expectEqual(error.StatementFailed, serverError(9999));
}

test "L1 L10 lane lock names differ between lane 0 and lane 1" {
    var first: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer first.deinit();
    var second: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer second.deinit();
    try lockName(&first.writer, "rui_test", 0);
    try lockName(&second.writer, "rui_test", 1);
    try std.testing.expect(!std.mem.eql(u8, first.written(), second.written()));
}

test "reclaim remembers the possible lock owner across a lost GET_LOCK reply" {
    var predecessor: u64 = 1;
    var request: Reclaim = .{ .database = "db", .store_id = undefined, .lane = 1, .epoch = 4, .predecessor = &predecessor, .candidate = 2 };
    try request.inspectHolder(null);
    try std.testing.expectEqual(2, predecessor);
    request.round = .inspect;
    request.candidate = 3;
    try std.testing.expectError(error.StoreLocked, request.inspectHolder(1));
    try request.inspectHolder(2);
    try request.inspectHolder(2);
    try std.testing.expect(request.round == .verify);
    try std.testing.expectError(error.StoreLocked, request.inspectHolder(4));
    for ([_]u32{ 4, 4, 8, 16, 32, 64, 128, 256, 512 }) |delay| {
        try request.inspectHolder(2);
        try std.testing.expectEqual(delay, request.releaseWait());
    }
    try std.testing.expectError(error.PredecessorPending, request.inspectHolder(2));
    try std.testing.expectEqual(2, predecessor);
    try request.inspectHolder(null);
    try std.testing.expectEqual(3, predecessor);
}

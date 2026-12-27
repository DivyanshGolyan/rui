const std = @import("std");
pub const Store = @import("Store.zig").Store;
const Target = @import("Store.zig").Target;
const testing = @import("testing.zig");
const engineOf = testing.engineOf;
const schema = @import("schema.zig");
const validStoreId = @import("../store_id.zig").valid;
const sqlite = @import("sqlite.zig");
const wire = @import("wire/mysql_connection.zig");
const mysql_open = @import("engine/mysql_open.zig");
const literal = @import("mysql_literal.zig");
const rows = @import("mysql_row.zig");
const Bounded = @import("../bounded.zig").Bounded;
const rsql = @import("rsql.zig");
const protocol = @import("../protocol.zig");
const change_ring = @import("../change_ring.zig");
const historical_domain = @import("domain/historical.zig");
const os = @import("os");
const dialect = @import("mysql_dialect_check.zig");
const action_domain = @import("domain/action.zig");
const ActionSettlement = action_domain.ActionSettlement;
const action_tests = @import("tests/action.zig");
pub var mutex: std.Io.Mutex = .init;
var root: wire.Connection = undefined;
var opened = false;
const Database = struct {
    name: [40]u8,
    path: []u8,
    dirty: bool = false,
};
var databases: std.ArrayList(Database) = .empty;

pub fn available() !bool {
    return (try dialect.rootConfig()) != null;
}

const root_setup = [_][]const u8{ schema.mysql_session, "SET SESSION sql_log_bin=0" };

pub fn connection() !*wire.Connection {
    if (!opened) try openRoot(&root_setup);
    return &root;
}

fn openRoot(setup: []const []const u8) !void {
    const config = try dialect.rootConfig() orelse return error.MysqlRequired;
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try root.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = "mysql" }, &refusal.writer);
    opened = true;
    for (setup) |sql| try run(sql);
}

fn closeRoot() void {
    root.close();
    opened = false;
}

fn drain(source: anytype, changes: ?*i64) !void {
    var failed = false;
    while (!source.isReady()) switch (try source.next()) {
        .ok => |ok| if (changes) |count| {
            count.* +|= @intCast(@min(ok.affected_rows, std.math.maxInt(i64)));
        },
        .err => |err| {
            std.debug.print("MySQL fixture error {d}: {s}\n", .{ err.code, err.message });
            failed = true;
        },
        else => {},
    };
    if (failed) return error.MysqlFixtureFailed;
}

fn drainAfterFailure() void {
    while (!root.isReady()) _ = root.next() catch return;
}

fn run(sql: []const u8) !void {
    try root.query(sql);
    try drain(&root, null);
}

pub fn takes(sql: []const u8) !bool {
    _ = try connection();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try root.query(sql);
    var refused = false;
    while (!root.isReady()) switch (try root.next()) {
        .err => refused = true,
        else => {},
    };
    return !refused;
}

pub fn database(storage: *Store) []const u8 {
    return std.mem.sliceTo(&engineOf(storage.testingLane()).mysql.state.testing_database, 0);
}

fn use(storage: *Store) !void {
    _ = try connection();
    var buffer: [80]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{database(storage)}));
}

pub var neighbours: ?*Store = null;

pub fn acquireDatabase(path: []const u8, io: std.Io) ![40]u8 {
    return acquire(path, io, neighbours);
}

fn acquire(path: []const u8, io: std.Io, seed: ?*Store) ![40]u8 {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = try connection();
    for (databases.items) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry.name;
    }
    const owned_path = try std.heap.page_allocator.dupe(u8, path);
    errdefer std.heap.page_allocator.free(owned_path);
    var buffer: [512]u8 = undefined;
    for (databases.items) |*entry| {
        if (entry.dirty) continue;
        if (std.Io.Dir.cwd().access(io, entry.path, .{})) |_| {
            continue;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const database_name = std.mem.sliceTo(&entry.name, 0);
        if (!try lanesFree(database_name)) continue;
        entry.dirty = true;
        try empty(database_name);
        if (seed) |source| try copy(source, database_name, path);
        std.heap.page_allocator.free(entry.path);
        entry.path = owned_path;
        entry.dirty = false;
        return entry.name;
    }
    try databases.ensureUnusedCapacity(std.heap.page_allocator, 1);
    const hash = std.hash.Wyhash.hash(0, path);
    var fresh_name: [40]u8 = @splat(0);
    const name = try std.fmt.bufPrint(fresh_name[0..39], "rui_test_{x:0>16}", .{hash});
    try run(try std.fmt.bufPrint(&buffer, "CREATE DATABASE IF NOT EXISTS {s};USE {s}", .{ name, name }));
    try root.query("SHOW TABLES");
    var exists = false;
    while (!root.isReady()) switch (try root.next()) {
        .row => exists = true,
        .err => return error.MysqlFixtureFailed,
        else => {},
    };
    if (!exists) {
        const objects = if (schema.testingNeighbours()) comptime schema.plainObjects(.mysql) else comptime schema.objects(.mysql);
        for (objects) |object| try run(object.sql);
        try installFixture(name);
    }
    if (seed) |source| try copy(source, name, path);
    databases.appendAssumeCapacity(.{ .name = fresh_name, .path = owned_path });
    return fresh_name;
}

pub fn forkCurrent(source: *Store, tmp: *std.testing.TmpDir, io: std.Io) ![40]u8 {
    var path_buffer: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const name_buffer = try acquire(path_buffer[0..length], io, null);
    const name = std.mem.sliceTo(&name_buffer, 0);
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        try copy(source, name, null);
    }
    return name_buffer;
}

fn copy(source: *Store, name: []const u8, selector: ?[]const u8) !void {
    {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        try text.writer.print("USE {s};SET foreign_key_checks=0;START TRANSACTION;", .{name});
        for (schema.tables) |table| {
            if (!table.engines.on(.mysql)) continue;
            var columns: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer columns.deinit();
            for (table.columns) |column| {
                if (!column.engines.on(.mysql)) continue;
                if (columns.written().len != 0) try columns.writer.writeByte(',');
                try columns.writer.print("`{s}`", .{column.name});
            }
            try text.writer.print("INSERT INTO `{s}` ({s}) SELECT {s} FROM `{s}`.`{s}`;", .{ table.name, columns.written(), columns.written(), database(source), table.name });
        }
        try text.writer.print("DELETE FROM {s}_oracle.touched_oracle;COMMIT;SET foreign_key_checks=1", .{name});
        errdefer run("ROLLBACK;SET foreign_key_checks=1") catch @panic("could not restore the MySQL fixture session");
        try run(text.written());
    }
    if (selector) |path| {
        try send("UPDATE store SET store_selector=?1", .{path});
        try drain(&root, null);
    }
}

fn installFixture(name: []const u8) !void {
    var buffer: [512]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    try run(try std.fmt.bufPrint(&buffer, "DROP DATABASE IF EXISTS {s}_oracle", .{name}));
    try run(try std.fmt.bufPrint(&buffer, "CREATE DATABASE {s}_oracle;CREATE TABLE {s}_oracle.touched_oracle" ++ dialect.touch_oracle_definition, .{ name, name }));
    inline for (comptime sqlite.touchOracleTriggers(.mysql, "ORACLE.touched_oracle")) |sql| {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        var rest: []const u8 = sql;
        while (std.mem.indexOf(u8, rest, "ORACLE")) |offset| {
            try text.writer.writeAll(rest[0..offset]);
            try text.writer.print("{s}_oracle", .{name});
            rest = rest[offset + "ORACLE".len ..];
        }
        try text.writer.writeAll(rest);
        try run(text.written());
    }
    const config = (try dialect.rootConfig()).?;
    try run(try std.fmt.bufPrint(&buffer, "CREATE USER IF NOT EXISTS '{s}'@'localhost' IDENTIFIED BY 'rui_conformance'", .{config.conformance_user}));
    try run(try std.fmt.bufPrint(&buffer, "GRANT SELECT,INSERT,UPDATE ON {s}.* TO '{s}'@'localhost'", .{ name, config.conformance_user }));
}

pub fn installBuiltFixture(io: std.Io, name: []const u8) !void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = try connection();
    try installFixture(name);
}

pub fn target(name: []const u8) !Target {
    const config = (try dialect.rootConfig()).?;
    return .{ .mysql = .{ .address = .{ .unix_socket = config.socket }, .user = config.conformance_user, .password = "rui_conformance", .database = name } };
}

fn empty(name: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.print("USE {s};SET foreign_key_checks=0;", .{name});
    try truncateGrown(&text.writer, name);
    try text.writer.writeAll("START TRANSACTION;");
    for (comptime schema.objects(.mysql)) |object| {
        if (object.kind == .table) try text.writer.print("DELETE FROM {s};", .{object.name});
    }
    try text.writer.print("DELETE FROM {s}_oracle.touched_oracle;COMMIT;SET foreign_key_checks=1", .{name});
    errdefer run("ROLLBACK;SET foreign_key_checks=1") catch @panic("could not restore the MySQL fixture session");
    try run(text.written());
}

// MySQL: while it purges the last pages of an index after a DELETE, a read from that end, such as max(id), can miss committed rows.
// MySQL: a new table's file holds six pages and one for each index. It grows with the table and shrinks only on TRUNCATE.
fn truncateGrown(text: *std.Io.Writer, name: []const u8) !void {
    var buffer: [512]u8 = undefined;
    try root.query(try std.fmt.bufPrint(&buffer, "SELECT substring_index(t.NAME,'/',-1) FROM information_schema.innodb_tables t " ++
        "JOIN information_schema.innodb_indexes i ON i.TABLE_ID=t.TABLE_ID JOIN information_schema.innodb_tablespaces s ON s.SPACE=t.SPACE " ++
        "WHERE t.NAME LIKE '{s}/%' GROUP BY t.NAME,s.FILE_SIZE HAVING s.FILE_SIZE>(6+count(*))*@@innodb_page_size", .{name}));
    errdefer drainAfterFailure();
    const Row = struct { table: Bounded(64) };
    var columns: rows.Columns(Row) = undefined;
    while (!root.isReady()) switch (try root.next()) {
        .columns => |n| columns = try rows.readColumns(Row, &root, n),
        .row => {
            var row: Row = undefined;
            try rows.decodeRow(Row, &columns, &root, &row);
            try text.print("TRUNCATE {s};", .{row.table.slice()});
        },
        .err => return error.QueryFailed,
        else => {},
    };
}

fn FixtureArgs(comptime T: type) type {
    const fields = @typeInfo(T).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |Field, index| types[index] = if (Field == testing.Blob) rsql.Bytes else switch (@typeInfo(Field)) {
        .comptime_int => i64,
        .pointer => []const u8,
        else => Field,
    };
    return @Tuple(&types);
}

fn send(comptime sql: []const u8, fixture_args: anytype) !void {
    try sendAfter("", sql, fixture_args);
}

fn sendAfter(comptime prefix: []const u8, comptime sql: []const u8, fixture_args: anytype) !void {
    return sendTemplate(prefix, comptime rsql.sentTemplate(sql), fixture_args);
}

fn sendTemplate(comptime prefix: []const u8, comptime template: rsql.Template, fixture_args: anytype) !void {
    var args: FixtureArgs(@TypeOf(fixture_args)) = undefined;
    inline for (fixture_args, 0..) |value, index| {
        args[index] = if (@TypeOf(value) == testing.Blob) .{ .bytes = value.bytes } else value;
    }
    const Args = @TypeOf(args);
    const served = protocol.servedBuiltIns(.endpoint);
    const bound: literal.Bound = .{ .now = 0, .served = &served };
    const length = prefix.len + try literal.length(template, Args, &args, bound);
    const writer = try root.beginQuery(length);
    writer.writeAll(prefix) catch {};
    literal.write(template, Args, &args, bound, writer) catch {};
    try root.endQuery();
}

pub fn exec(storage: *Store, comptime sql: []const u8, args: anytype) !void {
    return execFixture(storage, sql, args, false);
}

pub fn execWithoutForeignKeys(storage: *Store, comptime sql: []const u8, args: anytype) !void {
    _ = comptime rsql.fixtureTemplate(sql);
    return execFixture(storage, sql, args, true);
}

fn execFixture(storage: *Store, comptime sql: []const u8, args: anytype, comptime disable_foreign_keys: bool) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    if (disable_foreign_keys) try run("SET SESSION foreign_key_checks=0");
    defer if (disable_foreign_keys) {
        drainAfterFailure();
        run("SET SESSION foreign_key_checks=1") catch @panic("foreign keys stayed off");
    };
    try send(sql, args);
    var changes: i64 = 0;
    try drain(&root, &changes);
    for (storage.lanes()) |*lane| engineOf(lane).mysql.state.changes +|= changes;
}

pub fn queryU64(storage: *Store, comptime sql: []const u8, args: anytype) !u64 {
    return queryValue(u64, storage, sql, args);
}

pub fn queryValue(comptime Value: type, storage: *Store, comptime sql: []const u8, args: anytype) !Value {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try send(sql, args);
    return readValue(Value, &root);
}

pub fn readU64(source: *wire.Connection) !u64 {
    return readValue(u64, source);
}

fn readValue(comptime Value: type, source: *wire.Connection) !Value {
    const Row = struct { value: Value };
    var columns: rows.Columns(Row) = undefined;
    var result: ?Value = null;
    while (!source.isReady()) switch (try source.next()) {
        .columns => |n| columns = try rows.readColumns(Row, source, n),
        .row => {
            var row: Row = undefined;
            try rows.decodeRow(Row, &columns, source, &row);
            if (result == null) result = row.value;
        },
        .err => return error.QueryFailed,
        else => {},
    };
    return result orelse error.QueryFailed;
}

pub fn touchOracle() @import("Store.zig").TestingOracle {
    return .{ .lock = lockRoot, .unlock = unlockRoot, .connection = connection, .plan = planRows };
}

fn lockRoot() void {
    mutex.lockUncancelable(std.testing.io);
}

fn unlockRoot() void {
    mutex.unlock(std.testing.io);
}

pub fn checkMailUpgradeGuards() !void {
    const upgrade = @import("mail_upgrade.zig");
    const sql = upgrade.conversion.mysql;
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    _ = try connection();
    var buffer: [96]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{dialect.historyDatabase()}));
    try run("START TRANSACTION");
    errdefer {
        run("ROLLBACK") catch unreachable;
        for (sql) |statement| if (std.mem.startsWith(u8, statement, "DROP TEMPORARY TABLE")) run(statement) catch unreachable;
    }
    for (sql) |statement| run(statement) catch |err| {
        return upgrade.failure(statement, err);
    };
    try run("COMMIT");
}

pub fn rawExec(storage: *Store, sql: []const u8) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    for (databases.items) |*entry| {
        if (std.mem.eql(u8, std.mem.sliceTo(&entry.name, 0), database(storage))) entry.dirty = true;
    }
    try use(storage);
    try run(sql);
}

const history_tables = .{ "model_call", "model_output_item", "admission", "turn", "conversation_entry", "command", "session_mail", "context_capture", "session_revision", "action_operation" };

const frozen_statistics = " STATS_PERSISTENT=1, STATS_AUTO_RECALC=0";
const default_statistics = " STATS_PERSISTENT=DEFAULT, STATS_AUTO_RECALC=DEFAULT";

pub fn historyStatistics(storage: *Store, comptime freeze: bool) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    const options = if (freeze) frozen_statistics else default_statistics;
    inline for (history_tables) |table| try run("ALTER TABLE " ++ table ++ options);
}

fn historyTableList() []const u8 {
    var text: []const u8 = "";
    inline for (history_tables) |table| text = text ++ (if (text.len == 0) "" else ",") ++ table;
    return text;
}

pub const SaidStatistics = enum { empty, crowded };

pub fn statisticsSay(storage: *Store, comptime table: []const u8, comptime said: SaidStatistics) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try run("ALTER TABLE " ++ table ++ frozen_statistics);
    try analyze("ANALYZE TABLE " ++ table);
    const table_says, const index_says = comptime switch (said) {
        .empty => .{ "n_rows=1,clustered_index_size=1,sum_of_other_index_sizes=0", "stat_value=LEAST(stat_value,1)" },
        .crowded => .{ "n_rows=100000,clustered_index_size=1000,sum_of_other_index_sizes=1000", "stat_value=IF(stat_name LIKE 'n_diff%',1,stat_value)" },
    };
    var buffer: [320]u8 = undefined;
    var changed: i64 = 0;
    try root.query(try std.fmt.bufPrint(&buffer, "UPDATE mysql.innodb_table_stats SET " ++ table_says ++ " WHERE database_name='{s}' AND table_name='" ++ table ++ "'", .{database(storage)}));
    try drain(&root, &changed);
    if (changed == 0) return error.StatisticsNotForged;
    try run(try std.fmt.bufPrint(&buffer, "UPDATE mysql.innodb_index_stats SET " ++ index_says ++ " WHERE database_name='{s}' AND table_name='" ++ table ++ "'", .{database(storage)}));
    try run("FLUSH TABLE " ++ table);
}

pub fn restoreStatistics(storage: *Store, comptime table: []const u8) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try run("ALTER TABLE " ++ table ++ default_statistics);
    try analyze("ANALYZE TABLE " ++ table);
}

pub const ActivityTables = struct {
    peer: ?*wire.Connection = null,

    pub const Reopen = enum { none, calls, history };

    pub fn hold(storage: *Store, reopen: Reopen) !ActivityTables {
        if (storage.kind() != .mysql) return .{};
        const peer = try std.testing.allocator.create(wire.Connection);
        errdefer std.testing.allocator.destroy(peer);
        try openPeer(storage, peer);
        errdefer peer.close();
        if (reopen != .none) {
            try peer.query(if (reopen == .calls) "FLUSH TABLES model_call" else "FLUSH TABLES " ++ comptime historyTableList());
            try drain(peer, null);
        }
        try peer.query("LOCK TABLES " ++ comptime tableList(" READ"));
        try drain(peer, null);
        return .{ .peer = peer };
    }

    pub fn warmMetadata(storage: *Store) !void {
        const statement = comptime blk: {
            var text: []const u8 = "";
            for (schema.objects(.mysql)) |object| if (object.kind == .table) {
                text = text ++ "SELECT 1 FROM " ++ object.name ++ " LIMIT 0;";
            };
            break :blk text;
        };
        const source = &engineOf(storage.testingLane()).mysql.state.connection;
        try source.query(statement);
        try drain(source, null);
    }

    pub fn reads(storage: *Store) !u64 {
        return rootU64("SELECT COALESCE(SUM(COUNT_READ),0) FROM performance_schema.table_io_waits_summary_by_table WHERE OBJECT_SCHEMA='{s}'", .{database(storage)});
    }

    pub fn release(self: ActivityTables) void {
        const peer = self.peer orelse return;
        peer.close();
        std.testing.allocator.destroy(peer);
    }
};

fn tableList(comptime suffix: []const u8) []const u8 {
    var text: []const u8 = "";
    for (schema.objects(.mysql)) |object| if (object.kind == .table) {
        text = text ++ (if (text.len == 0) "" else ",") ++ object.name ++ suffix;
    };
    return text;
}

pub fn analyzeTables(storage: *Store) !void {
    const statement = "ANALYZE TABLE " ++ comptime tableList("");
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try analyze(statement);
}

fn analyze(statement: []const u8) !void {
    try root.query(statement);
    errdefer drainAfterFailure();
    const Row = struct { table: Bounded(256), op: Bounded(32), msg_type: Bounded(32), msg_text: Bounded(1024) };
    var columns: rows.Columns(Row) = undefined;
    var tables: usize = 0;
    var failed = false;
    while (!root.isReady()) switch (try root.next()) {
        .columns => |n| columns = try rows.readColumns(Row, &root, n),
        .row => {
            var row: Row = undefined;
            try rows.decodeRow(Row, &columns, &root, &row);
            tables += 1;
            if (std.mem.eql(u8, row.msg_type.slice(), "error")) {
                std.debug.print("ANALYZE TABLE {s}: {s}\n", .{ row.table.slice(), row.msg_text.slice() });
                failed = true;
            }
        },
        .err => |err| {
            std.debug.print("MySQL refused ANALYZE TABLE: {d} {s}\n", .{ err.code, err.message });
            failed = true;
        },
        else => {},
    };
    if (failed or tables == 0) return error.AnalyzeFailed;
}

pub fn tableRows(storage: *Store, arena: std.mem.Allocator, table: []const u8) !testing.TableRows {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    return queryRows(arena, try std.fmt.allocPrint(arena, "SELECT * FROM `{s}`", .{table}));
}

var planning: ?[40]u8 = null;

pub fn planRows(arena: std.mem.Allocator, text: []const u8) !testing.TableRows {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    _ = try connection();
    var buffer: [160]u8 = undefined;
    if (planning == null) {
        var name: [40]u8 = @splat(0);
        const fresh = try std.fmt.bufPrint(name[0..39], "rui_plan_{x:0>16}", .{std.hash.Wyhash.hash(0, std.mem.asBytes(&std.c.getpid()))});
        try run(try std.fmt.bufPrint(&buffer, "DROP DATABASE IF EXISTS {s};CREATE DATABASE {s};USE {s}", .{ fresh, fresh, fresh }));
        for (comptime schema.plainObjects(.mysql)) |object| try run(object.sql);
        planning = name;
    }
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{std.mem.sliceTo(&planning.?, 0)}));
    return queryRows(arena, text);
}

fn queryRows(arena: std.mem.Allocator, text: []const u8) !testing.TableRows {
    try root.query(text);
    errdefer drainAfterFailure();
    var names: std.ArrayList([]const u8) = .empty;
    var table_rows: std.ArrayList([]const ?[]const u8) = .empty;
    var count: usize = 0;
    while (!root.isReady()) switch (try root.next()) {
        .columns => |n| {
            count = n;
            for (0..n) |_| switch (try root.next()) {
                .column => |column| try names.append(arena, try arena.dupe(u8, column.name)),
                else => return error.ProtocolViolation,
            };
        },
        .row => {
            const fields = try arena.alloc(?[]const u8, count);
            for (fields) |*field| {
                const len = switch (try root.next()) {
                    .value => |value| value,
                    else => return error.ProtocolViolation,
                };
                field.* = if (len) |n| try readField(arena, n) else null;
            }
            try table_rows.append(arena, fields);
        },
        .err => return error.QueryFailed,
        else => {},
    };
    return .{ .names = try names.toOwnedSlice(arena), .rows = try table_rows.toOwnedSlice(arena) };
}

fn readField(arena: std.mem.Allocator, len: u32) ![]const u8 {
    const bytes = try arena.alloc(u8, len);
    var filled: usize = 0;
    while (filled < len) switch (try root.next()) {
        .bytes => |chunk| {
            if (chunk.len > len - filled) return error.ProtocolViolation;
            @memcpy(bytes[filled..][0..chunk.len], chunk);
            filled += chunk.len;
        },
        else => return error.ProtocolViolation,
    };
    return bytes;
}

pub fn plan(storage: *Store, comptime sql: []const u8, args: anytype, out: []u8) ![]const u8 {
    return planTemplate(storage, comptime rsql.sentTemplate(sql), args, out);
}

pub fn planStatement(storage: *Store, comptime Statement: type, args: anytype, out: []u8) ![]const u8 {
    return planTemplate(storage, Statement.mysql, args, out);
}

fn planTemplate(storage: *Store, comptime template: rsql.Template, args: anytype, out: []u8) ![]const u8 {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try sendTemplate("EXPLAIN FORMAT=TREE ", template, args);
    const text = try readPlan(&root, out);
    // MySQL: a key that names no row is a const-table miss, planned as "Zero rows" with no access path.
    if (std.mem.startsWith(u8, text, "-> Zero rows")) {
        std.debug.print("MySQL planned no access path, since a bound key names no row:\n{s}", .{text});
        return error.PlanBindsNoRow;
    }
    // MySQL: a statement whose every table is read while optimizing plans as "Rows fetched before execution",
    // and none of its probes shows.
    if (std.mem.startsWith(u8, text, "-> Rows fetched before execution") and std.mem.indexOf(u8, text, " using ") == null) {
        std.debug.print("MySQL read every table while optimizing, so the plan shows no probe:\n{s}", .{text});
        return error.PlanShowsNoProbe;
    }
    return text;
}

fn readPlan(source: *wire.Connection, out: []u8) ![]const u8 {
    var length: usize = 0;
    var failure: ?anyerror = null;
    var rows_seen: usize = 0;
    while (!source.isReady()) switch (try source.next()) {
        .row => {
            if (rows_seen != 0) length = appendPlan(out, length, "\n", &failure);
            rows_seen += 1;
        },
        .bytes => |bytes| length = appendPlan(out, length, bytes, &failure),
        .err => |err| {
            std.debug.print("MySQL refused the plan: {d} {s}\n", .{ err.code, err.message });
            failure = failure orelse error.QueryFailed;
        },
        else => {},
    };
    if (rows_seen != 0) length = appendPlan(out, length, "\n", &failure);
    if (failure) |err| return err;
    return out[0..length];
}

fn appendPlan(out: []u8, length: usize, bytes: []const u8, failure: *?anyerror) usize {
    if (length + bytes.len > out.len) {
        failure.* = failure.* orelse error.PlanTooLong;
        return length;
    }
    @memcpy(out[length..][0..bytes.len], bytes);
    return length + bytes.len;
}

pub fn globalValue(comptime name: []const u8) !protocol.Bounded(32) {
    try root.query("SELECT @@global." ++ name);
    const Row = struct { value: protocol.Bounded(32) };
    var columns: rows.Columns(Row) = undefined;
    var result: ?protocol.Bounded(32) = null;
    while (!root.isReady()) switch (try root.next()) {
        .columns => |n| columns = try rows.readColumns(Row, &root, n),
        .row => {
            var row: Row = undefined;
            try rows.decodeRow(Row, &columns, &root, &row);
            result = row.value;
        },
        .err => return error.MysqlFixtureFailed,
        else => {},
    };
    return result orelse error.MysqlFixtureFailed;
}

pub fn setGlobal(comptime name: []const u8, value: []const u8) !void {
    const numeric = value.len != 0 and for (value) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    var buffer: [160]u8 = undefined;
    try run(if (numeric)
        try std.fmt.bufPrint(&buffer, "SET GLOBAL " ++ name ++ "={s}", .{value})
    else
        try std.fmt.bufPrint(&buffer, "SET GLOBAL " ++ name ++ "='{s}'", .{value}));
}

fn refusesGlobal(comptime name: []const u8, bad: []const u8, expected: anyerror) !void {
    const config = try dialect.rootConfig() orelse return error.SkipZigTest;
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    _ = try connection();
    const old = try globalValue(name);
    const old_read_only = try globalValue("read_only");
    const old_super_read_only = try globalValue("super_read_only");
    defer {
        if (comptime std.mem.eql(u8, name, "super_read_only")) {
            setGlobal("super_read_only", "0") catch @panic("cannot restore super_read_only");
            setGlobal("read_only", old_read_only.slice()) catch @panic("cannot restore read_only");
            setGlobal("super_read_only", old_super_read_only.slice()) catch @panic("cannot restore super_read_only");
        } else setGlobal(name, old.slice()) catch @panic("cannot restore MySQL global");
    }
    try setGlobal(name, bad);
    const probe = try std.testing.allocator.create(wire.Connection);
    defer std.testing.allocator.destroy(probe);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try probe.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = "mysql" }, &refusal.writer);
    defer probe.close();
    try std.testing.expectError(expected, @import("engine/mysql_open.zig").open(probe, std.testing.io, .{ .database = "mysql" }, "/mysql-refusal-probe"));
}

test "a reused database leaves no emptied pages for MySQL to purge under the next test" {
    if (!try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used: [40]u8 = undefined;
    const name = filled: {
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{});
        defer storage.close() catch unreachable;
        const session = try testing.configureTestSession(&storage, "many-pages");
        const content = try testing.queryU64(&storage, "SELECT max(content_id) FROM content", .{});
        try testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
            "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<1000) " ++
            "SELECT value,?1,value+1000000,value,?2,value,1,1 FROM sequence", .{ session.slice(), content });
        break :filled try std.fmt.bufPrint(&used, "{s}", .{database(&storage)});
    };
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var full: std.Io.Writer = .fixed(&.{});
    try std.testing.expectError(error.WriteFailed, truncateGrown(&full, name));
    for ([_]bool{ true, false }) |found| {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        try truncateGrown(&text.writer, name);
        try std.testing.expectEqual(found, std.mem.indexOf(u8, text.written(), "TRUNCATE admission;") != null);
        if (found) try empty(name) else try std.testing.expectEqualStrings("", text.written());
    }
}

test "a refused current-schema fixture copy rolls back its earlier rows and restores foreign key checking" {
    const io = std.testing.io;
    var source_tmp = std.testing.tmpDir(.{});
    defer source_tmp.cleanup();
    var source: Store = undefined;
    try openLive(&source, &source_tmp);
    defer source.close() catch unreachable;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [protocol.max_store_bytes]u8 = undefined;
    const name_buffer = try acquireDatabase(path[0..try tmp.dir.realPath(io, &path)], io);
    const name = std.mem.sliceTo(&name_buffer, 0);
    try std.testing.expect(!std.mem.eql(u8, name, database(&source)));
    var sql: [256]u8 = undefined;
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        try run(try std.fmt.bufPrint(&sql, "INSERT INTO {s}.content SELECT * FROM {s}.content", .{ name, database(&source) }));
    }
    try std.testing.expectError(error.MysqlFixtureFailed, forkCurrent(&source, &tmp, io));
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try root.query(try std.fmt.bufPrint(&sql, "SELECT @@foreign_key_checks=1 AND (SELECT COUNT(*) FROM {s}.store)=0 AND (SELECT COUNT(*) FROM {s}.content)>0", .{ name, name }));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
}

test "store.mysql row corruption keeps the schema reusable and restores foreign keys after refusal" {
    const insert_pin = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position) VALUES(1,?1,'zzzzzz','ending',1,1)";
    const database_name = scope: {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        try testing.withoutForeignKeys(&storage, insert_pin, .{"aaaaaa"});
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM session_inbox", .{}));
        try std.testing.expectError(error.MysqlFixtureFailed, testing.withoutForeignKeys(&storage, insert_pin, .{"aaaaaa"}));
        try std.testing.expectError(error.MysqlFixtureFailed, testing.exec(&storage, insert_pin, .{"bbbbbb"}));
        break :scope try Bounded(39).from(database(&storage));
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    try std.testing.expectEqualStrings(database_name.slice(), database(&storage));
    try std.testing.expectEqual(@as(u64, 0), try testing.queryU64(&storage, "SELECT count(*) FROM session_inbox", .{}));
}

test "store.mysql fixture retries all session settings after either setup refusal" {
    if (!try available()) return error.SkipZigTest;
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    for (0..root_setup.len) |index| {
        if (opened) closeRoot();
        var setup = root_setup;
        setup[index] = "SIGNAL SQLSTATE '45000'";
        try std.testing.expectError(error.MysqlFixtureFailed, openRoot(&setup));
        const retry = try connection();
        try retry.query("SELECT @@session.transaction_isolation='READ-COMMITTED' AND @@session.sql_log_bin=0");
        try std.testing.expectEqual(1, try readU64(retry));
    }
}

test "store.mysql fixture scalar reads keep the first row and validate the rest before reuse" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    try std.testing.expectError(error.QueryFailed, queryU64(&storage, "SELECT 7 WHERE 0", .{}));
    try std.testing.expectEqual(7, try queryU64(&storage, "SELECT 7 UNION ALL SELECT 9", .{}));
    const id = try rootU64("SELECT CONNECTION_ID()", .{});
    inline for (.{ "SELECT 1,2", "SELECT NULL", "SELECT -1", "SELECT 7 UNION ALL SELECT NULL" }) |sql| {
        try std.testing.expectError(error.CorruptStore, queryU64(&storage, sql, .{}));
        try std.testing.expect((try connection()).isReady());
        try std.testing.expectEqual(id, try rootU64("SELECT CONNECTION_ID()", .{}));
    }
}

test "store.mysql fixture requires exactly one global value and completes rejected replies" {
    if (!try available()) return error.SkipZigTest;
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    const source = try connection();
    try std.testing.expectError(error.MysqlFixtureFailed, globalValue("log_bin WHERE 0"));
    try std.testing.expectError(error.MysqlFixtureFailed, globalValue("no_such_fixture_variable"));
    try std.testing.expectError(error.MysqlFixtureFailed, globalValue("log_bin UNION ALL SELECT 9"));
    try std.testing.expectError(error.MysqlFixtureFailed, globalValue("log_bin;SELECT 9"));
    try std.testing.expectError(error.CorruptStore, globalValue("log_bin,2"));
    try std.testing.expect(source.isReady());
    try std.testing.expectEqualStrings("1", (try globalValue("log_bin")).slice());
}

test "store.mysql fixture keeps a decode error when cleanup loses the session and configures a new root" {
    if (!try available()) return error.SkipZigTest;
    const id = lost: {
        mutex.lockUncancelable(std.testing.io);
        defer mutex.unlock(std.testing.io);
        const source = try connection();
        try source.query("SELECT CONNECTION_ID()");
        const id = try readU64(source);
        var buffer: [96]u8 = undefined;
        try source.query(try std.fmt.bufPrint(&buffer, "SELECT NULL;KILL CONNECTION {d}", .{id}));
        try std.testing.expectError(error.CorruptStore, readU64(source));
        break :lost id;
    };
    try std.testing.expectEqual(1, try rootU64("SELECT CONNECTION_ID()<>{d} AND @@session.transaction_isolation='READ-COMMITTED' AND @@session.sql_log_bin=0", .{id}));
}

test "store.mysql fixture leaves a caller's connection and the root independent on a failed read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const id = try rootU64("SELECT CONNECTION_ID()", .{});
    const product = &engineOf(storage.testingLane()).mysql.state.connection;
    try product.query("SELECT NULL;SIGNAL SQLSTATE '45000'");
    try std.testing.expectError(error.CorruptStore, readU64(product));
    try std.testing.expect(product.isReady());
    try product.query("SELECT @@session.sql_log_bin");
    try std.testing.expectEqual(1, try readU64(product));
    try std.testing.expectEqual(id, try rootU64("SELECT CONNECTION_ID()", .{}));
}

test "store.mysql fixture disables binary logging only on its root session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    const fixture = try connection();
    try fixture.query("SELECT @@session.sql_log_bin");
    try std.testing.expectEqual(@as(u64, 0), try readU64(fixture));
    const product = &engineOf(storage.testingLane()).mysql.state.connection;
    try std.testing.expect(product.isReady());
    try product.query("SELECT @@session.sql_log_bin");
    try std.testing.expectEqual(@as(u64, 1), try readU64(product));
    try fixture.query("SELECT @@global.log_bin");
    try std.testing.expectEqual(@as(u64, 1), try readU64(fixture));
}

test "store.mysql fixture drain attributes write OKs even before failure" {
    const Script = struct {
        events: []const wire.mysql.Event,
        at: usize = 0,

        fn isReady(self: *const @This()) bool {
            return self.at == self.events.len;
        }

        fn next(self: *@This()) error{ConnectionLost}!wire.mysql.Event {
            const event = self.events[self.at];
            self.at += 1;
            return event;
        }
    };
    const status: wire.mysql.Status = @bitCast(@as(u16, 0));
    var changes: i64 = 10;
    var success: Script = .{ .events = &.{
        .{ .ok = .{ .affected_rows = 0, .status = status } },
        .{ .ok = .{ .affected_rows = 2, .status = status } },
        .{ .rows_end = status },
        .{ .ok = .{ .affected_rows = 3, .status = status } },
        .ready,
    } };
    try drain(&success, &changes);
    try std.testing.expectEqual(@as(i64, 15), changes);
    try std.testing.expect(success.isReady());

    var failure: Script = .{ .events = &.{
        .{ .ok = .{ .affected_rows = 4, .status = status } },
        .{ .err = .{ .code = 1062, .sql_state = "23000".*, .message = "expected duplicate" } },
        .ready,
    } };
    try std.testing.expectError(error.MysqlFixtureFailed, drain(&failure, &changes));
    try std.testing.expectEqual(@as(i64, 19), changes);
    try std.testing.expect(failure.isReady());

    var uncounted = success;
    uncounted.at = 0;
    try drain(&uncounted, null);
    try std.testing.expectEqual(@as(i64, 19), changes);

    var overflow: Script = .{ .events = &.{
        .{ .ok = .{ .affected_rows = std.math.maxInt(u64), .status = status } },
        .{ .ok = .{ .affected_rows = 1, .status = status } },
    } };
    try drain(&overflow, &changes);
    try std.testing.expectEqual(std.math.maxInt(i64), changes);
}

test "store.mysql live open preserves a refused login" {
    const config = try dialect.rootConfig() orelse return error.SkipZigTest;
    var wrong: [32]u8 = undefined;
    std.testing.io.random(&wrong);
    const password = std.fmt.bytesToHex(wrong, .lower);
    try std.testing.expectError(error.LoginRefused, Mysql.open(std.testing.io, .{
        .address = .{ .unix_socket = config.socket },
        .user = "root",
        .password = &password,
        .database = "mysql",
    }, "/mysql-refusal-probe", .{}));
}

test "store.mysql open preserves an unreachable socket" {
    const socket_fixture = @import("../socket_fixture.zig");
    var tmp = try socket_fixture.Directory.init();
    defer tmp.cleanup();
    var path: [socket_fixture.max_path_bytes]u8 = undefined;
    const missing = try tmp.address("missing.sock", &path);
    try std.testing.expectError(error.ConnectFailed, Mysql.open(std.testing.io, .{
        .address = .{ .unix_socket = missing.path },
        .user = "root",
        .password = "not-sent",
        .database = "mysql",
    }, "/mysql-refusal-probe", .{}));
}

fn admitMetadata(name: []const u8, selector: []const u8) !Mysql {
    const config = (try dialect.rootConfig()).?;
    return Mysql.open(std.testing.io, .{
        .address = .{ .unix_socket = config.socket },
        .user = config.conformance_user,
        .password = "rui_conformance",
        .database = name,
    }, selector, .{});
}

fn expectLockFree(name: []const u8) !void {
    _ = try connection();
    var buffer: [128]u8 = undefined;
    try root.query(try std.fmt.bufPrint(&buffer, "SELECT IS_USED_LOCK('{s}') IS NULL", .{name}));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
}

fn lanesFree(name: []const u8) !bool {
    for (0..store_core.compiled_lanes) |lane| {
        var buffer: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try w.writeAll("SELECT IS_USED_LOCK(");
        try mysql_open.lockName(&w, name, @intCast(lane));
        try w.writeAll(") IS NULL");
        try root.query(w.buffered());
        if (try readU64(&root) == 0) return false;
    }
    return true;
}

fn refusesMetadata(name: []const u8, selector: []const u8, expected: anyerror) !void {
    const admission = admitMetadata(name, selector);
    if (admission) |engine| {
        var admitted = engine;
        try admitted.close();
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
    try expectLockFree(name);
}

fn storeChecks(comptime enforced: bool) []const u8 {
    return "SET @rui_checks=(SELECT CONCAT('ALTER TABLE store ',GROUP_CONCAT(CONCAT('ALTER CHECK `',CONSTRAINT_NAME,'` " ++
        (if (enforced) "ENFORCED" else "NOT ENFORCED") ++ "'))) FROM information_schema.TABLE_CONSTRAINTS " ++
        "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='store' AND CONSTRAINT_TYPE='CHECK');PREPARE rui_checks FROM @rui_checks;EXECUTE rui_checks;DEALLOCATE PREPARE rui_checks";
}

test "store.mysql live metadata validates canonical identity independently of a renamed database" {
    var original_tmp = std.testing.tmpDir(.{});
    defer original_tmp.cleanup();
    var restored_tmp = std.testing.tmpDir(.{});
    defer restored_tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &original_tmp);
    const original_name = engineOf(storage.testingLane()).mysql.state.testing_database;
    const id = engineOf(storage.testingLane()).mysql.state.store_id;
    const selector = storage.selector;
    try storage.close();
    try openLive(&storage, &restored_tmp);
    const restored_name = engineOf(storage.testingLane()).mysql.state.testing_database;
    try storage.close();
    const name = std.mem.sliceTo(&original_name, 0);
    const restored = std.mem.sliceTo(&restored_name, 0);
    try std.testing.expect(!std.mem.eql(u8, name, restored));
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [1024]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    const canonical = "/canonical/'\\é";
    const save_canonical = "UPDATE store SET store_selector=_utf8mb4 X'2f63616e6f6e6963616c2f275cc3a9' COLLATE utf8mb4_0900_bin";
    try run(save_canonical);
    var renamed = try admitMetadata(name, canonical);
    try std.testing.expectEqualStrings(&id, &renamed.state.store_id);
    try renamed.close();
    var reopened = try admitMetadata(name, canonical);
    try std.testing.expectEqualStrings(&id, &reopened.state.store_id);
    try reopened.close();
    try refusesMetadata(name, selector.slice(), error.WrongStoreIdentity);
    try run(comptime storeChecks(false));
    try refusesMetadata(name, canonical, error.StoreCatalogMismatch);
    for ([_][]const u8{
        "UPDATE store SET store_selector='different-database'",
        "UPDATE store SET store_selector=REPEAT('x',492)",
    }) |change| {
        try run(change);
        try refusesMetadata(name, canonical, error.WrongStoreIdentity);
    }
    try run(save_canonical);
    try run(comptime storeChecks(true));
    var matching = try admitMetadata(name, canonical);
    try matching.close();
    try run(try std.fmt.bufPrint(&buffer, "DELETE FROM {s}.store;INSERT INTO {s}.store SELECT * FROM store", .{ restored, restored }));
    try refusesMetadata(restored, restored, error.WrongStoreIdentity);
    var admitted = try admitMetadata(restored, canonical);
    defer admitted.close() catch unreachable;
    try std.testing.expectEqualStrings(&id, &admitted.state.store_id);
}

test "store.mysql live store row failures precede ownership writes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    const selector = storage.selector;
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [512]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    try run("CREATE TEMPORARY TABLE store_saved AS SELECT * FROM store;" ++ comptime storeChecks(false));
    const cases = .{
        .{ "UPDATE store SET format=1", error.StoreSchemaBehind },
        .{ "UPDATE store SET store_selector='different'", error.WrongStoreIdentity },
        .{ "UPDATE store SET store_id=REPEAT('a',32)", error.WrongStoreIdentity },
        .{ "UPDATE store SET store_selector=REPEAT('x',492)", error.WrongStoreIdentity },
    };
    const row_digest = "SELECT CRC32(CONCAT_WS(',',format,store_id,store_selector,epoch,(SELECT commit_seq FROM store_lane WHERE lane=0))) FROM store";
    inline for (cases) |case| {
        try run("DELETE FROM store;INSERT INTO store SELECT * FROM store_saved");
        try run(case[0]);
        try root.query("SELECT epoch FROM store WHERE slot=1");
        const epoch = try readU64(&root);
        try root.query(row_digest);
        const before = try readU64(&root);
        try refusesMetadata(name, selector.slice(), case[1]);
        try root.query("SELECT epoch FROM store WHERE slot=1");
        try std.testing.expectEqual(epoch, try readU64(&root));
        try root.query(row_digest);
        try std.testing.expectEqual(before, try readU64(&root));
    }
    try run("DELETE FROM store;INSERT INTO store SELECT * FROM store_saved;DROP TEMPORARY TABLE store_saved;" ++ comptime storeChecks(true));
}

test "store.mysql live store row repair rolls back with a refused ownership update, then rewrites lane 0 in place under the Host grant" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    const id = engineOf(storage.testingLane()).mysql.state.store_id;
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [128]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    try run("DELETE FROM store;UPDATE store_lane SET commit_seq=41 WHERE lane=0;CREATE TRIGGER refuse_owner_update BEFORE UPDATE ON store FOR EACH ROW SIGNAL SQLSTATE '45000'");
    {
        defer run("DROP TRIGGER refuse_owner_update") catch @panic("cannot restore ownership updates");
        try refusesMetadata(name, name, error.StatementFailed);
        try root.query("SELECT count(*) FROM store");
        try std.testing.expectEqual(@as(u64, 0), try readU64(&root));
    }
    var repaired = try admitMetadata(name, name);
    const repaired_id = repaired.state.store_id;
    try std.testing.expect(validStoreId(&repaired_id));
    try std.testing.expect(!std.mem.eql(u8, &id, &repaired_id));
    try std.testing.expectEqual(@as(u64, 1), repaired.state.epoch);
    try repaired.close();
    try root.query("SELECT count(*) FROM store");
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    try root.query("SELECT count(*) FROM store_lane WHERE lane=0 AND commit_seq<41");
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    inline for (schema.issued_identities) |issued| {
        try root.query("SELECT " ++ comptime issued.mark() ++ "=(SELECT coalesce(max(" ++ issued.column ++ "),0) FROM " ++ issued.table ++ ") FROM store_lane");
        try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    }
    try root.query("SELECT count(*) FROM session_publication WHERE last_seq>=(SELECT coalesce(max(created_seq),0) FROM session)");
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    var reopened = try admitMetadata(name, name);
    defer reopened.close() catch unreachable;
    try std.testing.expectEqualStrings(&repaired_id, &reopened.state.store_id);
}

var lanes_connection: wire.Connection = undefined;

fn openLanes(name: []const u8, selector: []const u8, count: u8) !void {
    const config = (try dialect.rootConfig()).?;
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try lanes_connection.open(.{
        .address = .{ .unix_socket = config.socket },
        .user = config.conformance_user,
        .password = "rui_conformance",
        .database = name,
    }, &refusal.writer);
    _ = try mysql_open.open(&lanes_connection, std.testing.io, .{ .database = name, .count = count }, selector);
    mysql_open.closeOwned(&lanes_connection);
}

fn laneSql(comptime lane: u8, comptime commit_seq: u64, comptime marks_from: u64, comptime marks_step: u64) []const u8 {
    comptime var sql: []const u8 = std.fmt.comptimePrint("SELECT count(*) FROM store_lane WHERE lane={d} AND commit_seq={d}", .{ lane, commit_seq });
    inline for (schema.issued_identities, 0..) |issued, index| sql = sql ++ std.fmt.comptimePrint(" AND {s}={d}", .{ issued.mark(), marks_from + index * marks_step });
    return sql;
}

test "L1 L09 live open with two lanes keeps lane 0 and adds zero lane 1, and reopening leaves both untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [128]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    try run("UPDATE store_lane SET commit_seq=41 WHERE lane=0");
    inline for (schema.issued_identities, 0..) |issued, index| {
        try run(comptime std.fmt.comptimePrint("UPDATE store_lane SET {s}={d} WHERE lane=0", .{ issued.mark(), 100 + index }));
    }
    try openLanes(name, selector, 2);
    try root.query(comptime laneSql(0, 41, 100, 1));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    try root.query(comptime laneSql(1, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    try root.query("SELECT count(*) FROM store_lane");
    try std.testing.expectEqual(@as(u64, 2), try readU64(&root));
    try run("UPDATE store_lane SET commit_seq=7 WHERE lane=1");
    try openLanes(name, selector, 2);
    try root.query(comptime laneSql(0, 41, 100, 1));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    try root.query(comptime laneSql(1, 7, 0, 0));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
    try root.query("SELECT count(*) FROM store_lane");
    try std.testing.expectEqual(@as(u64, 2), try readU64(&root));
}

var primary_connection: wire.Connection = undefined;
var follower_connection: wire.Connection = undefined;
var second_follower_connection: wire.Connection = undefined;

fn connectLane(lane_connection: *wire.Connection, name: []const u8) !void {
    const config = (try dialect.rootConfig()).?;
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try lane_connection.open(.{
        .address = .{ .unix_socket = config.socket },
        .user = config.conformance_user,
        .password = "rui_conformance",
        .database = name,
    }, &refusal.writer);
}

fn openPrimary(name: []const u8, selector: []const u8) !mysql_open.State {
    try connectLane(&primary_connection, name);
    return mysql_open.open(&primary_connection, std.testing.io, .{ .database = name, .count = 2 }, selector);
}

fn setLaneSeq(lane: u8, commit_seq: u64) !void {
    var buffer: [128]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "UPDATE store_lane SET commit_seq={d} WHERE lane={d}", .{ commit_seq, lane }));
}

fn expectFollowerLaneFree(name: []const u8) !void {
    var buffer: [160]u8 = undefined;
    try root.query(try std.fmt.bufPrint(&buffer, "SELECT IS_USED_LOCK(SHA2(CONCAT('{s}','#1'),224)) IS NULL", .{name}));
    try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
}

test "L1 L10 live join returns lane 1's commit seq and leaves the primary holding lane 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [160]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    const primary = try openPrimary(name, selector);
    defer mysql_open.closeOwned(&primary_connection);
    try setLaneSeq(1, 7);
    try connectLane(&follower_connection, name);
    const follower = try mysql_open.join(&follower_connection, name, 1, &primary.store_id, primary.epoch);
    defer mysql_open.closeOwned(&follower_connection);
    try std.testing.expectEqual(@as(u64, 7), follower.commit_seq);
    try root.query(try std.fmt.bufPrint(&buffer, "SELECT IS_USED_LOCK('{s}')", .{name}));
    try std.testing.expectEqual(primary.connection_id, try readU64(&root));
    try root.query(try std.fmt.bufPrint(&buffer, "SELECT IS_USED_LOCK(SHA2(CONCAT('{s}','#1'),224))", .{name}));
    try std.testing.expectEqual(follower.connection_id, try readU64(&root));
    try primary_connection.query("SELECT CONNECTION_ID()");
    try std.testing.expectEqual(primary.connection_id, try readU64(&primary_connection));
}

test "a live open waits for each lane lock its dead Host's connection still holds" {
    if (!try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var dying: DyingHolder = .{ .connection = try connection(), .name = name, .lane = 0 };
    try dying.hold();
    const primary = primary: {
        const releasing = try std.Thread.spawn(.{}, DyingHolder.releaseToWaiter, .{&dying});
        defer releasing.join();
        break :primary try openPrimary(name, selector);
    };
    defer mysql_open.closeOwned(&primary_connection);
    try dying.outcome;
    dying.lane = 1;
    try dying.hold();
    try connectLane(&follower_connection, name);
    defer mysql_open.closeOwned(&follower_connection);
    {
        const releasing = try std.Thread.spawn(.{}, DyingHolder.releaseToWaiter, .{&dying});
        defer releasing.join();
        _ = try mysql_open.join(&follower_connection, name, 1, &primary.store_id, primary.epoch);
    }
    try dying.outcome;
}

const DyingHolder = struct {
    connection: *wire.Connection,
    name: []const u8,
    lane: u8,
    outcome: anyerror!void = {},

    fn hold(self: *DyingHolder) !void {
        try std.testing.expectEqual(@as(u64, 1), try self.lockValue("SELECT GET_LOCK(", ",0)"));
    }

    fn releaseToWaiter(self: *DyingHolder) void {
        self.outcome = self.release();
    }

    fn release(self: *DyingHolder) !void {
        const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        while (try self.lockValue("SELECT COUNT(*) FROM performance_schema.metadata_locks WHERE OBJECT_TYPE='USER LEVEL LOCK' AND LOCK_STATUS='PENDING' AND OBJECT_NAME=", "") == 0) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds - started > 5 * std.time.ns_per_s) return error.LaneLockWaitMissing;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(@as(u64, 1), try self.lockValue("SELECT RELEASE_LOCK(", ")"));
    }

    fn lockValue(self: *DyingHolder, before: []const u8, after: []const u8) !u64 {
        var buffer: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try w.writeAll(before);
        try mysql_open.lockName(&w, self.name, self.lane);
        try w.writeAll(after);
        try self.connection.query(w.buffered());
        return readU64(self.connection);
    }
};

test "L1 L10 live join refuses a busy lane, a wrong store id, a changed epoch and a missing lane row" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [160]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    const primary = try openPrimary(name, selector);
    defer mysql_open.closeOwned(&primary_connection);
    {
        try connectLane(&follower_connection, name);
        _ = try mysql_open.join(&follower_connection, name, 1, &primary.store_id, primary.epoch);
        defer mysql_open.closeOwned(&follower_connection);
        try connectLane(&second_follower_connection, name);
        try std.testing.expectError(error.StoreLocked, mysql_open.join(&second_follower_connection, name, 1, &primary.store_id, primary.epoch));
    }
    var wrong_id = primary.store_id;
    wrong_id[0] = if (wrong_id[0] == '0') '1' else '0';
    try connectLane(&follower_connection, name);
    try std.testing.expectError(error.WrongStoreIdentity, mysql_open.join(&follower_connection, name, 1, &wrong_id, primary.epoch));
    try connectLane(&follower_connection, name);
    try std.testing.expectError(error.OwnershipLost, mysql_open.join(&follower_connection, name, 1, &primary.store_id, primary.epoch + 1));
    try connectLane(&follower_connection, name);
    try std.testing.expectError(error.CorruptStore, mysql_open.join(&follower_connection, name, 3, &primary.store_id, primary.epoch));
    try expectFollowerLaneFree(name);
}

test "L1 L11 live openLane opens a follower lane under a primary with its own connection and commit seq" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [160]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    const config = (try dialect.rootConfig()).?;
    const options: wire.Options = .{
        .address = .{ .unix_socket = config.socket },
        .user = config.conformance_user,
        .password = "rui_conformance",
        .database = name,
    };
    var primary = try Mysql.openLane(std.testing.io, options, selector, .{}, .{ .count = 2 });
    try setLaneSeq(1, 7);
    var follower = try Mysql.openLane(std.testing.io, options, selector, .{}, .{ .index = 1, .count = 2, .primary = &primary.state.* });
    try std.testing.expectEqual(@as(u8, 0), primary.state.lane);
    try std.testing.expectEqual(@as(u8, 1), follower.state.lane);
    try std.testing.expect(primary.state.connection_id != follower.state.connection_id);
    try root.query("SELECT commit_seq FROM store_lane WHERE lane=1");
    try std.testing.expectEqual(try readU64(&root), follower.state.commit_seq);
    try std.testing.expectEqual(@as(u64, 7), follower.state.commit_seq);
    try follower.close();
    try primary.close();
}

fn laneWrite(mysql: *Mysql, id: u64) !void {
    var text: [24]u8 = undefined;
    const body = try std.fmt.bufPrint(&text, "lost tail {d}", .{id});
    try mysql.bind(live_insert, &.{ .id = id, .digest = protocol.contentDigest(body) }, 0);
    try mysql.startPass();
    _ = try mysql.stepWrite();
    mysql.endStatement();
    try mysql.finishPass();
}

test "L1 L18 fenceAfterCommit after a COMMIT answer still fails the pass" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    try storage.close();
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    var buffer: [160]u8 = undefined;
    try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
    const config = (try dialect.rootConfig()).?;
    const options: wire.Options = .{
        .address = .{ .unix_socket = config.socket },
        .user = config.conformance_user,
        .password = "rui_conformance",
        .database = name,
    };
    var primary = try Mysql.openLane(std.testing.io, options, selector, .{}, .{ .count = 2 });
    try primary.control(.begin);
    try laneWrite(&primary, 9000604);
    const seq = primary.state.commit_seq;
    try primary.queueCommit();
    try primary.bind(live_count, &.{ .id = 9000604 }, 0);
    try primary.startPass();
    try std.testing.expectEqual(seq + 1, primary.state.commit_seq);
    try std.testing.expectEqual(error.FailedAfterCommit, primary.fenceAfterCommit());
    try std.testing.expectError(error.FailedAfterCommit, primary.finishPass());
    primary.close() catch {};
}

test "L1 L15 a MySQL Store opens every compiled lane and closes them" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    const lanes = storage.lanes();
    try std.testing.expectEqual(@as(usize, store_core.compiled_lanes), lanes.len);
    var ids: [store_core.compiled_lanes]u64 = undefined;
    for (lanes, 0..) |*lane, index| {
        try std.testing.expectEqual(@as(u8, @intCast(index)), lane.index);
        const state = engineOf(lane).mysql.state;
        try std.testing.expectEqual(@as(u8, @intCast(index)), state.lane);
        ids[index] = state.connection_id;
        for (ids[0..index]) |earlier| try std.testing.expect(earlier != state.connection_id);
    }
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    const count = try queryU64(&storage, "SELECT count(*) FROM store_lane", .{});
    try std.testing.expect(count >= store_core.compiled_lanes);
    try storage.close();
    var reopened: Store = undefined;
    try testing.openMysqlDatabase(&reopened, std.testing.io, std.mem.sliceTo(&name_buffer, 0), selector, .{ .lanes = store_core.compiled_lanes });
    try std.testing.expectEqual(@as(usize, store_core.compiled_lanes), reopened.lanes().len);
    try std.testing.expectEqual(count, try queryU64(&reopened, "SELECT count(*) FROM store_lane", .{}));
    try reopened.close();
}

test "store.mysql offline settle proves every held group" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const End = enum { settle, interrupted };
    for (std.enums.values(End)) |end| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const deferral = storage.queue().groupForTesting();
        defer deferral.end();
        const lanes = storage.lanes();
        for (lanes, 0..) |*lane, i| {
            const id = 9100 + @as(u64, i);
            if (end == .interrupted and i == 1) {
                try testing.interruptMysqlGroupOn(&storage, lane, id);
            } else try storage.queue().write(insertHeld, lane, .{id});
            try std.testing.expect(engineOf(lane).mysql.inTransaction());
        }
        if (end == .settle) {
            try storage.settle();
        } else try std.testing.expectError(error.StoreFenced, storage.settle());
        try std.testing.expectEqual(end == .interrupted, storage.isFenced());
        for (lanes, 0..) |*lane, i| {
            const saved = end != .interrupted or i < 1;
            if (saved) try std.testing.expect(!engineOf(lane).mysql.inTransaction());
            try std.testing.expectEqual(@as(u64, @intFromBool(saved)), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{9100 + @as(u64, i)}));
        }
    }
}

const SettleLanes = struct {
    sessions: [2]protocol.Bounded(protocol.max_session_bytes),
    actions: [2]action_domain.ActionAttemptBinding,
};

fn admitSettleLanes(storage: *Store, tmp: *std.testing.TmpDir, comptime label: []const u8) !SettleLanes {
    const first = try testing.configureTestSessionHomedOn(storage, 0, store_core.compiled_lanes, label ++ "-lane-a");
    const second = try testing.configureTestSessionHomedOn(storage, 1, store_core.compiled_lanes, label ++ "-lane-b");
    const a = try action_tests.admitTestBash(storage, tmp, first.slice(), label ++ "-a");
    const b = try action_tests.admitTestBash(storage, tmp, second.slice(), label ++ "-b");
    return .{ .sessions = .{ first, second }, .actions = .{ a, b } };
}

fn settleLaneItem(binding: action_domain.ActionAttemptBinding, text: []const u8) Store.ActionSettleItem {
    return .{ .binding = binding, .code = .succeeded, .result = .{ .value = .{ .text = text } }, .faults = .{} };
}

test "store.mysql independent actions retain stopped and successful results through recovery" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const Case = enum { success, stopped, before_commit, stopped_before_commit, after_commit_answer };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const pair = try admitSettleLanes(&storage, &tmp, "independent-action");
        const stopped = case == .stopped or case == .stopped_before_commit;
        if (stopped) try action_tests.stopSessionForTesting(&storage, "stop-action", pair.sessions[1].slice());
        var wake = try Wake.init();
        defer wake.deinit();
        var a: LaneUnit = .{ .lane = storage.bindTo(&pair.actions[0].session) };
        var b: LaneUnit = .{ .lane = storage.bindTo(&pair.actions[1].session) };
        try std.testing.expect(a.lane.index != b.lane.index);
        a.attach(wake.sender());
        defer detachIndependent(&a);
        b.attach(wake.sender());
        defer detachIndependent(&b);
        const state_a = engineOf(a.lane).mysql.state;
        const state_b = engineOf(b.lane).mysql.state;
        const before_a = state_a.testing_shape.reconnects;
        const before_b = state_b.testing_shape.reconnects;
        if (case == .after_commit_answer) try surveyIndependent(&b);
        state_b.testing_drop = switch (case) {
            .before_commit, .stopped_before_commit => .before_commit,
            .after_commit_answer => .after_commit_answer,
            else => .none,
        };
        var first = settleLaneItem(pair.actions[0], "Lane A result.");
        var second = settleLaneItem(pair.actions[1], "Lane B result.");
        first.result.agents_md = &action_tests.test_agents_md;
        if (!stopped) second.result.agents_md = &action_tests.test_agents_md;
        try a.settleAction(first, false);
        const ticket: store_core.Ticket = .{ .lane = a.lane.index, .serial = a.lane.syncer.askHeld() };
        try b.settleAction(second, false);
        try finishIndependent(&a);
        try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try a.completion().action.result).outcome);
        try std.testing.expect(!storage.isFenced());
        while (!b.advance()) b.awaitForTesting();
        const result = b.completion().action.result;
        try std.testing.expectEqual(if (stopped) ActionSettlement.Outcome.session_stop else ActionSettlement.Outcome.effect, (try result).outcome);
        try std.testing.expectEqual(!stopped, (try result).kept);
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(ticket));
        try std.testing.expect(!storage.redoPending());
        try std.testing.expectEqual(before_a, state_a.testing_shape.reconnects);
        try std.testing.expectEqual(before_b + @as(u64, @intFromBool(case == .before_commit or case == .stopped_before_commit or case == .after_commit_answer)), state_b.testing_shape.reconnects);
        try std.testing.expectEqual(.none, state_b.testing_drop);
        try action_tests.expectResolution(&storage, pair.actions[0].action_id, "succeeded", "Lane A result.");
        try std.testing.expectEqual(@as(u64, 1), try action_tests.sessionCaptures(&storage, pair.sessions[0].slice()));
        if (stopped) {
            try action_tests.expectResolution(&storage, pair.actions[1].action_id, "cancelled", "Cancelled by Session stop.");
        } else {
            try action_tests.expectResolution(&storage, pair.actions[1].action_id, "succeeded", "Lane B result.");
        }
        try std.testing.expectEqual(@as(u64, @intFromBool(!stopped)), try action_tests.sessionCaptures(&storage, pair.sessions[1].slice()));
    }
}

test "store.mysql a lone lane write sends COMMIT with its writes and answers a lost one once" {
    if (!try available()) return error.SkipZigTest;
    const Kind = enum { message, capped_message, configure, model };
    const Lost = enum { none, before_commit, after_commit };
    for (std.enums.values(Kind)) |kind| for (std.enums.values(Lost)) |lost| {
        errdefer std.debug.print("case {s} {s}\n", .{ @tagName(kind), @tagName(lost) });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const session = try testing.configureTestSessionHomedOn(&storage, 0, store_core.compiled_lanes, "lone");
        const binding = if (kind == .model) binding: {
            try testing.submitTestMessage(&storage, &tmp, "lone-model", "lone-model", session.slice(), "question");
            break :binding (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        } else undefined;
        var output: @import("tests.zig").TestOutput = .{};
        try output.openMessage(&tmp, "lone-output", "hello");
        defer output.close();
        const file = try tmp.dir.createFile(std.testing.io, "question", .{ .read = true });
        try file.writeStreamingAll(std.testing.io, "hello");
        try file.sync(std.testing.io);
        var command = try testing.completeMessage("lone-send", session.slice(), file, "hello");
        defer command.removeTemporaryContent(std.testing.io) catch unreachable;
        const large = try std.testing.allocator.alloc(u8, write_batch.group_bytes_cap);
        defer std.testing.allocator.free(large);
        @memset(large, 'a');
        const large_file = try tmp.dir.createFile(std.testing.io, "large", .{ .read = true });
        try large_file.writeStreamingAll(std.testing.io, large);
        try large_file.sync(std.testing.io);
        if (kind == .capped_message) command = try testing.completeMessage("lone-send", session.slice(), large_file, large);
        const next_session = try testing.configureTestSessionHomedOn(&storage, 0, store_core.compiled_lanes, "next");
        const next_file = try tmp.dir.createFile(std.testing.io, "next", .{ .read = true });
        try next_file.writeStreamingAll(std.testing.io, "hello");
        try next_file.sync(std.testing.io);
        defer (if (kind == .capped_message) file else large_file).close(std.testing.io);
        var next_command = try testing.completeMessage("next-send", next_session.slice(), next_file, "hello");
        defer next_command.removeTemporaryContent(std.testing.io) catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try testing.canonicalCwd(std.testing.io, &workspace_buffer);
        var configured_command = try testing.completeConfiguration("lone-configure", "", workspace, "model-a");
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = storage.bindTo(session.slice()[0..change_ring.id_bytes]) };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        var reply: @import("domain/command.zig").MessageReply = undefined;
        var submission: store_core.LaneMessage = .{ .input = .{
            .io = std.testing.io,
            .served = storage.servedSet(),
            .tools = storage.hostTools(),
            .command = &command,
            .committed = null,
            .initial_skills = null,
            .captured = null,
            .reply = &reply,
            .receipt = null,
        }, .faults = .{} };
        var next_reply: @import("domain/command.zig").MessageReply = undefined;
        var successor = submission;
        successor.input.command = &next_command;
        successor.input.reply = &next_reply;
        var configured: @import("domain/configuration.zig").ConfigureReply = undefined;
        var configuration: store_core.Mutation(@import("domain/command.zig").Configure) = .{ .input = .{
            .io = std.testing.io,
            .served = storage.servedSet(),
            .tools = storage.hostTools(),
            .command = &configured_command,
            .preset = null,
            .initial_skills = null,
            .reload_capture = null,
            .allocator = std.heap.c_allocator,
            .committed = null,
            .reply = &configured,
            .receipt = null,
        }, .faults = .{} };
        const state = engineOf(unit.lane).mysql.state;
        state.testing_metrics = .{};
        const before = storage.commitGeneration();
        state.testing_drop = switch (lost) {
            .none => .none,
            .before_commit => .before_commit,
            .after_commit => .after_commit,
        };
        switch (kind) {
            .message, .capped_message => {
                try std.testing.expect(try unit.lane.enqueue(&submission.loan, session.slice(), .fixture));
                if (kind == .capped_message) try std.testing.expect(try unit.lane.enqueue(&successor.loan, next_session.slice(), .fixture));
                try std.testing.expect(unit.receive(false));
            },
            .configure => {
                try std.testing.expect(try unit.lane.enqueue(&configuration.loan, session.slice(), .fixture));
                try std.testing.expect(unit.receive(false));
            },
            .model => try unit.settleModel(.{ .binding = binding, .output = &output.output, .faults = .{} }, false),
        }
        try finishIndependent(&unit);
        try std.testing.expectEqual(.none, state.testing_drop);
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(before + 1, storage.commitGeneration());
        switch (kind) {
            .message, .capped_message => {
                try submission.loan.result;
                try std.testing.expect(!reply.accepted.replayed);
                try std.testing.expectEqual(1, unit.retained.members().len);
                try std.testing.expectEqual(1, try queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            },
            .configure => {
                try configuration.loan.result;
                try std.testing.expect(configured == .accepted);
                try std.testing.expectEqual(3, try queryU64(&storage, "SELECT count(*) FROM session", .{}));
            },
            .model => {
                try std.testing.expect(try unit.nextDelivery().?.answer.model.result == null);
                try std.testing.expectEqual(null, unit.nextDelivery());
                try std.testing.expectEqual(1, try queryU64(&storage, "SELECT count(*) FROM model_call WHERE resolution_code IS NOT NULL", .{}));
                try std.testing.expectEqual(1, try queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
            },
        }
        errdefer std.debug.print("commits {d} inline {d}\n", .{ state.testing_metrics.commits, state.testing_metrics.inline_commits });
        try std.testing.expectEqual(1, state.testing_metrics.commits);
        if (lost == .none) try std.testing.expectEqual(1, state.testing_metrics.inline_commits);
        if (kind == .capped_message) {
            try std.testing.expect(unit.receive(false));
            try finishIndependent(&unit);
            try successor.loan.result;
            try std.testing.expect(!next_reply.accepted.replayed);
            try std.testing.expectEqual(2, try queryU64(&storage, "SELECT count(*) FROM admission", .{}));
        }
    };
}

test "store.mysql a catalog save rebuilt after a lost COMMIT writes every entry" {
    if (!try available()) return error.SkipZigTest;
    const entries = @import("../model_catalog.zig").shipped;
    for ([_]bool{ false, true }) |drop| {
        errdefer std.debug.print("case drop {}\n", .{drop});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = &storage.lanes()[0] };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        const state = engineOf(unit.lane).mysql.state;
        if (drop) state.testing_drop = .before_commit;
        _ = try unit.submit(.{ .catalog_save = .{ .entries = entries, .etag = "rebuilt" } });
        try finishIndependent(&unit);
        try unit.completion().catalog_save;
        try std.testing.expectEqual(.none, state.testing_drop);
        try std.testing.expectEqual(entries.len, try queryU64(&storage, "SELECT count(*) FROM provider_model_fact f JOIN store s ON f.generation=s.catalog_generation WHERE s.slot=1 AND s.catalog_etag='rebuilt'", .{}));
    }
}

test "store.mysql independent lanes close held writes once and fence a dropped group" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const Fault = enum { none, interrupted, before_commit };
    for (std.enums.values(Fault)) |fault| {
        const drop = fault != .none;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const lanes = storage.lanes();
        var actions: [store_core.compiled_lanes]action_domain.ActionAttemptBinding = undefined;
        inline for (&actions, 0..) |*binding, i| {
            const label = std.fmt.comptimePrint("held-{d}", .{i});
            const session = try testing.configureTestSessionHomedOn(&storage, i, store_core.compiled_lanes, label);
            binding.* = try action_tests.admitTestBash(&storage, &tmp, session.slice(), label);
        }
        {
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            for (lanes, 0..) |*lane, i| {
                try storage.queue().write(insertHeld, lane, .{@as(u64, 9400) + i});
                if (i == 1 and fault == .interrupted) {
                    try testing.interruptMysqlGroupOn(&storage, lane, 9451);
                } else {
                    try storage.queue().write(insertHeld, lane, .{@as(u64, 9450) + i});
                }
                try std.testing.expect(engineOf(lane).mysql.inTransaction());
            }
        }
        var wake = try Wake.init();
        defer wake.deinit();
        const units = try std.testing.allocator.alloc(LaneUnit, lanes.len);
        defer std.testing.allocator.free(units);
        for (units, lanes) |*unit, *lane| {
            unit.* = .{ .lane = lane };
            unit.attach(wake.sender());
        }
        defer for (units) |*unit| detachIndependent(unit);
        for (units, actions) |*unit, binding| try unit.settleAction(settleLaneItem(binding, "saved together"), false);
        for (units, 0..) |*unit, i| {
            if (i == 1) continue;
            try finishIndependent(unit);
            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try unit.completion().action.result).outcome);
        }
        const last = &units[1];
        try std.testing.expect(!last.idle());
        const state = engineOf(last.lane).mysql.state;
        const before = state.testing_shape.reconnects;
        if (fault == .before_commit) state.testing_drop = .before_commit;
        while (!last.advance()) last.awaitForTesting();
        try std.testing.expectEqual(before, state.testing_shape.reconnects);
        try std.testing.expectEqual(.none, state.testing_drop);
        try std.testing.expectEqual(drop, last.lost());
        try std.testing.expectEqual(drop, storage.isFenced());
        try std.testing.expect(!storage.redoPending());
        for (lanes, 0..) |*lane, i| {
            const saved = i != 1 or !drop;
            if (saved) {
                try std.testing.expect(!engineOf(lane).mysql.inTransaction());
                try action_tests.expectResolution(&storage, actions[i].action_id, "succeeded", "saved together");
            } else {
                try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{actions[i].action_id}));
            }
            for ([_]u64{ 9400, 9450 }) |base| try std.testing.expectEqual(@as(u64, @intFromBool(saved)), try testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{base + i}));
        }
    }
}

fn openTwoLaneRequests(storage: *Store, tmp: *std.testing.TmpDir) ![2]store_core.AttemptBinding {
    try testing.openMysql(storage, tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    const first = try testing.configureTestSessionHomedOn(storage, 0, store_core.compiled_lanes, "page-lane-a");
    const second = try testing.configureTestSessionHomedOn(storage, 1, store_core.compiled_lanes, "page-lane-b");
    try testing.submitTestMessage(storage, tmp, "page-message-a", "page-message-a", first.slice(), "question");
    try testing.submitTestMessage(storage, tmp, "page-message-b", "page-message-b", second.slice(), "question");
    var found: [2]?store_core.AttemptBinding = .{ null, null };
    for (0..2) |_| {
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        found[storage.bindTo(&binding.session).index] = binding;
    }
    return .{ found[0] orelse return error.TestUnexpectedResult, found[1] orelse return error.TestUnexpectedResult };
}

test "store.mysql independent reads answer a settings page on one lane and an entry page on the other" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const admitted = try openTwoLaneRequests(&storage, &tmp);
    defer storage.close() catch unreachable;
    var settings_page: testing.TestingPage = undefined;
    settings_page.open(&storage, admitted[0]);
    defer settings_page.close();
    var entry_page: testing.TestingPage = undefined;
    entry_page.open(&storage, admitted[1]);
    defer entry_page.close();
    var settings: historical_domain.HistoricalSettings = undefined;
    try entry_page.settings(&settings);
    while (!try entry_page.validateOutputsStep()) {}
    var bytes: usize = 64 * 1024;
    var items: usize = 1024;
    try std.testing.expectError(error.PageRead, entry_page.page.nextEntryStep(0, &bytes, &items));
    try std.testing.expectError(error.PageRead, settings_page.page.settings(&settings));
    var wake = try Wake.init();
    defer wake.deinit();
    var a: LaneUnit = .{ .lane = storage.bindTo(&admitted[0].session) };
    var b: LaneUnit = .{ .lane = storage.bindTo(&admitted[1].session) };
    a.attach(wake.sender());
    defer detachIndependent(&a);
    b.attach(wake.sender());
    defer detachIndependent(&b);
    try a.read(&settings_page.page);
    try answerIndependentPage(&b, &entry_page.page);
    try std.testing.expect(!a.idle());
    try finishIndependent(&a);
    try a.finishPage(&settings_page.page);
    try settings_page.page.settings(&settings);
    bytes = 64 * 1024;
    items = 1024;
    _ = try entry_page.page.nextEntryStep(0, &bytes, &items);
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql independent page loss reissues the read and refused entry leaves the question unanswered" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |drop| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        const admitted = try openTwoLaneRequests(&storage, &tmp);
        defer storage.close() catch {};
        var lane_a: testing.TestingPage = undefined;
        lane_a.open(&storage, admitted[0]);
        defer lane_a.close();
        var lane_b: testing.TestingPage = undefined;
        lane_b.open(&storage, admitted[1]);
        defer lane_b.close();
        var first: historical_domain.HistoricalSettings = undefined;
        var second: historical_domain.HistoricalSettings = undefined;
        try std.testing.expectError(error.PageRead, lane_a.page.settings(&first));
        try std.testing.expectError(error.PageRead, lane_b.page.settings(&second));
        var wake = try Wake.init();
        defer wake.deinit();
        var a: LaneUnit = .{ .lane = storage.bindTo(&admitted[0].session) };
        var b: LaneUnit = .{ .lane = storage.bindTo(&admitted[1].session) };
        a.attach(wake.sender());
        defer detachIndependent(&a);
        b.attach(wake.sender());
        defer detachIndependent(&b);
        try a.read(&lane_a.page);
        if (drop) {
            engineOf(b.lane).mysql.state.testing_drop = .next_pass;
        } else {
            b.lane.shard.batch = .lost;
        }
        defer if (!drop) {
            b.lane.shard.batch = .none;
        };
        try b.read(&lane_b.page);
        try finishIndependent(&a);
        try a.finishPage(&lane_a.page);
        try lane_a.page.settings(&first);
        try finishIndependent(&b);
        try std.testing.expect(!storage.isFenced());
        if (drop) {
            try b.finishPage(&lane_b.page);
            try lane_b.page.settings(&second);
            try std.testing.expect(!storage.redoPending());
            continue;
        }
        try std.testing.expectError(error.StoreFenced, b.finishPage(&lane_b.page));
        try std.testing.expect(!storage.redoPending());
        try std.testing.expect(lane_b.page.read != null);
        try std.testing.expect(lane_b.page.read.?.answer == null);
        try std.testing.expectError(error.PageRead, lane_b.page.settings(&second));
    }
}

fn rootU64(comptime fmt: []const u8, args: anytype) !u64 {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.print(fmt, args);
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try root.query(text.written());
    return readU64(&root);
}

const lane_digest_columns = blk: {
    var columns: []const u8 = "commit_seq";
    for (schema.issued_identities) |issued| columns = columns ++ "," ++ issued.mark();
    break :blk columns;
};

fn storeEpoch(name: []const u8) !u64 {
    return rootU64("SELECT epoch FROM {s}.store WHERE slot=1", .{name});
}

fn laneSeq(name: []const u8, lane: u8) !u64 {
    return rootU64("SELECT commit_seq FROM {s}.store_lane WHERE lane={d}", .{ name, lane });
}

fn laneDigest(name: []const u8, lane: u8) !u64 {
    return rootU64("SELECT CRC32(CONCAT_WS(',',{s})) FROM {s}.store_lane WHERE lane={d}", .{ lane_digest_columns, name, lane });
}

fn expectOpened(storage: *Store, name: []const u8, store_id: *const [2 * schema.store_id_bytes]u8, epoch: u64, lanes: usize) !void {
    const state = engineOf(storage.testingLane()).mysql.state;
    try std.testing.expectEqualStrings(store_id, &state.store_id);
    try std.testing.expectEqual(epoch, try storeEpoch(name));
    try std.testing.expectEqual(epoch, state.epoch);
    const active_lanes = storage.lanes();
    try std.testing.expectEqual(lanes, active_lanes.len);
    var ids: [store_core.compiled_lanes]u64 = undefined;
    for (active_lanes, 0..) |*lane, index| {
        ids[index] = engineOf(lane).mysql.state.connection_id;
        for (ids[0..index]) |earlier| try std.testing.expect(earlier != ids[index]);
    }
}

fn laneLifetime(count: u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = count });
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var selector_buffer: [protocol.max_store_bytes]u8 = undefined;
    const selector = selector_buffer[0..try tmp.dir.realPath(std.testing.io, &selector_buffer)];
    const store_id = engineOf(storage.testingLane()).mysql.state.store_id;
    var epoch = try storeEpoch(name);
    try expectOpened(&storage, name, &store_id, epoch, count);
    const follower_seq = try laneSeq(name, 1);
    const session = try testing.configureTestSessionHomedOn(&storage, 1, count, "t04b");
    try std.testing.expect(try laneSeq(name, 1) > follower_seq);
    try storage.close();
    const digest = try laneDigest(name, 1);

    var one: Store = undefined;
    try testing.openMysqlDatabase(&one, std.testing.io, name, selector, .{ .lanes = 1 });
    epoch += 1;
    try expectOpened(&one, name, &store_id, epoch, 1);
    try std.testing.expectEqual(digest, try laneDigest(name, 1));
    const key = "t04b-pending";
    try testing.submitTestMessage(&one, &tmp, "pending.txt", key, session.slice(), "resume after reopening");
    try one.close();

    var again: Store = undefined;
    try testing.openMysqlDatabase(&again, std.testing.io, name, selector, .{ .lanes = count });
    epoch += 1;
    try expectOpened(&again, name, &store_id, epoch, count);
    const follower = &again.lanes()[1];
    try std.testing.expectEqual(try laneSeq(name, 1), engineOf(follower).mysql.state.commit_seq);
    try std.testing.expect(again.bindToRef(session.slice()) == follower);
    try std.testing.expect(try again.commandExistsFor(key, session.slice()));
    try again.close();
    const mark = try laneDigest(name, 1);

    try testing.openMysqlDatabase(&one, std.testing.io, name, selector, .{ .lanes = 1 });
    defer one.close() catch unreachable;
    try expectOpened(&one, name, &store_id, epoch + 1, 1);
    try std.testing.expectEqual(mark, try laneDigest(name, 1));
    try std.testing.expect(try one.commandExistsFor(key, session.slice()));
    try std.testing.expectEqual(1, (try one.inspectSessionForTesting(session.slice())).pending_messages);
}

test "L1 T04b a Store reopens with K, then one, then K lanes and keeps pending work on return to one" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try available()) return error.SkipZigTest;
    try laneLifetime(store_core.compiled_lanes);
}

test "store.mysql live admission checks the index plan domain without pinning unforced key names" {
    const Alter = struct {
        fn index(name: []const u8, comptime table: []const u8, comptime alteration: []const u8) !void {
            mutex.lockUncancelable(std.testing.io);
            defer mutex.unlock(std.testing.io);
            _ = try connection();
            var buffer: [512]u8 = undefined;
            try run(try std.fmt.bufPrint(&buffer, "ALTER TABLE {s}." ++ table ++ " " ++ alteration, .{name}));
        }

        fn refuses(name: []const u8, tmp: *std.testing.TmpDir, comptime table: []const u8, comptime alteration: []const u8, comptime restoration: []const u8, epoch: *u64) !void {
            try index(name, table, alteration);
            {
                defer index(name, table, restoration) catch @panic("cannot restore index plan property");
                var refused: Store = undefined;
                const admission = testing.openMysql(&refused, tmp, std.testing.io, .{});
                if (admission) |_| try refused.close() else |_| {}
                try std.testing.expectError(error.StoreCatalogMismatch, admission);
                mutex.lockUncancelable(std.testing.io);
                defer mutex.unlock(std.testing.io);
                try expectLockFree(name);
            }
            var repaired: Store = undefined;
            try openLive(&repaired, tmp);
            defer repaired.close() catch unreachable;
            try std.testing.expectEqual(epoch.* + 1, engineOf(repaired.testingLane()).mysql.state.epoch);
            epoch.* = engineOf(repaired.testingLane()).mysql.state.epoch;
            try std.testing.expectEqual(@as(u64, 1), try liveWrite(&repaired, live_noop, .{}));
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    const name_buffer = engineOf(storage.testingLane()).mysql.state.testing_database;
    const name = std.mem.sliceTo(&name_buffer, 0);
    var epoch = engineOf(storage.testingLane()).mysql.state.epoch;
    try storage.close();

    inline for (schema.indexes) |index| {
        inline for (.{
            .{ .alter = "RENAME INDEX " ++ index.name ++ " TO renamed_probe", .restore = "RENAME INDEX renamed_probe TO " ++ index.name, .forceable_only = true },
            .{ .alter = "ALTER INDEX " ++ index.name ++ " INVISIBLE", .restore = "ALTER INDEX " ++ index.name ++ " VISIBLE", .forceable_only = false },
        }) |change| {
            if (comptime !change.forceable_only or schema.mysqlCanForceIndex(index.name))
                try Alter.refuses(name, &tmp, index.table, change.alter, change.restore, &epoch);
        }
    }
    inline for (schema.mysql_forced_uniques) |key| {
        try Alter.refuses(name, &tmp, key.table, "RENAME INDEX " ++ key.column ++ " TO renamed_probe", "RENAME INDEX renamed_probe TO " ++ key.column, &epoch);
    }
    try Alter.refuses(name, &tmp, "model_call", "DROP INDEX model_call_compaction_bases, ADD INDEX model_call_compaction_bases(session_ref,purpose,resolution_code(9),admission_position)", "DROP INDEX model_call_compaction_bases, ADD INDEX model_call_compaction_bases(session_ref,purpose,resolution_code(16),admission_position)", &epoch);
    try Alter.refuses(name, &tmp, "session", "DROP INDEX session_workspace_list, ADD INDEX session_workspace_list(workspace_digest(1),created_seq)", "DROP INDEX session_workspace_list, ADD INDEX session_workspace_list(workspace_digest,created_seq)", &epoch);

    inline for (.{
        .{ "content", "digest" },
        .{ "tool_set_member", "tool_record_id" },
        .{ "model_call", "model_call_context_history" },
    }) |key| {
        try Alter.refuses(name, &tmp, key[0], "ALTER INDEX " ++ key[1] ++ " INVISIBLE", "ALTER INDEX " ++ key[1] ++ " VISIBLE", &epoch);
        try Alter.index(name, key[0], "RENAME INDEX " ++ key[1] ++ " TO renamed_probe");
        defer Alter.index(name, key[0], "RENAME INDEX renamed_probe TO " ++ key[1]) catch @panic("cannot restore unforced index name");
        try openLive(&storage, &tmp);
        epoch = engineOf(storage.testingLane()).mysql.state.epoch;
        try storage.close();
    }
}

test "store.mysql live admission refuses read_only" {
    try refusesGlobal("read_only", "1", error.MysqlReadOnly);
}

test "store.mysql live admission refuses super_read_only" {
    try refusesGlobal("super_read_only", "1", error.MysqlReadOnly);
}

test "store.mysql live admission refuses weak InnoDB commit flush" {
    try refusesGlobal("innodb_flush_log_at_trx_commit", "2", error.MysqlFlushLogUnsafe);
}

test "store.mysql live admission refuses weak binlog sync" {
    try refusesGlobal("sync_binlog", "0", error.MysqlSyncBinlogUnsafe);
}

test "store.mysql live admission refuses statement binlogging" {
    try refusesGlobal("binlog_format", "STATEMENT", error.MysqlStatementBinlog);
}

const store_core = @import("Store.zig");
const transition = @import("transition.zig");
const TestingAsk = @import("tests.zig").TestingAsk;
const TestingScript = @import("tests.zig").TestingScript;
const Mysql = @import("engine/Mysql.zig");
pub const live_noop = rsql.Write(.{
    .sql = "UPDATE store SET epoch=epoch WHERE slot=1",
    .Args = struct {},
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.LiveGuard } },
});
pub const live_guard = rsql.Write(.{
    .sql = "UPDATE store_lane SET commit_seq=commit_seq WHERE lane=0",
    .Args = struct {},
    .expect = .{ .exact = .{ .rows = 2, .otherwise = error.LiveGuard } },
});
pub const live_insert = rsql.Write(.{
    .sql = "INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,?3,zeroblob(?3),0)",
    .Args = struct { id: u64, digest: [32]u8, length: u64 = 0 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn openLive(storage: *Store, tmp: *std.testing.TmpDir) !void {
    if (!try available()) return error.SkipZigTest;
    try testing.openMysql(storage, tmp, std.testing.io, .{});
}

test "store.mysql owned connection permits every legal creator depth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const owned = &engineOf(storage.testingLane()).mysql.state.connection;
    try owned.query("SELECT @@session.cte_max_recursion_depth AS value");
    try std.testing.expectEqual(schema.mysql_recursive_limit, try readU64(owned));
    try owned.query("WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<1001) SELECT max(value) AS value FROM sequence");
    try std.testing.expectEqual(@as(u64, 1001), try readU64(owned));
}

pub fn liveWrite(storage: *Store, comptime S: type, args: S.Args) !u64 {
    const mysql = &engineOf(storage.testingLane()).mysql;
    try mysql.bind(S, &args, 0);
    try mysql.startPass();
    const changed = try mysql.stepWrite();
    mysql.endStatement();
    try mysql.finishPass();
    return changed;
}

test "store.mysql live a pass sent, then read once its answer has arrived, reads what a blocking pass reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const engine = engineOf(storage.testingLane());
    for (0..3) |_| {
        try engine.mysql.bind(live_noop, &.{}, 0);
        try engine.sendPass();
        while (!try engine.answered()) {
            var fds = [_]std.c.pollfd{.{ .fd = engine.socket().?, .events = std.c.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 10_000));
        }
        try engine.receivePass();
        try std.testing.expectEqual(@as(u64, 1), try engine.mysql.stepWrite());
        engine.mysql.endStatement();
        try engine.finishPass();
        try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    }
}

test "store.mysql live an Access pass sent, then received once answered, reads what run reads, with or without queued reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var access: @import("access.zig").Access(.read, error{}) = .open(&entry);
    defer access.deinit();
    var blocking: live_epoch.Result = undefined;
    access.read(live_epoch, .{}, &blocking);
    try access.run();
    for (0..2) |queued| {
        var resumed: live_epoch.Result = undefined;
        if (queued == 1) access.read(live_epoch, .{}, &resumed);
        access.sendPass();
        while (!access.answered()) {
            var fds = [_]std.c.pollfd{.{ .fd = engineOf(storage.testingLane()).socket().?, .events = std.c.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 10_000));
        }
        access.receivePass(null);
        try std.testing.expectEqual(@as(?anyerror, null), access.failure);
        if (queued == 1) try std.testing.expectEqual(blocking.epoch, resumed.epoch);
    }
}

pub fn tableReads(source: *wire.Connection, comptime table: []const u8) !u64 {
    try source.query("SELECT COALESCE(SUM(COUNT_READ),0) FROM performance_schema.table_io_waits_summary_by_table WHERE OBJECT_SCHEMA=DATABASE() AND OBJECT_NAME='" ++ table ++ "'");
    return readU64(source);
}

const HistoryReads = struct {
    turns: u64,
    admissions: u64,

    fn since(end: HistoryReads, start: HistoryReads) HistoryReads {
        return .{ .turns = end.turns - start.turns, .admissions = end.admissions - start.admissions };
    }
};

fn storeHistoryReads(storage: *Store) !HistoryReads {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    const observer = try connection();
    var buffer: [512]u8 = undefined;
    try observer.query(try std.fmt.bufPrint(
        &buffer,
        "SELECT COALESCE(SUM(CASE WHEN OBJECT_NAME='turn' THEN COUNT_READ END),0) AS turns," ++
            "COALESCE(SUM(CASE WHEN OBJECT_NAME='admission' THEN COUNT_READ END),0) AS admissions " ++
            "FROM performance_schema.table_io_waits_summary_by_table WHERE OBJECT_SCHEMA='{s}' AND OBJECT_NAME IN ('turn','admission')",
        .{database(storage)},
    ));
    var columns: rows.Columns(HistoryReads) = undefined;
    var result: ?HistoryReads = null;
    while (!observer.isReady()) switch (try observer.next()) {
        .columns => |n| columns = try rows.readColumns(HistoryReads, observer, n),
        .row => {
            var row: HistoryReads = undefined;
            try rows.decodeRow(HistoryReads, &columns, observer, &row);
            result = row;
        },
        .err => return error.QueryFailed,
        else => {},
    };
    return result orelse error.QueryFailed;
}

test "store.mysql obligation reconciliation reads stay flat in completed Turn history" {
    const fixtures = @import("tests.zig");
    for ([_]bool{ false, true }) |active| {
        var costs: [2]HistoryReads = undefined;
        for ([_]usize{ 10, 10_000 }, &costs) |history, *cost| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLive(&storage, &tmp);
            defer storage.close() catch unreachable;
            const parent = try testing.configureTestSession(&storage, "frontier-cost-parent");
            const child = try testing.configureTestSession(&storage, "frontier-cost-child");
            try testing.attach(&storage, parent.slice(), child.slice());
            if (active) {
                try testing.submitTestMessage(&storage, &tmp, "frontier-cost-input", "frontier-cost-message", child.slice(), "work");
                _ = (try storage.admitNextModelAttempt(.{})).?;
            }
            var buffer: [3072]u8 = undefined;
            const seed = try std.fmt.bufPrint(&buffer, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_at,outcome_position,outcome_content_id) " ++
                "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<{d}) " ++
                "SELECT 100000+value,CASE WHEN value<={d} THEN '{s}' ELSE '{s}' END,100000+value,100000+value,1,'completed',1,1,1 FROM sequence;" ++
                "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<{d}) " ++
                "SELECT 100000+value,CASE WHEN value<={d} THEN '{s}' ELSE '{s}' END,CONCAT('frontier-history-',value),100000+value,1,100000+value,1,1 FROM sequence", .{ 2 * history, history, child.slice(), parent.slice(), 2 * history, history, child.slice(), parent.slice() });
            try rawExec(&storage, "SET SESSION foreign_key_checks=0");
            {
                defer rawExec(&storage, "SET SESSION foreign_key_checks=1") catch @panic("foreign keys stayed off");
                try rawExec(&storage, seed);
            }
            try rawExec(&storage, "ANALYZE TABLE turn,admission,session");
            try fixtures.refreshFrontierForTesting(&storage, child.slice());
            try testing.drainPeerMail(&storage);
            const before = try storeHistoryReads(&storage);
            try fixtures.refreshFrontierForTesting(&storage, child.slice());
            cost.* = (try storeHistoryReads(&storage)).since(before);
            const scan_before = try storeHistoryReads(&storage);
            try rawExec(&storage, "SELECT SUM(turn_id) FROM turn FORCE INDEX(PRIMARY);" ++
                "SELECT SUM(admission_id) FROM admission FORCE INDEX(PRIMARY)");
            const scan = (try storeHistoryReads(&storage)).since(scan_before);
            try std.testing.expect(scan.turns >= 2 * history);
            try std.testing.expect(scan.admissions >= 2 * history);
            try std.testing.expectEqual(@as(u64, if (active) 2 else 0), try queryU64(&storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
            try std.testing.expect(!storage.isFenced());
        }
        std.debug.print("MySQL obligation reconcile active={}: 10={d} Turn/{d} Session admission reads, 10000={d} Turn/{d} Session admission reads (local child)\n", .{
            active, costs[0].turns, costs[0].admissions, costs[1].turns, costs[1].admissions,
        });
        try std.testing.expect(costs[0].turns > 0);
        try std.testing.expect(costs[0].admissions > 0);
        try std.testing.expectEqualDeep(costs[0], costs[1]);
    }
}

test "Store target MySQL owns admitted identity routes and neutral diagnostics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(.mysql, storage.kind());
    const id = engineOf(storage.testingLane()).mysql.state.store_id;
    try std.testing.expectEqualStrings(&id, storage.storeId());
    try std.testing.expect(validStoreId(storage.storeId()));
    const diagnostic = try storage.diagnostic();
    try std.testing.expect(diagnostic == .mysql);
    try std.testing.expectEqualStrings(diagnostic.mysql.doublewrite.slice(), storage.admissionDiagnostic().doublewrite.?);
    try std.testing.expect(storage.hostTools().set_id != 0);
    try std.testing.expect(engineOf(storage.testingLane()).mysql.state.served == &storage.servedSet().*);
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
}

test "Store target MySQL tail failure releases the connection and ownership lock" {
    if (!try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty_tool_set: @import("../tool_record.zig").HostToolSet = .{ .records = &.{}, .digests = &.{} };
    var refused: Store = undefined;
    try std.testing.expectError(error.InvalidHostToolSet, testing.openMysql(&refused, &tmp, std.testing.io, .{ .host_tool_set = &empty_tool_set }));
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    try std.testing.expect(storage.hostTools().set_id != 0);
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
}

fn insertLiveContent(r: anytype, id: u64, digest: [32]u8, length: u64) void {
    if (!r.pendContentRow(&.{ .content_id = id, .digest = digest, .length = length, .private = false, .form = 0 })) r.write(live_insert, .{ .id = id, .digest = digest, .length = length });
    r.recordContentRow(id);
}

test "store.mysql live abandoning an Access drains an already-sent large content chunk" {
    const Case = enum { refused, sent, duplicate };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        const wire_connection = &engineOf(storage.testingLane()).mysql.state.connection;
        const limit = wire_connection.batch_limit;
        defer wire_connection.batch_limit = limit;
        const bytes = try std.testing.allocator.alloc(u8, 32 * 1024);
        defer std.testing.allocator.free(bytes);
        @memset(bytes, 'x');
        const Chunks = struct {
            pub const Guards = error{LiveGuard};
            mysql: *Mysql,
            row: Mysql.insert_head.Args,
            case: Case,

            pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
                const socket = &b.mysql.state.connection;
                if (b.case == .refused) {
                    socket.batch_limit = 16 * 1024;
                    try std.testing.expect(r.pendContentRow(&.{ .content_id = b.row.content_id, .digest = b.row.digest, .length = b.row.length, .private = false, .form = 0 }));
                    r.writeContent(b.row.content_id, b.row.head.bytes);
                    return .commit;
                }
                if (ran == 0) {
                    if (b.case == .duplicate) r.write(Mysql.insert_head, b.row) else r.write(live_noop, .{});
                    return .round;
                }
                socket.batch_limit = 16 * 1024;
                try b.mysql.bind(Mysql.insert_head, &b.row, 0);
                try std.testing.expect(b.mysql.state.long_query);
                try std.testing.expect(!socket.isReady());
                return .done;
            }
        };
        {
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            var chunks: Chunks = .{
                .mysql = &engineOf(storage.testingLane()).mysql,
                .row = .{ .content_id = 9000030, .digest = protocol.contentDigest(bytes), .length = bytes.len, .private = false, .form = 0, .slot = 0, .head = .{ .bytes = bytes } },
                .case = case,
            };
            const before = wire_connection.queries;
            const result = TestingScript(Chunks).run(&entry, &chunks);
            if (case == .refused) {
                try std.testing.expectError(error.StatementFailed, result);
                try std.testing.expectEqual(before, wire_connection.queries);
            } else try result;
        }
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        try std.testing.expect(engineOf(storage.testingLane()).mysql.state.connection.isReady());
        try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000030", .{}));
        try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content_chunk WHERE content_id=9000030", .{}));
        try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
        try std.testing.expect(!storage.isFenced());
    }
}

test "store.mysql live content chunks ride the round of their row, and a stop midchunk sends nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const length = @import("engine/mysql_content.zig").chunk_bytes + 17;
    const bytes = try std.testing.allocator.alloc(u8, length);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'y');
    const Streamed = struct {
        pub const Guards = error{LiveGuard};
        lane: *store_core.Lane,
        bytes: []const u8,
        stopped: bool,
        id: u64 = 0,
        shape: @TypeOf(@as(Mysql.State, undefined).testing_shape) = undefined,
        access_passes: u64 = 0,

        pub fn step(b: *@This(), r: anytype, _: u32) !TestingAsk {
            b.id = try r.identity(.content_id);
            insertLiveContent(r, b.id, protocol.contentDigest(b.bytes), b.bytes.len);
            r.recordContentRow(b.id);
            const sink = try r.contentSink(b.id, b.bytes.len);
            if (!b.stopped) {
                try sink.write(b.bytes, 0);
                sink.close();
                return .commit;
            }
            try sink.write(b.bytes[0..7], 0);
            sink.close();
            b.shape = engineOf(b.lane).mysql.state.testing_shape;
            b.access_passes = b.lane.host.testingAccessPasses().*;
            return .done;
        }
    };
    for ([_]bool{ false, true }) |stopped| {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        const before = engineOf(storage.testingLane()).mysql.state.connection.queries;
        var streamed: Streamed = .{ .lane = entry.lane, .bytes = bytes, .stopped = stopped };
        try TestingScript(Streamed).run(&entry, &streamed);
        const id = streamed.id;
        if (stopped) {
            const shape = streamed.shape;
            const after = engineOf(storage.testingLane()).mysql.state.testing_shape;
            try std.testing.expectEqual(streamed.access_passes, storage.testingAccessPasses().*);
            try std.testing.expectEqual(shape.controls, after.controls);
            try std.testing.expectEqual(before + 1, engineOf(storage.testingLane()).mysql.state.connection.queries);
            try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content_chunk WHERE content_id=?1", .{id}));
        } else {
            try std.testing.expectEqual(before + 2, engineOf(storage.testingLane()).mysql.state.connection.queries);
            try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content_chunk WHERE content_id=?1", .{id}));
            try std.testing.expectEqual(@as(u64, length), try queryU64(&storage, "SELECT length(head)+(SELECT sum(length(bytes)) FROM content_chunk k WHERE k.content_id=c.content_id) FROM content c WHERE content_id=?1", .{id}));
        }
    }
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql live content chunks keep each batch within a small max_allowed_packet" {
    if (!try available()) return error.SkipZigTest;
    const old = old: {
        mutex.lockUncancelable(std.testing.io);
        defer mutex.unlock(std.testing.io);
        _ = try connection();
        const old = try globalValue("max_allowed_packet");
        try setGlobal("max_allowed_packet", "262144");
        break :old old;
    };
    defer {
        mutex.lockUncancelable(std.testing.io);
        defer mutex.unlock(std.testing.io);
        setGlobal("max_allowed_packet", old.slice()) catch @panic("cannot restore max_allowed_packet");
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch {};
    const length = 64 * 1024;
    const bytes = try std.testing.allocator.alloc(u8, length);
    defer std.testing.allocator.free(bytes);
    const Values = struct {
        pub const Guards = error{LiveGuard};
        bytes: []u8,
        ids: [2]u64 = undefined,
        split: bool,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            for (b.ids[ran..], ran..) |*id, i| {
                @memset(b.bytes, 'a' + @as(u8, @intCast(i)));
                id.* = try r.identity(.content_id);
                insertLiveContent(r, id.*, protocol.contentDigest(b.bytes), b.bytes.len);
                r.recordContentRow(id.*);
                const sink = try r.contentSink(id.*, b.bytes.len);
                defer sink.close();
                try sink.write(b.bytes, 0);
                if (b.split and i == 0) return .round;
            }
            return .commit;
        }
    };
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var values: Values = .{ .bytes = bytes, .split = false };
    const passes = storage.testingAccessPasses().*;
    try std.testing.expectError(error.ContentWriteFailed, TestingScript(Values).run(&entry, &values));
    try std.testing.expectEqual(passes, storage.testingAccessPasses().*);
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    const before = engineOf(storage.testingLane()).mysql.state.connection.queries;
    values.split = true;
    try TestingScript(Values).run(&entry, &values);
    const ids = values.ids;
    try std.testing.expectEqual(before + 3, engineOf(storage.testingLane()).mysql.state.connection.queries);
    for (ids) |id| try std.testing.expectEqual(@as(u64, length), try queryU64(&storage, "SELECT length(head) FROM content WHERE content_id=?1", .{id}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql live the session settings set on connect hold for later messages that carry none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const conn = &engineOf(storage.testingLane()).mysql.state.connection;
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    try std.testing.expect(conn.settings_applied);
    try conn.query("SELECT @@session.collation_connection,INSTR(@@session.sql_mode,'NO_BACKSLASH_ESCAPES')>0," ++
        "@@session.group_concat_max_len=@@session.max_allowed_packet,@@session.cte_max_recursion_depth,@@session.autocommit," ++
        "INSTR(@@session.optimizer_switch,'block_nested_loop=off')>0," ++
        "INSTR(@@session.optimizer_switch,'duplicateweedout=off')>0,@@session.transaction_isolation");
    const Row = struct { collation: Bounded(64), escapes_off: u64, group_concat: u64, recursion: u64, autocommit: u64, nested_loop_off: u64, weedout_off: u64, isolation: Bounded(32) };
    var columns: rows.Columns(Row) = undefined;
    var got: ?Row = null;
    while (!conn.isReady()) switch (try conn.next()) {
        .columns => |n| columns = try rows.readColumns(Row, conn, n),
        .row => {
            var row: Row = undefined;
            try rows.decodeRow(Row, &columns, conn, &row);
            got = row;
        },
        .rows_end => {},
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("utf8mb4_0900_bin", got.?.collation.slice());
    try std.testing.expectEqual(@as(u64, 1), got.?.escapes_off);
    try std.testing.expectEqual(@as(u64, 1), got.?.group_concat);
    try std.testing.expectEqual(schema.mysql_recursive_limit, got.?.recursion);
    try std.testing.expectEqual(@as(u64, 1), got.?.autocommit);
    try std.testing.expectEqual(@as(u64, 1), got.?.nested_loop_off);
    try std.testing.expectEqual(@as(u64, 1), got.?.weedout_off);
    try std.testing.expectEqualStrings("READ-COMMITTED", got.?.isolation.slice());
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    try std.testing.expect(!storage.isFenced());
}

const Drop = @TypeOf(@as(@import("engine/Mysql.zig").State, undefined).testing_drop);

pub const live_count = rsql.Read(.{
    .sql = "SELECT count(*) AS n FROM content WHERE content_id=?1",
    .Args = struct { id: u64 },
    .Row = struct { n: u64 },
    .cardinality = .one,
});

pub fn commitThenCount(storage: *Store, id: u64) !u64 {
    const mysql = &engineOf(storage.testingLane()).mysql;
    try mysql.queueCommit();
    try mysql.bind(live_count, &.{ .id = id }, 0);
    try mysql.startPass();
    return countAfterCommit(storage);
}

pub fn countAfterCommit(storage: *Store) !u64 {
    const mysql = &engineOf(storage.testingLane()).mysql;
    if (!try mysql.nextRow()) return error.TestUnexpectedResult;
    var row: live_count.Row = undefined;
    try mysql.decodeRow(live_count.Row, &row, null);
    mysql.endStatement();
    try mysql.finishPass();
    return row.n;
}

pub fn insertHeld(lane: *store_core.Lane, id: u64) !void {
    const entry = try store_core.enterFixture(lane, .none);
    defer entry.release();
    var insert: LiveInsert = .{ .lane = lane, .id = id };
    return insert.run(&entry, store_core.Ordinary.none);
}

const LiveInsert = struct {
    pub const Guards = error{LiveGuard};
    lane: *store_core.Lane,
    id: u64,
    touch: ?u64 = null,
    refuse: ?u64 = null,
    room: ?usize = null,
    limit: ?usize = null,
    survey: ?change_ring.Actions = null,

    pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
        if (ran == 0) r.write(live_insert, .{ .id = b.id, .digest = protocol.contentDigest(std.mem.asBytes(&b.id)), .length = 0 });
        if (b.room) |room| {
            const wire_connection = &engineOf(b.lane).mysql.state.connection;
            b.limit = wire_connection.batch_limit;
            wire_connection.batch_limit = b.limit.? - (wire_connection.batchRoom() - room);
        }
        if (b.survey) |actions| b.lane.touchedForTesting().add(.{ .session = "survey".*, .workspace = 1, .moved = true, .actions = actions });
        if (b.touch) |other| r.write(live_touch, .{ .id = other });
        if (b.refuse) |other| r.write(live_refuse, .{ .id = other });
        return .commit;
    }

    fn run(b: *@This(), entry: *const store_core.Entry, comptime Expected: type) !void {
        defer if (b.limit) |limit| {
            engineOf(b.lane).mysql.state.connection.batch_limit = limit;
        };
        return entry.finishTransaction(Expected, .{}, TestingScript(LiveInsert).run(entry, b));
    }
};

fn insertTouching(lane: *store_core.Lane, id: u64, other: u64) !void {
    const entry = try store_core.enterFixture(lane, .none);
    defer entry.release();
    var insert: LiveInsert = .{ .lane = lane, .id = id, .touch = other };
    return insert.run(&entry, error{LiveGuard});
}

test "store.mysql live a lone write sends its transaction, its writes with their row guards and its COMMIT as one message" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const state = engineOf(storage.testingLane()).mysql.state;
    const before = state.connection.queries;
    try storage.queue().write(insertTouching, storage.testingLane(), .{ 9000400, 9000400 });
    try std.testing.expectEqual(before + 1, state.connection.queries);
    try std.testing.expect(!engineOf(storage.testingLane()).mysql.inTransaction());
    try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000400", .{}));
}

fn insertRefused(lane: *store_core.Lane, id: u64, other: u64) !void {
    const entry = try store_core.enterFixture(lane, .none);
    defer entry.release();
    var insert: LiveInsert = .{ .lane = lane, .id = id, .refuse = other };
    return insert.run(&entry, error{LiveGuard});
}

test "store.mysql live a write whose count is a refusal stops its message before COMMIT, then rolls back, and its refusal saves nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const state = engineOf(storage.testingLane()).mysql.state;
    try storage.queue().write(insertTouching, storage.testingLane(), .{ 9000402, 9000402 });
    const seq = state.commit_seq;
    var before = state.connection.queries;
    try std.testing.expectError(error.LiveGuard, storage.queue().write(insertRefused, storage.testingLane(), .{ 9000403, 9000499 }));
    try std.testing.expectEqual(before + 2, state.connection.queries);
    try std.testing.expect(!storage.isFenced());
    try std.testing.expectEqual(seq, try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
    try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000403", .{}));
    before = state.connection.queries;
    try storage.queue().write(insertRefused, storage.testingLane(), .{ 9000404, 9000402 });
    try std.testing.expectEqual(before + 1, state.connection.queries);
    try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000404", .{}));
}

test "store.mysql live a refusal after writes inside a held group rolls the group back and fences the Store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch {};
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    try storage.queue().write(insertHeld, storage.testingLane(), .{9000500});
    try std.testing.expect(engineOf(storage.testingLane()).mysql.inTransaction());
    try storage.queue().write(insertHeld, storage.testingLane(), .{9000501});
    if (storage.queue().write(insertRefused, storage.testingLane(), .{ 9000502, 9000599 })) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(!engineOf(storage.testingLane()).mysql.inTransaction());
    try std.testing.expect(storage.isFenced());
    try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id BETWEEN 9000500 AND 9000502", .{}));
}

test "store.mysql live a write whose row check fails saves nothing, since its row guard stops the message before its COMMIT" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch {};
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    const before = queries.*;
    try std.testing.expectError(error.CorruptStore, storage.queue().write(insertTouching, storage.testingLane(), .{ 9000401, 9000499 }));
    try std.testing.expectEqual(before + 2, queries.*);
    if (engineOf(storage.testingLane()).mysql.state.failure) |failure| try std.testing.expect(failure != error.FailedAfterCommit);
    try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000401", .{}));
}

test "store.mysql live a lone write whose COMMIT cannot fit refuses without sending a prefix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    try storage.queue().write(insertTouching, storage.testingLane(), .{ 9000405, 9000405 });
    const before = queries.*;
    try std.testing.expectError(error.StatementFailed, storage.queue().write(insertTouchingWithRoom, storage.testingLane(), .{ 9000406, 9000405, Mysql.fence_bytes }));
    try std.testing.expectEqual(before, queries.*);
    try std.testing.expect(!storage.isFenced());
    try std.testing.expect(!engineOf(storage.testingLane()).mysql.inTransaction());
    try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000406", .{}));
}

fn insertTouchingWithRoom(lane: *store_core.Lane, id: u64, other: u64, room: usize) !void {
    const entry = try store_core.enterFixture(lane, .none);
    defer entry.release();
    var insert: LiveInsert = .{ .lane = lane, .id = id, .touch = other, .room = room };
    return insert.run(&entry, error{StatementFailed});
}

fn insertWithSurvey(lane: *store_core.Lane, id: u64, room: ?usize) !void {
    const entry = try store_core.enterFixture(lane, .none);
    defer entry.release();
    var insert: LiveInsert = .{ .lane = lane, .id = id, .room = room, .survey = .none };
    return insert.run(&entry, store_core.Ordinary.none);
}

test "store.mysql live a lone write saves in one message and carries the survey whenever it fits behind the COMMIT" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    storage.testing_oracles = false;
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    var id: u64 = 9000900;
    var carried: [2]bool = .{ false, false };
    var room: usize = Mysql.fence_bytes + 8;
    while (room <= 32768) : (room *= 2) {
        const before = queries.*;
        try storage.queue().write(insertWithSurvey, storage.testingLane(), .{ id, room });
        try std.testing.expectEqual(before + 1, queries.*);
        try std.testing.expect(!storage.isFenced());
        _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
        const asked = queries.* - before - 1;
        try std.testing.expect(asked <= 1);
        carried[@intFromBool(asked == 0)] = true;
        if (asked == 1) try std.testing.expect(!carried[1]);
        try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
        id += 1;
    }
    try std.testing.expect(carried[1]);
}

test "store.mysql live a held write keeps its message whole whether or not the batch has room for the survey" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    storage.testing_oracles = false;
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    var id: u64 = 9000950;
    var carried: [2]bool = .{ false, false };
    var room: usize = 32;
    while (room <= 32768) : (room *= 2) {
        const before = queries.*;
        try storage.queue().write(insertWithSurvey, storage.testingLane(), .{ id, room });
        try std.testing.expectEqual(before + 1, queries.*);
        try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
        try std.testing.expect(!storage.isFenced());
        _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
        const asked = queries.* - before - 1;
        try std.testing.expect(asked <= 1);
        carried[@intFromBool(asked == 0)] = true;
        if (asked == 1) try std.testing.expect(!carried[1]);
        id += 1;
    }
    try std.testing.expect(carried[0] and carried[1]);
    try storage.settle();
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expectEqual(id - 9000950, try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id>=?1", .{9000950}));
}

test "store.mysql live a carried survey whose read fails fences as the Host's own does, and the write stands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch |err| {
        std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
    };
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    const generation = storage.commitGeneration();
    try rawExec(&storage, "RENAME TABLE session_state TO session_state_gone");
    try storage.queue().write(insertWithSurvey, storage.testingLane(), .{ 9000950, null });
    try std.testing.expect(storage.isFenced());
    try std.testing.expectEqual(generation + 1, storage.commitGeneration());
    try std.testing.expectEqual(generation, storage.settledGeneration());
    try std.testing.expectError(error.StoreFenced, storage.diagnostic());
    try rawExec(&storage, "RENAME TABLE session_state_gone TO session_state");
    try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000950", .{}));
}

test "store.mysql live a lone write whose fence fails saves nothing, though COMMIT shares its message" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch |err| {
        std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
    };
    try exec(&storage, "UPDATE store_lane SET commit_seq=commit_seq+1 WHERE lane=0", .{});
    if (storage.queue().write(insertHeld, storage.testingLane(), .{9000500})) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(storage.isFenced());
    try std.testing.expectEqual(error.OwnershipLost, engineOf(storage.testingLane()).mysql.state.failure.?);
    try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000500", .{}));
}

test "store.mysql live a write after someone deletes the store row saves nothing, alone or queued" {
    inline for (.{ false, true }) |queued| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch |err| {
            std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
        };
        try exec(&storage, "DELETE FROM store WHERE slot=1", .{});
        if (queued) {
            try engineOf(storage.testingLane()).mysql.control(.begin);
            try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_insert, .{ .id = 9000500, .digest = protocol.contentDigest(std.mem.asBytes(&@as(u64, 9000500))), .length = 0 }));
            try std.testing.expectError(error.OwnershipLost, engineOf(storage.testingLane()).mysql.control(.commit));
        } else {
            if (storage.queue().write(insertHeld, storage.testingLane(), .{9000500})) |_| return error.TestUnexpectedResult else |_| {}
            try std.testing.expect(storage.isFenced());
        }
        try std.testing.expectEqual(error.OwnershipLost, engineOf(storage.testingLane()).mysql.state.failure.?);
        try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000500", .{}));
    }
}

fn bumpOwner(comptime column: []const u8) []const u8 {
    if (comptime std.mem.eql(u8, column, "epoch")) return "UPDATE store SET epoch=epoch+1 WHERE slot=1";
    return "UPDATE store_lane SET " ++ column ++ "=" ++ column ++ "+1 WHERE lane=0";
}

pub fn liveBackupFence(comptime column: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch |err| {
        std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
    };
    try exec(&storage, bumpOwner(column), .{});
    try engineOf(storage.testingLane()).mysql.control(.begin);
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    try std.testing.expectError(error.OwnershipLost, engineOf(storage.testingLane()).mysql.control(.commit));
    try std.testing.expectEqual(error.OwnershipLost, engineOf(storage.testingLane()).mysql.state.failure.?);
    try std.testing.expectError(error.OwnershipLost, engineOf(storage.testingLane()).mysql.check());
}

const live_touch = rsql.Write(.{
    .sql = "UPDATE content SET private=private WHERE content_id=?1",
    .Args = struct { id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const live_refuse = rsql.Write(.{
    .sql = "UPDATE content SET private=private WHERE content_id=?1",
    .Args = struct { id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.LiveGuard } },
});

fn openPeer(storage: *Store, peer: *wire.Connection) !void {
    const config = (try dialect.rootConfig()).?;
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try peer.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = database(storage) }, &refusal.writer);
}

test "store.mysql live a blocked round expires and fences the Store without saving a partial write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch {};
    const locked = 9000700;
    const inserted = 9000701;
    _ = try liveWrite(&storage, live_insert, .{ .id = locked, .digest = protocol.contentDigest("deadline lock") });
    const state = engineOf(storage.testingLane()).mysql.state;
    const seq = state.commit_seq;
    const Blocked = struct {
        attempts: usize = 0,

        fn write(lane: *store_core.Lane, b: *@This()) !void {
            b.attempts += 1;
            const source = &engineOf(lane).mysql.state.connection;
            const deadline = source.deadline_ms;
            source.deadline_ms = 10;
            defer source.deadline_ms = deadline;
            try insertTouching(lane, inserted, locked);
        }
    };
    var blocked: Blocked = .{};
    {
        const peer = try std.testing.allocator.create(wire.Connection);
        defer std.testing.allocator.destroy(peer);
        try openPeer(&storage, peer);
        defer peer.close();
        try peer.query("START TRANSACTION;UPDATE content SET private=private WHERE content_id=9000700");
        try drain(peer, null);
        try std.testing.expectError(error.CanonicalRollbackFailed, storage.queue().write(Blocked.write, storage.testingLane(), .{&blocked}));
    }
    try std.testing.expectEqual(1, blocked.attempts);
    try std.testing.expect(storage.isFenced());
    // MySQL: it can still finish the abandoned round once the lock is free, so the write is saved whole or not at all.
    try std.testing.expectEqual(seq, try queryU64(&storage, "SELECT commit_seq-(SELECT count(*) FROM content WHERE content_id=?1) FROM store_lane WHERE lane=0", .{inserted}));
}

test "store.mysql live a lane's commit waits for a Host's epoch raise in flight and never for another lane's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch |err| {
        std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
    };
    const touched = 9000710;
    _ = try liveWrite(&storage, live_insert, .{ .id = touched, .digest = protocol.contentDigest("lane fence") });
    const state = engineOf(storage.testingLane()).mysql.state;
    const seq = state.commit_seq;
    const peer = try std.testing.allocator.create(wire.Connection);
    defer std.testing.allocator.destroy(peer);
    try openPeer(&storage, peer);
    defer peer.close();

    const lane_columns = comptime blk: {
        var columns: []const u8 = "lane,commit_seq";
        for (schema.issued_identities) |issued| columns = columns ++ "," ++ issued.mark();
        break :blk columns;
    };
    var text: [512]u8 = undefined;
    try peer.query("INSERT INTO store_lane(" ++ lane_columns ++ ") SELECT 1," ++ lane_columns["lane,".len..] ++ " FROM store_lane WHERE lane=0");
    try drain(peer, null);
    try peer.query(try std.fmt.bufPrint(&text, "START TRANSACTION;UPDATE store_lane SET commit_seq=IF(commit_seq={d} AND (SELECT epoch FROM store WHERE slot=1 FOR SHARE)={d},commit_seq+1,NULL) WHERE lane=1", .{ seq, state.epoch }));
    try drain(peer, null);
    try storage.queue().write(insertTouching, storage.testingLane(), .{ 9000711, touched });
    try std.testing.expectEqual(seq + 1, state.commit_seq);
    try peer.query("ROLLBACK");
    try drain(peer, null);

    try peer.query("START TRANSACTION;UPDATE store SET epoch=epoch WHERE slot=1");
    try drain(peer, null);
    try std.testing.expectError(error.StatementFailed, storage.queue().write(insertTouching, storage.testingLane(), .{ 9000712, touched }));
    try std.testing.expect(storage.isFenced());
    try peer.query("ROLLBACK");
    try drain(peer, null);
    try peer.query("SELECT commit_seq FROM store_lane WHERE lane=0");
    try std.testing.expectEqual(seq + 1, try readU64(peer));
    try peer.query("SELECT count(*) FROM content WHERE content_id=9000712");
    try std.testing.expectEqual(0, try readU64(peer));
}

test "store.mysql live deadlock victim keeps no sent transaction evidence for the next write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const a: u64 = 9000040;
    const b: u64 = 9000041;
    _ = try liveWrite(&storage, live_insert, .{ .id = a, .digest = protocol.contentDigest("deadlock-a") });
    _ = try liveWrite(&storage, live_insert, .{ .id = b, .digest = protocol.contentDigest("deadlock-b") });

    const peer = try std.testing.allocator.create(wire.Connection);
    defer std.testing.allocator.destroy(peer);
    try openPeer(&storage, peer);
    defer peer.close();
    try peer.query("START TRANSACTION;INSERT INTO content(content_id,digest,byte_length,private) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<32) SELECT 9000100+i,UNHEX(SHA2(i,256)),0,0 FROM n;UPDATE content SET private=private WHERE content_id=9000040");
    try drain(peer, null);
    const Touches = struct {
        pub const Guards = error{LiveGuard};
        storage: *Store,
        peer: *wire.Connection,
        rows: []const u64,
        ended: ?bool = null,

        pub fn step(t: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (t.rows.len == 1) {
                r.write(live_touch, .{ .id = t.rows[0] });
                return .done;
            }
            if (ran == t.rows.len) return .done;
            if (ran == 1) try t.peer.query("UPDATE content SET private=private WHERE content_id=9000041");
            r.write(live_touch, .{ .id = t.rows[ran] });
            return .round;
        }

        pub fn failed(t: *@This()) void {
            t.ended = !engineOf(t.storage.testingLane()).inTransaction();
        }
    };
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var touches: Touches = .{ .storage = &storage, .peer = peer, .rows = &.{ b, a } };
        try std.testing.expectError(error.StatementFailed, TestingScript(Touches).run(&entry, &touches));
        try std.testing.expectEqual(@as(?bool, true), touches.ended);
    }
    try drain(peer, null);
    try peer.query("ROLLBACK");
    try drain(peer, null);

    const before = engineOf(storage.testingLane()).mysql.state.connection.queries;
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var touch: Touches = .{ .storage = &storage, .peer = peer, .rows = &.{a} };
        try TestingScript(Touches).run(&entry, &touch);
    }
    try std.testing.expectEqual(@as(u64, 0), engineOf(storage.testingLane()).mysql.state.connection.queries - before);
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql live unchanged UPDATE reports observed latency rounds and fixed buffer sizes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    var elapsed: [5]i128 = undefined;
    const before = engineOf(storage.testingLane()).mysql.state.connection.queries;
    for (&elapsed) |*sample| {
        const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds;
        try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
        sample.* = std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds - start;
    }
    const queries = engineOf(storage.testingLane()).mysql.state.connection.queries - before;
    try std.testing.expectEqual(@as(u64, elapsed.len), queries);
    std.mem.sort(i128, &elapsed, {}, std.sort.asc(i128));
    std.debug.print("MySQL CI observation (not A/B): unchanged UPDATE median {d} ns, range {d}..{d} ns, {d} samples, {d} COM_QUERY; State {d} bytes, Connection {d} bytes (included in State), receive buffer {d} bytes, batch text capacity {d} bytes; heap column kinds {d} bytes. No Private_Dirty/PSS/RSS sampling; excludes allocator/OpenSSL allocations.\n", .{
        elapsed[2],           elapsed[0],               elapsed[4],                    elapsed.len,      queries,
        @sizeOf(Mysql.State), @sizeOf(wire.Connection), wire.mysql.receive_buffer_min, wire.batch_bytes, engineOf(storage.testingLane()).mysql.state.kinds.len * @sizeOf(rows.Kind),
    });
}

const LinuxMemory = struct {
    private_dirty_kib: u64 = 0,
    anonymous_kib: u64 = 0,
    pss_kib: u64 = 0,
    rss_kib: u64 = 0,

    fn parse(text: []const u8) !LinuxMemory {
        var sample: LinuxMemory = .{};
        var seen: u8 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            inline for (.{
                .{ "Private_Dirty", "private_dirty_kib" },
                .{ "Anonymous", "anonymous_kib" },
                .{ "Pss", "pss_kib" },
                .{ "Rss", "rss_kib" },
            }, 0..) |field, index| {
                if (std.mem.eql(u8, line[0..colon], field[0])) {
                    var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
                    const value = try std.fmt.parseInt(u64, words.next() orelse return error.InvalidSmapsRollup, 10);
                    if (!std.mem.eql(u8, words.next() orelse return error.InvalidSmapsRollup, "kB")) return error.InvalidSmapsRollup;
                    if (words.next() != null) return error.InvalidSmapsRollup;
                    @field(sample, field[1]) = value;
                    seen |= @as(u8, 1) << index;
                }
            }
        }
        if (seen != 15) return error.IncompleteSmapsRollup;
        return sample;
    }

    fn read() !LinuxMemory {
        const file = try std.Io.Dir.cwd().openFile(std.testing.io, os.memory_rollup_path, .{});
        defer file.close(std.testing.io);
        var buffer: [8192]u8 = undefined;
        var filled: usize = 0;
        while (filled < buffer.len) {
            const n = file.readStreaming(std.testing.io, &.{buffer[filled..]}) catch |err| switch (err) {
                error.EndOfStream => return parse(buffer[0..filled]),
                else => return err,
            };
            filled += n;
        }
        return error.SmapsRollupTooLarge;
    }

    fn print(sample: LinuxMemory, rep: usize, phase: []const u8) void {
        std.debug.print("MySQL native UNIT PROCESS memory rep={d} phase={s}: Private_Dirty={d} KiB Anonymous={d} KiB Pss={d} KiB Rss={d} KiB\n", .{
            rep, phase, sample.private_dirty_kib, sample.anonymous_kib, sample.pss_kib, sample.rss_kib,
        });
    }
};

const live_epoch = rsql.Read(.{
    .sql = "SELECT epoch FROM store WHERE slot=1",
    .Args = struct {},
    .Row = struct { epoch: u64 },
    .cardinality = .one,
});

fn liveReadEpoch(storage: *Store) !u64 {
    const mysql = &engineOf(storage.testingLane()).mysql;
    try mysql.bind(live_epoch, &.{}, 0);
    try mysql.startPass();
    try std.testing.expect(try mysql.nextRow());
    var row: live_epoch.Row = undefined;
    try mysql.decodeRow(live_epoch.Row, &row, null);
    try std.testing.expect(!try mysql.nextRow());
    mysql.endStatement();
    try mysql.finishPass();
    return row.epoch;
}

test "store.mysql live Linux unit process idle and fixed workload private memory observations" {
    if (!os.proc_memory) return error.SkipZigTest;
    if (!try available()) return error.SkipZigTest;
    std.debug.print("MySQL memory evidence: 3 fresh Stores in this native UNIT PROCESS, not isolated Host/per-Store memory. Includes fixture/root/schema setup and unit-process allocator history. Unix socket only: TLS not measured. No trim/madvise, warmup, discarded repetitions or acceptance thresholds. Kernel kB reported as exact KiB; process tree not sampled.\n", .{});
    for (0..3) |rep| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const before = try LinuxMemory.read();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        var closed = false;
        defer if (!closed) storage.close() catch unreachable;
        const idle = try LinuxMemory.read();
        const queries_before = engineOf(storage.testingLane()).mysql.state.connection.queries;
        const epoch = engineOf(storage.testingLane()).mysql.state.epoch;
        for (0..16) |_| {
            try std.testing.expectEqual(@as(u64, 1), try liveWrite(&storage, live_noop, .{}));
            try std.testing.expectEqual(epoch, try liveReadEpoch(&storage));
        }
        const queries = engineOf(storage.testingLane()).mysql.state.connection.queries - queries_before;
        try std.testing.expectEqual(@as(u64, 32), queries);
        try std.testing.expect(!storage.isFenced());
        const after_work = try LinuxMemory.read();
        closed = true;
        try storage.close();
        const after_close = try LinuxMemory.read();
        before.print(rep + 1, "before-open");
        idle.print(rep + 1, "idle-after-open");
        after_work.print(rep + 1, "after-16-fixed-read-write-pairs");
        after_close.print(rep + 1, "after-close");
        const dirty_delta = @as(i128, after_work.private_dirty_kib) - @as(i128, idle.private_dirty_kib);
        std.debug.print("MySQL native UNIT PROCESS rep={d}: workload COM_QUERY={d}, postwork-minus-idle Private_Dirty={d} KiB; amortized {d} bytes/query is arithmetic only, not measured per-call allocation or a Host memory claim.\n", .{
            rep + 1, queries, dirty_delta, @divTrunc(dirty_delta * 1024, queries),
        });
    }
}

test "store.mysql Linux memory observation reads proc without a database" {
    if (!os.proc_memory) return error.SkipZigTest;
    const sample = try LinuxMemory.read();
    try std.testing.expect(sample.rss_kib > 0);
}

test "Linux memory observation parses all four exact KiB counters" {
    const sample = try LinuxMemory.parse("0000-ffff [rollup]\nRss: 31 kB\nPss: 23 kB\nPrivate_Dirty: 17 kB\nAnonymous: 11 kB\nOther: 7 kB\n");
    try std.testing.expectEqual(@as(u64, 17), sample.private_dirty_kib);
    try std.testing.expectEqual(@as(u64, 11), sample.anonymous_kib);
    try std.testing.expectEqual(@as(u64, 23), sample.pss_kib);
    try std.testing.expectEqual(@as(u64, 31), sample.rss_kib);
    try std.testing.expectError(error.IncompleteSmapsRollup, LinuxMemory.parse("Private_Dirty: 17 kB\n"));
    try std.testing.expectError(error.InvalidSmapsRollup, LinuxMemory.parse("Private_Dirty: 17 MB\n"));
}

test "store.mysql live buffered payloads keep streamed query budgets under queue and packet pressure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const chunk = schema.content_chunk_bytes;
    const bytes = try std.testing.allocator.alloc(u8, 13 * chunk + 17);
    defer std.testing.allocator.free(bytes);
    const Value = struct {
        pub const Guards = error{LiveGuard};
        storage: *Store,
        value: []const u8,
        digest: [32]u8,
        buffered: bool,
        noop: bool,
        id: u64 = 0,
        before: u64 = 0,

        page: usize = @import("pass_plan.zig").capacity(.write) * @as(usize, chunk),
        sink: ?@import("access.zig").ContentSink = null,

        pub fn step(v: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran == 0) {
                v.id = try r.identity(.content_id);
                v.before = engineOf(v.storage.testingLane()).mysql.state.connection.queries;
                insertLiveContent(r, v.id, v.digest, v.value.len);
                if (!v.buffered) v.sink = try r.contentSink(v.id, v.value.len);
            }
            const start = ran * v.page;
            const end = @min(start + v.page, v.value.len);
            if (v.sink) |sink| {
                try sink.write(v.value[start..end], start);
            } else if (start == 0) {
                r.writeContent(v.id, v.value[0..end]);
            } else {
                var offset = start;
                while (offset < end) : (offset += chunk) r.write(Mysql.insert_chunk, .{
                    .content_id = v.id,
                    .chunk_index = offset / chunk,
                    .bytes = .{ .bytes = v.value[offset..@min(offset + chunk, end)] },
                });
            }
            if (end < v.value.len) return .round;
            if (v.sink) |sink| sink.close();
            if (v.noop) r.write(live_noop, .{});
            return .commit;
        }

        pub fn failed(v: *@This()) void {
            if (v.sink) |sink| sink.close();
        }
    };
    for ([_]usize{ 0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk + 17, bytes.len }) |length| {
        for ([_]bool{ false, true }) |buffered| {
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            @memset(bytes, if (buffered) 'b' else 's');
            var key: [64]u8 = undefined;
            const digest = protocol.contentDigest(try std.fmt.bufPrint(&key, "budget-{d}-{any}", .{ length, buffered }));
            var value: Value = .{ .storage = &storage, .value = bytes[0..length], .digest = digest, .buffered = buffered, .noop = true };
            try TestingScript(Value).run(&entry, &value);
            const id = value.id;
            const queries: u64 = if (length > 12 * chunk) 3 else 2;
            try std.testing.expectEqual(value.before + queries, engineOf(storage.testingLane()).mysql.state.connection.queries);
            const chunks: u64 = if (length == 0) 0 else @intCast((length - 1) / chunk);
            try std.testing.expectEqual(chunks, try queryU64(&storage, "SELECT count(*) FROM content_chunk WHERE content_id=?1", .{id}));
        }
    }
    const connection_state = &engineOf(storage.testingLane()).mysql.state.connection;
    const limit = connection_state.batch_limit;
    defer connection_state.batch_limit = limit;
    connection_state.batch_limit = 2 * chunk + 2048;
    for ([_]bool{ false, true }) |buffered| {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var value: Value = .{ .storage = &storage, .value = bytes[0 .. 2 * chunk], .digest = protocol.contentDigest(if (buffered) "packet-buffered" else "packet-streamed"), .buffered = buffered, .noop = false, .page = chunk };
        try TestingScript(Value).run(&entry, &value);
        try std.testing.expectEqual(value.before + 3, connection_state.queries);
    }
}

const single_owner = rsql.Read(.{
    .sql = "SELECT commit_seq FROM store_lane WHERE lane=0",
    .Args = struct {},
    .Row = struct { commit_seq: u64 },
    .cardinality = .one,
});

const LiveSingle = struct {
    pub const rounds = transition.rounds(.{ .read = .{.branch}, .write = .{.branch} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .single;
    pub const begin: ?rounds.At = .read;
    pub const Input = struct {
        lane: *store_core.Lane,
        read: enum { none, queued, run } = .none,
        write: union(enum) { none, insert: struct { id: u64, text: []const u8 }, guard, touch: u64 } = .none,
        step_write: bool = false,
        finish: enum { commit, done } = .commit,
    };
    pub const Result = void;
    pub const Ordinary = error{LiveGuard};
    pub const Guards = error{LiveGuard};
    pub const Declined = error{};

    input: Input,
    row: single_owner.Result = undefined,
    read_open: bool = false,
    queued_open: bool = false,

    pub fn step(t: *LiveSingle, r: *transition.Round(LiveSingle), ran: ?rounds.At) !transition.Next(LiveSingle) {
        if (ran == null) {
            if (t.input.read != .none) r.read(single_owner, .{}, &t.row);
            if (t.input.read == .run) return .{ .round = .read };
        }
        if (ran == null or ran.? == .read) {
            if (ran != null) t.read_open = engineOf(t.input.lane).inTransaction();
            switch (t.input.write) {
                .none => {},
                .insert => |row| r.write(live_insert, .{ .id = row.id, .digest = protocol.contentDigest(row.text) }),
                .guard => r.write(live_guard, .{}),
                .touch => |id| r.write(live_touch, .{ .id = id }),
            }
            t.queued_open = engineOf(t.input.lane).inTransaction();
            if (t.input.step_write) return .{ .round = .write };
        }
        return switch (t.input.finish) {
            .commit => .commit,
            .done => .{ .done = {} },
        };
    }

    pub fn committed(_: *const LiveSingle) Result {}
};

test "store.mysql live single commit writes one fenced domain write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const seq = try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{});
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var single: LiveSingle = .{ .input = .{ .lane = entry.lane, .write = .{ .insert = .{ .id = 9000400, .text = "single-success" } } } };
    const before = engineOf(storage.testingLane()).mysql.state.connection.queries;
    try entry.finishTransaction(error{LiveGuard}, .{}, transition.run(&entry, LiveSingle, &single, .{}));
    try std.testing.expect(single.queued_open);
    try std.testing.expectEqual(before + 2, engineOf(storage.testingLane()).mysql.state.connection.queries);
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expectEqual(seq + 1, try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
    try std.testing.expectEqual(@as(u64, 1), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000400", .{}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql live single commit's done closes every opening state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const seq = try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{});
    for ([_]enum { lazy, pending, read, queued, stepped }{ .lazy, .pending, .read, .queued, .stepped }) |state| {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var single: LiveSingle = .{ .input = .{
            .lane = entry.lane,
            .read = switch (state) {
                .lazy => .none,
                .pending => .queued,
                .read, .queued, .stepped => .run,
            },
            .write = if (state == .queued or state == .stepped) .{ .insert = .{ .id = 9000401, .text = "single-abandoned" } } else .none,
            .step_write = state == .stepped,
            .finish = .done,
        } };
        try entry.finishTransaction(error{LiveGuard}, .{}, transition.run(&entry, LiveSingle, &single, .{}));
        if (state == .read or state == .queued or state == .stepped) {
            try std.testing.expect(single.read_open);
            try std.testing.expectEqual(seq, single.row.commit_seq);
        }
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        try std.testing.expect(engineOf(storage.testingLane()).mysql.state.connection.isReady());
        try std.testing.expectEqual(seq, try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
        try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000401", .{}));
        try std.testing.expect(!storage.isFenced());
    }
}

test "store.mysql live single commit guard failure rolls back and rollback failure fences at Entry" {
    for ([_]bool{ false, true }) |rollback_fails| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        const seq = try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{});
        {
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            const faults: store_core.Faults = .{ .rollback_failure = rollback_fails };
            var single: LiveSingle = .{ .input = .{ .lane = entry.lane, .write = .guard } };
            const result = entry.finishTransaction(error{LiveGuard}, faults, transition.run(&entry, LiveSingle, &single, faults));
            if (rollback_fails) {
                try std.testing.expectError(error.CanonicalRollbackFailed, result);
                try std.testing.expect(storage.isFenced());
                try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
            } else {
                try std.testing.expectError(error.LiveGuard, result);
                try std.testing.expect(!storage.isFenced());
                try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
                try std.testing.expectEqual(seq, try queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
            }
        }
    }
}

test "store.mysql live single commit ownership loss refuses its write and fences at Entry" {
    inline for (.{ "epoch", "commit_seq" }) |column| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch |err| {
            std.testing.expectEqual(error.StoreCloseFailed, err) catch unreachable;
        };
        try exec(&storage, bumpOwner(column), .{});
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var single: LiveSingle = .{ .input = .{ .lane = entry.lane, .write = .{ .insert = .{ .id = 9000402, .text = "single-lost-owner" } } } };
        const result = entry.finishTransaction(error{LiveGuard}, .{}, transition.run(&entry, LiveSingle, &single, .{}));
        try std.testing.expectError(error.CanonicalRollbackFailed, result);
        try std.testing.expectEqual(@as(?@import("engine.zig").Failure, error.OwnershipLost), engineOf(storage.testingLane()).mysql.state.failure);
        try std.testing.expect(storage.isFenced());
        try std.testing.expectEqual(@as(u64, 0), try queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000402", .{}));
    }
}

fn singleTouchHeld(lane: *store_core.Lane, id: u64) !void {
    return transition.apply(lane, LiveSingle, .{ .lane = lane, .write = .{ .touch = id } }, .{});
}

test "store.mysql live lone single writes send their COMMIT in their write message, and payload lowering keeps it batched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    var needs_close = true;
    defer if (needs_close) storage.close() catch {};
    const state = engineOf(storage.testingLane()).mysql.state;
    _ = try liveWrite(&storage, live_insert, .{ .id = 9000800, .digest = protocol.contentDigest("single-inline-commit") });
    var before = state.connection.queries;
    try storage.queue().write(singleTouchHeld, storage.testingLane(), .{9000800});
    try std.testing.expectEqual(before + 1, state.connection.queries);

    const Payload = struct {
        pub const Guards = error{LiveGuard};
        value: []const u8,
        buffered: bool,

        pub fn step(p: *@This(), r: anytype, _: u32) !TestingAsk {
            const id = try r.identity(.content_id);
            insertLiveContent(r, id, protocol.contentDigest(std.mem.asBytes(&id)), p.value.len);
            if (p.buffered) {
                r.writeContent(id, p.value);
            } else {
                r.recordContentRow(id);
                const sink = try r.contentSink(id, p.value.len);
                defer sink.close();
                try sink.write(p.value, 0);
            }
            r.write(live_touch, .{ .id = id });
            return .commit;
        }

        fn write(lane: *store_core.Lane, value: []const u8, buffered: bool) !void {
            const entry = try store_core.enterFixture(lane, .none);
            defer entry.release();
            var payload: @This() = .{ .value = value, .buffered = buffered };
            return entry.finishTransaction(error{LiveGuard}, .{}, TestingScript(@This()).run(&entry, &payload));
        }
    };
    const bytes = try std.testing.allocator.alloc(u8, schema.content_chunk_bytes + 1);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'p');
    try store_core.reloadIdentitiesForTesting(storage.testingLane());
    for ([_]bool{ false, true }) |buffered| {
        before = state.connection.queries;
        try storage.queue().write(Payload.write, storage.testingLane(), .{ bytes, buffered });
        try std.testing.expectEqual(before + 1, state.connection.queries);
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    }
    needs_close = false;
    try storage.close();
}

fn coldHistoryReads(storage: *Store, comptime phase: enum { admission, page, calls }) !u64 {
    const tables = switch (phase) {
        .admission => "'turn','model_call'",
        .page => "'content','admission','model_output_page','turn','session_revision'",
        .calls => "'model_call'",
    };
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    const observer = try connection();
    var buffer: [512]u8 = undefined;
    try observer.query(try std.fmt.bufPrint(&buffer, "SELECT COALESCE(SUM(COUNT_READ),0) AS value FROM performance_schema.table_io_waits_summary_by_table " ++
        "WHERE OBJECT_SCHEMA='{s}' AND OBJECT_NAME IN (" ++ tables ++ ")", .{database(storage)}));
    return readU64(observer);
}

fn readAdmissionFacts(storage: *Store, session: change_ring.Id) !void {
    const Read = @import("domain/model_admission.zig").AdmitModel.Read;
    var keys: Read.Args.Buffer = .{};
    keys.add(.{ .id = 0, .session = session });
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    try use(storage);
    try sendTemplate("", Read.mysql, .{keys.args().rows});
    try drain(&root, null);
}

test "store.mysql a cold history walk joins its wide columns and walks earlier calls for each page's rows only, however long the history" {
    var costs: [2]u64 = undefined;
    var call_reads: [costs.len]u64 = undefined;
    var admission_reads: [costs.len]u64 = undefined;
    for ([_]usize{ 24, 96 }, &costs, &call_reads, &admission_reads) |turns, *cost, *calls, *selection| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        const session = try testing.configureTestSession(&storage, "cold-page");
        var key: [32]u8 = undefined;
        for (0..turns) |turn| {
            const name = try std.fmt.bufPrint(&key, "cold-page-{d}", .{turn});
            try testing.submitTestMessage(&storage, &tmp, name, name, session.slice(), "question");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try testing.settleItemsForTesting(&storage, &tmp, binding, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
        }
        try testing.submitTestMessage(&storage, &tmp, "cold-page-last", "cold-page-last", session.slice(), "question");
        const before_admission = try coldHistoryReads(&storage, .admission);
        try readAdmissionFacts(&storage, session.slice()[0..change_ring.id_bytes].*);
        selection.* = try coldHistoryReads(&storage, .admission) - before_admission;
        const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var view: testing.TestingPage = undefined;
        view.open(&storage, current);
        defer view.close();
        while (!try view.validateOutputsStep()) {}
        const before = try coldHistoryReads(&storage, .page);
        const calls_before = try coldHistoryReads(&storage, .calls);
        var position: u64 = 0;
        for (0..36) |index| {
            const entry = (try view.nextEntry(position)).?;
            const expected: historical_domain.HistoricalEntryKind = switch (index % 3) {
                0 => .user,
                1 => .operation,
                else => .provider_output,
            };
            try std.testing.expectEqual(expected, entry.kind);
            try std.testing.expect(entry.position > position);
            position = entry.position;
        }
        cost.* = try coldHistoryReads(&storage, .page) - before;
        calls.* = try coldHistoryReads(&storage, .calls) - calls_before;
    }
    errdefer std.debug.print("cold history walk reads: admission {any}, wide {any}, earlier calls {any}\n", .{ admission_reads, costs, call_reads });
    try std.testing.expect(admission_reads[0] > 0);
    try std.testing.expectEqual(admission_reads[0], admission_reads[1]);
    try std.testing.expect(costs[0] > 0 and call_reads[0] > 0);
    try std.testing.expect(costs[1] <= costs[0] + 16);
    try std.testing.expect(call_reads[1] <= call_reads[0] + 16);
}

test "store.mysql creation publication excludes a competing writer through commit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const peer = try std.testing.allocator.create(wire.Connection);
    defer std.testing.allocator.destroy(peer);
    try openPeer(&storage, peer);
    defer peer.close();
    const Hold = struct {
        pub const Guards = error{};
        publication: @import("domain/configuration.zig").Publication = undefined,
        other: *wire.Connection,

        pub fn step(self: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran == 0) {
                try self.publication.allocate(r, 2);
                return .round;
            }
            try std.testing.expectEqual(2, (try self.publication.at(1)).value);
            try self.other.query("SELECT last_seq FROM session_publication WHERE slot=1 FOR UPDATE NOWAIT");
            var blocked = false;
            while (!self.other.isReady()) switch (try self.other.next()) {
                .err => |err| {
                    try std.testing.expectEqual(3572, err.code);
                    blocked = true;
                },
                else => {},
            };
            try std.testing.expect(blocked);
            return .commit;
        }
    };
    try peer.query("START TRANSACTION");
    try drain(peer, null);
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var hold: Hold = .{ .other = peer };
        try TestingScript(Hold).run(&entry, &hold);
    }
    try peer.query("SELECT last_seq FROM session_publication WHERE slot=1 FOR UPDATE NOWAIT");
    try std.testing.expectEqual(2, try readU64(peer));
    try peer.query("ROLLBACK");
    try drain(peer, null);
}

const Wake = @import("../DispatchWake.zig");

fn detachIndependent(unit: *LaneUnit) void {
    unit.stop();
    unit.detach();
}

const LaneUnit = @import("lane_unit.zig").Unit;
const write_batch = @import("write_batch.zig");

fn finishIndependent(unit: *LaneUnit) !void {
    while (!unit.advance()) unit.awaitForTesting();
    try std.testing.expect(!unit.lost());
}

fn answerIndependentPage(unit: *LaneUnit, page: *historical_domain.RequestPage) !void {
    try unit.read(page);
    try finishIndependent(unit);
    try std.testing.expect(unit.completion() == .page);
    try unit.finishPage(page);
}

fn surveyIndependent(unit: *LaneUnit) !void {
    _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(2, true) } });
    while (!unit.advance()) unit.awaitForTesting();
    try unit.completion().survey;
}

fn proveIndependent(comptime fast: u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const pair = try admitSettleLanes(&storage, &tmp, "independent");
    const queued = try testing.configureTestSessionHomedOn(&storage, fast, store_core.compiled_lanes, "queued");
    try action_tests.queueTestBash(&storage, &tmp, queued.slice(), "queued-bash");
    var expected: [4]change_ring.Id = undefined;
    for (&expected, [_][]const u8{ "first", "second", "third", "fourth" }) |*ref, name| {
        const session = try testing.configureTestSessionHomedOn(&storage, fast, store_core.compiled_lanes, name);
        try testing.submitTestMessage(&storage, &tmp, name, name, session.slice(), "question");
        ref.* = session.slice()[0..ref.len].*;
    }
    const slow = 1 - fast;
    var held: LaneUnit = .{ .lane = &storage.lanes()[slow] };
    var unit: LaneUnit = .{ .lane = &storage.lanes()[fast] };
    var wake = try Wake.init();
    defer wake.deinit();
    {
        held.attach(wake.sender());
        defer detachIndependent(&held);
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        transition.Delay.watch(store_core.GroupCommit);
        defer _ = transition.Delay.stop();
        try held.settleAction(settleLaneItem(pair.actions[slow], "held"), false);
        errdefer if (!held.idle()) finishIndependent(&held) catch {};
        const unanswered: store_core.Ticket = .{ .lane = slow, .serial = held.lane.syncer.askHeld() };
        while (held.phase == .running) try std.testing.expect(!held.advance());
        try std.testing.expect(held.phase == .closing and held.group.started);
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(unanswered));
        try surveyIndependent(&unit);
        var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
        defer prep.deinit();
        var input: action_domain.ActionExecutionInput = undefined;
        try std.testing.expect(try unit.pickBash(.{ .out = &input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 }, .{}));
        try std.testing.expect(!unit.advance());
        try finishIndependent(&unit);
        const saved_action = (try unit.completion().bash).?;
        const action = saved_action.permit.binding;
        var bash_race: LaunchRace = .{ .permit = .{ .action = saved_action }, .ticket = try storage.durableTicketFor(&action.session, false) };
        try bash_race.start(&storage);
        try std.testing.expectEqual(@as(usize, 1), bash_race.starts);
        try std.testing.expectEqualSlices(u8, queued.slice(), &action.session);
        try std.testing.expect(unit.lane.authorized(action));
        var wrong = action;
        wrong.action_id += 1;
        try std.testing.expect(!unit.lane.authorized(wrong));
        if (!unit.lane.currentForTesting()) try surveyIndependent(&unit);
        try std.testing.expect(unit.lane.current());
        try std.testing.expect(try unit.admit(.message, &prep, 4, null, .{}));
        storage.changePauses(.{ .pause = .{ .name = "codex", .until_ms = 200 } });
        try std.testing.expect(!held.lane.admissionGate().admits("codex"));
        try finishIndependent(&unit);
        storage.changePauses(.{ .release = 200 });
        const cohort = unit.completion().admission;
        try std.testing.expectEqual(4, cohort.saved.len);
        try std.testing.expect(!cohort.fallback);
        try std.testing.expectEqual(4, try cohort.result);
        const admitted = cohort.saved[0..4].*;
        for (expected) |ref| {
            for (admitted) |answer| {
                if (std.mem.eql(u8, &answer.session, &ref)) {
                    try std.testing.expectEqual(ref, answer.permit.binding.session);
                    break;
                }
            } else return error.MissingSession;
        }
        const Handoff = struct {
            fn launch(calls: *usize) !void {
                calls.* += 1;
            }
        };
        var calls: usize = 0;
        const proof = try storage.durableTicketFor(&admitted[0].session, false);
        try std.testing.expectError(error.StoreFenced, storage.withDispatchHandoff(admitted[0].permit.binding, admitted[0].watch, unanswered, &calls, Handoff.launch));
        for (admitted) |answer| try storage.withDispatchHandoff(answer.permit.binding, answer.watch, proof, &calls, Handoff.launch);
        try std.testing.expectEqual(4, calls);
        for (admitted[0..2]) |answer| {
            var page: testing.TestingPage = undefined;
            page.open(&storage, answer.permit.binding);
            defer page.close();
            var settings: historical_domain.HistoricalSettings = undefined;
            try std.testing.expectError(error.PageRead, page.page.settings(&settings));
            try answerIndependentPage(&unit, &page.page);
            try page.page.settings(&settings);
            try std.testing.expectError(error.PageRead, page.page.turnStart());
            try answerIndependentPage(&unit, &page.page);
            _ = try page.page.turnStart();
            while (true) {
                const complete = page.page.validateOutputsStep() catch |err| switch (err) {
                    error.PageRead => {
                        try answerIndependentPage(&unit, &page.page);
                        continue;
                    },
                    else => return err,
                };
                if (complete) break;
            }
            var bytes: usize = 64 * 1024;
            var items: usize = 1024;
            try std.testing.expectError(error.PageRead, page.page.nextEntryStep(0, &bytes, &items));
            try answerIndependentPage(&unit, &page.page);
            _ = try page.page.nextEntryStep(0, &bytes, &items);
            try std.testing.expectEqual(answer.session, page.page.binding.session);
        }
        unit.promote(action);
        while (unit.phase == .running) try std.testing.expect(!unit.advance());
        try std.testing.expect(unit.lane.authorized(action));
        try finishIndependent(&unit);
        try std.testing.expectEqual(.background, (try unit.completion().promote).accepted.selection.kind);
        try std.testing.expect(unit.lane.authorized(action));
        if (!unit.lane.currentForTesting()) try surveyIndependent(&unit);
        try std.testing.expect(try unit.admit(.tool_continuation, &prep, 1, null, .{}));
        try finishIndependent(&unit);
        const continuation = unit.completion().admission;
        try std.testing.expectEqual(1, try continuation.result);
        const resumed = continuation.saved[0].permit.binding;
        try std.testing.expectEqual(action.session, resumed.session);
        try unit.settleAction(settleLaneItem(action, "late background result"), false);
        try finishIndependent(&unit);
        _ = try unit.completion().action.result;
        try std.testing.expect(!unit.lane.authorized(action));
        try std.testing.expect(unit.lane.authorized(resumed));
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(unanswered));
        try unit.settleAction(settleLaneItem(pair.actions[fast], "saved first"), false);
        const ticket: store_core.Ticket = .{ .lane = fast, .serial = unit.lane.syncer.askHeld() };
        while (unit.phase == .running) try std.testing.expect(!unit.advance());
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(ticket));
        try finishIndependent(&unit);
        const fast_result = unit.completion().action;
        try std.testing.expectEqualDeep(pair.actions[fast], fast_result.binding);
        try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try fast_result.result).outcome);
        try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(ticket));
        try std.testing.expect(!held.lane.available());
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(unanswered));
        try finishIndependent(&held);
        try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(unanswered));
        const slow_result = held.completion().action;
        try std.testing.expectEqualDeep(pair.actions[slow], slow_result.binding);
        try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try slow_result.result).outcome);
    }
    try action_tests.expectResolution(&storage, pair.actions[fast].action_id, "succeeded", "saved first");
    try action_tests.expectResolution(&storage, pair.actions[slow].action_id, "succeeded", "held");
}

test "store.mysql independent lane resurveys a gone Bash pick and admits the next Session" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const stale = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "stale");
    const live = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "live");
    const earlier = try action_tests.admitTestBash(&storage, &tmp, stale.slice(), "earlier");
    try action_tests.queueTestBash(&storage, &tmp, live.slice(), "later");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    try surveyIndependent(&unit);
    const ready_set = @import("../ready_set.zig");
    const capacity = action_domain.Capacity.fromFree(2, true);
    var picks: [2]ready_set.ActionPick = undefined;
    const current = unit.lane.ready.oldestBash(capacity, &picks);
    try std.testing.expectEqual(1, current.len);
    const later = current[0];
    const kept = &unit.lane.ready.set;
    kept.clear();
    var row: ready_set.Readiness = .{ .provider = null };
    row.actions.set(.bash, .{ .key = earlier.action_id, .gone = false });
    try kept.apply(std.testing.allocator, earlier.session, row);
    row.actions.set(.bash, .{ .key = later.key, .gone = false });
    try kept.apply(std.testing.allocator, later.session, row);
    const queued = unit.lane.ready.oldestBash(capacity, &picks);
    try std.testing.expectEqual(2, queued.len);
    try std.testing.expectEqualSlices(u8, stale.slice(), &queued[0].session);
    try std.testing.expect(unit.lane.current());
    var input: action_domain.ActionExecutionInput = undefined;
    const offer: action_domain.BashReservation = .{ .out = &input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 };
    try std.testing.expect(try unit.pickBash(offer, .{}));
    try finishIndependent(&unit);
    try std.testing.expect((try unit.completion().bash) == null);
    try std.testing.expect(!unit.lane.current());
    try surveyIndependent(&unit);
    try std.testing.expect(try unit.pickBash(offer, .{}));
    try finishIndependent(&unit);
    const saved = (try unit.completion().bash).?;
    try std.testing.expectEqualSlices(u8, live.slice(), &saved.permit.binding.session);
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql independent lane admits four Sessions, reads two pages and proves COMMIT before its sibling" {
    if (store_core.compiled_lanes < 2 or transition.cohort_max < 4 or !try available()) return error.SkipZigTest;
    try proveIndependent(1);
    try proveIndependent(0);
}

test "store.mysql a changed stream rolls back the held group and retries each member once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const earlier = try testing.configureTestSession(&storage, "earlier");
    const binding = try action_tests.admitTestBash(&storage, &tmp, earlier.slice(), "held");
    const session = try testing.configureTestSession(&storage, "stream");
    const bytes = try std.testing.allocator.alloc(u8, wire.batch_bytes + 1);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'a');
    const file = try tmp.dir.createFile(std.testing.io, "stream", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, bytes);
    var command = try testing.completeMessage("stream-send", session.slice(), file, bytes);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    var reply: @import("domain/command.zig").MessageReply = undefined;
    var submission: store_core.LaneMessage = .{ .input = .{
        .io = std.testing.io,
        .served = storage.servedSet(),
        .tools = storage.hostTools(),
        .command = &command,
        .committed = null,
        .initial_skills = null,
        .captured = null,
        .reply = &reply,
        .receipt = null,
    }, .faults = .{} };
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.testingLane() };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    const seq = try laneSeq(database(&storage), unit.lane.index);
    const digest = testing.Blob{ .bytes = &command.text.digest };
    const heads = "SELECT count(*) FROM content WHERE digest=?1";
    const chunks = "SELECT count(*) FROM content_chunk k JOIN content c ON k.content_id=c.content_id WHERE c.digest=?1";
    try unit.settleAction(settleLaneItem(binding, "first"), false);
    try holdMember(&unit);
    const ticket = unit.lane.groupTicket().?;
    try std.testing.expect(try unit.lane.enqueue(&submission.loan, session.slice(), .fixture));
    const mysql = &engineOf(unit.lane).mysql;
    const changes = mysql.totalChanges();
    transition.Delay.watch(@import("domain/command.zig").SubmitMessage);
    defer _ = transition.Delay.stop();
    try std.testing.expect(unit.receive(false));
    while (mysql.totalChanges() == changes) {
        try std.testing.expect(!unit.advance());
        unit.awaitForTesting();
    }
    try file.writePositionalAll(std.testing.io, "?", bytes.len - 1);
    try holdLoss(&unit);
    try std.testing.expectError(error.GroupRolledBack, mysql.check());
    try std.testing.expect(!submission.loan.returned());
    try std.testing.expectEqual(seq, try laneSeq(database(&storage), unit.lane.index));
    try std.testing.expectEqual(0, try queryU64(&storage, heads, .{digest}));
    try std.testing.expectEqual(0, try queryU64(&storage, chunks, .{digest}));

    try file.writePositionalAll(std.testing.io, bytes[bytes.len - 1 ..], bytes.len - 1);
    try recoverLoss(&unit);
    try submission.loan.result;
    try std.testing.expect(reply == .accepted and !reply.accepted.replayed);
    try std.testing.expectEqual(store_core.TicketState.redone, storage.ticketState(ticket));
    try std.testing.expectEqual(seq + 2, try laneSeq(database(&storage), unit.lane.index));
    try action_tests.expectResolution(&storage, binding.action_id, "succeeded", "first");
    try std.testing.expectEqual(1, try queryU64(&storage, heads, .{digest}));
    try std.testing.expectEqual((bytes.len - 1) / schema.content_chunk_bytes, try queryU64(&storage, chunks, .{digest}));
    try std.testing.expect(!storage.redoPending() and !storage.isFenced());
}

test "store.mysql independent lane replies to preflight and waits for Message proof" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]Drop{ .none, .before_commit, .after_commit, .after_commit_answer }) |drop| try proveMessageOrder(.normal, drop);
    try proveMessageOrder(.{ .loss_first = true }, .none);
    try proveMessageOrder(.{ .loss_first = false }, .none);
}

const ShutdownPoint = enum { reload, backoff, stood };
const MessageOrder = union(enum) {
    normal,
    loss_first: bool,
    shutdown: struct { point: ShutdownPoint, prefix: bool },
};

test "store.mysql independent shutdown retires queued failures during reload and backoff and preserves proved replay answers" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]ShutdownPoint{ .reload, .backoff }) |point| {
        for ([_]bool{ false, true }) |prefix| {
            try proveMessageOrder(.{ .shutdown = .{ .point = point, .prefix = prefix } }, .before_commit);
        }
    }
}

test "store.mysql independent shutdown retires queued failures after a proved commit and returns the saved Message" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    try proveMessageOrder(.{ .shutdown = .{ .point = .stood, .prefix = false } }, .after_commit_answer);
}

fn proveMessageOrder(order: MessageOrder, drop: Drop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch std.debug.assert(order == .loss_first);
    const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "mailbox");
    const other = try testing.configureTestSessionHomedOn(&storage, @intFromBool(order == .shutdown), store_core.compiled_lanes, "other");
    const other_binding = try action_tests.admitTestBash(&storage, &tmp, other.slice(), "sibling");
    const runner = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "near-mailbox");
    const binding = try action_tests.admitTestBash(&storage, &tmp, runner.slice(), "client-bash");
    const file = try tmp.dir.createFile(std.testing.io, "question", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "hello");
    try file.sync(std.testing.io);
    var command = try testing.completeMessage("mailbox-send", session.slice(), file, "hello");
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    var workspace: Bounded(@import("../workspace_path.zig").max_bytes) = undefined;
    var read: Store.PreflightRead = .{ .key = "mailbox-send", .session = session.slice(), .row = .{ .workspace = &workspace } };
    try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
    try std.testing.expect(wake.isSet());
    wake.reset();
    try std.testing.expect(unit.receive(false));
    while (!unit.advance()) unit.awaitForTesting();
    try read.loan.result;
    try std.testing.expect(read.loan.done.isSet() and read.saved == null and read.found.get());
    var reply: @import("domain/command.zig").MessageReply = undefined;
    var submission: store_core.LaneMessage = .{ .input = .{
        .io = std.testing.io,
        .served = storage.servedSet(),
        .tools = storage.hostTools(),
        .command = &command,
        .committed = null,
        .initial_skills = null,
        .captured = null,
        .reply = &reply,
        .receipt = null,
    }, .faults = .{} };
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    if (drop == .after_commit_answer) try surveyIndependent(&unit);
    engineOf(unit.lane).mysql.state.testing_drop = drop;
    try unit.settleAction(settleLaneItem(binding, "ahead of inbox"), false);
    errdefer if (!unit.idle()) finishIndependent(&unit) catch {};
    try holdMember(&unit);
    if (order == .shutdown) {
        try std.testing.expect(unit.held());
        var failure = settleLaneItem(other_binding, "failed");
        failure.code = .spawn_failed;
        try unit.queueFailure(std.testing.allocator, .{ .action = failure });
    }
    const ticket = unit.retained.ticket.?;
    try std.testing.expect(try unit.lane.enqueue(&submission.loan, session.slice(), .fixture));
    try std.testing.expect(wake.isSet());
    try std.testing.expect(unit.continuation(true) == .mutation);
    try std.testing.expect(unit.receive(false));
    while (unit.phase == .running) try std.testing.expect(!unit.advance());
    try std.testing.expect(!submission.loan.done.isSet());
    try std.testing.expectEqual(2, unit.retained.members().len);
    try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(ticket));
    if (order == .shutdown) {
        const state = engineOf(unit.lane).mysql.state;
        const shutdown = order.shutdown;
        if (shutdown.prefix) {
            while (unit.retained.proved == 0) {
                try std.testing.expect(!unit.advance());
                unit.awaitForTesting();
            }
            state.testing_drop = .before_commit;
        }
        if (shutdown.point != .stood) {
            state.testing_pause_reload = true;
            while (true) {
                try std.testing.expect(!unit.advance());
                if (state.recovery != null and state.recovery.?.phase == .reload) break;
                unit.awaitForTesting();
            }
            if (shutdown.point == .backoff) {
                state.connection.disconnect();
                try std.testing.expect(!unit.advance());
                try std.testing.expect(state.recovery.?.phase == .backoff);
            }
        }
        try std.testing.expect(!submission.loan.returned());
        unit.stop();
        while (!unit.advance()) unit.awaitForTesting();
        try std.testing.expect(submission.loan.returned());
        if (shutdown.point == .stood) {
            try submission.loan.result;
            try std.testing.expect(reply == .accepted);
        } else try std.testing.expectError(error.StoreFenced, submission.loan.result);
        const delivery = unit.nextDelivery().?;
        try std.testing.expectEqual(binding, delivery.answer.action.binding);
        if (shutdown.prefix or shutdown.point == .stood) {
            try std.testing.expect(!delivery.rejected and (try delivery.answer.action.result).kept);
        } else {
            try std.testing.expect(delivery.rejected);
            try std.testing.expectError(error.StoreFenced, delivery.answer.action.result);
        }
        try std.testing.expect(unit.nextDelivery() == null);
        try std.testing.expect(!storage.redoPending() and !storage.isFenced());
        const drained = try unit.drainFailure();
        try std.testing.expect(drained == .retired);
        try std.testing.expectEqual(other_binding, drained.retired.action);
        try std.testing.expect(try unit.drainFailure() == .done);
        return;
    }
    if (order == .loss_first) {
        const first = order.loss_first;
        var sibling: LaneUnit = .{ .lane = &storage.lanes()[0] };
        sibling.attach(wake.sender());
        defer detachIndependent(&sibling);
        engineOf(sibling.lane).mysql.state.testing_drop = .before_commit;
        engineOf(sibling.lane).mysql.state.epoch += 1;
        try sibling.settleAction(settleLaneItem(other_binding, "lost"), false);
        if (!first) try finishIndependent(&unit);
        while (!sibling.advance()) sibling.awaitForTesting();
        try std.testing.expect(sibling.lost() and storage.isFenced());
        if (first) {
            try std.testing.expect(!submission.loan.done.isSet());
            try finishIndependent(&unit);
        }
        try std.testing.expect(if (first) unit.settlement == .committed_but_fenced else unit.settlement == .durable);
    } else {
        if (drop == .after_commit) {
            try holdLoss(&unit);
            unit.stop();
            try std.testing.expect(!submission.loan.returned());
        }
        try recoverLoss(&unit);
    }
    try submission.loan.result;
    try std.testing.expectEqual(if (drop == .before_commit) store_core.TicketState.redone else .durable, storage.ticketState(ticket));
    if (order == .normal) try action_tests.expectResolution(&storage, binding.action_id, "succeeded", "ahead of inbox");
    try std.testing.expect(submission.loan.done.isSet() and reply == .accepted and !reply.accepted.replayed);
}

test "store.mysql independent lane proves or replaces a ticket on either side of COMMIT" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]Drop{ .before_commit, .after_commit, .none }) |drop| {
        const poison = drop == .none;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "fence");
        const binding = try action_tests.admitTestBash(&storage, &tmp, session.slice(), "fence");
        const other = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "second");
        const tail = try action_tests.admitTestBash(&storage, &tmp, other.slice(), "second");
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        const before = storage.recordedGeneration();
        const seq = engineOf(unit.lane).mysql.state.commit_seq;
        try unit.settleAction(settleLaneItem(tail, "first answer"), false);
        errdefer if (!unit.idle()) finishIndependent(&unit) catch {};
        try holdMember(&unit);
        try std.testing.expect(unit.held());
        const ticket = unit.retained.ticket.?;
        engineOf(unit.lane).mysql.state.testing_drop = drop;
        var second = settleLaneItem(binding, "uncertain");
        if (poison) {
            second.result.agents_md = &action_tests.test_agents_md;
            second.faults.before_commit = true;
        }
        try unit.settleAction(second, false);
        const state = engineOf(unit.lane).mysql.state;
        const initial = state.testing_shape.reconnects;
        if (drop == .before_commit) {
            while (unit.retained.unresolved().len == 2) {
                try std.testing.expect(!unit.advance());
                unit.awaitForTesting();
            }
            try std.testing.expectEqual(1, unit.retained.unresolved().len);
            state.testing_drop = .before_commit;
            try holdLoss(&unit);
            state.testing_drop = .next_pass;
            state.testing_hold_recovery = false;
        }
        while (!unit.advance()) unit.awaitForTesting();
        if (drop == .before_commit) try std.testing.expectEqual(initial + 3, state.testing_shape.reconnects);
        try std.testing.expectEqual(poison, storage.isFenced());
        try std.testing.expect(!storage.redoPending());
        const commits: u64 = if (drop == .before_commit) 2 else 1;
        try std.testing.expectEqual(seq + commits, engineOf(unit.lane).mysql.state.commit_seq);
        try std.testing.expectEqual(before + commits, storage.recordedGeneration());
        try std.testing.expectEqual(if (drop != .after_commit) store_core.TicketState.redone else .durable, storage.ticketState(ticket));
        if (!poison) try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(unit.retained.ticket.?));
        try std.testing.expectEqual(2, unit.retained.members().len);
        for (unit.retained.members(), [_]action_domain.ActionAttemptBinding{ tail, binding }) |*member, expected| {
            try std.testing.expectEqualDeep(expected, member.result().action.binding);
        }
        _ = try unit.retained.members()[0].result().action.result;
        try action_tests.expectResolution(&storage, tail.action_id, "succeeded", "first answer");
        const last = unit.retained.members()[1].result().action.result;
        if (poison) {
            try std.testing.expectError(error.InjectedCommitFailure, last);
        } else {
            _ = try last;
            try action_tests.expectResolution(&storage, binding.action_id, "succeeded", "uncertain");
        }
    }
}

fn pauseReadAtReload(unit: *LaneUnit) !void {
    const state = engineOf(unit.lane).mysql.state;
    state.testing_pause_reload = true;
    defer state.testing_pause_reload = false;
    while (true) {
        try std.testing.expect(!unit.advance());
        if (state.recovery != null and state.recovery.?.phase == .reload) return;
        unit.awaitForTesting();
    }
}

fn finishInterruptedRead(unit: *LaneUnit, fence: bool) !LaneUnit.Result {
    if (fence) _ = @errorName(store_core.fence(unit.lane.host, error.StoreFenced));
    while (!unit.advance()) unit.awaitForTesting();
    try std.testing.expectEqual(fence, unit.lost());
    try std.testing.expectEqual(fence, unit.lane.host.isFenced());
    return unit.completion();
}

test "store.mysql interrupted surveys return the original error on failed re-entry and a fresh answer on replay" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const Read = enum { crossings, survey, app_wait };
    for (std.enums.values(Read)) |read| for ([_]bool{ false, true }) |fence| {
        errdefer std.debug.print("read={t} fence={}\n", .{ read, fence });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch unreachable;
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        var clock: LaneUnit.Crossings = .{ .through = 10 };
        unit.lane.ready.distrust();
        engineOf(unit.lane).mysql.state.testing_drop = .next_pass;
        try std.testing.expect(try unit.submit(switch (read) {
            .crossings => .{ .crossings = .{ .clock = &clock, .now = 100 } },
            .survey => .{ .survey = .{ .paused = false, .capacity = .fromFree(2, true) } },
            .app_wait => .app_wait,
        }));
        try pauseReadAtReload(&unit);
        try std.testing.expectEqual(read == .crossings, clock.reading);
        const answer = try finishInterruptedRead(&unit, fence);
        try std.testing.expect(!clock.reading);
        if (read == .app_wait) {
            if (fence) try std.testing.expectError(error.StoreConnectionLost, answer.app_wait) else try std.testing.expect(try answer.app_wait == null);
        } else {
            if (fence) try std.testing.expectError(error.StoreConnectionLost, answer.survey) else try answer.survey;
            if (read == .crossings) try std.testing.expectEqual(@as(u64, if (fence) 10 else 100), clock.through);
            if (read == .survey and !fence) {
                try std.testing.expect(unit.lane.current());
                try std.testing.expectEqual(1, engineOf(unit.lane).mysql.state.testing_shape.reconnects);
            }
        }
    };
}

test "store.mysql interrupted argument windows keep the reader and bounded range for the owner and borrower" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |borrowed| for ([_]bool{ false, true }) |fence| {
        errdefer std.debug.print("borrowed={} fence={}\n", .{ borrowed, fence });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch unreachable;
        const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "window");
        try testing.submitTestMessage(&storage, &tmp, "window-input", "window-input", session.slice(), "abc");
        const position = try testing.queryU64(&storage, "SELECT admission_position FROM admission WHERE command_key=?1", .{"window-input"});
        const location = try storage.openActivityContent(&.{ .session = session, .position = position });
        var reader: @import("domain/content.zig").ContentReader = undefined;
        if (borrowed) reader.openReply(location, false) else reader.open(location);
        defer reader.close();
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = location.lane };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        var out = "????".*;
        const request: LaneUnit.Request = .{ .arguments = .{ .reader = &reader, .start = 1, .into = &out } };
        var loan: LaneUnit.TranscriptLoan = undefined;
        if (borrowed) {
            _ = try loan.post(unit.lane, session.slice(), wake.sender(), request);
            try std.testing.expect(unit.receive(false));
        } else try std.testing.expect(try unit.submit(request));
        engineOf(unit.lane).mysql.state.connection.disconnect();
        try pauseReadAtReload(&unit);
        if (borrowed) try std.testing.expect(!loan.returned());
        const completed = try finishInterruptedRead(&unit, fence);
        const answer = if (borrowed) answer: {
            try std.testing.expect(completed == .client and loan.returned());
            if (fence) {
                try std.testing.expectError(error.StoreFenced, loan.result());
                continue;
            }
            break :answer (try loan.result()).arguments;
        } else completed.arguments;
        try std.testing.expect(answer.reader == &reader);
        try std.testing.expectEqual(1, answer.start);
        try std.testing.expectEqual(2, answer.length);
        if (fence) {
            try std.testing.expectError(error.StoreConnectionLost, answer.result);
        } else {
            try answer.result;
            try std.testing.expectEqualStrings("bc??", &out);
        }
    };
}

test "store.mysql independent replay preserves the saved prefix when rapid losses fence the Host" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch {};
    const first = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "prefix");
    const second = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "suffix");
    const prefix = try action_tests.admitTestBash(&storage, &tmp, first.slice(), "prefix");
    const suffix = try action_tests.admitTestBash(&storage, &tmp, second.slice(), "suffix");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    const state = engineOf(unit.lane).mysql.state;
    const initial = state.testing_shape.reconnects;
    const seq = state.commit_seq;
    try unit.settleAction(settleLaneItem(prefix, "saved"), false);
    try holdMember(&unit);
    state.testing_drop = .before_commit;
    try unit.settleAction(settleLaneItem(suffix, "unsaved"), false);
    while (!unit.advance()) {
        const replacements = state.testing_shape.reconnects - initial;
        state.testing_drop = if ((replacements == 0 or state.commit_seq != seq) and replacements <= Mysql.reconnect_attempts) .before_commit else .none;
        unit.awaitForTesting();
    }
    try std.testing.expect(storage.isFenced() and !storage.redoPending());
    try std.testing.expectEqual(initial + Mysql.reconnect_attempts, state.testing_shape.reconnects);
    try std.testing.expectEqual(seq + 1, state.commit_seq);
    const saved = unit.nextDelivery().?;
    try std.testing.expect(!saved.rejected and (try saved.answer.action.result).kept);
    try std.testing.expect(unit.nextDelivery().?.rejected);
    try std.testing.expect(unit.nextDelivery() == null);
}

test "store.mysql independent reclaim checks the lane lock and epoch before trusting the sequence" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const Case = enum { unchanged, epoch, holder, sequence, weak_flush };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const lane = &storage.lanes()[1];
        const db = &engineOf(lane).mysql;
        const old = db.state.connection_id;
        const name = std.mem.sliceTo(&db.state.testing_database, 0);
        mutex.lockUncancelable(std.testing.io);
        defer mutex.unlock(std.testing.io);
        var buffer: [160]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "USE {s}", .{name}));
        switch (case) {
            .unchanged => {},
            .epoch => try run("UPDATE store SET epoch=epoch+1"),
            .holder => {
                mysql_open.releaseLock(&db.state.connection);
                try root.query("SELECT GET_LOCK(SHA2(CONCAT(DATABASE(),'#1'),224),0)");
                try std.testing.expectEqual(@as(u64, 1), try readU64(&root));
            },
            .sequence => try setLaneSeq(1, db.state.commit_seq + 1),
            .weak_flush => try setGlobal("innodb_flush_log_at_trx_commit", "2"),
        }
        defer if (case == .weak_flush) setGlobal("innodb_flush_log_at_trx_commit", "1") catch @panic("cannot restore MySQL global");
        defer if (case == .holder) run("DO RELEASE_ALL_LOCKS()") catch unreachable;
        db.beginRecovery(.open);
        while (true) {
            const result = db.stepRecovery(lane, false) catch |err| {
                try std.testing.expect(case != .unchanged);
                try std.testing.expectEqual(error.OwnershipLost, err);
                break;
            };
            if (result) |proof| {
                try std.testing.expectEqual(Case.unchanged, case);
                try std.testing.expectEqual(.discard, proof);
                try std.testing.expect(old != db.state.connection_id);
                break;
            }
            Mysql.awaitDispatch(&.{db}, .{});
        }
    }
}

fn holdMember(unit: *LaneUnit) !void {
    while (unit.phase == .running) {
        try std.testing.expect(!unit.advanceGrouped(true));
        unit.awaitForTesting();
    }
}

test "store.mysql lane group proves sixteen model responses and an Action before response seventeen" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]Drop{ .none, .before_commit, .after_commit }) |drop| try proveFullGroup(drop);
}

fn proveFullGroup(drop: Drop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch {};
    const bash = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "mixed");
    const action = try action_tests.admitTestBash(&storage, &tmp, bash.slice(), "mixed");
    var bindings: [17]store_core.AttemptBinding = undefined;
    for (&bindings, 0..) |*binding, i| {
        var name: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&name, "response-{d}", .{i});
        const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, key);
        try testing.submitTestMessage(&storage, &tmp, key, key, session.slice(), "question");
        binding.* = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    }
    var output: @import("tests.zig").TestOutput = .{};
    try output.openMessage(&tmp, "shared-output", "hello");
    defer output.close();
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    errdefer if (!unit.idle()) finishIndependent(&unit) catch {};
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    const before = storage.commitGeneration();
    engineOf(unit.lane).mysql.state.testing_drop = drop;
    for (bindings[0..16], 0..) |binding, i| {
        if (i == 1) {
            try unit.settleAction(settleLaneItem(action, "also saved"), true);
            try holdMember(&unit);
            try std.testing.expect(unit.held());
        }
        try unit.settleModel(.{ .binding = binding, .output = &output.output, .faults = .{} }, true);
        try holdMember(&unit);
        try std.testing.expectEqual(i < 15, unit.held());
        try std.testing.expect(!unit.lane.available());
        try std.testing.expectEqual(before, storage.commitGeneration());
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(unit.retained.ticket.?));
    }
    try std.testing.expect(unit.phase == .closing and unit.group.started);
    const first = unit.retained.ticket.?;
    try std.testing.expectEqual(first.serial, unit.group.cut.?.serial);
    try finishIndependent(&unit);
    const replay = drop == .before_commit;
    const commits: u64 = if (replay) 17 else 1;
    try std.testing.expectEqual(if (replay) store_core.TicketState.redone else .durable, storage.ticketState(first));
    try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(unit.retained.ticket.?));
    try std.testing.expectEqual(before + commits, storage.commitGeneration());
    try std.testing.expectEqual(17, unit.retained.members().len);
    for (unit.retained.members(), 0..) |*member, i| {
        if (i == 1) {
            try std.testing.expect((try member.action.answer.?).kept);
        } else {
            try std.testing.expectEqual(bindings[if (i == 0) 0 else i - 1], member.model.input.binding);
            try std.testing.expect(try member.model.answer.? == null);
        }
    }
    try unit.settleModel(.{ .binding = bindings[16], .output = &output.output, .faults = .{} }, true);
    try holdMember(&unit);
    try std.testing.expect(unit.held());
    try std.testing.expectEqual(1, unit.retained.members().len);
    const second = unit.retained.ticket.?;
    try std.testing.expect(second.serial > first.serial);
    try unit.lane.orderRecovery(bindings[0].session);
    var blocked: store_core.LaneLoan = .{ .kind = .message };
    try std.testing.expect(try unit.lane.enqueue(&blocked, &bindings[0].session, .fixture));
    var workspace: Bounded(@import("../workspace_path.zig").max_bytes) = undefined;
    var read: Store.PreflightRead = .{ .key = "response-16", .session = &bindings[16].session, .row = .{ .workspace = &workspace } };
    try std.testing.expect(try unit.lane.enqueue(&read.loan, read.session, .fixture));
    try std.testing.expect(unit.continuation(true) == .advance);
    try std.testing.expect(unit.lane.takeLoan() == null);
    try std.testing.expect(!unit.advanceGrouped(true));
    try std.testing.expect(!read.loan.done.isSet());
    try finishIndependent(&unit);
    try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(second));
    try std.testing.expectEqual(before + commits + 1, storage.commitGeneration());
    try std.testing.expect(unit.receive(false));
    try finishIndependent(&unit);
    try read.loan.result;
    try std.testing.expect(read.loan.done.isSet() and read.saved != null);
    try std.testing.expect(!blocked.returned());
    unit.lane.recovered(bindings[0].session);
    try std.testing.expect(unit.lane.takeLoan() == &blocked);
    unit.lane.finishLoan(&blocked, {});
    try action_tests.expectResolution(&storage, action.action_id, "succeeded", "also saved");
}

test "store.mysql concurrent configurations wait for tool set claims through commit and rollback" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |rollback| try raceToolSetClaims(rollback);
}

fn awaitToolSetWait(waiter: *store_core.Lane) !void {
    mutex.lockUncancelable(std.testing.io);
    defer mutex.unlock(std.testing.io);
    const observer = try connection();
    var buffer: [768]u8 = undefined;
    const sql = try std.fmt.bufPrint(&buffer, "SELECT COUNT(*) AS value FROM performance_schema.data_lock_waits w " ++
        "JOIN performance_schema.threads t ON t.THREAD_ID=w.REQUESTING_THREAD_ID " ++
        "JOIN performance_schema.data_locks l ON l.ENGINE_LOCK_ID=w.REQUESTING_ENGINE_LOCK_ID " ++
        "WHERE t.PROCESSLIST_ID={d} AND l.OBJECT_NAME='tool_set'", .{engineOf(waiter).mysql.state.connection_id});
    const start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    while (true) {
        try observer.query(sql);
        if (try readU64(observer) != 0) return;
        if (std.Io.Clock.awake.now(std.testing.io).nanoseconds - start > 5 * std.time.ns_per_s) return error.ToolSetLockWaitMissing;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
}

fn checkToolSet(storage: *Store, comptime column: []const u8, expected: []const []const u8) !void {
    const id = try testing.queryU64(storage, "SELECT " ++ column ++ " FROM session_revision LIMIT 1", .{});
    try std.testing.expectEqual(0, try testing.queryU64(storage, "SELECT count(*) FROM session_revision WHERE " ++ column ++ " IS NULL OR " ++ column ++ "<>?1", .{id}));
    try std.testing.expectEqual(expected.len, try testing.queryU64(storage, "SELECT member_count FROM tool_set WHERE tool_set_id=?1", .{id}));
    try std.testing.expectEqual(expected.len, try testing.queryU64(storage, "SELECT count(*) FROM tool_set_member WHERE tool_set_id=?1", .{id}));
    for (expected, 0..) |name, ordinal| {
        try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record r ON r.tool_record_id=m.tool_record_id WHERE m.tool_set_id=?1 AND m.ordinal=?2 AND r.name=?3", .{ id, ordinal, name }));
    }
}

fn raceToolSetClaims(rollback: bool) !void {
    const commands = @import("domain/command.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    var wake = try Wake.init();
    defer wake.deinit();
    var path: [protocol.max_workspace_bytes]u8 = undefined;
    const cwd = try testing.canonicalCwd(std.testing.io, &path);
    var keys = [2][]const u8{ "claim-a", undefined };
    var key_buf: [32]u8 = undefined;
    for (0..256) |n| {
        keys[1] = try std.fmt.bufPrint(&key_buf, "claim-{d}", .{n});
        if (storage.bindRoot(keys[1]) != storage.bindRoot(keys[0])) break;
    } else return error.TestUnexpectedResult;
    var requests: [2]@import("../wire_request.zig").ConfigureCommand = undefined;
    var replies: [2]@import("../command_reply.zig").ConfigureReply = undefined;
    var configurations: [2]commands.Configure = undefined;
    var drivers: [2]transition.Run(commands.Configure) = undefined;
    var units: [2]LaneUnit = undefined;
    transition.Delay.watch(commands.Configure);
    defer _ = transition.Delay.stop();
    for (&units, &requests, &replies, keys, 0..) |*unit, *configure, *reply, key, index| {
        unit.* = .{ .lane = storage.bindRoot(key) };
        unit.attach(wake.sender());
        configure.* = try testing.completeConfiguration(key, "", cwd, "model-a");
        const apps = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"lookup\",\"description\":\"Find.\",\"input_schema\":{\"type\":\"object\"}}]";
        configure.configuration.app_tools = .{ .state = .value, .borrowed = apps.ptr, .length = apps.len, .digest = protocol.contentDigest(apps) };
        configure.configuration.tools = try .of(&.{ "ask", "bash", "find_tools", "lookup" });
        configure.configuration.loaded_tools = try .of(&.{ "ask", "find_tools" });
        configurations[index] = .{ .input = .{
            .io = std.testing.io,
            .served = storage.servedSet(),
            .tools = storage.hostTools(),
            .command = configure,
            .preset = null,
            .initial_skills = null,
            .reload_capture = null,
            .allocator = std.testing.allocator,
            .committed = null,
            .reply = reply,
            .receipt = null,
        } };
        const driver = &drivers[index];
        store_core.Lane.startBatch(unit.lane);
        try driver.enter(unit.lane, &configurations[index], .{ .before_commit = rollback and index == 0 });
        while (true) {
            try std.testing.expect(!driver.settled());
            if (driver.waiting == .round and driver.waiting.round == .tool_claims) break;
            if (!driver.answered()) driver.awaitAnswer();
        }
        if (index == 0 and !driver.answered()) driver.awaitAnswer();
    }
    const observed = awaitToolSetWait(units[1].lane);
    for (&units, &drivers, &replies, 0..) |*unit, *driver, *reply, index| {
        while (!driver.settled()) if (!driver.answered()) driver.awaitAnswer();
        if (rollback and index == 0) {
            driver.deinit();
            driver.answer = driver.entry.finishTransaction(error{InjectedCommitFailure}, .{}, driver.outcome);
            configurations[index].deinit();
            driver.entry.release();
        } else driver.finishUnit();
        var executor: store_core.BatchExecutor = .{ .lane = unit.lane };
        var closing: store_core.GroupCommit = undefined;
        var group = executor.beginGroup(null, .group_idle, &closing);
        if (group.started) group.outcome = transition.drive(anyerror!void, &closing);
        try std.testing.expect(executor.endGroup(group));
        detachIndependent(unit);
        if (rollback and index == 0) {
            try std.testing.expectError(error.InjectedCommitFailure, driver.answer);
        } else {
            try driver.answer;
            try std.testing.expect(reply.* == .accepted and !reply.accepted.replayed);
        }
    }
    try observed;
    try std.testing.expectEqual(@as(u64, if (rollback) 1 else 2), try testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
    try checkToolSet(&storage, "app_tool_set_id", &.{ "ask", "lookup" });
    try checkToolSet(&storage, "tool_set_id", &.{ "ask", "bash", "find_tools", "lookup" });
    try checkToolSet(&storage, "loaded_tool_set_id", &.{ "ask", "find_tools" });
}

test "store.mysql lane group keeps a direct Bash permit behind the whole group proof" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    try proveDirectBash(false);
    try proveDirectBash(true);
}

fn proveDirectBash(new_message: bool) !void {
    const fixtures = @import("tests.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const session = try fixtures.configureTestSessionWithMode(&storage, "direct", "bypass");
    const lane = storage.bindToRef(session.slice());
    const runner = try testing.configureTestSessionHomedOn(&storage, lane.index, store_core.compiled_lanes, "sibling");
    const action = try action_tests.admitTestBash(&storage, &tmp, runner.slice(), "sibling");
    try testing.submitTestMessage(&storage, &tmp, "ask", "ask", session.slice(), "run");
    const admitted = (try storage.admitNextModelAttempt(.{})).?;
    const binding = admitted.permit.binding;
    var output: fixtures.TestOutput = .{};
    try output.openCall(&tmp, "direct-call", .{ .item_id = "launch-item", .name = "bash", .encoded_call_id = "launch-call", .decoded_call_id = "launch-call", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":5678}", .decoded_arguments = fixtures.launch_arguments });
    defer output.close();
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = lane };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    errdefer if (!unit.idle()) finishIndependent(&unit) catch {};
    try surveyIndependent(&unit);
    try std.testing.expect(try lane.beginAdmission(1));
    lane.selectSession(binding.session);
    lane.endAdmission();
    lane.authorize(admitted);
    const older = try storage.durableTicketFor(&binding.session, false);
    var input: action_domain.ActionExecutionInput = undefined;
    try unit.settleModel(.{ .binding = binding, .output = &output.output, .faults = .{}, .bash = .{ .capacity = .fromFree(2, true), .timeout_ms = 30_000, .out = &input } }, true);
    try holdMember(&unit);
    try std.testing.expect(unit.held());
    const provisional = (try unit.retained.members()[0].model.answer.?).?;
    const permit = provisional.permit.binding;
    const ticket = unit.retained.ticket.?;
    const launch = struct {
        fn start(count: *usize, _: anytype) !void {
            count.* += 1;
        }
    }.start;
    var calls: usize = 0;
    try std.testing.expect(!lane.authorized(permit));
    try std.testing.expectError(error.LaunchDeferred, storage.withActionLaunchHandoff(permit, ticket, provisional.watch, &calls, launch));
    try unit.settleAction(settleLaneItem(action, "sibling result"), true);
    if (new_message) {
        try holdMember(&unit);
        var race: LaunchRace = .{ .permit = .{ .action = provisional }, .ticket = ticket };
        try LaunchRace.submit(&unit, &tmp, session.slice(), "fresh", "newer", &race);
        try std.testing.expectError(error.LaunchDeferred, race.start(&storage));
        try std.testing.expect(unit.reconcile());
        try finishIndependent(&unit);
        try std.testing.expectEqual(.retired, try unit.completion().standing.result);
        try std.testing.expectEqual(0, race.starts);
        return;
    }
    try finishIndependent(&unit);
    try std.testing.expectEqual(0, calls);
    try std.testing.expect(lane.authorized(permit));
    const watch = (try unit.retained.members()[0].model.answer.?).?.watch.?;
    try std.testing.expectEqual(provisional.watch.?.cutoff, watch.cutoff);
    try std.testing.expectEqual(storage.recordedGeneration(), watch.generation);
    try std.testing.expect(older.serial < ticket.serial and storage.durable(older));
    try std.testing.expectError(error.StoreFenced, storage.withActionLaunchHandoff(permit, older, watch, &calls, launch));
    try std.testing.expectError(error.StoreFenced, storage.withActionLaunchHandoff(permit, .{ .lane = ticket.lane ^ 1, .serial = ticket.serial }, watch, &calls, launch));
    try storage.withActionLaunchHandoff(permit, ticket, watch, &calls, launch);
    try std.testing.expectEqual(1, calls);
}

const LaunchRace = struct {
    const Work = enum { model, retry, bash, direct };
    const Winner = enum { person, peer, ending, launch, stop, shutdown };
    const fixtures = @import("tests.zig");

    fn postPeer(storage: *Store, tmp: *std.testing.TmpDir, target_session: []const u8) !void {
        var buffer: [protocol.max_workspace_bytes]u8 = undefined;
        var create = try testing.completeConfiguration("sender", "", try testing.canonicalCwd(std.testing.io, &buffer), "model-a");
        create.configuration.tools = try .of(&.{"message_agent"});
        const sender = (try storage.configure(&create, .{})).accepted.session;
        try testing.submitTestMessage(storage, tmp, "ask", "ask", sender.slice(), "send");
        const call = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const tool = try fixtures.messageCall(arena.allocator(), "send", .{ .id = target_session, .text = "newer" });
        try fixtures.settleCallsForTesting(storage, tmp, call, "peer-call", &.{tool});
        const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        try std.testing.expect(try storage.sendAgentMessage(action.binding, target_session, .{}) == .queued);
    }

    fn recheck(race: *LaunchRace, unit: *LaneUnit) !void {
        try std.testing.expectError(error.LaunchDeferred, race.start(unit.lane.host));
        try std.testing.expect(unit.reconcile());
        try finishIndependent(unit);
        const checked = unit.completion().standing;
        try std.testing.expectEqual(.current, try checked.result);
        unit.lane.checkedLaunch(checked.check);
    }

    fn submit(unit: *LaneUnit, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, text: []const u8, race: *LaunchRace) !void {
        const storage = unit.lane.host;
        const file = try tmp.dir.createFile(std.testing.io, "input", .{ .read = true });
        try file.writeStreamingAll(std.testing.io, text);
        try file.sync(std.testing.io);
        var command = try testing.completeMessage(key, session, file, text);
        defer command.removeTemporaryContent(std.testing.io) catch unreachable;
        var reply: @import("domain/command.zig").MessageReply = undefined;
        var submission: store_core.LaneMessage = .{ .input = .{
            .io = std.testing.io,
            .served = storage.servedSet(),
            .tools = storage.hostTools(),
            .command = &command,
            .committed = null,
            .initial_skills = null,
            .captured = null,
            .reply = &reply,
            .receipt = null,
        }, .faults = .{} };
        try std.testing.expect(try unit.lane.enqueue(&submission.loan, session, .fixture));
        if (race.starts == 0) try std.testing.expectError(error.LaunchDeferred, race.start(storage));
        if (unit.held()) {
            try std.testing.expect(unit.continuation(true) == .advance);
            try finishIndependent(unit);
            try std.testing.expect(unit.lane.authorized(race.permit.action.permit.binding));
            try std.testing.expectError(error.LaunchDeferred, race.start(storage));
        } else if (!unit.idle()) {
            try finishIndependent(unit);
            const valid = unit.completion().standing;
            try std.testing.expectEqual(.current, try valid.result);
            unit.lane.checkedLaunch(valid.check);
            try std.testing.expectError(error.LaunchDeferred, race.start(storage));
        }
        try std.testing.expect(unit.receive(false));
        if (race.starts == 0) try std.testing.expectError(error.LaunchDeferred, race.start(storage));
        try finishIndependent(unit);
        try submission.loan.result;
        if (std.mem.eql(u8, text, "conflict")) {
            try std.testing.expect(reply == .conflict);
        } else try std.testing.expectEqual(std.mem.eql(u8, key, "old-message"), reply.accepted.replayed);
    }

    permit: union(enum) { model: @import("domain/model_admission.zig").AttemptAdmission, action: action_domain.ActionAttemptAdmission },
    ticket: store_core.Ticket,
    starts: usize = 0,

    fn start(race: *LaunchRace, storage: *Store) !void {
        switch (race.permit) {
            .model => |m| try storage.withDispatchHandoff(m.permit.binding, m.watch, race.ticket, race, count),
            .action => |b| try storage.withActionLaunchHandoff(b.permit.binding, race.ticket, b.watch, race, countAction),
        }
    }

    fn count(race: *LaunchRace) !void {
        race.starts += 1;
    }
    fn countAction(race: *LaunchRace, watch: @import("../attempt.zig").MessageCutoff) !void {
        try std.testing.expectEqual(race.permit.action.watch.?.cutoff, watch.cutoff);
        try race.count();
    }

    fn run(work: Work, winner: Winner) !void {
        errdefer std.debug.print("launch {t} vs {t}\n", .{ work, winner });
        const options: testing.TestingStoreOptions = .{ .lanes = 2 };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, options);
        var is_open = true;
        defer if (is_open) storage.close() catch unreachable;
        const target_session = try testing.configureTestSessionHomedOn(&storage, 1, 2, "receiver");
        const session = target_session.slice();
        if (winner == .peer) try postPeer(&storage, &tmp, session);
        if (winner == .ending) {
            const child = try testing.configureTestSessionHomedOn(&storage, 0, 2, "child");
            try testing.attach(&storage, session, child.slice());
            try testing.answerTestTurn(&storage, &tmp, child.slice(), "child-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
        }
        var race: LaunchRace = .{ .permit = undefined, .ticket = undefined };
        var input: action_domain.ActionExecutionInput = undefined;
        const capacity = action_domain.Capacity.fromFree(2, true);
        if (work == .bash) try action_tests.queueTestBash(&storage, &tmp, session, "old") else try testing.submitTestMessage(&storage, &tmp, "original", "old-message", session, "run");
        if (work != .model and work != .bash) {
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            switch (work) {
                .retry => {
                    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                    try testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
                    storage.lanes()[1].ready.distrust();
                    race.permit = .{ .model = (try storage.tryAdmitNextModelRetry(action_domain.ActiveOperationFilter.empty(), .{}, null)).? };
                },
                .direct => {
                    _ = try storage.dispatchWork(false, capacity);
                    race.permit = .{ .action = (try fixtures.settleLaunchCall(&storage, &tmp, binding, capacity, .{}, &input, false)).? };
                },
                else => unreachable,
            }
        }
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
        {
            unit.attach(wake.sender());
            defer detachIndependent(&unit);
            try surveyIndependent(&unit);
            var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
            defer prep.deinit();
            switch (work) {
                .model => {
                    try std.testing.expect(try unit.admit(.message, &prep, 1, null, .{}));
                    try finishIndependent(&unit);
                    try std.testing.expectEqual(1, try unit.work.admission.result);
                    race.permit = .{ .model = unit.work.admission.items()[0] };
                },
                .bash => {
                    try std.testing.expect(try unit.pickBash(.{ .out = &input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 }, .{}));
                    try finishIndependent(&unit);
                    race.permit = .{ .action = (try unit.work.bash.result).? };
                    try std.testing.expectEqual(storage.recordedGeneration(), race.permit.action.watch.?.generation);
                },
                else => {
                    try std.testing.expect(try unit.lane.beginAdmission(1));
                    unit.lane.selectSession(session[0..change_ring.id_bytes].*);
                    unit.lane.endAdmission();
                    switch (race.permit) {
                        inline else => |saved| unit.lane.authorize(saved),
                    }
                },
            }
            race.ticket = try storage.durableTicketFor(session[0..change_ring.id_bytes], false);
            try submit(&unit, &tmp, session, "old-message", "run", &race);
            try race.recheck(&unit);
            _ = try testing.configureTestSessionHomedOn(&storage, 0, 2, "unrelated");
            const ring = storage.lockChanges();
            ring.forget(ring.newest);
            storage.unlockChanges();
            try std.testing.expectError(error.LaunchDeferred, race.start(&storage));
            try std.testing.expect(unit.reconcile());
            try submit(&unit, &tmp, session, "old-message", "conflict", &race);
            try race.recheck(&unit);
            if (winner == .shutdown) {
                unit.stop();
                try std.testing.expectError(error.StoreFenced, race.start(&storage));
                try std.testing.expectEqual(0, race.starts);
                return;
            }
            if (winner == .launch) {
                try race.start(&storage);
                try std.testing.expectError(error.MissingLaunchAuthority, race.start(&storage));
            }
            switch (winner) {
                .shutdown => unreachable,
                .launch, .person => try submit(&unit, &tmp, session, "fresh", "newer", &race),
                .peer, .ending => try @import("tests/mail.zig").drainPeerWithReceiver(&unit, wake.sender()),
                .stop => {
                    const commands = @import("domain/command.zig");
                    var stop = try fixtures.completeSessionStop("stop", session);
                    var scratch: commands.CancellationBatch = undefined;
                    var stopping: store_core.Mutation(commands.StopSession) = .{ .input = .ofStop(&stop, &scratch), .faults = .{} };
                    try std.testing.expect(try unit.lane.enqueue(&stopping.loan, session, .fixture));
                    try driveClient(&unit, &stopping.loan);
                    try std.testing.expect(stopping.reply == .accepted);
                },
            }
            if (winner == .person or winner == .stop) {
                try submit(&unit, &tmp, session, "later", "later input", &race);
                try std.testing.expect(!storage.isFenced());
            }
            if (winner != .launch) try std.testing.expectError(error.LaunchDeferred, race.start(&storage));
            try std.testing.expect(unit.reconcile());
            try finishIndependent(&unit);
            const result = try unit.completion().standing.result;
            try std.testing.expectEqual(@as(@TypeOf(result), switch (winner) {
                .shutdown => unreachable,
                .person, .peer => .retired,
                .ending => .current,
                .launch => if (work == .bash or work == .direct) .promote else .current,
                .stop => if (work == .bash or work == .direct) .stopped else .retired,
            }), result);
            try std.testing.expectEqual(@as(usize, @intFromBool(winner == .launch)), race.starts);
            if (winner == .ending) {
                unit.lane.checkedLaunch(unit.completion().standing.check);
                try race.start(&storage);
                try std.testing.expectEqual(1, race.starts);
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND source_kind=2 AND turn_id IS NULL", .{session}));
            }
            const control = unit.completion().standing.control;
            if (winner == .stop and result == .retired) try std.testing.expectEqualStrings("stop", control.?.slice()) else try std.testing.expect(control == null);
            if (result == .stopped) {
                try unit.settleAction(settleLaneItem(race.permit.action.permit.binding, "stopped"), false);
                try finishIndependent(&unit);
                try std.testing.expectEqual(.session_stop, (try unit.completion().action.result).outcome);
            }
        }
        if (winner == .launch or winner == .ending) return;
        try storage.close();
        is_open = false;
        try testing.openMysql(&storage, &tmp, std.testing.io, options);
        is_open = true;
        if (winner == .person or winner == .stop) try std.testing.expect(try storage.commandExistsFor("later", session));
        if (winner == .stop) switch (race.permit) {
            .model => |m| try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='interrupted' AND interrupted_by_command_key='stop'", .{m.permit.binding.operation_id})),
            .action => |b| try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{b.permit.binding.action_id})),
        } else switch (race.permit) {
            .model => |m| try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='superseded' AND interrupted_by_command_key IS NULL AND retry_due_at_ms IS NULL", .{m.permit.binding.operation_id})),
            .action => |b| try action_tests.expectResolution(&storage, b.permit.binding.action_id, "cancelled", "Superseded by a newer Message before launch."),
        }
        const history = try fixtures.testingSessionReportWithProfile(&storage, &tmp, session, 1024 * 1024, .full);
        defer std.testing.allocator.free(history);
        const superseded = std.mem.find(u8, history, if (race.permit == .model) "superseded" else "Superseded by a newer Message");
        try std.testing.expectEqual(winner != .stop, superseded != null);
        const next = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
        try std.testing.expectEqualSlices(u8, session, &next.session);
        const expected: u64 = switch (winner) {
            .person => 3,
            .peer => 2,
            .stop => 1,
            else => unreachable,
        };
        try std.testing.expectEqual(expected, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id=?2", .{ session, next.turn_id }));
    }
};

test "store.mysql independent lane launch arbitration saves the winner across restart" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for (std.enums.values(LaunchRace.Work)) |work| {
        for (std.enums.values(LaunchRace.Winner)) |winner| {
            try LaunchRace.run(work, winner);
        }
    }
}

fn driveClient(unit: *LaneUnit, loan: *store_core.LaneLoan) !void {
    try std.testing.expect(!loan.done.isSet());
    try std.testing.expect(unit.receive(false));
    while (!unit.advance()) {
        try std.testing.expect(!loan.done.isSet());
        unit.awaitForTesting();
    }
    try std.testing.expect(unit.completion() == .client and loan.done.isSet());
    try loan.result;
}

test "store.mysql service loans return diagnostic pages, skills and selected catalog facts" {
    if (!try available()) return error.SkipZigTest;
    const diagnostics = @import("../diagnostic_read.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, io, .{ .lanes = store_core.compiled_lanes });
    defer db.close() catch unreachable;
    var unit: LaneUnit = .{ .lane = db.bindRoot(@import("Store.zig").catalog_key) };
    const session = try testing.configureTestSessionHomedOn(&db, unit.lane.index, store_core.compiled_lanes, "services");
    try db.saveModelFacts(&.{.{ .id = "saved", .context_window = 1024, .efforts = .{}, .provider = "openai" }}, null, null);
    var wake = try Wake.init();
    defer wake.deinit();
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var request: diagnostics.Request = .{};
    try request.session.set(session.slice());
    var page: diagnostics.Page = undefined;
    var reading: @import("domain/diagnostic_read.zig").Reading = .{ .request = &request, .out = &page };
    var skills: Store.SkillsState = .{};
    var catalog = @import("domain/model_facts.zig").Reading.init(arena.allocator(), .{ .providers = &.{ "openai", "other" } });
    var jobs = [_]store_core.LaneRead{
        .{ .query = .{ .diagnostics = &reading } },
        .{ .query = .{ .skills = .{ .reading = .{ .session = session.slice(), .allocator = arena.allocator() }, .out = &skills } } },
        .{ .query = .{ .catalog = &catalog } },
    };
    defer for (&jobs) |*job| job.deinit();
    for (&jobs) |*job| try std.testing.expect(try unit.lane.enqueue(&job.loan, if (job.query == .catalog) "" else session.slice(), .fixture));
    for (&jobs) |*job| try driveClient(&unit, &job.loan);
    try std.testing.expectEqual(0, page.count);
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(try testing.canonicalCwd(io, &cwd), skills.workspace.slice());
    const entries = catalog.result();
    try std.testing.expectEqual(1, entries.len);
    try std.testing.expectEqualStrings("saved", entries[0].id);
}

test "store.mysql inspect loan matches full compound history and failed response binding" {
    if (!try available()) return error.SkipZigTest;
    const fixtures = @import("tests.zig");
    const domain = @import("domain/report.zig");
    const report = @import("domain/session_report_read.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const ref = try testing.configureTestSessionHomedOn(&storage, 0, store_core.compiled_lanes, "inspect-config");
    const session = ref.slice();
    var patch: @import("../wire_request.zig").ConfigureCommand = .{};
    try patch.key.set("inspect-policy");
    try patch.session.set(session);
    patch.configuration.compaction_trigger.state = .value;
    try patch.configuration.compaction_trigger.value.set("1000");
    patch.configuration.output_reservation.state = .value;
    try patch.configuration.output_reservation.value.set("0");
    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
    var body: [6000]u8 = @splat('x');
    body[2047] = '\n';
    body[2048] = '"';
    try testing.submitTestMessage(&storage, &tmp, "question", "question", session, &body);
    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try testing.submitTestMessageParts(&storage, &tmp, "compound", session, &.{
        .{ .bytes = "text" },
        .{ .bytes = @embedFile("../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
    });
    try fixtures.settleCallsForTestingWithFaults(&storage, &tmp, first, "answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
    for ([_][]const u8{ "followup-a", "followup-b", "followup-c" }) |name| {
        try testing.submitTestMessage(&storage, &tmp, name, name, session, name);
    }
    const expected = try fixtures.testingSessionReportWithProfile(&storage, &tmp, session, 1 << 20, .full);
    defer std.testing.allocator.free(expected);
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.bindToRef(session) };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    const page = try @import("../os/pages.zig").Mapped(report.CurrentPage).map();
    defer page.unmap();
    for ([_]u64{ first.attempt_ordinal, first.attempt_ordinal + 1 }) |attempt| {
        page.value.* = .{ .session = session, .failed = .{ .session = session, .operation = first.operation_id, .attempt = attempt } };
        defer page.value.deinit();
        try std.testing.expect(try unit.lane.enqueue(&page.value.loan, session, .fixture));
        try driveClient(&unit, &page.value.loan);
        const binding = page.value.failed.?.binding();
        if (attempt == first.attempt_ordinal) try std.testing.expectEqualDeep(first, try binding) else try std.testing.expectError(error.ContentNotFound, binding);
    }
    var scratch_path: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &scratch_path);
    var used = std.atomic.Value(u64).init(0);
    var capture: domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = .{ .used = &used, .limit = 1 << 20 } };
    try capture.create(scratch_path[0..length], 2, false);
    defer capture.deinit();
    const reply = try std.testing.allocator.create(domain.ReportReply);
    defer std.testing.allocator.destroy(reply);
    reply.init(&capture, .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 });
    page.value.* = .{ .session = session, .full = reply };
    defer page.value.deinit();
    try std.testing.expect(try unit.lane.enqueue(&page.value.loan, session, .fixture));
    try std.testing.expect(unit.receive(false));
    var dropped = false;
    while (!unit.advance()) {
        if (store_core.compiled_lanes > 1 and !dropped and capture.length > 0) {
            engineOf(unit.lane).mysql.state.testing_drop = .next_pass;
            dropped = true;
        }
        unit.awaitForTesting();
    }
    try std.testing.expect(dropped == (store_core.compiled_lanes > 1) and page.value.loan.done.isSet());
    try std.testing.expect(unit.work.preflight.full == null);
    try page.value.loan.result;
    try std.testing.expect(page.value.pressure.hasRead());
    var sealed = try capture.seal();
    defer sealed.deinit();
    var bytes: [domain.SessionReport.read_window_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, bytes[0..try sealed.read(0, &bytes)]);
    var full_scratch: domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = .{ .used = &used, .limit = 0 } };
    try full_scratch.create(scratch_path[0..length], 3, false);
    defer full_scratch.deinit();
    reply.init(&full_scratch, .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 });
    var refused_page: report.CurrentPage = .{ .session = session, .full = reply };
    defer refused_page.deinit();
    try std.testing.expect(try unit.lane.enqueue(&refused_page.loan, session, .fixture));
    try std.testing.expectError(error.ReportScratchExhausted, driveClient(&unit, &refused_page.loan));
    try std.testing.expect(unit.work.preflight.full == null);
}

test "store.mysql saved read loans return action pages, proposal bytes and result refusals" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "reads");
    try testing.submitTestMessage(&storage, &tmp, "answered", "answered", session.slice(), "question");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try testing.settleAnswerTestTurn(&storage, &tmp, model, "answer", &.{.{ .encoded = "original", .decoded = "original" }});
    const binding = try action_tests.admitTestBash(&storage, &tmp, session.slice(), "read");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.bindToRef(session.slice()) };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const page = @import("../action_read.zig");
    var request: page.Request = .{ .action_id = binding.action_id };
    try request.session.set(session.slice());
    const out = try memory.allocator().create(page.Read);
    for ([_]u64{ 0, 1 }) |offset| {
        request.offset = offset;
        var read: store_core.LaneRead = .{ .query = .{ .action_page = try .init(memory.allocator(), &request, out) } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
        if (offset == 0) {
            try driveClient(&unit, &read.loan);
            try std.testing.expect(out.status.pending == .attempted);
        } else try std.testing.expectError(error.InvalidCursor, driveClient(&unit, &read.loan));
    }
    const Saved = store_core.LaneRead.SavedContent;
    const Case = struct { source: Saved.Source, expected: anyerror![]const u8 };
    for ([_]Case{
        .{ .source = .{ .result = "answered" }, .expected = "original" },
        .{ .source = .{ .result = "missing" }, .expected = error.ResultNotFound },
        .{ .source = .{ .result = "read-message" }, .expected = error.ResultNotReady },
        .{ .source = .{ .action = .{ .session = session.slice(), .id = 0, .field = .call_id } }, .expected = error.ActionNotFound },
        .{ .source = .{ .action = .{ .session = session.slice(), .id = binding.action_id, .field = .call_id } }, .expected = "read-call" },
        .{ .source = .{ .action = .{ .session = session.slice(), .id = binding.action_id, .field = .arguments } }, .expected = "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}" },
    }) |case| {
        var used = std.atomic.Value(u64).init(0);
        var capture: @import("domain/report.zig").SessionReportCapture = .{ .writer = null, .io = std.testing.io, .budget = .{ .used = &used, .limit = 4096 } };
        defer capture.deinit();
        var buffer: [3]u8 = undefined;
        var saved: Saved = .{ .source = case.source, .capture = &capture, .buffer = &buffer };
        var read: store_core.LaneRead = .{ .query = .{ .saved_content = &saved } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
        if (case.expected) |expected| {
            try driveClient(&unit, &read.loan);
            try std.testing.expectEqualStrings(expected, capture.buffer[0..capture.buffered]);
        } else |err| try std.testing.expectError(err, driveClient(&unit, &read.loan));
    }
    const original = @import("../protocol.zig").contentDigest("original");
    inline for (.{
        "UPDATE content SET form=1 WHERE digest=?1",
        "UPDATE content SET form=0,byte_length=0,head=NULL WHERE digest=?1",
    }) |damage| {
        try testing.exec(&storage, damage, .{testing.Blob{ .bytes = &original }});
        var used = std.atomic.Value(u64).init(0);
        var capture: @import("domain/report.zig").SessionReportCapture = .{ .writer = null, .io = std.testing.io, .budget = .{ .used = &used, .limit = 4096 } };
        defer capture.deinit();
        var buffer: [3]u8 = undefined;
        var saved: Saved = .{ .source = .{ .result = "answered" }, .capture = &capture, .buffer = &buffer };
        var read: store_core.LaneRead = .{ .query = .{ .saved_content = &saved } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
        try std.testing.expectError(error.SessionDamaged, driveClient(&unit, &read.loan));
        try std.testing.expect(!storage.isFenced());
    }
}

test "store.mysql damaged bytes read through an active lane refuse a reply and fence a Host read" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const content = @import("domain/content.zig");
    const Client = struct {
        reader: content.ContentReader = undefined,
        result: anyerror!usize = undefined,
        done: std.atomic.Value(bool) = .init(false),

        fn run(client: *@This()) void {
            var bytes: [64]u8 = undefined;
            client.result = client.reader.read(0, &bytes);
            client.done.store(true, .release);
        }
    };
    const Damage = enum { digest, missing };
    for ([_]content.Consumer{ .reply, .host }) |consumer| for (std.enums.values(Damage)) |damage| {
        errdefer std.debug.print("{t} {t}\n", .{ consumer, damage });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch unreachable;
        const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "bytes");
        try testing.submitTestMessage(&storage, &tmp, "plain", "plain", session.slice(), "plain text");
        try testing.submitTestMessageParts(&storage, &tmp, "parts", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
        const position = try testing.queryU64(&storage, "SELECT admission_position FROM admission WHERE command_key=?1", .{"plain"});
        const owner = try testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{"parts"});
        const locations = [_]content.ContentLocation{
            try storage.openActivityContent(&.{ .session = session, .position = position }),
            try storage.openPublicPart(session.slice(), .{ .message = owner }, 1, 0),
        };
        for (locations, [_][]const u8{ "PLAIN TEXT", "SECOND" }) |location, changed| switch (damage) {
            .digest => try testing.exec(&storage, "UPDATE content SET head=?2 WHERE content_id=?1", .{ @as(u64, @intCast(location.content_id)), changed }),
            .missing => try testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{@as(u64, @intCast(location.content_id))}),
        };
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: LaneUnit = .{ .lane = locations[0].lane };
        unit.attach(wake.sender());
        defer detachIndependent(&unit);
        for (locations) |location| {
            try std.testing.expect(location.lane == unit.lane);
            var client: Client = .{};
            if (consumer == .reply) client.reader.openReply(location, false) else client.reader.open(location);
            defer client.reader.close();
            const thread = try std.Thread.spawn(.{}, Client.run, .{&client});
            defer thread.join();
            while (!client.done.load(.acquire)) {
                _ = unit.receive(false);
                while (!unit.idle()) if (!unit.advance()) unit.awaitForTesting();
            }
            if (consumer == .host) {
                try std.testing.expectError(if (damage == .digest) error.CorruptStore else error.ContentNotFound, client.result);
                try std.testing.expectEqual(damage == .digest, storage.isFenced());
                break;
            }
            try std.testing.expectError(error.SessionDamaged, client.result);
            try std.testing.expect(!storage.isFenced());
        }
    };
}

fn publicLoan(unit: *LaneUnit, scope: enum { read, snapshot }, query: @FieldType(store_core.LaneRead, "query")) !void {
    var job: store_core.LaneRead = .{ .query = query };
    if (scope == .snapshot) job.loan.kind = .snapshot;
    try std.testing.expect(try unit.lane.enqueue(&job.loan, "", .fixture));
    try std.testing.expect(unit.receive(false));
    while (!unit.idle()) {
        try std.testing.expect(!job.loan.returned());
        if (!unit.advance()) unit.awaitForTesting();
    }
    try std.testing.expect(unit.completion() == .client and job.loan.returned());
    try job.loan.result;
}

test "store.mysql Activity loans return page, search, part metadata and bytes through a foreign home" {
    if (!try available()) return error.SkipZigTest;
    const reads = @import("domain/reads.zig");
    const parts = @import("domain/public_parts.zig");
    const search = @import("../session_search.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer db.close() catch unreachable;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session = try testing.configureTestSessionHomedOn(&db, 0, store_core.compiled_lanes, "read-session");
    try testing.submitTestMessageParts(&db, &tmp, "compound", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "needle" } });
    try testing.submitTestMessage(&db, &tmp, "plain", "plain", session.slice(), "second needle");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &db.lanes()[store_core.compiled_lanes - 1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);

    var corpus: search.Request = .{ .start = .{ .query = .{} } };
    try corpus.start.query.set("needle");
    const hits = try a.create(search.Page);
    try publicLoan(&unit, .read, .{ .corpus = .{ .request = &corpus, .out = hits } });
    try std.testing.expect(hits.status == .unsupported);

    var request: protocol.ActivityPage = .{ .session = session, .kinds = .initOne(.admission) };
    const page = try a.create(protocol.ActivityFacts);
    try publicLoan(&unit, .snapshot, .{ .activity_page = .{ .request = &request, .out = page } });
    try std.testing.expectEqual(2, page.count);
    const owner = page.items[0].value.admission.admission;
    var query: protocol.ActivitySearch = .{ .session = session, .kinds = request.kinds };
    try query.query.set("needle");
    const matches = try a.create(protocol.ActivitySearchFacts);
    const read = try a.create(reads.ActivityRead);
    const searching = try a.create(reads.ActivitySearchState);
    searching.* = .{ .request = &query, .out = matches };
    read.* = .{ .input = .{ .search = searching } };
    defer read.deinit();
    try publicLoan(&unit, .snapshot, .{ .activity = read });
    try std.testing.expectEqual(2, matches.count);
    try std.testing.expectEqual(@as(?u32, 1), matches.items[1].hits[0].part);
    const body: protocol.ReadActivityContent = .{ .session = session, .position = matches.items[0].position };
    read.deinit();
    read.* = .{ .input = .{ .body = .{ .request = &body } } };
    try publicLoan(&unit, .snapshot, .{ .activity = read });
    try std.testing.expectEqual("second needle".len, read.input.body.result.content.reference.length);

    const compound: protocol.ReadActivityContent = .{ .session = session, .position = matches.items[1].position };
    read.deinit();
    read.* = .{ .input = .{ .body = .{ .request = &compound } } };
    try std.testing.expectError(error.ContentIsParts, publicLoan(&unit, .snapshot, .{ .activity = read }));

    var reader = try parts.Reader.init(session, .{ .message = owner });
    defer reader.deinit();
    var seen: usize = 0;
    while (true) {
        var list: parts.Reading = .{ .session = session.slice(), .owner = reader.owner, .target = .{ .list = .{ .reader = &reader } } };
        try publicLoan(&unit, if (reader.phase == .resolve) .snapshot else .read, .{ .parts = &list });
        switch (list.target.list.progress) {
            .part => seen += 1,
            .done => break,
            else => {},
        }
    }
    try std.testing.expectEqual(2, seen);
    var selected: parts.Reading = .{ .session = session.slice(), .owner = reader.owner, .target = .{ .part = .{ .ordinal = 1, .start = 0 } } };
    try publicLoan(&unit, .snapshot, .{ .parts = &selected });
    var bytes: [6]u8 = undefined;
    try publicLoan(&unit, .read, .{ .raw = .{ .id = selected.target.part.stored.content_id, .start = 0, .into = &bytes } });
    try std.testing.expectEqualStrings("needle", &bytes);
    selected.target.part.start = bytes.len + 1;
    try std.testing.expectError(error.RangeOutOfBounds, publicLoan(&unit, .snapshot, .{ .parts = &selected }));
    try std.testing.expect(!db.isFenced());
}

fn currentWire(unit: *LaneUnit, tmp: *std.testing.TmpDir, session: []const u8) ![]u8 {
    var path: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var used = std.atomic.Value(u64).init(0);
    var capture: @import("domain/report.zig").SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 1024 * 1024 } };
    try capture.create(path[0..length], 73, false);
    defer capture.deinit();
    const reply = try std.testing.allocator.create(@import("tests.zig").TestingReportReply);
    defer std.testing.allocator.destroy(reply);
    reply.init(&capture, .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 });
    const page = try @import("../os/pages.zig").Mapped(@import("domain/session_report_read.zig").CurrentPage).map();
    defer page.unmap();
    page.value.init(session, reply);
    defer page.value.deinit();
    try std.testing.expect(try unit.lane.enqueue(&page.value.loan, session, .fixture));
    try driveClient(unit, &page.value.loan);
    var saved = try capture.seal();
    defer saved.deinit();
    const bytes = try std.testing.allocator.alloc(u8, @intCast(saved.length));
    errdefer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(bytes.len, try saved.read(0, bytes));
    return bytes;
}

test "store.mysql Current streams compound pressure through the same capture as a direct report" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    const fixtures = @import("tests.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try HostSchedule.open(&storage, &tmp);
    defer HostSchedule.close(&storage);
    const session = try testing.configureTestSession(&storage, "report-pressure-config");
    try testing.submitTestMessage(&storage, &tmp, "first", "first", session.slice(), "first");
    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const parts: [65]testing.MessagePart = @splat(.{ .bytes = "report pressure text" });
    try testing.submitTestMessageParts(&storage, &tmp, "report-pressure-parts", session.slice(), &parts);
    try fixtures.settleCallsForTestingWithFaults(&storage, &tmp, first, "answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
    const expected = try fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
    defer std.testing.allocator.free(expected);
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.bindToRef(session.slice()) };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    const actual = try currentWire(&unit, &tmp, session.slice());
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(std.mem.indexOf(u8, actual, "\"context_estimate\":\"1315\"") != null);
}

test "store.mysql competing Stops share one command key until proof and both homes stay usable" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    const commands = @import("domain/command.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try HostSchedule.open(&storage, &tmp);
    defer HostSchedule.close(&storage);
    const sessions = [_]protocol.Bounded(protocol.max_session_bytes){
        try testing.configureTestSessionHomedOn(&storage, 0, store_core.compiled_lanes, "left"),
        try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "right"),
    };
    var wake = try Wake.init();
    defer wake.deinit();
    const sibling = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "sibling");
    const units = try std.testing.allocator.alloc(LaneUnit, 2);
    defer std.testing.allocator.free(units);
    var requests: [2]@import("../command_input.zig").SessionStopCommand = @splat(.{});
    var stops: [2]store_core.Mutation(commands.StopSession) = undefined;
    var scratch: [2]commands.CancellationBatch = undefined;
    for (units, &sessions, &requests, &stops, &scratch) |*unit, *session, *request, *stop, *batch| {
        unit.* = .{ .lane = storage.bindToRef(session.slice()) };
        unit.attach(wake.sender());
        try request.key.set("same-key");
        try request.session.set(session.slice());
        stop.* = .{ .input = .ofStop(request, batch), .faults = .{} };
        try std.testing.expect(try unit.lane.enqueue(&stop.loan, session.slice(), .fixture));
    }
    defer for (units) |*unit| detachIndependent(unit);
    try std.testing.expect(units[0].receive(false));
    try std.testing.expect(!units[1].receive(false));
    var third: @import("../command_input.zig").SessionStopCommand = .{};
    try third.key.set("unrelated");
    try third.session.set(sibling.slice());
    var separate: store_core.Mutation(commands.StopSession) = .{ .input = .ofStop(&third, &scratch[1]), .faults = .{} };
    try std.testing.expect(try units[1].lane.enqueue(&separate.loan, sibling.slice(), .fixture));
    try driveClient(&units[1], &separate.loan);
    try std.testing.expect(separate.reply == .accepted);
    while (units[0].phase == .running) try std.testing.expect(!units[0].advance());
    try std.testing.expect(!units[1].receive(false));
    try finishIndependent(&units[0]);
    try stops[0].loan.result;
    try std.testing.expect(stops[0].reply == .accepted and !stops[0].reply.accepted.replayed);
    try driveClient(&units[1], &stops[1].loan);
    try std.testing.expect(stops[1].reply == .conflict);
    for (units, &sessions) |*unit, *session| {
        var read: store_core.LaneRead = .{ .query = .{ .exists = .{ .key = "same-key" } } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
        try driveClient(unit, &read.loan);
        try std.testing.expectEqualStrings(sessions[0].slice(), read.query.exists.saved.?.target.slice());
    }
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql a refilled inspection queue leaves a runnable Message an admission turn" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    const reads = @import("domain/reads.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try HostSchedule.open(&storage, &tmp);
    defer HostSchedule.close(&storage);
    const session = try testing.configureTestSession(&storage, "inspection-load");
    try testing.submitTestMessage(&storage, &tmp, "message", "message", session.slice(), "question");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.bindToRef(session.slice()) };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    try surveyIndependent(&unit);
    var out: reads.SessionObservation = undefined;
    var inspection: reads.Inspection = .{ .session = session.slice(), .out = &out };
    var queue: [2]store_core.LaneRead = undefined;
    for (&queue) |*read| {
        read.* = .{ .query = .{ .inspect = &inspection } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
    }
    for (0..4) |i| {
        const read = &queue[i % 2];
        try driveClient(&unit, &read.loan);
        try std.testing.expect(out.found);
        read.* = .{ .query = .{ .inspect = &inspection } };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, session.slice(), .fixture));
    }
    var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
    defer prep.deinit();
    try std.testing.expect(try unit.admit(.message, &prep, 1, null, .{}));
    try finishIndependent(&unit);
    const binding = unit.completion().admission.saved[0].permit.binding;
    try std.testing.expectEqualStrings(session.slice(), &binding.session);
    for (&queue) |*read| try driveClient(&unit, &read.loan);
}

fn rootConfigure(storage: *Store, configure: *const @import("../wire_request.zig").ConfigureCommand, reply: *@import("../command_reply.zig").ConfigureReply) store_core.Mutation(@import("domain/command.zig").Configure) {
    return .{ .input = .{
        .io = std.testing.io,
        .served = storage.servedSet(),
        .tools = storage.hostTools(),
        .command = configure,
        .preset = null,
        .initial_skills = null,
        .reload_capture = null,
        .allocator = std.testing.allocator,
        .committed = null,
        .reply = reply,
        .receipt = null,
    }, .faults = .{} };
}

test "store.mysql contested creation orders only its own root lookups and writes" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    const commands = @import("domain/command.zig");
    const Reply = @import("../command_reply.zig").ConfigureReply;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try HostSchedule.open(&storage, &tmp);
    defer HostSchedule.close(&storage);
    const key = "contested-root";
    var roots: LaneUnit = .{ .lane = storage.bindRoot(key) };
    var owner: LaneUnit = .{ .lane = &storage.lanes()[if (roots.lane.index == 0) @as(usize, 1) else 0] };
    const session = try testing.configureTestSessionHomedOn(&storage, owner.lane.index, store_core.compiled_lanes, "owner");
    var key_buf: [32]u8 = undefined;
    const other = for (0..256) |n| {
        const candidate = try std.fmt.bufPrint(&key_buf, "other-root-{d}", .{n});
        if (storage.bindRoot(candidate) == roots.lane) break candidate;
    } else return error.TestUnexpectedResult;
    var path: [protocol.max_workspace_bytes]u8 = undefined;
    const cwd = try testing.canonicalCwd(std.testing.io, &path);
    const contested = try testing.completeConfiguration(key, "", cwd, "model-a");
    const independent = try testing.completeConfiguration(other, "", cwd, "model-a");
    var first: Reply = undefined;
    var second: Reply = undefined;
    var blocked = rootConfigure(&storage, &contested, &first);
    var create = rootConfigure(&storage, &independent, &second);
    var same: store_core.LaneRead = .{ .query = .{ .exists = .{ .key = key } } };
    var fresh: store_core.LaneRead = .{ .query = .{ .exists = .{ .key = other } } };
    var stop: @import("../command_input.zig").SessionStopCommand = .{ .session = session };
    try stop.key.set(key);
    var scratch: commands.CancellationBatch = undefined;
    var claim: store_core.Mutation(commands.StopSession) = .{ .input = .ofStop(&stop, &scratch), .faults = .{} };
    var wake = try Wake.init();
    defer wake.deinit();
    owner.attach(wake.sender());
    defer detachIndependent(&owner);
    roots.attach(wake.sender());
    defer detachIndependent(&roots);
    try std.testing.expect(try owner.lane.enqueue(&claim.loan, session.slice(), .fixture));
    try std.testing.expect(owner.receive(false));
    defer if (!owner.idle()) finishIndependent(&owner) catch unreachable;
    for ([_]*store_core.LaneLoan{ &blocked.loan, &same.loan, &fresh.loan }) |loan| {
        try std.testing.expect(try roots.lane.enqueue(loan, "", .fixture));
    }
    var skills: Store.SkillsState = .{};
    var missing: store_core.LaneRead = .{ .query = .{ .skills = .{
        .reading = .{ .session = "", .allocator = std.testing.allocator },
        .out = &skills,
    } } };
    defer missing.deinit();
    try std.testing.expectError(error.SessionNotFound, roots.lane.enqueue(&missing.loan, "", .fixture));
    try driveClient(&roots, &fresh.loan);
    try std.testing.expect(fresh.query.exists.saved == null);
    try std.testing.expect(try roots.lane.enqueue(&create.loan, "", .fixture));
    try driveClient(&roots, &create.loan);
    try std.testing.expect(second == .accepted and !second.accepted.replayed);
    try std.testing.expect(!same.loan.returned() and !blocked.loan.returned() and !claim.loan.returned());
    try finishIndependent(&owner);
    try claim.loan.result;
    try std.testing.expect(claim.reply == .accepted);
    try driveClient(&roots, &blocked.loan);
    try std.testing.expect(first == .conflict);
    try driveClient(&roots, &same.loan);
    try std.testing.expectEqualStrings(session.slice(), same.query.exists.saved.?.target.slice());
}

test "store.mysql client FIFO proves configure, replay, stop and inspection while another home waits" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for (std.enums.values(ClientLoss)) |loss| try proveClientLoans(loss);
}

const ClientLoss = enum { none, writes, reads };

fn proveClientLoans(loss: ClientLoss) !void {
    const input = @import("../command_input.zig");
    const commands = @import("domain/command.zig");
    const reads = @import("domain/reads.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const key = "client-root";
    var unit: LaneUnit = .{ .lane = storage.bindRoot(key) };
    var held: LaneUnit = .{ .lane = &storage.lanes()[if (unit.lane.index == 0) @as(usize, 1) else 0] };
    const other = try testing.configureTestSessionHomedOn(&storage, held.lane.index, store_core.compiled_lanes, "slow");
    const binding = try action_tests.admitTestBash(&storage, &tmp, other.slice(), "slow");
    var wake = try Wake.init();
    defer wake.deinit();
    held.attach(wake.sender());
    defer detachIndependent(&held);
    unit.attach(wake.sender());
    var attached = true;
    defer if (attached) detachIndependent(&unit);
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    try held.settleAction(settleLaneItem(binding, "held"), false);
    defer if (!held.idle()) finishIndependent(&held) catch unreachable;
    try std.testing.expect(!held.advance() and held.phase == .running);

    var path: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration(key, "", try testing.canonicalCwd(std.testing.io, &path), "model-a");
    var reply: @import("../command_reply.zig").ConfigureReply = undefined;
    var create = rootConfigure(&storage, &configure, &reply);
    var exists: store_core.LaneRead = .{ .query = .{ .exists = .{ .key = key } } };
    if (loss == .writes) engineOf(unit.lane).mysql.state.testing_drop = .before_commit;
    try std.testing.expect(try unit.lane.enqueue(&create.loan, "", .fixture));
    try std.testing.expect(try unit.lane.enqueue(&exists.loan, "", .fixture));
    try std.testing.expect(unit.receive(false));
    while (unit.phase == .running) try std.testing.expect(!unit.advance());
    try std.testing.expect(unit.phase == .closing and unit.group.started);
    try std.testing.expect(!create.loan.done.isSet() and !exists.loan.done.isSet());
    try finishIndependent(&unit);
    try create.loan.result;
    try std.testing.expect(create.loan.done.isSet() and reply == .accepted and !reply.accepted.replayed);
    const session = reply.accepted.session;
    try std.testing.expect(storage.bindToRef(session.slice()) == unit.lane);
    try driveClient(&unit, &exists.loan);
    try std.testing.expect(exists.query.exists.saved != null);
    var replay: store_core.Mutation(commands.Configure) = .{ .input = create.input, .faults = .{} };
    try std.testing.expect(try unit.lane.enqueue(&replay.loan, "", .fixture));
    try driveClient(&unit, &replay.loan);
    try std.testing.expect(reply == .accepted and reply.accepted.replayed);
    try std.testing.expectEqualStrings(session.slice(), reply.accepted.session.slice());

    inline for (.{ .session_pin, .session_retry }) |kind| {
        const Save = commands.SaveSessionControl(kind);
        var control: if (kind == .session_pin) input.SessionPinCommand else input.SessionRetryCommand = .{};
        try control.key.set(@tagName(kind));
        try control.session.set(session.slice());
        if (kind == .session_retry) control.retry_offer = 1;
        for ([_]bool{ false, true }) |replayed| {
            var change: store_core.Mutation(Save) = .{ .input = .{ .command = &control }, .faults = .{} };
            try std.testing.expect(try unit.lane.enqueue(&change.loan, session.slice(), .fixture));
            try driveClient(&unit, &change.loan);
            if (kind == .session_pin) {
                try std.testing.expect(change.reply == .accepted and change.reply.accepted.replayed == replayed);
            } else try std.testing.expect(change.reply == .rejected and change.reply.rejected.replayed == replayed);
        }
    }

    var stop: input.SessionStopCommand = .{};
    try stop.key.set("client-stop");
    try stop.session.set(session.slice());
    var scratch: commands.CancellationBatch = undefined;
    var stopping: store_core.Mutation(commands.StopSession) = .{ .input = .ofStop(&stop, &scratch), .faults = .{} };
    var out: reads.SessionObservation = undefined;
    var inspection: reads.Inspection = .{ .session = session.slice(), .out = &out };
    var marker: store_core.LaneRead = .{ .query = .{ .inspect = &inspection } };
    if (loss == .writes) engineOf(unit.lane).mysql.state.testing_drop = .after_commit;
    try std.testing.expect(try unit.lane.enqueue(&stopping.loan, session.slice(), .fixture));
    try std.testing.expect(try unit.lane.enqueue(&marker.loan, session.slice(), .fixture));
    const id = session.slice()[0..change_ring.id_bytes].*;
    try std.testing.expect(unit.lane.pendingMutationHeld(id));
    try std.testing.expect(unit.receive(false));
    while (unit.phase == .running) try std.testing.expect(!unit.advance());
    try std.testing.expect(unit.lane.pendingMutationHeld(id));
    try std.testing.expect(!marker.loan.done.isSet() and !stopping.loan.done.isSet());
    try finishIndependent(&unit);
    try stopping.loan.result;
    try std.testing.expect(!unit.lane.pendingMutationHeld(id));
    try std.testing.expect(stopping.reply == .accepted and !stopping.reply.accepted.replayed);
    if (loss == .reads) engineOf(unit.lane).mysql.state.testing_drop = .next_pass;
    try driveClient(&unit, &marker.loan);
    try std.testing.expect(out.found and out.pending_messages == 0);
    try std.testing.expectEqualStrings(session.slice(), out.session.slice());
    try std.testing.expect(held.phase == .running and !unit.receive(false));

    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var skills: Store.SkillsState = .{};
    var lookup: store_core.LaneRead = .{ .query = .{ .skills = .{ .reading = .{ .session = session.slice(), .allocator = memory.allocator() }, .out = &skills } } };
    defer lookup.query.skills.reading.deinit();
    try std.testing.expect(try unit.lane.enqueue(&lookup.loan, session.slice(), .fixture));
    try driveClient(&unit, &lookup.loan);
    try std.testing.expectEqualStrings(out.workspace.slice(), skills.workspace.slice());
    const directories: [17][32]u8 = @splat(@splat(0));
    var captured: [directories.len]Store.AgentsMdCaptured = undefined;
    var query: Store.AgentsMdQuery = .{ .directories = &directories, .captured = &captured };
    var agents: store_core.LaneRead = .{ .query = .{ .agents = .{ .session = session.slice(), .query = &query } } };
    try std.testing.expect(try unit.lane.enqueue(&agents.loan, session.slice(), .fixture));
    if (loss == .reads) engineOf(unit.lane).mysql.state.testing_drop = .next_pass;
    try driveClient(&unit, &agents.loan);
    try std.testing.expectEqualStrings(out.workspace.slice(), query.workspace.slice());
    for (captured) |value| try std.testing.expect(value == null);

    var permission: input.PermissionDecisionCommand = .{ .action_id = std.math.maxInt(i32) };
    try permission.session.set(session.slice());
    try permission.key.set("no-such-action");
    var decide: store_core.Mutation(commands.DecidePermission) = .{ .input = .{ .command = &permission, .target = null, .denial_reason = null }, .faults = .{} };
    try std.testing.expect(try unit.lane.enqueue(&decide.loan, session.slice(), .fixture));
    try driveClient(&unit, &decide.loan);
    try std.testing.expect(decide.reply == .rejected);

    var interruption: input.ModelInterruptionCommand = .{ .turn_id = 1, .operation_id = 1 };
    try interruption.session.set(session.slice());
    try interruption.key.set("no-such-model");
    var interrupt: store_core.Mutation(commands.InterruptModel) = .{ .input = .{ .command = &interruption }, .faults = .{} };
    try std.testing.expect(try unit.lane.enqueue(&interrupt.loan, session.slice(), .fixture));
    try driveClient(&unit, &interrupt.loan);
    try std.testing.expect(interrupt.reply == .rejected);

    if (loss == .reads) engineOf(unit.lane).mysql.state.testing_drop = .next_pass;
    const snapshot = try currentWire(&unit, &tmp, session.slice());
    defer std.testing.allocator.free(snapshot);
    var archive: input.SessionArchiveCommand = .{};
    try archive.session.set(session.slice());
    try archive.key.set("client-archive");
    var archiving: store_core.Mutation(commands.ArchiveSession) = .{ .input = .{ .command = &archive, .scratch = &scratch }, .faults = .{} };
    try std.testing.expect(try unit.lane.enqueue(&archiving.loan, session.slice(), .fixture));
    try driveClient(&unit, &archiving.loan);
    try std.testing.expect(archiving.reply == .accepted and archiving.reply.accepted.archived);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"archive_state\":\"active\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, session.slice()) != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "model-a") != null);

    var retry: store_core.Mutation(commands.StopSession) = .{ .input = .ofStop(&stop, &scratch), .faults = .{} };
    var disconnected: store_core.LaneRead = .{ .query = .{ .inspect = &inspection } };
    try std.testing.expect(try unit.lane.enqueue(&retry.loan, session.slice(), .fixture));
    try std.testing.expect(try unit.lane.enqueue(&disconnected.loan, session.slice(), .fixture));
    try std.testing.expect(unit.receive(false));
    unit.stop();
    try std.testing.expect(disconnected.loan.done.isSet() and !retry.loan.done.isSet());
    try std.testing.expectError(error.MultiLaneDispatchUnavailable, disconnected.loan.result);
    try finishIndependent(&unit);
    try retry.loan.result;
    try std.testing.expect(retry.loan.done.isSet() and retry.reply.accepted.replayed);
    try std.testing.expectEqualDeep(stopping.reply.accepted.selection, retry.reply.accepted.selection);
    try std.testing.expect(!unit.receive(false));
    unit.detach();
    attached = false;
    try storage.inspectSession(session.slice(), &out);
}

const TerminalCase = enum { prepare, spawn, cancel, model };

test "store.mysql independent lane retires failures only at proof and accepts the next Message" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for (std.enums.values(TerminalCase)) |kind| {
        for ([_]Drop{ .none, .before_commit, .after_commit }) |drop| try proveTerminal(kind, drop);
    }
}

fn proveTerminal(kind: TerminalCase, drop: Drop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const ref = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "terminal");
    if (kind == .model) {
        try testing.submitTestMessage(&storage, &tmp, "before", "before", ref.slice(), "question");
    } else try action_tests.queueTestBash(&storage, &tmp, ref.slice(), "before");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    try surveyIndependent(&unit);
    var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
    defer prep.deinit();
    var input: action_domain.ActionExecutionInput = undefined;
    if (kind == .model) {
        try std.testing.expect(try unit.admit(.message, &prep, 1, null, .{}));
        try finishIndependent(&unit);
        const binding = unit.completion().admission.saved[0].permit.binding;
        try unit.queueFailure(std.testing.allocator, .{ .model = .{ .binding = binding, .failure = .{ .uncorrelated = "provider_prepare" }, .disposition = .ordinary, .faults = .{} } });
    } else {
        try std.testing.expect(try unit.pickBash(.{ .out = &input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 }, .{}));
        try finishIndependent(&unit);
        const binding = (try unit.completion().bash).?.permit.binding;
        var item = settleLaneItem(binding, @tagName(kind));
        item.code = if (kind == .cancel) .cancelled else .spawn_failed;
        try unit.queueFailure(std.testing.allocator, .{ .action = item });
    }
    const file = try tmp.dir.createFile(std.testing.io, "after", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "next");
    try file.sync(std.testing.io);
    var command = try testing.completeMessage("after", ref.slice(), file, "next");
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    var reply: @import("domain/command.zig").MessageReply = undefined;
    var job: store_core.LaneMessage = .{ .input = .{ .io = std.testing.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &command, .committed = null, .initial_skills = null, .captured = null, .reply = &reply, .receipt = null }, .faults = .{} };
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    engineOf(unit.lane).mysql.state.testing_drop = drop;
    try std.testing.expect(try unit.startFailure(false));
    while (unit.phase == .running) try std.testing.expect(!unit.advance());
    try std.testing.expect(unit.lane.pendingLaunch(ref.slice()) != null);
    try std.testing.expect(try unit.lane.enqueue(&job.loan, ref.slice(), .fixture));
    try finishIndependent(&unit);
    try unit.completion().failure.result;
    try std.testing.expect(!try unit.startFailure(false));
    try std.testing.expect(unit.lane.pendingLaunch(ref.slice()) == null);
    try std.testing.expect(unit.receive(false));
    try finishIndependent(&unit);
    try job.loan.result;
    try std.testing.expect(reply == .accepted and !storage.isFenced());
}

test "store.mysql independent lane leaves a damaged Session's model failure and keeps running" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const ref = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "damaged");
    try testing.submitTestMessage(&storage, &tmp, "before", "before", ref.slice(), "question");
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    try surveyIndependent(&unit);
    var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
    defer prep.deinit();
    try std.testing.expect(try unit.admit(.message, &prep, 1, null, .{}));
    try finishIndependent(&unit);
    const binding = unit.completion().admission.saved[0].permit.binding;
    try testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{ref.slice()});
    try unit.queueFailure(std.testing.allocator, .{ .model = .{ .binding = binding, .failure = .{ .uncorrelated = "provider_prepare" }, .disposition = .ordinary, .faults = .{} } });
    try std.testing.expect(try unit.startFailure(false));
    try finishIndependent(&unit);
    try std.testing.expectError(error.SessionDamaged, unit.completion().failure.result);
    try std.testing.expect(!storage.isFenced());
}

pub const HostSchedule = struct {
    pub const admitBash = action_tests.admitTestBash;
    pub const queueBash = action_tests.queueTestBash;

    pub fn damageMessage(storage: *Store, text: []const u8) !void {
        try exec(storage, "UPDATE content SET private=1 WHERE digest=?1", .{testing.Blob{ .bytes = &protocol.contentDigest(text) }});
    }

    pub fn deleteRevisions(storage: *Store, session: []const u8) !void {
        try execWithoutForeignKeys(storage, "DELETE FROM session_revision WHERE session_ref=?1", .{session});
    }

    pub fn expectRequest(storage: *Store, session: []const u8, request: []const u8) !void {
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(storage, "SELECT count(*) FROM model_call WHERE session_ref=?1 AND request_id=?2", .{ session, request }));
    }

    pub fn expectResolution(storage: *Store, session: []const u8, code: []const u8) !void {
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(
            storage,
            "SELECT count(*) FROM model_call WHERE session_ref=?1 AND resolution_code=?2 AND resolved_at IS NOT NULL",
            .{ session, code },
        ));
    }

    pub fn expectAnswer(storage: *Store, operation: u64, text: []const u8) !void {
        const digest = protocol.contentDigest(text);
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(
            storage,
            "SELECT count(*) FROM model_call m JOIN model_output_item i ON i.operation_id=m.operation_id " ++
                "JOIN content c ON c.content_id=i.message_content_id WHERE m.operation_id=?1 AND m.resolution_code='answer' AND m.output_item_count=1 AND c.digest=?2 AND c.byte_length=?3",
            .{ operation, testing.Blob{ .bytes = &digest }, text.len },
        ));
    }

    pub fn open(storage: *Store, tmp: *std.testing.TmpDir) !void {
        if (!try available()) return error.SkipZigTest;
        try testing.openMysql(storage, tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        transition.Delay.watch(store_core.GroupCommit);
    }

    pub fn close(storage: *Store) void {
        _ = transition.Delay.stop();
        storage.close() catch unreachable;
    }
};

const restart_request: LaneUnit.Request = .{ .recover = .{ .actions = .empty(), .models = .empty() } };

fn discoverIndependent(unit: *LaneUnit) !void {
    while (unit.discovering()) {
        try std.testing.expect(try unit.submit(restart_request));
        try finishIndependent(unit);
        try std.testing.expect(!try unit.completion().recovery);
    }
}

fn recoverIndependent(unit: *LaneUnit, retry: bool) !void {
    try std.testing.expect(try unit.submit(restart_request));
    try finishIndependent(unit);
    try std.testing.expectEqual(retry, try unit.completion().recovery);
}

test "store.mysql independent lane restart recovers only its own abandoned work and guards retry time and ordinal" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]bool{ true, false }) |served| try restartWithProvider(served);
}

fn restartWithProvider(served: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const inactive = action_domain.ActiveOperationFilter.empty();
    const count = store_core.compiled_lanes;
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = count });
    const name = engineOf(storage.testingLane()).mysql.state.testing_database;
    var path: [protocol.max_store_bytes]u8 = undefined;
    const selector = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    const actions = try admitSettleLanes(&storage, &tmp, "restart");
    const exhausted = try testing.configureTestSessionHomedOn(&storage, 0, count, "spent");
    try testing.submitTestMessage(&storage, &tmp, "spent", "spent", exhausted.slice(), "first");
    _ = (try storage.admitModelAttempt(.message, .{})).?;
    for (1..@import("../retry_policy.zig").maximum_attempts) |_| _ = (try storage.tryAdmitNextModelRetry(inactive, .{}, null)).?;
    const session = try testing.configureTestSessionHomedOn(&storage, 1, count, "later");
    try testing.submitTestMessage(&storage, &tmp, "later", "later", session.slice(), "second");
    const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{
        .waits_ms = @import("../retry_policy.zig").default_waits_ms,
        .retry_after_ms = 7000,
        .retry_after_deadline_ms = null,
    } }, .{});
    const due = try testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call WHERE operation_id=?1", .{binding.operation_id});
    try storage.close();
    try testing.openMysqlDatabase(&storage, std.testing.io, std.mem.sliceTo(&name, 0), selector, .{ .lanes = count, .served = if (served) protocol.servedBuiltIns(.endpoint) else .{} });
    defer storage.close() catch unreachable;
    var wake = try Wake.init();
    defer wake.deinit();
    {
        var home: LaneUnit = .{ .lane = &storage.lanes()[1] };
        home.attach(wake.sender());
        defer detachIndependent(&home);
        try std.testing.expect(try home.lane.beginAdmission(1));
        home.lane.selectSession(actions.actions[1].session);
        home.lane.endAdmission();
        try discoverIndependent(&home);
        try std.testing.expect(!try home.submit(restart_request));
        home.lane.releaseSession(actions.actions[1].session);
        detachIndependent(&home);
        home.attach(wake.sender());
        try discoverIndependent(&home);
        try recoverIndependent(&home, false);
        try std.testing.expect(!try home.submit(restart_request));
        try std.testing.expect(try home.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(0, false) } }));
        try finishIndependent(&home);
        try home.completion().survey;
        const host_drain = @import("../host_drain.zig");
        const start = due - 2000;
        var watch: host_drain.Watch = .{};
        for ([_]u64{ 0, host_drain.settle_ns }) |elapsed| {
            const now = start + elapsed / std.time.ns_per_ms;
            var deadline: @import("../execution_turn.zig").HomeDeadline = .{ .observed = now };
            deadline.consider(&home, null);
            const decision = watch.observe(.{ .now_ns = elapsed, .until_ns = 5 * host_drain.settle_ns, .idle = true, .running = 0, .retry = deadline.wait(now).outlook });
            if (!served and elapsed == host_drain.settle_ns) {
                try std.testing.expectEqual(host_drain.Decision{ .stop = .finished }, decision);
            } else try std.testing.expect(decision == .wait_at_most_ns);
        }
        var clock: LaneUnit.Crossings = .{};
        const before = storage.commitGeneration();
        try std.testing.expect(try home.publishDue(&clock, due - 1));
        try finishIndependent(&home);
        try home.completion().survey;
        try std.testing.expectEqual(before, storage.commitGeneration());
        try std.testing.expectEqual(due, clock.next);
        try std.testing.expect(!try home.publishDue(&clock, due - 1));
        try std.testing.expect(try home.publishDue(&clock, due));
        try finishIndependent(&home);
        try home.completion().survey;
        try std.testing.expectEqual(before + 1, storage.commitGeneration());
        {
            const changes = storage.lockChanges();
            defer storage.unlockChanges();
            var visits = changes.walk(before).entries;
            try std.testing.expectEqualDeep(binding.session, visits.next().?.session);
            try std.testing.expect(visits.next() == null);
        }
        if (!home.lane.currentForTesting()) try surveyIndependent(&home);
        try std.testing.expect(!try home.publishDue(&clock, due));
        const request: LaneUnit.Request = .{ .retry = .{ .now_ms = due, .reach = .scheduled_and_running, .active = inactive, .faults = .{} } };
        if (!served) return std.testing.expect(!try home.submit(request));
        storage.changePauses(.{ .pause = .{ .name = "codex", .until_ms = @intCast(due) } });
        try std.testing.expect(!try home.submit(request));
        storage.changePauses(.{ .release = @intCast(due) });
        try std.testing.expect(!try home.submit(.{ .retry = .{ .now_ms = due - 1, .reach = .scheduled_and_running, .active = inactive, .faults = .{} } }));
        transition.Delay.watch(store_core.GroupCommit);
        defer _ = transition.Delay.stop();
        try std.testing.expect(try home.submit(request));
        var replacement = binding;
        replacement.attempt_ordinal += 1;
        while (home.phase == .running) try std.testing.expect(!home.advance());
        try std.testing.expect(home.phase == .closing and !home.lane.authorized(replacement));
        try finishIndependent(&home);
        const result = home.completion().admission;
        try std.testing.expectEqual(1, try result.result);
        const claimed = result.saved[0].permit.binding;
        try std.testing.expectEqualDeep(replacement, claimed);
        try std.testing.expect(home.lane.authorized(claimed));
        if (!home.lane.currentForTesting()) try surveyIndependent(&home);
        try std.testing.expect(!try home.submit(request));
    }
    {
        var other: LaneUnit = .{ .lane = &storage.lanes()[0] };
        other.attach(wake.sender());
        defer detachIndependent(&other);
        const state = engineOf(other.lane).mysql.state;
        const initial = state.testing_shape.reconnects;
        state.testing_drop = .next_pass;
        try discoverIndependent(&other);
        state.testing_drop = .before_commit;
        try recoverIndependent(&other, false);
        state.testing_drop = .after_commit;
        try recoverIndependent(&other, true);
        try std.testing.expectEqual(initial + 3, state.testing_shape.reconnects);
        try std.testing.expect(!try other.submit(restart_request));
    }
    try std.testing.expectEqual(2, try testing.queryU64(&storage, "SELECT attempt_ordinal FROM model_call WHERE operation_id=?1", .{binding.operation_id}));
}

test "store.mysql independent lane restart keeps its FIFO place through a claimed command and continuously refilled inspections" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const commands = @import("domain/command.zig");
    const reads = @import("domain/reads.zig");
    const inactive = action_domain.ActiveOperationFilter.empty();
    const count = store_core.compiled_lanes;
    for (std.enums.values(enum { action, exhausted, retry })) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = count });
        const name = engineOf(storage.testingLane()).mysql.state.testing_database;
        var path: [protocol.max_store_bytes]u8 = undefined;
        const selector = path[0..try tmp.dir.realPath(std.testing.io, &path)];
        const owner = try testing.configureTestSessionHomedOn(&storage, 0, count, "key-owner");
        const session = try testing.configureTestSessionHomedOn(&storage, 1, count, "recover");
        var abandoned: store_core.AttemptBinding = undefined;
        if (kind == .action) {
            _ = try action_tests.admitTestBash(&storage, &tmp, session.slice(), "abandoned");
        } else {
            try testing.submitTestMessage(&storage, &tmp, "recover", "interrupted", session.slice(), "first");
            abandoned = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            if (kind == .exhausted) {
                for (1..@import("../retry_policy.zig").maximum_attempts) |_| _ = (try storage.tryAdmitNextModelRetry(inactive, .{}, null)).?;
            } else {
                const sibling = try testing.configureTestSessionHomedOn(&storage, 1, count, "sibling");
                try testing.submitTestMessage(&storage, &tmp, "sibling", "another", sibling.slice(), "second");
                _ = (try storage.admitModelAttempt(.message, .{})).?;
            }
        }
        const fresh = try testing.configureTestSessionHomedOn(&storage, 1, count, "fresh");
        try testing.submitTestMessage(&storage, &tmp, "fresh", "fresh-input", fresh.slice(), "unrelated");
        try storage.close();
        try testing.openMysqlDatabase(&storage, std.testing.io, std.mem.sliceTo(&name, 0), selector, .{ .lanes = count });
        defer storage.close() catch unreachable;
        var wake = try Wake.init();
        defer wake.deinit();
        const units = try std.testing.allocator.alloc(LaneUnit, 2);
        defer std.testing.allocator.free(units);
        var requests: [2]@import("../command_input.zig").SessionStopCommand = @splat(.{});
        var stops: [2]store_core.Mutation(commands.StopSession) = undefined;
        var scratch: [2]commands.CancellationBatch = undefined;
        for (units, [_][]const u8{ owner.slice(), session.slice() }, &requests, &stops, &scratch) |*unit, chat, *request, *stop, *batch| {
            unit.* = .{ .lane = storage.bindToRef(chat) };
            unit.attach(wake.sender());
            try request.key.set("ordered-stop");
            try request.session.set(chat);
            stop.* = .{ .input = .ofStop(request, batch), .faults = .{} };
            try std.testing.expect(try unit.lane.enqueue(&stop.loan, chat, .fixture));
        }
        defer for (units) |*unit| detachIndependent(unit);
        const home = &units[1];
        try std.testing.expect(units[0].receive(false));
        defer if (!units[0].idle()) finishIndependent(&units[0]) catch unreachable;
        try std.testing.expect(!home.receive(false));
        var out: reads.SessionObservation = undefined;
        var inspection: reads.Inspection = .{ .session = session.slice(), .out = &out };
        var queue: [4]store_core.LaneRead = undefined;
        for (&queue) |*read| {
            read.* = .{ .query = .{ .inspect = &inspection } };
            try std.testing.expect(try home.lane.enqueue(&read.loan, session.slice(), .fixture));
        }
        try discoverIndependent(home);
        try surveyIndependent(home);
        const scan: LaneUnit.Request = if (kind == .retry) .{ .retry = .{ .now_ms = 0, .reach = .scheduled_and_running, .active = inactive, .faults = .{} } } else restart_request;
        if (kind == .retry) {
            try std.testing.expect(try home.submit(scan));
            try finishIndependent(home);
            const other = home.completion().admission;
            try std.testing.expectEqual(1, try other.result);
            try std.testing.expect(other.saved[0].permit.binding.operation_id != abandoned.operation_id);
        } else {
            try std.testing.expect(!try home.submit(scan));
            try std.testing.expect(!home.receive(false));
            var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
            defer prep.deinit();
            try std.testing.expect(try home.admit(.message, &prep, 1, null, .{}));
            try finishIndependent(home);
            const unrelated = home.completion().admission;
            try std.testing.expectEqual(1, try unrelated.result);
            try std.testing.expectEqualStrings(fresh.slice(), &unrelated.saved[0].permit.binding.session);
        }
        try finishIndependent(&units[0]);
        try stops[0].loan.result;
        try driveClient(home, &stops[1].loan);
        try std.testing.expect(stops[1].reply == .conflict);
        if (kind == .retry) {
            try requests[1].key.set("stop-before-retry");
            stops[1] = .{ .input = .ofStop(&requests[1], &scratch[1]), .faults = .{} };
            try std.testing.expect(try home.lane.enqueue(&stops[1].loan, session.slice(), .fixture));
            for (&queue) |*read| try driveClient(home, &read.loan);
            try driveClient(home, &stops[1].loan);
            try std.testing.expect(stops[1].reply == .accepted);
            continue;
        }
        for (&queue) |*read| {
            if (!home.lane.currentForTesting()) try surveyIndependent(home);
            try std.testing.expect(!try home.submit(scan));
            try driveClient(home, &read.loan);
            try std.testing.expect(out.found);
            read.* = .{ .query = .{ .inspect = &inspection } };
            try std.testing.expect(try home.lane.enqueue(&read.loan, session.slice(), .fixture));
        }
        for (&queue) |*read| try driveClient(home, &read.loan);
        try requests[1].key.set("stop-behind-recovery");
        stops[1] = .{ .input = .ofStop(&requests[1], &scratch[1]), .faults = .{} };
        try std.testing.expect(try home.lane.enqueue(&stops[1].loan, session.slice(), .fixture));
        try std.testing.expect(!home.receive(false));
        try recoverIndependent(home, kind == .exhausted);
        try std.testing.expect(!try home.submit(scan));
        try driveClient(home, &stops[1].loan);
    }
}

test "store.mysql independent lane lost retry proof grants only the saved attempt under the same epoch" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    for ([_]Drop{ .before_commit, .after_commit }) |drop| {
        for ([_]bool{ false, true }) |changed_epoch| try proveRetryLaunch(drop, changed_epoch);
    }
}

fn proveRetryLaunch(drop: Drop, changed_epoch: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch {};
    const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "lost-retry");
    try testing.submitTestMessage(&storage, &tmp, "lost-retry", "interrupted", session.slice(), "first");
    const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    var wake = try Wake.init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = &storage.lanes()[1] };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    try surveyIndependent(&unit);
    const state = engineOf(unit.lane).mysql.state;
    state.testing_drop = drop;
    try std.testing.expect(try unit.submit(.{ .retry = .{ .now_ms = 0, .reach = .scheduled_and_running, .active = .empty(), .faults = .{} } }));
    while (unit.phase == .running) {
        try std.testing.expect(!unit.advance());
        unit.awaitForTesting();
    }
    try std.testing.expect(unit.phase == .closing);
    try std.testing.expect(unit.lane.pendingLaunch(session.slice()) == null);
    if (changed_epoch) state.epoch += 1;
    while (!unit.advance()) unit.awaitForTesting();
    try std.testing.expectEqual(changed_epoch, unit.lost());
    try std.testing.expectEqual(changed_epoch, storage.isFenced());
    const result = unit.completion().admission;
    const saved = !changed_epoch and drop == .after_commit;
    if (changed_epoch) {
        try std.testing.expectError(error.StoreFenced, result.result);
    } else {
        try std.testing.expectEqual(@as(usize, @intFromBool(saved)), try result.result);
        const ordinal = try testing.queryU64(&storage, "SELECT attempt_ordinal FROM model_call WHERE operation_id=?1", .{binding.operation_id});
        try std.testing.expectEqual(binding.attempt_ordinal + @as(u64, @intFromBool(saved)), ordinal);
    }
    try std.testing.expectEqual(@as(usize, @intFromBool(saved)), result.saved.len);
    try std.testing.expectEqual(saved, unit.lane.reserved(binding.session));
    if (saved) {
        const claimed = result.saved[0].permit.binding;
        try std.testing.expectEqual(binding.operation_id, claimed.operation_id);
        try std.testing.expectEqual(binding.attempt_ordinal + 1, claimed.attempt_ordinal);
        try std.testing.expect(unit.lane.authorized(claimed));
    } else try std.testing.expect(unit.lane.pendingLaunch(session.slice()) == null);
    if (!changed_epoch and drop == .before_commit) {
        try surveyIndependent(&unit);
        try std.testing.expect(try unit.submit(.{ .retry = .{ .now_ms = 0, .reach = .scheduled_and_running, .active = .empty(), .faults = .{} } }));
        try finishIndependent(&unit);
        const retry = unit.completion().admission;
        try std.testing.expectEqual(1, try retry.result);
        try std.testing.expectEqual(binding.attempt_ordinal + 1, retry.saved[0].permit.binding.attempt_ordinal);
    }
}

test "store.mysql independent lane reselects after compound pressure and a stale tool offer" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const session = try testing.configureTestSessionHomedOn(&storage, 1, store_core.compiled_lanes, "compound");
    var patch: @import("../wire_request.zig").ConfigureCommand = .{};
    try patch.key.set("compound-policy");
    try patch.session.set(session.slice());
    patch.configuration.compaction_trigger.state = .value;
    try patch.configuration.compaction_trigger.value.set("1000");
    patch.configuration.output_reservation.state = .value;
    try patch.configuration.output_reservation.value.set("0");
    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
    try testing.submitTestMessage(&storage, &tmp, "first", "first", session.slice(), "first");
    const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    const text: [39]u8 = @splat('t');
    try testing.submitTestMessageParts(&storage, &tmp, "compound-input", session.slice(), &.{
        .{ .bytes = &text },
        .{ .bytes = @embedFile("../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
    });
    try @import("tests.zig").settleCallsForTestingWithFaults(&storage, &tmp, first, "answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
    var wake = try Wake.init();
    defer wake.deinit();
    var prep: @import("domain/model_admission.zig").AdmissionPreparation = .{};
    defer prep.deinit();
    var home: LaneUnit = .{ .lane = &storage.lanes()[1] };
    home.attach(wake.sender());
    defer detachIndependent(&home);
    var previous: ?u64 = null;
    var reweighed = false;
    var froze = false;
    for (0..64) |_| {
        if (!home.lane.currentForTesting()) try surveyIndependent(&home);
        const work = prep.next();
        if (try home.submit(.{ .prepare = &prep })) {
            if (previous) |revision| if (work == .pressure) {
                try std.testing.expect(prep.revision > revision);
                reweighed = true;
            };
            froze = froze or work == .freeze;
            try finishIndependent(&home);
            try home.completion().preparation;
            if (previous == null and prep.pendingReady()) {
                previous = prep.revision;
                try patch.key.set("compound-revised");
                try patch.configuration.output_reservation.value.set("1");
                var reply: @import("../command_reply.zig").ConfigureReply = undefined;
                var change: store_core.Mutation(@import("domain/command.zig").Configure) = .{ .input = .{
                    .io = std.testing.io,
                    .served = storage.servedSet(),
                    .tools = storage.hostTools(),
                    .command = &patch,
                    .preset = null,
                    .initial_skills = null,
                    .reload_capture = null,
                    .allocator = std.testing.allocator,
                    .committed = null,
                    .reply = &reply,
                    .receipt = null,
                }, .faults = .{} };
                try std.testing.expect(try home.lane.enqueue(&change.loan, session.slice(), .fixture));
                try driveClient(&home, &change.loan);
                try std.testing.expect(reply == .accepted);
                try exec(&storage, "UPDATE session_state SET offer_key=NULL", .{});
            }
            continue;
        }
        try std.testing.expect(try home.admit(.message, &prep, 1, null, .{}));
        try finishIndependent(&home);
        const answer = home.completion().admission;
        if (try answer.result == 0) continue;
        try std.testing.expectEqualSlices(u8, session.slice(), &answer.saved[0].session);
        try std.testing.expect(reweighed and froze);
        return;
    }
    return error.NoProgress;
}

fn sendOfferClaim(unit: *LaneUnit) !void {
    const task = &unit.work.freeze.run;
    while (task.waiting != .round or task.waiting.round != .claim) {
        try std.testing.expect(!unit.advance());
        if (task.waiting == .round and task.waiting.round == .claim) break;
        unit.awaitForTesting();
    }
}

test "store.mysql independent lanes freeze the same unseen offer while the first COMMIT is withheld" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const tools = @import("../tools.zig");
    const records = comptime testing.hostToolRecordsWith(&.{
        .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" },
        .{ .name = "write_page", .owner = .mcp, .server = "docs", .description = "Write a page.", .input_schema = "{\"type\":\"object\"}" },
    });
    var digests: [records.len][32]u8 = undefined;
    for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
    const offered: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const count = store_core.compiled_lanes;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = count, .host_tool_set = &offered });
    defer storage.close() catch unreachable;
    for ([_][]const u8{ "left", "right" }, 0..) |key, index| {
        const session = try testing.configureTestSessionHomedOn(&storage, @intCast(index), count, key);
        var patch: @import("../wire_request.zig").ConfigureCommand = .{};
        try patch.key.set(key);
        try patch.session.set(session.slice());
        patch.configuration.tools = try .of(&.{ "fetch_page", "write_page" });
        try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
        try testing.submitTestMessage(&storage, &tmp, key, if (index == 0) "send-left" else "send-right", session.slice(), "hello");
    }
    const fixtures = @import("tests.zig");
    var kept: [fixtures.membership_records.len][32]u8 = undefined;
    const reduced = fixtures.membershipToolSet(&kept);
    try @import("opening.zig").saveHostToolSet(&storage, &reduced);
    const before = try queryU64(&storage, "SELECT count(*) FROM tool_set", .{});
    var wake = try Wake.init();
    defer wake.deinit();
    var units: [2]LaneUnit = undefined;
    var preparations: [2]@import("domain/model_admission.zig").AdmissionPreparation = .{ .{}, .{} };
    var attached: usize = 0;
    defer for (units[0..attached], preparations[0..attached]) |*unit, *prep| {
        if (!unit.idle()) finishIndependent(unit) catch {};
        detachIndependent(unit);
        prep.deinit();
    };
    transition.Delay.watch(store_core.GroupCommit);
    defer _ = transition.Delay.stop();
    for (&units, &preparations, 0..) |*unit, *prep, index| {
        unit.* = .{ .lane = &storage.lanes()[index] };
        unit.attach(wake.sender());
        attached += 1;
        try surveyIndependent(unit);
        try std.testing.expect(try unit.admit(.message, prep, 1, null, .{}));
        try finishIndependent(unit);
        try std.testing.expectEqual(0, try unit.completion().admission.result);
        try std.testing.expect(prep.next() == .freeze);
        try std.testing.expect(try unit.submit(.{ .prepare = prep }));
        try sendOfferClaim(unit);
        if (index == 0) while (!unit.ready()) unit.awaitForTesting();
    }
    try std.testing.expect(!units[1].ready());
    try std.testing.expectEqual(before, try queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
    for (&units) |*unit| {
        try finishIndependent(unit);
        try unit.completion().preparation;
    }
    const winner = preparations[0].offer.?.set;
    try std.testing.expectEqual(winner, preparations[1].offer.?.set);
    try std.testing.expectEqual(before + 1, try queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
    for (&units, &preparations) |*unit, *prep| {
        if (!unit.lane.currentForTesting()) try surveyIndependent(unit);
        try std.testing.expect(try unit.admit(.message, prep, 1, null, .{}));
        try finishIndependent(unit);
        const answer = unit.completion().admission;
        try std.testing.expectEqual(1, try answer.result);
        const operation = answer.saved[0].permit.binding.operation_id;
        try std.testing.expectEqual(winner, try queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{operation}));
    }
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql independent reclaim holds the veto across two losses and leaves a parked sibling intact" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |both| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const pair = try admitSettleLanes(&storage, &tmp, "recover");
        var wake = try Wake.init();
        defer wake.deinit();
        var a: LaneUnit = .{ .lane = &storage.lanes()[0] };
        var b: LaneUnit = .{ .lane = &storage.lanes()[1] };
        a.attach(wake.sender());
        defer detachIndependent(&a);
        b.attach(wake.sender());
        defer detachIndependent(&b);
        const left = engineOf(a.lane).mysql.state;
        const right = engineOf(b.lane).mysql.state;
        const right_id = right.connection_id;
        left.testing_drop = .before_commit;
        if (both) right.testing_drop = .after_commit;
        try b.settleAction(settleLaneItem(pair.actions[1], "right"), false);
        try a.settleAction(settleLaneItem(pair.actions[0], "left"), false);
        try holdLoss(&a);
        try std.testing.expect(storage.redoPending());
        try finishIndependent(&b);
        try std.testing.expectEqual(both, right_id != right.connection_id);
        try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(b.retained.ticket.?));
        try std.testing.expect(storage.redoPending());
        if (!both) left.testing_drop = .before_commit;
        try recoverLoss(&a);
        try std.testing.expectEqual(@as(u64, if (both) 1 else 2), left.testing_shape.reconnects);
        try std.testing.expect(!storage.redoPending() and !storage.isFenced());
        try action_tests.expectResolution(&storage, pair.actions[0].action_id, "succeeded", "left");
        try action_tests.expectResolution(&storage, pair.actions[1].action_id, "succeeded", "right");
    }
}

test "store.mysql independent shutdown during repeated read loss returns active and waiting loans once" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    const Calls = struct {
        fn notify(context: *anyopaque) void {
            const n: *usize = @ptrCast(@alignCast(context));
            n.* += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    var wake = try Wake.init();
    defer wake.deinit();
    const key = "interrupted-read";
    var unit: LaneUnit = .{ .lane = storage.bindRoot(key) };
    unit.attach(wake.sender());
    defer detachIndependent(&unit);
    var reads: [2]store_core.LaneRead = @splat(.{ .query = .{ .exists = .{ .key = key } } });
    var calls = [_]usize{ 0, 0 };
    for (&reads, &calls) |*read, *count| {
        read.loan.wake = .{ .context = count, .notify = Calls.notify };
        try std.testing.expect(try unit.lane.enqueue(&read.loan, "", .fixture));
    }
    const state = engineOf(unit.lane).mysql.state;
    const initial = state.testing_shape.reconnects;
    state.testing_drop = .next_pass;
    try std.testing.expect(unit.receive(false));
    while (state.testing_shape.reconnects == initial or unit.phase == .reclaiming) {
        try std.testing.expect(!unit.advance());
        unit.awaitForTesting();
    }
    state.testing_drop = .next_pass;
    unit.stop();
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, &calls);
    while (!unit.advance()) unit.awaitForTesting();
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &calls);
    try std.testing.expectError(error.StoreFenced, reads[0].loan.result);
    try std.testing.expectError(error.MultiLaneDispatchUnavailable, reads[1].loan.result);
    try std.testing.expectEqual(initial + 1, state.testing_shape.reconnects);
    try std.testing.expect(!storage.redoPending() and !storage.isFenced());
}

fn queueRecoveryTool(storage: *Store, tmp: *std.testing.TmpDir, home: u8, comptime name: []const u8) !void {
    const session = try testing.configureTestSessionHomedOn(storage, home, store_core.compiled_lanes, name);
    var configure: @import("../wire_request.zig").ConfigureCommand = .{};
    try configure.key.set(name ++ "-tools");
    try configure.session.set(session.slice());
    configure.configuration.tools = try .of(&.{name});
    try std.testing.expect(try storage.configure(&configure, .{}) == .accepted);
    try testing.submitTestMessage(storage, tmp, name, name ++ "-message", session.slice(), "work");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try @import("tests.zig").settleCallsForTesting(storage, tmp, model, name ++ "-output", &.{.{
        .item_id = name ++ "-item",
        .name = name,
        .encoded_call_id = name ++ "-call",
        .decoded_call_id = name ++ "-call",
        .encoded_arguments = "{}",
        .decoded_arguments = "{}",
    }});
}

fn holdLoss(unit: *LaneUnit) !void {
    engineOf(unit.lane).mysql.state.testing_hold_recovery = true;
    while (unit.phase != .reclaiming) {
        try std.testing.expect(!unit.advance());
        if (unit.phase != .reclaiming) unit.awaitForTesting();
    }
}

fn recoverLoss(unit: *LaneUnit) !void {
    engineOf(unit.lane).mysql.state.testing_hold_recovery = false;
    try finishIndependent(unit);
}

test "store.mysql independent core and MCP writes prove or replay while the sibling commits and shared task discovery survives loss" {
    if (store_core.compiled_lanes < 2 or !try available()) return error.SkipZigTest;
    for ([_]Drop{ .before_commit, .after_commit }) |drop| {
        for ([_]bool{ false, true }) |lose_mcp| try recoverToolWrites(drop, lose_mcp);
    }
}

fn recoverToolWrites(drop: Drop, lose_mcp: bool) !void {
    const fixtures = @import("tests.zig");
    var digests: [fixtures.membership_records.len][32]u8 = undefined;
    const tools = fixtures.membershipToolSet(&digests);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes, .host_tool_set = &tools });
    defer storage.close() catch unreachable;
    try queueRecoveryTool(&storage, &tmp, 1, "fetch_page");
    const selected = (try storage.nextAction(.mcp, .fromFree(1, true))).?;
    const remote = (try storage.admitActionAttempt(selected, 600_000, .{})).?.permit.binding;
    try queueRecoveryTool(&storage, &tmp, 0, "find_tools");
    const local = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding;
    var wake = try Wake.init();
    defer wake.deinit();
    var core: LaneUnit = .{ .lane = &storage.lanes()[0] };
    var mcp: LaneUnit = .{ .lane = &storage.lanes()[1] };
    core.attach(wake.sender());
    defer detachIndependent(&core);
    mcp.attach(wake.sender());
    defer detachIndependent(&mcp);
    const lost = if (lose_mcp) &mcp else &core;
    const sibling = if (lose_mcp) &core else &mcp;
    const before = storage.commitGeneration();
    engineOf(lost.lane).mysql.state.testing_drop = drop;
    _ = try core.submit(.{ .core_write = .{ .faults = .{}, .input = .{ .resolve_core = .{
        .binding = local,
        .code = .succeeded,
        .result = "Found",
    } } } });
    _ = try mcp.submit(.{ .mcp_hand = .{ .faults = .{}, .input = .{
        .binding = remote,
        .handle = .{ .server = "docs", .task_id = "page-42", .ttl_ms = 60000, .poll_interval_ms = 500 },
    } } });
    try holdLoss(lost);
    const ticket = lost.retained.ticket.?;
    try finishIndependent(sibling);
    try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketState(sibling.retained.ticket.?));
    try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketState(ticket));
    try recoverLoss(lost);
    try core.completion().core_done;
    try mcp.completion().mcp_hand;
    try std.testing.expectEqual(if (drop == .before_commit) store_core.TicketState.redone else .durable, storage.ticketState(ticket));
    try std.testing.expectEqual(before + 2, storage.commitGeneration());
    try action_tests.expectResolution(&storage, local.action_id, "succeeded", "Found");

    const action_task = @import("domain/action_task.zig");
    var page: [2]action_task.Open = undefined;
    var decoded: action_task.open_tasks.Row = undefined;
    engineOf(core.lane).mysql.state.testing_drop = .next_pass;
    _ = try core.submit(.{ .mcp_tasks = .{ .after = 0, .out = &page, .decoded = &decoded } });
    try holdLoss(&core);
    try surveyIndependent(&mcp);
    try recoverLoss(&core);
    try std.testing.expectEqual(1, try core.completion().mcp_tasks);
    try std.testing.expectEqualDeep(remote, page[0].binding);
    try std.testing.expectEqualStrings("docs", page[0].server.slice());
    try std.testing.expectEqualStrings("page-42", page[0].task_id.slice());
    try std.testing.expectEqual(@as(?u64, 60000), page[0].ttl_ms);
    try std.testing.expectEqual(@as(?u64, 500), page[0].poll_interval_ms);
    try std.testing.expect(!storage.redoPending() and !storage.isFenced());
}

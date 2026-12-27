const std = @import("std");
const wire_version = @import("../wire_version.zig").wire_version;
const rsql = @import("rsql.zig");
const schema = @import("schema.zig");
const validStoreId = @import("../store_id.zig").valid;
const sqlite = @import("sqlite.zig");
const store_testing = @import("testing.zig");
const mysql_connection = @import("wire/mysql_connection.zig");
const mysql = mysql_connection.mysql;

const database_sql = "{[database]s}";
const oracle_database_sql = "{[oracle]s}";

const DatabaseNames = struct {
    database: []const u8 = "rui_dialect_check",
    oracle: []const u8 = "rui_dialect_check_oracle",
    migrated: []const u8 = "rui_migration_migrated",
    fresh: []const u8 = "rui_migration_fresh",
    offer: []const u8 = "rui_offer_migration",
    effort: []const u8 = "rui_effort_migration",
    effort_base: []const u8 = "rui_effort_base",
    projection: []const u8 = "rui_obligation_projection_parity",
    history: []const u8 = "rh",
    history_fresh: []const u8 = "rh_fresh",
    history_template: []const u8 = "rht",
};

var names: DatabaseNames = .{};
var name_buffers: [@typeInfo(DatabaseNames).@"struct".field_names.len][64]u8 = undefined;

fn qualifiedDatabase(buffer: []u8, base: []const u8, namespace: ?[]const u8) ![]const u8 {
    const suffix = namespace orelse return base;
    if (suffix.len == 0 or suffix.len > 31) return error.InvalidMysqlTestNamespace;
    for (suffix) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidMysqlTestNamespace;
    return std.fmt.bufPrint(buffer, "{s}_{s}", .{ base, suffix });
}

fn configureNames(namespace: ?[]const u8) !void {
    const defaults: DatabaseNames = .{};
    inline for (@typeInfo(DatabaseNames).@"struct".field_names, 0..) |field, i| {
        @field(names, field) = try qualifiedDatabase(&name_buffers[i], @field(defaults, field), namespace);
    }
}

fn conformanceUser(buffer: []u8, namespace: ?[]const u8) ![]const u8 {
    const suffix = namespace orelse return "rui_conformance";
    return std.fmt.bufPrint(buffer, "rui_conformance_{x:0>16}", .{std.hash.Wyhash.hash(0, suffix)});
}

test "MySQL conformance account namespace preserves defaults and separates concurrent processes" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("rui_conformance", try conformanceUser(&buffer, null));
    const namespaces = [_][]const u8{ "n123", "s123_0", "s123_1", "s124_0", "u123" };
    var users: [namespaces.len][32]u8 = undefined;
    for (namespaces, 0..) |namespace, i| {
        const user = try conformanceUser(&users[i], namespace);
        try std.testing.expectEqual(@as(usize, 32), user.len);
        try std.testing.expect(std.mem.startsWith(u8, user, "rui_conformance_"));
        try std.testing.expectEqualStrings(user, try conformanceUser(&buffer, namespace));
        for (users[0..i]) |previous| try std.testing.expect(!std.mem.eql(u8, user, &previous));
    }
}

fn SqlNames(comptime text: []const u8) type {
    comptime {
        @setEvalBranchQuota(10000 + text.len * 100);
        var fields: []const []const u8 = &.{};
        for (@typeInfo(DatabaseNames).@"struct".field_names) |field| {
            if (std.mem.indexOf(u8, text, "{[" ++ field ++ "]s}") != null) fields = fields ++ .{field};
        }
        const types: [fields.len]type = @splat([]const u8);
        return @Struct(.auto, null, fields, &types, &@splat(.{}));
    }
}

fn sqlNames(comptime text: []const u8, values: DatabaseNames) SqlNames(text) {
    var args: SqlNames(text) = undefined;
    inline for (@typeInfo(SqlNames(text)).@"struct".field_names) |field| {
        @field(args, field) = @field(values, field);
    }
    return args;
}

fn setupNamed(comptime text: []const u8) !void {
    const sql = try std.fmt.allocPrint(std.testing.allocator, text, sqlNames(text, names));
    defer std.testing.allocator.free(sql);
    try setup(sql);
}

fn restoreNamed(comptime text: []const u8) void {
    const sql = std.fmt.allocPrint(std.testing.allocator, text, sqlNames(text, names)) catch |err|
        return finishRestoration(err, text, RestoreLog{});
    defer std.testing.allocator.free(sql);
    restore(sql);
}

fn ddlNamed(name: []const u8, comptime text: []const u8) !void {
    const sql = try std.fmt.allocPrint(std.testing.allocator, text, sqlNames(text, names));
    defer std.testing.allocator.free(sql);
    try ddl(name, sql);
}

fn writeResultNamed(comptime text: []const u8, out: *std.Io.Writer) !void {
    const sql = try std.fmt.allocPrint(std.testing.allocator, text, sqlNames(text, names));
    defer std.testing.allocator.free(sql);
    try writeResult(sql, out);
}

test "the history Store's database name keeps the longest namespace under the 40-byte testing database name" {
    var buffer: [64]u8 = undefined;
    const name = try qualifiedDatabase(&buffer, (DatabaseNames{}).history, "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn");
    try std.testing.expect(name.len < 40);
    const template = try qualifiedDatabase(&buffer, (DatabaseNames{}).history_template, "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn");
    try std.testing.expect(template.len + "_99b".len < 40);
}

test "MySQL test schema namespace preserves defaults and separates concurrent processes" {
    const defaults: DatabaseNames = .{};
    inline for (@typeInfo(DatabaseNames).@"struct".field_names) |field| {
        const base = @field(defaults, field);
        var native: [64]u8 = undefined;
        var shard0: [64]u8 = undefined;
        var shard1: [64]u8 = undefined;
        try std.testing.expectEqualStrings(base, try qualifiedDatabase(&native, base, null));
        const n = try qualifiedDatabase(&native, base, "n123");
        const s0 = try qualifiedDatabase(&shard0, base, "s123_0");
        const s1 = try qualifiedDatabase(&shard1, base, "s123_1");
        try std.testing.expect(!std.mem.eql(u8, n, s0));
        try std.testing.expect(!std.mem.eql(u8, n, s1));
        try std.testing.expect(!std.mem.eql(u8, s0, s1));
        try std.testing.expectEqualStrings(base, s0[0..base.len]);
        try std.testing.expectEqualStrings("_s123_0", s0[base.len..]);
        const maximum = try qualifiedDatabase(&shard0, base, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
        try std.testing.expect(maximum.len <= 64);
        if (comptime std.mem.eql(u8, field, "migrated")) try std.testing.expect(maximum.len + "_oracle".len <= 64);
    }
    const sql = try std.fmt.allocPrint(std.testing.allocator, "USE " ++ database_sql ++ ";SELECT * FROM " ++ oracle_database_sql ++ ".touched_oracle", sqlNames("USE " ++ database_sql ++ ";SELECT * FROM " ++ oracle_database_sql ++ ".touched_oracle", .{ .database = "rui_dialect_check_s123_0", .oracle = "rui_dialect_check_oracle_s123_0" }));
    defer std.testing.allocator.free(sql);
    try std.testing.expectEqualStrings("USE rui_dialect_check_s123_0;SELECT * FROM rui_dialect_check_oracle_s123_0.touched_oracle", sql);
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "", "bad-name", "bad.name", "bad'name", "a/b", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }) |invalid| {
        try std.testing.expectError(error.InvalidMysqlTestNamespace, qualifiedDatabase(&buffer, "rui_fixture", invalid));
    }
}

const State = enum { unopened, absent, open, broken };

pub const touch_oracle_definition = "(session_ref VARCHAR(6)) ENGINE=MEMORY";

var mutex: std.Io.Mutex = .init;
var state: State = .unopened;
var driver: mysql_connection.Connection = undefined;
var ddl_refusals: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
var socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
var password_buffer: [mysql.max_password_bytes]u8 = undefined;
var conformance_user_buffer: [32]u8 = undefined;
var record_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
var record_path: ?[]const u8 = null;
var done: struct {
    ddl: u32 = 0,
    ddl_refused: u32 = 0,
    prepares: u32 = 0,
    prepare_refused: u32 = 0,
    probes: u32 = 0,
    migrations: u32 = 0,
    conformance: u32 = 0,

    pub fn format(counts: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("ddl={d} ddl_refused={d} prepares={d} prepare_refused={d} probes={d} migrations={d} conformance={d}\n", .{
            counts.ddl, counts.ddl_refused, counts.prepares, counts.prepare_refused, counts.probes, counts.migrations, counts.conformance,
        });
    }
} = .{};

pub const Config = struct { socket: []const u8, password: []const u8, record: ?[]const u8, conformance_user: []const u8 };

fn configured() !?Config {
    var environ = try std.testing.environ.createMap(std.heap.page_allocator);
    defer environ.deinit();
    const socket = environ.get("RUI_TEST_MYSQL_SOCKET");
    const password = environ.get("RUI_TEST_MYSQL_ROOT_PASSWORD");
    if (socket == null and password == null and !(try store_testing.requiredEngines()).contains(.mysql)) return null;
    if (socket == null or password == null) return error.MysqlRequired;
    if (socket.?.len > socket_buffer.len or password.?.len > password_buffer.len) return error.MysqlConfigTooLong;
    @memcpy(socket_buffer[0..socket.?.len], socket.?);
    @memcpy(password_buffer[0..password.?.len], password.?);
    const namespace = environ.get("RUI_UNIT_MYSQL_NAMESPACE");
    try configureNames(namespace);
    const conformance_user = try conformanceUser(&conformance_user_buffer, namespace);
    const record = environ.get("RUI_TEST_MYSQL_RECORD");
    if (record) |path| {
        if (path.len > record_buffer.len) return error.MysqlConfigTooLong;
        @memcpy(record_buffer[0..path.len], path);
    }
    return .{
        .socket = socket_buffer[0..socket.?.len],
        .password = password_buffer[0..password.?.len],
        .record = if (record) |path| record_buffer[0..path.len] else null,
        .conformance_user = conformance_user,
    };
}

pub fn rootConfig() !?Config {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return configured();
}

fn writeRecord() void {
    const path = record_path orelse return;
    var line: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "{f}", .{done}) catch unreachable;
    const io = std.testing.io;
    const file = std.Io.Dir.createFileAbsolute(io, path, .{}) catch |err|
        return std.log.err("MySQL dialect check: cannot write the record {s}: {s}", .{ path, @errorName(err) });
    defer file.close(io);
    file.writeStreamingAll(io, text) catch |err|
        std.log.err("MySQL dialect check: cannot write the record {s}: {s}", .{ path, @errorName(err) });
}

fn connection() ?*mysql_connection.Connection {
    switch (state) {
        .open => return &driver,
        .absent, .broken => return null,
        .unopened => {},
    }
    state = .broken;
    const config = configured() catch |err| {
        std.log.err("MySQL dialect check: {s}", .{@errorName(err)});
        return null;
    } orelse {
        state = .absent;
        return null;
    };
    var refusal: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer refusal.deinit();
    driver.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = "mysql" }, &refusal.writer) catch |err| {
        std.log.err("MySQL dialect check: root login over {s} failed: {s} {s}", .{ config.socket, @errorName(err), refusal.written() });
        return null;
    };
    bootstrap() catch |err| {
        std.log.err("MySQL dialect check: bootstrap failed: {s}", .{@errorName(err)});
        return null;
    };
    state = .open;
    record_path = config.record;
    writeRecord();
    return &driver;
}

fn bootstrap() !void {
    try setupNamed("DROP DATABASE IF EXISTS " ++ database_sql ++ ";DROP DATABASE IF EXISTS " ++ oracle_database_sql ++
        ";CREATE DATABASE " ++ database_sql ++ ";CREATE DATABASE " ++ oracle_database_sql ++ ";USE " ++ database_sql);
    try setup(schema.mysql_session);
    const objects = comptime schema.objects(.mysql);
    for (objects) |object| try ddl(object.name, object.sql);
    try ddlNamed("touch oracle", "CREATE TABLE " ++ oracle_database_sql ++ ".touched_oracle" ++ touch_oracle_definition);
    const triggers = comptime sqlite.touchOracleTriggers(.mysql, oracle_database_sql ++ ".touched_oracle");
    inline for (triggers) |text| try ddlNamed("touch oracle", text);
}

fn setup(text: []const u8) !void {
    if (try run(text)) |refused| {
        std.log.err("MySQL dialect check: MySQL refused {s}: {f}", .{ text, refused });
        return error.MysqlRefusedSetup;
    }
}

fn restore(text: []const u8) void {
    finishRestoration(setup(text), text, RestoreLog{});
}

const RestoreLog = struct {
    fn failed(_: RestoreLog, text: []const u8, err: anyerror) void {
        std.log.err("MySQL dialect check: restoration failed: {s}\n  {s}", .{ @errorName(err), text });
    }
};

fn finishRestoration(result: anyerror!void, text: []const u8, report: anytype) void {
    result catch |err| {
        state = .broken;
        if (err != error.MysqlRefusedSetup) report.failed(text, err);
    };
}

const TestRestoreReport = struct {
    failures: usize = 0,
    text: []const u8 = "",
    cause: ?anyerror = null,

    fn failed(self: *TestRestoreReport, text: []const u8, err: anyerror) void {
        self.failures += 1;
        self.text = text;
        self.cause = err;
    }

    fn body(self: *TestRestoreReport, result: anyerror!void, restoration: anyerror!void) !void {
        defer finishRestoration(restoration, "USE restoration_fixture", self);
        return result;
    }
};

test "MySQL restoration reports every transport failure and keeps a body failure primary" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const saved = state;
    defer state = saved;
    for ([_]anyerror{ error.ConnectionLost, error.DeadlineExceeded }) |transport_error| {
        for ([_]bool{ false, true }) |body_failed| {
            state = .open;
            var report: TestRestoreReport = .{};
            const outcome = report.body(if (body_failed) error.InjectedMigrationBodyFailure else {}, transport_error);
            if (body_failed) try std.testing.expectError(error.InjectedMigrationBodyFailure, outcome) else try outcome;
            try std.testing.expectEqual(@as(usize, 1), report.failures);
            try std.testing.expectEqual(transport_error, report.cause.?);
            try std.testing.expectEqualStrings("USE restoration_fixture", report.text);
            try std.testing.expectEqual(State.broken, state);
        }
    }
    var report: TestRestoreReport = .{};
    state = .open;
    try report.body({}, {});
    try std.testing.expectEqual(@as(usize, 0), report.failures);
    finishRestoration(error.MysqlRefusedSetup, "SET FOREIGN_KEY_CHECKS=1", &report);
    try std.testing.expectEqual(@as(usize, 0), report.failures);
    try std.testing.expectEqual(State.broken, state);
}

fn ddl(name: []const u8, text: []const u8) !void {
    done.ddl += 1;
    if (try run(text)) |refused| {
        done.ddl_refused += 1;
        try ddl_refusals.writer.print("{s}: {f}\n  {s}\n", .{ name, refused, text });
    }
}

const Refused = struct {
    code: u16,
    message: [480]u8,
    message_len: usize,

    pub fn format(refused: *const Refused, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("err {d} {s}", .{ refused.code, refused.message[0..refused.message_len] });
    }
};

fn run(text: []const u8) !?Refused {
    try driver.query(text);
    var refused: ?Refused = null;
    while (!driver.isReady()) switch (try driver.next()) {
        .err => |err| if (refused == null) {
            const len = @min(err.message.len, 480);
            refused = .{ .code = err.code, .message = undefined, .message_len = len };
            @memcpy(refused.?.message[0..len], err.message[0..len]);
        },
        else => {},
    };
    return refused;
}

pub fn shadowPrepare(comptime text: []const u8) void {
    once(text);
}

pub fn shadowPrepareFixture(comptime template: rsql.Template) void {
    inline for (comptime statements(template.prepared())) |statement| once(statement);
}

fn once(comptime text: []const u8) void {
    if (!@import("builtin").is_test) @compileError("test-only check");
    const Seen = Once(text);
    if (Seen.done.load(.acquire)) return;
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (Seen.done.load(.monotonic)) return;
    Seen.done.store(true, .release);
    _ = connection() orelse return;
    prepareOnce(text);
}

fn prepareOnce(text: []const u8) void {
    const allocator = std.heap.page_allocator;
    const buffer = allocator.alloc(u8, prepareLength(text)) catch |err| {
        state = .broken;
        std.log.err("MySQL dialect check: cannot allocate PREPARE text: {s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(buffer);
    const refused = run(prepareInto(text, buffer)) catch |err| {
        state = .broken;
        std.log.err("MySQL dialect check: connection failed: {s}", .{@errorName(err)});
        return;
    };
    done.prepares += 1;
    if (refused != null) done.prepare_refused += 1;
    writeRecord();
    std.log.err("MySQL 8.4 refused to PREPARE: {f}\n  {s}", .{ refused orelse return, text });
}

fn Once(comptime text: []const u8) type {
    return struct {
        const key = text;
        var done: std.atomic.Value(bool) = .init(false);
    };
}

const prepare_head = "PREPARE rui_dialect_check FROM '";
const prepare_tail = "';DEALLOCATE PREPARE rui_dialect_check";

fn prepareLength(text: []const u8) usize {
    return prepare_head.len + text.len + std.mem.countScalar(u8, text, '\'') + prepare_tail.len;
}

fn prepareInto(text: []const u8, buffer: []u8) []const u8 {
    var at: usize = 0;
    @memcpy(buffer[at..][0..prepare_head.len], prepare_head);
    at += prepare_head.len;
    for (text) |byte| {
        buffer[at] = byte;
        at += 1;
        if (byte == '\'') {
            buffer[at] = byte;
            at += 1;
        }
    }
    @memcpy(buffer[at..][0..prepare_tail.len], prepare_tail);
    at += prepare_tail.len;
    return buffer[0..at];
}

fn prepareQuery(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10 * text.len + 1000);
        var buffer: [prepareLength(text)]u8 = undefined;
        _ = prepareInto(text, &buffer);
        const result = buffer;
        return &result;
    }
}

fn statements(comptime text: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(10 * text.len + 1000);
        var result: []const []const u8 = &.{};
        var start = 0;
        var quoted = false;
        for (text, 0..) |byte, index| {
            if (byte == '\'') quoted = !quoted;
            if (byte != ';' or quoted) continue;
            result = result ++ piece(text[start..index]);
            start = index + 1;
        }
        return result ++ piece(text[start..]);
    }
}

fn piece(comptime text: []const u8) []const []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\n");
    return if (trimmed.len == 0) &.{} else &.{trimmed};
}

test "SH-91 a PREPARE quotes the statement's text whole, doubling each quote" {
    const repeat = struct {
        fn of(comptime text: []const u8, comptime times: usize) []const u8 {
            comptime {
                var out: [text.len * times]u8 = undefined;
                for (0..times) |index| @memcpy(out[index * text.len ..][0..text.len], text);
                const final = out;
                return &final;
            }
        }
    }.of;
    const head = "PREPARE rui_dialect_check FROM '";
    const tail = "';DEALLOCATE PREPARE rui_dialect_check";
    const cases = [_]struct { text: []const u8, want: []const u8 }{
        .{ .text = "", .want = head ++ tail },
        .{ .text = "SELECT 1", .want = head ++ "SELECT 1" ++ tail },
        .{ .text = "SELECT 'a'", .want = head ++ "SELECT ''a''" ++ tail },
        .{ .text = "SELECT 'it''s'", .want = head ++ "SELECT ''it''''s''" ++ tail },
        .{ .text = "'''x''y'", .want = head ++ "''''''x''''y''" ++ tail },
        .{ .text = "SELECT " ++ comptime repeat("'ab',", 220) ++ "1", .want = head ++ "SELECT " ++ comptime repeat("''ab'',", 220) ++ "1" ++ tail },
    };
    for (cases) |case| {
        const buffer = try std.testing.allocator.alloc(u8, prepareLength(case.text));
        defer std.testing.allocator.free(buffer);
        try std.testing.expectEqualStrings(case.want, prepareInto(case.text, buffer));
    }

    const pieces = comptime statements("DELETE FROM turn; INSERT INTO t VALUES('a;b','it''s;');\n");
    try std.testing.expectEqual(2, pieces.len);
    try std.testing.expectEqualStrings("DELETE FROM turn", pieces[0]);
    try std.testing.expectEqualStrings("INSERT INTO t VALUES('a;b','it''s;')", pieces[1]);

    const io = std.testing.io;
    mutex.lockUncancelable(io);
    const connected = connection() != null;
    const before = done;
    const unavailable = state == .broken;
    mutex.unlock(io);
    if (!connected) {
        return if (unavailable) error.MysqlUnavailable else error.SkipZigTest;
    }
    shadowPrepare("SELECT 'SH-91 runtime prepare one'");
    shadowPrepare("SELECT 'SH-91 runtime prepare one'");
    shadowPrepare("SELECT 'SH-91 runtime prepare two'");
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try std.testing.expectEqual(before.prepares + 2, done.prepares);
    try std.testing.expectEqual(before.prepare_refused, done.prepare_refused);
}

test "the schema's MySQL DDL and the touch oracle's MySQL triggers run on MySQL 8.4" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    if (ddl_refusals.written().len != 0) {
        std.log.err("MySQL 8.4 refused the schema's DDL:\n{s}", .{ddl_refusals.written()});
        return error.MysqlRefusedDdl;
    }
}

test "PREPARE on the check's database refuses what MySQL 8.4 refuses" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    const probes = [_]struct { code: u16, text: []const u8 }{
        .{ .code = 1054, .text = "SELECT no_such_column FROM turn" },
        .{ .code = 1093, .text = "UPDATE turn SET outcome_at=(SELECT max(outcome_at) FROM turn)" },
        .{ .code = 1055, .text = "SELECT session_ref, turn_id FROM turn GROUP BY session_ref" },
        .{ .code = 1235, .text = "SELECT turn_id FROM turn WHERE turn_id IN (SELECT turn_id FROM turn LIMIT 1)" },
    };
    inline for (probes) |probe| {
        const refused = try run(comptime prepareQuery(probe.text)) orelse {
            std.debug.print("MySQL 8.4 prepared {s}\n", .{probe.text});
            return error.ProbePrepared;
        };
        std.testing.expectEqual(probe.code, refused.code) catch |err| {
            std.debug.print("{s}: {f}\n", .{ probe.text, refused });
            return err;
        };
        done.probes += 1;
    }
    writeRecord();
}

const migrated_database_sql = "{[migrated]s}";
const fresh_database_sql = "{[fresh]s}";

fn load(comptime name: []const u8, text: []const u8, unchecked: bool) !void {
    const database = try std.fmt.allocPrint(std.testing.allocator, name, sqlNames(name, names));
    defer std.testing.allocator.free(database);
    try loadIn(database, text, unchecked);
}

fn writeResult(text: []const u8, out: *std.Io.Writer) !void {
    try driver.query(text);
    var refused = false;
    while (!driver.isReady()) switch (try driver.next()) {
        .err => |err| {
            std.log.err("MySQL migration check: err {d} {s}\n  {s}", .{ err.code, err.message, text });
            refused = true;
        },
        .row => try out.writeByte('\n'),
        .value => |length| if (length) |bytes| try out.print(" {d}:", .{bytes}) else try out.writeAll(" null"),
        .bytes => |bytes| try out.writeAll(bytes),
        else => {},
    };
    if (refused) return error.MysqlRefusedQuery;
}

fn shapeQueries(comptime name: []const u8) [5][]const u8 {
    const in = " WHERE TABLE_SCHEMA='" ++ name ++ "'";
    return .{
        "SELECT TABLE_NAME,ENGINE,TABLE_COLLATION,CREATE_OPTIONS FROM information_schema.TABLES" ++ in ++ " ORDER BY TABLE_NAME",
        "SELECT TABLE_NAME,ORDINAL_POSITION,COLUMN_NAME,COLUMN_TYPE,IS_NULLABLE,COLUMN_DEFAULT,COLLATION_NAME,EXTRA FROM information_schema.COLUMNS" ++ in ++ " ORDER BY TABLE_NAME,ORDINAL_POSITION",
        "SELECT TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX,COLUMN_NAME,NON_UNIQUE,COLLATION,SUB_PART,EXPRESSION FROM information_schema.STATISTICS" ++ in ++ " ORDER BY TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX",
        "SELECT t.TABLE_NAME,k.CHECK_CLAUSE FROM information_schema.TABLE_CONSTRAINTS t JOIN information_schema.CHECK_CONSTRAINTS k " ++
            "ON k.CONSTRAINT_SCHEMA=t.CONSTRAINT_SCHEMA AND k.CONSTRAINT_NAME=t.CONSTRAINT_NAME WHERE t.CONSTRAINT_SCHEMA='" ++ name ++ "' AND t.CONSTRAINT_TYPE='CHECK' ORDER BY 1,2",
        "SELECT TABLE_NAME,COLUMN_NAME,ORDINAL_POSITION,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE" ++ in ++
            " AND REFERENCED_TABLE_NAME IS NOT NULL ORDER BY 1,2,3,4,5",
    };
}

fn rowQueries(comptime name: []const u8) []const []const u8 {
    var queries: []const []const u8 = &.{};
    for (schema.tables) |table| if (table.engines.on(.mysql)) {
        var order: []const u8 = "";
        for (table.primary_key, 0..) |column, position| order = order ++ (if (position == 0) "" else ",") ++ column;
        var selected: []const u8 = "*";
        if (std.mem.eql(u8, table.name, "store")) {
            selected = "";
            for (table.columns) |column| if (!std.mem.eql(u8, column.name, "store_id")) {
                selected = selected ++ (if (selected.len == 0) "" else ",") ++ column.name;
            };
        }
        queries = queries ++ .{"SELECT " ++ selected ++ " FROM " ++ name ++ "." ++ table.name ++ " ORDER BY " ++ order};
    };
    return queries;
}

const fresh_store_id = "0123456789abcdef0123456789abcdef".*;

fn expectCatalog(comptime name: []const u8, comptime form: schema.Form) !void {
    var lines: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer lines.deinit();
    try writeResultNamed(comptime schema.catalogSql("'" ++ name ++ "'"), &lines.writer);
    var sum: u64 = 0;
    var rows = std.mem.splitScalar(u8, lines.written(), '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, row, ':') orelse return error.MysqlCatalogRow;
        sum +%= schema.catalogLineDigest(row[colon + 1 ..]);
    }
    if (sum == schema.catalogDigest(form)) return;
    const expected = comptime schema.catalogLinesForTesting(form);
    rows = std.mem.splitScalar(u8, lines.written(), '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        const line = row[std.mem.indexOfScalar(u8, row, ':').? + 1 ..];
        for (expected) |want| {
            if (std.mem.eql(u8, want, line)) break;
        } else std.debug.print("MySQL catalog check: only {s} has: {s}\n", .{ name, line });
    }
    for (expected) |want| {
        rows = std.mem.splitScalar(u8, lines.written(), '\n');
        while (rows.next()) |row| {
            const colon = std.mem.indexOfScalar(u8, row, ':') orelse continue;
            if (std.mem.eql(u8, row[colon + 1 ..], want)) break;
        } else std.debug.print("MySQL catalog check: only the schema has, for {s}: {s}\n", .{ name, want });
    }
    return error.MysqlCatalogDiffers;
}

fn expectSameResults(comptime migrated: []const []const u8, comptime fresh: []const []const u8) !void {
    inline for (migrated, fresh) |left, right| {
        var left_result: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer left_result.deinit();
        var right_result: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer right_result.deinit();
        try writeResultNamed(left, &left_result.writer);
        try writeResultNamed(right, &right_result.writer);
        std.testing.expectEqualStrings(right_result.written(), left_result.written()) catch |err| {
            std.log.err("MySQL migration check: a migrated Store differs from a fresh one at\n  {s}", .{left});
            return err;
        };
    }
}

fn expectPlainOfStrict(comptime migrated: []const u8, comptime fresh: []const u8) !void {
    const left = comptime shapeQueries(migrated);
    const right = comptime shapeQueries(fresh);
    try expectSameResults(comptime left[0..2], comptime right[0..2]);
    const absent = "SELECT 1 FROM DUAL WHERE FALSE";
    try expectSameResults(comptime &.{ left[3], left[4] }, comptime &.{ absent, absent });
    try expectCatalog(fresh, .strict);
    try expectCatalog(migrated, .plain);
}

pub const history_sql = "{[history]s}";
pub const history_fresh_sql = "{[history_fresh]s}";

pub fn historyDatabase() []const u8 {
    return names.history;
}

pub fn historyLoad(text: []const u8, unchecked: bool) !void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try load(history_sql, text, unchecked);
}

pub const Loader = struct {
    database: []const u8,

    pub fn load(self: Loader, text: []const u8, unchecked: bool) !void {
        try loadIn(self.database, text, unchecked);
    }
};

pub const Shape = struct { format: u32, seeded: bool };

pub const Fill = *const fn (loader: Loader, shape: Shape, selector: []const u8) anyerror!void;

const template_selector = "/rui-history-template";
var templates_built: [2 * schema.schema_version]Shape = undefined;
var templates_built_len: usize = 0;

fn templateBuilt(shape: Shape) bool {
    for (templates_built[0..templates_built_len]) |built| if (built.format == shape.format and built.seeded == shape.seeded) return true;
    return false;
}

fn loadIn(database: []const u8, text: []const u8, unchecked: bool) !void {
    var use_buffer: [128]u8 = undefined;
    try setup(try std.fmt.bufPrint(&use_buffer, "USE {s}", .{database}));
    if (text.len == 0) return;
    if (unchecked) try setup("SET FOREIGN_KEY_CHECKS=0");
    defer if (unchecked) restore("SET FOREIGN_KEY_CHECKS=1");
    if (try run(text)) |refused| {
        std.log.err("MySQL migration check: {s} refused: {f}", .{ database, refused });
        return error.MysqlRefusedMigration;
    }
}

pub fn historyFrom(shape: Shape, selector: []const u8, fill: Fill) !void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    var template_buffer: [64]u8 = undefined;
    const template = try std.fmt.bufPrint(&template_buffer, "{s}_{d}{s}", .{ names.history_template, shape.format, if (shape.seeded) "b" else "n" });
    if (!templateBuilt(shape)) {
        const create = try std.fmt.allocPrint(std.testing.allocator, "DROP DATABASE IF EXISTS {s};CREATE DATABASE {s}", .{ template, template });
        defer std.testing.allocator.free(create);
        try setup(create);
        try fill(.{ .database = template }, shape, template_selector);
        templates_built[templates_built_len] = shape;
        templates_built_len += 1;
    }
    try cloneInto(template, names.history, selector);
}

pub fn cloneForTesting(source: []const u8, target: []const u8) !void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try cloneInto(source, target, null);
}

pub fn dropCloneForTesting(name: []const u8) !void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    var buffer: [160]u8 = undefined;
    try setup(try std.fmt.bufPrint(&buffer, "DROP DATABASE IF EXISTS {s};DROP DATABASE IF EXISTS {s}_oracle", .{ name, name }));
}

fn cloneInto(template: []const u8, target: []const u8, selector: ?[]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try setup(try std.fmt.allocPrint(arena, "DROP DATABASE IF EXISTS {s};CREATE DATABASE {s}", .{ target, target }));
    const tables = try queryValues(arena, try std.fmt.allocPrint(arena, "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='{s}' AND TABLE_TYPE='BASE TABLE' ORDER BY TABLE_NAME", .{template}));
    const columns = try queryValues(arena, try std.fmt.allocPrint(arena, "SELECT TABLE_NAME,COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='{s}' AND EXTRA NOT LIKE '%GENERATED%' ORDER BY TABLE_NAME,ORDINAL_POSITION", .{template}));
    for (tables) |table| {
        const shown = try queryValues(arena, try std.fmt.allocPrint(arena, "SHOW CREATE TABLE `{s}`.`{s}`", .{ template, table }));
        if (shown.len != 2) return error.MysqlRefusedQuery;
        var list: std.Io.Writer.Allocating = .init(arena);
        var first = true;
        var pair: usize = 0;
        while (pair < columns.len) : (pair += 2) {
            if (!std.mem.eql(u8, columns[pair], table)) continue;
            try list.writer.print("{s}`{s}`", .{ if (first) "" else ",", columns[pair + 1] });
            first = false;
        }
        try loadIn(target, shown[1], true);
        try loadIn(target, try std.fmt.allocPrint(arena, "INSERT INTO `{s}` ({s}) SELECT {s} FROM `{s}`.`{s}`", .{ table, list.written(), list.written(), template, table }), true);
    }
    if (selector) |value| {
        const row = for (tables) |table| {
            if (std.mem.eql(u8, table, "store")) break true;
        } else false;
        try loadIn(target, if (row)
            try std.fmt.allocPrint(arena, "UPDATE store SET store_selector='{s}'", .{value})
        else
            try std.fmt.allocPrint(arena, "UPDATE store_meta SET meta_value='{s}' WHERE meta_key='store_selector'", .{value}), false);
    }
}

fn queryValues(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    try driver.query(text);
    var values: std.ArrayList([]const u8) = .empty;
    var value: []u8 = &.{};
    var filled: usize = 0;
    var refused = false;
    while (!driver.isReady()) switch (try driver.next()) {
        .err => |err| {
            std.log.err("MySQL history: err {d} {s}\n  {s}", .{ err.code, err.message, text });
            refused = true;
        },
        .value => |length| {
            value = try arena.alloc(u8, length orelse 0);
            filled = 0;
            try values.append(arena, value);
        },
        .bytes => |bytes| {
            @memcpy(value[filled..][0..bytes.len], bytes);
            filled += bytes.len;
        },
        else => {},
    };
    if (refused) return error.MysqlRefusedQuery;
    return values.items;
}

pub fn historyFormat() !u32 {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var exists: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer exists.deinit();
    try writeResultNamed("SELECT count(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='" ++ history_sql ++ "' AND TABLE_NAME='store'", &exists.writer);
    const row = std.mem.endsWith(u8, exists.written(), ":1");
    if (row)
        try writeResultNamed("SELECT format FROM " ++ history_sql ++ ".store", &out.writer)
    else
        try writeResultNamed("SELECT meta_value FROM " ++ history_sql ++ ".store_meta WHERE meta_key='format'", &out.writer);
    const text = out.written();
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.MysqlFormatUnreadable;
    return std.fmt.parseInt(u32, text[colon + 1 ..], 10);
}

pub fn historyExpectUpgraded(selector: []const u8, compare_rows: bool) !void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ history_fresh_sql ++ ";CREATE DATABASE " ++ history_fresh_sql);
    try load(history_fresh_sql, schema.ddl(.mysql), false);
    try load(history_fresh_sql, store_testing.expected_mysql_rows, true);
    var row: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer row.deinit();
    try schema.writeStoreRow(&row.writer, &fresh_store_id, selector);
    try load(history_fresh_sql, row.written(), false);
    try expectPlainOfStrict(history_sql, history_fresh_sql);
    if (compare_rows) try expectSameResults(comptime rowQueries(history_sql), comptime rowQueries(history_fresh_sql));
}

fn expectMysqlExport(from: u32, start: enum { fresh, retry }, rows: []const u8, comptime check: []const u8) !void {
    if (try rootConfig() == null) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var built = try @import("old_store.zig").build(io, .mysql, &tmp, &.{ .format = from });
    defer built.deinit();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    defer restoreNamed("USE " ++ database_sql);
    try load(history_sql, rows, false);
    try setup("SET @original_limit=@@SESSION.group_concat_max_len,@original_depth=@@SESSION.cte_max_recursion_depth," ++
        "SESSION group_concat_max_len=1024,SESSION cte_max_recursion_depth=1");
    defer restore("SET SESSION group_concat_max_len=@original_limit,SESSION cte_max_recursion_depth=@original_depth");
    const parts = schema.mysqlSchemaExport(from).?;
    if (start == .retry) try load(history_sql, parts[0], false);
    for (parts) |part| try load(history_sql, part, false);
    try expectSameResults(&.{"SELECT @rui_export_gcml IS NULL,@rui_export_depth IS NULL"}, &.{"SELECT 1,1"});
    try expectSameResults(&.{ "SELECT format,@@SESSION.group_concat_max_len,@@SESSION.cte_max_recursion_depth FROM store", check }, &.{
        std.fmt.comptimePrint("SELECT {d},1024,1", .{schema.schema_version}), "SELECT 1",
    });
}

test "MySQL export preserves app lanes beyond the session recursion limit and restores both limits on same-session retry" {
    try expectMysqlExport(
        93,
        .retry,
        "UPDATE session SET parent_ref='brhkcj' WHERE session_ref='rhvzwc';" ++
            "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref='d8mv7p'",
        "SELECT count(*)=3 FROM session WHERE app_lane='brhkcj'",
    );
}

test "MySQL export preserves ordered tool names beyond the session group limit" {
    try expectMysqlExport(
        148,
        .fresh,
        "INSERT INTO tool_set(tool_set_id,digest,member_count) VALUES(100,REPEAT('x',32),16);" ++
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) " ++
            "WITH RECURSIVE tools(id) AS (SELECT 100 UNION ALL SELECT id+1 FROM tools WHERE id<115) " ++
            "SELECT id,LPAD(id,64,'a'),'tool','mcp','server','',0,0,1,1 FROM tools;" ++
            "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) SELECT 100,115-tool_record_id,tool_record_id FROM tool_record WHERE tool_record_id BETWEEN 100 AND 115",
        "SELECT count(*)=16 FROM tool_set t JOIN tool_set_member m USING(tool_set_id) JOIN tool_record r USING(tool_record_id) " ++
            "WHERE t.tool_set_id=100 AND JSON_LENGTH(t.detail,'$.mcp')=16 AND JSON_UNQUOTE(JSON_EXTRACT(t.detail,CONCAT('$.mcp[',m.ordinal,']')))=r.name",
    );
}

test "MySQL mail upgrade keeps the pending Message claim and Stop until the original Store row is restored" {
    if (try rootConfig() == null) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var built = try @import("old_store.zig").build(io, .mysql, &tmp, &.{ .format = 175 });
    defer built.deinit();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    defer restoreNamed("USE " ++ database_sql);
    try load(history_sql, @import("tests/mail_upgrade.zig").pending_mysql_mail ++
        "CREATE TEMPORARY TABLE saved_store AS SELECT * FROM store;DELETE FROM store WHERE slot=1", false);
    defer restore("DROP TEMPORARY TABLE saved_store");
    const script = try std.mem.concat(std.testing.allocator, u8, &schema.mysqlSchemaExport(175).?);
    defer std.testing.allocator.free(script);
    const refusal = try run(script) orelse return error.MissingStoreIdentityAccepted;
    try std.testing.expectEqual(1062, refusal.code);
    try setup("INSERT INTO store SELECT * FROM saved_store");
    try load(history_sql, script, false);
    try expectSameResults(&.{
        "SELECT count(*) FROM session_mail WHERE kind='stop' AND delivered IS NULL",
        "SELECT count(*) FROM session_mail m JOIN action_operation a ON a.session_ref=m.sender_ref AND a.peer_outbox_id=m.outbox_id " ++
            "WHERE m.kind='message' AND m.delivered IS NULL AND a.action_id=1 AND a.resolution_code IS NULL",
    }, &.{ "SELECT 1", "SELECT 1" });
}

test "MySQL export preserves Message text from escaped arguments beyond the session group limit" {
    try expectMysqlExport(
        175,
        .fresh,
        "SET @args=CONCAT('{\"id\":\"rhvzwc\",\"text\":\"',REPEAT(CONCAT(CHAR(92),'u0061'),45000),'end\"}');" ++
            "INSERT INTO content(content_id,digest,byte_length,private,head) VALUES" ++
            "(100,UNHEX(SHA2(CONCAT(X'000000000000000e','rui/content/v1','message_agent'),256)),13,0,'message_agent')," ++
            "(101,UNHEX(SHA2(CONCAT(X'000000000000000e','rui/content/v1',@args),256)),LENGTH(@args),0,LEFT(@args,131072));" ++
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(101,2,SUBSTRING(@args,262145)),(101,1,SUBSTRING(@args,131073,131072));" ++
            "SET @args=NULL;UPDATE model_output_item SET name_content_id=100,arguments_content_id=101 WHERE operation_id=2 AND call_ordinal=0;" ++
            "UPDATE action_operation SET peer_outbox_id=50 WHERE action_id=1;" ++
            "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) VALUES('brhkcj',2,'rhvzwc',3,50,'brhkcj',2,1,'message')",
        "SELECT head=CONCAT(REPEAT('a',45000),'end') FROM content WHERE byte_length=45003",
    );
}

test "format 184 exported drops restore a short group limit and retain descending and invisible keys" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ fresh_database_sql ++ ";CREATE DATABASE " ++ fresh_database_sql);
    try load(fresh_database_sql, schema.ddlIn(.mysql, .plain), false);
    try setup("ALTER TABLE turn ADD INDEX reverse_probe(first_admission_id DESC), ADD INDEX hidden_probe(outcome_content_id) INVISIBLE," ++
        "ADD UNIQUE INDEX unique_probe(first_admission_id), ADD INDEX functional_probe(outcome_content_id,(outcome_content_id+0))");
    try setup("ALTER TABLE admission ADD INDEX prefix_probe(sender_session_ref(3))");
    try setup("ALTER TABLE conversation_entry " ++
        "ADD INDEX a_renamed_index_for_conversation_catalog(catalog_content_id)," ++
        "ADD INDEX a_renamed_index_for_conversation_content(content_id)");
    try setup("SET @original_limit=@@SESSION.group_concat_max_len, SESSION group_concat_max_len=256");
    defer restore("SET SESSION group_concat_max_len=@original_limit");
    const migration = comptime schema.mysqlMigration(184);
    const raise = "SET SESSION group_concat_max_len=1048576;";
    const interrupted = std.mem.indexOf(u8, migration, raise) orelse return error.MissingLimitRaise;
    try load(fresh_database_sql, migration[0 .. interrupted + raise.len], false);
    try load(fresh_database_sql, migration, false);
    try expectSameResults(&.{"SELECT @@SESSION.group_concat_max_len"}, &.{"SELECT 256"});
    try expectSameResults(&.{"SELECT @rui_drop_gcml IS NULL"}, &.{"SELECT 1"});
    try setup("ALTER TABLE turn DROP INDEX reverse_probe, DROP INDEX hidden_probe, DROP INDEX unique_probe, DROP INDEX functional_probe");
    try setup("ALTER TABLE admission DROP INDEX prefix_probe");
    try expectCatalog(fresh_database_sql, .plain);
}

test "a MySQL Store at the migration baseline with its rows takes every migration to the current schema's shape and rows" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";DROP DATABASE IF EXISTS " ++ fresh_database_sql ++
        ";CREATE DATABASE " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ fresh_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    const selector = "/mysql-migration-store";
    try load(migrated_database_sql, std.fmt.comptimePrint(
        "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','{d}'),('wire_version','7'),('store_selector','{s}')",
        .{ schema.migration_baseline, selector },
    ), false);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(schema.migration_baseline).?, false);
    try load(fresh_database_sql, schema.ddl(.mysql), false);
    try load(fresh_database_sql, store_testing.expected_mysql_rows, true);
    var row: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer row.deinit();
    try schema.writeStoreRow(&row.writer, &fresh_store_id, selector);
    try load(fresh_database_sql, row.written(), false);
    try expectPlainOfStrict(migrated_database_sql, fresh_database_sql);
    try expectSameResults(comptime rowQueries(migrated_database_sql), comptime rowQueries(fresh_database_sql));
    try setupNamed("DROP DATABASE " ++ fresh_database_sql ++ ";CREATE DATABASE " ++ fresh_database_sql);
    try load(fresh_database_sql, schema.ddlIn(.mysql, .plain), false);
    try expectCatalog(fresh_database_sql, .plain);
    try expectSameResults(comptime &.{shapeQueries(migrated_database_sql)[2]}, comptime &.{shapeQueries(fresh_database_sql)[2]});

    const config = (try configured()).?;
    const probe = try std.testing.allocator.create(mysql_connection.Connection);
    defer std.testing.allocator.destroy(probe);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try probe.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = names.migrated }, &refusal.writer);
    defer @import("engine/mysql_open.zig").closeOwned(probe);
    var found: u32 = 0;
    const opened = try @import("engine/mysql_open.zig").open(probe, io, .{ .database = names.migrated, .found_schema_version = &found }, selector);
    try std.testing.expectEqual(schema.schema_version, found);
    try std.testing.expect(opened.epoch > 0);
    try std.testing.expect(validStoreId(&opened.store_id));
    done.migrations += 1;
    writeRecord();
}

test "MySQL upgrade restores the names of the forced unique keys, again after an interrupted step" {
    const io = std.testing.io;
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    }
    defer {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        restoreNamed("USE " ++ database_sql);
    }
    const before = 185;
    const retired = "SELECT count(DISTINCT INDEX_NAME) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='" ++ history_sql ++
        "' AND TABLE_NAME='model_output_item' AND INDEX_NAME='model_output_history'";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var built = try @import("old_store.zig").build(io, .mysql, &tmp, &.{ .format = before, .baseline_rows = false });
    defer built.deinit();
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        try expectSameResults(&.{retired}, &.{"SELECT 1"});
    }
    inline for (schema.mysql_forced_uniques) |key| {
        try built.exec("ALTER TABLE " ++ key.table ++ " RENAME INDEX " ++ key.column ++ " TO renamed_" ++ key.column);
    }
    try built.exec(schema.mysqlMigration(before));
    try std.testing.expectEqual(before, try built.storedFormat());
    try built.upgrade();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try expectCatalog(history_sql, .plain);
    try expectSameResults(&.{retired}, &.{"SELECT 0"});
    const config = (try configured()).?;
    const probe = try std.testing.allocator.create(mysql_connection.Connection);
    defer std.testing.allocator.destroy(probe);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try probe.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = names.history }, &refusal.writer);
    defer @import("engine/mysql_open.zig").closeOwned(probe);
    var found: u32 = 0;
    _ = try @import("engine/mysql_open.zig").open(probe, io, .{ .database = names.history, .found_schema_version = &found }, built.root());
    try std.testing.expectEqual(schema.schema_version, found);
    done.migrations += 1;
    writeRecord();
}

test "schema 82 MySQL migration backfills input sources and preserves admissions" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 81) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "UPDATE message_admission SET sender_session_ref='brhkcj',sender_position=1 WHERE admission_id=1;" ++
        "UPDATE message_admission SET source_action_id=(SELECT min(action_id) FROM action_operation) WHERE admission_id=2;" ++
        "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admitted_at) VALUES(3,'rhvzwc','fixture-stop',1,1)", false);
    const saved_rows = "SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id FROM message_admission ORDER BY admission_id";
    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try writeResult(saved_rows, &before.writer);
    try std.testing.expect(before.written().len > 0);
    try load(migrated_database_sql, schema.mysqlMigration(81), false);
    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try writeResult(saved_rows, &after.writer);
    try std.testing.expectEqualStrings(before.written(), after.written());
    var kinds: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer kinds.deinit();
    try writeResult("SELECT count(*) FROM message_admission WHERE (admission_id=1 AND source_kind=2 AND message_admission_person_lead IS NULL) OR (admission_id=2 AND source_kind=3 AND message_admission_person_lead IS NULL) OR (admission_id=3 AND source_kind=1 AND message_admission_person_lead=session_ref)", &kinds.writer);
    try std.testing.expectEqualStrings("\n 1:3", kinds.written());
    const refusal = (try run("UPDATE message_admission SET source_kind=1 WHERE admission_id=1")) orelse return error.MissingSourceKindRefusal;
    try std.testing.expectEqual(@as(u16, 3819), refusal.code);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(82).?, false);
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 86 MySQL tool record migration merges records that differed only in the read-only hint" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 85) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, @import("sqlite_tests/tool_record_hint.zig").format_85_twins_sql ++
        "INSERT INTO tool_set(tool_set_id,digest,member_count) VALUES(9000,RANDOM_BYTES(32),3);" ++
        "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) VALUES(9000,0,900),(9000,1,901),(9000,2,902)", false);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(85).?, false);
    var merged: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer merged.deinit();
    try writeResult("SELECT (SELECT count(*) FROM tool_record WHERE tool_record_id IN (900,902))," ++
        "(SELECT count(*) FROM tool_record WHERE tool_record_id=901)," ++
        "(SELECT count(*) FROM tool_set_member WHERE tool_set_id=9000 AND ((ordinal=0 AND tool_record_id=900) OR (ordinal=1 AND tool_record_id=900) OR (ordinal=2 AND tool_record_id=902)))," ++
        "(SELECT count(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='tool_record' AND COLUMN_NAME='read_only')", &merged.writer);
    try std.testing.expectEqualStrings("\n 1:2 1:0 1:3 1:0", merged.written());
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 88 MySQL creator migration names the Session that sent each Session's first Message" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 87) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, comptime @import("sqlite_tests/migration.zig").format87FixtureSql("REPEAT(X'00',32)"), false);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(87).?, false);
    var creators: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer creators.deinit();
    try writeResult("SELECT (SELECT count(*) FROM session WHERE session_ref IN ('peer01','kept01') AND creator_ref='rhvzwc')," ++
        "(SELECT count(*) FROM session WHERE session_ref IN ('pers01','sefx01','empt01') AND creator_ref IS NULL)," ++
        "(SELECT count(*) FROM session WHERE session_ref IN ('peer01','pers01','sefx01','empt01','kept01') AND parent_ref IS NOT NULL)", &creators.writer);
    try std.testing.expectEqualStrings("\n 1:2 1:3 1:0", creators.written());
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "model call timing MySQL format 68 migration preserves format 67 resolutions with null final attempt timings" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations[0 .. 67 - schema.migration_baseline]) |step| {
        try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    const facts = "SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation ORDER BY operation_id";
    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try writeResult(facts, &before.writer);
    try std.testing.expect(before.written().len > 0);
    try load(migrated_database_sql, schema.mysqlMigration(67), false);
    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try writeResult(facts, &after.writer);
    try std.testing.expectEqualStrings(before.written(), after.written());
    var timings: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer timings.deinit();
    try writeResult("SELECT count(*) FROM model_operation WHERE latency_ms IS NOT NULL OR first_event_ms IS NOT NULL", &timings.writer);
    try std.testing.expectEqualStrings("\n 1:0", timings.written());
    try load(migrated_database_sql, schema.mysqlMigrationFrom(68).?, false);
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 55 migrates recovery index and wire 8 together to the current schema without a wire label" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 55) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','8'),('format','55')", false);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(55).?, false);
    var result: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer result.deinit();
    try writeResult("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='store_meta'", &result.writer);
    try std.testing.expectEqualStrings("", result.written());
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

pub fn conformancePassed() void {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse @panic("conformance ran without MySQL dialect connection");
    done.conformance += 1;
    writeRecord();
}

test "skills schema 56 wire 9 MySQL migration preserves ordinary rows and reaches the current shape" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 56) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','9'),('format','56')", false);
    var old_wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer old_wire.deinit();
    try writeResult("SELECT meta_value FROM store_meta WHERE meta_key='wire_version'", &old_wire.writer);
    try std.testing.expectEqualStrings("\n 1:9", old_wire.written());
    var count: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer count.deinit();
    try writeResult("SELECT count(*) FROM conversation_entry", &count.writer);
    try std.testing.expectEqualStrings("\n 1:3", count.written());
    const ordinary_rows = "SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,e.source_revision,e.source_operation_id,e.source_item_ordinal,e.content_id,e.recorded_at,HEX(c.digest),c.byte_length,c.private,k.chunk_index,HEX(k.bytes) " ++
        "FROM conversation_entry e JOIN content c ON c.content_id=e.content_id LEFT JOIN content_chunk k ON k.content_id=c.content_id ORDER BY e.session_ref,e.entry_ordinal,k.chunk_index";
    const current_rows = "SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,e.source_revision,e.source_operation_id,e.source_item_ordinal,c.content_id,e.recorded_at,HEX(c.digest),c.byte_length,c.private,CASE WHEN c.head IS NOT NULL THEN 0 END,HEX(c.head) " ++
        "FROM conversation_entry e LEFT JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal " ++
        "JOIN content c ON c.content_id=CASE WHEN e.source_item_ordinal IS NULL THEN e.content_id ELSE i.message_content_id END ORDER BY e.session_ref,e.entry_ordinal";
    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try writeResult(ordinary_rows, &before.writer);
    try std.testing.expect(before.written().len > 100);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(56).?, false);
    var result: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer result.deinit();
    try writeResult("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='store_meta'", &result.writer);
    try std.testing.expectEqualStrings("", result.written());
    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try writeResult(current_rows, &after.writer);
    try std.testing.expectEqualStrings(before.written(), after.written());
    var provenance: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer provenance.deinit();
    try writeResult("SELECT count(*) FROM conversation_entry WHERE entry_kind<>6 AND catalog_content_id IS NULL AND turn_id IS NOT NULL", &provenance.writer);
    try std.testing.expectEqualStrings("\n 1:3", provenance.written());
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "skills schema 58 wire 10 MySQL migration preserves archive refusal and ordinary rows" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 58) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','10'),('format','58')", false);
    try load(migrated_database_sql, "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES" ++
        "('skills-58-archive',6,'rhvzwc',X'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',1,'',0,0,1000)," ++
        "('skills-58-refusal',2,'absent',X'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',0,'unknown_session',0,0,1001);" ++
        "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('skills-58-archive','rhvzwc',NULL,2,0,1793781800,0);" ++
        "INSERT INTO session_archive(session_ref,command_key) VALUES('rhvzwc','skills-58-archive');" ++
        "INSERT INTO session_archive_command(command_key,archived) VALUES('skills-58-archive',1);" ++
        "INSERT INTO sent_rejection(command_key,sender_session_ref,sender_position,rejected_at) VALUES('skills-58-refusal','brhkcj',6,1793781801);" ++
        "UPDATE session SET next_position=3 WHERE session_ref='rhvzwc';" ++
        "UPDATE session SET next_position=7 WHERE session_ref='brhkcj'", false);
    const saved_facts = "SELECT c.command_key,c.kind,c.target,HEX(c.input_digest),c.accepted,c.code,c.command_seq,a.archived,s.session_ref,s.selected_turn_id,s.position,s.admission_cutoff,s.stopped_at,s.parent_caused,intent.session_ref " ++
        "FROM core_command c LEFT JOIN session_archive_command a ON a.command_key=c.command_key LEFT JOIN session_stop s ON s.command_key=c.command_key LEFT JOIN session_archive intent ON intent.command_key=c.command_key " ++
        "WHERE c.command_key IN ('skills-58-archive','skills-58-refusal') ORDER BY c.command_key";
    const saved_facts_after = "SELECT c.command_key,c.kind,c.target,HEX(c.input_digest),c.accepted,c.code,c.command_seq,c.archived,c.session_ref,c.selected_turn_id,c.stop_position,c.admission_cutoff,c.stopped_at,c.parent_caused,intent.session_ref " ++
        "FROM command c LEFT JOIN session intent ON intent.archive_seq=c.command_seq " ++
        "WHERE c.command_key IN ('skills-58-archive','skills-58-refusal') ORDER BY c.command_key";
    var before_facts: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before_facts.deinit();
    try writeResult(saved_facts, &before_facts.writer);
    try std.testing.expect(before_facts.written().len > 150);
    var refusals: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusals.deinit();
    try writeResult("SELECT count(*) FROM sent_rejection WHERE command_key='skills-58-refusal' AND sender_session_ref='brhkcj' AND sender_position=6", &refusals.writer);
    try std.testing.expectEqualStrings("\n 1:1", refusals.written());
    var old_wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer old_wire.deinit();
    try writeResult("SELECT meta_value FROM store_meta WHERE meta_key='wire_version'", &old_wire.writer);
    try std.testing.expectEqualStrings("\n 2:10", old_wire.written());
    var count: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer count.deinit();
    try writeResult("SELECT count(*) FROM conversation_entry", &count.writer);
    try std.testing.expectEqualStrings("\n 1:3", count.written());
    const ordinary_rows = "SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,e.source_revision,e.source_operation_id,e.source_item_ordinal,e.content_id,e.recorded_at,HEX(c.digest),c.byte_length,c.private,k.chunk_index,HEX(k.bytes) " ++
        "FROM conversation_entry e JOIN content c ON c.content_id=e.content_id LEFT JOIN content_chunk k ON k.content_id=c.content_id ORDER BY e.session_ref,e.entry_ordinal,k.chunk_index";
    const current_rows = "SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,e.source_revision,e.source_operation_id,e.source_item_ordinal,c.content_id,e.recorded_at,HEX(c.digest),c.byte_length,c.private,CASE WHEN c.head IS NOT NULL THEN 0 END,HEX(c.head) " ++
        "FROM conversation_entry e LEFT JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal " ++
        "JOIN content c ON c.content_id=CASE WHEN e.source_item_ordinal IS NULL THEN e.content_id ELSE i.message_content_id END ORDER BY e.session_ref,e.entry_ordinal";
    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try writeResult(ordinary_rows, &before.writer);
    try std.testing.expect(before.written().len > 100);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(58).?, false);
    var result: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer result.deinit();
    try writeResult("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='store_meta'", &result.writer);
    try std.testing.expectEqualStrings("", result.written());
    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try writeResult(current_rows, &after.writer);
    try std.testing.expectEqualStrings(before.written(), after.written());
    var after_facts: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after_facts.deinit();
    try writeResult(saved_facts_after, &after_facts.writer);
    try std.testing.expectEqualStrings(before_facts.written(), after_facts.written());
    var provenance: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer provenance.deinit();
    try writeResult("SELECT count(*) FROM conversation_entry WHERE entry_kind<>6 AND catalog_content_id IS NULL AND turn_id IS NOT NULL", &provenance.writer);
    try std.testing.expectEqualStrings("\n 1:3", provenance.written());
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "fixture and typed statement PREPARE text retains MySQL index hints" {
    const text = "SELECT revision FROM session_revision r @index(session_revision_instructions) WHERE r.session_ref=?1 AND r.instructions_content_id=?2";
    const S = rsql.Read(.{
        .sql = text,
        .Args = struct { session: []const u8, content_id: u64 },
        .Row = struct { revision: u64 },
        .cardinality = .each,
    });
    shadowPrepare(comptime S.mysql.prepared());
    const fixture = comptime rsql.mysqlRendering(text).rendered.prepared();
    const pieces = comptime statements(fixture);
    try std.testing.expectEqual(@as(usize, 1), pieces.len);
    try std.testing.expectEqualStrings(comptime S.mysql.prepared(), pieces[0]);
    try std.testing.expectEqualStrings(
        "PREPARE rui_dialect_check FROM 'SELECT revision FROM session_revision r FORCE INDEX (session_revision_instructions) WHERE r.session_ref=? AND r.instructions_content_id=?';DEALLOCATE PREPARE rui_dialect_check",
        comptime prepareQuery(pieces[0]),
    );
}

test "a MySQL Store's written store row keeps the canonical selector and id" {
    const id = "0123456789abcdef0123456789abcdef".*;
    var actual: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer actual.deinit();
    try schema.writeStoreRow(&actual.writer, &id, "/canonical/'\\é");
    try std.testing.expect(std.mem.startsWith(u8, actual.written(), "INSERT INTO store(slot,format,store_id,store_selector,epoch) SELECT 1,"));
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), " SELECT 1," ++ std.fmt.comptimePrint("{d}", .{schema.schema_version}) ++
        ",'0123456789abcdef0123456789abcdef',_utf8mb4 X'2f63616e6f6e6963616c2f275cc3a9' COLLATE utf8mb4_0900_bin,0;INSERT INTO store_lane(lane,commit_seq,turn_id_mark,") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "(SELECT 0 AS lane,0 AS commit_seq,(SELECT coalesce(max(turn_id),0) FROM turn WHERE turn_id>0) AS turn_id_mark,") != null);
    const first = schema.drawStoreId(std.testing.io);
    const second = schema.drawStoreId(std.testing.io);
    try std.testing.expect(validStoreId(&first));
    try std.testing.expect(validStoreId(&second));
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
}

test "a MySQL store row rebuilt over a damaged id starts that counter at zero" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ fresh_database_sql ++ ";CREATE DATABASE " ++ fresh_database_sql);
    try load(fresh_database_sql, schema.ddlIn(.mysql, .plain), false);
    try load(fresh_database_sql, "INSERT INTO session(session_ref,workspace,provider,revision,created_at,created_seq,birth_id,workspace_digest,workspace_key,import_id) " ++
        "VALUES('rhvzwc','/w','openai',1,1,7,7,REPEAT('a',32),1,-5)", false);
    var row: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer row.deinit();
    try schema.writeStoreRow(&row.writer, &fresh_store_id, "/damaged");
    try load(fresh_database_sql, row.written(), false);
    try expectSameResults(&.{"SELECT import_id_mark,birth_id_mark FROM store_lane"}, &.{"SELECT 0,7"});
}

test "frozen context window schema 69 MySQL migration pins legacy policy and preserves live and settled rows" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 68) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, @embedFile("migration_window_rows.sql"), false);
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','68'),('wire_version','" ++ wire_version ++ "')", false);
    try load(migrated_database_sql, schema.mysqlMigrationFrom(68).?, false);
    try expectSameResults(&.{
        "SELECT operation_id,context_window FROM model_call ORDER BY operation_id",
        "SELECT operation_id,tool_set_id FROM model_call ORDER BY operation_id",
        "SELECT reasoning_effort,(SELECT r.effort_source_revision FROM session_revision r WHERE r.session_ref=model_call.session_ref AND r.revision=model_call.settings_revision),previous_reasoning_effort,effort_update,previous_effort_override FROM model_call WHERE operation_id=4",
        "SELECT operation_id,latency_ms,first_event_ms FROM model_call ORDER BY operation_id",
        "SELECT operation_id FROM model_call WHERE operation_id=3 AND resolution_code IS NULL AND retry_due_at_ms IS NULL AND attempt_at=1",
        "SELECT operation_id FROM model_call WHERE operation_id=4 AND resolution_code='context_overflow' AND history_floor=3 AND history_level=2 AND history_dropped=4 AND output_reservation=8",
        "SELECT IS_NULLABLE,COLUMN_DEFAULT FROM information_schema.columns WHERE table_schema='" ++ migrated_database_sql ++ "' AND table_name='model_call' AND column_name='context_window'",
    }, &.{
        "SELECT 1,1050000 UNION ALL SELECT 2,128000 UNION ALL SELECT 3,1050000 UNION ALL SELECT 4,128000",
        "SELECT 1,4 UNION ALL SELECT 2,2 UNION ALL SELECT 3,2 UNION ALL SELECT 4,2",
        "SELECT 'high',1,'low',1,'medium'",
        "SELECT 1,13,4 UNION ALL SELECT 2,NULL,NULL UNION ALL SELECT 3,NULL,NULL UNION ALL SELECT 4,29,7",
        "SELECT 3",
        "SELECT 4",
        "SELECT 'NO',NULL",
    });
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 74 MySQL migration deletes the saved wire label, and the Store opens without one" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 73) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    const selector = "/mysql-wire-retirement";
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','73'),('wire_version','16'),('store_selector','" ++ selector ++ "')", false);
    try load(migrated_database_sql, schema.mysqlMigration(73), false);
    try expectSameResults(&.{
        "SELECT count(*) FROM store_meta WHERE meta_key='wire_version'",
        "SELECT meta_value FROM store_meta WHERE meta_key='format'",
        "SELECT count(*) FROM session WHERE session_ref='d8mv7p'",
    }, &.{
        "SELECT 0",
        "SELECT '73'",
        "SELECT 1",
    });
    try load(migrated_database_sql, schema.mysqlMigrationFrom(73).?, false);
    try expectCatalog(migrated_database_sql, .plain);
    const config = (try configured()).?;
    const probe = try std.testing.allocator.create(mysql_connection.Connection);
    defer std.testing.allocator.destroy(probe);
    var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer refusal.deinit();
    try probe.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = names.migrated }, &refusal.writer);
    defer @import("engine/mysql_open.zig").closeOwned(probe);
    var found: u32 = 0;
    _ = try @import("engine/mysql_open.zig").open(probe, io, .{ .database = names.migrated, .found_schema_version = &found }, selector);
    try std.testing.expectEqual(schema.schema_version, found);
    try expectSameResults(&.{"SELECT count(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='" ++ migrated_database_sql ++ "' AND TABLE_NAME='store_meta'"}, &.{"SELECT 0"});
    done.migrations += 1;
    writeRecord();
}

test "schema 72 MySQL migration updates the saved wire label and preserves ordinary rows" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 71) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','71'),('wire_version','15')", false);
    try load(migrated_database_sql, schema.mysqlMigration(71), false);
    try expectSameResults(&.{
        "SELECT meta_value FROM store_meta WHERE meta_key='wire_version'",
        "SELECT meta_value FROM store_meta WHERE meta_key='format'",
        "SELECT count(*) FROM session WHERE session_ref='d8mv7p'",
    }, &.{
        "SELECT '16'",
        "SELECT '71'",
        "SELECT 1",
    });
    try load(migrated_database_sql, schema.mysqlMigrationFrom(71).?, false);
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 71 MySQL migration updates the saved wire label and preserves ordinary rows" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
    try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
    try load(migrated_database_sql, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (step.from < 70) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
    }
    try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','70'),('wire_version','14')", false);
    try load(migrated_database_sql, schema.mysqlMigration(70), false);
    try expectSameResults(&.{
        "SELECT meta_value FROM store_meta WHERE meta_key='wire_version'",
        "SELECT meta_value FROM store_meta WHERE meta_key='format'",
        "SELECT count(*) FROM session WHERE session_ref='d8mv7p'",
    }, &.{
        "SELECT '15'",
        "SELECT '70'",
        "SELECT 1",
    });
    try load(migrated_database_sql, schema.mysqlMigrationFrom(70).?, false);
    try expectCatalog(migrated_database_sql, .plain);
    done.migrations += 1;
    writeRecord();
}

test "schema 70 MySQL migration updates the saved wire label and preserves ordinary rows" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
        defer restoreNamed("USE " ++ database_sql);
        try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql);
        try load(migrated_database_sql, store_testing.baseline_mysql_ddl, false);
        try load(migrated_database_sql, store_testing.baseline_rows, true);
        inline for (schema.migrations) |step| {
            if (step.from < 69) try load(migrated_database_sql, schema.mysqlMigration(step.from), false);
        }
        try load(migrated_database_sql, "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='brhkcj'", false);
        try load(migrated_database_sql, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','69'),('wire_version','13'),('store_selector','/mysql-wire-migration')", false);
        try load(migrated_database_sql, schema.mysqlMigration(69), false);
        try expectSameResults(&.{
            "SELECT meta_value FROM store_meta WHERE meta_key='wire_version'",
            "SELECT meta_value FROM store_meta WHERE meta_key='format'",
            "SELECT count(*) FROM session WHERE session_ref='d8mv7p'",
        }, &.{
            "SELECT '14'",
            "SELECT '69'",
            "SELECT 1",
        });
        try load(migrated_database_sql, schema.mysqlMigrationFrom(69).?, false);
        try expectCatalog(migrated_database_sql, .plain);
        try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ "_oracle;CREATE DATABASE " ++ migrated_database_sql ++ "_oracle;CREATE TABLE " ++ migrated_database_sql ++ "_oracle.touched_oracle" ++ touch_oracle_definition);
        inline for (comptime sqlite.touchOracleTriggers(.mysql, migrated_database_sql ++ "_oracle.touched_oracle")) |text| try setupNamed(text);
        done.migrations += 1;
        writeRecord();
    }
    const config = (try rootConfig()).?;
    for (0..2) |_| {
        var storage: @import("Store.zig").Store = undefined;
        try store_testing.openMysqlTarget(&storage, io, .{ .mysql = .{
            .address = .{ .unix_socket = config.socket },
            .user = "root",
            .password = config.password,
            .database = names.migrated,
        } }, "/mysql-wire-migration", .{});
        defer storage.close() catch unreachable;
        try @import("tests.zig").expectWireMigrationFacts(&storage, &tmp);
    }
}

test "schema 65 MySQL migration freezes each Operation offer and preserves Session intent" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    const name = "{[offer]s}";
    try setupNamed("DROP DATABASE IF EXISTS " ++ name ++ ";CREATE DATABASE " ++ name);
    defer restoreNamed("DROP DATABASE IF EXISTS " ++ name);
    try load(name, store_testing.baseline_mysql_ddl, false);
    try load(name, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (comptime step.from < 64) try load(name, schema.mysqlMigration(step.from), false);
    }
    try load(name, store_testing.operation_offer_migration_seed, false);
    try load(name, schema.mysqlMigration(64), false);
    var rows: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer rows.deinit();
    try writeResultNamed("SELECT operation_id,tool_set_id FROM " ++ name ++ ".model_operation ORDER BY operation_id", &rows.writer);
    try std.testing.expectEqualStrings("\n 1:1 1:4\n 1:2 1:2\n 2:99 1:2", rows.written());
    rows.clearRetainingCapacity();
    try writeResultNamed("SELECT revision,tool_set_id,loaded_tool_set_id FROM " ++ name ++ ".session WHERE session_ref='d8mv7p'", &rows.writer);
    try std.testing.expectEqualStrings("\n 1:2 1:4 1:2", rows.written());
    done.migrations += 1;
    writeRecord();
}

test "schema 66 MySQL migration freezes actual effort emission and prior admitted fallback" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    const base = "{[effort_base]s}";
    try setupNamed("DROP DATABASE IF EXISTS " ++ base ++ ";CREATE DATABASE " ++ base);
    defer restoreNamed("DROP DATABASE IF EXISTS " ++ base);
    try load(base, store_testing.baseline_mysql_ddl, false);
    try load(base, store_testing.baseline_rows, true);
    inline for (schema.migrations) |step| {
        if (comptime step.from < 65) try load(base, schema.mysqlMigration(step.from), false);
    }
    try load(base, store_testing.operation_effort_migration_seed, false);
    inline for (std.enums.values(store_testing.EffortMigrationChoice)) |choice| inline for ([_]bool{ false, true }) |legacy_codec| {
        const name = "{[effort]s}";
        try cloneInto(names.effort_base, names.effort, null);
        defer restoreNamed("DROP DATABASE IF EXISTS " ++ name);
        try load(name, choice.sql(), false);
        if (legacy_codec) try load(name, "UPDATE session SET codec='openai-responses/1' WHERE session_ref='d8mv7p'", false);
        inline for (schema.migrations) |step| {
            if (comptime step.from >= 65) try load(name, schema.mysqlMigration(step.from), false);
        }
        var rows: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer rows.deinit();
        try writeResultNamed("SELECT operation_id,r.effort_source_revision,previous_reasoning_effort,effort_update FROM " ++ name ++ ".model_call o JOIN " ++ name ++ ".session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision WHERE o.session_ref='d8mv7p' ORDER BY operation_id", &rows.writer);
        const source: u64 = if (choice == .retained) 2 else 3;
        const emitted = !legacy_codec and choice != .back_to_top;
        const expected = std.fmt.comptimePrint("\n 1:1 1:1 null 1:0\n 2:99 1:2 3:low 1:{d}\n 3:100 1:2 4:high 1:0\n 3:101 1:{d} 4:high 1:{d}", .{ @intFromBool(!legacy_codec), source, @intFromBool(emitted) });
        try std.testing.expectEqualStrings(expected, rows.written());
        if (choice == .legacy_new_choice) {
            try load(name, "UPDATE session_revision SET refused_operation_id=99,refused_position=30,refused_at=1793781802 WHERE session_ref='d8mv7p' AND revision=2", false);
            rows.clearRetainingCapacity();
            try writeResultNamed(comptime "SELECT " ++ @import("domain/configuration.zig").reasoningEffortOverrideSql("r") ++ " FROM " ++ name ++ ".session s JOIN " ++ name ++ ".session_revision r ON r.session_ref=s.session_ref AND r.revision=s.revision WHERE s.session_ref='d8mv7p'", &rows.writer);
            try std.testing.expectEqualStrings("\n 5:xhigh", rows.written());
        }
        done.migrations += 1;
        writeRecord();
    };
}

const fresh_74_core_command_mysql =
    \\CREATE TABLE core_command(
    \\ command_key VARCHAR(128) NOT NULL,
    \\ kind BIGINT NOT NULL,
    \\ target VARCHAR(128) NOT NULL,
    \\ input_digest BLOB NOT NULL,
    \\ primary_content_id BIGINT,
    \\ secondary_content_id BIGINT,
    \\ accepted TINYINT NOT NULL,
    \\ code TEXT NOT NULL,
    \\ revision BIGINT NOT NULL,
    \\ created TINYINT NOT NULL,
    \\ command_seq BIGINT NOT NULL,
    \\ PRIMARY KEY(command_seq),
    \\ UNIQUE(command_key),
    \\ FOREIGN KEY(primary_content_id) REFERENCES content(content_id),
    \\ FOREIGN KEY(secondary_content_id) REFERENCES content(content_id),
    \\ CHECK(OCTET_LENGTH(command_key)<=128),
    \\ CHECK(kind BETWEEN 1 AND 6),
    \\ CHECK(OCTET_LENGTH(target)<=128),
    \\ CHECK(length(input_digest)=32),
    \\ CHECK(accepted IN (0,1)),
    \\ CHECK(OCTET_LENGTH(code)<=96),
    \\ CHECK(revision>=0),
    \\ CHECK(created IN (0,1)),
    \\ CHECK(command_seq>0)
    \\) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;
    \\CREATE INDEX core_command_target_order ON core_command(target,kind,command_seq);
;

test "schema 75 MySQL pin migration handles fresh and historically upgraded kind checks" {
    const io = std.testing.io;
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    }
    defer {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        restoreNamed("USE " ++ database_sql);
    }
    inline for (.{ false, true }) |historical| {
        const start: @import("old_store.zig").Start = .{ .format = 74, .baseline_rows = true };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try @import("old_store.zig").build(io, .mysql, &tmp, &start);
        defer built.deinit();
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        if (!historical) {
            try load(history_sql, "CREATE TEMPORARY TABLE fresh_74_commands AS SELECT * FROM core_command", false);
            defer restoreNamed("DROP TEMPORARY TABLE " ++ history_sql ++ ".fresh_74_commands");
            try load(history_sql, "DROP TABLE core_command", true);
            try load(history_sql, fresh_74_core_command_mysql, false);
            try load(history_sql, "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM fresh_74_commands", true);
        }
        try load(history_sql, "CREATE TEMPORARY TABLE original_pin_commands AS SELECT * FROM core_command", false);
        defer restoreNamed("DROP TEMPORARY TABLE " ++ history_sql ++ ".original_pin_commands");
        try load(history_sql, "CREATE TEMPORARY TABLE original_pin_stops AS SELECT * FROM session_stop", false);
        defer restoreNamed("DROP TEMPORARY TABLE " ++ history_sql ++ ".original_pin_stops");
        inline for (schema.migrations) |step| {
            if (step.from >= 74) try load(history_sql, schema.mysqlMigration(step.from), false);
        }
        try expectCatalog(history_sql, .plain);
        try expectSameResults(&.{
            "SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM command ORDER BY command_seq",
            "SELECT command_key,session_ref,selected_turn_id,stop_position,admission_cutoff,stopped_at,parent_caused FROM command WHERE session_ref IS NOT NULL ORDER BY command_key",
            "SELECT count(*) FROM session WHERE pin_command_key IS NOT NULL",
            "SELECT count(*) FROM command WHERE JSON_EXTRACT(reply,'$.pinned') IS NOT NULL",
        }, &.{
            "SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM original_pin_commands ORDER BY command_seq",
            "SELECT command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused FROM original_pin_stops ORDER BY command_key",
            "SELECT 0",
            "SELECT 0",
        });
        try expectSameResults(&.{"SELECT count(*) FROM command WHERE action_cutoff<>0"}, &.{"SELECT 0"});
        try load(history_sql, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,reply) VALUES('pin-upgrade',7,'d8mv7p',UNHEX(REPEAT('00',32)),1,'',0,0,100,'{\"v\":1,\"pinned\":true}');UPDATE session SET pin_command_key='pin-upgrade' WHERE session_ref='d8mv7p';UPDATE session SET pin_command_key=NULL WHERE session_ref='d8mv7p'", false);
        try expectSameResults(&.{
            "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND pin_command_key IS NULL",
            "SELECT count(*) FROM command WHERE command_key='pin-upgrade' AND JSON_EXTRACT(reply,'$.v')=1",
        }, &.{ "SELECT 1", "SELECT 1" });
        done.migrations += 1;
        writeRecord();
    }
}

test "schema 75 MySQL pin migration refuses absent and ambiguous kind checks before DDL" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    inline for (.{ false, true }) |ambiguous| {
        try setupNamed("DROP DATABASE IF EXISTS " ++ migrated_database_sql ++ ";CREATE DATABASE " ++ migrated_database_sql ++ ";USE " ++ migrated_database_sql);
        try setup("CREATE TABLE core_command(kind BIGINT CHECK(kind BETWEEN 1 AND 7))");
        if (ambiguous) try setup("ALTER TABLE core_command ADD CHECK(kind BETWEEN 1 AND 6), ADD CHECK(kind BETWEEN 1 AND 6)");
        const step = schema.migrations[74 - schema.migration_baseline];
        try setup("SET @rui_pin_kind_ddl='stale DDL must not survive refusal'");
        try setup(step.mysql[0]);
        if (ambiguous) {
            try std.testing.expect(try run(step.mysql[1]) != null);
        } else {
            try setup(step.mysql[1]);
            try std.testing.expect(try run(step.mysql[2]) != null);
        }
        try expectSameResults(&.{"SELECT @rui_pin_kind_ddl IS NULL"}, &.{"SELECT 1"});
        try expectSameResults(&.{
            "SELECT count(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='" ++ migrated_database_sql ++ "' AND TABLE_NAME IN ('session_pin','session_pin_command')",
            "SELECT count(*) FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_SCHEMA='" ++ migrated_database_sql ++ "' AND TABLE_NAME='core_command' AND CONSTRAINT_TYPE='CHECK'",
        }, &.{ "SELECT 0", if (ambiguous) "SELECT 3" else "SELECT 1" });
    }
}

fn keyQuery(comptime query: []const u8, args: anytype, out: *std.Io.Writer) !void {
    const S = rsql.Read(.{ .sql = query, .Args = @TypeOf(args), .Row = struct { result_count: u64 }, .cardinality = .one, .compound = std.mem.indexOf(u8, query, "UNION") != null });
    const template = S.mysql;
    const literal = @import("mysql_literal.zig");
    const bound: literal.Bound = .{ .now = 0, .served = &.{} };
    try literal.write(template, @TypeOf(args), &args, bound, out);
}

test "ordinary MySQL indexes admit fresh Stores and keep sparse and dense compaction bounded across reopen" {
    const io = std.testing.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = connection() orelse return if (state == .absent) error.SkipZigTest else error.MysqlUnavailable;
    defer restoreNamed("USE " ++ database_sql);
    const config = (try configured()).?;
    const probe = try std.testing.allocator.create(mysql_connection.Connection);
    defer std.testing.allocator.destroy(probe);
    const opening = @import("engine/mysql_open.zig");
    const live = @import("mysql_testing.zig");
    const selector = "/sparse-compaction";
    inline for (.{ schema.Form.strict, schema.Form.plain }) |form| {
        try setupNamed("DROP DATABASE IF EXISTS " ++ fresh_database_sql ++ ";CREATE DATABASE " ++ fresh_database_sql);
        try load(fresh_database_sql, schema.ddlIn(.mysql, form), false);
        try expectCatalog(fresh_database_sql, form);
        var first: ?opening.State = null;
        for (0..2) |_| {
            var refusal: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer refusal.deinit();
            try probe.open(.{ .address = .{ .unix_socket = config.socket }, .user = "root", .password = config.password, .database = names.fresh }, &refusal.writer);
            const opened = try opening.open(probe, io, .{ .database = names.fresh }, selector);
            defer opening.closeOwned(probe);
            if (first) |prior| {
                try std.testing.expectEqual(prior.store_id, opened.store_id);
                try std.testing.expectEqual(prior.epoch + 1, opened.epoch);
            } else {
                first = opened;
                try load(fresh_database_sql,
                    \\INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,output_reservation,attempt_ordinal,resolved_at,tool_set_id,context_window,resolution_code)
                    \\WITH RECURSIVE seq AS (SELECT 1 n UNION ALL SELECT n+1 FROM seq WHERE n<30000)
                    \\SELECT n,n,ELT(CEIL(n/10000),'aaaaaa','AAAAAA','bbbbbb'),1,1,1+MOD(n-1,10000),IF(n=9999,0,1),0,1,1,1,10000,
                    \\CASE WHEN n>20000 OR n IN (1,9999,10000) THEN 'compacted' WHEN n=9998 THEN 'compacted ' WHEN n=9997 THEN 'COMPACTED' ELSE 'compactedExtra01X' END FROM seq
                , true);
                try setup("ANALYZE TABLE model_call");
            }
            var buffer: [2048]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buffer);
            const Pair = struct { first: []const u8, second: []const u8, third: []const u8 };
            for ([_]Pair{ .{ .first = "Bash", .second = "bash", .third = "Bash " }, .{ .first = "é", .second = "e\u{301}", .third = "e" } }) |pair| {
                w = .fixed(&buffer);
                try keyQuery("WITH seen_names AS (SELECT @operand(tool_record.name,?1) AS k UNION ALL SELECT @operand(tool_record.name,?2) UNION ALL SELECT @operand(tool_record.name,?3)) SELECT count(DISTINCT k) AS result_count FROM seen_names", pair, &w);
                try probe.query(w.buffered());
                try std.testing.expectEqual(@as(u64, 3), try live.readU64(probe));
            }
            inline for (.{ .{ "aaaaaa", 10000, 1 }, .{ "aaaaaa", 10001, 10000 }, .{ "aaaaaa", 1, 0 }, .{ "AAAAAA", 10001, 0 }, .{ "bbbbbb", 10000, 29999 } }) |case| {
                const newest = comptime @import("domain/compaction_writer.zig").newestBaseSql("context.session_ref", "context.boundary");
                const Args = @import("domain/model_admission.zig").context_changed.Args;
                w = .fixed(&buffer);
                try keyQuery("WITH context_session AS (SELECT @operand(session.session_ref,?1) AS session_ref,?2 AS boundary) SELECT COALESCE(" ++ newest ++ ",0) AS result_count FROM context_session context", Args{ .session = case[0], .boundary = case[1] }, &w);
                const before = try live.tableReads(probe, "model_call");
                try probe.query(w.buffered());
                try std.testing.expectEqual(@as(u64, case[2]), try live.readU64(probe));
                const reads = try live.tableReads(probe, "model_call") - before;
                errdefer std.debug.print("compaction {s} {s} boundary {d} read {d} entries\n", .{ @tagName(form), case[0], case[1], reads });
                try std.testing.expect(reads < 100);
                if (case[2] != 0) try std.testing.expect(reads > 0);
                if (case[1] > 1) {
                    var plan: std.Io.Writer.Allocating = .init(std.testing.allocator);
                    defer plan.deinit();
                    var sql: [2200]u8 = undefined;
                    try writeResult(try std.fmt.bufPrint(&sql, "EXPLAIN ANALYZE {s}", .{w.buffered()}), &plan.writer);
                    errdefer std.debug.print("compaction plan {s}\n", .{plan.written()});
                    try std.testing.expect(std.mem.indexOf(u8, plan.written(), "Sort:") == null);
                    try std.testing.expect(std.mem.indexOf(u8, plan.written(), "(reverse)") != null);
                    const selective = std.mem.indexOf(u8, plan.written(), "model_call_compaction_bases") != null or
                        std.mem.indexOf(u8, plan.written(), "model_call_context_history") != null;
                    const admission = std.mem.indexOf(u8, plan.written(), "model_call_admission") != null;
                    try std.testing.expect(selective or (std.mem.eql(u8, case[0], "bbbbbb") and admission));
                }
            }
        }
    }
}

const std = @import("std");
const platform = @import("../store_path.zig");
const protocol = @import("../protocol.zig");
const schema = @import("schema.zig");
const sqlite = @import("sqlite.zig");
const store_testing = @import("testing.zig");
const store_core = @import("Store.zig");
const mysql_testing = @import("mysql_testing.zig");
const mysql_dialect_check = @import("mysql_dialect_check.zig");
const c = sqlite.c;
const Engine = store_testing.Engine;

pub const FormatSql = union(enum) {
    portable: Portable,
    per_engine: struct { sqlite: [:0]const u8, mysql: [:0]const u8 },

    pub fn neutral(comptime sql: [:0]const u8) FormatSql {
        return .{ .portable = Portable.of(sql) };
    }

    fn text(self: FormatSql, engine: Engine) [:0]const u8 {
        return switch (self) {
            .portable => |p| p.text,
            .per_engine => |p| if (engine == .mysql) p.mysql else p.sqlite,
        };
    }
};

pub const Portable = struct {
    text: [:0]const u8,

    pub fn of(comptime text: [:0]const u8) Portable {
        comptime {
            const refused = [_][]const u8{ "zeroblob", "randomblob", "unixepoch", "RANDOM_BYTES", "REPEAT(", "||", "`", "INSERT OR", "ON CONFLICT", "PRAGMA" };
            for (refused) |token| if (std.mem.indexOf(u8, text, token) != null)
                @compileError("history: portable format SQL uses the engine-only form " ++ token ++ "; use per_engine or a portable literal");
        }
        return .{ .text = text };
    }
};

pub const Start = struct {
    format: u32,
    sql: FormatSql = FormatSql.neutral(""),
    baseline_rows: bool = true,
};

pub const Built = struct {
    io: std.Io,
    engine: Engine,
    format: u32,
    raw: ?*c.sqlite3,
    upgraded: bool = false,
    baseline_only: bool,
    root_storage: [protocol.max_store_bytes]u8,
    root_len: usize,
    path_storage: [platform.max_database_path_bytes]u8,
    path_len: usize,

    pub fn root(self: *const Built) []const u8 {
        return self.root_storage[0..self.root_len];
    }

    pub fn path(self: *const Built) []const u8 {
        return self.path_storage[0..self.path_len];
    }

    pub fn exec(self: *Built, sql: [:0]const u8) !void {
        if (self.engine == .mysql) return mysql_dialect_check.historyLoad(sql, false);
        try sqlite.exec(self.raw orelse return error.HistoryClosed, sql);
    }

    pub fn storedFormat(self: *const Built) !u32 {
        if (self.engine == .mysql) return mysql_dialect_check.historyFormat();
        return @intCast(try sqlite.pragmaInt(self.raw orelse return error.HistoryClosed, "PRAGMA user_version"));
    }

    pub fn upgrade(self: *Built) !void {
        if (self.upgraded) return;
        switch (self.engine) {
            .sqlite => try schema.openExisting(self.io, self.raw orelse return error.HistoryClosed, self.root(), null, null),
            .mysql => {
                const migration = schema.mysqlMigrationFrom(self.format) orelse return error.StartFormatOutOfRange;
                if (migration.len > 0) try mysql_dialect_check.historyLoad(migration, false);
            },
        }
        self.upgraded = true;
    }

    pub fn deinit(self: *Built) void {
        if (self.raw) |raw| _ = c.sqlite3_close(raw);
        self.raw = null;
    }
};

fn stepsBelow(format: u32) []const schema.Migration {
    std.debug.assert(format >= schema.migration_baseline and format <= schema.schema_version);
    return schema.migrations[0 .. format - schema.migration_baseline];
}

pub fn build(io: std.Io, engine: Engine, tmp: *std.testing.TmpDir, start: *const Start) !Built {
    if (start.format < schema.migration_baseline or start.format > schema.schema_version) return error.StartFormatOutOfRange;
    var built: Built = .{
        .io = io,
        .engine = engine,
        .format = start.format,
        .raw = null,
        .baseline_only = start.baseline_rows and start.sql.text(.mysql).len == 0 and start.sql.text(.sqlite).len == 0,
        .root_storage = undefined,
        .root_len = 0,
        .path_storage = undefined,
        .path_len = 0,
    };
    built.root_len = try tmp.dir.realPath(io, &built.root_storage);
    built.path_len = (try std.fmt.bufPrint(&built.path_storage, "{s}/store.sqlite3", .{built.root()})).len;
    switch (engine) {
        .sqlite => try buildSqlite(&built, start),
        .mysql => try buildMysql(&built, start),
    }
    return built;
}

fn openSqliteFile(built: *Built) !void {
    var path_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
    var raw: ?*c.sqlite3 = null;
    if (c.sqlite3_open(try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{built.path()}, 0), &raw) != c.SQLITE_OK) {
        if (raw) |database| _ = c.sqlite3_close(database);
        return error.StoreOpenFailed;
    }
    built.raw = raw.?;
}

fn buildSqlite(built: *Built, start: *const Start) !void {
    try openSqliteFile(built);
    errdefer built.deinit();
    const database = built.raw.?;

    // Fixture setup writes a complete starting Store. Commit once before
    // testing the shipped migration on that Store.
    {
        try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON;BEGIN");
        errdefer sqlite.rollback(database);
        try sqlite.exec(database, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(database, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ schema.application_id, schema.migration_baseline }));
        try insertBaselineMeta(database, built.root());
        if (start.baseline_rows) try sqlite.exec(database, store_testing.baseline_rows);
        for (stepsBelow(start.format)) |step| for (step.sqlite) |statement| try sqlite.exec(database, statement);
        try setSqliteFormat(database, start.format);
        try sqlite.exec(database, "COMMIT");
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");

    try sqlite.exec(database, start.sql.text(.sqlite));
    try expectNoForeignKeyViolations(database);
}

fn setSqliteFormat(database: *c.sqlite3, format: u32) !void {
    var buffer: [256]u8 = undefined;
    try sqlite.exec(database, try std.fmt.bufPrintSentinel(&buffer, "PRAGMA user_version={d};UPDATE store_meta SET meta_value='{d}' WHERE meta_key='format'", .{ format, format }, 0));
}

fn buildMysql(built: *Built, start: *const Start) !void {
    try mysql_dialect_check.historyFrom(.{ .format = start.format, .seeded = start.baseline_rows }, built.root(), fillMysql);
    const rows = start.sql.text(.mysql);
    if (rows.len > 0) try mysql_dialect_check.historyLoad(rows, false);
}

fn fillMysql(loader: mysql_dialect_check.Loader, shape: mysql_dialect_check.Shape, selector: []const u8) !void {
    try loader.load(store_testing.baseline_mysql_ddl, false);

    var meta_buffer: [protocol.max_store_bytes + 256]u8 = undefined;
    try loader.load(try std.fmt.bufPrint(&meta_buffer, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','7'),('store_selector','{s}'),('format','{d}')", .{ selector, schema.migration_baseline }), false);
    if (shape.seeded) try loader.load(store_testing.baseline_rows, true);
    for (stepsBelow(shape.format)) |step| for (step.mysql) |statement| try loader.load(statement, true);

    var format_buffer: [256]u8 = undefined;
    try loader.load(try std.fmt.bufPrint(&format_buffer, "UPDATE store_meta SET meta_value='{d}' WHERE meta_key='format'", .{shape.format}), false);
}

fn insertBaselineMeta(database: *c.sqlite3, root: []const u8) !void {
    const statement = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','7'),('store_selector',?1),('format','51')");
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.bindText(statement, 1, root);
    try sqlite.expectDone(statement);
}

fn expectNoForeignKeyViolations(database: *c.sqlite3) !void {
    const statement = try sqlite.prepare(database, "PRAGMA foreign_key_check");
    defer _ = c.sqlite3_finalize(statement);
    switch (c.sqlite3_step(statement)) {
        c.SQLITE_DONE => {},
        c.SQLITE_ROW => return error.HistoryRowBreaksForeignKey,
        else => return error.StatementFailed,
    }
}

pub fn openAt(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir, io: std.Io, start: *const Start) !void {
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    var built = try build(io, case.engine, tmp, start);
    const built_ns = std.Io.Clock.awake.now(io).nanoseconds;
    errdefer built.deinit();
    try built.upgrade();
    const upgraded_ns = std.Io.Clock.awake.now(io).nanoseconds;
    built.deinit();
    switch (case.engine) {
        .sqlite => try store_testing.testingStore(case, storage, tmp, io),
        .mysql => {
            try mysql_testing.installBuiltFixture(io, mysql_dialect_check.historyDatabase());
            const installed_ns = std.Io.Clock.awake.now(io).nanoseconds;
            try openHistoryDatabase(case, storage, io, built.root());
            const opened_ns = std.Io.Clock.awake.now(io).nanoseconds;
            std.debug.print("\nHISTORY_PROFILE open {d} {d} {d} {d} {d} {d}\n", .{
                start.format,
                @intFromBool(case.rerun),
                built_ns - start_ns,
                upgraded_ns - built_ns,
                installed_ns - upgraded_ns,
                opened_ns - installed_ns,
            });
        },
    }
}

pub fn reopen(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir, io: std.Io) !void {
    switch (case.engine) {
        .sqlite => try store_testing.testingStore(case, storage, tmp, io),
        .mysql => {
            var root_storage: [protocol.max_store_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(io, &root_storage);
            try openHistoryDatabase(case, storage, io, root_storage[0..root_length]);
        },
    }
}

fn openHistoryDatabase(case: *const store_testing.Case, storage: *store_core.Store, io: std.Io, selector: []const u8) !void {
    try mysql_testing.openBuilt(storage, io, mysql_dialect_check.historyDatabase(), selector, .{});
    storage.engine.mysql.state.testing_drop_armed = case.rerun;
}

fn nextSqliteHistory(seed: *Built, format: u32) !void {
    const step = schema.migrations[format - schema.migration_baseline];
    const database = seed.raw.?;
    try sqlite.exec(database, "BEGIN");
    errdefer sqlite.rollback(database);
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try sqlite.exec(database, "COMMIT");
}

fn copySqliteHistory(seed: *const Built, tmp: *std.testing.TmpDir, format: u32) !Built {
    var copy = seed.*;
    copy.raw = null;
    copy.format = format;
    copy.root_len = try tmp.dir.realPath(copy.io, &copy.root_storage);
    copy.path_len = (try std.fmt.bufPrint(&copy.path_storage, "{s}/store.sqlite3", .{copy.root()})).len;
    try openSqliteFile(&copy);
    errdefer copy.deinit();

    const database = copy.raw.?;
    const backup = c.sqlite3_backup_init(database, "main", seed.raw.?, "main") orelse return error.SqliteBackupFailed;
    const copied = c.sqlite3_backup_step(backup, -1);
    if (c.sqlite3_backup_finish(backup) != c.SQLITE_OK or copied != c.SQLITE_DONE)
        return error.SqliteBackupFailed;

    {
        try sqlite.exec(database, "BEGIN");
        errdefer sqlite.rollback(database);
        const selector = try sqlite.prepare(database, "UPDATE store_meta SET meta_value=?1 WHERE meta_key='store_selector'");
        defer _ = c.sqlite3_finalize(selector);
        try sqlite.bindText(selector, 1, copy.root());
        try sqlite.expectDone(selector);
        // Prefixes after format 53 contain an ID. Each restored Store still
        // gets its own, as it would when replaying that migration in isolation.
        try sqlite.exec(database, "UPDATE store_meta SET meta_value=lower(hex(randomblob(16))) WHERE meta_key='store_id'");
        try setSqliteFormat(database, format);
        try sqlite.exec(database, "COMMIT");
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try expectNoForeignKeyViolations(database);
    return copy;
}

test "a Store built at every format from the baseline to the current one upgrades to a current Store" {
    const io = std.testing.io;
    {
        var seed_tmp = std.testing.tmpDir(.{});
        defer seed_tmp.cleanup();
        var seed = try build(io, .sqlite, &seed_tmp, &.{ .format = schema.migration_baseline });
        defer seed.deinit();
        // Build each prefix once. Only the copies receive per-format metadata
        // and run the full production upgrade.
        try sqlite.exec(seed.raw.?, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        var format: u32 = schema.migration_baseline;
        while (format <= schema.schema_version) : (format += 1) {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var built = try copySqliteHistory(&seed, &tmp, format);
            defer built.deinit();
            try std.testing.expectEqual(format, try built.storedFormat());
            try built.upgrade();
            try schema.openExisting(io, built.raw.?, built.root(), null, null);
            try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
            if (format < schema.schema_version) try nextSqliteHistory(&seed, format);
        }
    }
    if (try mysql_testing.available()) {
        var format: u32 = schema.migration_baseline;
        while (format <= schema.schema_version) : (format += 1) {
            if (format != schema.migration_baseline and format != schema.schema_version) continue;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const start: Start = .{ .format = format };
            var built = try build(io, .mysql, &tmp, &start);
            defer built.deinit();
            try std.testing.expectEqual(format, try built.storedFormat());
            try built.upgrade();
            try mysql_dialect_check.historyExpectUpgraded(built.root(), built.baseline_only);
            try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
        }
    }
}

test "build at a format reads only the shipped steps whose from is below that format" {
    var format: u32 = schema.migration_baseline;
    while (format <= schema.schema_version) : (format += 1) {
        const steps = stepsBelow(format);
        var below: usize = 0;
        for (schema.migrations) |step| {
            if (step.from < format) below += 1;
        }
        try std.testing.expectEqual(below, steps.len);
        for (steps) |step| try std.testing.expect(step.from < format);
        for (steps, 0..) |step, index| try std.testing.expectEqual(schema.migration_baseline + @as(u32, @intCast(index)), step.from);
    }
}

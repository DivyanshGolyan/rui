const std = @import("std");
const platform = @import("../store_path.zig");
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
            @setEvalBranchQuota(100_000);
            const refused = [_][]const u8{ "zeroblob", "randomblob", "unixepoch", "RANDOM_BYTES", "REPEAT(", "||", "`", "INSERT OR", "ON CONFLICT", "PRAGMA" };
            for (refused) |token| if (std.mem.indexOf(u8, text, token) != null)
                @compileError("old_store: portable format SQL uses the engine-only form " ++ token ++ "; use per_engine or a portable literal");
        }
        return .{ .text = text };
    }
};

pub const Start = struct {
    format: u32,
    sql: FormatSql = FormatSql.neutral(""),
    baseline_rows: bool = true,
    kept_constraints: bool = false,
};

pub const Built = struct {
    io: std.Io,
    engine: Engine,
    format: u32,
    raw: ?*c.sqlite3,
    upgraded: bool = false,
    baseline_only: bool,
    root_storage: [platform.max_bytes]u8,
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

    pub fn checkMailUpgradeGuards(self: *Built) !void {
        const mail_upgrade = @import("mail_upgrade.zig");
        const database = self.raw orelse return mysql_testing.checkMailUpgradeGuards();
        try sqlite.migrationHash(database, true);
        defer sqlite.migrationHash(database, false) catch unreachable;
        try self.exec("BEGIN EXCLUSIVE");
        defer sqlite.rollback(database);
        for (mail_upgrade.conversion.sqlite) |statement| self.exec(statement) catch |err| return mail_upgrade.failure(statement, err);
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

const constraint_drop_step = 99;

fn stepsBelow(format: u32) []const schema.Migration {
    std.debug.assert(format >= schema.migration_baseline and format <= schema.schema_version);
    return schema.migrations[0 .. format - schema.migration_baseline];
}

pub fn build(io: std.Io, engine: Engine, tmp: *std.testing.TmpDir, start: *const Start) !Built {
    if (start.format < schema.migration_baseline or start.format > schema.schema_version) return error.StartFormatOutOfRange;
    if (start.kept_constraints and (engine == .mysql or start.format <= constraint_drop_step)) return error.StartFormatOutOfRange;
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

    {
        try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON;BEGIN");
        errdefer sqlite.rollback(database);
        try sqlite.exec(database, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(database, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ schema.application_id, schema.migration_baseline }));
        try insertBaselineMeta(database, built.root());
        if (start.baseline_rows) try sqlite.exec(database, store_testing.baseline_rows);
        for (stepsBelow(start.format)) |step| {
            if (start.kept_constraints and step.from == constraint_drop_step) continue;
            try schema.applySqliteStep(database, step);
        }
        try setSqliteFormat(database, start.format);
        try sqlite.exec(database, "COMMIT");
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");

    try sqlite.exec(database, start.sql.text(.sqlite));
    try expectNoForeignKeyViolations(database);
}

fn setSqliteFormat(database: *c.sqlite3, format: u32) !void {
    var buffer: [256]u8 = undefined;
    try sqlite.exec(database, try std.fmt.bufPrintSentinel(&buffer, "PRAGMA user_version={d};", .{format}, 0));
    try sqlite.exec(database, try formatWrite(&buffer, format));
}

pub const store_row_format = schema.store_row_format;
const formatWrite = schema.formatWrite;

fn buildMysql(built: *Built, start: *const Start) !void {
    try mysql_dialect_check.historyFrom(.{ .format = start.format, .seeded = start.baseline_rows }, built.root(), fillMysql);
    const rows = start.sql.text(.mysql);
    if (rows.len > 0) try mysql_dialect_check.historyLoad(rows, false);
}

fn fillMysql(loader: mysql_dialect_check.Loader, shape: mysql_dialect_check.Shape, selector: []const u8) !void {
    try loader.load(store_testing.baseline_mysql_ddl, false);

    var meta_buffer: [platform.max_bytes + 256]u8 = undefined;
    try loader.load(try std.fmt.bufPrint(&meta_buffer, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','7'),('store_selector','{s}'),('format','{d}')", .{ selector, schema.migration_baseline }), false);
    if (shape.seeded) try loader.load(store_testing.baseline_rows, true);
    for (stepsBelow(shape.format)) |step| for (step.mysql) |statement| try loader.load(statement, true);

    var format_buffer: [256]u8 = undefined;
    try loader.load(try formatWrite(&format_buffer, shape.format), false);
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

pub fn openBeforeMail(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir) !void {
    try openAt(case, storage, tmp, std.testing.io, &.{ .format = 175, .baseline_rows = false });
}

pub fn openAt(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir, io: std.Io, start: *const Start) !void {
    const migrates = case.engine == .mysql and start.format < schema.schema_version;
    var built = try build(io, case.engine, tmp, start);
    if (migrates) {
        errdefer built.deinit();
        try built.upgrade();
    }
    try upgradeAndOpen(case, storage, tmp, &built);
}

fn upgradeAndOpen(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir, built: *Built) !void {
    const io = built.io;
    errdefer built.deinit();
    try built.upgrade();
    built.deinit();
    switch (case.engine) {
        .sqlite => try store_testing.testingStore(case, storage, tmp, io),
        .mysql => {
            try mysql_testing.installBuiltFixture(io, mysql_dialect_check.historyDatabase());
            try openHistoryDatabase(storage, io, built.root());
        },
    }
}

pub fn reopen(case: *const store_testing.Case, storage: *store_core.Store, tmp: *std.testing.TmpDir, io: std.Io) !void {
    switch (case.engine) {
        .sqlite => try store_testing.testingStore(case, storage, tmp, io),
        .mysql => {
            var root_storage: [platform.max_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(io, &root_storage);
            try openHistoryDatabase(storage, io, root_storage[0..root_length]);
        },
    }
}

fn openHistoryDatabase(storage: *store_core.Store, io: std.Io, selector: []const u8) !void {
    try store_testing.openMysqlDatabase(storage, io, mysql_dialect_check.historyDatabase(), selector, .{});
}

fn nextSqliteHistory(seed: *Built, format: u32) !void {
    const step = schema.migrations[format - schema.migration_baseline];
    const database = seed.raw.?;
    try sqlite.exec(database, "BEGIN");
    errdefer sqlite.rollback(database);
    try schema.applySqliteStep(database, step);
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
        const row = format >= store_row_format;
        const selector = try sqlite.prepare(database, if (row) "UPDATE store SET store_selector=?1" else "UPDATE store_meta SET meta_value=?1 WHERE meta_key='store_selector'");
        defer _ = c.sqlite3_finalize(selector);
        try sqlite.bindText(selector, 1, copy.root());
        try sqlite.expectDone(selector);
        try sqlite.exec(database, if (row) "UPDATE store SET store_id=lower(hex(randomblob(16)))" else "UPDATE store_meta SET meta_value=lower(hex(randomblob(16))) WHERE meta_key='store_id'");
        try setSqliteFormat(database, format);
        try sqlite.exec(database, "COMMIT");
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try expectNoForeignKeyViolations(database);
    return copy;
}

test "schema 172 preserves prior sessions without inventing failure facts" {
    try store_testing.forEachEngine(struct {
        fn priorSession(engine: Engine, tmp: *std.testing.TmpDir, format: u32) !Built {
            const seed = if (engine == .mysql) @as(u32, 166) else format;
            var built = try build(std.testing.io, engine, tmp, &.{ .format = seed });
            errdefer built.deinit();
            if (format != seed) {
                for (stepsBelow(format)[stepsBelow(seed).len..]) |step| {
                    for (step.mysql) |statement| try mysql_dialect_check.historyLoad(statement, true);
                }
                var buffer: [256]u8 = undefined;
                try built.exec(try formatWrite(&buffer, format));
            }
            built.format = try built.storedFormat();
            try std.testing.expectEqual(format, built.format);
            return built;
        }

        fn run(case: *store_testing.Case) !void {
            for ([_]u32{ 166, 167, 168, 169, 170, 171 }) |format| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                var built = try priorSession(case.engine, &tmp, format);
                try upgradeAndOpen(case, &storage, &tmp, &built);
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(schema.schema_version, try store_testing.queryU64(&storage, "SELECT format FROM store WHERE slot=1", .{}));
                const api = @import("../diagnostic_read.zig");
                var request: api.Request = .{};
                try request.session.set("d8mv7p");
                var page: api.Page = undefined;
                try storage.readDiagnostics(&request, &page);
                try std.testing.expectEqual(0, page.count);
                try std.testing.expect(page.next == null);
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM failure_fact", .{}));
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND created_seq=1", .{}));
            }
        }
    }.run);
}

test "schema 165 migrates only missing ending effects in sender position order" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const start: Start = comptime blk: {
                @setEvalBranchQuota(100_000);
                break :blk .{ .format = 164, .sql = FormatSql.neutral(
                    "UPDATE session SET parent_ref='brhkcj' WHERE session_ref='d8mv7p';" ++
                        "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref='brhkcj';" ++
                        "UPDATE turn SET outcome_code='completed',outcome_content_id=5,outcome_position=5,outcome_at=1793781720 WHERE turn_id=2;" ++
                        "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at) VALUES(3,'brhkcj',2,2,3,'completed',5,7,1793781720);" ++
                        "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,suppress_message,applied_at,outcome) VALUES" ++
                        "(101,'brhkcj','d8mv7p','ending',1,6,0,0,0,NULL)," ++
                        "(102,'rhvzwc','d8mv7p','ending',1,NULL,NULL,0,0,NULL)," ++
                        "(103,'rhvzwc','brhkcj','ending',2,NULL,0,1,0,NULL)," ++
                        "(104,'rhvzwc','brhkcj','ending',3,NULL,1,0,0,NULL)," ++
                        "(105,'brhkcj','d8mv7p','approval',1,NULL,NULL,0,0,NULL)," ++
                        "(106,'brhkcj','d8mv7p','ending',4,4,1,0,123,'applied');" ++
                        "UPDATE session_inbox SET created_at=121,updated_at=123 WHERE inbox_id=106;",
                ) };
            };
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const count = store_testing.queryU64;
            try std.testing.expectEqual(@as(u64, 3), try count(&storage, "SELECT count(*) FROM session WHERE (created_seq=1 AND parent_birth=2) OR (created_seq=2 AND parent_birth=3) OR (created_seq=3 AND parent_birth IS NULL)", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE sender_ref='d8mv7p' AND sender_birth=1 AND target_ref='brhkcj' AND target_birth=2 AND kind='input' AND delivered IS NULL", .{}));
            try std.testing.expectEqual(3, try count(&storage, "SELECT count(*) FROM session_mail WHERE sender_ref='brhkcj' AND sender_birth=2 AND target_ref='rhvzwc' AND target_birth=3 AND delivered IS NULL AND kind IN ('ending','event')", .{}));
            try std.testing.expectEqual(@as(u64, 2), try count(&storage, "SELECT count(*) FROM session_inbox", .{}));
            try std.testing.expectEqual(@as(u64, 2), try count(&storage, "SELECT count(*) FROM session_inbox WHERE (target_ref='brhkcj' AND source_id=1 AND position=6) OR (source_id=4 AND position=4 AND created_at=121 AND updated_at=123)", .{}));
        }
    }.run);
}

test "the imported owner step keeps a tool record's app policy" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const forms: []const bool = if (case.engine == .sqlite) &.{ false, true } else &.{false};
            for (forms) |kept_constraints| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 112, .kept_constraints = kept_constraints, .sql = FormatSql.neutral(
                    "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(7,'deploy','','app','','safe',2,60000,1,1)",
                ) });
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_record WHERE tool_record_id=7 AND owner='app' AND replay='safe' AND restart_limit=2 AND wait_ms=60000", .{}));
            }
        }
    }.run);
}

test "format 106 preserves bound and queued Messages and replays the queued receipt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            @setEvalBranchQuota(10_000);
            const start: Start = .{ .format = 105, .sql = FormatSql.neutral(
                "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,accepted,code,revision,created,command_seq) " ++
                    "VALUES('pending-105',2,'d8mv7p',X'd695926b9d2e8e006f67264ef1e4911c8078fa662bbfed9e66d662055fcf4143',2,1,'',0,0,10);" ++
                    "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                    "VALUES(3,'d8mv7p','pending-105',2,6,1793781800,1);UPDATE session SET next_position=7 WHERE session_ref='d8mv7p'",
            ) };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission a JOIN turn t ON t.turn_id=a.turn_id AND t.first_admission_id=a.admission_id WHERE a.retry_turn_id IS NULL AND t.session_ref=a.session_ref", .{}));
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE turn_id IS NULL AND retry_turn_id IS NULL AND admitted_at=1793781800 AND admission_position=6", .{}));
            var message: @import("../wire_request.zig").MessageCommand = .{};
            try message.key.set("pending-105");
            try message.session.set("d8mv7p");
            message.text = try @import("tests.zig").testingBytesContent(&tmp, "replayed", "input");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const reply = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(reply == .accepted and reply.accepted.replayed);
            try std.testing.expectEqual(@as(u64, 3), reply.accepted.admission_id);
            try std.testing.expectEqualStrings("d8mv7p", reply.accepted.session.slice());
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
        }
    }.run);
}

const before_identity_mark: u32 = blk: {
    @setEvalBranchQuota(100_000);
    const migrations = @import("migrations.zig");
    for (migrations.steps, 0..) |step, index| {
        if (step.sqlite.len != 0 and std.mem.startsWith(u8, step.sqlite[0], "CREATE TABLE identity_mark(")) break :blk migrations.baseline + index;
    }
    @compileError("no step creates identity_mark");
};

fn expectMarksAtRows(storage: *store_core.Store) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM store", .{}));
    try std.testing.expect(try store_testing.queryU64(storage, "SELECT content_id_mark FROM store_lane", .{}) != 0);
    inline for (schema.issued_identities) |issued| try std.testing.expectEqual(
        try store_testing.queryU64(storage, "SELECT coalesce(max(" ++ issued.column ++ "),0) FROM " ++ issued.table, .{}),
        try store_testing.queryU64(storage, "SELECT " ++ comptime issued.mark() ++ " FROM store_lane WHERE lane=0", .{}),
    );
}

test "a Store from before identity_mark marks each identity at its table's highest row when it first opens" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &.{ .format = before_identity_mark });
            defer storage.close() catch unreachable;
            try expectMarksAtRows(&storage);
        }
    }.run);
}

test "the store row keeps each single-row table's facts from the format before it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [platform.max_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
            const facts = "DELETE FROM store_meta WHERE meta_key='store_id';INSERT INTO store_meta(meta_key,meta_value) VALUES('store_id','0123456789abcdef0123456789abcdef');" ++
                "INSERT INTO identity_mark(slot,turn_id,operation_id,action_id,content_id,created_seq,command_seq,admission_id,tool_record_id,tool_set_id,forward_id) VALUES(1,0,0,0,1000000,0,0,0,0,0,0);" ++
                "INSERT INTO model_catalog_source(slot,etag,generation,fetched_at) VALUES(1,'v1',3,1793781800);";
            const start: Start = .{ .format = store_row_format - 1, .sql = .{ .per_engine = .{
                .sqlite = facts ++ "UPDATE corpus_checkpoint SET generation='0123456789abcdef0123456789abcdef',skipping=1",
                .mysql = facts ++ "INSERT INTO store_owner(owner_key,epoch,commit_seq) VALUES(1,7,9)",
            } } };
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, schema.schema_version), try store_testing.queryU64(&storage, "SELECT format FROM store", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE store_id='0123456789abcdef0123456789abcdef' AND store_selector=?1", .{root}));
            try std.testing.expect(try store_testing.queryU64(&storage, "SELECT content_id_mark FROM store_lane", .{}) >= 1000000);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id BETWEEN 1000 AND 1000000", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE catalog_etag IS NULL AND catalog_generation=3 AND catalog_fetched_at=1793781800", .{}));
            try std.testing.expect(try storage.readModelCatalogSource() != null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store s JOIN tool_set t ON t.tool_set_id=s.host_tool_set_id", .{}));
            switch (case.engine) {
                .sqlite => try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM store WHERE corpus_generation='0123456789abcdef0123456789abcdef' AND corpus_skipping=1 AND corpus_indexed IS NOT NULL", .{})),
                .mysql => try std.testing.expectEqual(@as(u64, 8), try store_testing.queryU64(&storage, "SELECT epoch FROM store", .{})),
            }
        }
    }.run);
}

test "the longest model a revision may hold survive the step that bounds them" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const model = @as([256]u8, @splat('m'));
            const start: Start = .{ .format = 194, .sql = .neutral("UPDATE session_revision SET model='" ++ model ++ "'") };
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const revisions = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{});
            try std.testing.expect(revisions > 0);
            try std.testing.expectEqual(revisions, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE model=?1", .{@as([]const u8, &model)}));
        }
    }.run);
}

test "format 184 resumes index removal after a partial run with generated names" {
    if (!try mysql_testing.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var built = try build(std.testing.io, .mysql, &tmp, &.{ .format = 184 });
    defer built.deinit();
    try built.exec("ALTER TABLE turn RENAME INDEX first_admission_id TO `other``name`");
    const step = schema.migrations[184 - schema.migration_baseline];
    for (step.mysql[0 .. step.mysql.len / 2]) |statement| try built.exec(statement);
    try std.testing.expectEqual(184, try built.storedFormat());
    try built.exec(comptime schema.mysqlMigration(184));
    try built.upgrade();
    try mysql_dialect_check.historyExpectUpgraded(built.root(), true);
}

test "a MySQL upgrade interrupted during index removal resumes from its saved format" {
    if (!try mysql_testing.available()) return error.SkipZigTest;
    const drops_from = 184;
    const step = schema.migrations[drops_from - schema.migration_baseline];
    var ran: usize = 0;
    for (step.mysql[0 .. step.mysql.len / 2]) |statement| ran += statement.len + ";\n".len;
    for ([_]u32{ schema.migration_baseline, drops_from - 1 }) |from| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try build(std.testing.io, .mysql, &tmp, &.{ .format = from });
        defer built.deinit();
        const script = schema.mysqlMigrationFrom(from).?;
        const drops = std.mem.indexOf(u8, script, comptime schema.mysqlMigration(drops_from)).?;
        try mysql_dialect_check.historyLoad(script[0 .. drops + ran], false);
        try std.testing.expectEqual(drops_from, try built.storedFormat());
        built.format = try built.storedFormat();
        try built.upgrade();
        try mysql_dialect_check.historyExpectUpgraded(built.root(), true);
        try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
    }
}

test "a MySQL upgrade interrupted after any statement of the newest step finishes it" {
    if (!try mysql_testing.available()) return error.SkipZigTest;
    const from = schema.schema_version - 1;
    const step = schema.migrations[from - schema.migration_baseline];
    for (0..step.mysql.len + 1) |ran| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try build(std.testing.io, .mysql, &tmp, &.{ .format = from });
        defer built.deinit();
        for (step.mysql[0..ran]) |statement| try built.exec(statement);
        try built.upgrade();
        try mysql_dialect_check.historyExpectUpgraded(built.root(), true);
        try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
    }
}

test "a revision saved with codec options is still refused after the unread schema drop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |damaged| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                var built = try build(std.testing.io, case.engine, &tmp, &.{ .format = 186 });
                if (damaged) try built.exec("UPDATE session_revision SET codec_options=x'00'");
                try upgradeAndOpen(case, &storage, &tmp, &built);
                defer storage.close() catch unreachable;
                const revisions = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{});
                try std.testing.expect(revisions > 0);
                try std.testing.expectEqual(if (damaged) revisions else 0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE codec='unsupported'", .{}));
            }
        }
    }.run);
}

fn everySqliteFormatUpgrades(comptime form: schema.Form) !void {
    const io = std.testing.io;
    var seed_tmp = std.testing.tmpDir(.{});
    defer seed_tmp.cleanup();
    const first = if (form == .plain) schema.migration_baseline else constraint_drop_step + 1;
    var seed = try build(io, .sqlite, &seed_tmp, &.{ .format = first, .kept_constraints = form == .strict });
    defer seed.deinit();
    try sqlite.exec(seed.raw.?, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    var format: u32 = first;
    while (format <= schema.schema_version) : (format += 1) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var built = try copySqliteHistory(&seed, &tmp, format);
        defer built.deinit();
        try std.testing.expectEqual(format, try built.storedFormat());
        try built.upgrade();
        try schema.openExisting(io, built.raw.?, built.root(), null, null);
        try schema.validateObjects(built.raw.?, form, true);
        try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
        if (format < schema.schema_version) try nextSqliteHistory(&seed, format);
    }
}

test "a SQLite Store built at every format from the baseline to the current one upgrades to a current Store" {
    try everySqliteFormatUpgrades(.plain);
}

test "a strict SQLite Store built at every format it exists in upgrades to a current Store" {
    try everySqliteFormatUpgrades(.strict);
}

test "a MySQL Store built at the baseline and the two newest formats upgrades to a current Store" {
    if (!try mysql_testing.available()) return error.SkipZigTest;
    for ([_]u32{ schema.migration_baseline, schema.schema_version - 1, schema.schema_version }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const start: Start = .{ .format = format };
        var built = try build(std.testing.io, .mysql, &tmp, &start);
        defer built.deinit();
        try std.testing.expectEqual(format, try built.storedFormat());
        try built.upgrade();
        try mysql_dialect_check.historyExpectUpgraded(built.root(), built.baseline_only);
        try std.testing.expectEqual(schema.schema_version, try built.storedFormat());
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

test "outbox upgrade preserves legacy mail and leaves existing Actions unclaimed" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const start: Start = comptime blk: {
                @setEvalBranchQuota(50_000);
                break :blk .{ .format = 167, .sql = FormatSql.neutral(
                    "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind,answer,created_at,updated_at) VALUES" ++
                        "('d8mv7p',1,'brhkcj',2,1,'d8mv7p',1,5,'stop',1,120,121)," ++
                        "('d8mv7p',1,'brhkcj',2,2,'d8mv7p',1,6,'stop',NULL,122,123);" ++
                        "UPDATE action_operation SET resolution_code='denied',resolution_content_id=5,acceptance_position=6,resolved_at=1793781721 WHERE action_id=2;",
                ) };
            };
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const count = store_testing.queryU64;
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_received WHERE through_id=1", .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM pending_child_result", .{}));
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id IS NULL AND " ++
                "((action_id=1 AND authorized=1 AND resolution_code IS NULL) OR (action_id=2 AND resolution_code='denied'))", .{}));
            try store_testing.drainPeerMail(&storage);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE target_ref='brhkcj' AND kind='stop' AND delivered=1", .{}));
        }
    }.run);
}

test "schema 174 migration backfills births and publishes above installed rows and lane marks" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]Start{
                .{ .format = 173, .sql = FormatSql.neutral("UPDATE store_lane SET created_seq_mark=1") },
                .{ .format = 173, .sql = FormatSql.neutral("UPDATE store_lane SET created_seq_mark=37") },
            }, [_]u64{ 3, 37 }) |start, high| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try openAt(case, &storage, &tmp, std.testing.io, &start);
                defer storage.close() catch unreachable;
                const count = store_testing.queryU64;
                try std.testing.expectEqual(3, try count(&storage, "SELECT count(*) FROM session WHERE birth_id=created_seq", .{}));
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM birth_reservation", .{}));
                try std.testing.expectEqual(high, try count(&storage, "SELECT last_seq FROM session_publication WHERE slot=1", .{}));
                const next = try store_testing.configureTestSession(&storage, "after-birth-migration");
                try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session s JOIN session_origin o ON o.birth_id=s.birth_id WHERE s.session_ref=?1 AND s.birth_id=?2 AND s.created_seq=?2 AND o.workspace_key=?2", .{ next.slice(), high + 1 }));
            }
        }
    }.run);
}

test "schema 179 copies active OpenAI facts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const catalog = @import("../model_catalog.zig");
            const other = for (catalog.shipped) |entry| {
                if (!std.mem.eql(u8, entry.provider, "openai")) break entry;
            } else return error.TestUnexpectedResult;
            const need: catalog.Selection = .{ .providers = &.{"openai"}, .keys = &.{other.key()} };
            const start: Start = .{ .format = 178, .sql = FormatSql.neutral(
                "UPDATE store SET catalog_generation=7,catalog_etag='old',catalog_fetched_at=100 WHERE slot=1;" ++
                    "INSERT INTO model_fact(model_id,context_window,output_limit,efforts,openai_listed,generation,created_at,updated_at) VALUES" ++
                    "('kept',101,17,2,1,7,90,95),('gpt-6.1-sol',111,19,4,0,7,90,95),('stale',222,23,1,1,6,80,85)",
            ) };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const source = (try storage.readModelCatalogSource()).?;
            try std.testing.expectEqual(7, source.generation);
            try std.testing.expectEqual(100, source.fetched_at);
            try std.testing.expectEqualStrings("openai", source.scope.?.slice());
            try std.testing.expect(source.etag == null and source.origin == null);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM provider_model_fact", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM provider_model_fact WHERE created_at=90 AND updated_at=95", .{}));
            const fact = (try storage.modelFact(.{ .provider = "openai", .id = "kept" })).?;
            try std.testing.expectEqual(7, fact.generation);
            try std.testing.expectEqual(101, fact.context_window.?);
            try std.testing.expectEqual(17, fact.output_limit.?);
            try std.testing.expectEqual(2, fact.efforts);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const entries = try storage.readModelCatalog(arena.allocator(), need);
            try std.testing.expectEqual(2, entries.len);
            const active = catalog.forProvider(entries, "openai");
            try std.testing.expectEqual(1, active.len);
            try std.testing.expectEqualStrings("kept", active[0].id);
            try std.testing.expectEqualDeep(other, catalog.forProvider(entries, other.provider)[0]);
            try storage.saveModelFacts(&.{}, null, null);
            const refreshed = (try storage.readModelCatalogSource()).?;
            try std.testing.expectEqual(8, refreshed.generation);
            try std.testing.expect(refreshed.scope == null);
            try std.testing.expectEqual(0, (try storage.readModelCatalog(arena.allocator(), need)).len);
        }
    }.run);
}

test "schema 179 distinguishes missing and empty catalogs from a generation with only unproven owners" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const catalog = @import("../model_catalog.zig");
            const stale = "INSERT INTO model_fact(model_id,efforts,openai_listed,generation) VALUES('stale',0,1,1);";
            const publish = "UPDATE store SET catalog_generation=2,catalog_etag='old',catalog_fetched_at=101 WHERE slot=1;";
            const unproven = "INSERT INTO model_fact(model_id,efforts,openai_listed,generation) VALUES('other',0,0,2)";
            const Legacy = struct { sql: FormatSql, expected: enum { missing, empty, partial } };
            for ([_]Legacy{
                .{ .sql = FormatSql.neutral(stale), .expected = .missing },
                .{ .sql = FormatSql.neutral(stale ++ publish), .expected = .empty },
                .{ .sql = FormatSql.neutral(stale ++ publish ++ unproven), .expected = .partial },
            }) |legacy| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 178, .sql = legacy.sql });
                defer storage.close() catch unreachable;
                const source = try storage.readModelCatalogSource();
                switch (legacy.expected) {
                    .missing => try std.testing.expect(source == null),
                    .empty => try std.testing.expect(source.?.scope == null),
                    .partial => try std.testing.expectEqualStrings("openai", source.?.scope.?.slice()),
                }
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM provider_model_fact", .{}));
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const entries = try storage.readModelCatalog(arena.allocator(), .{ .providers = &.{"openai"} });
                if (legacy.expected == .missing) {
                    try std.testing.expectEqualDeep(catalog.forProvider(catalog.shipped, "openai"), entries);
                } else try std.testing.expectEqual(0, entries.len);
            }
        }
    }.run);
}

test "schema 200 moves the exact Workspace with its birth when publication order differs" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            const start: Start = .{ .format = 199, .sql = .neutral("UPDATE session SET birth_id=42,workspace='/old/absent',workspace_digest=X'b6de231139ab33a154fc246d3ee185909ace64f828391fff0b565c37fa9ecc74',workspace_key=2 WHERE session_ref='brhkcj'") };
            try openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const observed = try storage.inspectSessionForTesting("brhkcj");
            try std.testing.expect(observed.found);
            try std.testing.expectEqualStrings("/old/absent", observed.workspace.slice());
            try std.testing.expectEqual(3, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_origin", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_origin WHERE birth_id=42 AND created_seq=2 AND workspace='/old/absent' AND workspace_digest=X'b6de231139ab33a154fc246d3ee185909ace64f828391fff0b565c37fa9ecc74' AND workspace_key=2", .{}));
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_origin WHERE workspace='/home/user/rui-pr6d' AND workspace_key=1", .{}));
        }
    }.run);
}

test "Action handoff migration leaves earlier approvals and attempts unconfirmed" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const forms: []const bool = if (case.engine == .sqlite) &.{ false, true } else &.{false};
            for (forms) |kept_constraints| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 200, .kept_constraints = kept_constraints, .sql = FormatSql.neutral(
                    "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1793781721,attempt_timeout_ms=1000 WHERE action_id=1",
                ) });
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE handed_off=0 AND resolved_at IS NULL", .{}));
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND attempt_ordinal=1 AND attempt_at=1793781721", .{}));
            }
        }
    }.run);
}

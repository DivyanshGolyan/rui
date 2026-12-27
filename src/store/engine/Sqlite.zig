const std = @import("std");
const store_path = @import("../../store_path.zig");
const provider_route = @import("../../provider_route.zig");
const content_string = @import("../../content_string.zig");
const change_ring = @import("../../change_ring.zig");
const engine = @import("../engine.zig");
const rsql = @import("../rsql.zig");
const meter = @import("../work_meter.zig");
const store_schema = @import("../schema.zig");
const sqlite = @import("../sqlite.zig");
const api = @import("../../session_search.zig");
const search_cursor = @import("../../session_search_cursor.zig");
const corpus_window = @import("../../corpus_window.zig");
const pages = @import("../../os/pages.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const store_core = @import("../Store.zig");
const c = sqlite.c;
const Control = engine.Control;
const Failure = engine.Failure;
const Statement = engine.Statement;

const Sqlite = @This();

const max_result_columns = 72;
const expr_depth_and_cursor_limit = 256;

const column_limit = blk: {
    @setEvalBranchQuota(2_000);
    var widest: usize = max_result_columns;
    for (store_schema.tables) |table| {
        if (!table.engines.on(.sqlite)) continue;
        var columns: usize = 0;
        for (table.columns) |column| {
            if (column.engines.on(.sqlite)) columns += 1;
        }
        widest = @max(widest, columns);
    }
    break :blk @as(c_int, @intCast(widest));
};

pub const Database = *c.sqlite3;

database: Database,
statements: sqlite.StatementCache = .{},
read_blob: ContentBlob = .{},

pub const ContentBlob = struct {
    handle: ?*c.sqlite3_blob = null,
    content_id: i64 = 0,

    pub fn close(self: *ContentBlob) void {
        if (self.handle) |handle| _ = c.sqlite3_blob_close(handle);
        self.* = .{};
    }
};

pub const ContentSink = struct {
    blob: *c.sqlite3_blob,

    pub fn write(sink: ContentSink, bytes: []const u8, offset: u64) error{ ContentWriteFailed, ContentTooLarge }!void {
        if (offset > std.math.maxInt(c_int)) return error.ContentTooLarge;
        if (c.sqlite3_blob_write(sink.blob, bytes.ptr, @intCast(bytes.len), @intCast(offset)) != c.SQLITE_OK) return error.ContentWriteFailed;
    }

    pub fn close(sink: ContentSink) void {
        _ = c.sqlite3_blob_close(sink.blob);
    }
};

pub noinline fn open(io: std.Io, database_path: []const u8, selector: []const u8, options: store_core.OpenOptions) !Sqlite {
    if (options.cache_kib == 0 or options.cache_kib > 4096) return error.InvalidSqliteCacheSize;
    if (c.sqlite3_hard_heap_limit64(@intCast(sqlite.sqlite_heap_bytes)) < 0) {
        return error.SqliteHeapLimitConfigurationFailed;
    }
    errdefer _ = c.sqlite3_hard_heap_limit64(0);

    const existing = blk: {
        const stat = std.Io.Dir.cwd().statFile(io, database_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        if (stat.kind != .file) return error.InvalidStoreDatabase;
        break :blk stat.size != 0;
    };

    var path_buffer: [store_path.max_database_path_bytes + 1:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{database_path}, 0);
    var database: ?*c.sqlite3 = null;
    const open_result = c.sqlite3_open_v2(
        path,
        &database,
        c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX,
        null,
    );
    if (open_result != c.SQLITE_OK) {
        if (database) |db| _ = c.sqlite3_close(db);
        return error.StoreOpenFailed;
    }
    errdefer {
        if (database) |db| _ = c.sqlite3_close(db);
    }

    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_LENGTH, @intCast(content_string.max_bytes + 4096));
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_SQL_LENGTH, rsql.max_sql_bytes);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_COLUMN, column_limit);
    // SQLite 3.54: SQLITE_LIMIT_EXPR_DEPTH also counts a statement's open cursors.
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_EXPR_DEPTH, expr_depth_and_cursor_limit);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_COMPOUND_SELECT, rsql.max_compound_terms);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_FUNCTION_ARG, 16);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_VARIABLE_NUMBER, rsql.max_parameters);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_TRIGGER_DEPTH, 0);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 4096);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_ATTACHED, 0);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_WORKER_THREADS, 0);
    try sqlite.dbConfig(database.?, c.SQLITE_DBCONFIG_DEFENSIVE, 1);
    try sqlite.dbConfig(database.?, c.SQLITE_DBCONFIG_TRUSTED_SCHEMA, 0);
    try sqlite.dbConfig(database.?, c.SQLITE_DBCONFIG_ENABLE_QPSG, 1);
    try sqlite.exec(database.?, "PRAGMA locking_mode=EXCLUSIVE");
    if (existing) {
        if (options.found_schema_version) |found| found.* = try sqlite.pragmaInt(database.?, "PRAGMA user_version");
        try store_schema.openExisting(io, database.?, selector, options.identity_mismatch, options.migration_notice);
    }
    try sqlite.exec(database.?, "PRAGMA busy_timeout=0");
    try sqlite.exec(database.?, "PRAGMA foreign_keys=ON");
    try sqlite.exec(database.?, "PRAGMA mmap_size=0");
    try sqlite.exec(database.?, "PRAGMA temp_store=FILE");
    var cache_size_buffer: [64:0]u8 = undefined;
    const cache_size = try std.fmt.bufPrintSentinel(&cache_size_buffer, "PRAGMA cache_size=-{d}", .{options.cache_kib}, 0);
    try sqlite.exec(database.?, cache_size);
    try sqlite.exec(database.?, if (options.cache_spill) "PRAGMA cache_spill=ON" else "PRAGMA cache_spill=OFF");
    try sqlite.exec(database.?, "PRAGMA synchronous=NORMAL");
    if (@import("os").full_fsync) try sqlite.exec(database.?, "PRAGMA fullfsync=ON");
    const journal_mode = sqlite.diagnosticTextPragma(database.?, "PRAGMA journal_mode=WAL") orelse return error.StoreJournalModeFailed;
    if (!std.mem.eql(u8, journal_mode.slice(), "wal")) return error.StoreJournalModeFailed;
    try sqlite.exec(database.?, "PRAGMA wal_autocheckpoint=" ++ std.fmt.comptimePrint("{d}", .{checkpoint_frames}));
    try sqlite.exec(database.?, "PRAGMA journal_size_limit=" ++ std.fmt.comptimePrint("{d}", .{wal_size_limit}));
    if (!existing) try store_schema.bootstrap(database.?, selector);
    const sender_sweep = "UPDATE action_operation SET sender_handle=NULL WHERE sender_handle IS NOT NULL";
    if (@import("builtin").is_test) @import("../mysql_dialect_check.zig").shadowPrepare(comptime rsql.render(.mysql, sender_sweep));
    try sqlite.exec(database.?, comptime portable(sender_sweep));

    if (@import("builtin").is_test) try sqlite.createTouchOracleForTesting(database.?);
    return .{ .database = database.? };
}

pub const checkpoint_frames = 64 * 1024 * 1024 / page_bytes;
pub const wal_size_limit = (checkpoint_frames + checkpoint_frames / 4) * (page_bytes + wal_frame_header_bytes) + wal_header_bytes;
const page_bytes = 4096;
const wal_frame_header_bytes = 24;
const wal_header_bytes = 32;

pub fn abandon(self: *const Sqlite) void {
    _ = c.sqlite3_close(self.database);
    _ = c.sqlite3_hard_heap_limit64(0);
}

pub fn serve(self: *Sqlite, served: *provider_route.Served, gate: *const @import("../../connection_pause.zig").Gate) error{StoreOpenFailed}!void {
    if (c.sqlite3_create_function_v2(self.database, "rui_served", 1, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC, served, sqlite.servedFunction, null, null, null) != c.SQLITE_OK)
        return error.StoreOpenFailed;
    if (c.sqlite3_create_function_v2(self.database, "rui_catalog_provider", 1, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC, served, sqlite.catalogProviderFunction, null, null, null) != c.SQLITE_OK)
        return error.StoreOpenFailed;
    // SQLite: a SQLITE_DETERMINISTIC function may be answered once per statement.
    if (c.sqlite3_create_function_v2(self.database, "rui_admits", 1, c.SQLITE_UTF8, @constCast(gate), sqlite.admitsFunction, null, null, null) != c.SQLITE_OK)
        return error.StoreOpenFailed;
}

pub fn prepareRollback(self: *Sqlite) !void {
    _ = try controlStatement(self, .rollback);
    _ = try controlStatement(self, .rollback_to);
    _ = try controlStatement(self, .release);
}

pub fn close(self: *Sqlite) error{StoreCloseFailed}!void {
    self.statements.deinit();
    const close_result = c.sqlite3_close(self.database);
    if (close_result != c.SQLITE_OK) return error.StoreCloseFailed;
    _ = c.sqlite3_hard_heap_limit64(0);
}

pub fn releaseEntry(self: *Sqlite) void {
    self.read_blob.close();
    if (@import("builtin").is_test) self.statements.assertIdle();
}

pub fn releaseUnusedMemory(self: *Sqlite, comptime statements: anytype) void {
    inline for (statements) |S| self.statements.remove(S.sql);
    _ = c.sqlite3_db_release_memory(self.database);
}

pub fn cacheBytes(self: *Sqlite) ?u64 {
    var used: c_int = 0;
    var ignored: c_int = 0;
    if (c.sqlite3_db_status(self.database, c.SQLITE_DBSTATUS_CACHE_USED, &used, &ignored, 0) != c.SQLITE_OK or used < 0) return null;
    return @intCast(used);
}

pub fn diagnostic(self: *Sqlite) store_core.SqliteDiagnostic {
    var result: store_core.SqliteDiagnostic = .{};
    var current: c.sqlite3_int64 = 0;
    var highwater: c.sqlite3_int64 = 0;
    if (c.sqlite3_status64(c.SQLITE_STATUS_MEMORY_USED, &current, &highwater, 0) == c.SQLITE_OK and
        current >= 0 and highwater >= 0)
    {
        result.process_memory_current_bytes = @intCast(current);
        result.process_memory_highwater_bytes = @intCast(highwater);
    }

    result.cache_used_bytes = self.cacheBytes();
    var unused_highwater: c_int = 0;
    var spills: c_int = 0;
    if (c.sqlite3_db_status(
        self.database,
        c.SQLITE_DBSTATUS_CACHE_SPILL,
        &spills,
        &unused_highwater,
        0,
    ) == c.SQLITE_OK and spills >= 0) {
        result.cache_spills = @intCast(spills);
    }

    const hard_heap_limit = c.sqlite3_hard_heap_limit64(-1);
    if (hard_heap_limit >= 0) result.hard_heap_limit_bytes = @intCast(hard_heap_limit);
    result.page_size_bytes = sqlite.diagnosticUnsignedPragma(self.database, "PRAGMA page_size");
    result.cache_size_setting = sqlite.diagnosticSignedPragma(self.database, "PRAGMA cache_size");
    result.cache_spill_threshold = sqlite.diagnosticSignedPragma(self.database, "PRAGMA cache_spill");
    result.mmap_size_bytes = sqlite.diagnosticUnsignedPragma(self.database, "PRAGMA mmap_size");
    result.synchronous = sqlite.diagnosticSignedPragma(self.database, "PRAGMA synchronous");
    result.temp_store = sqlite.diagnosticSignedPragma(self.database, "PRAGMA temp_store");
    result.busy_timeout_ms = sqlite.diagnosticUnsignedPragma(self.database, "PRAGMA busy_timeout");
    result.journal_mode = sqlite.diagnosticTextPragma(self.database, "PRAGMA journal_mode");
    return result;
}

inline fn handleOf(statement: ?Statement) *c.sqlite3_stmt {
    return @ptrCast(statement.?);
}

pub inline fn statementFor(self: *Sqlite, comptime S: type) error{ StatementPrepareFailed, OutOfMemory }!Statement {
    return @ptrCast(try self.cachedTyped(S));
}

pub fn statementForOne(self: *Sqlite, comptime S: type) error{ StatementPrepareFailed, OutOfMemory }!Statement {
    comptime std.debug.assert(rsql.isStatement(S));
    if (@import("builtin").is_test) @import("../mysql_dialect_check.zig").shadowPrepare(comptime S.mysql.prepared());
    return @ptrCast(try self.cachedStatic(comptime rsql.sqliteOne(S).?));
}

pub inline fn bindOne(statement: ?Statement, comptime S: type, row: *const S.Args.Row, now: i64) Failure!void {
    return sqlite.bindOne(handleOf(statement), S, row, now);
}

pub inline fn bind(statement: ?Statement, comptime S: type, args: *const S.Args, now: i64) Failure!void {
    return sqlite.bindArgs(handleOf(statement), S, args, now);
}

pub inline fn discard(statement: ?Statement) void {
    if (statement) |bound| sqlite.resetUnstepped(@ptrCast(bound));
}

pub fn testVmSteps(statement: Statement) u32 {
    return @bitCast(c.sqlite3_stmt_status(handleOf(statement), c.SQLITE_STMTSTATUS_VM_STEP, 0));
}

pub inline fn nextRow(self: *Sqlite, statement: ?Statement) Failure!bool {
    return switch (c.sqlite3_step(handleOf(statement))) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => |code| self.failed(code),
    };
}

fn failed(self: *Sqlite, code: c_int) Failure {
    return if (refusesValue(code, std.mem.span(c.sqlite3_errmsg(self.database)))) error.ValueRefused else error.StatementFailed;
}

// SQLite: SQLITE_ERROR also reports a statement that no longer compiles, so only its message names a value.
fn refusesValue(code: c_int, message: []const u8) bool {
    return switch (code & 0xff) {
        c.SQLITE_CONSTRAINT, c.SQLITE_MISMATCH, c.SQLITE_TOOBIG => true,
        c.SQLITE_ERROR => for ([_][]const u8{ "malformed JSON", "integer overflow", "bad JSON path", "JSON path error" }) |refusal| {
            if (std.mem.startsWith(u8, message, refusal)) break true;
        } else false,
        else => false,
    };
}

test "only a refused value's result code is told apart from an engine failure" {
    for ([_]c_int{ c.SQLITE_CONSTRAINT, c.SQLITE_CONSTRAINT_UNIQUE, c.SQLITE_MISMATCH, c.SQLITE_TOOBIG }) |code| {
        try std.testing.expect(refusesValue(code, ""));
    }
    try std.testing.expect(refusesValue(c.SQLITE_ERROR, "malformed JSON"));
    try std.testing.expect(refusesValue(c.SQLITE_ERROR, "integer overflow"));
    try std.testing.expect(!refusesValue(c.SQLITE_ERROR, "no such column: item_parts"));
    for ([_]c_int{ c.SQLITE_IOERR, c.SQLITE_IOERR_READ, c.SQLITE_CORRUPT, c.SQLITE_NOTADB, c.SQLITE_NOMEM, c.SQLITE_FULL, c.SQLITE_BUSY, c.SQLITE_LOCKED, c.SQLITE_INTERRUPT }) |code| {
        try std.testing.expect(!refusesValue(code, "malformed JSON"));
    }
}

test "a prepared statement whose column disappeared is not a refused value" {
    var database: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &database));
    defer _ = c.sqlite3_close(database);
    const opened = database.?;
    try sqlite.exec(opened, "CREATE TABLE t(parts TEXT)");
    const statement = try sqlite.prepare(opened, "SELECT parts FROM t");
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.exec(opened, "ALTER TABLE t RENAME COLUMN parts TO lost");
    const code = c.sqlite3_step(statement);
    try std.testing.expect(!refusesValue(code, std.mem.span(c.sqlite3_errmsg(database))));
}

pub inline fn decodeRow(comptime Row: type, statement: ?Statement, row: *Row, heads: ?*rsql.HeadsRead) error{CorruptStore}!void {
    return sqlite.decodeRow(Row, handleOf(statement), row, heads);
}

pub inline fn stepWrite(self: *Sqlite, statement: ?Statement) Failure!u64 {
    switch (c.sqlite3_step(handleOf(statement))) {
        c.SQLITE_DONE => {},
        c.SQLITE_FULL => return error.CanonicalStorageFull,
        else => |code| return self.failed(code),
    }
    return @intCast(c.sqlite3_changes64(self.database));
}

pub inline fn endStatement(statement: ?Statement) void {
    if (statement) |stepped| sqlite.resetCached(@ptrCast(stepped));
}

pub fn queuePayload(_: *Sqlite, content_id: u64, bytes: []const u8, host: anytype) void {
    host.payload(content_id, bytes);
}

pub fn writePayload(self: *Sqlite, content_id: u64, bytes: []const u8) Failure!void {
    var blob: ?*c.sqlite3_blob = null;
    if (c.sqlite3_blob_open(self.database, "main", "content", "payload", @intCast(content_id), 1, &blob) != c.SQLITE_OK) return error.ContentWriteFailed;
    defer _ = c.sqlite3_blob_close(blob);
    if (c.sqlite3_blob_write(blob, bytes.ptr, @intCast(bytes.len), 0) != c.SQLITE_OK) return error.ContentWriteFailed;
}

pub fn readRaw(self: *Sqlite, content_id: u64, offset: u64, destination: []u8) Failure!void {
    if (offset > std.math.maxInt(c_int)) return error.RangeOutOfBounds;
    const id: i64 = @intCast(content_id);
    const blob = &self.read_blob;
    if (blob.content_id != id) {
        const opened = if (blob.handle) |handle| c.sqlite3_blob_reopen(handle, id) else c.sqlite3_blob_open(self.database, "main", "content", "payload", id, 0, &blob.handle);
        if (opened != c.SQLITE_OK) {
            const gone = self.rowGone();
            blob.close();
            return if (gone) error.ContentNotFound else error.ContentReadFailed;
        }
        blob.content_id = id;
    }
    if (offset + destination.len > c.sqlite3_blob_bytes(blob.handle)) return error.CorruptStore;
    if (c.sqlite3_blob_read(blob.handle, destination.ptr, @intCast(destination.len), @intCast(offset)) != c.SQLITE_OK) return error.ContentReadFailed;
}

// SQLite: a blob whose row was deleted is told apart only by the message "no such rowid".
fn rowGone(self: *Sqlite) bool {
    return std.mem.startsWith(u8, std.mem.span(c.sqlite3_errmsg(self.database)), "no such rowid");
}

pub fn openSink(self: *Sqlite, content_id: u64, length: u64) Failure!ContentSink {
    var blob: ?*c.sqlite3_blob = null;
    if (c.sqlite3_blob_open(self.database, "main", "content", "payload", @intCast(content_id), 1, &blob) != c.SQLITE_OK) return error.ContentWriteFailed;
    if (std.debug.runtime_safety) std.debug.assert(c.sqlite3_blob_bytes(blob) == length);
    return .{ .blob = blob.? };
}

pub fn dataVersion(self: *Sqlite) Failure!u32 {
    var version: u32 = 0;
    if (c.sqlite3_file_control(self.database, "main", c.SQLITE_FCNTL_DATA_VERSION, &version) != c.SQLITE_OK) return error.StatementFailed;
    return version;
}

// SQLite: syncing the WAL through its own file also syncs a new WAL's directory entry once.
pub fn syncWal(self: *Sqlite) Failure!void {
    var file: ?*c.sqlite3_file = null;
    if (c.sqlite3_file_control(self.database, "main", c.SQLITE_FCNTL_JOURNAL_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return error.StatementFailed;
    if (file) |wal| if (wal.pMethods) |methods| {
        const flags: c_int = if (@import("os").full_fsync) c.SQLITE_SYNC_FULL else c.SQLITE_SYNC_NORMAL;
        if (methods.*.xSync.?(wal, flags) != c.SQLITE_OK) return error.StatementFailed;
    };
}

// SQLite: in exclusive locking mode the WAL file keeps its inode while the connection is open.
pub fn openWal(self: *Sqlite) error{WalOpenFailed}!std.posix.fd_t {
    const database_path = c.sqlite3_db_filename(self.database, "main") orelse return error.WalOpenFailed;
    const wal_path = c.sqlite3_filename_wal(database_path) orelse return error.WalOpenFailed;
    const fd = std.c.open(wal_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.WalOpenFailed;
    return fd;
}

pub fn control(self: *Sqlite, comptime which: Control) engine.ControlError!void {
    const statement = try controlStatement(self, which);
    defer sqlite.resetCached(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.SqliteExecFailed;
}

pub inline fn inTransaction(self: *const Sqlite) bool {
    return c.sqlite3_get_autocommit(self.database) == 0;
}

pub fn inWriteTransaction(self: *const Sqlite) bool {
    return c.sqlite3_txn_state(self.database, "main") == c.SQLITE_TXN_WRITE;
}

pub inline fn totalChanges(self: *const Sqlite) i64 {
    return c.sqlite3_total_changes64(self.database);
}

fn portable(comptime text: [:0]const u8) [:0]const u8 {
    if (rsql.portabilityError(text, rsql.reserved_names_checked)) |message| @compileError(message ++ ": " ++ text);
    return text;
}

fn controlSql(comptime which: Control) [:0]const u8 {
    return switch (which) {
        .begin => "BEGIN IMMEDIATE",
        .commit => "COMMIT",
        .rollback => "ROLLBACK",
        .savepoint => "SAVEPOINT write",
        .release => "RELEASE write",
        .rollback_to => "ROLLBACK TO write",
    };
}

fn controlStatement(self: *Sqlite, comptime which: Control) !*c.sqlite3_stmt {
    return cachedStatic(self, comptime controlSql(which));
}

pub fn cachedTyped(self: *Sqlite, comptime S: type) !*c.sqlite3_stmt {
    comptime if (!rsql.isStatement(S)) @compileError("cachedTyped runs only a type rsql.Read or rsql.Write made: " ++ @typeName(S));
    comptime if (@hasDecl(S, "Row") and S.Row != void and @typeInfo(S.Row).@"struct".field_names.len > column_limit)
        @compileError("a statement row is wider than SQLITE_LIMIT_COLUMN; raise max_result_columns: " ++ @typeName(S));
    if (@import("builtin").is_test) @import("../mysql_dialect_check.zig").shadowPrepare(comptime S.mysql.prepared());
    return cachedStatic(self, S.sql);
}

fn fixtureStatement(self: *Sqlite, comptime sql: [:0]const u8) !*c.sqlite3_stmt {
    if (!@import("builtin").is_test) @compileError("test-only Store statement");
    return cachedStatic(self, sql);
}

fn shippedStatic(self: *Sqlite, comptime sql: [:0]const u8) !*c.sqlite3_stmt {
    return cachedStatic(self, meter.shipped(sql));
}

fn prepareShipped(database: *c.sqlite3, comptime sql: [:0]const u8) !*c.sqlite3_stmt {
    return sqlite.prepare(database, meter.shipped(sql));
}

fn cachedStatic(self: *Sqlite, sql: [:0]const u8) !*c.sqlite3_stmt {
    if (self.statements.find(sql.ptr)) |statement| {
        std.debug.assert(c.sqlite3_stmt_busy(statement) == 0);
        return statement;
    }
    var prepared: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v3(self.database, sql, -1, c.SQLITE_PREPARE_PERSISTENT, &prepared, null) != c.SQLITE_OK) {
        return error.StatementPrepareFailed;
    }
    const statement = prepared orelse return error.StatementPrepareFailed;
    self.statements.insert(sql.ptr, statement) catch |err| {
        _ = c.sqlite3_finalize(statement);
        return err;
    };
    return statement;
}

pub fn setHistoricalModelForTesting(self: *Sqlite, operation_id: u64, model: []const u8) !void {
    const statement = try fixtureStatement(self, "UPDATE session_revision SET model=?2 " ++
        "WHERE (session_ref,revision)=(SELECT o.session_ref,o.settings_revision FROM model_call o " ++
        "JOIN session s ON s.session_ref=o.session_ref WHERE o.operation_id=?1 AND o.settings_revision<s.revision)");
    defer sqlite.resetCached(statement);
    try sqlite.bindU64(statement, 1, operation_id);
    try sqlite.bindText(statement, 2, model);
    try sqlite.expectDone(statement);
    if (c.sqlite3_changes(self.database) != 1) return error.InvalidTestingRevision;
}

pub fn damageOutputBagForTesting(self: *Sqlite, operation_id: u64) !void {
    const statement = try fixtureStatement(self, "UPDATE content SET payload=CAST(CASE WHEN substr(CAST(payload AS TEXT),1,1)='X' THEN 'Y' ELSE 'X' END || substr(CAST(payload AS TEXT),2) AS BLOB) " ++
        "WHERE content_id=(SELECT extras_content_id FROM model_output_item WHERE operation_id=?1 AND item_ordinal=0)");
    defer sqlite.resetCached(statement);
    try sqlite.bindU64(statement, 1, operation_id);
    try sqlite.expectDone(statement);
    if (c.sqlite3_changes(self.database) != 1) return error.InvalidTestingOutput;
}

const no_ring: change_ring.Ring = .{};

pub fn untouchedForTesting(self: *Sqlite, touched: *const change_ring.Touched) ?change_ring.Id {
    const statement = fixtureStatement(self, "SELECT DISTINCT session_ref FROM temp.touched_oracle WHERE session_ref IS NOT NULL") catch return null;
    defer sqlite.resetCached(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const changed = c.sqlite3_column_text(statement, 0)[0..@intCast(c.sqlite3_column_bytes(statement, 0))];
        if (changed.len == change_ring.id_bytes and no_ring.mayHave(changed[0..change_ring.id_bytes], 0, 0, .change, touched, 0)) continue;
        var id: change_ring.Id = @splat('?');
        const length = @min(id.len, changed.len);
        @memcpy(id[0..length], changed[0..length]);
        return id;
    }
    return null;
}

pub fn clearTouchOracleForTesting(self: *Sqlite) void {
    const statement = fixtureStatement(self, "DELETE FROM temp.touched_oracle") catch return;
    defer sqlite.resetCached(statement);
    _ = c.sqlite3_step(statement);
}

pub fn registerCorpusPublication(self: *Sqlite, session: []const u8, position: u64, search_kind: api.Kind) !void {
    return Corpus.register(self, session, position, search_kind);
}

pub fn catchUpCorpus(self: *Sqlite, source: *const store_core.Entry) !bool {
    return Corpus.catchUp(self, source);
}

pub fn searchCorpus(self: *Sqlite, source: *const store_core.Entry, request: *const api.Request, out: *api.Page) !void {
    return Corpus.search(self, source, request, out);
}

const Corpus = struct {
    const stride = search_cursor.stride;
    const last_key = std.math.maxInt(i64) / stride - 1;
    const widest_key_gap = "1024";
    const latest_key = "SELECT tail.key FROM corpus_publication tail WHERE tail.key<=coalesce(corpus_indexed,0)+" ++ widest_key_gap ++
        " OR EXISTS(SELECT 1 FROM corpus_publication near WHERE near.key<tail.key AND near.key>=tail.key-" ++ widest_key_gap ++ ") ORDER BY tail.key DESC LIMIT 1";
    const wordByte = search_cursor.wordByte;
    const CursorState = search_cursor.Cursor;
    const scan_limit = 128;
    const batch_limit = 32;
    const byte_budget = 256 * 1024;
    const chunk_bytes = 8 * 1024;
    const linked_marker = "description";

    const Publication = struct {
        key: i64,
        item: ?Item,

        const Item = struct {
            session: @FieldType(api.Hit, "session"),
            session_label: @FieldType(api.Hit, "session_label"),
            archived: bool,
            position: u64,
            kind: api.Kind,
        };
    };

    fn register(self: *Sqlite, session: []const u8, position: u64, kind: api.Kind) !void {
        std.debug.assert(c.sqlite3_get_autocommit(self.database) == 0);
        std.debug.assert(kind != .label);
        const stmt = try self.shippedStatic("INSERT INTO corpus_publication(key,session_ref,position,kind) " ++
            "SELECT 1+max(coalesce(corpus_indexed,0)+(coalesce(corpus_field,0)!=0 OR coalesce(corpus_byte_offset,0)!=0 OR coalesce(corpus_chunk,0)!=0 OR coalesce(corpus_skipping,0)!=0),coalesce((" ++ latest_key ++ "),0)),?1,?2,?3 FROM store WHERE slot=1 " ++
            "ON CONFLICT(session_ref,position) DO UPDATE SET key=excluded.key,kind=excluded.kind");
        defer sqlite.resetCached(stmt);
        try sqlite.bindText(stmt, 1, session);
        try sqlite.bindU64(stmt, 2, position);
        try sqlite.bindI64(stmt, 3, @as(i64, @backingInt(kind)) + 1);
        try sqlite.expectDone(stmt);
    }

    const Checkpoint = struct {
        generation: Bounded(32),
        indexed: i64,
        initial: i64,
        latest: i64,
        progress: Progress,
    };

    fn checkpoint(self: *Sqlite) !Checkpoint {
        const stmt = try self.shippedStatic("SELECT corpus_generation,corpus_indexed,corpus_initial,coalesce((" ++ latest_key ++ "),0),corpus_field,corpus_byte_offset,corpus_chunk,corpus_skipping,store_id FROM store WHERE slot=1");
        defer sqlite.resetCached(stmt);
        if (!try row(stmt)) return error.CorruptStore;
        var result: Checkpoint = .{ .generation = .{}, .indexed = c.sqlite3_column_int64(stmt, 1), .initial = c.sqlite3_column_int64(stmt, 2), .latest = c.sqlite3_column_int64(stmt, 3), .progress = .{
            .field = std.math.lossyCast(u32, c.sqlite3_column_int64(stmt, 4)),
            .offset = std.math.cast(u64, c.sqlite3_column_int64(stmt, 5)) orelse return error.CorruptStore,
            .chunk = std.math.lossyCast(u24, c.sqlite3_column_int64(stmt, 6)),
            .skipping = c.sqlite3_column_int(stmt, 7) != 0,
        } };
        var generation: Bounded(32) = .{};
        var identity: Bounded(32) = .{};
        try sqlite.readText(stmt, 0, &generation);
        try sqlite.readText(stmt, 8, &identity);
        if (generation.len != 32 or identity.len != 32) return error.CorruptStore;
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        hash.update(identity.slice());
        hash.update(generation.slice());
        const digest = hash.finalResult();
        result.generation.bytes = std.fmt.bytesToHex(digest[0..16].*, .lower);
        result.generation.len = 32;
        const partial = @intFromBool(!std.meta.eql(result.progress, .{}));
        result.latest = @max(result.latest, result.initial, result.indexed +| partial);
        if (!search_cursor.soundCounts(result.indexed, result.initial, result.latest)) return error.CorruptStore;
        return result;
    }

    fn search(self: *Sqlite, source: *const store_core.Entry, request: *const api.Request, out: *api.Page) !void {
        source.lane.owesAnswer();
        const db = self.database;
        const current = try checkpoint(self);
        var cursor: CursorState = undefined;
        const ready = switch (try search_cursor.open(request, .{ .generation = current.generation, .indexed = current.indexed, .initial = current.initial, .latest = current.latest }, &cursor)) {
            .restart => return out.reset(.restart),
            .building => {
                out.reset(.building);
                out.catching_up = true;
                return;
            },
            .ready => |ready| ready,
        };
        out.reset(.ready);
        out.catching_up = ready.catching_up;
        const words = ready.terms.slice();
        if (cursor.labels_before != 0) try labelled(db, words, &cursor, out);
        if (cursor.labels_before != 0) {
            out.next = .{};
            return cursor.encode(&out.next.?);
        }
        if (cursor.start.kinds.count() == @intFromBool(cursor.start.kinds.contains(.label))) return;
        const include_linked = cursor.start.kinds.contains(.call);
        var candidate_query_buffer: [max_match_query_bytes]u8 = undefined;
        const candidate_query = try matchQuery(&candidate_query_buffer, words[0], include_linked);
        var examined: usize = 0;
        while (examined < scan_limit and out.count < cursor.start.limit) : (examined += 1) {
            const candidate = (try newest(db, candidate_query, cursor.before)) orelse return;
            cursor.before = candidate.key;
            const hit = &out.hits[out.count];
            const publication = try metadata(self, candidate.key, candidate.key) orelse continue;
            const item = publication.item orelse continue;
            if (!cursor.start.admits(item.kind, item.archived)) continue;
            hit.session = item.session;
            hit.session_label = item.session_label;
            hit.archived = item.archived;
            hit.position = item.position;
            hit.kind = item.kind;
            hit.ordinal = 0;
            hit.witness_count = 0;
            if (candidate.linked) {
                var match: LinkedMatch = .{ .words = words, .hit = hit };
                if (try source.visitCorpus(hit.session.slice(), hit.position, hit.kind, &match) != .visited) continue;
            } else {
                for (words) |word| {
                    const located = &hit.witnesses[hit.witness_count];
                    if (!try witness(db, candidate.key, word, words, located)) break;
                    if (!try verifyWitness(source, hit, located)) break;
                    hit.witness_count += 1;
                }
            }
            if (hit.witness_count == words.len) out.count += 1;
        }
        if (cursor.before > 1 and try newest(db, candidate_query, cursor.before) != null) {
            out.next = .{};
            try cursor.encode(&out.next.?);
        }
    }

    fn catchUp(self: *Sqlite, source: *const store_core.Entry) !bool {
        source.lane.owesAnswer();
        var state = try checkpoint(self);
        if (state.indexed == state.latest) return false;
        try advanceCorpus(self, source, &state);
        return state.indexed < state.latest;
    }

    fn advanceCorpus(self: *Sqlite, source: *const store_core.Entry, state: *Checkpoint) !void {
        const db = self.database;
        const mapping = try pages.Mapped(Indexer).map();
        defer mapping.unmap();
        const indexer = mapping.value;
        try sqlite.exec(db, "BEGIN IMMEDIATE");
        errdefer sqlite.rollback(db);
        indexer.insert = try self.shippedStatic("REPLACE INTO corpus_fts(rowid,body,field,part,byte_offset,linked) VALUES(?1,?2,?3,?4,?5,?6)");
        indexer.budget = byte_budget;
        for (0..batch_limit) |_| {
            if (state.indexed == state.latest or indexer.budget == 0) break;
            const publication = try metadata(self, state.indexed + 1, state.latest) orelse {
                try removeChunks(self, state.indexed + 1, last_key);
                state.indexed = state.latest;
                state.progress = .{};
                break;
            };
            if (publication.key != state.indexed + 1) {
                try removeChunks(self, state.indexed + 1, last_key);
                state.indexed = publication.key - 1;
                state.progress = .{};
            }
            indexer.base_row = publication.key * stride;
            indexer.progress = state.progress;
            var outcome = try indexer.visit(source, publication.item);
            if (outcome == .foreign_progress) {
                try removeChunks(self, publication.key, publication.key);
                indexer.progress = .{};
                outcome = try indexer.visit(source, publication.item);
            }
            switch (outcome) {
                .visited => {},
                .damaged, .foreign_progress => try removeChunks(self, publication.key, publication.key),
                .unfinished => {
                    state.progress = indexer.progress;
                    break;
                },
            }
            state.indexed = publication.key;
            state.progress = .{};
        }
        const advance = try self.shippedStatic("UPDATE store SET corpus_indexed=?1,corpus_field=?2,corpus_byte_offset=?3,corpus_chunk=?4,corpus_skipping=?5 WHERE slot=1");
        defer sqlite.resetCached(advance);
        try sqlite.bindI64(advance, 1, state.indexed);
        try sqlite.bindU64(advance, 2, state.progress.field);
        try sqlite.bindU64(advance, 3, state.progress.offset);
        try sqlite.bindU64(advance, 4, state.progress.chunk);
        try sqlite.bindI64(advance, 5, @intFromBool(state.progress.skipping));
        try sqlite.expectDone(advance);
        try sqlite.exec(db, "COMMIT");
    }

    fn removeChunks(self: *Sqlite, first: i64, last: i64) !void {
        const stmt = try self.shippedStatic("DELETE FROM corpus_fts WHERE rowid>=?1 AND rowid<?2");
        defer sqlite.resetCached(stmt);
        try sqlite.bindI64(stmt, 1, first * stride);
        try sqlite.bindI64(stmt, 2, (last + 1) * stride);
        try sqlite.expectDone(stmt);
    }

    const Progress = struct {
        field: u32 = 0,
        offset: u64 = 0,
        chunk: u24 = 0,
        skipping: bool = false,
    };

    const Indexer = struct {
        insert: *c.sqlite3_stmt,
        base_row: i64,
        field: u32,
        progress: Progress,
        budget: usize,
        buffer: [chunk_bytes]u8,

        fn visit(self: *Indexer, source: *const store_core.Entry, found: ?Publication.Item) !store_core.CorpusVisit {
            const item = found orelse return .damaged;
            self.field = 0;
            const saved = self.progress;
            const outcome = try source.visitCorpus(item.session.slice(), item.position, item.kind, self);
            return if (outcome == .visited and self.field <= saved.field and !std.meta.eql(saved, .{})) .foreign_progress else outcome;
        }

        fn selectField(self: *Indexer) bool {
            defer self.field += 1;
            return self.field >= self.progress.field;
        }

        fn finishField(self: *Indexer) void {
            self.progress.field = self.field;
            self.progress.offset = 0;
            self.progress.skipping = false;
        }

        pub fn inlineText(self: *Indexer, field: api.Field, text: []const u8) !void {
            try self.indexInline(field, text, false);
        }

        pub fn linkedCall(self: *Indexer, name: []const u8, _: []const u8) !void {
            try self.indexInline(.name, name, true);
        }

        fn indexInline(self: *Indexer, field: api.Field, text: []const u8, linked: bool) !void {
            if (!self.selectField()) return;
            if (text.len > self.budget) return error.CorpusQuantum;
            self.budget -= text.len;
            try self.chunk(field, null, 0, text, linked);
            self.finishField();
        }

        pub fn content(self: *Indexer, field: api.Field, part: ?u32, reader: anytype, read_context: anytype, length: u64) !void {
            if (!self.selectField()) return;
            if (if (self.progress.offset == 0) self.progress.skipping else self.progress.offset >= length) return error.InvalidCorpusProgress;
            while (self.progress.offset < length) {
                const wanted = @min(length - self.progress.offset, self.buffer.len);
                if (wanted > self.budget) return error.CorpusQuantum;
                const count = try reader.readWithAccess(read_context, self.progress.offset, &self.buffer);
                if (count == 0) return error.CorruptStore;
                self.budget -= count;
                switch (corpus_window.of(self.buffer[0..count], self.progress.skipping, self.progress.offset + count < length)) {
                    .skip => {
                        self.progress.skipping = true;
                        self.progress.offset += count;
                    },
                    .index => |span| {
                        try self.chunk(field, part, self.progress.offset + span.start, self.buffer[span.start..span.end], false);
                        self.progress.skipping = false;
                        self.progress.offset += span.end;
                    },
                }
            }
            self.finishField();
        }

        fn chunk(self: *Indexer, field: api.Field, part: ?u32, offset: u64, text: []const u8, linked: bool) !void {
            if (text.len == 0) return;
            if (self.progress.chunk == std.math.maxInt(u24)) return error.InvalidCorpusProgress;
            defer sqlite.resetUnstepped(self.insert);
            try sqlite.bindI64(self.insert, 1, self.base_row + self.progress.chunk);
            try sqlite.bindText(self.insert, 2, text);
            try sqlite.bindI64(self.insert, 3, @backingInt(field));
            try sqlite.bindI64(self.insert, 4, if (part) |ordinal| @as(i64, ordinal) else -1);
            try sqlite.bindU64(self.insert, 5, offset);
            if (linked) try sqlite.bindText(self.insert, 6, linked_marker);
            try sqlite.expectDone(self.insert);
            self.progress.chunk += 1;
        }
    };

    const Candidate = struct { key: i64, linked: bool };

    fn newest(db: *c.sqlite3, query: []const u8, before: i64) !?Candidate {
        const stmt = try prepareShipped(db, "SELECT rowid,linked IS NOT NULL FROM corpus_fts WHERE corpus_fts MATCH ?1 AND rowid<?2 ORDER BY rowid DESC LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        try sqlite.bindText(stmt, 1, query);
        try sqlite.bindI64(stmt, 2, before * stride);
        if (!try row(stmt)) return null;
        return .{ .key = @divTrunc(c.sqlite3_column_int64(stmt, 0), stride), .linked = c.sqlite3_column_int(stmt, 1) != 0 };
    }

    fn metadata(self: *Sqlite, first: i64, last: i64) !?Publication {
        const stmt = try self.shippedStatic("SELECT s.session_ref,s.label,p.position,s.archive_seq IS NOT NULL,p.key,p.kind " ++
            "FROM corpus_publication p LEFT JOIN session s ON s.session_ref=p.session_ref WHERE p.key BETWEEN ?1 AND ?2 ORDER BY p.key LIMIT 1");
        defer sqlite.resetCached(stmt);
        try sqlite.bindI64(stmt, 1, first);
        try sqlite.bindI64(stmt, 2, last);
        if (!try row(stmt)) return null;
        var item: Publication.Item = undefined;
        const readable = try readSession(stmt, &item);
        const kind = publishedKind(c.sqlite3_column_int64(stmt, 5));
        if (kind) |known| item.kind = known;
        return .{ .key = c.sqlite3_column_int64(stmt, 4), .item = if (readable and kind != null) item else null };
    }

    fn publishedKind(stored: i64) ?api.Kind {
        const kind = std.enums.fromInt(api.Kind, std.math.sub(i64, stored, 1) catch return null) orelse return null;
        return if (kind == .label) null else kind;
    }

    fn readSession(stmt: *c.sqlite3_stmt, item: anytype) !bool {
        const session = try sqlite.columnText(stmt, 0);
        if (!@import("../../session_id.zig").valid(session)) return false;
        try item.session.set(session);
        item.session_label = null;
        if (c.sqlite3_column_type(stmt, 1) != c.SQLITE_NULL) {
            item.session_label = .{};
            item.session_label.?.set(try sqlite.columnText(stmt, 1)) catch return false;
        }
        item.position = sqlite.readPositive(stmt, 2) catch return false;
        item.archived = c.sqlite3_column_int(stmt, 3) != 0;
        return true;
    }

    fn labelled(db: *c.sqlite3, words: []const search_cursor.Term, cursor: *CursorState, out: *api.Page) !void {
        const stmt = try prepareShipped(db, "SELECT s.session_ref,s.label,state.next_position-1,s.archive_seq IS NOT NULL,s.created_seq FROM session s JOIN session_state state ON state.session_ref=s.session_ref WHERE s.label IS NOT NULL AND state.next_position>1 AND s.created_seq<?1 ORDER BY s.created_seq DESC");
        defer _ = c.sqlite3_finalize(stmt);
        try sqlite.bindI64(stmt, 1, cursor.labels_before);
        const filter = &cursor.start;
        while (out.count < filter.limit) {
            if (!try row(stmt)) {
                cursor.labels_before = 0;
                return;
            }
            cursor.labels_before = c.sqlite3_column_int64(stmt, 4);
            const hit = &out.hits[out.count];
            if (!try readSession(stmt, hit) or !filter.archive.includes(hit.archived)) continue;
            const label = hit.session_label.?.slice();
            hit.witness_count = 0;
            for (words) |word| {
                if (!try matchText(&hit.witnesses[hit.witness_count], .label, null, 0, label, word, words)) break;
                hit.witness_count += 1;
            }
            if (hit.witness_count != words.len) continue;
            hit.kind = .label;
            hit.ordinal = 0;
            out.count += 1;
        }
        if (!try row(stmt)) cursor.labels_before = 0;
    }

    fn witness(db: *c.sqlite3, key: i64, word: search_cursor.Term, words: []const search_cursor.Term, out: *api.Witness) !bool {
        const stmt = try prepareShipped(db, "SELECT body,field,part,byte_offset FROM corpus_fts WHERE corpus_fts MATCH ?1 AND rowid>=?2 AND rowid<?3 ORDER BY rowid LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        var query_buffer: [max_match_query_bytes]u8 = undefined;
        try sqlite.bindText(stmt, 1, try matchQuery(&query_buffer, word, false));
        try sqlite.bindI64(stmt, 2, key * stride);
        try sqlite.bindI64(stmt, 3, (key + 1) * stride);
        if (!try row(stmt)) return false;
        if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) return false;
        const text = c.sqlite3_column_text(stmt, 0) orelse return error.OutOfMemory;
        const length: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        const field = std.enums.fromInt(api.Field, c.sqlite3_column_int(stmt, 1)) orelse return false;
        const part = c.sqlite3_column_int64(stmt, 2);
        const base = std.math.cast(u64, c.sqlite3_column_int64(stmt, 3)) orelse return false;
        const ordinal = if (part == -1) null else std.math.cast(u32, part) orelse return false;
        const matched = matchText(out, field, ordinal, base, text[0..length], word, words) catch |err| return if (err == error.InvalidUtf8) false else err;
        return matched;
    }

    fn matchText(out: *api.Witness, field: api.Field, part: ?u32, base: u64, body: []const u8, word: search_cursor.Term, words: []const search_cursor.Term) !bool {
        const found = search_cursor.excerpt(body, word, words) orelse return false;
        out.field = field;
        out.part = part;
        out.byte_offset = base + found.start;
        try out.snippet.set(body[found.start..found.end]);
        out.highlights = found.highlights;
        return true;
    }

    const LinkedMatch = struct {
        words: []const search_cursor.Term,
        hit: *api.Hit,

        pub fn linkedCall(self: *LinkedMatch, name: []const u8, description: []const u8) !void {
            for (self.words) |word| {
                const out = &self.hit.witnesses[self.hit.witness_count];
                if (!try matchText(out, .name, null, 0, name, word, self.words) and
                    !try matchText(out, .description, null, 0, description, word, self.words)) return;
                self.hit.witness_count += 1;
            }
        }

        pub fn inlineText(_: *LinkedMatch, _: api.Field, _: []const u8) !void {
            return error.CorruptStore;
        }

        pub fn content(_: *LinkedMatch, _: api.Field, _: ?u32, _: anytype, _: anytype, _: u64) !void {
            return error.CorruptStore;
        }
    };

    fn verifyWitness(source: *const store_core.Entry, hit: *const api.Hit, expected: *const api.Witness) !bool {
        var verifier: Verifier = .{ .expected = expected };
        return try source.visitCorpus(hit.session.slice(), hit.position, hit.kind, &verifier) == .visited and verifier.matched;
    }

    const Verifier = struct {
        expected: *const api.Witness,
        matched: bool = false,

        pub fn linkedCall(_: *Verifier, _: []const u8, _: []const u8) !void {
            return error.CorruptStore;
        }

        pub fn inlineText(self: *Verifier, field: api.Field, text: []const u8) !void {
            if (self.expected.field != field or self.expected.part != null) return;
            const offset = std.math.cast(usize, self.expected.byte_offset) orelse return error.CorruptStore;
            if (offset <= text.len and self.expected.snippet.len <= text.len - offset)
                self.matched = self.expected.snippet.eql(text[offset..][0..self.expected.snippet.len]);
            return error.CorpusWitnessRead;
        }

        pub fn content(self: *Verifier, field: api.Field, part: ?u32, reader: anytype, read_context: anytype, length: u64) !void {
            if (self.expected.field != field or self.expected.part != part) return;
            if (self.expected.byte_offset > length) return error.CorpusWitnessRead;
            var buffer: [api.max_snippet_bytes]u8 = undefined;
            const count = try reader.readWithAccess(read_context, self.expected.byte_offset, buffer[0..self.expected.snippet.len]);
            self.matched = self.expected.snippet.eql(buffer[0..count]);
            return error.CorpusWitnessRead;
        }
    };

    const body_query = "body:\"{s}\"{s}";
    const linked_query = " OR linked:" ++ linked_marker;
    const max_match_query_bytes = api.max_query_bytes + body_query.len - "{s}{s}".len + "*".len + linked_query.len;

    fn matchQuery(buffer: *[max_match_query_bytes]u8, word: search_cursor.Term, include_linked: bool) ![]const u8 {
        const star: []const u8 = if (word.prefix) "*" else "";
        return if (include_linked)
            std.fmt.bufPrint(buffer, body_query ++ linked_query, .{ word.text, star })
        else
            std.fmt.bufPrint(buffer, body_query, .{ word.text, star });
    }

    fn row(stmt: *c.sqlite3_stmt) !bool {
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.StatementFailed,
        };
    }
};

const std = @import("std");
const store_path = @import("../../store_path.zig");
const provider_route = @import("../../provider_route.zig");
const content_string = @import("../../content_string.zig");
const change_ring = @import("../../change_ring.zig");
const engine = @import("../engine.zig");
const rsql = @import("../rsql.zig");
const store_schema = @import("../schema.zig");
const sqlite = @import("../sqlite.zig");
const api = @import("../../session_search.zig");
const pages = @import("../../os/pages.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const store_core = @import("../Store.zig");
const c = sqlite.c;
const Control = engine.Control;
const Failure = engine.Failure;
const Statement = engine.Statement;

const Sqlite = @This();

const max_result_columns = 52;

const column_limit = blk: {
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
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_SQL_LENGTH, 16 * 1024);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_COLUMN, column_limit);
    // Since 3.54, SQLite also counts a statement's cursors against this limit; the Store's widest statement opens about 140.
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_EXPR_DEPTH, 256);
    try sqlite.setLimit(database.?, c.SQLITE_LIMIT_COMPOUND_SELECT, 4);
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
    if (@import("builtin").is_test) @import("../mysql_dialect_check.zig").shadowPrepare(comptime rsql.render(.mysql, store_schema.identity_mark_seed));
    try sqlite.exec(database.?, comptime portable(store_schema.identity_mark_seed));

    if (@import("builtin").is_test) try sqlite.createTouchOracleForTesting(database.?);
    return .{ .database = database.? };
}

/// Each WAL checkpoint costs the execution loop two syncs, and the next commit a third.
/// Checkpointing every 16,384 frames (64 MB of pages) instead of SQLite's 1,000 pays them 16 times less often.
pub const checkpoint_frames = 16384;
/// A restart keeps the WAL file at the size one checkpoint interval fills, plus a quarter for the
/// transaction that crosses it, so the file stops growing and its appends change no size metadata.
pub const wal_size_limit = (checkpoint_frames + checkpoint_frames / 4) * (4096 + 24) + 32;

pub fn abandon(self: *const Sqlite) void {
    _ = c.sqlite3_close(self.database);
    _ = c.sqlite3_hard_heap_limit64(0);
}

pub fn serve(self: *Sqlite, served: *provider_route.Served, gate: *const @import("../../connection_pause.zig").Gate) error{StoreOpenFailed}!void {
    if (c.sqlite3_create_function_v2(self.database, "rui_served", 1, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC, served, sqlite.servedFunction, null, null, null) != c.SQLITE_OK)
        return error.StoreOpenFailed;
    // Not SQLITE_DETERMINISTIC: a pause changes the answer for the same name between calls.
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

pub fn forgetStatements(self: *Sqlite) void {
    self.statements.deinit();
    self.statements = .{};
}

pub fn releaseUnusedMemory(self: *Sqlite, comptime statements: anytype) void {
    inline for (statements) |S| self.statements.remove(S.sql);
    _ = c.sqlite3_db_release_memory(self.database);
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

    var cache_used: c_int = 0;
    var unused_highwater: c_int = 0;
    if (c.sqlite3_db_status(
        self.database,
        c.SQLITE_DBSTATUS_CACHE_USED,
        &cache_used,
        &unused_highwater,
        0,
    ) == c.SQLITE_OK and cache_used >= 0) {
        result.cache_used_bytes = @intCast(cache_used);
    }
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

pub inline fn bind(statement: ?Statement, comptime S: type, args: *const S.Args, now: i64) Failure!void {
    return sqlite.bindArgs(handleOf(statement), S, args, now);
}

pub inline fn discard(statement: ?Statement) void {
    if (statement) |bound| sqlite.resetUnstepped(@ptrCast(bound));
}

pub inline fn nextRow(statement: ?Statement) Failure!bool {
    return switch (c.sqlite3_step(handleOf(statement))) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.StatementFailed,
    };
}

pub inline fn decodeRow(comptime Row: type, statement: ?Statement, row: *Row) error{CorruptStore}!void {
    return sqlite.decodeRow(Row, handleOf(statement), row);
}

pub inline fn stepWrite(self: *const Sqlite, statement: ?Statement) Failure!u64 {
    switch (c.sqlite3_step(handleOf(statement))) {
        c.SQLITE_DONE => {},
        c.SQLITE_FULL => return error.CanonicalStorageFull,
        else => return error.StatementFailed,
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
    if (c.sqlite3_blob_read(blob.handle, destination.ptr, @intCast(destination.len), @intCast(offset)) != c.SQLITE_OK) return error.ContentReadFailed;
}

// A database team may delete a content row; SQLite names that case only in its message.
fn rowGone(self: *Sqlite) bool {
    return std.mem.startsWith(u8, std.mem.span(c.sqlite3_errmsg(self.database)), "no such rowid");
}

pub fn openSink(self: *Sqlite, content_id: u64, length: u64) Failure!ContentSink {
    var blob: ?*c.sqlite3_blob = null;
    if (c.sqlite3_blob_open(self.database, "main", "content", "payload", @intCast(content_id), 1, &blob) != c.SQLITE_OK) return error.ContentWriteFailed;
    if (std.debug.runtime_safety) std.debug.assert(c.sqlite3_blob_bytes(blob) == length);
    return .{ .blob = blob.? };
}

/// Moves whenever this connection or another commits.
pub fn dataVersion(self: *Sqlite) Failure!u32 {
    var version: u32 = 0;
    if (c.sqlite3_file_control(self.database, "main", c.SQLITE_FCNTL_DATA_VERSION, &version) != c.SQLITE_OK) return error.StatementFailed;
    return version;
}

/// Syncs the WAL through SQLite itself, which also syncs the directory entry of a new WAL once.
pub fn syncWal(self: *Sqlite) Failure!void {
    var file: ?*c.sqlite3_file = null;
    if (c.sqlite3_file_control(self.database, "main", c.SQLITE_FCNTL_JOURNAL_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return error.StatementFailed;
    if (file) |wal| if (wal.pMethods) |methods| {
        const flags: c_int = if (@import("os").full_fsync) c.SQLITE_SYNC_FULL else c.SQLITE_SYNC_NORMAL;
        if (methods.*.xSync.?(wal, flags) != c.SQLITE_OK) return error.StatementFailed;
    };
}

/// A descriptor of its own on the WAL file, for syncing it from another thread.
/// The file keeps its inode while the connection is open in exclusive locking mode.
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
        "WHERE (session_ref,revision)=(SELECT o.session_ref,o.settings_revision FROM model_operation o " ++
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

pub fn untouchedForTesting(self: *Sqlite, touched: *const change_ring.Touched) ?change_ring.Id {
    const statement = fixtureStatement(self, "SELECT DISTINCT session_ref FROM temp.touched_oracle WHERE session_ref IS NOT NULL") catch return null;
    defer sqlite.resetCached(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const changed = c.sqlite3_column_text(statement, 0)[0..@intCast(c.sqlite3_column_bytes(statement, 0))];
        if (touched.contains(changed)) continue;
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

pub fn catchUpCorpus(self: *Sqlite, source: anytype, comptime visit: anytype) !bool {
    return Corpus.catchUp(self, source, visit);
}

pub fn searchCorpus(self: *Sqlite, source: anytype, comptime visit: anytype, request: *const api.Request, out: *api.Page) !void {
    return Corpus.search(self, source, visit, request, out);
}

const Corpus = struct {
    const stride: i64 = 1 << 24;
    const scan_limit = 128;
    const batch_limit = 32;
    const byte_budget = 256 * 1024;
    const chunk_bytes = 8 * 1024;
    const linked_marker = "description";

    const Publication = struct {
        key: i64,
        session: Bounded(@import("../../session_id.zig").bytes),
        position: u64,
        kind: api.Kind,
    };

    fn register(self: *Sqlite, session: []const u8, position: u64, kind: api.Kind) !void {
        std.debug.assert(c.sqlite3_get_autocommit(self.database) == 0);
        std.debug.assert(kind != .label);
        const stmt = try self.cachedStatic("INSERT INTO corpus_publication(session_ref,position,kind) VALUES(?1,?2,?3)");
        defer sqlite.resetCached(stmt);
        try sqlite.bindText(stmt, 1, session);
        try sqlite.bindU64(stmt, 2, position);
        try sqlite.bindI64(stmt, 3, @as(i64, @backingInt(kind)) + 1);
        try sqlite.expectDone(stmt);
    }

    const Terms = struct {
        words: [api.max_terms][]const u8 = undefined,
        count: usize = 0,

        fn parse(input: []const u8) !Terms {
            var terms: Terms = .{};
            var end: usize = 0;
            while (end < input.len) {
                if (!wordByte(input[end])) {
                    end += 1;
                    continue;
                }
                const start = end;
                while (end < input.len and wordByte(input[end])) end += 1;
                if (terms.count == terms.words.len) return error.InvalidQuery;
                terms.words[terms.count] = input[start..end];
                terms.count += 1;
            }
            if (terms.count == 0) return error.InvalidQuery;
            return terms;
        }
    };

    fn wordByte(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte >= 128;
    }

    const CursorState = struct {
        start: api.Start,
        before: i64,
        /// Label matches still to list come from Sessions created before this `created_seq`; 0 once they are all listed.
        labels_before: i64,
        generation: Bounded(32),

        fn decode(token: []const u8, state: *CursorState) !void {
            const Decoder = std.base64.url_safe_no_pad.Decoder;
            var buffer: [api.max_cursor_bytes]u8 = undefined;
            const length = Decoder.calcSizeForSlice(token) catch return error.InvalidCursor;
            Decoder.decode(buffer[0..length], token) catch return error.InvalidCursor;
            var fields = std.mem.splitScalar(u8, buffer[0..length], ':');
            const generation = fields.next() orelse return error.InvalidCursor;
            if (generation.len != 32) return error.InvalidCursor;
            state.generation.set(generation) catch return error.InvalidCursor;
            state.before = std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
            if (state.before < 1 or state.before > std.math.maxInt(i64) / stride) return error.InvalidCursor;
            state.labels_before = std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
            if (state.labels_before < 0) return error.InvalidCursor;
            const kinds = std.fmt.parseInt(@FieldType(@FieldType(api.Kinds, "bits"), "mask"), fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
            const archive = std.meta.stringToEnum(api.Archive, fields.next() orelse return error.InvalidCursor) orelse return error.InvalidCursor;
            const limit = std.fmt.parseInt(u8, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
            state.start = .{ .query = .{}, .kinds = .{ .bits = .{ .mask = kinds } }, .archive = archive, .limit = limit };
            state.start.query.set(fields.rest()) catch return error.InvalidCursor;
        }

        fn encode(state: *const CursorState, out: *api.Cursor) !void {
            var buffer: [384]u8 = undefined;
            const raw = try std.fmt.bufPrint(&buffer, "{s}:{d}:{d}:{d}:{s}:{d}:{s}", .{ state.generation.slice(), state.before, state.labels_before, state.start.kinds.bits.mask, @tagName(state.start.archive), state.start.limit, state.start.query.slice() });
            out.len = std.base64.url_safe_no_pad.Encoder.encode(&out.bytes, raw).len;
        }
    };

    const Checkpoint = struct {
        generation: Bounded(32),
        indexed: i64,
        initial: i64,
        latest: i64,
        progress: Progress,
    };

    fn checkpoint(self: *Sqlite) !Checkpoint {
        const stmt = try self.cachedStatic("SELECT generation,indexed,initial,coalesce((SELECT max(key) FROM corpus_publication),0),field,byte_offset,chunk,skipping,(SELECT meta_value FROM store_meta WHERE meta_key='store_id') FROM corpus_checkpoint WHERE slot=1");
        defer sqlite.resetCached(stmt);
        if (!try row(stmt)) return error.CorruptStore;
        var result: Checkpoint = .{ .generation = .{}, .indexed = c.sqlite3_column_int64(stmt, 1), .initial = c.sqlite3_column_int64(stmt, 2), .latest = c.sqlite3_column_int64(stmt, 3), .progress = .{
            .field = std.math.cast(u32, c.sqlite3_column_int64(stmt, 4)) orelse return error.CorruptStore,
            .offset = std.math.cast(u64, c.sqlite3_column_int64(stmt, 5)) orelse return error.CorruptStore,
            .chunk = std.math.cast(u24, c.sqlite3_column_int64(stmt, 6)) orelse return error.CorruptStore,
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
        if (result.indexed < 0 or result.initial < 0 or result.latest < result.initial or result.latest < result.indexed or result.latest >= std.math.maxInt(i64) / stride) return error.CorruptStore;
        return result;
    }

    fn search(self: *Sqlite, source: anytype, comptime visit: anytype, request: *const api.Request, out: *api.Page) !void {
        const db = self.database;
        const current = try checkpoint(self);
        var cursor: CursorState = undefined;
        switch (request.*) {
            .start => |*start| {
                cursor.start = start.*;
                cursor.generation = current.generation;
            },
            .continue_from => |*token| {
                try CursorState.decode(token.slice(), &cursor);
                if (!cursor.generation.eql(current.generation.slice())) {
                    out.reset(.restart);
                    return;
                }
                if (cursor.before > current.indexed + 1) return error.InvalidCursor;
            },
        }
        const malformed = if (request.* == .start) error.InvalidQuery else error.InvalidCursor;
        const terms = Terms.parse(cursor.start.query.slice()) catch return malformed;
        if (cursor.start.limit == 0 or cursor.start.limit > api.max_hits or cursor.start.kinds.count() == 0) return malformed;
        if (current.indexed < current.initial) {
            out.reset(.building);
            out.catching_up = true;
            return;
        }
        out.reset(.ready);
        out.catching_up = current.indexed < current.latest;
        if (request.* == .start) {
            cursor.before = current.indexed + 1;
            cursor.labels_before = if (cursor.start.kinds.contains(.label)) std.math.maxInt(i64) else 0;
        }
        const words = terms.words[0..terms.count];
        // Label matches come first and page like Activity; Activity starts once every label match is listed.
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
            if (!try metadata(db, candidate.key, &cursor.start, hit)) continue;
            hit.witness_count = 0;
            if (candidate.linked) {
                var match: LinkedMatch = .{ .words = words, .hit = hit };
                try visit(source, hit.session.slice(), hit.position, hit.kind, &match);
            } else {
                for (words) |word| {
                    const located = &hit.witnesses[hit.witness_count];
                    if (!try witness(db, candidate.key, word, located)) break;
                    if (!try verifyWitness(source, visit, hit, located)) break;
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

    fn catchUp(self: *Sqlite, source: anytype, comptime visit: anytype) !bool {
        var state = try checkpoint(self);
        if (state.indexed == state.latest) return false;
        try advanceCorpus(self, source, visit, &state);
        return state.indexed < state.latest;
    }

    fn advanceCorpus(self: *Sqlite, source: anytype, comptime visit: anytype, state: *Checkpoint) !void {
        const db = self.database;
        const mapping = try pages.Mapped(Indexer).map();
        defer mapping.unmap();
        const indexer = mapping.value;
        try sqlite.exec(db, "BEGIN IMMEDIATE");
        errdefer sqlite.rollback(db);
        const insert = try self.cachedStatic("INSERT INTO corpus_fts(rowid,body,field,part,byte_offset,linked) VALUES(?1,?2,?3,?4,?5,?6)");
        defer sqlite.resetCached(insert);
        indexer.budget = byte_budget;
        for (0..batch_limit) |_| {
            if (state.indexed == state.latest or indexer.budget == 0) break;
            const item = try nextPublication(self, state.indexed);
            indexer.insert = insert;
            indexer.base_row = item.key * stride;
            indexer.progress = state.progress;
            indexer.field = 0;
            visit(source, item.session.slice(), item.position, item.kind, indexer) catch |err| switch (err) {
                error.CorpusQuantum => {
                    state.progress = indexer.progress;
                    break;
                },
                else => return err,
            };
            state.indexed = item.key;
            state.progress = .{};
        }
        const advance = try self.cachedStatic("UPDATE corpus_checkpoint SET indexed=?1,field=?2,byte_offset=?3,chunk=?4,skipping=?5 WHERE slot=1");
        defer sqlite.resetCached(advance);
        try sqlite.bindI64(advance, 1, state.indexed);
        try sqlite.bindU64(advance, 2, state.progress.field);
        try sqlite.bindU64(advance, 3, state.progress.offset);
        try sqlite.bindU64(advance, 4, state.progress.chunk);
        try sqlite.bindI64(advance, 5, @intFromBool(state.progress.skipping));
        try sqlite.expectDone(advance);
        try sqlite.exec(db, "COMMIT");
    }

    fn nextPublication(self: *Sqlite, after: i64) !Publication {
        const stmt = try self.cachedStatic("SELECT key,session_ref,position,kind FROM corpus_publication WHERE key>?1 ORDER BY key LIMIT 1");
        defer sqlite.resetCached(stmt);
        try sqlite.bindI64(stmt, 1, after);
        if (!try row(stmt)) return error.CorruptStore;
        var item: Publication = .{ .key = c.sqlite3_column_int64(stmt, 0), .session = .{}, .position = try positive(stmt, 2), .kind = try kindAt(stmt, 3) };
        try sqlite.readText(stmt, 1, &item.session);
        return item;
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
            if (self.progress.offset > length) return error.CorruptStore;
            while (self.progress.offset < length) {
                const wanted = @min(length - self.progress.offset, self.buffer.len);
                if (wanted > self.budget) return error.CorpusQuantum;
                const count = try reader.readWithAccess(read_context, self.progress.offset, &self.buffer);
                if (count == 0) return error.CorruptStore;
                self.budget -= count;
                var start: usize = 0;
                if (self.progress.skipping) while (start < count and wordByte(self.buffer[start])) {
                    start += 1;
                };
                var end = count;
                if (self.progress.offset + count < length) {
                    while (end > start and wordByte(self.buffer[end - 1])) end -= 1;
                }
                if (end == start) {
                    // A whole window of a single word cannot match a bounded query.
                    self.progress.skipping = true;
                    self.progress.offset += count;
                    continue;
                }
                try self.chunk(field, part, self.progress.offset + start, self.buffer[start..end], false);
                self.progress.skipping = false;
                self.progress.offset += end;
            }
            self.finishField();
        }

        fn chunk(self: *Indexer, field: api.Field, part: ?u32, offset: u64, text: []const u8, linked: bool) !void {
            if (text.len == 0) return;
            if (self.progress.chunk == std.math.maxInt(u24)) return error.CorruptStore;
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
        const stmt = try sqlite.prepare(db, "SELECT rowid,linked IS NOT NULL FROM corpus_fts WHERE corpus_fts MATCH ?1 AND rowid<?2 ORDER BY rowid DESC LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        try sqlite.bindText(stmt, 1, query);
        try sqlite.bindI64(stmt, 2, before * stride);
        if (!try row(stmt)) return null;
        return .{ .key = @divTrunc(c.sqlite3_column_int64(stmt, 0), stride), .linked = c.sqlite3_column_int(stmt, 1) != 0 };
    }

    fn metadata(db: *c.sqlite3, key: i64, filter: *const api.Start, hit: *api.Hit) !bool {
        const stmt = try sqlite.prepare(db, "SELECT p.session_ref,p.position,p.kind,s.label,s.archive_seq IS NOT NULL FROM corpus_publication p JOIN session s USING(session_ref) WHERE p.key=?1");
        defer _ = c.sqlite3_finalize(stmt);
        try sqlite.bindI64(stmt, 1, key);
        if (!try row(stmt)) return error.CorruptStore;
        hit.kind = try kindAt(stmt, 2);
        hit.archived = c.sqlite3_column_int(stmt, 4) != 0;
        if (!filter.kinds.contains(hit.kind) or (filter.archive == .active and hit.archived) or (filter.archive == .archived and !hit.archived)) return false;
        try sqlite.readText(stmt, 0, &hit.session);
        hit.position = try positive(stmt, 1);
        hit.ordinal = 0;
        hit.session_label = null;
        if (c.sqlite3_column_type(stmt, 3) != c.SQLITE_NULL) {
            hit.session_label = .{};
            try sqlite.readText(stmt, 3, &hit.session_label.?);
        }
        return true;
    }

    /// Lists Sessions whose current label holds every word, newest Session first, from
    /// `cursor.labels_before` until the page is full; sets it to 0 once none are left.
    /// Labels are few and short, so this reads them rather than index them.
    fn labelled(db: *c.sqlite3, words: []const []const u8, cursor: *CursorState, out: *api.Page) !void {
        const stmt = try sqlite.prepare(db, "SELECT session_ref,label,next_position-1,archive_seq IS NOT NULL,created_seq FROM session WHERE label IS NOT NULL AND next_position>1 AND created_seq<?1 ORDER BY created_seq DESC");
        defer _ = c.sqlite3_finalize(stmt);
        try sqlite.bindI64(stmt, 1, cursor.labels_before);
        const filter = &cursor.start;
        while (out.count < filter.limit) {
            if (!try row(stmt)) {
                cursor.labels_before = 0;
                return;
            }
            cursor.labels_before = c.sqlite3_column_int64(stmt, 4);
            const archived = c.sqlite3_column_int(stmt, 3) != 0;
            if ((filter.archive == .active and archived) or (filter.archive == .archived and !archived)) continue;
            const text = c.sqlite3_column_text(stmt, 1) orelse return error.CorruptStore;
            const label = text[0..@intCast(c.sqlite3_column_bytes(stmt, 1))];
            const hit = &out.hits[out.count];
            hit.witness_count = 0;
            for (words) |word| {
                if (!try matchText(&hit.witnesses[hit.witness_count], .label, null, 0, label, word)) break;
                hit.witness_count += 1;
            }
            if (hit.witness_count != words.len) continue;
            hit.kind = .label;
            try sqlite.readText(stmt, 0, &hit.session);
            hit.position = try positive(stmt, 2);
            hit.ordinal = 0;
            hit.archived = archived;
            hit.session_label = .{};
            try sqlite.readText(stmt, 1, &hit.session_label.?);
            out.count += 1;
        }
        // A full page leaves its last Session as the bound; an empty next page then ends the labels.
        if (!try row(stmt)) cursor.labels_before = 0;
    }

    fn witness(db: *c.sqlite3, key: i64, word: []const u8, out: *api.Witness) !bool {
        const stmt = try sqlite.prepare(db, "SELECT body,field,part,byte_offset FROM corpus_fts WHERE corpus_fts MATCH ?1 AND rowid>=?2 AND rowid<?3 ORDER BY rowid LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        var query_buffer: [max_match_query_bytes]u8 = undefined;
        try sqlite.bindText(stmt, 1, try matchQuery(&query_buffer, word, false));
        try sqlite.bindI64(stmt, 2, key * stride);
        try sqlite.bindI64(stmt, 3, (key + 1) * stride);
        if (!try row(stmt)) return false;
        const text = c.sqlite3_column_text(stmt, 0) orelse return error.CorruptStore;
        const length: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        const field = std.enums.fromInt(api.Field, c.sqlite3_column_int(stmt, 1)) orelse return error.CorruptStore;
        const part = c.sqlite3_column_int64(stmt, 2);
        const base = std.math.cast(u64, c.sqlite3_column_int64(stmt, 3)) orelse return error.CorruptStore;
        const ordinal = if (part == -1) null else std.math.cast(u32, part) orelse return error.CorruptStore;
        if (!try matchText(out, field, ordinal, base, text[0..length], word)) return error.CorruptStore;
        return true;
    }

    fn matchText(out: *api.Witness, field: api.Field, part: ?u32, base: u64, body: []const u8, word: []const u8) !bool {
        const length = body.len;
        var index: usize = 0;
        while (index < length) {
            if (!wordByte(body[index])) {
                index += 1;
                continue;
            }
            const start = index;
            while (index < length and wordByte(body[index])) index += 1;
            if (!std.ascii.eqlIgnoreCase(word, body[start..index])) continue;
            var lower = start -| 40;
            while (lower < start and (body[lower] & 0xc0) == 0x80) lower += 1;
            var upper = @min(length, lower + api.max_snippet_bytes);
            while (upper > start and upper < length and (body[upper] & 0xc0) == 0x80) upper -= 1;
            out.field = field;
            out.part = part;
            out.byte_offset = base + lower;
            try out.snippet.set(body[lower..upper]);
            out.highlights[0] = .{ .offset = @intCast(start - lower), .length = @intCast(@min(index, upper) - start) };
            return true;
        }
        return false;
    }

    const LinkedMatch = struct {
        words: []const []const u8,
        hit: *api.Hit,

        pub fn linkedCall(self: *LinkedMatch, name: []const u8, description: []const u8) !void {
            for (self.words) |word| {
                const out = &self.hit.witnesses[self.hit.witness_count];
                if (!try matchText(out, .name, null, 0, name, word) and
                    !try matchText(out, .description, null, 0, description, word)) return;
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

    fn verifyWitness(source: anytype, comptime visit: anytype, hit: *const api.Hit, expected: *const api.Witness) !bool {
        var verifier: Verifier = .{ .expected = expected };
        visit(source, hit.session.slice(), hit.position, hit.kind, &verifier) catch |err| switch (err) {
            error.CorpusWitnessRead => return verifier.matched,
            else => return err,
        };
        return false;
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

    const body_query = "body:\"{s}\"";
    const linked_query = " OR linked:" ++ linked_marker;
    const max_match_query_bytes = api.max_query_bytes + body_query.len - "{s}".len + linked_query.len;

    fn matchQuery(buffer: *[max_match_query_bytes]u8, word: []const u8, include_linked: bool) ![]const u8 {
        return if (include_linked)
            std.fmt.bufPrint(buffer, body_query ++ linked_query, .{word})
        else
            std.fmt.bufPrint(buffer, body_query, .{word});
    }

    fn row(stmt: *c.sqlite3_stmt) !bool {
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.StatementFailed,
        };
    }

    fn kindAt(stmt: *c.sqlite3_stmt, column: c_int) !api.Kind {
        const n = c.sqlite3_column_int(stmt, column);
        const kind = std.enums.fromInt(api.Kind, n - 1) orelse return error.CorruptStore;
        return if (kind == .label) error.CorruptStore else kind;
    }

    fn positive(stmt: *c.sqlite3_stmt, column: c_int) !u64 {
        const n = c.sqlite3_column_int64(stmt, column);
        if (n <= 0) return error.CorruptStore;
        return @intCast(n);
    }
};

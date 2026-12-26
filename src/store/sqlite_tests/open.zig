const opening = @import("../opening.zig");
const shared_fixtures = @import("../sqlite_tests.zig");
const std = @import("std");
const platform = @import("../../store_path.zig");
const protocol = @import("../../protocol.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const sqlite = @import("../sqlite.zig");
const rsql = @import("../rsql.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const sqlite_heap_bytes = sqlite.sqlite_heap_bytes;
const testingStoreToolSet = store_testing.testingStoreToolSet;
const testingStore = store_testing.testingSqliteStore;
const createMaximumCanonicalStore = shared_fixtures.createMaximumCanonicalStore;

test "Store open failures return typed errors without unwinding panics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/missing-dir/store.sqlite3", .{root});
    var refused: Store = undefined;
    try std.testing.expectError(error.StoreOpenFailed, opening.open(&refused, std.testing.io, database, root));
}

test "Store target owns SQLite identity routes and neutral diagnostics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var expected: @import("../../bounded.zig").Bounded(protocol.max_store_bytes) = .{};
    try expected.set(root);
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try opening.openTarget(&storage, std.testing.io, .{ .sqlite = path }, root, .{});
    defer storage.close() catch unreachable;
    @memset(&root_buffer, 'x');
    @memset(&path_buffer, 'x');
    try std.testing.expectEqual(.sqlite, storage.kind());
    try std.testing.expectEqualStrings(expected.slice(), storage.storeId());
    try std.testing.expect(storage.admissionDiagnostic().doublewrite == null);
    const diagnostic = try storage.diagnostic();
    try std.testing.expect(diagnostic == .sqlite);
    try std.testing.expectEqualStrings("wal", diagnostic.sqlite.journal_mode.?.slice());
    try std.testing.expect(storage.hostTools().set_id != 0);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "SELECT rui_served('openai')"));
    storage.servedSet().* = .{};
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(storage.sqliteDatabase(), "SELECT rui_served('openai')"));
}

test "a paused served name stays served but is not admitted until resumed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    storage.changePauses(.{ .pause = .{ .name = "openai", .until_ms = std.math.maxInt(i64) } });
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "SELECT rui_served('openai')"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(storage.sqliteDatabase(), "SELECT rui_admits('openai')"));
    storage.changePauses(.{ .lift = "openai" });
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "SELECT rui_admits('openai')"));
}

test "Store target SQLite tail failure closes statements and releases the heap limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty_tool_set: tool_defs.HostToolSet = .{ .records = &.{}, .digests = &.{} };
    var refused: Store = undefined;
    try std.testing.expectError(error.InvalidHostToolSet, testingStoreToolSet(&refused, &tmp, std.testing.io, &empty_tool_set));
    try std.testing.expectEqual(@as(i64, 0), c.sqlite3_hard_heap_limit64(-1));
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try std.testing.expect(storage.hostTools().set_id != 0);
}

test "an outside SQLite writer cannot take the open Store's lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
    const database = try std.fmt.bufPrintSentinel(&database_buffer, "{s}/store.sqlite3", .{root}, 0);
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, database, root);
    var storage_open = true;
    defer if (storage_open) storage.close() catch unreachable;

    var blocker: ?*c.sqlite3 = null;
    try std.testing.expectEqual(
        @as(c_int, c.SQLITE_OK),
        c.sqlite3_open_v2(
            database.ptr,
            &blocker,
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX,
            null,
        ),
    );
    var blocker_open = true;
    defer if (blocker_open) {
        _ = c.sqlite3_close(blocker);
    };
    try std.testing.expectEqual(
        @as(c_int, c.SQLITE_BUSY),
        c.sqlite3_exec(blocker, "BEGIN IMMEDIATE", null, null, null),
    );

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration(
        "busy-save",
        "",
        workspace,
        "model-a",
    );
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    try std.testing.expect(!storage.isFenced());

    try std.testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_close(blocker));
    blocker_open = false;
    try storage.close();
    storage_open = false;

    var reopened: Store = undefined;
    try opening.open(&reopened, std.testing.io, database, root);
    defer reopened.close() catch unreachable;
    try std.testing.expect((try store_testing.observeCommandForTesting(&reopened, "busy-save")).status != .absent);
    try std.testing.expect((try reopened.inspectSessionForTesting(configured.accepted.session.slice())).found);
}

test "an opened Store keeps no SQLite cache it could release, empty or populated" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
    const database = try std.fmt.bufPrintSentinel(&database_buffer, "{s}/store.sqlite3", .{root}, 0);
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var last_session: ?[]const u8 = null;
    var session_buffer: [64]u8 = undefined;
    for ([_]usize{ 0, 64 }) |sessions| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, database, root);
        const opened_cache = (try storage.diagnostic()).sqlite.cache_used_bytes.?;
        _ = c.sqlite3_db_release_memory(storage.sqliteDatabase());
        try std.testing.expectEqual((try storage.diagnostic()).sqlite.cache_used_bytes.?, opened_cache);
        if (last_session) |session| try std.testing.expect((try storage.inspectSessionForTesting(session)).found);
        for (0..sessions) |index| {
            var name_buffer: [32]u8 = undefined;
            var command = try completeConfiguration(try std.fmt.bufPrint(&name_buffer, "populate-{d}", .{index}), "", workspace, "model-a");
            const configured = try storage.configure(&command, .{});
            const session = configured.accepted.session.slice();
            @memcpy(session_buffer[0..session.len], session);
            last_session = session_buffer[0..session.len];
        }
        try storage.close();
    }
    var reopened: Store = undefined;
    try opening.open(&reopened, std.testing.io, database, root);
    defer reopened.close() catch unreachable;
    const opened_cache = (try reopened.diagnostic()).sqlite.cache_used_bytes.?;
    _ = c.sqlite3_db_release_memory(reopened.sqliteDatabase());
    try std.testing.expectEqual((try reopened.diagnostic()).sqlite.cache_used_bytes.?, opened_cache);
    try std.testing.expect((try reopened.inspectSessionForTesting(last_session.?)).found);
}

test "settle syncs on the helper thread, once for every write since the last request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try sqlite.exec(storage.sqliteDatabase(), "CREATE TABLE settle_probe(x)");
    try storage.settle();
    const durability = storage.syncerForTesting();
    try std.testing.expect(durability.thread != null);
    const requested = durability.request(store_testing.engineOf(storage.testingLane()), storage.commitGeneration()).?;
    try std.testing.expectEqual(requested, durability.request(store_testing.engineOf(storage.testingLane()), storage.commitGeneration()).?);
    try sqlite.exec(storage.sqliteDatabase(), "INSERT INTO settle_probe VALUES (1)");
    try storage.settle();
    try std.testing.expectEqual(requested + 1, durability.request(store_testing.engineOf(storage.testingLane()), storage.commitGeneration()).?);
    try std.testing.expect(durability.durable(requested + 1));
    try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
    try std.testing.expect(!storage.isFenced());
}

test "a launch's ticket is durable once synced, pending until then, and lost once the Store is fenced" {
    for ([_]enum { sync_failed, other_fence }{ .sync_failed, .other_fence }) |cause| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch {};
        try sqlite.exec(storage.sqliteDatabase(), "CREATE TABLE ticket_probe(x)");
        try storage.settle();
        try sqlite.exec(storage.sqliteDatabase(), "INSERT INTO ticket_probe VALUES (1)");
        const landed_set = try storage.durableTicket();
        try std.testing.expectEqual(@as(u8, 1), landed_set.len);
        const landed = landed_set.items[0];
        const next: store_core.Ticket = .{ .lane = landed.lane, .serial = landed.serial + 1 };
        try std.testing.expect(storage.syncerForTesting().wait(landed.serial));
        try std.testing.expectEqual(.durable, storage.ticketSetState(&landed_set));
        try std.testing.expectEqual(.pending, storage.ticketState(next));
        switch (cause) {
            .sync_failed => {
                var fault: store_testing.TestingWalSyncFault = undefined;
                try fault.arm(&storage);
                defer fault.disarm();
                try sqlite.exec(storage.sqliteDatabase(), "INSERT INTO ticket_probe VALUES (2)");
                try std.testing.expectError(error.StoreFenced, storage.durableTicket());
            },
            .other_fence => store_core.fence(&storage, error.CanonicalStorageFull) catch {},
        }
        try std.testing.expectEqual(.lost, storage.ticketState(next));
        try std.testing.expectEqual(.durable, storage.ticketSetState(&landed_set));
        try std.testing.expectError(error.StoreFenced, storage.durableTicket());
    }
}

test "production Store applies finite durable SQLite settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA busy_timeout"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA foreign_keys"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA mmap_size"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA temp_store"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA synchronous"));
    const Sqlite = @import("../engine/Sqlite.zig");
    try std.testing.expectEqual(@as(u32, Sqlite.checkpoint_frames), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA wal_autocheckpoint"));
    try std.testing.expectEqual(@as(u32, Sqlite.wal_size_limit), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA journal_size_limit"));
    try std.testing.expect(Sqlite.wal_size_limit >= Sqlite.checkpoint_frames * (4096 + 24) + 32);
    try std.testing.expectEqualStrings("exclusive", (sqlite.diagnosticTextPragma(storage.sqliteDatabase(), "PRAGMA locking_mode") orelse return error.TestUnexpectedResult).slice());
    try std.testing.expectEqual(@as(u32, 4096), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA page_size"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA trusted_schema"));
    try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_threadsafe());
    try std.testing.expectEqual(@as(i64, sqlite_heap_bytes), c.sqlite3_hard_heap_limit64(-1));
    try std.testing.expectEqual(@as(c_int, rsql.max_sql_bytes), c.sqlite3_limit(storage.sqliteDatabase(), c.SQLITE_LIMIT_SQL_LENGTH, -1));
    try std.testing.expectEqual(@as(c_int, 65), c.sqlite3_limit(storage.sqliteDatabase(), c.SQLITE_LIMIT_VARIABLE_NUMBER, -1));
    try std.testing.expectEqual(@as(c_int, 72), c.sqlite3_limit(storage.sqliteDatabase(), c.SQLITE_LIMIT_COLUMN, -1));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_limit(storage.sqliteDatabase(), c.SQLITE_LIMIT_ATTACHED, -1));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_limit(storage.sqliteDatabase(), c.SQLITE_LIMIT_WORKER_THREADS, -1));

    const diagnostic = (try storage.diagnostic()).sqlite;
    try std.testing.expectEqual(@as(?u64, sqlite_heap_bytes), diagnostic.hard_heap_limit_bytes);
    try std.testing.expectEqual(@as(?u64, 4096), diagnostic.page_size_bytes);
    try std.testing.expectEqual(@as(?i64, -1024), diagnostic.cache_size_setting);
    try std.testing.expect(diagnostic.cache_spill_threshold.? > 0);
    try std.testing.expectEqual(@as(?u64, 0), diagnostic.mmap_size_bytes);
    try std.testing.expectEqual(@as(?i64, 1), diagnostic.synchronous);
    try std.testing.expectEqual(@as(?i64, 1), diagnostic.temp_store);
    try std.testing.expectEqual(@as(?u64, 0), diagnostic.busy_timeout_ms);
    try std.testing.expectEqualStrings("wal", diagnostic.journal_mode.?.slice());
    try std.testing.expect(diagnostic.process_memory_current_bytes != null);
    try std.testing.expect(diagnostic.process_memory_highwater_bytes != null);
    try std.testing.expect(diagnostic.cache_used_bytes != null);
    try std.testing.expect(diagnostic.cache_spills != null);
    const over_limit = c.sqlite3_malloc64(sqlite_heap_bytes + 1);
    defer c.sqlite3_free(over_limit);
    try std.testing.expect(over_limit == null);
}

fn rawContentCount(path: []const u8) !?u64 {
    var path_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    if (c.sqlite3_open(try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0), &raw) != c.SQLITE_OK) return error.StoreOpenFailed;
    const statement = sqlite.prepare(raw.?, "SELECT count(*) FROM content") catch return null;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.QueryFailed;
    return @intCast(c.sqlite3_column_int64(statement, 0));
}

test "Store WAL lifecycle at the maximum path: sidecars, lock ownership, crash copy, checkpoint and restore" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const vfs = c.sqlite3_vfs_find(null) orelse return error.SqliteVfsUnavailable;
    try std.testing.expectEqual(@as(c_int, 512), vfs.*.mxPathname);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store_buffer: [protocol.max_store_bytes]u8 = undefined;
    const store_path = try createMaximumCanonicalStore(&tmp, &store_buffer);
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}{s}", .{ store_path, platform.database_suffix });
    try std.testing.expectEqual(@as(usize, platform.max_database_path_bytes), database.len);
    var wal_buffer: [platform.max_database_path_bytes + "-wal".len]u8 = undefined;
    const wal = try std.fmt.bufPrint(&wal_buffer, "{s}-wal", .{database});
    var shm_buffer: [platform.max_database_path_bytes + "-shm".len]u8 = undefined;
    const shm = try std.fmt.bufPrint(&shm_buffer, "{s}-shm", .{database});
    var journal_buffer: [platform.max_database_path_bytes + "-journal".len]u8 = undefined;
    const journal = try std.fmt.bufPrint(&journal_buffer, "{s}-journal", .{database});
    try tmp.dir.createDir(io, "crash", .default_dir);
    try tmp.dir.createDir(io, "database-only", .default_dir);

    var storage: Store = undefined;
    try opening.open(&storage, io, database, store_path);
    var storage_open = true;
    defer if (storage_open) storage.close() catch unreachable;
    try store_testing.sqlite_only.exec(&storage, "INSERT INTO content(digest,byte_length,private,payload) VALUES(randomblob(32),0,0,zeroblob(0))", .{});
    const crash_rows = try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM content", .{});
    try std.testing.expect((try cwd.statFile(io, wal, .{})).size > 0);
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, shm, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, journal, .{}));

    {
        var path_buffer: [platform.max_database_path_bytes + 1:0]u8 = undefined;
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(try std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{database}, 0), &raw, c.SQLITE_OPEN_READONLY, null));
        var statement: ?*c.sqlite3_stmt = null;
        const prepared = c.sqlite3_prepare_v2(raw, "SELECT count(*) FROM content", -1, &statement, null);
        defer _ = c.sqlite3_finalize(statement);
        try std.testing.expect(prepared == c.SQLITE_BUSY or (prepared == c.SQLITE_OK and c.sqlite3_step(statement) == c.SQLITE_BUSY));
    }
    var refused: Store = undefined;
    if (opening.open(&refused, io, database, store_path)) |_| return error.TestUnexpectedResult else |_| {}
    _ = c.sqlite3_hard_heap_limit64(sqlite_heap_bytes);

    try cwd.copyFile(database, tmp.dir, "crash/rui.sqlite3", io, .{});
    try cwd.copyFile(wal, tmp.dir, "crash/rui.sqlite3-wal", io, .{});
    try cwd.copyFile(database, tmp.dir, "database-only/rui.sqlite3", io, .{});

    const Sqlite = @import("../engine/Sqlite.zig");
    for (0..Sqlite.checkpoint_frames * 4096 / 6291456 + 1) |_| {
        try store_testing.sqlite_only.exec(&storage, "INSERT INTO content(digest,byte_length,private,payload) VALUES(randomblob(32),6291456,0,zeroblob(6291456))", .{});
    }
    try store_testing.sqlite_only.exec(&storage, "INSERT INTO content(digest,byte_length,private,payload) VALUES(randomblob(32),0,0,zeroblob(0))", .{});
    try std.testing.expect((try cwd.statFile(io, database, .{})).size > 6291456);
    try std.testing.expect((try cwd.statFile(io, wal, .{})).size <= Sqlite.wal_size_limit);
    try storage.close();
    storage_open = false;
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, wal, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, shm, .{}));

    try tmp.dir.copyFile("crash/rui.sqlite3", cwd, database, io, .{});
    try tmp.dir.copyFile("crash/rui.sqlite3-wal", cwd, wal, io, .{});
    try opening.open(&storage, io, database, store_path);
    storage_open = true;
    try std.testing.expectEqual(crash_rows, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    var database_only_buffer: [protocol.max_store_bytes + 32]u8 = undefined;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const database_only = try std.fmt.bufPrint(&database_only_buffer, "{s}/database-only/rui.sqlite3", .{root});
    const surviving = try rawContentCount(database_only);
    try std.testing.expect(surviving == null or surviving.? < crash_rows);
}

test "measurement Store can disable cache spill without changing other limits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try opening.openTarget(
        &storage,
        std.testing.io,
        .{ .sqlite = database },
        root,
        .{ .cache_spill = false },
    );
    defer storage.close() catch unreachable;

    const diagnostic = (try storage.diagnostic()).sqlite;
    try std.testing.expectEqual(@as(?i64, 0), diagnostic.cache_spill_threshold);
    try std.testing.expectEqual(@as(?u64, sqlite_heap_bytes), diagnostic.hard_heap_limit_bytes);
    try std.testing.expectEqual(@as(?i64, -1024), diagnostic.cache_size_setting);
    try std.testing.expectEqual(@as(?i64, 1), diagnostic.synchronous);
    try std.testing.expectEqualStrings("wal", diagnostic.journal_mode.?.slice());
}

test "measurement Store can force a smaller SQLite cache without changing production defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});

    var storage: Store = undefined;
    try opening.openTarget(&storage, std.testing.io, .{ .sqlite = database }, root, .{ .cache_kib = 32 });
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(?i64, -32), (try storage.diagnostic()).sqlite.cache_size_setting);
    var refused: Store = undefined;

    try std.testing.expectError(
        error.InvalidSqliteCacheSize,
        opening.openTarget(&refused, std.testing.io, .{ .sqlite = database }, root, .{ .cache_kib = 0 }),
    );
    try std.testing.expectError(
        error.InvalidSqliteCacheSize,
        opening.openTarget(&refused, std.testing.io, .{ .sqlite = database }, root, .{ .cache_kib = 4097 }),
    );
}

test "a damaged chat neither stops the Store opening nor hides a healthy chat that sorts after a page of them" {
    const damages = [_][]const [:0]const u8{
        &.{"UPDATE session SET workspace_key=0 WHERE session_ref<>?1"},
        &.{"UPDATE session_state SET effort_override='damaged' WHERE session_ref<>?1"},
        &.{ "UPDATE session SET session_ref=session_ref||'0' WHERE session_ref<>?1", "UPDATE session_state SET session_ref=session_ref||'0' WHERE session_ref<>?1" },
        &.{
            "UPDATE session_state SET session_ref=(SELECT printf('!%05d',session.rowid) FROM session WHERE session.session_ref=session_state.session_ref) WHERE session_ref<>?1",
            "UPDATE session SET session_ref=printf('!%05d',rowid) WHERE session_ref<>?1",
        },
    };
    for (damages) |damage| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
        var storage: Store = undefined;
        try opening.openTarget(&storage, std.testing.io, .{ .sqlite = path }, root, .{});
        var healthy = try store_testing.configureTestSession(&storage, "chat-0");
        for (1..@import("../domain/head_derivation.zig").Page.capacity + 2) |at| {
            var key: [8]u8 = undefined;
            const session = try store_testing.configureTestSession(&storage, try std.fmt.bufPrint(&key, "chat-{d}", .{at}));
            if (std.mem.lessThan(u8, healthy.slice(), session.slice())) healthy = session;
        }
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
        for (damage) |sql| try store_testing.sqlite_only.withoutForeignKeys(&storage, sql, .{healthy.slice()});
        try store_testing.sqlite_only.withoutForeignKeys(&storage, "UPDATE session_state SET detail=NULL", .{});
        try storage.close();
        try opening.openTarget(&storage, std.testing.io, .{ .sqlite = path }, root, .{ .testing_oracles = false });
        defer storage.close() catch unreachable;
        try store_testing.submitTestMessage(&storage, &tmp, "after-damage", "after-damage", healthy.slice(), "Still here");
        try std.testing.expectEqualStrings(healthy.slice(), &(try storage.admitNextModelAttempt(.{})).?.permit.binding.session);
    }
}

test "a negative id, the only one in its table, does not stop the Store opening" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    const session = try store_testing.configureTestSession(&storage, "negative-ids");
    try store_testing.handDelete(&storage, "INSERT INTO birth_reservation(sender_ref,sender_birth,target_ref,birth_id,command_key,input_digest,source,request_id) VALUES(?1,1,'v948er',-1,'negative-child',?2,'attached_agent',700)", .{ session.slice(), store_testing.Blob{ .bytes = &@as([32]u8, @splat(0)) } });
    try store_testing.handDelete(&storage, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position) VALUES(-1,?1,'zzzzzz','ending',1,1)", .{session.slice()});
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    _ = try store_testing.configureTestSession(&storage, "after-negative-ids");
}

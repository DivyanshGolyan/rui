const opening = @import("../opening.zig");
const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const platform = @import("../../store_path.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const configuration_domain = @import("../domain/configuration.zig");
const store_schema = @import("../schema.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const configureTestSession = store_testing.configureTestSession;
const schema_version = store_schema.schema_version;
const testingBytesContent = tests.testingBytesContent;
const createMaximumCanonicalStore = shared_fixtures.createMaximumCanonicalStore;
const freshStoreWithExpectedRows = shared_fixtures.freshStoreWithExpectedRows;
const openRaw = shared_fixtures.openRaw;
const storeId = shared_fixtures.storeId;
const writeRows = shared_fixtures.writeRows;

test "a Store at the migration baseline with its rows takes every migration at open and reads as a fresh Store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var migrated_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const migrated = try std.fmt.bufPrint(&migrated_buffer, "{s}/migrated.sqlite3", .{root});
    var fresh_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&fresh_buffer, "{s}/fresh.sqlite3", .{root});
    {
        const raw = try openRaw(migrated);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, store_schema.migration_baseline }));
        const meta = try sqlite.prepare(raw, std.fmt.comptimePrint("INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version',?1),('store_selector',?2),('format','{d}')", .{store_schema.migration_baseline}));
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, protocol.wire_version);
        try sqlite.bindText(meta, 2, root);
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF");
        try sqlite.exec(raw, store_testing.baseline_rows);
    }
    var storage: Store = undefined;
    opening.open(&storage, std.testing.io, migrated, root) catch |err| {
        std.debug.print("the Store at the migration baseline did not open: {s}\n", .{@errorName(err)});
        return err;
    };
    try storage.close();
    try freshStoreWithExpectedRows(fresh, root);

    var migrated_rows: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer migrated_rows.deinit();
    var fresh_rows: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer fresh_rows.deinit();
    {
        const raw = try openRaw(migrated);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(store_schema.schema_version, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try writeRows(raw, &migrated_rows.writer);
    }
    try std.testing.expect(!std.mem.eql(u8, &try storeId(migrated), &try storeId(fresh)));
    {
        const raw = try openRaw(fresh);
        defer _ = c.sqlite3_close(raw);
        try writeRows(raw, &fresh_rows.writer);
    }
    try std.testing.expect(migrated_rows.written().len > 1000);
    try std.testing.expectEqualStrings(fresh_rows.written(), migrated_rows.written());
    var plain_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const plain = try std.fmt.bufPrint(&plain_buffer, "{s}/plain.sqlite3", .{root});
    {
        const raw = try openRaw(plain);
        defer _ = c.sqlite3_close(raw);
        try store_schema.bootstrapIn(raw, root, .plain);
    }
    var migrated_objects: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer migrated_objects.deinit();
    var fresh_objects: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer fresh_objects.deinit();
    try writeObjects(migrated, &migrated_objects.writer);
    try writeObjects(plain, &fresh_objects.writer);
    try std.testing.expectEqualStrings(fresh_objects.written(), migrated_objects.written());
    for ([_][]const u8{ migrated, fresh, plain }) |path| {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM sqlite_schema s,pragma_index_info(s.name) part " ++
            "WHERE s.type='index' AND part.name IN ('created_at','updated_at') AND (SELECT count(*) FROM pragma_index_info(s.name))=1"));
    }
}

fn writeObjects(path: []const u8, out: *std.Io.Writer) !void {
    const raw = try openRaw(path);
    defer _ = c.sqlite3_close(raw);
    const statement = try sqlite.prepare(raw, "SELECT type,name,replace(ifnull(sql,''),char(10),'') FROM sqlite_schema ORDER BY type,name");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        for (0..3) |column| try out.print("{s}\n", .{std.mem.span(c.sqlite3_column_text(statement, @intCast(column)))});
    }
}

test "schema 79 preserves legacy refusal diagnostics without inventing input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/format-77.sqlite3", .{root});
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        for (store_schema.migrations) |step| {
            if (step.from >= 77) break;
            for (step.sqlite) |statement| try sqlite.exec(raw, statement);
        }
        try store_testing.sqliteExec(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',?1),('format','77')", .{root});
        try sqlite.exec(raw, "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'legacy-refusal-diagnostic',2,'absent',zeroblob(32),content_id,NULL,0,'skill_file_unavailable',0,0,1000 FROM content WHERE private=0 ORDER BY content_id LIMIT 1");
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version=77;PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF", .{store_schema.application_id}));
    }
    for (0..2) |_| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key='legacy-refusal-diagnostic' AND primary_content_id IS NULL AND secondary_content_id IS NOT NULL", .{}));
        const diagnostic = try storage.commandResult("legacy-refusal-diagnostic");
        try std.testing.expectEqual(diagnostic.length, try store_testing.queryU64(&storage, "SELECT c.byte_length FROM content c JOIN command cmd ON cmd.secondary_content_id=c.content_id WHERE cmd.command_key='legacy-refusal-diagnostic'", .{}));
        const observed = try store_testing.observeCommandForTesting(&storage, "legacy-refusal-diagnostic");
        try std.testing.expect(observed.status == .rejected and observed.kind.message == null);
    }
}

test "schema 74 migration deletes a populated Store's wire label, whatever it reads, and preserves its rows" {
    for ([_][]const u8{ "16", "unknown-label" }) |label| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/format-73.sqlite3", .{root});
        const previous: u32 = 73;
        {
            const raw = try openRaw(path);
            defer _ = c.sqlite3_close(raw);
            try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
            try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
            try sqlite.exec(raw, store_testing.baseline_rows);
            inline for (store_schema.migrations) |step| if (step.from < previous) {
                inline for (step.sqlite) |sql| try sqlite.exec(raw, sql);
            };
            const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version',?1),('store_selector',?2),('format','73')");
            defer _ = c.sqlite3_finalize(meta);
            try sqlite.bindText(meta, 1, label);
            try sqlite.bindText(meta, 2, root);
            try sqlite.expectDone(meta);
            try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, previous }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM store_meta WHERE meta_key='wire_version'", .{}));
        }
        const original_id = try storeId(path);
        for (0..2) |_| {
            var storage: Store = undefined;
            try opening.open(&storage, std.testing.io, path, root);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE format=?1", .{@as(u64, store_schema.schema_version)}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p'", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
        }
        try std.testing.expectEqualStrings(&original_id, &try storeId(path));
    }
}

test "schema 72 migration opens a populated wire 15 Store and preserves its rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/wire-15.sqlite3", .{root});
    const previous: u32 = 71;
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        inline for (store_schema.migrations) |step| if (step.from < previous) {
            inline for (step.sqlite) |sql| try sqlite.exec(raw, sql);
        };
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','15'),('store_selector',?1),('format','71')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, previous }));
    }
    for (0..2) |_| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE format=?1", .{@as(u64, store_schema.schema_version)}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p'", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
    }
}

test "schema 71 migration opens a populated wire 14 Store and preserves its rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/wire-14.sqlite3", .{root});
    const previous: u32 = 70;
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        inline for (store_schema.migrations) |step| if (step.from < previous) {
            inline for (step.sqlite) |sql| try sqlite.exec(raw, sql);
        };
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','14'),('store_selector',?1),('format','70')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, previous }));
    }
    for (0..2) |_| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE format=?1", .{@as(u64, store_schema.schema_version)}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p'", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
    }
}

test "schema 70 migration opens a populated wire 13 Store and preserves its rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/wire-13.sqlite3", .{root});
    const previous: u32 = 69;
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        inline for (store_schema.migrations) |step| if (step.from < previous) {
            inline for (step.sqlite) |sql| try sqlite.exec(raw, sql);
        };
        try sqlite.exec(raw, "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='brhkcj'");
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','13'),('store_selector',?1),('format','69')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, previous }));
    }
    for (0..2) |_| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM store WHERE format=?1", .{@as(u64, store_schema.schema_version)}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p'", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
        try tests.expectWireMigrationFacts(&storage, &tmp);
    }
}

test "schema 66 migration freezes actual effort emission and prior admitted fallback" {
    for (std.enums.values(store_testing.EffortMigrationChoice)) |choice| for ([_]bool{ false, true }) |legacy_codec| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/effort-65.sqlite3", .{root});
        const previous: u32 = 65;
        {
            const raw = try openRaw(path);
            defer _ = c.sqlite3_close(raw);
            try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
            try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
            try sqlite.exec(raw, store_testing.baseline_rows);
            inline for (store_schema.migrations) |step| if (step.from < previous) {
                inline for (step.sqlite) |sql| try sqlite.exec(raw, sql);
            };
            try sqlite.exec(raw, store_testing.operation_effort_migration_seed);
            try sqlite.exec(raw, choice.sql());
            if (legacy_codec) try sqlite.exec(raw, "UPDATE session SET codec='openai-responses/1' WHERE session_ref='d8mv7p'");
            try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d}", .{ store_schema.application_id, previous }));
            const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','12'),('store_selector',?1),('format',?2)");
            defer _ = c.sqlite3_finalize(meta);
            try sqlite.bindText(meta, 1, root);
            try sqlite.bindText(meta, 2, std.fmt.comptimePrint("{d}", .{previous}));
            try sqlite.expectDone(meta);
        }
        for (0..2) |_| {
            var storage: Store = undefined;
            try opening.open(&storage, std.testing.io, path, root);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=1 AND reasoning_effort='low' AND previous_reasoning_effort IS NULL AND (SELECT r.effort_source_revision FROM session_revision r WHERE r.session_ref=model_call.session_ref AND r.revision=model_call.settings_revision)=1 AND effort_update=0 AND previous_effort_override IS NULL", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=99 AND previous_effort_override IS NULL AND previous_reasoning_effort='low' AND (SELECT r.effort_source_revision FROM session_revision r WHERE r.session_ref=model_call.session_ref AND r.revision=model_call.settings_revision)=2 AND effort_update=?1", .{@intFromBool(!legacy_codec)}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=100 AND previous_reasoning_effort='high' AND (SELECT r.effort_source_revision FROM session_revision r WHERE r.session_ref=model_call.session_ref AND r.revision=model_call.settings_revision)=2 AND effort_update=0", .{}));
            const emitted = !legacy_codec and choice != .back_to_top;
            const source: u64 = if (choice == .retained) 2 else 3;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=101 AND previous_reasoning_effort='high' AND (SELECT r.effort_source_revision FROM session_revision r WHERE r.session_ref=model_call.session_ref AND r.revision=model_call.settings_revision)=?1 AND effort_update=?2 AND resolution_code IS NULL", .{ source, @intFromBool(emitted) }));
            if (choice == .legacy_new_choice) {
                try store_testing.exec(&storage, "UPDATE session_revision SET refused_operation_id=99,refused_position=30,refused_at=1793781802 WHERE session_ref='d8mv7p' AND revision=2 AND refused_operation_id IS NULL", .{});
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session s JOIN session_revision r ON r.session_ref=s.session_ref AND r.revision=s.revision WHERE s.session_ref='d8mv7p' AND " ++ configuration_domain.reasoningEffortOverrideSql("r") ++ "='xhigh'", .{}));
                try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT effort_source_revision FROM session_revision WHERE session_ref='d8mv7p' AND revision=3", .{}));
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
        }
    };
}

test "the previous Store format keeps its change rows as its revision's changed fields and reads a later effort refusal beside them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/previous.sqlite3", .{root});
    const previous: u32 = 65;
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version',?1),('store_selector',?2),('format',?3)");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, "12");
        try sqlite.bindText(meta, 2, root);
        try sqlite.bindText(meta, 3, std.fmt.comptimePrint("{d}", .{previous}));
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        inline for (store_schema.migrations) |step| if (step.from < previous) {
            inline for (step.sqlite) |sql| try sqlite.exec(raw, sql ++ ";");
        };
        try sqlite.exec(raw, "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES('effort-migration',1,'d8mv7p',zeroblob(32),1,'',2,0,100)");
        try sqlite.exec(raw, "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label) " ++
            "SELECT session_ref,2,'effort-migration',workspace,provider,model,instructions_content_id,0,tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,'high',label FROM session_revision WHERE session_ref='d8mv7p' AND revision=1");
        try sqlite.exec(raw, "UPDATE session SET codec='openai-responses/2',revision=2,reasoning_effort='high',next_position=9 WHERE session_ref='d8mv7p'");
        try sqlite.exec(raw, "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at) VALUES('d8mv7p',6,0,2,'reasoning_effort',1793781800)");
        try sqlite.exec(raw, "UPDATE model_operation SET reasoning_effort='low' WHERE operation_id=1");
        try sqlite.exec(raw, "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,reasoning_effort,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id) VALUES(99,1,'d8mv7p',2,1,7,0,'high',1,0,1793781800,4)");
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version={d};UPDATE store_meta SET meta_value='{d}' WHERE meta_key='format'", .{ store_schema.application_id, previous, previous }));
    }
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    try storage.close();
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(store_schema.schema_version, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
        const effort_bit = @as(u64, 1) << @backingInt(@import("../../session_settings.zig").SessionField.reasoning_effort);
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM session_revision WHERE session_ref='d8mv7p' AND revision=2 AND changed_fields=?1 AND change_position=6 AND changed_at=1793781800 AND refused_operation_id IS NULL", .{effort_bit}));
        try sqlite.exec(raw, "UPDATE session_revision SET refused_operation_id=99,refused_position=8,refused_at=1793781801 WHERE session_ref='d8mv7p' AND revision=2");
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
    }
    try opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    var request: protocol.ActivityPage = .{ .kinds = .initOne(.session_changed) };
    try request.session.set("d8mv7p");
    const page = try store_core.activityPageForTesting(&storage, request);
    try std.testing.expectEqual(@as(usize, 2), page.count);
    try std.testing.expectEqual(protocol.SessionField.reasoning_effort_refused, page.items[1].value.session_changed.field);
    try std.testing.expect(page.items[1].value.session_changed.report.isEmpty());
}

test "schema 57 refusal rows migrate to wire 10 without changing command identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    const Legacy = struct {
        const cases = [_]struct { key: []const u8, target: []const u8, code: protocol.MessageRejection }{
            .{ .key = "legacy-empty-addressed", .target = "", .code = .invalid_session_reference },
            .{ .key = "legacy-invalid-addressed", .target = &@as([protocol.max_session_bytes]u8, @splat('A')), .code = .invalid_session_reference },
            .{ .key = "legacy-unknown-addressed", .target = "absent", .code = .unknown_session },
        };

        fn expectCommands(database: *c.sqlite3, commands: []const wire_request.MessageCommand, comptime table: []const u8) !void {
            for (commands, cases, 0..) |*command, case, index| {
                const digest = command.semanticDigest();
                try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(database, "SELECT count(*) FROM " ++ table ++ " c " ++
                    "WHERE c.command_key=?1 AND c.kind=2 AND c.target=?2 AND c.input_digest=?3 " ++
                    "AND c.accepted=0 AND c.code=?4 AND c.command_seq=?5 AND c.revision=0 AND c.created=0 " ++
                    "AND c.primary_content_id IS NULL AND c.secondary_content_id IS NULL", .{ case.key, case.target, store_testing.Blob{ .bytes = &digest }, @tagName(case.code), 1000 + index }));
            }
            try std.testing.expectEqual(@as(u64, 12), try store_testing.sqliteQueryU64(database, "SELECT count(*) FROM " ++ table, .{}));
            try std.testing.expectEqual(@as(u64, 9), try store_testing.sqliteQueryU64(database, (if (comptime std.mem.eql(u8, table, "command")) "SELECT next_position FROM session_state" else "SELECT next_position FROM session") ++ " WHERE session_ref='brhkcj'", .{}));
        }

        fn expectSaved(database: *c.sqlite3, commands: []const wire_request.MessageCommand) !void {
            try expectCommands(database, commands, "core_command");
            for (cases, 0..) |case, index| {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(database, "SELECT count(*) FROM sent_rejection s " ++
                    "WHERE s.command_key=?1 AND s.sender_session_ref='brhkcj' AND s.sender_position=?2 AND s.rejected_at=?3", .{ case.key, 6 + index, 1793781800 + index }));
            }
            try std.testing.expectEqual(@as(u64, 3), try store_testing.sqliteQueryU64(database, "SELECT count(*) FROM sent_rejection", .{}));
        }
    };
    var payload: wire_request.MessageCommand = .{ .text = try testingBytesContent(&tmp, "legacy-refused-body", "a saved rejected Message") };
    defer payload.removeTemporaryContent(std.testing.io) catch unreachable;
    const commands = try arena.alloc(wire_request.MessageCommand, Legacy.cases.len);
    for (commands, Legacy.cases) |*command, case| {
        command.* = .{ .text = payload.text };
        try command.key.set(case.key);
        try command.session.set(case.target);
    }
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        for (store_schema.migrations) |step| {
            if (step.from >= 57) break;
            for (step.sqlite) |statement| try sqlite.exec(raw, statement);
        }
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version=57;PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF", .{store_schema.application_id}));
        try store_testing.sqliteExec(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','9'),('store_selector',?1),('format','57')", .{root});
        for (commands, Legacy.cases, 0..) |*command, case, index| {
            const digest = command.semanticDigest();
            try store_testing.sqliteExec(raw, "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,2,?2,?3,0,?4,0,0,?5)", .{ case.key, case.target, store_testing.Blob{ .bytes = &digest }, @tagName(case.code), 1000 + index });
            try store_testing.sqliteExec(raw, "INSERT INTO sent_rejection(command_key,sender_session_ref,sender_position,rejected_at) VALUES(?1,'brhkcj',?2,?3)", .{ case.key, 6 + index, 1793781800 + index });
        }
        try sqlite.exec(raw, "UPDATE session SET next_position=9 WHERE session_ref='brhkcj'");
        try Legacy.expectSaved(raw, commands);
        try std.testing.expectEqual(@as(u32, 57), try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM store_meta WHERE meta_key='wire_version' AND meta_value='9'", .{}));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_foreign_key_check"));
    }
    for (0..2) |_| {
        var storage: Store = undefined;
        try opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(store_schema.schema_version, try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u64, store_schema.schema_version), try store_testing.sqlite_only.queryU64(&storage, "SELECT format FROM store", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
        try Legacy.expectCommands(storage.sqliteDatabase(), commands, "command");
        for (commands, Legacy.cases) |*command, case| {
            const replay = storage.submitMessageWithModel(command, null, .{});
            try std.testing.expect(replay == .rejected);
            try std.testing.expect(replay.rejected.replayed);
            try std.testing.expectEqual(case.code, replay.rejected.code);
        }
        try Legacy.expectCommands(storage.sqliteDatabase(), commands, "command");
    }
}

test "schema 53 moves forward with loaded tools defaulting to NULL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        for (store_schema.migrations) |step| {
            if (step.from >= 53) break;
            for (step.sqlite) |statement| try sqlite.exec(raw, statement);
        }
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version=53", .{store_schema.application_id}));
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version',?1),('store_selector',?2),('format','53')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, protocol.wire_version);
        try sqlite.bindText(meta, 2, root);
        try sqlite.expectDone(meta);
        try sqlite.exec(raw, "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES" ++
            "('legacy-configure',1,'',X'e983bd4a7dce4a1ec777d065815928f654ac824dc57a57b397b8f78e7a4ede3a',0,'incomplete_initial_configuration',0,0,1000)," ++
            "('legacy-create-message',2,'',X'29da99db4ed9dcdf55128d1f956d9551106135b126ec23d2e97cc768618b8127',0,'incomplete_initial_configuration',0,0,1001)");
        try sqlite.exec(raw, "INSERT INTO sent_rejection(command_key,sender_session_ref,sender_position,rejected_at) SELECT 'legacy-create-message',session_ref,999999,1000 FROM session ORDER BY session_ref LIMIT 1");
    }
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u64, schema_version), try store_testing.sqlite_only.queryU64(&storage, "SELECT format FROM store", .{}));
    try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{})) > 0);
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE loaded_tool_set_id IS NOT NULL", .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key IN ('legacy-configure','legacy-create-message')", .{}));
    try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{})) > 0);
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE @json_length(reply,'$.missing') IS NOT NULL", .{}));
    var configure: wire_request.ConfigureCommand = .{};
    try configure.key.set("legacy-configure");
    const configure_replay = try storage.configure(&configure, .{});
    try std.testing.expect(configure_replay == .rejected);
    try std.testing.expect(!configure_replay.rejected.replayed);
    try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, configure_replay.rejected.code);
    var message: wire_request.MessageCommand = .{ .configuration = .{} };
    try message.key.set("legacy-create-message");
    message.text = try testingBytesContent(&tmp, "legacy-message", "go");
    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
    const message_replay = storage.submitMessageWithModel(&message, null, .{});
    try std.testing.expect(message_replay == .rejected);
    try std.testing.expect(!message_replay.rejected.replayed);
    try std.testing.expectEqual(protocol.MessageRejection.missing_settings, message_replay.rejected.code);
    const violations = try sqlite.prepare(storage.sqliteDatabase(), "PRAGMA foreign_key_check");
    defer _ = c.sqlite3_finalize(violations);
    try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(violations));
}

test "a migration whose step fails leaves its backup and the original Store readable, and replaces an earlier backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const store = try storeAtFormat(&tmp, &path_buffer, &root_buffer, 7);
    const backup_name = "store.backup";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = backup_name, .data = "earlier" });
    for ([_][]const u8{ "store.sqlite3.kept", "store.backup.saved", "store.backup-old" }) |kept| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = kept, .data = "kept" });
    }
    {
        const raw = try openRaw(store.path);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectError(error.MigrationBrokeForeignKey, store_schema.migrate(std.testing.io, raw, store.root, 7, &.{.{ .from = 7, .sqlite = &.{"DELETE FROM session"}, .mysql = &.{} }}, null));
    }
    for ([_][]const u8{ "store.sqlite3.kept", "store.backup.saved", "store.backup-old" }) |kept| {
        var kept_buffer: [8]u8 = undefined;
        try std.testing.expectEqualStrings("kept", try tmp.dir.readFile(std.testing.io, kept, &kept_buffer));
    }
    var backup_path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const backup_path = try std.fmt.bufPrint(&backup_path_buffer, "{s}/" ++ backup_name, .{store.root});
    for ([_][]const u8{ store.path, backup_path }) |path| {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(raw, "SELECT format FROM store"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session_revision"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'"));
    }
    try tmp.dir.deleteFile(std.testing.io, backup_name);
    try tmp.dir.createDir(std.testing.io, backup_name, .default_dir);
    {
        const raw = try openRaw(store.path);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectError(error.MigrationBackupFailed, store_schema.migrate(std.testing.io, raw, store.root, 7, &.{.{ .from = 7, .sqlite = &.{"DELETE FROM session_revision"}, .mysql = &.{} }}, null));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session_revision"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "PRAGMA foreign_keys"));
    }
    try std.testing.expect((try tmp.dir.statFile(std.testing.io, backup_name, .{})).kind == .directory);
}

test "a Store at the maximum path backs itself up before a migration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const baseline = store_schema.migration_baseline;
    var fixture = try @import("../old_store.zig").build(io, .sqlite, &tmp, &.{ .format = baseline });
    defer fixture.deinit();
    var store_buffer: [protocol.max_store_bytes]u8 = undefined;
    const store_path = try createMaximumCanonicalStore(&tmp, &store_buffer);
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}{s}", .{ store_path, platform.database_suffix });
    try std.testing.expectEqual(@as(usize, platform.max_database_path_bytes), database.len);
    {
        const selector = try sqlite.prepare(fixture.raw.?, "UPDATE store_meta SET meta_value=?1 WHERE meta_key='store_selector'");
        defer _ = c.sqlite3_finalize(selector);
        try sqlite.bindText(selector, 1, store_path);
        try sqlite.expectDone(selector);
    }
    fixture.deinit();
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(fixture.path(), cwd, database, io);

    var storage: Store = undefined;
    try opening.open(&storage, io, database, store_path);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA user_version"));
    var backup_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const backup = try std.fmt.bufPrint(&backup_buffer, "{s}/rui.backup", .{store_path});
    const raw = try openRaw(backup);
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(baseline, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
}

fn objectSql(comptime name: []const u8) [:0]const u8 {
    comptime {
        @setEvalBranchQuota(store_schema.objects_quota);
        for (store_schema.objects(.sqlite)) |object| if (std.mem.eql(u8, object.name, name)) {
            const terminated = object.sql ++ "\x00";
            return terminated[0..object.sql.len :0];
        };
        @compileError("no schema object " ++ name);
    }
}

fn storeAtFormat(tmp: *std.testing.TmpDir, path_buffer: []u8, root_buffer: []u8, comptime from: u32) !struct { path: []const u8, root: []const u8 } {
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, root_buffer)];
    const path = try std.fmt.bufPrint(path_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    _ = try configureTestSession(&storage, "migration-session");
    try storage.close();
    const raw = try openRaw(path);
    defer _ = c.sqlite3_close(raw);
    try sqlite.exec(raw, std.fmt.comptimePrint("UPDATE store SET format={d};PRAGMA user_version={d}", .{ from, from }));
    return .{ .path = path, .root = root };
}

test "a migration that rebuilds a referenced table from the schema's text keeps its rows and references, and the Store opens" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const store = try storeAtFormat(&tmp, &path_buffer, &root_buffer, 7);
    const rebuild = comptime blk: {
        var statements: []const [:0]const u8 = &.{ "ALTER TABLE session RENAME TO session_old", objectSql("session"), "INSERT INTO session SELECT * FROM session_old", "DROP TABLE session_old" };
        for (store_schema.objects(.sqlite)) |object| if (object.kind == .index and std.mem.indexOf(u8, object.sql, " ON session(") != null) {
            statements = statements ++ .{objectSql(object.name)};
        };
        break :blk statements;
    };
    {
        const raw = try openRaw(store.path);
        defer _ = c.sqlite3_close(raw);
        try store_schema.migrate(std.testing.io, raw, store.root, 7, &.{.{ .from = 7, .sqlite = rebuild, .mysql = &.{} }}, null);
    }
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, store.path, store.root);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
}

test "a migration that leaves other text than bootstrap's, or a broken reference, or runs on another format, commits nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const store = try storeAtFormat(&tmp, &path_buffer, &root_buffer, 7);
    const added = "ALTER TABLE session ADD COLUMN migration_probe INTEGER";
    const Case = struct { from: u32, statements: []const [:0]const u8, refusal: anyerror };
    const cases = [_]Case{
        .{ .from = 7, .statements = &.{added}, .refusal = error.WrongStoreSchema },
        .{ .from = 7, .statements = &.{"DELETE FROM session"}, .refusal = error.MigrationBrokeForeignKey },
        .{ .from = 6, .statements = &.{}, .refusal = error.WrongStoreVersion },
    };
    const raw = try openRaw(store.path);
    defer _ = c.sqlite3_close(raw);
    for (cases) |case| {
        try std.testing.expectError(case.refusal, store_schema.migrate(std.testing.io, raw, store.root, case.from, &.{.{ .from = case.from, .sqlite = case.statements, .mysql = &.{} }}, null));
        try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(raw, "SELECT format FROM store"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_table_info('session') WHERE name='migration_probe'"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "PRAGMA foreign_keys"));
    }
}

test "schema 55 migrates recovery index and wire 8 together to the current schema and wire" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        for (store_schema.migrations) |step| {
            if (step.from >= 55) break;
            for (step.sqlite) |statement| try sqlite.exec(raw, statement);
        }
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM sqlite_schema WHERE name='action_operation_indeterminate'", .{}));
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version=55", .{store_schema.application_id}));
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','8'),('store_selector',?1),('format','55')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
    }
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u64, schema_version), try store_testing.sqlite_only.queryU64(&storage, "SELECT format FROM store", .{}));
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA user_version"));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE name='store_meta'", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name='action_operation_indeterminate'", .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM pragma_foreign_key_check", .{}));
}

test "schema 54 gains empty model catalog tables at 55 without changing its rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
        try sqlite.exec(raw, store_testing.baseline_rows);
        for (store_schema.migrations) |step| {
            if (step.from >= 54) break;
            for (step.sqlite) |statement| try sqlite.exec(raw, statement);
        }
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM sqlite_schema WHERE name IN ('model_fact','model_catalog_source')", .{}));
        try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d};PRAGMA user_version=54", .{store_schema.application_id}));
        const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version',?1),('store_selector',?2),('format','54')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, protocol.wire_version);
        try sqlite.bindText(meta, 2, root);
        try sqlite.expectDone(meta);
    }
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u64, schema_version), try store_testing.sqlite_only.queryU64(&storage, "SELECT format FROM store", .{}));
    try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{})) > 0);
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM provider_model_fact", .{}));
    try std.testing.expect(try storage.readModelCatalogSource() == null);
}

fn copySession(comptime reference: []const u8, comptime seq: []const u8) []const u8 {
    return "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,created_at,next_position,created_seq,workspace_digest,workspace_key) " ++
        "SELECT '" ++ reference ++ "',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,created_at,next_position," ++ seq ++ ",workspace_digest,workspace_key FROM session WHERE session_ref='rhvzwc';";
}

fn admission(comptime zero_digest: []const u8, comptime key: []const u8, comptime seq: []const u8, comptime session: []const u8, comptime sender: ?[]const u8) []const u8 {
    const command = "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES('" ++ key ++ "',1,'" ++ session ++ "'," ++ zero_digest ++ ",1,'',0,0," ++ seq ++ ");";
    const from = if (sender) |peer| "'" ++ peer ++ "'," ++ seq ++ ",2" else "NULL,NULL,1";
    return command ++ "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admitted_at,sender_session_ref,sender_position,source_kind) VALUES(" ++
        seq ++ ",'" ++ session ++ "','" ++ key ++ "',(SELECT MIN(content_id) FROM content),1793781800," ++ from ++ ");";
}

pub fn format87FixtureSql(comptime zero_digest: []const u8) []const u8 {
    return copySession("peer01", "101") ++ copySession("pers01", "102") ++ copySession("sefx01", "103") ++
        copySession("empt01", "104") ++ copySession("kept01", "105") ++
        "UPDATE session SET creator_ref='rhvzwc' WHERE session_ref='kept01';" ++
        admission(zero_digest, "cb-peer-1", "901", "peer01", "rhvzwc") ++ admission(zero_digest, "cb-peer-2", "902", "peer01", null) ++
        admission(zero_digest, "cb-pers-1", "903", "pers01", null) ++ admission(zero_digest, "cb-pers-2", "904", "pers01", "rhvzwc") ++
        admission(zero_digest, "cb-self-1", "905", "sefx01", "sefx01") ++
        admission(zero_digest, "cb-kept-1", "906", "kept01", "peer01");
}

test "schema 88 creator migration names the Session that sent each Session's first Message" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/creator.sqlite3", .{root});
    const raw = try openRaw(path);
    defer _ = c.sqlite3_close(raw);
    try sqlite.exec(raw, store_testing.baseline_sqlite_ddl);
    try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(raw, store_testing.baseline_rows);
    for (store_schema.migrations) |step| {
        if (step.from == 87) break;
        for (step.sqlite) |statement| try sqlite.exec(raw, statement);
    }
    try sqlite.exec(raw, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=87");
    try sqlite.exec(raw, std.fmt.comptimePrint("PRAGMA application_id={d}", .{store_schema.application_id}));
    const meta = try sqlite.prepare(raw, "INSERT INTO store_meta(meta_key,meta_value) VALUES('format','87'),('wire_version',?1),('store_selector',?2)");
    defer _ = c.sqlite3_finalize(meta);
    try sqlite.bindText(meta, 1, protocol.wire_version);
    try sqlite.bindText(meta, 2, root);
    try sqlite.expectDone(meta);
    try sqlite.exec(raw, comptime format87FixtureSql("zeroblob(32)") ++ "");
    try sqlite.exec(raw, "CREATE TEMP TABLE before_creators AS SELECT session_ref,creator_ref FROM session WHERE session_ref NOT IN ('peer01','pers01','sefx01','empt01','kept01')");
    try store_schema.openExisting(std.testing.io, raw, root, null, null);
    try std.testing.expectEqual(store_schema.schema_version, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session WHERE session_ref='peer01' AND creator_ref='rhvzwc'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session WHERE session_ref='kept01' AND creator_ref='rhvzwc'"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session WHERE session_ref IN ('pers01','sefx01','empt01') AND creator_ref IS NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session WHERE session_ref IN ('peer01','pers01','sefx01','empt01','kept01') AND parent_ref IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM session s JOIN before_creators b ON b.session_ref=s.session_ref WHERE b.creator_ref IS NOT NULL AND s.creator_ref IS NOT b.creator_ref"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM sqlite_schema WHERE name IN ('sent_rejection','message_admission_sent')"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_table_info('admission') WHERE name='sender_position'"));
    try std.testing.expect(try sqlite.pragmaInt(raw, "SELECT count(*) FROM admission WHERE source_kind=2 AND sender_session_ref IS NOT NULL") > 0);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(raw, "SELECT count(*) FROM admission WHERE source_kind IS NOT NULL AND (source_kind=2)<>(sender_session_ref IS NOT NULL)"));
    try store_schema.openExisting(std.testing.io, raw, root, null, null);
}

test "a migration requires a complete durable backup and can retry after backup failure" {
    const io = std.testing.io;
    const backup_name = "store.backup";
    const baseline = store_schema.migration_baseline;
    const wal_row = "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND label='backup WAL row'";
    const Failure = struct {
        const Phase = enum { partial_copy, busy_close, file_sync, cleanup, rename, directory_sync };
        threadlocal var phase: Phase = .file_sync;
        threadlocal var replaced: bool = false;
        threadlocal var injected: bool = false;

        fn sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
            if (!replaced and (phase == .file_sync or phase == .cleanup)) {
                injected = true;
                return error.NoSpaceLeft;
            }
            if (replaced and phase == .directory_sync) {
                injected = true;
                return error.InputOutput;
            }
            return io.vtable.fileSync(userdata, file);
        }

        fn rename(userdata: ?*anyopaque, stage: std.Io.Dir, source: []const u8, target: std.Io.Dir, destination: []const u8) std.Io.Dir.RenameError!void {
            if (!std.mem.eql(u8, destination, backup_name)) return io.vtable.dirRename(userdata, stage, source, target, destination);
            if (phase == .rename) {
                injected = true;
                return error.AccessDenied;
            }
            try io.vtable.dirRename(userdata, stage, source, target, destination);
            replaced = true;
        }

        fn deleteFile(userdata: ?*anyopaque, dir: std.Io.Dir, name: []const u8) std.Io.Dir.DeleteFileError!void {
            if (phase == .cleanup and std.mem.eql(u8, name, "b")) return error.AccessDenied;
            return io.vtable.dirDeleteFile(userdata, dir, name);
        }

        fn expectSnapshot(path: []const u8) !void {
            const raw = try openRaw(path);
            defer _ = c.sqlite3_close(raw);
            const journal = sqlite.diagnosticTextPragma(raw, "PRAGMA journal_mode") orelse return error.PragmaReadFailed;
            try std.testing.expectEqualStrings("delete", journal.slice());
            try std.testing.expectEqual(baseline, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
            try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, wal_row));
            try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'"));
        }
    };
    var vtable = io.vtable.*;
    vtable.fileSync = Failure.sync;
    vtable.dirRename = Failure.rename;
    vtable.dirDeleteFile = Failure.deleteFile;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    for (std.enums.values(Failure.Phase)) |phase| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fixture = try @import("../old_store.zig").build(io, .sqlite, &tmp, &.{ .format = baseline });
        defer fixture.deinit();
        const journal = sqlite.diagnosticTextPragma(fixture.raw.?, "PRAGMA journal_mode=WAL") orelse return error.PragmaReadFailed;
        try std.testing.expectEqualStrings("wal", journal.slice());
        try sqlite.dbConfig(fixture.raw.?, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1);
        try fixture.exec("PRAGMA wal_autocheckpoint=0;UPDATE session SET label='backup WAL row' WHERE session_ref='d8mv7p'");
        fixture.deinit();
        try std.testing.expect((try tmp.dir.statFile(io, "store.sqlite3-wal", .{})).size > 32);

        var backup_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const backup = try std.fmt.bufPrint(&backup_buffer, "{s}/" ++ backup_name, .{fixture.root()});
        {
            const raw = try openRaw(backup);
            defer _ = c.sqlite3_close(raw);
            try sqlite.exec(raw, "CREATE TABLE earlier(value INTEGER);INSERT INTO earlier VALUES(418)");
        }
        const earlier = try tmp.dir.readFileAlloc(io, backup_name, std.testing.allocator, .limited(1024 * 1024));
        defer std.testing.allocator.free(earlier);
        Failure.phase = phase;
        Failure.replaced = false;
        Failure.injected = false;
        var storage: Store = undefined;
        {
            store_schema.testing_backup_fault = switch (phase) {
                .partial_copy => .partial_copy,
                .busy_close => .busy_close,
                else => .none,
            };
            defer store_schema.testing_backup_fault = .none;
            try std.testing.expectError(error.MigrationBackupFailed, opening.open(&storage, failing_io, fixture.path(), fixture.root()));
        }
        try std.testing.expectEqual(phase != .partial_copy and phase != .busy_close, Failure.injected);
        {
            const source = try openRaw(fixture.path());
            defer _ = c.sqlite3_close(source);
            try std.testing.expectEqual(baseline, try sqlite.pragmaInt(source, "PRAGMA user_version"));
            try std.testing.expectEqual(baseline, try sqlite.pragmaInt(source, "SELECT CAST(meta_value AS INTEGER) FROM store_meta WHERE meta_key='format'"));
            try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(source, wal_row));
        }
        if (phase == .directory_sync) {
            try Failure.expectSnapshot(backup);
        } else {
            const actual = try tmp.dir.readFileAlloc(io, backup_name, std.testing.allocator, .limited(1024 * 1024));
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqualSlices(u8, earlier, actual);
        }
        var retained_stages: usize = 0;
        var entries = tmp.dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            retained_stages += 1;
            var staged_buffer: [platform.max_database_path_bytes]u8 = undefined;
            const staged = try std.fmt.bufPrint(&staged_buffer, "{s}/{s}/b", .{ fixture.root(), entry.name });
            try Failure.expectSnapshot(staged);
        }
        try std.testing.expectEqual(@as(usize, if (phase == .cleanup) 1 else 0), retained_stages);

        try opening.open(&storage, io, fixture.path(), fixture.root());
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA user_version"));
        try Failure.expectSnapshot(backup);
    }
}

test "a migration preserves a previous backup and sidecars that occupy the publication path" {
    const io = std.testing.io;
    const backup_name = "store.backup";
    const baseline = store_schema.migration_baseline;
    // SQLite: replaying the hot journal of an interrupted backup of a new file truncates the database to zero pages.
    const hot_journal = "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7\x00\x00\x00\x00\x13\x35\xc1\x8c" ++
        "\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x10\x00" ++ @as([512 - 28]u8, @splat(0));
    const cases = [_]struct { suffix: []const u8, contents: ?[]const u8, previous_backup: bool }{
        .{ .suffix = "-journal", .contents = hot_journal, .previous_backup = true },
        .{ .suffix = "-wal", .contents = "unrecognized WAL contents", .previous_backup = false },
        .{ .suffix = "-shm", .contents = null, .previous_backup = true },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try @import("../old_store.zig").build(io, .sqlite, &tmp, &.{ .format = baseline });
        defer fixture.deinit();
        fixture.deinit();

        var backup_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const backup = try std.fmt.bufPrint(&backup_buffer, "{s}/" ++ backup_name, .{fixture.root()});
        const previous = if (!case.previous_backup) null else previous: {
            {
                const raw = try openRaw(backup);
                defer _ = c.sqlite3_close(raw);
                try sqlite.exec(raw, "CREATE TABLE earlier(value INTEGER);INSERT INTO earlier VALUES(418)");
            }
            break :previous try tmp.dir.readFileAlloc(io, backup_name, std.testing.allocator, .limited(32 * 1024));
        };
        defer if (previous) |bytes| std.testing.allocator.free(bytes);
        var sidecar_buffer: [backup_name.len + "-journal".len]u8 = undefined;
        const sidecar = try std.fmt.bufPrint(&sidecar_buffer, backup_name ++ "{s}", .{case.suffix});
        if (case.contents) |contents| {
            try tmp.dir.writeFile(io, .{ .sub_path = sidecar, .data = contents });
        } else {
            try tmp.dir.symLink(io, "missing", sidecar, .{});
        }

        var storage: Store = undefined;
        const result = opening.open(&storage, io, fixture.path(), fixture.root());
        if (result) |_| try storage.close() else |_| {}
        try std.testing.expectError(error.MigrationBackupFailed, result);
        {
            const raw = try openRaw(fixture.path());
            defer _ = c.sqlite3_close(raw);
            try std.testing.expectEqual(baseline, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        }
        if (previous) |bytes| {
            const actual = try tmp.dir.readFileAlloc(io, backup_name, std.testing.allocator, .limited(32 * 1024));
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqualSlices(u8, bytes, actual);
        } else {
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, backup_name, .{}));
        }
        if (case.contents) |contents| {
            const actual = try tmp.dir.readFileAlloc(io, sidecar, std.testing.allocator, .limited(1024));
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqualSlices(u8, contents, actual);
        } else {
            var target: [32]u8 = undefined;
            try std.testing.expectEqualStrings("missing", target[0..try tmp.dir.readLink(io, sidecar, &target)]);
        }

        try tmp.dir.createDir(io, "preserved", .default_dir);
        const preserved = try tmp.dir.openDir(io, "preserved", .{});
        defer preserved.close(io);
        if (previous != null) try tmp.dir.rename(backup_name, preserved, backup_name, io);
        try tmp.dir.rename(sidecar, preserved, sidecar, io);
        try opening.open(&storage, io, fixture.path(), fixture.root());
        defer storage.close() catch unreachable;
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(storage.sqliteDatabase(), "PRAGMA user_version"));
        const raw = try openRaw(backup);
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(baseline, try sqlite.pragmaInt(raw, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'"));
    }
}

test "an answer, a tool call and a reasoning item upgraded from format 196 serve the same content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try opening.open(&storage, std.testing.io, path, root);
    const session = try configureTestSession(&storage, "items-upgrade");
    try store_testing.submitTestMessage(&storage, &tmp, "items-input", "items-key", session.slice(), "input");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_testing.settleItemsForTesting(&storage, &tmp, binding, &.{
        "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\"}",
        "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}",
        "{\"type\":\"function_call\",\"id\":\"f\",\"call_id\":\"call\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}",
    }, "answer");
    const activity: @import("../../activity_read.zig").ActivityPage = .{ .session = session, .direction = .backward };
    const listed = try store_core.activityPageForTesting(&storage, activity);
    const report = try tests.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
    defer std.testing.allocator.free(report);
    try storage.close();
    {
        const raw = try openRaw(path);
        defer _ = c.sqlite3_close(raw);
        const before_197 = comptime blk: {
            @setEvalBranchQuota(1_000_000);
            var found: [:0]const u8 = "";
            for (store_schema.migrations) |step| if (step.from < 196) for (step.sqlite) |statement| {
                if (std.mem.startsWith(u8, statement, "CREATE TABLE conversation_entry(")) found = statement;
            };
            break :blk found;
        };
        try sqlite.exec(raw, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON;ALTER TABLE conversation_entry RENAME TO conversation_entry_current");
        try sqlite.exec(raw, before_197);
        try sqlite.exec(raw, "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,source_revision,catalog_content_id," ++
            "source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at,source_capture_sequence,item_kind,item_phase," ++
            "item_omits_reasoning_text,item_attempt_ordinal,item_extras_content_id,item_part_count,call_name_content_id,call_id_content_id,call_arguments_content_id,created_at,updated_at,item_parts,item_part_bytes) " ++
            "SELECT e.session_ref,e.entry_ordinal,e.session_position,e.entry_kind,e.turn_id,e.source_admission_id,e.source_kind,e.source_revision,e.catalog_content_id," ++
            "e.source_skill_admission_id,e.source_skill_position,e.source_operation_id,e.source_item_ordinal,coalesce(e.content_id,i.message_content_id),e.recorded_at,e.source_capture_sequence,i.item_kind,i.phase," ++
            "e.item_omits_reasoning_text,i.attempt_ordinal,i.extras_content_id,e.item_part_count,i.name_content_id,i.call_id_content_id,i.arguments_content_id,e.created_at,e.updated_at,e.item_parts,e.item_part_bytes " ++
            "FROM conversation_entry_current e LEFT JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal");
        try sqlite.exec(raw, "DROP TABLE conversation_entry_current");
        inline for (.{ "conversation_entry_activity_user", "conversation_entry_activity_assistant", "conversation_entry_ordinal", "conversation_entry_item" }) |index|
            try sqlite.exec(raw, comptime objectSql(index));
        try sqlite.exec(raw, "UPDATE store SET format=196;PRAGMA user_version=196");
        try std.testing.expectEqual(@as(u64, 3), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM conversation_entry WHERE entry_kind IN (3,6) AND item_kind IN (1,2,3)", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqliteQueryU64(raw, "SELECT count(*) FROM conversation_entry WHERE entry_kind IN (3,6) AND content_id IS NOT NULL", .{}));
    }
    try opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE entry_kind IN (3,6) AND content_id IS NULL", .{}));
    const relisted = try store_core.activityPageForTesting(&storage, activity);
    try std.testing.expectEqualDeep(listed.items[0..listed.count], relisted.items[0..relisted.count]);
    const again = try tests.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(report, again);
}

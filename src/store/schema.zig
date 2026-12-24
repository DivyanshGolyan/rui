const std = @import("std");
const session_id = @import("../session_id.zig");
const store_path = @import("../store_path.zig");
const Bounded = @import("../bounded.zig").Bounded;
const rsql = @import("rsql.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;
const corpus = @import("corpus_schema.zig");
const schema_catalog = @import("schema_catalog.zig");
const migration_steps = @import("migrations.zig");

pub const application_id: u32 = 0x4c544631;
pub const schema_version: u32 = migration_baseline + migration_steps.steps.len;

pub const IdentityMismatch = struct {
    saved_selector: Bounded(store_path.max_bytes) = .{},
};

pub const migration_baseline: u32 = migration_steps.baseline;

pub const Migration = struct {
    from: u32,
    sqlite: []const [:0]const u8,
    sqlite_plain: ?[]const [:0]const u8 = null,
    mysql: []const [:0]const u8,
};

const first_formed_step = 106;

pub const migrations = numbered: {
    var numbered: [migration_steps.steps.len]Migration = undefined;
    for (migration_steps.steps, &numbered, migration_baseline..) |step, *migration, from| {
        var plain: []const [:0]const u8 = &.{};
        for (step.sqlite) |statement| {
            if (step.sqlite_strict_only and !addsColumn(statement)) continue;
            plain = plain ++ .{if (from < first_formed_step) statement else plainStatement(statement)};
        }
        migration.* = .{ .from = from, .sqlite = step.sqlite, .sqlite_plain = plain, .mysql = step.mysql };
    }
    const result = numbered;
    break :numbered result;
};

fn addsColumn(comptime statement: []const u8) bool {
    return std.mem.startsWith(u8, statement, "ALTER TABLE ") and std.mem.indexOf(u8, statement, " ADD COLUMN ") != null;
}

fn plainStatement(comptime statement: [:0]const u8) [:0]const u8 {
    comptime {
        @setEvalBranchQuota(200 * statement.len + 10_000);
        if (addsColumn(statement))
            return std.fmt.comptimePrint("{s}", .{withoutConstraints(statement)});
        if (!std.mem.startsWith(u8, statement, "CREATE TABLE ")) return statement;
        const open = std.mem.indexOfScalar(u8, statement, '(').?;
        const close = matchingParen(statement, open);
        var body: []const u8 = "";
        var final_clause: []const u8 = "";
        var start = open + 1;
        var at = open + 1;
        while (at <= close) : (at += 1) {
            if (at < close and statement[at] == '\'') {
                at = quoteEnd(statement, at);
                continue;
            }
            if (at < close and statement[at] == '(') {
                at = matchingParen(statement, at);
                continue;
            }
            if (at < close and statement[at] != ',') continue;
            const clause = statement[start..at];
            final_clause = clause;
            const trimmed = std.mem.trim(u8, clause, &std.ascii.whitespace);
            start = at + 1;
            if (std.mem.startsWith(u8, trimmed, "CHECK(") or std.mem.startsWith(u8, trimmed, "FOREIGN KEY(")) continue;
            body = body ++ (if (body.len == 0) "" else ",") ++ withoutConstraints(clause);
        }
        const kept = withLayoutAfter(body, final_clause);
        return std.fmt.comptimePrint("{s}", .{statement[0 .. open + 1] ++ kept ++ statement[close..]});
    }
}

fn withoutConstraints(comptime text: []const u8) []const u8 {
    var result: []const u8 = "";
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] == '\'') {
            const end = quoteEnd(text, at) + 1;
            result = result ++ text[at..end];
            at = end;
            continue;
        }
        if (std.mem.startsWith(u8, text[at..], " CHECK(")) {
            at = matchingParen(text, at + " CHECK".len) + 1;
            continue;
        }
        if (std.mem.startsWith(u8, text[at..], " REFERENCES ")) {
            at = matchingParen(text, std.mem.indexOfScalarPos(u8, text, at, '(').?) + 1;
            continue;
        }
        result = result ++ text[at .. at + 1];
        at += 1;
    }
    return result;
}

fn withLayoutAfter(comptime body: []const u8, comptime last_clause: []const u8) []const u8 {
    return std.mem.trimEnd(u8, body, &std.ascii.whitespace) ++ last_clause[std.mem.trimEnd(u8, last_clause, &std.ascii.whitespace).len..];
}

fn matchingParen(comptime text: []const u8, comptime open: usize) usize {
    var depth: usize = 0;
    var at = open;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            '\'' => at = quoteEnd(text, at),
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return at;
            },
            else => {},
        }
    }
    @compileError("schema: unclosed ( in " ++ text);
}

fn quoteEnd(comptime text: []const u8, comptime open: usize) usize {
    var at = open + 1;
    while (at < text.len) : (at += 1) {
        if (text[at] != '\'') continue;
        if (at + 1 < text.len and text[at + 1] == '\'') {
            at += 1;
            continue;
        }
        return at;
    }
    @compileError("schema: unclosed quote in " ++ text);
}

pub const store_row_format: u32 = blk: {
    @setEvalBranchQuota(100_000);
    for (migrations, 0..) |step, index| {
        if (step.sqlite.len != 0 and std.mem.startsWith(u8, step.sqlite[0], "CREATE TABLE store(")) break :blk migration_baseline + index + 1;
    }
    @compileError("no step creates the store row");
};

const store_row_format_write = "UPDATE store SET format={d} WHERE slot=1";
const store_meta_format_write = "UPDATE store_meta SET meta_value='{d}' WHERE meta_key='format'";

pub fn formatWrite(buffer: []u8, format: u32) ![:0]const u8 {
    if (format >= store_row_format) return std.fmt.bufPrintSentinel(buffer, store_row_format_write, .{format}, 0);
    return std.fmt.bufPrintSentinel(buffer, store_meta_format_write, .{format}, 0);
}

fn mysqlFormatSave(comptime format: u32) []const u8 {
    return std.fmt.comptimePrint(if (format >= store_row_format) store_row_format_write else store_meta_format_write, .{format}) ++ ";\n";
}

const MysqlMigrations = struct {
    script: [:0]const u8,
    starts: [schema_version - migration_baseline + 1]usize,
};

pub fn mysqlMigration(comptime from: u32) [:0]const u8 {
    return comptime blk: {
        if (from < migration_baseline or from - migration_baseline >= migrations.len)
            @compileError(std.fmt.comptimePrint("migrations: no step moves a Store from {d}", .{from}));
        const index = from - migration_baseline;
        if (rsql.generatedSchema()) |generated| {
            const starts = generated.mysql_migration_starts;
            const end = starts[index + 1] - mysqlFormatSave(from + 1).len;
            const terminated = generated.mysql_migration[starts[index]..end] ++ "\x00";
            break :blk terminated[0 .. terminated.len - 1 :0];
        }
        var text: []const u8 = "";
        for (migrations[index].mysql) |statement| text = text ++ statement ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

pub fn mysqlMigrationFrom(from: u64) ?[:0]const u8 {
    if (from < migration_baseline or from > schema_version) return null;
    const migration = comptime mysqlMigrations();
    const start = migration.starts[@intCast(from - migration_baseline)];
    std.debug.assert(start <= migration.script.len);
    // Zig x86 backend: reslicing a sentinel slice with a runtime start
    // mischecks the terminator unless the checked pointer range includes it.
    return migration.script.ptr[start..migration.script.len :0];
}

fn mysqlMigrations() MysqlMigrations {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        if (rsql.generatedSchema()) |generated| break :blk .{
            .script = generated.mysql_migration,
            .starts = generated.mysql_migration_starts,
        };
        var starts: [schema_version - migration_baseline + 1]usize = undefined;
        var script: []const u8 = "";
        for (migrations, starts[0..migrations.len]) |step, *start| {
            start.* = script.len;
            script = script ++ mysqlMigration(step.from) ++ mysqlFormatSave(step.from + 1);
        }
        starts[migrations.len] = script.len;
        const terminated = script ++ "\x00";
        break :blk .{ .script = terminated[0..script.len :0], .starts = starts };
    };
}

test "SH-8 MySQL schema export emits bootstrap and requested migrations" {
    var bootstrap_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bootstrap_output.deinit();
    for (objects(.mysql)) |object| {
        try bootstrap_output.writer.writeAll(object.sql);
        try bootstrap_output.writer.writeAll(";\n");
    }
    try std.testing.expectEqualStrings(bootstrap_output.written(), ddl(.mysql));
    inline for (migrations) |step| {
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        for (step.mysql) |statement| {
            try expected.writer.writeAll(statement);
            try expected.writer.writeAll(";\n");
        }
        try std.testing.expectEqualStrings(expected.written(), mysqlMigration(step.from));
    }
    for (migration_baseline..schema_version + 1) |from| {
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        inline for (migrations) |step| {
            if (step.from >= from) {
                for (step.mysql) |statement| {
                    try expected.writer.writeAll(statement);
                    try expected.writer.writeAll(";\n");
                }
                var buffer: [128]u8 = undefined;
                try expected.writer.print("{s};\n", .{try formatWrite(&buffer, step.from + 1)});
            }
        }
        try std.testing.expectEqualStrings(expected.written(), mysqlMigrationFrom(@intCast(from)).?);
    }
    try std.testing.expectEqualStrings("", mysqlMigrationFrom(schema_version).?);
    try std.testing.expect(mysqlMigrationFrom(migration_baseline - 1) == null);
    try std.testing.expect(mysqlMigrationFrom(schema_version + 1) == null);
    try std.testing.expect(mysqlMigrationFrom(std.math.maxInt(u64)) == null);
}

const catalog = @import("catalog.zig");
const rules = @import("rules/rule.zig");
pub const retryAllowanceOpen = catalog.retryAllowanceOpen;
pub const retryExhausted = catalog.retryExhausted;
pub const oneOf = catalog.oneOf;
pub const accepted_resolutions = catalog.accepted_resolutions;
pub const session_context_max_bytes = catalog.session_context_max_bytes;
pub const resolutionIs = catalog.resolutionIs;
pub const Octets = catalog.Octets;
pub const Range = catalog.Range;
pub const ColumnType = catalog.ColumnType;
pub const Column = catalog.Column;
pub const Engines = catalog.Engines;
pub const ForeignKey = catalog.ForeignKey;
pub const Table = catalog.Table;
pub const Index = catalog.Index;
pub const tables = catalog.tables;
const references = catalog.references;
pub const indexes = catalog.indexes;

pub fn drawStoreId(io: std.Io) [2 * store_id_bytes]u8 {
    var random: [store_id_bytes]u8 = undefined;
    io.random(&random);
    return std.fmt.bytesToHex(random, .lower);
}

const seeded_columns = "slot,format,store_id,store_selector,epoch";
const lane_columns = blk: {
    var columns: []const u8 = "lane,commit_seq";
    for (issued_identities) |issued| columns = columns ++ "," ++ issued.mark();
    break :blk columns;
};
const zero_marks = blk: {
    var marks: []const u8 = "";
    for (issued_identities) |_| marks = marks ++ ",0";
    break :blk marks;
};

pub const marks_at_rows = blk: {
    var values: []const u8 = "";
    for (issued_identities, 0..) |issued, index| values = values ++ (if (index == 0) "" else ",") ++ "(SELECT coalesce(max(" ++ issued.column ++ "),0) FROM " ++ issued.table ++ ") AS " ++ issued.mark();
    break :blk values;
};

const upsert_lane_zero = blk: {
    var assignments: []const u8 = "commit_seq=0";
    for (issued_identities) |issued| assignments = assignments ++ "," ++ issued.mark() ++ "=fresh." ++ issued.mark();
    break :blk "INSERT INTO store_lane(" ++ lane_columns ++ ") SELECT * FROM (SELECT 0 AS lane,0 AS commit_seq," ++ marks_at_rows ++ ") AS fresh ON DUPLICATE KEY UPDATE " ++ assignments ++ ";";
};

pub fn writeStoreRow(w: *std.Io.Writer, id: *const [2 * store_id_bytes]u8, selector: []const u8) !void {
    try w.writeAll("INSERT INTO store(" ++ seeded_columns ++ ") SELECT 1," ++ format_text ++ ",'");
    try w.writeAll(id);
    try w.writeAll("',_utf8mb4 X'");
    try @import("mysql_literal.zig").writeHex(w, selector);
    try w.writeAll("' COLLATE utf8mb4_0900_bin,0;" ++ upsert_lane_zero ++ "INSERT INTO session_publication(slot,last_seq) SELECT * FROM (SELECT 1 AS slot,coalesce(max(created_seq),0) AS last_seq FROM session) AS fresh " ++
        "ON DUPLICATE KEY UPDATE last_seq=GREATEST(session_publication.last_seq,fresh.last_seq);");
}

pub fn writeExtraLanes(w: *std.Io.Writer, count: u8) !void {
    if (count <= 1) return;
    try w.writeAll("INSERT INTO store_lane(" ++ lane_columns ++ ") VALUES");
    for (1..count) |lane| {
        if (lane > 1) try w.writeByte(',');
        try w.print("({d},0" ++ zero_marks ++ ")", .{lane});
    }
    try w.writeAll(" ON DUPLICATE KEY UPDATE lane=lane;");
}

test "L1 L09 extra store_lane rows insert lanes 1 to count-1 with zero marks" {
    {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeExtraLanes(&out.writer, 1);
        try std.testing.expectEqualStrings("", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeExtraLanes(&out.writer, 2);
        try std.testing.expectEqualStrings("INSERT INTO store_lane(" ++ lane_columns ++ ") VALUES(1,0" ++ zero_marks ++ ") ON DUPLICATE KEY UPDATE lane=lane;", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeExtraLanes(&out.writer, 16);
        const text = out.written();
        try std.testing.expect(std.mem.startsWith(u8, text, "INSERT INTO store_lane(" ++ lane_columns ++ ") VALUES(1,0"));
        try std.testing.expect(std.mem.indexOf(u8, text, ",(15,0" ++ zero_marks ++ ")") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "(16,") == null);
        try std.testing.expectEqual(@as(usize, 14), std.mem.count(u8, text, "),("));
    }
}

pub const content_chunk_bytes = catalog.content_chunk_bytes;

pub const carriesSessions = rsql.schema.carriesSessions;

pub const issued_identities = catalog.issued_identities;

const session_column_names = [_][]const u8{ "session_ref", "sender_session_ref", "source_ref" };

fn tableCarriesSessions(comptime table: Table) bool {
    for (table.columns) |column| if (contains(&session_column_names, column.name)) return true;
    return false;
}
pub const lacks = rsql.schema.lacks;
pub const hasColumn = rsql.schema.hasColumn;

pub fn tableRuleSql(comptime dialect: rsql.Dialect, comptime table: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        const found = tables[tablePosition(&tables, table)];
        var texts: []const []const u8 = &.{};
        for (tableChecks(found)) |check| texts = texts ++ .{expression(dialect, found, check)};
        return texts;
    }
}

pub fn columnRuleSql(comptime dialect: rsql.Dialect, comptime table: []const u8, comptime column: Column) ?[]const u8 {
    comptime {
        const text = columnCheck(column) orelse return null;
        return expression(dialect, tables[tablePosition(&tables, table)], text);
    }
}

pub fn columnOf(comptime table: []const u8, comptime column: []const u8) Column {
    comptime {
        @setEvalBranchQuota(100_000);
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return each;
            @compileError("schema: no column " ++ column ++ " in " ++ table);
        }
        @compileError("schema: no table named " ++ table);
    }
}

pub const isNullable = rsql.schema.isNullable;
pub const keys = rsql.schema.keys;
pub const objects_quota = rsql.schema.objects_quota;
pub const hasIndex = rsql.schema.hasIndex;
pub const partialIndex = rsql.schema.partialIndex;
pub const columnNullable = rsql.schema.columnNullable;

pub fn sqliteHasIndex(comptime name: []const u8) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        for (indexes) |index| if (std.mem.eql(u8, index.name, name)) return onSqlite(index);
        return false;
    }
}

pub const ForcedUnique = struct { table: []const u8, column: []const u8 };

pub const mysql_forced_uniques = [_]ForcedUnique{
    .{ .table = "action_operation", .column = "parent_operation_id" },
    .{ .table = "session", .column = "created_seq" },
    .{ .table = "model_output_item", .column = "session_ref" },
};

pub fn mysqlCanForceUnique(table: []const u8, column: []const u8) bool {
    for (mysql_forced_uniques) |key| if (std.mem.eql(u8, key.table, table) and std.mem.eql(u8, key.column, column)) return true;
    return false;
}

pub fn mysqlCanForceIndex(comptime name: []const u8) bool {
    comptime {
        @setEvalBranchQuota(objects_quota);
        return canForceMysqlIndex(&tables, &indexes, name);
    }
}

fn canForceMysqlIndex(comptime every: []const Table, comptime all_indexes: []const Index, comptime name: []const u8) bool {
    for (all_indexes) |index| {
        if (!std.mem.eql(u8, index.name, name)) continue;
        if (index.mysql_generated_name) return false;
        if (mysqlIndexForm(index) == .filtered and !std.mem.eql(u8, name, "model_call_compaction_bases")) {
            if (index.mysql_fixed.len != 0) return false;
            for (index.columns) |column| {
                if (std.mem.eql(u8, index.where.?, column ++ " IS NOT NULL")) break;
            } else return false;
        }
        for (every) |table| {
            if (!std.mem.eql(u8, table.name, index.table)) continue;
            if (!table.engines.on(.mysql)) return false;
            for (index.columns) |part| {
                const column_name = indexColumn(part).name;
                const found = for (table.columns) |column| {
                    if (std.mem.eql(u8, column.name, column_name)) break column.engines.on(.mysql);
                } else false;
                if (!found) return false;
            }
            return index.columns.len != 0;
        }
        return false;
    }
    return false;
}

pub fn ddl(comptime dialect: rsql.Dialect) [:0]const u8 {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_ddl else generated.mysql_ddl;
        @setEvalBranchQuota(objects_quota);
        var text: []const u8 = "";
        for (objects(dialect)) |object| text = text ++ object.sql ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

pub fn ddlIn(comptime dialect: rsql.Dialect, comptime form: Form) [:0]const u8 {
    if (form == .strict) return ddl(dialect);
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_plain_ddl else generated.mysql_plain_ddl;
        @setEvalBranchQuota(objects_quota);
        var text: []const u8 = "";
        for (plainObjects(dialect)) |object| text = text ++ object.sql ++ ";\n";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

fn onEngine(comptime all: []const Table, comptime dialect: rsql.Dialect) []const Table {
    comptime {
        @setEvalBranchQuota(objects_quota);
        var result: []const Table = &.{};
        for (all) |table| if (table.engines.on(dialect)) {
            var columns: []const Column = &.{};
            for (table.columns) |column| if (column.engines.on(dialect)) {
                columns = columns ++ .{column};
            };
            var kept = table;
            kept.columns = columns;
            result = result ++ .{kept};
        };
        return result;
    }
}

fn joined(comptime items: []const []const u8, comptime separator: []const u8) []const u8 {
    comptime {
        var length: usize = 0;
        for (items, 0..) |item, position| length += item.len + if (position == 0) 0 else separator.len;
        var buffer: [length]u8 = undefined;
        var at: usize = 0;
        for (items, 0..) |item, position| {
            if (position != 0) {
                @memcpy(buffer[at..][0..separator.len], separator);
                at += separator.len;
            }
            @memcpy(buffer[at..][0..item.len], item);
            at += item.len;
        }
        const result = buffer;
        return &result;
    }
}

pub const Form = enum { strict, plain };

pub const Object = schema_catalog.Object;

pub fn objects(comptime dialect: rsql.Dialect) []const Object {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_objects else generated.mysql_objects;
        @setEvalBranchQuota(objects_quota);
        const result = renderedObjects(dialect, .strict);
        break :blk result;
    };
}

pub fn plainObjects(comptime dialect: rsql.Dialect) []const Object {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk if (dialect == .sqlite) generated.sqlite_plain_objects else generated.mysql_plain_objects;
        @setEvalBranchQuota(objects_quota);
        const result = renderedObjects(dialect, .plain);
        break :blk result;
    };
}

pub fn objectsIn(comptime dialect: rsql.Dialect, comptime form: Form) []const Object {
    return if (form == .strict) objects(dialect) else plainObjects(dialect);
}

fn renderedObjects(comptime dialect: rsql.Dialect, comptime form: Form) []const Object {
    comptime {
        if (dialect == .mysql) return switch (mysqlObjects(&tables, &indexes, form)) {
            .refused => |message| @compileError(message),
            .objects => |result| result,
        };
        var result: []const Object = &.{};
        for (onEngine(&tables, .sqlite)) |table| result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = createTable(table, form) }};
        for (indexes) |index| if (onSqlite(index)) {
            result = result ++ .{Object{ .kind = .index, .name = index.name, .sql = createIndex(index) }};
        };
        return result ++ &[_]Object{
            .{ .kind = .table, .name = "corpus_publication", .sql = corpus.publications },
            .{ .kind = .table, .name = "corpus_fts", .sql = corpus.words },
        };
    }
}

pub const mysql_recursive_limit: u64 = blk: {
    var ids: u64 = 1;
    for (0..session_id.bytes) |_| ids = std.math.mul(u64, ids, session_id.alphabet.len) catch @compileError("Session ID domain exceeds MySQL recursion capacity");
    const limit = std.math.add(u64, ids, 1) catch @compileError("Session ID domain exceeds MySQL recursion capacity");
    if (limit > std.math.maxInt(u32)) @compileError("Session ID domain exceeds MySQL recursion capacity");
    break :blk limit;
};

pub const mysql_sql_mode = "ONLY_FULL_GROUP_BY,STRICT_ALL_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE," ++
    "ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION,NO_BACKSLASH_ESCAPES";

pub const mysql_session = "SET NAMES utf8mb4 COLLATE utf8mb4_0900_bin" ++
    ",SESSION sql_mode='" ++ mysql_sql_mode ++ "'" ++
    ",SESSION group_concat_max_len=@@session.max_allowed_packet" ++
    std.fmt.comptimePrint(",SESSION cte_max_recursion_depth={d}", .{mysql_recursive_limit}) ++
    ",SESSION autocommit=1" ++
    // MySQL: REPEATABLE READ takes next-key locks under a NOT EXISTS read, which blocks other connections'
    // inserts into the scanned index range; READ COMMITTED takes none.
    ",SESSION transaction_isolation='READ-COMMITTED'" ++
    // MySQL 8.4.13 (#3264): a hash join whose build side filters on the outer row reuses one outer row's
    // hash table for the next, so a dependent subquery answers wrongly; block_nested_loop=off avoids it.
    // MySQL bug 121026 (#4760): a duplicate-weedout semijoin beside a NOT EXISTS can omit the weedout and
    // repeat rows; duplicateweedout=off avoids it.
    ",SESSION optimizer_switch='block_nested_loop=off,duplicateweedout=off'";

const MysqlObjects = union(enum) { refused: []const u8, objects: []const Object };

fn mysqlObjects(comptime every: []const Table, comptime all_indexes: []const Index, comptime form: Form) MysqlObjects {
    comptime {
        @setEvalBranchQuota(50_000 * (every.len + all_indexes.len));
        const all = onEngine(every, .mysql);
        var result: []const Object = &.{};
        var later: []const Object = &.{};
        for (all, 0..) |table, position| {
            var lines: []const []const u8 = &.{};
            var checks: []const []const u8 = &.{};
            for (table.columns) |column| {
                const column_type = switch (mysqlColumnType(all, all_indexes, table, column)) {
                    .refused => |message| return .{ .refused = message },
                    .type => |found| found,
                };
                lines = lines ++ .{" " ++ column.name ++ " " ++ column_type.name ++ (if (column.nullable) "" else " NOT NULL") ++
                    (if (column.default) |value| " DEFAULT " ++ value else "")};
                if (form == .strict) if (columnCheck(column)) |check| {
                    checks = checks ++ .{check};
                };
            }
            var keys_of: []const []const []const u8 = &.{table.primary_key};
            keys_of = keys_of ++ table.uniques;
            for (table.foreign_keys) |key| keys_of = keys_of ++ .{key.columns};
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
                var names: []const []const u8 = &.{};
                const columns = mysqlIndexColumns(index);
                for (columns) |column| names = names ++ .{indexColumn(column).name};
                keys_of = keys_of ++ .{names};
            };
            for (keys_of) |key| if (mysqlKeyError(all, all_indexes, table, key)) |message| return .{ .refused = message };
            lines = lines ++ .{" PRIMARY KEY(" ++ list(table.primary_key) ++ ")"};
            for (table.uniques) |unique| lines = lines ++ .{" UNIQUE(" ++ list(unique) ++ ")"};
            if (form == .strict) for (table.foreign_keys) |key| {
                const clause = "FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key);
                const named = for (all_indexes) |index| {
                    if (index.mysql_generated_name and std.mem.eql(u8, index.table, table.name) and eqlList(index.columns, key.columns)) break true;
                } else false;
                if (!named and tablePosition(all, key.references) <= position) {
                    lines = lines ++ .{" " ++ clause};
                } else later = later ++ .{Object{ .kind = .foreign_key, .name = table.name ++ "(" ++ list(key.columns) ++ ")", .sql = "ALTER TABLE " ++ table.name ++ " ADD " ++ clause }};
            };
            if (form == .strict) {
                for (checks ++ tableChecks(table)) |check| lines = lines ++ .{" CHECK(" ++ expression(.mysql, table, check) ++ ")"};
            }
            result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = "CREATE TABLE " ++ table.name ++ "(\n" ++ joinLines(lines) ++
                "\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci" }};
        }
        for (all_indexes) |index| {
            result = result ++ .{Object{ .kind = .index, .name = index.name, .sql = createMysqlIndex(index) }};
        }
        return .{ .objects = result ++ later };
    }
}

pub fn catalogSql(comptime database: []const u8) [:0]const u8 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        var forced: []const u8 = "FALSE";
        for (indexes) |index| if (mysqlCanForceIndex(index.name)) {
            forced = forced ++ " OR (" ++ binary("TABLE_NAME") ++ "='" ++ index.table ++ "' AND " ++ binary("INDEX_NAME") ++ "='" ++ index.name ++ "')";
        };
        for (mysql_forced_uniques) |key| {
            forced = forced ++ " OR (" ++ binary("TABLE_NAME") ++ "='" ++ key.table ++ "' AND " ++ binary("INDEX_NAME") ++ "='" ++ key.column ++ "')";
        }
        const in = "information_schema.";
        const text = "SELECT CONCAT('t '," ++ binary("TABLE_NAME") ++ ",' '," ++ binary("ENGINE") ++ ",' '," ++ binary("TABLE_COLLATION") ++ ") FROM " ++ in ++
            "TABLES WHERE TABLE_SCHEMA=" ++ database ++ " AND TABLE_TYPE='BASE TABLE'" ++
            " UNION ALL SELECT CONCAT('c '," ++ binary("TABLE_NAME") ++ ",' '," ++ binary("COLUMN_NAME") ++ ",' '," ++ binary("COLUMN_TYPE") ++ ",' '," ++ binary("IS_NULLABLE") ++
            ",' '," ++ binary("COALESCE(COLLATION_NAME,'-')") ++ ",IF(EXTRA IN ('STORED GENERATED','VIRTUAL GENERATED'),' generated','')) FROM " ++ in ++
            "COLUMNS WHERE TABLE_SCHEMA=" ++ database ++
            " UNION ALL SELECT CONCAT('i '," ++ binary("TABLE_NAME") ++ ",IF(MAX(NON_UNIQUE)=0,' u ',' n '),GROUP_CONCAT(" ++ binary("COALESCE(COLUMN_NAME,'*')") ++
            ",IF(SUB_PART IS NULL,'',CONCAT('(',SUB_PART,')')),CASE COLLATION WHEN 'A' THEN '' WHEN 'D' THEN ' desc' ELSE ' unordered' END," ++
            "IF(PACKED IS NULL,'',CONCAT(' packed='," ++ binary("PACKED") ++ ")) ORDER BY SEQ_IN_INDEX SEPARATOR ','),' '," ++ binary("MAX(INDEX_TYPE)") ++
            ",' '," ++ binary("MAX(IS_VISIBLE)") ++ ",IF(" ++ forced ++ ",CONCAT(' '," ++ binary("INDEX_NAME") ++ "),'')) FROM " ++ in ++ "STATISTICS WHERE TABLE_SCHEMA=" ++ database ++ " GROUP BY TABLE_NAME,INDEX_NAME" ++
            " UNION ALL SELECT CONCAT('f '," ++ binary("TABLE_NAME") ++ ",' ',GROUP_CONCAT(" ++ binary("COLUMN_NAME") ++ " ORDER BY ORDINAL_POSITION SEPARATOR ','),' '," ++
            binary("MAX(REFERENCED_TABLE_NAME)") ++ ",' ',GROUP_CONCAT(" ++ binary("REFERENCED_COLUMN_NAME") ++ " ORDER BY ORDINAL_POSITION SEPARATOR ',')) FROM " ++ in ++
            "KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=" ++ database ++ " AND REFERENCED_TABLE_NAME IS NOT NULL GROUP BY TABLE_NAME,CONSTRAINT_NAME" ++
            " UNION ALL SELECT CONCAT('k '," ++ binary("TABLE_NAME") ++ ",' ',COUNT(*),IF(ENFORCED='YES','',' disabled')) FROM " ++ in ++ "TABLE_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=" ++ database ++
            " AND CONSTRAINT_TYPE='CHECK' GROUP BY TABLE_NAME,ENFORCED";
        const terminated = text ++ "\x00";
        break :blk terminated[0..text.len :0];
    };
}

fn binary(comptime column: []const u8) []const u8 {
    return "CAST(" ++ column ++ " AS BINARY)";
}

pub fn catalogLineDigest(line: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(line);
}

pub fn catalogDigest(comptime form: Form) u64 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        var sum: u64 = 0;
        for (catalogLines(&tables, &indexes, form)) |line| sum +%= catalogLineDigest(line);
        break :blk sum;
    };
}

pub fn catalogAdmits(observed: u64) bool {
    return observed == catalogDigest(.strict) or observed == catalogDigest(.plain);
}

comptime {
    if (catalogDigest(.strict) == catalogDigest(.plain)) @compileError("strict and plain MySQL catalogs must differ");
}

fn catalogKeyParts(comptime all_indexes: []const Index, comptime table: Table) []const []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (all_indexes.len + 1));
        var parts: []const []const []const u8 = &.{table.primary_key};
        for (table.uniques) |unique| parts = parts ++ .{unique};
        for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
            var names: []const []const u8 = &.{};
            const columns = mysqlIndexColumns(index);
            for (columns) |column| {
                const part = indexColumn(column);
                names = names ++ .{part.name ++ (if (part.order.len == 0) "" else " desc")};
            }
            parts = parts ++ .{names};
        };
        return parts;
    }
}

fn implicitForeignKeyIndexes(comptime all_indexes: []const Index, comptime table: Table) []const []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (all_indexes.len + 1));
        var parts = catalogKeyParts(all_indexes, table);
        var implicit: []const []const []const u8 = &.{};
        for (table.foreign_keys) |key| {
            const led = for (parts) |index_parts| {
                if (index_parts.len >= key.columns.len and eqlList(index_parts[0..key.columns.len], key.columns)) break true;
            } else false;
            if (!led) {
                parts = parts ++ .{key.columns};
                implicit = implicit ++ .{key.columns};
            }
        }
        var kept: []const []const []const u8 = &.{};
        for (implicit) |index_parts| {
            const covered = for (implicit) |other| {
                if (other.len > index_parts.len and eqlList(other[0..index_parts.len], index_parts)) break true;
            } else false;
            if (!covered) kept = kept ++ .{index_parts};
        }
        return kept;
    }
}

fn catalogLines(comptime every: []const Table, comptime all_indexes: []const Index, comptime form: Form) []const []const u8 {
    comptime {
        @setEvalBranchQuota(50_000 * (every.len + all_indexes.len));
        const all = onEngine(every, .mysql);
        const collation = "utf8mb4_unicode_ci";
        var lines: []const []const u8 = &.{};
        for (all) |table| {
            lines = lines ++ .{"t " ++ table.name ++ " InnoDB " ++ collation};
            var checks: usize = table.checks.len;
            for (table.columns) |column| {
                const found = mysqlColumnType(all, all_indexes, table, column).type;
                lines = lines ++ .{"c " ++ table.name ++ " " ++ column.name ++ " " ++ catalogType(found.name) ++ (if (column.nullable) " YES " else " NO ") ++ catalogCollation(found.name)};
                if (columnCheck(column) != null) checks += 1;
            }
            if (checks != 0 and form == .strict) lines = lines ++ .{std.fmt.comptimePrint("k {s} {d}", .{ table.name, checks })};
            var flags: []const bool = &.{true};
            var forced_names: []const []const u8 = &.{""};
            for (table.uniques) |unique| {
                flags = flags ++ .{true};
                forced_names = forced_names ++ .{if (mysqlCanForceUnique(table.name, unique[0])) " " ++ unique[0] else ""};
            }
            for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
                flags = flags ++ .{index.unique};
                forced_names = forced_names ++ .{if (canForceMysqlIndex(every, all_indexes, index.name)) " " ++ index.name else ""};
            };
            for (table.foreign_keys) |key| if (form == .strict) {
                lines = lines ++ .{"f " ++ table.name ++ " " ++ list(key.columns) ++ " " ++ key.references ++ " " ++ list(key.referenced)};
            };
            for (catalogKeyParts(all_indexes, table), flags, forced_names) |index_parts, unique, forced_name| {
                lines = lines ++ .{"i " ++ table.name ++ (if (unique) " u " else " n ") ++ list(index_parts) ++ " BTREE YES" ++ forced_name};
            }
            if (form == .strict) for (implicitForeignKeyIndexes(all_indexes, table)) |index_parts| {
                lines = lines ++ .{"i " ++ table.name ++ " n " ++ list(index_parts) ++ " BTREE YES"};
            };
        }
        return lines;
    }
}

pub fn catalogLinesForTesting(comptime form: Form) []const []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(objects_quota);
        break :blk catalogLines(&tables, &indexes, form);
    };
}

fn catalogType(comptime name: []const u8) []const u8 {
    var lower: [name.len]u8 = undefined;
    for (name, &lower) |byte, *out| out.* = std.ascii.toLower(byte);
    const result = lower;
    return &result;
}

fn catalogCollation(comptime name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "VARCHAR") or std.mem.endsWith(u8, name, "TEXT")) "utf8mb4_unicode_ci" else "-";
}

const innodb_key_bytes = 3072;

fn mysqlKeyError(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime key: []const []const u8) ?[]const u8 {
    var bytes: usize = 0;
    for (key) |name| bytes += if (std.mem.eql(u8, name, resolution_prefix)) resolution_bytes else switch (mysqlColumnType(all, all_indexes, table, columnNamed(table, name))) {
        .refused => 0,
        .type => |found| found.key_bytes,
    };
    if (bytes <= innodb_key_bytes) return null;
    return std.fmt.comptimePrint("schema: the key {s}({s}) is {d} bytes on MySQL, past InnoDB's {d}", .{ table.name, list(key), bytes, innodb_key_bytes });
}

const MysqlType = struct { name: []const u8, key_bytes: usize };
const MysqlColumnType = union(enum) { refused: []const u8, type: MysqlType };

fn mysqlColumnType(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime column: Column) MysqlColumnType {
    comptime {
        for (table.foreign_keys) |key| for (key.columns, key.referenced) |name, referenced| if (std.mem.eql(u8, name, column.name)) {
            const parent = all[tablePosition(all, key.references)];
            return mysqlColumnType(all, all_indexes, parent, columnNamed(parent, referenced));
        };
        const keyed = mysqlKeyed(all, all_indexes, table, column.name);
        const octets, const text = switch (column.type) {
            .int => return .{ .type = .{ .name = "BIGINT", .key_bytes = 8 } },
            .flag => return .{ .type = .{ .name = "TINYINT", .key_bytes = 1 } },
            .tag => |values| {
                var longest: usize = 0;
                for (values) |value| longest = @max(longest, value.len);
                return .{ .type = .{ .name = std.fmt.comptimePrint("VARBINARY({d})", .{longest}), .key_bytes = longest } };
            },
            .text => |bound| .{ bound, true },
            .bytes => |bound| .{ bound, false },
        };
        const exact = catalog.exactText(table, column);
        if (octets) |bounds| return .{ .type = if (keyed or (exact and bounds.max <= 4096)) .{
            .name = std.fmt.comptimePrint("VARBINARY({d})", .{bounds.max}),
            .key_bytes = bounds.max,
        } else .{
            .name = if (bounds.max <= 65_535) (if (text and !exact) "TEXT" else "BLOB") else if (text and !exact) "LONGTEXT" else "LONGBLOB",
            .key_bytes = 0,
        } };
        if (contains(&session_column_names, column.name) and tableCarriesSessions(table)) {
            const session = all[tablePosition(all, "session")];
            return mysqlColumnType(all, all_indexes, session, columnNamed(session, "session_ref"));
        }
        if (keyed) return .{ .refused = "schema: " ++ table.name ++ "." ++ column.name ++ " is in a key with no bound; MySQL keys only bounded values: give its type a .max" };
        return .{ .type = .{ .name = if (text and !exact) "LONGTEXT" else "LONGBLOB", .key_bytes = 0 } };
    }
}

fn mysqlKeyed(comptime all: []const Table, comptime all_indexes: []const Index, comptime table: Table, comptime name: []const u8) bool {
    comptime {
        if (contains(table.primary_key, name)) return true;
        for (table.uniques) |unique| if (contains(unique, name)) return true;
        for (all_indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
            const columns = mysqlIndexColumns(index);
            for (columns) |column| if (std.mem.eql(u8, indexColumn(column).name, name)) return true;
        };
        for (all) |other| for (other.foreign_keys) |key| {
            if (std.mem.eql(u8, key.references, table.name) and contains(key.referenced, name)) return true;
        };
        return false;
    }
}

pub const MysqlIndexForm = rsql.schema.MysqlIndexForm;
pub const mysqlIndexForm = rsql.schema.mysqlIndexForm;
const resolution_bytes = 16;
const resolution_prefix = std.fmt.comptimePrint("resolution_code({d})", .{resolution_bytes});

fn mysqlIndexColumns(comptime index: Index) []const []const u8 {
    if (index.mysql_fixed.len != 0) {
        var columns: []const []const u8 = index.columns[0..1];
        for (index.mysql_fixed) |fixed| columns = columns ++ .{fixed.column};
        return columns ++ index.columns[1..];
    }
    if (mysqlIndexForm(index) == .filtered) {
        if (std.mem.eql(u8, index.name, "model_call_context_history")) return &.{ "session_ref", "resolution_code", "admission_position" };
        if (std.mem.eql(u8, index.name, "model_call_compaction_bases")) return &.{ "session_ref", "purpose", resolution_prefix, "admission_position" };
    }
    return index.columns;
}

fn createMysqlIndex(comptime index: Index) []const u8 {
    checkIdentifier(index.name);
    return "CREATE " ++ (if (index.unique) "UNIQUE " else "") ++ "INDEX " ++ index.name ++ " ON " ++ index.table ++ "(" ++ list(mysqlIndexColumns(index)) ++ ")";
}

fn indexColumn(comptime column: []const u8) struct { name: []const u8, order: []const u8 } {
    const space = std.mem.indexOfScalar(u8, column, ' ') orelse return .{ .name = column, .order = "" };
    return .{ .name = column[0..space], .order = column[space..] };
}

fn expression(comptime dialect: rsql.Dialect, comptime table: Table, comptime text: []const u8) []const u8 {
    var bytes: []const []const u8 = &.{};
    for (table.columns) |column| if (column.type == .bytes) {
        bytes = bytes ++ .{column.name};
    };
    if (rsql.expressionError(text, bytes)) |message| @compileError(message ++ ": " ++ text);
    return rsql.render(dialect, text);
}

fn onSqlite(comptime index: Index) bool {
    if (index.engines == .mysql) return false;
    if (!tables[tablePosition(&tables, index.table)].engines.on(.sqlite)) return false;
    for (index.columns) |column| if (lacks(.sqlite, index.table, indexColumn(column).name)) return false;
    return true;
}

fn tablePosition(comptime all: []const Table, comptime name: []const u8) usize {
    for (all, 0..) |table, position| if (std.mem.eql(u8, table.name, name)) return position;
    @compileError("schema: no table named " ++ name);
}

fn columnNamed(comptime table: Table, comptime name: []const u8) Column {
    for (table.columns) |column| if (std.mem.eql(u8, column.name, name)) return column;
    @compileError("schema: no column " ++ name ++ " in " ++ table.name);
}

const contains = rsql.schema.contains;

fn joinLines(comptime lines: []const []const u8) []const u8 {
    var body: []const u8 = "";
    for (lines, 0..) |line, position| body = body ++ (if (position == 0) "" else ",\n") ++ line;
    return body;
}

pub fn digest() u64 {
    return comptime blk: {
        if (rsql.generatedSchema()) |generated| break :blk generated.digest;
        var text: []const u8 = "";
        for (bootstrap_sql) |statement| text = text ++ statement ++ "\x00";
        @setEvalBranchQuota(10 * text.len + 1000);
        const hash = std.hash.Fnv1a_64.hash(text);
        break :blk hash;
    };
}

const identity_sql = std.fmt.comptimePrint("PRAGMA application_id={d}", .{application_id});
const version_sql = std.fmt.comptimePrint("PRAGMA user_version={d}", .{schema_version});
const format_text = std.fmt.comptimePrint("{d}", .{schema_version});
pub const store_row_sql: [:0]const u8 = std.fmt.comptimePrint("INSERT INTO store({s},corpus_generation,corpus_indexed,corpus_initial,corpus_field,corpus_byte_offset,corpus_chunk,corpus_skipping) " ++
    "VALUES(1,{s},lower(hex(randomblob({d}))),?1,0,lower(hex(randomblob(16))),0,0,0,0,0,0)", .{ seeded_columns, format_text, store_id_bytes });
const store_lane_row_sql: [:0]const u8 = blk: {
    break :blk "INSERT INTO store_lane(" ++ lane_columns ++ ") VALUES(0,0" ++ zero_marks ++ ")";
};
pub const store_id_bytes = 16;
const publication_row_sql = "INSERT INTO session_publication(slot,last_seq) VALUES(1,0)";
const bootstrap_sql = [_][:0]const u8{ ddl(.sqlite), identity_sql, version_sql, store_row_sql, store_lane_row_sql, publication_row_sql };

fn createTable(comptime table: Table, comptime form: Form) []const u8 {
    if (!table.engines.on(.sqlite)) @compileError("schema: " ++ table.name ++ " is not on SQLite");
    var lines: []const []const u8 = &.{};
    var appended: []const u8 = "";
    for (table.columns) |column| {
        if (column.stamp or column.after_stamps) {
            appended = appended ++ "," ++ columnDefinition(table, column, form);
        } else if (column.sqlite_added) {
            if (lines.len == 0) @compileError("schema: an added column must follow an existing column");
            lines = lines[0 .. lines.len - 1] ++ .{lines[lines.len - 1] ++ "," ++ columnDefinition(table, column, form)};
        } else lines = lines ++ .{columnDefinition(table, column, form)};
    }
    if (table.primary_key.len > 1) lines = lines ++ .{" PRIMARY KEY(" ++ list(table.primary_key) ++ ")"};
    for (table.uniques) |unique| {
        if (unique.len > 1) lines = lines ++ .{" UNIQUE(" ++ list(unique) ++ ")"};
    }
    if (form == .strict) for (table.foreign_keys) |key| {
        if (key.columns.len > 1) lines = lines ++ .{" FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key)};
    };
    if (form == .strict) {
        for (tableChecks(table)) |check| lines = lines ++ .{" CHECK(" ++ expression(.sqlite, table, check) ++ ")"};
    }
    // SQLite: ADD COLUMN writes ", <column>" before the table's first constraint, or before its ")" when it has none.
    var close: []const u8 = "\n)";
    if (appended.len != 0) {
        const columns = columnLines(table);
        if (lines.len > columns) {
            lines = lines[0 .. columns - 1] ++ .{lines[columns - 1] ++ appended} ++ lines[columns..];
        } else close = "\n" ++ appended ++ ")";
    }
    const body = joinLines(lines);
    checkIdentifier(table.name);
    return "CREATE TABLE " ++ table.name ++ "(\n" ++ body ++ close ++ " STRICT" ++ (if (table.without_rowid) ", WITHOUT ROWID" else "");
}

fn columnLines(comptime table: Table) usize {
    var count: usize = 0;
    for (table.columns) |column| {
        if (!column.stamp and !column.after_stamps and !column.sqlite_added) count += 1;
    }
    return count;
}

fn columnDefinition(comptime table: Table, comptime column: Column, comptime form: Form) []const u8 {
    checkIdentifier(column.name);
    const only = &[_][]const u8{column.name};
    const primary = eqlList(table.primary_key, only);
    if (primary and column.nullable) @compileError("schema: primary key " ++ table.name ++ "." ++ column.name ++ " is nullable");
    var text: []const u8 = " " ++ column.name ++ " " ++ switch (column.type) {
        .int, .flag => "INTEGER",
        .text, .tag => "TEXT",
        .bytes => "BLOB",
    };
    if (primary) text = text ++ " PRIMARY KEY";
    if (!column.nullable) text = text ++ " NOT NULL";
    if (column.default) |value| text = text ++ " DEFAULT " ++ value;
    for (table.uniques) |unique| {
        if (eqlList(unique, only)) text = text ++ " UNIQUE";
    }
    if (form == .strict) for (table.foreign_keys) |key| {
        if (eqlList(key.columns, only)) text = text ++ " " ++ referenceClause(key);
    };
    if (form == .strict) {
        if (columnCheck(column)) |check| text = text ++ " CHECK(" ++ expression(.sqlite, table, check) ++ ")";
    }
    return text;
}

fn tableChecks(comptime table: Table) []const []const u8 {
    comptime {
        var texts: []const []const u8 = &.{};
        for (table.checks) |check| texts = texts ++ .{rules.render(check)};
        return texts;
    }
}

pub fn columnCheck(comptime column: Column) ?[]const u8 {
    const name = column.name;
    const type_bound: ?[]const u8 = switch (column.type) {
        .int => null,
        .flag => name ++ " IN (0,1)",
        .text => |octets| if (octets) |bounds| lengthBound("@octets(" ++ name ++ ")", bounds) else null,
        .bytes => |octets| if (octets) |bounds| lengthBound("length(" ++ name ++ ")", bounds) else null,
        .tag => |values| oneOf(name, values),
    };
    var body: ?[]const u8 = type_bound;
    if (column.range) |range| body = joinRule(body, rangeBound(name, range));
    if (column.initial) |set| body = joinRule(body, "@initial(" ++ name ++ ",'" ++ set ++ "')");
    if (column.charset) |set| body = joinRule(body, "@charset(" ++ name ++ ",'" ++ set ++ "')");
    const written: ?[]const u8 = if (column.check) |check| rules.render(check) else null;
    const own = body orelse return written;
    const all = if (written) |check| own ++ " AND " ++ check else own;
    if (!column.nullable) return all;
    const lifted = column.range != null or column.initial != null or column.charset != null;
    const grouped = column.check != null or (type_bound != null and lifted);
    return name ++ " IS NULL OR " ++ (if (grouped) "(" ++ all ++ ")" else all);
}

fn joinRule(comptime before: ?[]const u8, comptime rule: []const u8) []const u8 {
    return if (before) |text| text ++ " AND " ++ rule else rule;
}

fn rangeBound(comptime name: []const u8, comptime range: Range) []const u8 {
    if (range.max) |max| {
        if (range.min == max) return std.fmt.comptimePrint("{s}={d}", .{ name, max });
        return std.fmt.comptimePrint("{s} BETWEEN {d} AND {d}", .{ name, range.min, max });
    }
    if (range.min == 1) return name ++ ">0";
    return std.fmt.comptimePrint("{s}>={d}", .{ name, range.min });
}

fn lengthBound(comptime length: []const u8, comptime bounds: Octets) []const u8 {
    if (bounds.min == bounds.max) return std.fmt.comptimePrint("{s}={d}", .{ length, bounds.max });
    if (bounds.min == 0) return std.fmt.comptimePrint("{s}<={d}", .{ length, bounds.max });
    return std.fmt.comptimePrint("{s} BETWEEN {d} AND {d}", .{ length, bounds.min, bounds.max });
}

fn referenceClause(comptime key: ForeignKey) []const u8 {
    return "REFERENCES " ++ key.references ++ "(" ++ list(key.referenced) ++ ")";
}

fn createIndex(comptime index: Index) []const u8 {
    checkIdentifier(index.name);
    return "CREATE " ++ (if (index.unique) "UNIQUE " else "") ++ "INDEX " ++ index.name ++ " ON " ++ index.table ++ "(" ++ list(index.columns) ++ ")" ++
        (if (index.where) |where| " WHERE " ++ expression(.sqlite, tables[tablePosition(&tables, index.table)], where) else "");
}

const checkIdentifier = rsql.schema.checkIdentifier;

fn list(comptime names: []const []const u8) []const u8 {
    var text: []const u8 = "";
    for (names, 0..) |name, position| text = text ++ (if (position == 0) "" else ",") ++ name;
    return text;
}

fn eqlList(comptime a: []const []const u8, comptime b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

pub const created_form: Form = if (@import("builtin").is_test) .strict else .plain;

pub fn testingNeighbours() bool {
    return @import("builtin").is_test and std.c.getenv("RUI_NEIGHBOURS") != null;
}

pub fn bootstrap(database: *c.sqlite3, selector: []const u8) !void {
    if (testingNeighbours()) return bootstrapIn(database, selector, .plain);
    try bootstrapIn(database, selector, created_form);
}

pub fn bootstrapIn(database: *c.sqlite3, selector: []const u8, comptime form: Form) !void {
    try sqlite.exec(database, "BEGIN EXCLUSIVE");
    errdefer sqlite.rollback(database);
    try sqlite.exec(database, ddlIn(.sqlite, form));
    try sqlite.exec(database, identity_sql);
    try sqlite.exec(database, version_sql);
    const statement = try sqlite.prepare(database, store_row_sql);
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.bindText(statement, 1, selector);
    try sqlite.expectDone(statement);
    try sqlite.exec(database, store_lane_row_sql);
    try sqlite.exec(database, publication_row_sql);
    try sqlite.exec(database, "COMMIT");
}

pub const MigrationNotice = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, event: Event) void,

    pub const Event = union(enum) { begin: u32, end };
};

pub fn openExisting(io: std.Io, database: *c.sqlite3, selector: []const u8, identity_mismatch: ?*IdentityMismatch, notice: ?MigrationNotice) !void {
    if (try sqlite.pragmaInt(database, "PRAGMA application_id") != application_id) return error.WrongStoreIdentity;
    const found = try sqlite.pragmaInt(database, "PRAGMA user_version");
    const first_step = switch (schema_catalog.opening(found, migration_baseline, schema_version)) {
        .current => return validateCurrent(database, selector, identity_mismatch),
        .refused => return error.WrongStoreVersion,
        .migrate => |step| step,
    };
    if (notice) |told| told.notify(told.context, .{ .begin = found });
    try migrate(io, database, selector, found, migrations[first_step..], identity_mismatch);
    if (notice) |told| told.notify(told.context, .end);
}

pub noinline fn migrate(io: std.Io, database: *c.sqlite3, selector: []const u8, from: u32, steps: []const Migration, identity_mismatch: ?*IdentityMismatch) !void {
    try migrationBackup(io, database);
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    defer sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF") catch {};
    try sqlite.exec(database, "BEGIN EXCLUSIVE");
    errdefer sqlite.rollback(database);
    if (try sqlite.pragmaInt(database, "PRAGMA user_version") != from) return error.WrongStoreVersion;
    for (steps) |step| try applySqliteStep(database, step);
    {
        const violations = try sqlite.prepare(database, "PRAGMA foreign_key_check");
        defer _ = c.sqlite3_finalize(violations);
        switch (c.sqlite3_step(violations)) {
            c.SQLITE_DONE => {},
            c.SQLITE_ROW => return error.MigrationBrokeForeignKey,
            else => return error.StatementFailed,
        }
    }
    try sqlite.exec(database, version_sql);
    try sqlite.exec(database, "UPDATE store SET format=" ++ format_text ++ " WHERE slot=1");
    try validateCurrent(database, selector, identity_mismatch);
    try sqlite.exec(database, "COMMIT");
}

pub fn applySqliteStep(database: *c.sqlite3, step: Migration) !void {
    if (step.from < first_formed_step) {
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
        return;
    }
    if (step.from == 175) try sqlite.migrationHash(database, true);
    defer if (step.from == 175) sqlite.migrationHash(database, false) catch unreachable;
    const strict = try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='tool_set' AND instr(sql,'CHECK(')>0") != 0;
    if (strict) {
        for (step.sqlite) |statement| try sqlite.exec(database, inForm(statement, .strict));
    } else for (step.sqlite_plain orelse step.sqlite) |statement| try sqlite.exec(database, statement);
}

fn inForm(statement: [:0]const u8, comptime form: Form) [:0]const u8 {
    const Pair = struct { other: []const u8, sql: [:0]const u8 };
    const pairs = comptime blk: {
        @setEvalBranchQuota(4 * objects_quota);
        const other: Form = if (form == .strict) .plain else .strict;
        var result: []const Pair = &.{};
        for (objectsAsCreated(.sqlite, form)) |object| if (object.kind == .table) {
            for (objectsAsCreated(.sqlite, other)) |found| if (std.mem.eql(u8, found.name, object.name)) {
                result = result ++ .{Pair{ .other = found.sql, .sql = std.fmt.comptimePrint("{s}", .{object.sql}) }};
            };
        };
        break :blk result;
    };
    for (pairs) |pair| if (std.mem.eql(u8, statement, pair.other)) return pair.sql;
    return statement;
}

fn migrationBackup(io: std.Io, database: *c.sqlite3) !void {
    return writeMigrationBackup(io, database) catch |err| switch (err) {
        error.MigrationBackupFailed => err,
        else => {
            std.log.warn("Store migration backup failed: {s}", .{@errorName(err)});
            return error.MigrationBackupFailed;
        },
    };
}

const store_extension = ".sqlite3";
const backup_extension = ".backup";
comptime {
    if (backup_extension.len >= store_extension.len) @compileError("a backup's path must be shorter than its Store's");
}

fn writeMigrationBackup(io: std.Io, database: *c.sqlite3) !void {
    const path = std.mem.span(c.sqlite3_db_filename(database, "main") orelse return error.MigrationBackupFailed);
    if (!std.mem.endsWith(u8, path, store_extension)) return error.MigrationBackupFailed;
    const directory_path = std.fs.path.dirname(path) orelse return error.MigrationBackupFailed;
    const directory = try std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true });
    defer directory.close(io);
    const store_name = std.fs.path.basename(path);
    const directory_prefix = path[0 .. path.len - store_name.len];
    var backup_name_buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const backup_name = try std.fmt.bufPrint(&backup_name_buffer, "{s}" ++ backup_extension, .{store_name[0 .. store_name.len - store_extension.len]});
    var sidecar_buffer: [backup_name_buffer.len + "-journal".len]u8 = undefined;
    for ([_][]const u8{ "-journal", "-wal", "-shm" }) |suffix| {
        const sidecar = try std.fmt.bufPrint(&sidecar_buffer, "{s}{s}", .{ backup_name, suffix });
        _ = directory.statFile(io, sidecar, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NameTooLong => continue,
            else => return err,
        };
        std.log.warn("Store migration backup blocked by existing SQLite sidecar {s}{s}", .{ directory_prefix, sidecar });
        return error.MigrationBackupFailed;
    }

    const stage_file = "b";
    var stage_name: [6]u8 = ".00000".*;
    // SQLite: sidecar files add a suffix to the database path.
    comptime std.debug.assert(stage_name.len + 1 + stage_file.len <= store_extension.len);
    const alphabet = std.base64.url_safe_no_pad.alphabet_chars;
    while (true) {
        var random: [stage_name.len - 1]u8 = undefined;
        try std.Io.randomSecure(io, &random);
        for (random, stage_name[1..]) |byte, *letter| letter.* = alphabet[byte & 63];
        directory.createDir(io, &stage_name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break;
    }
    defer directory.deleteTree(io, &stage_name) catch |err| {
        std.log.warn("Store migration backup could not remove staging directory {s}{s} ({s})", .{ directory_prefix, stage_name, @errorName(err) });
    };
    const stage = try directory.openDir(io, &stage_name, .{});
    defer stage.close(io);
    const reserved = try stage.createFile(io, stage_file, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    reserved.close(io);
    var stage_buffer: [store_path.max_database_path_bytes + 1]u8 = undefined;
    const stage_path = try std.fmt.bufPrintSentinel(&stage_buffer, "{s}{s}/" ++ stage_file, .{ directory_prefix, &stage_name }, 0);
    try copyMigrationBackup(database, stage_path);
    {
        const copy = try stage.openFile(io, stage_file, .{});
        defer copy.close(io);
        try copy.sync(io);
    }
    try stage.rename(stage_file, directory, backup_name, io);
    // POSIX: a rename is durable only once its directory is synced.
    const directory_file: std.Io.File = .{ .handle = directory.handle, .flags = .{ .nonblocking = false } };
    try directory_file.sync(io);
}

pub threadlocal var testing_backup_fault: enum { none, partial_copy, busy_close } = .none;

fn copyMigrationBackup(database: *c.sqlite3, stage_path: [:0]const u8) !void {
    var target: ?*c.sqlite3 = null;
    errdefer _ = c.sqlite3_close(target);
    if (c.sqlite3_open_v2(stage_path, &target, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK)
        return error.MigrationBackupFailed;
    const copying = c.sqlite3_backup_init(target, "main", database, "main") orelse return error.MigrationBackupFailed;
    const pages: c_int = if (@import("builtin").is_test and testing_backup_fault == .partial_copy) 1 else -1;
    const stepped = c.sqlite3_backup_step(copying, pages);
    if (c.sqlite3_backup_finish(copying) != c.SQLITE_OK or stepped != c.SQLITE_DONE) return error.MigrationBackupFailed;
    const journal = sqlite.diagnosticTextPragma(target.?, "PRAGMA journal_mode=DELETE") orelse return error.MigrationBackupFailed;
    if (!journal.eql("delete")) return error.MigrationBackupFailed;
    const pending = if (@import("builtin").is_test and testing_backup_fault == .busy_close) try sqlite.prepare(target.?, "SELECT 1") else null;
    defer if (pending) |statement| {
        _ = c.sqlite3_finalize(statement);
    };
    if (c.sqlite3_close(target) != c.SQLITE_OK) return error.MigrationBackupFailed;
}

const shadows = blk: {
    var named: [corpus.shadow.len]schema_catalog.Shadow = undefined;
    for (corpus.shadow, &named) |shadow, *slot| slot.* = .{ .name = shadow[0], .sql = shadow[1] };
    break :blk named;
};

fn validateObjects(database: *c.sqlite3, comptime form: Form, report: bool) !void {
    var objects_found: schema_catalog.Catalog = .of(comptime objectsIn(.sqlite, form), &shadows);
    const statement = try sqlite.prepare(database, "SELECT type,name,tbl_name,sql FROM sqlite_schema");
    defer _ = c.sqlite3_finalize(statement);
    while (true) {
        switch (c.sqlite3_step(statement)) {
            c.SQLITE_DONE => break,
            c.SQLITE_ROW => {},
            else => return error.StatementFailed,
        }
        const row: schema_catalog.Row = .{
            .kind = try columnText(statement, 0),
            .name = try columnText(statement, 1),
            .table = try columnText(statement, 2),
            .sql = if (c.sqlite3_column_type(statement, 3) == c.SQLITE_NULL) null else try columnText(statement, 3),
        };
        switch (objects_found.take(row)) {
            .admitted => {},
            .refused => return error.WrongStoreSchema,
            .differs => |object| {
                if (comptime @import("builtin").is_test) if (report) std.debug.print("SQLite object definition differs {s}\nexpected: {s}\nfound: {s}\n", .{ object.name, object.sql, row.sql.? });
                return error.WrongStoreSchema;
            },
        }
    }
    if (!objects_found.complete()) return error.WrongStoreSchema;
}

fn validateCurrent(database: *c.sqlite3, selector: []const u8, identity_mismatch: ?*IdentityMismatch) !void {
    validateObjects(database, created_form, false) catch |first| {
        if (first != error.WrongStoreSchema) return first;
        const other: Form = if (created_form == .strict) .plain else .strict;
        validateObjects(database, other, false) catch |second| {
            if (second != error.WrongStoreSchema) return second;
            return validateObjects(database, created_form, true);
        };
    };
    const statement = try sqlite.prepare(database, "SELECT format,store_id,store_selector FROM store WHERE slot=1");
    defer _ = c.sqlite3_finalize(statement);
    const row: ?schema_catalog.StoreRow = if (c.sqlite3_step(statement) != c.SQLITE_ROW) null else .{
        .format = if (c.sqlite3_column_type(statement, 0) == c.SQLITE_INTEGER) c.sqlite3_column_int64(statement, 0) else null,
        .store_id = try columnText(statement, 1),
        .selector = try sqlite.columnText(statement, 2),
    };
    switch (schema_catalog.storeRow(row, schema_version, selector)) {
        .current => {},
        .refused => |err| return err,
        .elsewhere => |saved| {
            if (identity_mismatch) |out| out.saved_selector = saved;
            return error.StoreIdentityMismatch;
        },
    }
}

fn columnText(statement: *c.sqlite3_stmt, column: c_int) ![]const u8 {
    const text = c.sqlite3_column_text(statement, column) orelse return error.OutOfMemory;
    return text[0..@intCast(c.sqlite3_column_bytes(statement, column))];
}

const mysql_test_order: Table = .{
    .name = "turn",
    .columns = &.{
        .{ .name = "turn_id", .type = .int },
        .{ .name = "code", .type = .{ .text = null } },
        .{ .name = "live", .type = .flag, .default = "0" },
    },
    .primary_key = &.{"turn_id"},
    .foreign_keys = &.{references("code", "content", &.{"label"})},
};
const mysql_test_label: Table = .{
    .name = "content",
    .columns = &.{
        .{ .name = "label", .type = .{ .text = .{ .min = 1, .max = 8 } } },
        .{ .name = "note", .type = .{ .text = .{ .max = 100 } }, .nullable = true },
        .{ .name = "body", .type = .{ .bytes = null }, .check = rules.of("length(body)<10", .{}) },
        .{ .name = "first_turn", .type = .int },
    },
    .primary_key = &.{"label"},
    .foreign_keys = &.{references("first_turn", "turn", &.{"turn_id"})},
};

test "MySQL types come from foreign keys, bounds and keys, and a key cycle closes after its tables" {
    const rendered = comptime mysqlObjects(&[_]Table{ mysql_test_order, mysql_test_label }, &.{}, .strict).objects;
    try std.testing.expectEqual(3, rendered.len);
    try std.testing.expectEqualStrings(
        "CREATE TABLE turn(\n turn_id BIGINT NOT NULL,\n code VARBINARY(8) NOT NULL,\n live TINYINT NOT NULL DEFAULT 0,\n PRIMARY KEY(turn_id),\n" ++
            " CHECK(live IN (0,1))\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci",
        rendered[0].sql,
    );
    try std.testing.expectEqualStrings(
        "CREATE TABLE content(\n label VARBINARY(8) NOT NULL,\n note TEXT,\n body LONGBLOB NOT NULL,\n first_turn BIGINT NOT NULL,\n PRIMARY KEY(label),\n" ++
            " FOREIGN KEY(first_turn) REFERENCES turn(turn_id),\n CHECK(OCTET_LENGTH(label) BETWEEN 1 AND 8),\n" ++
            " CHECK(note IS NULL OR OCTET_LENGTH(note)<=100),\n CHECK(length(body)<10)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci",
        rendered[1].sql,
    );
    try std.testing.expectEqualStrings("ALTER TABLE turn ADD FOREIGN KEY(code) REFERENCES content(label)", rendered[2].sql);
    const unbounded = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = null } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqualStrings(
        "schema: content.label is in a key with no bound; MySQL keys only bounded values: give its type a .max",
        comptime mysqlObjects(&unbounded, &.{}, .strict).refused,
    );
}

test "each partial index takes its MySQL form" {
    const open: Index = .{ .name = "open", .table = "turn", .columns = &.{ "session_ref", "turn_id DESC" }, .where = "outcome_code IS NULL" };
    try std.testing.expectEqualStrings("CREATE INDEX open ON turn(session_ref,turn_id DESC)", comptime createMysqlIndex(open));
    try std.testing.expectEqualStrings(
        "CREATE UNIQUE INDEX handle ON action_operation(sender_handle,action_id)",
        comptime createMysqlIndex(.{ .name = "handle", .table = "action_operation", .columns = &.{ "sender_handle", "action_id" }, .unique = true, .where = "sender_handle IS NOT NULL" }),
    );
}

test "the schema's MySQL DDL keeps each foreign key once and no SQLite spelling" {
    const rendered = comptime objects(.mysql);
    for (rendered) |object| {
        for ([_][]const u8{ "STRICT", "ROWID", "GLOB", "FILTER", "rui_served", "rui_admits", "INDEXED", "WHERE" }) |sqlite_only| {
            try std.testing.expect(std.mem.indexOf(u8, object.sql, sqlite_only) == null);
        }
    }
    inline for (tables) |table| {
        inline for (table.foreign_keys) |key| {
            const clause = comptime "FOREIGN KEY(" ++ list(key.columns) ++ ") " ++ referenceClause(key);
            var found: usize = 0;
            for (rendered) |object| {
                const owner = switch (object.kind) {
                    .table => std.mem.eql(u8, object.name, table.name),
                    .foreign_key => std.mem.startsWith(u8, object.sql, "ALTER TABLE " ++ table.name ++ " "),
                    .index => false,
                };
                if (owner) found += std.mem.count(u8, object.sql, clause);
            }
            try std.testing.expectEqual(@as(usize, 1), found);
        }
    }
    const output_items = for (rendered) |object| {
        if (std.mem.eql(u8, object.name, "model_output_item")) break object.sql;
    } else unreachable;
    try std.testing.expect(std.mem.indexOf(u8, output_items, " session_ref VARBINARY(6) NOT NULL,") != null);
}

test "each engine's DDL holds only its own tables and columns" {
    const sqlite_ddl = comptime ddl(.sqlite);
    const mysql_ddl = comptime ddl(.mysql);
    for ([_][]const u8{"CREATE TABLE content_chunk("}) |mysql_only| {
        try std.testing.expect(std.mem.indexOf(u8, sqlite_ddl, mysql_only) == null);
        try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, mysql_only) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, sqlite_ddl, " payload BLOB NOT NULL CHECK(length(payload)=byte_length)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "payload") == null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, " bytes LONGBLOB NOT NULL,") != null);
    try std.testing.expect(comptime lacks(.mysql, "content", "payload"));
    try std.testing.expect(!comptime lacks(.sqlite, "content", "payload"));
    try std.testing.expect(!comptime lacks(.mysql, "content", "digest"));
}

test "MySQL indexes every table's stamp columns and SQLite indexes none" {
    const sqlite_ddl = comptime ddl(.sqlite);
    const mysql_ddl = comptime ddl(.mysql);
    inline for (tables) |table| if (comptime table.engines.on(.mysql)) {
        inline for (catalog.stamp_columns) |name| {
            const index = "CREATE INDEX " ++ table.name ++ "_" ++ name ++ " ON " ++ table.name ++ "(" ++ name ++ ")";
            try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, index) != null);
            try std.testing.expect(std.mem.indexOf(u8, sqlite_ddl, index) == null);
        }
    };
}

test "no declared index repeats or only begins another index or key of its table on either engine" {
    @setEvalBranchQuota(objects_quota);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        inline for (indexes, 0..) |index, at| {
            if (dialect == .mysql or comptime onSqlite(index)) {
                const columns = comptime if (dialect == .mysql) mysqlIndexColumns(index) else index.columns;
                const table = comptime tables[tablePosition(&tables, index.table)];
                if (index.where == null or dialect == .mysql) {
                    for ([_][]const []const u8{table.primary_key} ++ table.uniques) |key| {
                        if (!index.unique or columns.len == key.len) try std.testing.expect(!leads(columns, key));
                    }
                }
                inline for (indexes, 0..) |other, other_at| {
                    if (at != other_at and comptime std.mem.eql(u8, index.table, other.table) and (dialect == .mysql or onSqlite(other))) {
                        const other_columns = comptime if (dialect == .mysql) mysqlIndexColumns(other) else other.columns;
                        const same_rows = dialect == .mysql or other.where == null and index.where == null or
                            other.where != null and index.where != null and std.mem.eql(u8, other.where.?, index.where.?);
                        if (same_rows and (!index.unique or other.unique and columns.len == other_columns.len)) {
                            try std.testing.expect(!leads(columns, other_columns));
                        }
                    }
                }
            }
        }
    }
}

fn leads(columns: []const []const u8, key: []const []const u8) bool {
    if (columns.len > key.len) return false;
    for (columns, key[0..columns.len]) |column, part| if (!std.mem.eql(u8, column, part)) return false;
    return true;
}

test "each forced unique key is the one MySQL names for its first column, and its catalog line ends in that name" {
    @setEvalBranchQuota(objects_quota);
    const lines = catalogLinesForTesting(.strict);
    inline for (mysql_forced_uniques) |forced| {
        var keys_begun: usize = 0;
        for (tables[comptime tablePosition(&tables, forced.table)].uniques) |unique| {
            if (std.mem.eql(u8, unique[0], forced.column)) keys_begun += 1;
        }
        try std.testing.expectEqual(1, keys_begun);
        for (indexes) |index| if (std.mem.eql(u8, index.table, forced.table)) try std.testing.expect(!std.mem.eql(u8, index.name, forced.column));
        var named: usize = 0;
        for (lines) |line| {
            if (std.mem.startsWith(u8, line, "i " ++ forced.table ++ " u " ++ forced.column) and std.mem.endsWith(u8, line, " BTREE YES " ++ forced.column)) named += 1;
        }
        try std.testing.expectEqual(1, named);
    }
}

test "fresh MySQL schemas use ordinary indexes for history and report pages" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        const mysql_ddl = comptime ddlIn(.mysql, form);
        try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "GENERATED ALWAYS") == null);
        inline for (.{
            "model_call_admission ON model_call(session_ref,admission_position)",
            "model_call_context_history ON model_call(session_ref,resolution_code,admission_position)",
            "model_call_compaction_bases ON model_call(session_ref,purpose,resolution_code(16),admission_position)",
            "model_output_call_order ON model_output_item(session_ref,item_kind,operation_id,call_ordinal)",
            "model_output_call_results ON model_output_item(session_ref,item_kind,action_kind,operation_id,acceptance_position)",
            "model_output_call_acceptance ON model_output_item(session_ref,acceptance_position)",
        }) |key| try std.testing.expect(std.mem.indexOf(u8, mysql_ddl, "CREATE INDEX " ++ key ++ ";") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, comptime ddl(.sqlite), "CREATE INDEX model_call_compaction_bases ON model_call(session_ref,admission_position) WHERE purpose=1 AND resolution_code='compacted';") != null);
}

const mysql_plain_slot: Table = .{
    .name = "slot",
    .columns = &.{
        .{ .name = "p", .type = .int },
        .{ .name = "q", .type = .int },
    },
    .primary_key = &.{ "p", "q" },
};
const mysql_plain_loan: Table = .{
    .name = "loan",
    .columns = &.{
        .{ .name = "owner", .type = .int },
        .{ .name = "made", .type = .int },
        .{ .name = "x", .type = .int },
        .{ .name = "y", .type = .int },
        .{ .name = "z", .type = .int },
    },
    .primary_key = &.{ "owner", "made" },
    .foreign_keys = &.{
        references("owner", "slot", &.{"p"}),
        references("z", "slot", &.{"q"}),
        references("x", "slot", &.{"p"}),
        .{ .columns = &.{ "x", "y" }, .references = "slot", .referenced = &.{ "p", "q" } },
    },
};
const mysql_plain_hold: Table = .{
    .name = "hold",
    .columns = &.{
        .{ .name = "id", .type = .int },
        .{ .name = "owner", .type = .int },
        .{ .name = "made", .type = .int },
        .{ .name = "note", .type = .{ .text = .{ .max = 8 } }, .nullable = true },
    },
    .primary_key = &.{"id"},
    .foreign_keys = &.{references("owner", "slot", &.{"p"})},
};

test "plain MySQL tables have only declared keys" {
    const rendered = comptime mysqlObjects(
        &[_]Table{ mysql_plain_slot, mysql_plain_loan, mysql_plain_hold },
        &.{.{ .name = "by_owner", .table = "hold", .columns = &.{ "owner", "made" } }},
        .plain,
    ).objects;
    try std.testing.expectEqual(4, rendered.len);
    try std.testing.expectEqualStrings(
        "CREATE TABLE slot(\n p BIGINT NOT NULL,\n q BIGINT NOT NULL,\n PRIMARY KEY(p,q)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci",
        rendered[0].sql,
    );
    try std.testing.expectEqualStrings(
        "CREATE TABLE loan(\n owner BIGINT NOT NULL,\n made BIGINT NOT NULL,\n x BIGINT NOT NULL,\n y BIGINT NOT NULL,\n z BIGINT NOT NULL,\n" ++
            " PRIMARY KEY(owner,made)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci",
        rendered[1].sql,
    );
    try std.testing.expectEqualStrings(
        "CREATE TABLE hold(\n id BIGINT NOT NULL,\n owner BIGINT NOT NULL,\n made BIGINT NOT NULL,\n note TEXT,\n PRIMARY KEY(id)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci",
        rendered[2].sql,
    );
    try std.testing.expectEqualStrings("CREATE INDEX by_owner ON hold(owner,made)", rendered[3].sql);
    const plain = comptime ddlIn(.mysql, .plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\n KEY(") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "FOREIGN KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, " CHECK(") == null);
}

test "a catalog line names each table, column, index, foreign key and CHECK count MySQL keeps" {
    const lines = comptime catalogLines(&[_]Table{ mysql_test_order, mysql_test_label }, &.{
        .{ .name = "open", .table = "turn", .columns = &.{ "code", "turn_id DESC" }, .where = "live=1" },
        .{ .name = "by_live", .table = "turn", .columns = &.{"live"} },
        .{ .name = "by_note", .table = "content", .columns = &.{"label"}, .unique = true },
    }, .strict);
    const expected = [_][]const u8{
        "t turn InnoDB utf8mb4_unicode_ci",
        "c turn turn_id bigint NO -",
        "c turn code varbinary(8) NO -",
        "c turn live tinyint NO -",
        "k turn 1",
        "f turn code content label",
        "i turn u turn_id BTREE YES",
        "i turn n code,turn_id desc BTREE YES",
        "i turn n live BTREE YES by_live",
        "t content InnoDB utf8mb4_unicode_ci",
        "c content label varbinary(8) NO -",
        "c content note text YES utf8mb4_unicode_ci",
        "c content body longblob NO -",
        "c content first_turn bigint NO -",
        "k content 3",
        "f content first_turn turn turn_id",
        "i content u label BTREE YES",
        "i content u label BTREE YES by_note",
        "i content n first_turn BTREE YES",
    };
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, line| try std.testing.expectEqualStrings(want, line);
    try std.testing.expect(catalogLineDigest("t turn") != catalogLineDigest("t content"));
}

const references_without_lookup = [_]struct { table: []const u8, keys: []const []const u8 }{
    .{ .table = "action_operation", .keys = &.{ "background_content_id", "parent_operation_id,session_ref", "parent_operation_id,call_ordinal,tool_kind", "resolution_content_id", "session_ref,permission_revision" } },
    .{ .table = "action_value", .keys = &.{"content_id"} },
    .{ .table = "admission", .keys = &.{ "content_id", "sender_session_ref" } },
    .{ .table = "command", .keys = &.{ "primary_content_id", "secondary_content_id" } },
    .{ .table = "context_capture", .keys = &.{"content_id"} },
    .{ .table = "conversation_entry", .keys = &.{ "call_arguments_content_id", "call_id_content_id", "call_name_content_id", "catalog_content_id", "content_id", "item_extras_content_id", "source_admission_id,source_kind", "turn_id" } },
    .{ .table = "model_call", .keys = &.{ "resolution_content_id", "session_ref,settings_revision", "tool_set_id" } },
    .{ .table = "model_output_item", .keys = &.{ "arguments_content_id", "call_id_content_id", "extras_content_id", "hosted_pattern_content_id", "message_content_id", "name_content_id", "operation_id,session_ref", "rejection_content_id" } },
    .{ .table = "model_output_part", .keys = &.{ "extras_content_id", "text_content_id" } },
    .{ .table = "pending_child_result", .keys = &.{"frame_content_id"} },
    .{ .table = "session", .keys = &.{ "app_tool_set_id", "instructions_content_id", "loaded_tool_set_id", "output_schema_content_id", "pin_command_key", "tool_set_id" } },
    .{ .table = "session_inbox", .keys = &.{"frame_content_id"} },
    .{ .table = "session_mail", .keys = &.{"content_id"} },
    .{ .table = "session_revision", .keys = &.{ "app_tool_set_id", "compaction_instructions_content_id", "instructions_content_id", "loaded_tool_set_id", "metadata_content_id", "output_schema_content_id", "session_ref,effort_source_revision", "tool_set_id" } },
    .{ .table = "store", .keys = &.{"host_tool_set_id"} },
    .{ .table = "tool_record", .keys = &.{ "description_content_id", "input_schema_content_id" } },
    .{ .table = "turn", .keys = &.{ "first_admission_id", "outcome_content_id" } },
};

test "only reviewed references can lack a declared index in the plain catalog" {
    @setEvalBranchQuota(objects_quota);
    inline for (tables) |table| {
        const implicit = comptime implicitForeignKeyIndexes(&indexes, table);
        inline for (implicit) |columns| {
            const key = comptime list(columns);
            const reviewed = comptime for (references_without_lookup) |group| {
                if (std.mem.eql(u8, group.table, table.name)) break rsql.schema.contains(group.keys, key);
            } else false;
            if (!reviewed) @compileError("review the reverse lookup for " ++ table.name ++ "(" ++ key ++ ")");
        }
    }
}

test "a MySQL key wider than InnoDB keeps is refused" {
    const wide = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = .{ .max = 3073 } } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqualStrings("schema: the key content(label) is 3073 bytes on MySQL, past InnoDB's 3072", comptime mysqlObjects(&wide, &.{}, .strict).refused);
    const fits = [_]Table{.{ .name = "content", .columns = &.{.{ .name = "label", .type = .{ .text = .{ .max = 3072 } } }}, .primary_key = &.{"label"} }};
    try std.testing.expectEqual(1, comptime mysqlObjects(&fits, &.{}, .strict).objects.len);
}

test "MySQL sessions read literals as rsql copies them, and strictly" {
    for ([_][]const u8{ "NO_BACKSLASH_ESCAPES", "STRICT_ALL_TABLES", "ERROR_FOR_DIVISION_BY_ZERO", "ONLY_FULL_GROUP_BY" }) |wanted| {
        var names = std.mem.tokenizeScalar(u8, mysql_sql_mode, ',');
        const found = while (names.next()) |name| {
            if (std.mem.eql(u8, name, wanted)) break true;
        } else false;
        try std.testing.expect(found);
    }
}

const rebuilt_tables = [_]struct { name: []const u8, step: u32 }{
    .{ .name = "admission", .step = 118 },
    .{ .name = "context_capture", .step = 118 },
    .{ .name = "action_value", .step = 118 },
    .{ .name = "turn", .step = 141 },
    .{ .name = "session", .step = 173 },
    .{ .name = "session_revision", .step = 154 },
    .{ .name = "conversation_entry", .step = 182 },
    .{ .name = "model_call", .step = 154 },
    .{ .name = "model_output_item", .step = 182 },
    .{ .name = "model_output_part", .step = 120 },
    .{ .name = "action_operation", .step = 157 },
    .{ .name = "session_inbox", .step = 176 },
    .{ .name = "session_child", .step = 176 },
    .{ .name = "store", .step = 168 },
    .{ .name = "model_fact", .step = 154 },
    .{ .name = "session_state", .step = 154 },
};

fn rebuiltAfter(statement: []const u8, step: u32) bool {
    for (rebuilt_tables) |table| {
        if (table.step <= step) continue;
        var on_buffer: [64]u8 = undefined;
        const on = std.fmt.bufPrint(&on_buffer, " ON {s}(", .{table.name}) catch unreachable;
        if (std.mem.indexOf(u8, statement, on) != null) return true;
    }
    return false;
}

fn retiredByFold(statement: []const u8) bool {
    const retired = [_][]const u8{
        "core_command",        "session_stop(",                   "session_pin_command",        "action_control_command",
        "action_stop_command", "permission_decision_command",     "model_interruption_command", "session_archive_command",
        "session_admission",   "message_admission",               "message_skill",              "agents_md_capture",
        "session_pin(",        "session_compaction_choice",       "history_import",             "session_change(",
        "session_metadata",    "session_compaction_instructions", "model_operation",            "model_tool_call",
        "hosted_target",       "session_skill_catalog",           "session_change_report",      "session_outbox",
        "session_create(",     "session_create_capture",
    };
    for (retired) |name| if (std.mem.indexOf(u8, statement, name) != null) return true;
    return false;
}

test "schema 76 migration creates canonical promotion objects on SQLite and MySQL" {
    const step = migrations[75 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 75), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            if (retiredByFold(statement) or rebuiltAfter(statement, 75)) {
                matched += 1;
                continue;
            }
            for (expected) |object| {
                if (std.mem.eql(u8, object.sql, statement)) {
                    matched += 1;
                    break;
                }
            } else {
                std.debug.print("schema 76 noncanonical {s}: {s}\n", .{ @tagName(dialect), statement });
                for (expected) |object| if (std.mem.indexOf(u8, statement, object.name) != null) {
                    std.debug.print("canonical {s}: {s}\n", .{ object.name, object.sql });
                };
                return error.NoncanonicalMigrationObject;
            }
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 13 else 2), matched);
    }
}

test "schema 75 migration creates canonical pin objects on SQLite and MySQL" {
    const step = migrations[74 - migration_baseline];
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            if (retiredByFold(statement)) {
                matched += 1;
                continue;
            }
            for (expected) |object| {
                if (std.mem.eql(u8, object.sql, statement)) {
                    matched += 1;
                    break;
                }
            } else return error.NoncanonicalMigrationObject;
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 4 else 2), matched);
    }
}

test "schema 75 preserves Commands and references while adding empty pin organization" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 74) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE original_commands AS SELECT * FROM core_command");
    try sqlite.exec(database, "CREATE TEMP TABLE original_stops AS SELECT * FROM session_stop");
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=74");
    try sqlite.exec(database, identity_sql);
    const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',?1),('format','74')");
    defer _ = c.sqlite3_finalize(meta);
    try sqlite.bindText(meta, 1, root);
    try sqlite.expectDone(meta);
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_commands EXCEPT SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM command)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM command EXCEPT SELECT * FROM original_commands)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_stops EXCEPT SELECT command_key,session_ref,selected_turn_id,stop_position,admission_cutoff,stopped_at,parent_caused FROM command WHERE session_ref IS NOT NULL)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE pin_command_key IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM command WHERE pinned IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try sqlite.exec(database, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,pinned) VALUES('pin-migration',7,'d8mv7p',zeroblob(32),1,'',0,0,100,1)");
    try sqlite.exec(database, "UPDATE session SET pin_command_key='pin-migration' WHERE session_ref='d8mv7p'");
    try sqlite.exec(database, "UPDATE session SET pin_command_key=NULL WHERE session_ref='d8mv7p'");
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND pin_command_key IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT pinned FROM command WHERE command_key='pin-migration'"));
}

test "schema 74 migration only deletes the saved wire label on SQLite and MySQL" {
    const step = migrations[73 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 73), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        try std.testing.expectEqualStrings("DELETE FROM store_meta WHERE meta_key='wire_version'", statements[0]);
    }
    try std.testing.expectEqualStrings("DELETE FROM store_meta WHERE meta_key='wire_version';\n", mysqlMigration(73));
    try std.testing.expect(std.mem.endsWith(u8, mysqlMigrationFrom(migration_baseline).?, "UPDATE store SET format=" ++ format_text ++ " WHERE slot=1;\n"));
}

test "schema 72 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[71 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 71), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='16' WHERE meta_key='wire_version' AND meta_value='15';\n", mysqlMigration(71));
}

test "schema 71 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[70 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 70), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='15' WHERE meta_key='wire_version' AND meta_value='14';\n", mysqlMigration(70));
}

test "schema 70 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[69 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 69), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (statements) |statement| try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13'", statement);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='14' WHERE meta_key='wire_version' AND meta_value='13';\n", mysqlMigration(69));
}

test "schema 58 migration updates only wire metadata on SQLite and MySQL" {
    const step = migrations[57 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 57), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9'", statements[0]);
    }
    try std.testing.expectEqualStrings("UPDATE store_meta SET meta_value='10' WHERE meta_key='wire_version' AND meta_value='9';\n", mysqlMigration(57));
}

test "schema 57 migration creates the canonical archive objects on SQLite and MySQL" {
    const step = migrations[56 - migration_baseline];
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const expected = comptime objects(dialect);
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        var matched: usize = 0;
        for (statements) |statement| {
            if (!std.mem.startsWith(u8, statement, "CREATE ")) continue;
            for (expected) |object| {
                if (std.mem.eql(u8, object.sql, statement)) {
                    matched += 1;
                    break;
                }
            } else {
                const retired = [_][]const u8{
                    "CREATE TABLE core_command(\n command_key TEXT NOT NULL UNIQUE CHECK(length(CAST(command_key AS BLOB))<=128),\n kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 6),\n target TEXT NOT NULL CHECK(length(CAST(target AS BLOB))<=128),\n input_digest BLOB NOT NULL CHECK(length(input_digest)=32),\n primary_content_id INTEGER REFERENCES content(content_id),\n secondary_content_id INTEGER REFERENCES content(content_id),\n accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),\n code TEXT NOT NULL CHECK(length(CAST(code AS BLOB))<=96),\n revision INTEGER NOT NULL CHECK(revision>=0),\n created INTEGER NOT NULL CHECK(created IN (0,1)),\n command_seq INTEGER PRIMARY KEY NOT NULL CHECK(command_seq>0)\n) STRICT",
                    "CREATE TABLE session_ending_owed(\n turn_id INTEGER PRIMARY KEY NOT NULL REFERENCES turn(turn_id) CHECK(turn_id>0),\n delivered INTEGER NOT NULL CHECK(delivered BETWEEN 0 AND 1),\n suppress_message INTEGER NOT NULL DEFAULT 0 CHECK(suppress_message IN (0,1))\n) STRICT, WITHOUT ROWID",
                    "CREATE INDEX session_ending_open ON session_ending_owed(delivered,turn_id)",
                    "CREATE TABLE session_stop(\n command_key TEXT PRIMARY KEY NOT NULL REFERENCES core_command(command_key),\n session_ref TEXT NOT NULL REFERENCES session(session_ref),\n selected_turn_id INTEGER REFERENCES turn(turn_id),\n position INTEGER CHECK(position>0),\n admission_cutoff INTEGER NOT NULL CHECK(admission_cutoff>=0),\n stopped_at INTEGER NOT NULL CHECK(stopped_at>0),\n parent_caused INTEGER NOT NULL DEFAULT 0 CHECK(parent_caused IN (0,1))\n) STRICT, WITHOUT ROWID",
                    "CREATE TABLE session_archive(\n session_ref TEXT PRIMARY KEY NOT NULL REFERENCES session(session_ref),\n command_key TEXT REFERENCES session_stop(command_key)\n) STRICT, WITHOUT ROWID",
                    "CREATE TABLE session_archive(\n session_ref VARCHAR(6) NOT NULL,\n command_key VARCHAR(128),\n PRIMARY KEY(session_ref),\n FOREIGN KEY(session_ref) REFERENCES session(session_ref),\n FOREIGN KEY(command_key) REFERENCES session_stop(command_key)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin",
                };
                for (retired) |object| {
                    if (std.mem.eql(u8, object, statement)) {
                        matched += 1;
                        break;
                    }
                } else if (retiredByFold(statement)) {
                    matched += 1;
                } else return error.NoncanonicalMigrationObject;
            }
        }
        try std.testing.expectEqual(@as(usize, if (dialect == .sqlite) 11 else 2), matched);
    }
}

const MigrationRecorder = struct {
    begun: ?u32 = null,
    ended: bool = false,

    fn notice(self: *@This()) MigrationNotice {
        return .{ .context = self, .notify = notify };
    }

    fn notify(context: *anyopaque, event: MigrationNotice.Event) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        switch (event) {
            .begin => |from| {
                std.debug.assert(self.begun == null and !self.ended);
                self.begun = from;
            },
            .end => {
                std.debug.assert(self.begun != null and !self.ended);
                self.ended = true;
            },
        }
    }
};

test "schema 57 preserves Commands and stop references while adding nullable archive intent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 56) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=56");
    try sqlite.exec(database, identity_sql);
    {
        const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','9'),('store_selector',?1),('format','56')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
    }
    try sqlite.exec(database, "UPDATE core_command SET primary_content_id=1,secondary_content_id=2,revision=17,code='retained' WHERE command_key='fixture-stop'");
    const legacy_stops = [_]struct { key: []const u8, parent_caused: bool }{
        .{ .key = "rui.core/stop/", .parent_caused = true },
        .{ .key = "rui.core/stop/d8mv7p/rhvzwc/1", .parent_caused = true },
        .{ .key = "rui.core/stop/0", .parent_caused = true },
        .{ .key = "rui.core/stop", .parent_caused = false },
        .{ .key = "rui.core/stop.", .parent_caused = false },
        .{ .key = "rui.core/stop0", .parent_caused = false },
        .{ .key = "rui.core/stop0/next", .parent_caused = false },
        .{ .key = "rui.core/archive/d8mv7p", .parent_caused = false },
    };
    for (legacy_stops, 0..) |each, index| {
        const command = try sqlite.prepare(database, "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) SELECT ?1,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,?2 FROM core_command WHERE command_key='fixture-stop'");
        defer _ = c.sqlite3_finalize(command);
        try sqlite.bindText(command, 1, each.key);
        try sqlite.bindU64(command, 2, 20 + index);
        try sqlite.expectDone(command);
        const ending_stop = try sqlite.prepare(database, "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at) VALUES(?1,'d8mv7p',1,?2,?2,?2)");
        defer _ = c.sqlite3_finalize(ending_stop);
        try sqlite.bindText(ending_stop, 1, each.key);
        try sqlite.bindU64(ending_stop, 2, 10 + index);
        try sqlite.expectDone(ending_stop);
    }
    try sqlite.exec(database, "UPDATE session_stop SET position=NULL WHERE command_key='rui.core/stop0'");
    try sqlite.exec(database, "CREATE TEMP TABLE original_stops AS SELECT * FROM session_stop");
    try sqlite.exec(database, "CREATE TEMP TABLE original_commands AS SELECT * FROM core_command");
    try sqlite.exec(database, "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref IN ('d8mv7p','brhkcj')");
    try sqlite.exec(database, "INSERT INTO session_ending_owed(turn_id,delivered) VALUES(1,0),(2,1)");
    try sqlite.exec(database, "UPDATE turn SET outcome_code='completed',outcome_content_id=5,outcome_position=6,outcome_at=1793781720 WHERE turn_id=2");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE core_command SET kind=6 WHERE command_key='fixture-stop'"));
    var told: MigrationRecorder = .{};
    try openExisting(std.testing.io, database, root, null, told.notice());
    try std.testing.expectEqual(@as(?u32, 56), told.begun);
    try std.testing.expect(told.ended);
    var reopened: MigrationRecorder = .{};
    try openExisting(std.testing.io, database, root, null, reopened.notice());
    try std.testing.expectEqual(@as(?u32, null), reopened.begun);
    try std.testing.expect(!reopened.ended);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "SELECT format FROM store"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_commands EXCEPT SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM command)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq FROM command EXCEPT SELECT * FROM original_commands)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_stops EXCEPT SELECT command_key,session_ref,selected_turn_id,stop_position,admission_cutoff,stopped_at FROM command WHERE session_ref IS NOT NULL)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT command_key,session_ref,selected_turn_id,stop_position,admission_cutoff,stopped_at FROM command WHERE session_ref IS NOT NULL EXCEPT SELECT * FROM original_stops)"));
    for (legacy_stops) |each| {
        const provenance = try sqlite.prepare(database, "SELECT parent_caused FROM command WHERE command_key=?1");
        defer _ = c.sqlite3_finalize(provenance);
        try sqlite.bindText(provenance, 1, each.key);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(provenance));
        try std.testing.expectEqual(@as(c_int, @intFromBool(each.parent_caused)), c.sqlite3_column_int(provenance, 0));
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT parent_caused FROM command WHERE command_key='fixture-stop'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_inbox WHERE kind='ending'"));
    try std.testing.expectEqual(@as(u32, 2), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_mail WHERE target_ref='rhvzwc' AND delivered IS NULL AND kind IN ('ending','event')"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='session_inbox_source' AND sql='CREATE UNIQUE INDEX session_inbox_source ON session_inbox(target_ref,kind,source_id)'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name IN ('session_inbox_open','session_create','session_create_capture','session_outbox')"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE archive_seq IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM command WHERE archived IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='command_target_order' AND sql='CREATE INDEX command_target_order ON command(target,kind,command_seq)'"));
    try sqlite.exec(database, "INSERT INTO command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq,archived,session_ref,selected_turn_id,stop_position,admission_cutoff,action_cutoff,stopped_at,parent_caused) " ++
        "VALUES('archive-request',6,'rhvzwc',zeroblob(32),NULL,NULL,1,'',0,0,10,1,'rhvzwc',NULL,NULL,0,0,1,0),('restore-request',6,'rhvzwc',zeroblob(32),NULL,NULL,1,'',0,0,11,0,NULL,NULL,NULL,NULL,NULL,NULL,NULL)");
    try sqlite.exec(database, "UPDATE session SET archive_seq=10 WHERE session_ref='rhvzwc'");
    try sqlite.exec(database, "UPDATE session SET archive_seq=NULL WHERE session_ref='rhvzwc'");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='rhvzwc' AND archive_seq IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT archived FROM command WHERE command_key='archive-request'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT archived FROM command WHERE command_key='restore-request'"));
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_mail WHERE kind='ending' AND delivered IS NULL"));
}

test "schema 61 migration preserves saved call rows and accepts 200 UTF-8 bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 60) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=60");
    try sqlite.exec(database, identity_sql);
    {
        const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('wire_version','11'),('store_selector',?1),('format','60')");
        defer _ = c.sqlite3_finalize(meta);
        try sqlite.bindText(meta, 1, root);
        try sqlite.expectDone(meta);
    }
    try sqlite.exec(database, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(2,2,'brhkcj',6,5,NULL,1,zeroblob(32),0,0,7,0,'" ++ @as([100]u8, @splat('h')) ++ "',1)");
    try sqlite.exec(database, "UPDATE model_tool_call SET description=NULL WHERE call_ordinal=1");
    const ascii_line: [200]u8 = @splat('a');
    const ascii_overlong = ascii_line ++ "a";
    const utf8_line: [200]u8 = comptime line: {
        var bytes: [200]u8 = undefined;
        for (0..100) |index| bytes[index * 2 ..][0..2].* = "é".*;
        break :line bytes;
    };
    {
        const statement = try sqlite.prepare(database, "UPDATE model_tool_call SET description=?1 WHERE operation_id=2 AND call_ordinal=0");
        defer _ = c.sqlite3_finalize(statement);
        try sqlite.bindText(statement, 1, ascii_overlong[0..101]);
        try std.testing.expectEqual(c.SQLITE_CONSTRAINT, c.sqlite3_step(statement));
    }
    inline for (.{ "model_output_item", "model_tool_call", "model_output_part", "action_operation", "conversation_entry" }) |name| {
        try sqlite.exec(database, "CREATE TEMP TABLE original_" ++ name ++ " AS SELECT * FROM " ++ name);
    }
    try openExisting(std.testing.io, database, root, null, null);
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "SELECT format FROM store"));
    inline for (.{ "model_output_item", "model_tool_call", "model_output_part", "action_operation", "conversation_entry" }) |name| {
        const columns_read = try sqlite.prepare(database, "SELECT group_concat('\"'||replace(name,'\"','\"\"')||'\"',',') FROM pragma_table_info('original_" ++ name ++ "')");
        defer _ = c.sqlite3_finalize(columns_read);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(columns_read));
        const read_columns = try columnText(columns_read, 0);
        try std.testing.expect(read_columns.len > 0);
        const columns = if (comptime std.mem.eql(u8, name, "model_output_item") or std.mem.eql(u8, name, "model_tool_call")) dropped: {
            try std.testing.expect(std.mem.indexOf(u8, read_columns, "\"description\",") != null);
            break :dropped try std.mem.replaceOwned(u8, std.testing.allocator, read_columns, "\"description\",", "");
        } else if (comptime std.mem.eql(u8, name, "conversation_entry")) dropped: {
            try std.testing.expect(std.mem.indexOf(u8, read_columns, "\"source_catalog_position\",") != null);
            break :dropped try std.mem.replaceOwned(u8, std.testing.allocator, read_columns, "\"source_catalog_position\",", "");
        } else try std.testing.allocator.dupe(u8, read_columns);
        defer std.testing.allocator.free(columns);
        const current_columns = if (comptime std.mem.eql(u8, name, "action_operation")) columns: {
            try std.testing.expect(std.mem.indexOf(u8, columns, "\"bash_timeout_ms\"") != null);
            const renamed = try std.mem.replaceOwned(u8, std.testing.allocator, columns, "\"bash_timeout_ms\"", "\"attempt_timeout_ms\"");
            defer std.testing.allocator.free(renamed);
            break :columns try std.mem.replaceOwned(u8, std.testing.allocator, renamed, "\"resolved_at\"", "nullif(\"resolved_at\",0)");
        } else if (comptime std.mem.eql(u8, name, "model_tool_call")) columns: {
            const labelled = try std.mem.replaceOwned(u8, std.testing.allocator, columns, "\"label\"", "\"call_label\"");
            defer std.testing.allocator.free(labelled);
            break :columns try std.mem.replaceOwned(u8, std.testing.allocator, labelled, "\"subject\"", "\"call_subject\"");
        } else try std.testing.allocator.dupe(u8, columns);
        defer std.testing.allocator.free(current_columns);
        const current_table = if (comptime std.mem.eql(u8, name, "model_tool_call")) "model_output_item WHERE call_ordinal IS NOT NULL" else if (comptime std.mem.eql(u8, name, "conversation_entry")) "conversation_entry WHERE entry_kind<>6" else name;
        const forward = try std.fmt.allocPrintSentinel(std.testing.allocator, "SELECT count(*) FROM (SELECT {s} FROM original_{s} EXCEPT SELECT {s} FROM {s})", .{ columns, name, current_columns, current_table }, 0);
        defer std.testing.allocator.free(forward);
        const reverse = try std.fmt.allocPrintSentinel(std.testing.allocator, "SELECT count(*) FROM (SELECT {s} FROM {s} EXCEPT SELECT {s} FROM original_{s})", .{ current_columns, current_table, columns, name }, 0);
        defer std.testing.allocator.free(reverse);
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, forward));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, reverse));
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_operation WHERE background_content_id IS NOT NULL OR background_position IS NOT NULL OR background_at IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item WHERE operation_id=2 AND call_ordinal=0 AND call_label='Run first command' AND call_subject IS NULL"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item WHERE operation_id=2 AND call_ordinal=1 AND call_label IS NULL AND call_subject IS NULL"));
    inline for (.{"UPDATE model_output_item SET call_label=?1 WHERE operation_id=2 AND call_ordinal=0"}) |sql| {
        for ([_][]const u8{ &ascii_line, &utf8_line }) |line| {
            const statement = try sqlite.prepare(database, sql);
            defer _ = c.sqlite3_finalize(statement);
            try sqlite.bindText(statement, 1, line);
            try sqlite.expectDone(statement);
        }
    }
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item WHERE operation_id=2 AND call_ordinal=0 AND length(CAST(call_label AS BLOB))=200 AND call_label='" ++ utf8_line ++ "'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item WHERE operation_id=2 AND item_ordinal=2 AND hosted_action=0 AND hosted_pattern_content_id IS NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_part WHERE part_array=3"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try openExisting(std.testing.io, database, root, null, null);
}

test "MySQL index hints require a named real-column index on that engine" {
    const table: Table = .{
        .name = "fixture",
        .columns = &.{ .{ .name = "id", .type = .int }, .{ .name = "value", .type = .int } },
        .primary_key = &.{"id"},
    };
    const index: Index = .{ .name = "by_value", .table = "fixture", .columns = &.{"value DESC"} };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{index}, "by_value"));
    const unique = comptime blk: {
        var copy = index;
        copy.unique = true;
        copy.columns = &.{"value"};
        copy.where = "value IS NOT NULL";
        break :blk copy;
    };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{unique}, "by_value"));
    const plain_unique = comptime blk: {
        var copy = unique;
        copy.where = null;
        break :blk copy;
    };
    try std.testing.expect(comptime canForceMysqlIndex(&.{table}, &.{plain_unique}, "by_value"));
    const trailing_sqlite_column = comptime blk: {
        var copy = index;
        copy.columns = &.{ "id", "value DESC" };
        break :blk copy;
    };
    const sqlite_table = comptime blk: {
        var copy = table;
        copy.engines = .sqlite;
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_table}, &.{index}, "by_value"));
    const sqlite_column = comptime blk: {
        var copy = table;
        var columns = table.columns[0..2].*;
        columns[1].engines = .sqlite;
        copy.columns = &columns;
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_column}, &.{index}, "by_value"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{sqlite_column}, &.{trailing_sqlite_column}, "by_value"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{index}, "absent"));
    try std.testing.expect(!comptime canForceMysqlIndex(&.{}, &.{index}, "by_value"));
    const missing_column = comptime blk: {
        var copy = index;
        copy.columns = &.{"absent"};
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{missing_column}, "by_value"));
    const leading = comptime blk: {
        var copy = index;
        copy.where = "value IS NOT NULL";
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{leading}, "by_value"));
    const empty = comptime blk: {
        var copy = index;
        copy.columns = &.{};
        break :blk copy;
    };
    try std.testing.expect(!comptime canForceMysqlIndex(&.{table}, &.{empty}, "by_value"));
    try std.testing.expect(!comptime mysqlCanForceIndex("model_call_context_history"));
    try std.testing.expect(comptime mysqlCanForceIndex("model_call_compaction_bases"));
    try std.testing.expect(comptime mysqlCanForceIndex("action_operation_ready"));
    try std.testing.expect(comptime mysqlCanForceIndex("turn_open"));
    try std.testing.expect(comptime mysqlCanForceIndex("model_output_call_acceptance"));
    try std.testing.expect(!comptime mysqlCanForceIndex("absent"));
    inline for (.{ "session_revision_instructions", "session_revision_output_schema" }) |name| {
        try std.testing.expect(comptime hasIndex(name));
        try std.testing.expect(comptime mysqlCanForceIndex(name));
    }
}

test "every forceable MySQL index has a named DDL object" {
    const ddl_objects = comptime objects(.mysql);
    comptime {
        @setEvalBranchQuota(objects_quota);
        for (indexes) |index| {
            if (!mysqlCanForceIndex(index.name)) continue;
            for (ddl_objects) |object| {
                if (object.kind == .index and std.mem.eql(u8, object.name, index.name)) break;
            } else @compileError("missing MySQL index " ++ index.name);
        }
    }
}

test "model call timing format 68 migration preserves format 67 resolutions with null final attempt timings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/store.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations[0 .. 67 - migration_baseline]) |step| {
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_model_resolutions AS SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation");
    try std.testing.expect((try sqlite.pragmaInt(database, "SELECT count(*) FROM old_model_resolutions")) > 0);
    for (migrations[67 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_operation WHERE latency_ms IS NOT NULL OR first_event_ms IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_model_resolutions EXCEPT SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT operation_id,attempt_ordinal,resolution_code,resolved_at FROM model_operation EXCEPT SELECT * FROM old_model_resolutions)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE model_operation SET latency_ms=-1"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE model_operation SET first_event_ms=-1"));
}

test "schema 164 stop migration backfills edges, preserves pending causes and seeds applied receipts above the saved mark" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from == 100) try sqlite.exec(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector','stop-migration'),('format','100')");
        if (step.from == 163) break;
        try applySqliteStep(database, step);
    }
    try sqlite.exec(database, "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='brhkcj';" ++
        "UPDATE store SET command_seq_mark=100000;" ++
        "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,cause_position,applied_at,outcome) VALUES" ++
        "(901001,'brhkcj','d8mv7p','stop',501,1,'applied'),(901002,'brhkcj','d8mv7p','stop',502,0,NULL),(901003,'gone00','d8mv7p','stop',503,1,'gone')");
    const step = migrations[163 - migration_baseline];
    try sqlite.exec(database, "SAVEPOINT cycle;UPDATE session SET parent_ref='brhkcj' WHERE session_ref='d8mv7p'");
    try std.testing.expectError(error.SqliteExecFailed, applySqliteStep(database, step));
    try sqlite.exec(database, "ROLLBACK TO cycle;RELEASE cycle");
    try applySqliteStep(database, step);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_child WHERE sender_ref='d8mv7p' AND child_ref='brhkcj'"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_outbox WHERE (cause_position=501 AND answer=1) OR (cause_position=502 AND answer IS NULL) OR (cause_position=503 AND answer=0)"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM command WHERE command_key LIKE 'rui.core/stop/%/brhkcj/%/d8mv7p/%/501' AND command_seq>100000 AND accepted=1 AND stop_position IS NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_inbox WHERE kind='stop'"));
}

test "schema 80 creator migration retains all prior session facts and backfills only known parents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/creator.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 79) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='brhkcj'");
    try sqlite.exec(database, "UPDATE session SET parent_ref='brhkcj' WHERE session_ref='rhvzwc'");
    const old_columns = comptime blk: {
        var names: []const u8 = "";
        for (tables) |table| {
            if (!std.mem.eql(u8, table.name, "session")) continue;
            for (table.columns) |column| {
                if (column.after_stamps or std.mem.eql(u8, column.name, "updated_at") or std.mem.eql(u8, column.name, "creator_ref") or std.mem.eql(u8, column.name, "archive_seq") or
                    std.mem.eql(u8, column.name, "app_tool_set_id") or std.mem.eql(u8, column.name, "app_lane") or
                    std.mem.eql(u8, column.name, "pin_command_key") or std.mem.eql(u8, column.name, "compaction_default_derived") or
                    std.mem.eql(u8, column.name, "birth_id") or std.mem.eql(u8, column.name, "obligation_since") or std.mem.startsWith(u8, column.name, "import_")) continue;
                if (names.len != 0) names = names ++ ",";
                names = names ++ column.name;
            }
        }
        break :blk names;
    };
    try sqlite.exec(database, "CREATE TEMP TABLE original_sessions AS SELECT " ++ old_columns ++ " FROM session");
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF;PRAGMA user_version=79");
    try sqlite.exec(database, identity_sql);
    const meta = try sqlite.prepare(database, "INSERT INTO store_meta(meta_key,meta_value) VALUES('store_selector',?1),('format','79')");
    defer _ = c.sqlite3_finalize(meta);
    try sqlite.bindText(meta, 1, root);
    try sqlite.expectDone(meta);
    for (0..2) |_| {
        try openExisting(std.testing.io, database, root, null, null);
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM session"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM original_sessions EXCEPT SELECT " ++ old_columns ++ " FROM session)"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT " ++ old_columns ++ " FROM session EXCEPT SELECT * FROM original_sessions)"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='d8mv7p' AND creator_ref IS NULL"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='brhkcj' AND creator_ref='d8mv7p'"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE session_ref='rhvzwc' AND creator_ref='brhkcj'"));
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    }
}

test "schema 80 creator migration matches canonical SQLite and MySQL column constraints" {
    const step = migrations[79 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 79), step.from);
    try std.testing.expectEqual(@as(usize, 2), step.sqlite.len);
    try std.testing.expectEqual(@as(usize, 2), step.mysql.len);
    const session = comptime blk: {
        for (tables) |table| if (std.mem.eql(u8, table.name, "session")) break :blk table;
        unreachable;
    };
    const creator = comptime blk: {
        for (session.columns) |column| if (std.mem.eql(u8, column.name, "creator_ref")) break :blk column;
        unreachable;
    };
    try std.testing.expect(creator.nullable and creator.sqlite_added);
    try std.testing.expectEqualStrings("ALTER TABLE session ADD COLUMN" ++ comptime columnDefinition(session, creator, .strict), step.sqlite[0]);
    try std.testing.expectEqualStrings("UPDATE session SET creator_ref=parent_ref", step.sqlite[1]);
    try std.testing.expectEqualStrings(step.sqlite[1], step.mysql[1]);
    const canonical_session_mysql = comptime blk: {
        for (objects(.mysql)) |object| if (std.mem.eql(u8, object.name, "session")) break :blk object.sql;
        unreachable;
    };
    const obligation_position = std.mem.indexOf(u8, canonical_session_mysql, "obligation_since BIGINT").?;
    const creator_position = std.mem.indexOf(u8, canonical_session_mysql, "creator_ref VARBINARY(6)").?;
    try std.testing.expect(obligation_position < creator_position);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "ADD COLUMN creator_ref VARCHAR(6) AFTER obligation_since") != null);
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, "CHECK(" ++ comptime rules.render(creator.check.?) ++ ")") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "CHECK(" ++ comptime rules.render(creator.check.?) ++ ")") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "FOREIGN KEY(creator_ref) REFERENCES session(session_ref)") != null);
}

test "schema 81 preserves model stop sources and adds exclusive command sources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/stop.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 80) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "INSERT INTO action_stop(source_action_id,target_action_id) SELECT min(action_id),max(action_id) FROM action_operation");
    try sqlite.exec(database, "CREATE TEMP TABLE old_stops AS SELECT * FROM action_stop");
    for (migrations[80 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_stop"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_stops EXCEPT SELECT source_action_id,target_action_id FROM action_stop)"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_stop SET source_action_id=NULL"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_stop SET source_command_key=(SELECT command_key FROM core_command LIMIT 1)"));
}

test "schema 82 backfills input sources and preserves admissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/sources.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 81) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "UPDATE message_admission SET sender_session_ref='brhkcj',sender_position=1 WHERE admission_id=1");
    try sqlite.exec(database, "UPDATE message_admission SET source_action_id=(SELECT min(action_id) FROM action_operation) WHERE admission_id=2");
    try sqlite.exec(database, "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admitted_at) VALUES(3,'rhvzwc','fixture-stop',1,1)");
    try sqlite.exec(database, "CREATE TEMP TABLE old_admissions AS SELECT * FROM message_admission");
    for (migrations[81 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_admissions EXCEPT SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_action_id FROM message_admission)"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM message_admission WHERE (admission_id=1 AND source_kind=2) OR (admission_id=2 AND source_kind=3) OR (admission_id=3 AND source_kind=1)"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE message_admission SET source_kind=1 WHERE admission_id=1"));
    for (comptime objects(.sqlite)) |object| {
        if (std.mem.eql(u8, object.name, "message_admission_session_id")) continue;
        if (std.mem.eql(u8, object.name, "message_admission") or std.mem.eql(u8, object.name, "message_admission_activity")) continue;
        if (!std.mem.startsWith(u8, object.name, "message_admission_")) continue;
        var found = false;
        for (migrations[81 - migration_baseline].sqlite) |statement| found = found or std.mem.eql(u8, object.sql, statement);
        try std.testing.expect(found);
    }
}

test "open admits a Store of either form and refuses a Store with another object" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/form.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        try openExisting(std.testing.io, database, root, null, null);
        try sqlite.exec(database, "CREATE TABLE stray(a INTEGER)");
        try std.testing.expectError(error.WrongStoreSchema, openExisting(std.testing.io, database, root, null, null));
    }
}

const strict_rebuilds: []const Object = blk: {
    @setEvalBranchQuota(objects_quota);
    var result: []const Object = &.{};
    for (migration_steps.steps, 0..) |step, index| {
        if (!step.sqlite_strict_only) continue;
        for (onEngine(&tables, .sqlite)) |table| {
            for (step.sqlite) |sql| {
                if (createsTable(sql, table.name)) break;
            } else continue;
            var rebuilt = table;
            rebuilt.columns = &.{};
            columns: for (table.columns) |column| {
                if (column.after_stamps) {
                    const add = "ALTER TABLE " ++ table.name ++ " ADD COLUMN " ++ column.name ++ " ";
                    for (migration_steps.steps[index + 1 ..]) |later| for (later.sqlite) |sql| {
                        if (std.mem.startsWith(u8, sql, add)) continue :columns;
                    };
                }
                rebuilt.columns = rebuilt.columns ++ .{column};
            }
            result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = createTable(rebuilt, .strict) }};
        }
    }
    break :blk result;
};

test "a step from format 106 on creates each catalog table exactly as a fresh Store does" {
    @setEvalBranchQuota(4 * objects_quota);
    const plain_mysql = comptime objectsAsCreated(.mysql, .plain);
    const plain_sqlite = comptime objectsAsCreated(.sqlite, .plain);
    const strict_sqlite = comptime objectsAsCreated(.sqlite, .strict);
    const steps = migrations[106 - migration_baseline ..];
    for (steps, 0..) |step, index| {
        for (step.mysql) |statement| for (plain_mysql) |object| {
            if (object.kind == .table and createsTable(statement, object.name) and !recreatedAfter(steps[index + 1 ..], .mysql, object.name)) {
                const kept = try withoutDroppedColumns(std.testing.allocator, statement, .mysql, object.name, steps[index + 1 ..]);
                defer std.testing.allocator.free(kept);
                const canonical = if (std.mem.indexOf(u8, statement, "\n created_at BIGINT,") != null and std.mem.indexOf(u8, statement, "\n updated_at BIGINT,") != null) full: {
                    for (comptime objectsIn(.mysql, .plain)) |full| if (std.mem.eql(u8, full.name, object.name)) break :full full.sql;
                    return error.MissingTable;
                } else object.sql;
                try std.testing.expectEqualStrings(canonical, kept);
            }
        };
        for (step.sqlite) |statement| for (plain_sqlite, strict_sqlite) |plain, strict| {
            if (plain.kind == .table and createsTable(statement, plain.name) and !recreatedAfter(steps[index + 1 ..], .sqlite, plain.name)) {
                const kept = try withoutDroppedColumns(std.testing.allocator, statement, .sqlite, plain.name, steps[index + 1 ..]);
                defer std.testing.allocator.free(kept);
                if (migration_steps.steps[step.from - migration_baseline].sqlite_strict_only) {
                    for (strict_rebuilds) |rebuilt| {
                        if (std.mem.eql(u8, rebuilt.name, strict.name)) {
                            try std.testing.expectEqualStrings(rebuilt.sql, kept);
                            break;
                        }
                    } else return error.MissingTable;
                } else try std.testing.expect(std.mem.eql(u8, plain.sql, kept) or std.mem.eql(u8, strict.sql, kept));
            }
        };
    }
}

fn createsTable(statement: []const u8, name: []const u8) bool {
    const prefix = "CREATE TABLE ";
    return std.mem.startsWith(u8, statement, prefix) and std.mem.startsWith(u8, statement[prefix.len..], name) and
        statement.len > prefix.len + name.len and statement[prefix.len + name.len] == '(';
}

fn withoutDroppedColumns(allocator: std.mem.Allocator, statement: []const u8, engine: Engine, table: []const u8, later: []const Migration) ![]u8 {
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(allocator);
    var lines = std.mem.splitScalar(u8, statement, '\n');
    var first = true;
    const inline_keys = engine == .mysql and later.len > 0 and later[0].from <= 184;
    while (lines.next()) |line| {
        if (inline_keys and std.mem.startsWith(u8, line, " KEY(")) continue;
        if (inline_keys and std.mem.startsWith(u8, line, ") ENGINE=") and std.mem.endsWith(u8, kept.items, ",")) _ = kept.pop();
        if (!droppedAfter(later, engine, table, line)) {
            if (!first) try kept.append(allocator, '\n');
            if (try modifiedAfter(allocator, later, engine, table, line)) |definition| {
                defer allocator.free(definition);
                try kept.append(allocator, ' ');
                try kept.appendSlice(allocator, definition);
                if (std.mem.endsWith(u8, line, ",")) try kept.append(allocator, ',');
            } else if (charsetAfter(later, engine, table, line)) |options| {
                try kept.appendSlice(allocator, mysql_table_suffix);
                try kept.appendSlice(allocator, options);
            } else try kept.appendSlice(allocator, line);
            first = false;
        }
    }
    return kept.toOwnedSlice(allocator);
}

fn modifiedAfter(allocator: std.mem.Allocator, later: []const Migration, engine: Engine, table: []const u8, line: []const u8) !?[]u8 {
    if (line.len == 0 or line[0] != ' ') return null;
    const column = std.mem.sliceTo(std.mem.trimStart(u8, line, " "), ' ');
    if (column.len == 0) return null;
    var definition: ?[]const u8 = null;
    for (later) |step| for (switch (engine) {
        .sqlite => step.sqlite,
        .mysql => step.mysql,
    }) |statement| {
        const prefix = "ALTER TABLE ";
        if (!std.mem.startsWith(u8, statement, prefix) or !std.mem.startsWith(u8, statement[prefix.len..], table) or
            statement.len <= prefix.len + table.len or statement[prefix.len + table.len] != ' ') continue;
        var clauses = std.mem.splitSequence(u8, statement[prefix.len + table.len ..], ",");
        while (clauses.next()) |clause| {
            const trimmed = std.mem.trim(u8, clause, " ");
            const rename = "RENAME COLUMN ";
            if (std.mem.startsWith(u8, trimmed, rename)) {
                var names = std.mem.splitSequence(u8, trimmed[rename.len..], " TO ");
                if (std.mem.eql(u8, names.first(), column)) {
                    const original = definition orelse std.mem.trim(u8, line, " ,");
                    return try std.mem.replaceOwned(u8, allocator, original, column, names.next() orelse return error.InvalidRename);
                }
            }
            if (!std.mem.startsWith(u8, trimmed, "MODIFY ")) continue;
            const modified = trimmed["MODIFY ".len..];
            if (std.mem.eql(u8, std.mem.sliceTo(modified, ' '), column)) definition = modified;
        }
    };
    return if (definition) |modified| try allocator.dupe(u8, modified) else null;
}

const mysql_table_suffix = ") ENGINE=InnoDB ";

fn charsetAfter(later: []const Migration, engine: Engine, table: []const u8, line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, mysql_table_suffix)) return null;
    var options: ?[]const u8 = null;
    for (later) |step| for (switch (engine) {
        .sqlite => step.sqlite,
        .mysql => step.mysql,
    }) |statement| {
        const prefix = "ALTER TABLE ";
        if (!std.mem.startsWith(u8, statement, prefix) or !std.mem.startsWith(u8, statement[prefix.len..], table) or
            statement.len <= prefix.len + table.len or statement[prefix.len + table.len] != ' ') continue;
        var clauses = std.mem.splitSequence(u8, statement[prefix.len + table.len ..], ",");
        while (clauses.next()) |clause| {
            const trimmed = std.mem.trim(u8, clause, " ");
            if (std.mem.startsWith(u8, trimmed, "DEFAULT CHARSET=")) options = trimmed;
        }
    };
    return options;
}

fn droppedAfter(later: []const Migration, engine: Engine, table: []const u8, line: []const u8) bool {
    if (line.len == 0 or line[0] != ' ') return false;
    const body = std.mem.trimStart(u8, line, " ");
    const unique = engine == .mysql and std.mem.startsWith(u8, body, "UNIQUE(");
    const key = std.mem.startsWith(u8, body, "KEY(");
    const column = if (unique)
        std.mem.sliceTo(std.mem.sliceTo(body["UNIQUE(".len..], ')'), ',')
    else if (key)
        std.mem.sliceTo(body["KEY(".len..], ')')
    else
        std.mem.sliceTo(body, ' ');
    const clause_prefix = if (unique) "RENAME INDEX " else if (key) "DROP INDEX " else "DROP COLUMN ";
    if (column.len == 0) return false;
    for (later) |step| for (switch (engine) {
        .sqlite => step.sqlite,
        .mysql => step.mysql,
    }) |statement| {
        const prefix = "ALTER TABLE ";
        if (!std.mem.startsWith(u8, statement, prefix) or !std.mem.startsWith(u8, statement[prefix.len..], table) or
            statement.len <= prefix.len + table.len or statement[prefix.len + table.len] != ' ') continue;
        var clauses = std.mem.splitSequence(u8, statement[prefix.len + table.len ..], ",");
        while (clauses.next()) |clause| {
            const trimmed = std.mem.trim(u8, clause, " ");
            if (!std.mem.startsWith(u8, trimmed, clause_prefix)) continue;
            if (std.mem.eql(u8, std.mem.sliceTo(trimmed[clause_prefix.len..], ' '), column)) return true;
        }
    };
    return false;
}

const Engine = enum { sqlite, mysql };

fn recreatedAfter(later: []const Migration, engine: Engine, name: []const u8) bool {
    for (later) |step| for (switch (engine) {
        .sqlite => step.sqlite,
        .mysql => step.mysql,
    }) |statement| {
        if (createsTable(statement, name)) return true;
    };
    return false;
}

fn objectsAsCreated(comptime dialect: rsql.Dialect, comptime form: Form) []const Object {
    comptime {
        @setEvalBranchQuota(objects_quota);
        var created = tables;
        for (&created) |*table| {
            var columns: []const Column = &.{};
            for (table.columns) |column| if (!column.stamp and !column.after_stamps) {
                columns = columns ++ .{column};
            };
            table.columns = columns;
            var created_keys: []const ForeignKey = &.{};
            for (table.foreign_keys) |key| if (overCreatedColumns(table.*, key.columns)) {
                created_keys = created_keys ++ .{key};
            };
            table.foreign_keys = created_keys;
        }
        var kept: []const Index = &.{};
        for (indexes) |index| if (overCreatedColumns(created[tablePosition(&created, index.table)], index.columns)) {
            kept = kept ++ .{index};
        };
        if (dialect == .mysql) return switch (mysqlObjects(&created, kept, form)) {
            .refused => |message| @compileError(message),
            .objects => |result| result,
        };
        var result: []const Object = &.{};
        for (onEngine(&created, .sqlite)) |table| result = result ++ .{Object{ .kind = .table, .name = table.name, .sql = createTable(table, form) }};
        return result;
    }
}

fn overCreatedColumns(comptime table: Table, comptime columns: []const []const u8) bool {
    comptime {
        for (columns) |column| {
            const name = indexColumn(column).name;
            for (table.columns) |held| {
                if (std.mem.eql(u8, held.name, name)) break;
            } else return false;
        }
        return true;
    }
}

const drop_later_indexes_for_testing = "DROP INDEX tool_record_id;DROP INDEX model_call_import_ordinal;ALTER TABLE model_call DROP COLUMN import_ordinal;";

pub const unstamp_for_testing = blk: {
    @setEvalBranchQuota(objects_quota);
    var sql: []const u8 = "";
    for (onEngine(&tables, .sqlite)) |table| for (table.columns) |column| if (column.stamp) {
        sql = sql ++ "ALTER TABLE " ++ table.name ++ " DROP COLUMN " ++ column.name ++ ";";
    };
    break :blk sql;
};

pub const unfold_lane_for_testing = blk: {
    var columns: []const u8 = "commit_seq";
    for (issued_identities) |issued| columns = columns ++ "," ++ issued.mark();
    var added: []const u8 = "";
    var it = std.mem.splitScalar(u8, columns, ',');
    while (it.next()) |column| added = added ++ "ALTER TABLE store ADD COLUMN " ++ column ++ " INTEGER NOT NULL DEFAULT 0;";
    break :blk added ++ "UPDATE store SET (" ++ columns ++ ")=(SELECT " ++ columns ++ " FROM store_lane WHERE lane=0);DROP TABLE store_lane;ALTER TABLE store RENAME COLUMN birth_id_mark TO created_seq_mark;";
};

pub const unfold_store_row_for_testing = blk: {
    var marks: []const u8 = "";
    var mark_columns: []const u8 = "";
    var mark_values: []const u8 = "";
    for (issued_identities) |issued| {
        const column = if (std.mem.eql(u8, issued.column, "inbox_id")) "forward_id" else if (std.mem.eql(u8, issued.column, "birth_id")) "created_seq" else issued.column;
        marks = marks ++ ",\n " ++ column ++ " INTEGER NOT NULL";
        mark_columns = mark_columns ++ "," ++ column;
        mark_values = mark_values ++ "," ++ column ++ "_mark";
    }
    break :blk "CREATE TABLE store_meta(meta_key TEXT PRIMARY KEY NOT NULL, meta_value TEXT NOT NULL) STRICT;" ++
        "INSERT INTO store_meta(meta_key,meta_value) SELECT 'format',CAST(format AS TEXT) FROM store UNION ALL SELECT 'store_id',store_id FROM store UNION ALL SELECT 'store_selector',store_selector FROM store;" ++
        "CREATE TABLE identity_mark(\n slot INTEGER PRIMARY KEY NOT NULL" ++ marks ++ "\n) STRICT;" ++
        "INSERT INTO identity_mark(slot" ++ mark_columns ++ ") SELECT 1" ++ mark_values ++ " FROM store;" ++
        "CREATE TABLE host_tool_set(slot INTEGER PRIMARY KEY NOT NULL, tool_set_id INTEGER NOT NULL) STRICT;" ++
        "INSERT INTO host_tool_set(slot,tool_set_id) SELECT 1,host_tool_set_id FROM store WHERE host_tool_set_id IS NOT NULL;" ++
        "CREATE TABLE model_catalog_source(slot INTEGER PRIMARY KEY NOT NULL, etag TEXT, generation INTEGER NOT NULL, fetched_at INTEGER NOT NULL) STRICT;" ++
        "INSERT INTO model_catalog_source(slot,etag,generation,fetched_at) SELECT 1,catalog_etag,catalog_generation,catalog_fetched_at FROM store WHERE catalog_generation IS NOT NULL;" ++
        "CREATE TABLE corpus_checkpoint(slot INTEGER PRIMARY KEY, generation TEXT NOT NULL, indexed INTEGER NOT NULL, initial INTEGER NOT NULL, field INTEGER NOT NULL, byte_offset INTEGER NOT NULL, chunk INTEGER NOT NULL, skipping INTEGER NOT NULL) STRICT;" ++
        "INSERT INTO corpus_checkpoint SELECT 1,corpus_generation,corpus_indexed,corpus_initial,corpus_field,corpus_byte_offset,corpus_chunk,corpus_skipping FROM store;" ++
        "DROP TABLE store;";
};

pub const unfold_command_for_testing =
    "CREATE TABLE core_command(command_key TEXT NOT NULL UNIQUE, kind INTEGER NOT NULL, target TEXT NOT NULL, input_digest BLOB NOT NULL, primary_content_id INTEGER, secondary_content_id INTEGER, accepted INTEGER NOT NULL, code TEXT NOT NULL, revision INTEGER NOT NULL, created INTEGER NOT NULL, command_seq INTEGER PRIMARY KEY NOT NULL, missing_settings INTEGER) STRICT;" ++
    "INSERT INTO core_command SELECT command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq,missing_settings FROM command;" ++
    "CREATE TABLE session_stop(command_key TEXT PRIMARY KEY NOT NULL, session_ref TEXT NOT NULL, selected_turn_id INTEGER, position INTEGER, admission_cutoff INTEGER NOT NULL, stopped_at INTEGER NOT NULL, parent_caused INTEGER NOT NULL, action_cutoff INTEGER NOT NULL) STRICT;" ++
    "INSERT INTO session_stop SELECT command_key,session_ref,selected_turn_id,stop_position,admission_cutoff,stopped_at,parent_caused,action_cutoff FROM command WHERE session_ref IS NOT NULL;" ++
    "CREATE TABLE action_control_command(command_key TEXT PRIMARY KEY NOT NULL, action_id TEXT NOT NULL, selected_action_id INTEGER, selection TEXT, selection_position INTEGER) STRICT;" ++
    "INSERT INTO action_control_command SELECT command_key,CAST(action_id AS TEXT),CASE WHEN selection IS NOT NULL THEN action_id END,selection,selection_position FROM command WHERE kind=8;" ++
    "CREATE TABLE action_stop_command(command_key TEXT PRIMARY KEY NOT NULL, action_id TEXT NOT NULL, resolution_position INTEGER) STRICT;" ++
    "INSERT INTO action_stop_command SELECT command_key,CAST(action_id AS TEXT),resolution_position FROM command WHERE kind=9;" ++
    "CREATE TABLE permission_decision_command(command_key TEXT PRIMARY KEY NOT NULL, action_id TEXT NOT NULL, decision TEXT NOT NULL) STRICT;" ++
    "INSERT INTO permission_decision_command SELECT command_key,CAST(action_id AS TEXT),decision FROM command WHERE kind=5;" ++
    "CREATE TABLE model_interruption_command(command_key TEXT PRIMARY KEY NOT NULL, session_ref TEXT NOT NULL, turn_id TEXT NOT NULL, operation_id TEXT NOT NULL) STRICT;" ++
    "INSERT INTO model_interruption_command SELECT command_key,target,CAST(turn_id AS TEXT),CAST(operation_id AS TEXT) FROM command WHERE kind=4;" ++
    "CREATE TABLE session_archive_command(command_key TEXT PRIMARY KEY NOT NULL, archived INTEGER NOT NULL) STRICT;" ++
    "INSERT INTO session_archive_command SELECT command_key,archived FROM command WHERE archived IS NOT NULL;" ++
    "CREATE TABLE session_pin_command(command_key TEXT PRIMARY KEY NOT NULL, pinned INTEGER NOT NULL) STRICT;" ++
    "INSERT INTO session_pin_command SELECT command_key,pinned FROM command WHERE pinned IS NOT NULL;" ++
    "ALTER TABLE action_stop ADD COLUMN source_command_key TEXT;" ++
    "DROP TABLE command;";

pub const unfold_admission_for_testing =
    "CREATE TABLE session_admission(admission_id INTEGER PRIMARY KEY NOT NULL, session_ref TEXT NOT NULL, command_key TEXT NOT NULL UNIQUE, turn_id INTEGER, admitted_at INTEGER NOT NULL, retry_turn_id INTEGER UNIQUE) STRICT;" ++
    "INSERT INTO session_admission SELECT admission_id,session_ref,command_key,turn_id,admitted_at,retry_turn_id FROM admission;" ++
    "CREATE TABLE message_admission(admission_id INTEGER PRIMARY KEY NOT NULL, session_ref TEXT NOT NULL, command_key TEXT NOT NULL UNIQUE, content_id INTEGER NOT NULL, admission_position INTEGER, turn_id INTEGER, admitted_at INTEGER NOT NULL, sender_session_ref TEXT, source_action_id INTEGER UNIQUE, source_kind INTEGER NOT NULL) STRICT;" ++
    "INSERT INTO message_admission SELECT admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,source_action_id,source_kind FROM admission WHERE source_kind IS NOT NULL;" ++
    "CREATE TABLE message_skill(admission_id INTEGER NOT NULL, position INTEGER NOT NULL, name TEXT NOT NULL, content_id INTEGER NOT NULL, PRIMARY KEY(admission_id,position)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO message_skill SELECT admission_id,position,name,content_id FROM context_capture WHERE kind='skill';" ++
    "CREATE TABLE agents_md_capture(session_ref TEXT NOT NULL, sequence INTEGER NOT NULL, directory TEXT NOT NULL, directory_digest BLOB NOT NULL, content_id INTEGER NOT NULL, recorded_at INTEGER NOT NULL, PRIMARY KEY(session_ref,sequence)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO agents_md_capture SELECT session_ref,sequence,directory,directory_digest,content_id,recorded_at FROM context_capture WHERE kind='agents_md';" ++
    "DROP TABLE context_capture;DROP TABLE admission;";

pub const unfold_session_for_testing: []const u8 = blk: {
    const settings = @import("../session_settings.zig");
    break :blk "CREATE TABLE session_pin(session_ref TEXT PRIMARY KEY NOT NULL, command_key TEXT UNIQUE) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO session_pin SELECT session_ref,pin_command_key FROM session WHERE pin_command_key IS NOT NULL;" ++
        "CREATE TABLE session_compaction_choice(session_ref TEXT PRIMARY KEY NOT NULL, default_derived INTEGER NOT NULL) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO session_compaction_choice SELECT session_ref,compaction_default_derived FROM session WHERE compaction_default_derived IS NOT NULL;" ++
        "CREATE TABLE history_import(import_id INTEGER PRIMARY KEY NOT NULL, session_ref TEXT NOT NULL UNIQUE, source_system TEXT NOT NULL, source_version TEXT NOT NULL, source_id TEXT NOT NULL, transcript_version INTEGER NOT NULL, next_ordinal INTEGER NOT NULL, lost_calls INTEGER NOT NULL, dropped_reasoning INTEGER NOT NULL, begun_at INTEGER NOT NULL, sealed_at INTEGER, UNIQUE(source_system,source_id)) STRICT;" ++
        "INSERT INTO history_import SELECT import_id,session_ref,import_source_system,import_source_version,import_source_id,import_transcript_version,import_next_ordinal,import_lost_calls,import_dropped_reasoning,import_begun_at,import_sealed_at FROM session WHERE import_id IS NOT NULL;" ++
        "CREATE TABLE history_import_turn(turn_id INTEGER PRIMARY KEY NOT NULL, import_id INTEGER NOT NULL) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO history_import_turn SELECT t.turn_id,s.import_id FROM turn t JOIN session s ON s.session_ref=t.session_ref WHERE t.imported=1;" ++
        "CREATE TABLE session_compaction_instructions(session_ref TEXT NOT NULL, revision INTEGER NOT NULL, content_id INTEGER, PRIMARY KEY(session_ref,revision)) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO session_compaction_instructions SELECT session_ref,revision,compaction_instructions_content_id FROM session_revision WHERE compaction_instructions_content_id IS NOT NULL;" ++
        "CREATE TABLE session_metadata(session_ref TEXT NOT NULL, revision INTEGER NOT NULL, content_id INTEGER, PRIMARY KEY(session_ref,revision)) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO session_metadata SELECT session_ref,revision,metadata_content_id FROM session_revision WHERE metadata_content_id IS NOT NULL;" ++
        "CREATE TABLE session_change(session_ref TEXT NOT NULL, position INTEGER NOT NULL, ordinal INTEGER NOT NULL, revision INTEGER NOT NULL, field TEXT NOT NULL, changed_at INTEGER NOT NULL, provider_text TEXT, refused_operation_id INTEGER, PRIMARY KEY(session_ref,position,ordinal), UNIQUE(session_ref,revision,field)) STRICT, WITHOUT ROWID;" ++
        "INSERT INTO session_change(session_ref,position,ordinal,revision,field,changed_at) WITH RECURSIVE " ++ settings.revision_fields_cte ++ " SELECT r.session_ref,r.change_position,row_number() OVER (PARTITION BY r.session_ref,r.revision ORDER BY f.bit)-1,r.revision," ++ settings.revisionFieldNameSql("f.bit") ++ ",r.changed_at FROM session_revision r JOIN revision_fields f ON (r.changed_fields/f.weight)%2=1;" ++
        "INSERT INTO session_change SELECT session_ref,refused_position,0,revision,'reasoning_effort_refused',refused_at,'',refused_operation_id FROM session_revision WHERE refused_operation_id IS NOT NULL;";
};

pub const unfold_link_for_testing: []const u8 =
    "ALTER TABLE store RENAME COLUMN inbox_id_mark TO link_id_mark;" ++
    "CREATE TABLE session_link AS SELECT inbox_id AS link_id,target_ref,source_ref AS child_ref," ++
    "CASE kind WHEN 'approval' THEN 1 ELSE 2 END AS kind,source_id,position,0 AS ordinal,1 AS delivered_at,1 AS message_delivered,0 AS suppress_message,NULL AS cause_position,NULL AS settled FROM session_inbox;" ++
    "DROP TABLE session_inbox;" ++
    "ALTER TABLE store RENAME COLUMN link_id_mark TO forward_id_mark;" ++
    "CREATE TABLE session_forward(forward_id INTEGER PRIMARY KEY NOT NULL, target_ref TEXT NOT NULL, child_ref TEXT NOT NULL, kind INTEGER NOT NULL, source_id INTEGER NOT NULL, position INTEGER, ordinal INTEGER NOT NULL, delivered_at INTEGER, message_delivered INTEGER, suppress_message INTEGER NOT NULL DEFAULT 0, UNIQUE(target_ref,kind,source_id)) STRICT;" ++
    "INSERT INTO session_forward SELECT link_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message FROM session_link WHERE kind<3;" ++
    "CREATE TABLE session_stop_owed(child_ref TEXT NOT NULL, cause_ref TEXT NOT NULL, cause_position INTEGER NOT NULL, settled INTEGER NOT NULL, PRIMARY KEY(child_ref,cause_ref,cause_position)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO session_stop_owed SELECT child_ref,target_ref,cause_position,settled FROM session_link WHERE kind=3;" ++
    "DROP TABLE session_link;";

pub const unfold_action_for_testing: []const u8 =
    "ALTER TABLE action_operation DROP COLUMN peer_outbox_id;" ++
    "CREATE TABLE app_call(action_id INTEGER PRIMARY KEY NOT NULL, wait_ms INTEGER NOT NULL, wait_until INTEGER, restarts_left INTEGER) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO app_call SELECT action_id,app_wait_ms,app_wait_until,app_restarts_left FROM action_operation WHERE app_wait_ms IS NOT NULL;" ++
    "CREATE TABLE action_task(action_id INTEGER PRIMARY KEY NOT NULL, server TEXT NOT NULL, task_id TEXT NOT NULL, ttl_ms INTEGER, poll_interval_ms INTEGER, handed_at INTEGER NOT NULL) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO action_task SELECT action_id,task_server,task_id,task_ttl_ms,task_poll_interval_ms,task_handed_at FROM action_operation WHERE task_handed_at IS NOT NULL;" ++
    "DROP INDEX action_operation_app_due;" ++
    "ALTER TABLE action_operation DROP COLUMN task_handed_at;ALTER TABLE action_operation DROP COLUMN task_poll_interval_ms;ALTER TABLE action_operation DROP COLUMN task_ttl_ms;" ++
    "ALTER TABLE action_operation DROP COLUMN task_id;ALTER TABLE action_operation DROP COLUMN task_server;ALTER TABLE action_operation DROP COLUMN app_restarts_left;" ++
    "ALTER TABLE action_operation DROP COLUMN app_wait_until;ALTER TABLE action_operation DROP COLUMN app_wait_ms;";

pub const unfold_output_items_for_testing: []const u8 =
    "DROP TABLE model_output_page;ALTER TABLE conversation_entry DROP COLUMN item_parts;ALTER TABLE conversation_entry DROP COLUMN item_part_bytes;" ++
    "DROP INDEX model_output_kind_history;DROP INDEX model_output_compaction_anchor;" ++
    "CREATE INDEX model_output_call_history ON model_output_item(session_ref,session_position) WHERE item_kind=3;" ++
    "CREATE INDEX model_output_hosted_history ON model_output_item(session_ref,session_position) WHERE item_kind=5;" ++
    "CREATE INDEX model_output_compaction_history ON model_output_item(session_ref,session_position) WHERE item_kind=4;" ++
    "CREATE INDEX model_output_compaction_anchor ON model_output_item(operation_id,item_ordinal) WHERE item_kind=4;";

pub const unfold_model_call_for_testing: []const u8 =
    "ALTER TABLE model_call RENAME TO model_operation;" ++
    "CREATE TABLE model_tool_call(operation_id INTEGER NOT NULL, session_ref TEXT NOT NULL, call_ordinal INTEGER NOT NULL, item_ordinal INTEGER NOT NULL, name_content_id INTEGER NOT NULL, call_id_content_id INTEGER NOT NULL, arguments_content_id INTEGER NOT NULL, label TEXT, subject TEXT, field_metadata BLOB NOT NULL, rejection_code TEXT, rejection_content_id INTEGER, acceptance_position INTEGER, action_kind INTEGER, PRIMARY KEY(operation_id,call_ordinal)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO model_tool_call SELECT operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,call_label,call_subject,field_metadata,rejection_code,rejection_content_id,acceptance_position,action_kind FROM model_output_item WHERE call_ordinal IS NOT NULL;" ++
    "CREATE TABLE hosted_target(operation_id INTEGER NOT NULL, item_ordinal INTEGER NOT NULL, target_ordinal INTEGER NOT NULL, content_id INTEGER NOT NULL, PRIMARY KEY(operation_id,item_ordinal,target_ordinal)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO hosted_target SELECT operation_id,item_ordinal,part_ordinal,extras_content_id FROM model_output_part WHERE part_array=3;" ++
    "DELETE FROM model_output_part WHERE part_array=3;" ++
    "CREATE TABLE session_skill_catalog(session_ref TEXT NOT NULL, position INTEGER NOT NULL, catalog_content_id INTEGER NOT NULL, PRIMARY KEY(session_ref,position)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO session_skill_catalog SELECT session_ref,session_position,catalog_content_id FROM conversation_entry WHERE catalog_content_id IS NOT NULL;" ++
    "CREATE TABLE session_change_report(session_ref TEXT NOT NULL, position INTEGER NOT NULL, ordinal INTEGER NOT NULL, report_code TEXT, report_message TEXT, report_code_cut INTEGER NOT NULL, report_message_cut INTEGER NOT NULL, PRIMARY KEY(session_ref,position,ordinal)) STRICT, WITHOUT ROWID;" ++
    "INSERT INTO session_change_report SELECT r.session_ref,r.refused_position,0,o.refusal_report_code,o.refusal_report_message,o.refusal_report_code_cut,o.refusal_report_message_cut FROM session_revision r JOIN model_operation o ON o.operation_id=r.refused_operation_id AND o.session_ref=r.session_ref;" ++
    "ALTER TABLE conversation_entry ADD COLUMN source_catalog_position INTEGER;" ++
    "UPDATE conversation_entry SET source_catalog_position=session_position WHERE catalog_content_id IS NOT NULL;";

const drop_later_tables_for_testing = "DROP TABLE provider_model_fact;DROP TABLE pending_child_result;DROP TABLE session_publication;DROP TABLE birth_reservation;DROP TABLE session_mail;DROP TABLE session_received;DROP TABLE session_child;" ++
    "DROP TABLE failure_fact;DROP TABLE session_metadata;DROP TABLE identity_mark;";

test "schema 107 migration preserves the SQLite Store's CHECK form" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/format.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        try sqlite.exec(database, drop_later_indexes_for_testing ++ unstamp_for_testing ++ "DROP TABLE session_model_choice;DROP TABLE session_state;ALTER TABLE session ADD COLUMN next_position INTEGER NOT NULL DEFAULT 1;ALTER TABLE session ADD COLUMN prefix_seal BLOB;ALTER TABLE tool_set DROP COLUMN detail;ALTER TABLE model_call DROP COLUMN starting_effort;ALTER TABLE turn ADD COLUMN continuation_operation_id INTEGER;" ++ unfold_lane_for_testing ++ unfold_link_for_testing ++ unfold_action_for_testing ++ unfold_model_call_for_testing ++ unfold_session_for_testing ++ unfold_admission_for_testing ++ unfold_command_for_testing ++ unfold_store_row_for_testing ++ drop_later_tables_for_testing ++ "DROP TABLE app_call;DROP TABLE history_import_turn;" ++ unfold_output_items_for_testing ++ "DROP TABLE session_compaction_instructions;DROP TABLE history_import;DROP TABLE action_task;DROP TABLE corpus_fts;DROP TABLE corpus_checkpoint;DROP TABLE corpus_publication;" ++
            "PRAGMA user_version=106;UPDATE store_meta SET meta_value='106' WHERE meta_key='format'");
        try openExisting(std.testing.io, database, root, null, null);
        try validateObjects(database, form, true);
        try std.testing.expectEqual(schema_version, try sqlite.pragmaInt(database, "PRAGMA user_version"));
    }
}

test "the imported owner step keeps every tool record and lets a strict SQLite Store hold an imported one" {
    inline for (.{ Form.strict, Form.plain }) |form| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [store_path.max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/format.sqlite3", .{root}, 0);
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
        const database = raw.?;
        try bootstrapIn(database, root, form);
        try sqlite.exec(database, "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(1,zeroblob(32),0,0,x'');" ++
            "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(7,'deploy','','app','','safe',2,60000,1,1);" ++
            drop_later_indexes_for_testing ++ unstamp_for_testing ++ "DROP TABLE session_model_choice;DROP TABLE session_state;ALTER TABLE session ADD COLUMN next_position INTEGER NOT NULL DEFAULT 1;ALTER TABLE session ADD COLUMN prefix_seal BLOB;ALTER TABLE tool_set DROP COLUMN detail;ALTER TABLE model_call DROP COLUMN starting_effort;ALTER TABLE turn ADD COLUMN continuation_operation_id INTEGER;" ++ unfold_lane_for_testing ++ unfold_link_for_testing ++ unfold_action_for_testing ++ unfold_model_call_for_testing ++ unfold_session_for_testing ++ unfold_admission_for_testing ++ unfold_command_for_testing ++ unfold_store_row_for_testing ++ unfold_output_items_for_testing ++
            "CREATE INDEX model_output_reasoning_history ON model_output_item(session_ref,session_position) WHERE item_kind=1;" ++ drop_later_tables_for_testing ++ "DROP TABLE history_import_turn;" ++
            "PRAGMA user_version=112;UPDATE store_meta SET meta_value='112' WHERE meta_key='format'");
        try openExisting(std.testing.io, database, root, null, null);
        try validateObjects(database, form, true);
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE tool_record_id=7 AND owner='app' AND replay='safe' AND restart_limit=2 AND wait_ms=60000"));
        try sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(8,'deploy','','imported','','',0,0,1,1)");
        const unknown_owner = sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(9,'deploy','','elsewhere','','',0,0,1,1)");
        if (form == .strict) try std.testing.expectError(error.SqliteExecFailed, unknown_owner) else try unknown_owner;
    }
}

test "the import-ordinal step adds one nullable column and leaves every saved model call's ordinal null" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    const step = migrations[124 - migration_baseline];
    try std.testing.expectEqual(@as(usize, 1), step.sqlite.len);
    try std.testing.expectEqual(@as(usize, 1), step.mysql.len);
    try std.testing.expectEqualStrings("ALTER TABLE model_call ADD COLUMN import_ordinal INTEGER", step.sqlite[0]);
    try std.testing.expectEqualStrings("ALTER TABLE model_call ADD COLUMN import_ordinal BIGINT AFTER updated_at", step.mysql[0]);
    for (migrations) |earlier| {
        if (earlier.from == step.from) break;
        try applySqliteStep(database, earlier);
    }
    const saved = try sqlite.pragmaInt(database, "SELECT count(*) FROM model_call");
    try std.testing.expect(saved > 0);
    try applySqliteStep(database, step);
    try std.testing.expectEqual(saved, try sqlite.pragmaInt(database, "SELECT count(*) FROM model_call WHERE import_ordinal IS NULL"));
    try sqlite.exec(database, "UPDATE model_call SET import_ordinal=0 WHERE operation_id=(SELECT min(operation_id) FROM model_call)");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_call WHERE import_ordinal=0"));
}

fn stepStartingWith(comptime first: []const u8) usize {
    for (migrations, 0..) |candidate, index| {
        if (candidate.sqlite.len != 0 and std.mem.startsWith(u8, candidate.sqlite[0], first)) return index;
    }
    @compileError("no migration step starts with " ++ first);
}

test "the session_state step gives every saved Session one row with its position, open Turn and open Actions" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    const at = comptime stepStartingWith("CREATE TABLE session_state(");
    const step = migrations[at];
    for (migrations[0..at]) |earlier| try applySqliteStep(database, earlier);
    const sessions = try sqlite.pragmaInt(database, "SELECT count(*) FROM session");
    try std.testing.expect(sessions > 0);
    try sqlite.exec(database, "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,resolved_at=NULL " ++
        "WHERE operation_id=(SELECT t.operation_id FROM turn t WHERE t.outcome_code IS NULL ORDER BY t.turn_id LIMIT 1)");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT changes()"));
    try applySqliteStep(database, step);
    try std.testing.expectEqual(sessions, try sqlite.pragmaInt(database, "SELECT count(*) FROM session_state x JOIN session s ON s.session_ref=x.session_ref " ++
        "WHERE x.state_version=1 AND x.next_position=s.next_position AND x.open_turn_id=COALESCE((SELECT t.turn_id FROM turn t WHERE t.session_ref=s.session_ref AND t.outcome_code IS NULL),0) " ++
        "AND x.open_call_id=COALESCE((SELECT m.operation_id FROM turn t JOIN model_call m ON m.operation_id=t.operation_id WHERE t.session_ref=s.session_ref AND t.outcome_code IS NULL AND m.resolution_code IS NULL),0) " ++
        "AND x.open_action_count=(SELECT count(*) FROM action_operation a WHERE a.session_ref=s.session_ref AND a.resolution_code IS NULL)"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_state WHERE open_call_id>0"));
}

test "the detail step keeps an idle head as an idle detail and leaves every other Session for the open-time check" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    const at = comptime stepStartingWith("ALTER TABLE session_state ADD COLUMN detail");
    for (migrations[0..at]) |earlier| try applySqliteStep(database, earlier);
    try sqlite.exec(database, "UPDATE session SET head=X'030000' WHERE session_ref='d8mv7p'");
    try sqlite.exec(database, "UPDATE session SET head=X'0301000000000000000000' WHERE session_ref='brhkcj'");
    try applySqliteStep(database, migrations[at]);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_state WHERE session_ref='d8mv7p' AND detail='{\"v\":1}'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM session_state WHERE detail IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('session') WHERE name='head'"));
}

test "the item-entry step gives every saved output item one history row with its item columns" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    const at = comptime stepStartingWith("ALTER TABLE conversation_entry RENAME TO conversation_entry_before_item_rows");
    const step = migrations[at];
    for (migrations[0..at]) |earlier| try applySqliteStep(database, earlier);
    const items = try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item");
    const published = try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry WHERE entry_kind=3");
    const entries = try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry");
    try std.testing.expect(items > published);
    try applySqliteStep(database, step);
    try std.testing.expectEqual(entries + items - published, try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry"));
    try std.testing.expectEqual(items, try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_item i JOIN conversation_entry e " ++
        "ON e.session_ref=i.session_ref AND e.session_position=i.session_position AND e.source_operation_id=i.operation_id AND e.source_item_ordinal=i.item_ordinal " ++
        "WHERE e.item_kind=i.item_kind AND e.item_phase=i.phase AND e.item_omits_reasoning_text=i.replay_omits_reasoning_text AND e.item_attempt_ordinal=i.attempt_ordinal " ++
        "AND e.item_extras_content_id=i.extras_content_id AND e.item_part_count=i.part_count AND e.call_name_content_id IS i.name_content_id " ++
        "AND e.call_id_content_id IS i.call_id_content_id AND e.call_arguments_content_id IS i.arguments_content_id " ++
        "AND (e.entry_kind=3 OR (e.entry_kind=6 AND e.entry_ordinal IS NULL AND e.content_id IS i.message_content_id))"));
    try std.testing.expectEqual(published, try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry WHERE entry_kind=3 AND entry_ordinal IS NOT NULL"));
}

test "schema 158 preserves finite Action deadlines and permits no deadline" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, "CREATE TABLE tool_set(id INTEGER CHECK(id>0))");
    for (migrations[133 - migration_baseline].sqlite) |statement| {
        if (std.mem.startsWith(u8, statement, "CREATE TABLE action_operation(") or std.mem.startsWith(u8, statement, "ALTER TABLE action_operation ADD COLUMN")) try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,decided_at,attempt_ordinal,attempt_at,attempt_timeout_ms) VALUES(1,1,0,'abc123',1,1,1,2,1,3,17)");
    try applySqliteStep(database, migrations[157 - migration_baseline]);
    try std.testing.expectEqual(@as(u32, 17), try sqlite.pragmaInt(database, "SELECT attempt_timeout_ms FROM action_operation WHERE action_id=1"));
    try sqlite.exec(database, "UPDATE action_operation SET attempt_timeout_ms=NULL");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_operation SET attempt_timeout_ms=0"));
}

test "schema 159 packs absolute part ordinals and retains orphan pages and hosted targets" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    const at = 158 - migration_baseline;
    for (migrations[0..at]) |step| try applySqliteStep(database, step);
    try sqlite.exec(database, "WITH RECURSIVE ord(n) AS (SELECT 31 UNION ALL SELECT n-1 FROM ord WHERE n>1) " ++
        "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,extras_content_id) SELECT 1,0,n,1,1,1,3 FROM ord;" ++
        "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_content_id,extras_content_id) VALUES" ++
        "(1,0,64,1,4,5,999),(1,0,63,2,3,999,2),(1,0,32,1,4,5,3),(2,0,0,3,0,NULL,2),(99,1,0,3,0,NULL,999),(99,1,64,1,4,5,3)");
    try applySqliteStep(database, migrations[at]);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=1 AND source_item_ordinal=0 " ++
        "AND json_array_length(item_parts)=32 AND json_extract(item_parts,'$[31][0]')=31 AND item_part_bytes=11+31+11+5+11"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=2 AND source_item_ordinal=0 AND item_parts='[[0,3,0,null,null,2]]' AND item_part_bytes=0"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=2 AND source_item_ordinal=1 AND item_parts IS NULL AND item_part_bytes=0"));
    try std.testing.expectEqual(@as(u32, 4), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_page"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_page WHERE operation_id=1 AND first_ordinal=32 AND item_parts='[[32,1,4,null,5,3],[63,2,3,null,999,2]]'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_page WHERE operation_id=1 AND first_ordinal=64 AND item_parts='[[64,1,4,null,5,999]]'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_page WHERE operation_id=99 AND item_ordinal=1 AND first_ordinal=0 AND item_parts='[[0,3,0,null,null,999]]'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM model_output_page WHERE operation_id=99 AND item_ordinal=1 AND first_ordinal=64 AND item_parts='[[64,1,4,null,5,3]]'"));
}

test "schema migrations rebuild canonical admission, conversation, Session, model call, Action and link tables" {
    const canonical = comptime objectsAsCreated(.sqlite, .strict);
    for (rebuilt_tables) |table| {
        const step = migration_steps.steps[table.step - migration_baseline];
        const expected = if (step.sqlite_strict_only) strict_rebuilds else canonical;
        const object = for (expected) |object| {
            if (std.mem.eql(u8, object.name, table.name)) break object;
        } else return error.MissingTable;
        var found = false;
        for (migrations[table.step - migration_baseline].sqlite) |statement| {
            const kept = try withoutDroppedColumns(std.testing.allocator, statement, .sqlite, table.name, migrations[table.step - migration_baseline + 1 ..]);
            defer std.testing.allocator.free(kept);
            found = found or std.mem.eql(u8, object.sql, kept);
        }
        if (!found) std.debug.print("the step from {d} does not create {s} as: {s}\n", .{ table.step, table.name, object.sql });
        try std.testing.expect(found);
    }
}

test "the admission fold keeps each input demand's id and gives a Message's skills capture sequences after its Session's AGENTS.md" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 118) break;
        try applySqliteStep(database, step);
    }
    try sqlite.exec(database, "INSERT INTO session_admission(admission_id,session_ref,command_key,turn_id,admitted_at,retry_turn_id) VALUES" ++
        "(3,'d8mv7p','fixture-stop',NULL,1793781730,1),(4,'rhvzwc','fixture-stop-config',NULL,1793781740,NULL)");
    try sqlite.exec(database, "INSERT INTO agents_md_capture(session_ref,sequence,directory,directory_digest,content_id,recorded_at) VALUES" ++
        "('d8mv7p',1,'/w',zeroblob(32),1,1793781700),('d8mv7p',2,'/w/a',randomblob(32),1,1793781710)");
    try sqlite.exec(database, "INSERT INTO message_skill(admission_id,position,name,content_id) VALUES(2,1,'alpha',1),(1,2,'beta',1),(1,1,'gamma',1),(9,1,'gone',1)");
    try sqlite.exec(database, "CREATE TEMP TABLE old_admissions AS SELECT a.admission_id,a.session_ref,a.command_key,a.turn_id,a.admitted_at,a.retry_turn_id,m.source_kind,m.content_id,m.admission_position,m.sender_session_ref,m.source_action_id " ++
        "FROM session_admission a LEFT JOIN message_admission m ON m.admission_id=a.admission_id WHERE a.admission_id<>4");
    try applySqliteStep(database, migrations[118 - migration_baseline]);
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM admission"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_admissions EXCEPT SELECT admission_id,session_ref,command_key,turn_id,admitted_at,retry_turn_id,source_kind,content_id,admission_position,sender_session_ref,source_action_id FROM admission)"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM admission WHERE admission_id=3 AND retry_turn_id=1 AND source_kind IS NULL AND content_id IS NULL"));
    const captures = try sqlite.prepare(database, "SELECT session_ref||':'||sequence||':'||kind||':'||coalesce(admission_id,'')||':'||coalesce(position,'')||':'||coalesce(name,directory)||':'||recorded_at FROM context_capture ORDER BY session_ref,sequence");
    defer _ = c.sqlite3_finalize(captures);
    const expected = [_][]const u8{
        "brhkcj:1:skill:2:1:alpha:1793781720",
        "d8mv7p:1:agents_md:::/w:1793781700",
        "d8mv7p:2:agents_md:::/w/a:1793781710",
        "d8mv7p:3:skill:1:1:gamma:1793781720",
        "d8mv7p:4:skill:1:2:beta:1793781720",
    };
    for (expected) |row| {
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(captures));
        try std.testing.expectEqualStrings(row, std.mem.span(c.sqlite3_column_text(captures, 0)));
    }
    try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(captures));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name IN ('session_admission','message_admission','message_skill','agents_md_capture')"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
}

test "schema 83 migration creates the SQLite action value table the admission fold later rebuilds" {
    try std.testing.expect(std.mem.startsWith(u8, migrations[82 - migration_baseline].sqlite[0], "CREATE TABLE action_value("));
    try std.testing.expect(retiredByFold(migrations[82 - migration_baseline].sqlite[0]));
}

test "schema 83 migration creates constrained action values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/values.sqlite3", .{root}, 0);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(path, &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |step| {
        if (step.from >= 82) break;
        for (step.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_entries AS SELECT * FROM conversation_entry");
    for (migrations[82 - migration_baseline].sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_entries EXCEPT SELECT session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at FROM conversation_entry)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM conversation_entry e JOIN message_admission m ON e.source_admission_id=m.admission_id WHERE e.source_kind<>m.source_kind OR e.source_kind IS NULL"));
    try sqlite.exec(database, "PRAGMA foreign_keys=ON;PRAGMA legacy_alter_table=OFF");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE conversation_entry SET source_kind=4 WHERE source_admission_id IS NOT NULL"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE conversation_entry SET source_kind=NULL WHERE source_admission_id IS NOT NULL"));
    try sqlite.exec(database, "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,published_at) SELECT min(action_id),1,'0123456789abcdef0123456789abcdef','test',1,1 FROM action_operation");
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM action_value"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_value SET ordinal=0"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE action_value SET handle='invalid'"));
}

test "schema 84 adds a canonical creator index without changing Sessions" {
    const step = migrations[83 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 83), step.from);
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const statements = if (dialect == .sqlite) step.sqlite else step.mysql;
        try std.testing.expectEqual(@as(usize, 1), statements.len);
        for (comptime objects(dialect)) |object| {
            if (!std.mem.eql(u8, object.name, "session_creator")) continue;
            try std.testing.expectEqualStrings(object.sql, statements[0]);
            break;
        } else return error.MissingCreatorIndex;
    }
    try std.testing.expect(comptime mysqlCanForceIndex("session_creator"));
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 83) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "CREATE TEMP TABLE old_sessions AS SELECT * FROM session");
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM old_sessions EXCEPT SELECT * FROM session)"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM (SELECT * FROM session EXCEPT SELECT * FROM old_sessions)"));
    const plan = try sqlite.prepare(database, "EXPLAIN QUERY PLAN SELECT session_ref FROM session INDEXED BY session_creator WHERE creator_ref=?1");
    defer _ = c.sqlite3_finalize(plan);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(plan));
    const detail = std.mem.span(c.sqlite3_column_text(plan, 3));
    try std.testing.expect(std.mem.indexOf(u8, detail, "SEARCH") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "session_creator") != null);
}

test "schema 87 adds the unaccepted action and unpositioned outcome partial indexes on SQLite and MySQL" {
    const step = migrations[86 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 86), step.from);
    try std.testing.expectEqual(@as(usize, 2), step.sqlite.len);
    try std.testing.expectEqualStrings("CREATE INDEX action_operation_unaccepted ON action_operation(session_ref) WHERE acceptance_position IS NULL", step.sqlite[0]);
    try std.testing.expectEqualStrings("CREATE INDEX turn_outcome_unpositioned ON turn(session_ref) WHERE outcome_position IS NULL", step.sqlite[1]);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 86) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='action_operation_unaccepted'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='action_operation_unaccepted' AND tbl_name='action_operation'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_schema WHERE name='turn_outcome_unpositioned' AND tbl_name='turn'"));
    const plan = try sqlite.prepare(database, "EXPLAIN QUERY PLAN SELECT session_ref FROM action_operation INDEXED BY action_operation_unaccepted WHERE acceptance_position IS NULL");
    defer _ = c.sqlite3_finalize(plan);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(plan));
    const detail = std.mem.span(c.sqlite3_column_text(plan, 3));
    try std.testing.expect(std.mem.indexOf(u8, detail, "action_operation_unaccepted") != null);
}

comptime {
    if (rsql.collecting()) {
        @setEvalBranchQuota(objects_quota);
        for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
            for (.{ Form.strict, Form.plain }) |form| {
                const all = objectsIn(dialect, form);
                var items: [all.len][]const u8 = undefined;
                for (all, &items) |object, *item| item.* = @tagName(object.kind) ++ "\x1e" ++ object.name ++ "\x1e" ++ object.sql;
                const prefix = @tagName(dialect) ++ (if (form == .strict) "" else "_plain");
                rsql.collectSchema(prefix ++ "_objects", joined(&items, "\x1d"));
                rsql.collectSchema(prefix ++ "_ddl", ddlIn(dialect, form));
            }
        }
        const migration = mysqlMigrations();
        var starts: [migration.starts.len][]const u8 = undefined;
        for (migration.starts, &starts) |offset, *start| start.* = std.fmt.comptimePrint("{d}", .{offset});
        rsql.collectSchema("mysql_migration", migration.script);
        rsql.collectSchema("mysql_migration_starts", joined(&starts, ","));
        rsql.collectSchema("digest", std.fmt.comptimePrint("{d}", .{digest()}));
    }
}

test "SH-119 schema 92 migration gives every saved tool record the zero app policy and checks app policy on SQLite" {
    const step = migrations[91 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 91), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 91) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    const before = try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='replay'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name IN ('replay','restart_limit','wait_ms')"));
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE replay='' AND restart_limit=0 AND wait_ms=0"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    const app_row = "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(";
    try sqlite.exec(database, app_row ++ "999,'ask','','app','','safe',3,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1000,'ask','','app','','safe',3,900001,1,1)");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1001,'ask','','app','','',3,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1002,'ask','','app','','safe',17,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1003,'ask','','app','','safe',3,999,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1004,'ask','','app','','safe',3,3600001,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1005,'ask','','app','','safe',3,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1006,'ask','','rui','','safe',0,0,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1007,'ask','','mcp','docs','',0,900000,1,1)"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, app_row ++ "1008,'ask','','app','','unsafe',3,900000,1,1)"));
    try sqlite.exec(database, app_row ++ "1009,'read','','rui','','',0,0,1,1)");
    try sqlite.exec(database, app_row ++ "1010,'ask','','app','','safe',0,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1011,'ask','','app','','safe',16,900000,1,1)");
    try sqlite.exec(database, app_row ++ "1012,'ask','','app','','safe',3,1000,1,1)");
    try sqlite.exec(database, app_row ++ "1013,'ask','','app','','safe',3,3600000,1,1)");
    try sqlite.exec(database, app_row ++ "1014,'ask','','app','','unsafe',0,900000,1,1)");
    try std.testing.expectEqual(@as(u32, 7), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE owner='app'"));
}

test "SH-142 schema 94 migration gives every Session no app declaration and its root lane, on SQLite" {
    const step = migrations[93 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 93), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 92) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    try sqlite.exec(database, "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,created_seq,workspace_digest,workspace_key,parent_ref) " ++
        "SELECT 'ch0001',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,10,workspace_digest,workspace_key,'d8mv7p' FROM session WHERE session_ref='d8mv7p'");
    try sqlite.exec(database, "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,created_seq,workspace_digest,workspace_key,parent_ref) " ++
        "SELECT 'gc0002',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,next_position,created_at,11,workspace_digest,workspace_key,'ch0001' FROM session WHERE session_ref='d8mv7p'");
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_tool_set_id IS NOT NULL"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_lane IS NULL"));
    try std.testing.expectEqual(@as(u32, 3), try sqlite.pragmaInt(database, "SELECT count(*) FROM session WHERE app_lane='d8mv7p'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_foreign_key_check"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='session_change' AND sql LIKE '%field=''app_tools''%'"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM sqlite_master WHERE type='index' AND name='session_change_refused_operation'"));
    try sqlite.exec(database, "UPDATE session SET app_tool_set_id=4 WHERE session_ref='d8mv7p'");
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE session SET app_tool_set_id=0 WHERE session_ref='d8mv7p'"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "UPDATE session SET app_lane='nope' WHERE session_ref='ch0001'"));
}

test "SH-142 schema 94 MySQL step adds each lane column where the bootstrap has it, with its CHECK and key" {
    const step = migrations[93 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 93), step.from);
    const canonical_session_mysql = comptime blk: {
        for (objects(.mysql)) |object| if (std.mem.eql(u8, object.name, "session")) break :blk object.sql;
        unreachable;
    };
    const archive_position = std.mem.indexOf(u8, canonical_session_mysql, "archive_seq BIGINT").?;
    const tool_set_position = std.mem.indexOf(u8, canonical_session_mysql, "app_tool_set_id BIGINT").?;
    const lane_position = std.mem.indexOf(u8, canonical_session_mysql, "app_lane VARBINARY(6)").?;
    try std.testing.expect(archive_position < tool_set_position and tool_set_position < lane_position);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "ADD COLUMN app_tool_set_id BIGINT AFTER archive_seq") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], "ADD COLUMN app_lane VARCHAR(6) AFTER app_tool_set_id") != null);
    const tool_set_check = "CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)";
    const lane_check = "CHECK(app_lane IS NULL OR OCTET_LENGTH(app_lane)=6)";
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, tool_set_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, canonical_session_mysql, lane_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], tool_set_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], lane_check) != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[0], "FOREIGN KEY(app_tool_set_id) REFERENCES tool_set(tool_set_id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[1], "FOREIGN KEY(app_lane) REFERENCES session(session_ref)") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[2], "ALTER TABLE session_revision ADD COLUMN app_tool_set_id BIGINT, ADD CHECK(app_tool_set_id IS NULL OR app_tool_set_id>0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[3], "WITH RECURSIVE lanes") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[4], "ALTER TABLE session_change DROP CHECK") != null);
    try std.testing.expect(std.mem.indexOf(u8, step.mysql[4], "field=''app_tools''") != null);
}

test "every MySQL migration statement closes its parentheses and quotes" {
    for (migrations) |step| {
        for (step.mysql) |statement| {
            const balanced = mysqlStatementBalanced(statement);
            if (!balanced) std.debug.print("unbalanced MySQL statement in format {d} migration: {s}\n", .{ step.from, statement });
            try std.testing.expect(balanced);
        }
    }
}

fn mysqlStatementBalanced(statement: []const u8) bool {
    var depth: i64 = 0;
    var index: usize = 0;
    while (index < statement.len) {
        const byte = statement[index];
        if (byte == '\'' or byte == '`') {
            index += 1;
            while (true) {
                if (index >= statement.len) return false;
                if (statement[index] == byte) {
                    if (index + 1 < statement.len and statement[index + 1] == byte) {
                        index += 2;
                        continue;
                    }
                    index += 1;
                    break;
                }
                index += 1;
            }
            continue;
        }
        if (byte == '(') depth += 1;
        if (byte == ')') {
            depth -= 1;
            if (depth < 0) return false;
        }
        index += 1;
    }
    return depth == 0;
}

test "schema 89 migration leaves each saved tool record's remote name empty, its offered name, on SQLite" {
    const step = migrations[89 - migration_baseline];
    try std.testing.expectEqual(@as(u32, 89), step.from);
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, @embedFile("migration_baseline.sqlite.sql"));
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF;PRAGMA legacy_alter_table=ON");
    try sqlite.exec(database, @embedFile("migration_baseline_rows.sql"));
    for (migrations) |migration| {
        if (migration.from >= 89) break;
        for (migration.sqlite) |statement| try sqlite.exec(database, statement);
    }
    const before = try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record");
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='remote_name'"));
    for (step.sqlite) |statement| try sqlite.exec(database, statement);
    try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record"));
    try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_table_info('tool_record') WHERE name='remote_name'"));
    try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_record WHERE remote_name<>''"));
    try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(database, "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,description_content_id,input_schema_content_id) SELECT 999999,'a__b','c d',owner,server,description_content_id,input_schema_content_id FROM tool_record LIMIT 1"));
}

test "catalog migration preserves tool sets and admits large catalogs in both SQLite forms" {
    const step = migrations[156 - migration_baseline];
    inline for (.{ Form.strict, Form.plain }) |form| {
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
        const database = raw.?;
        const old = if (form == .strict)
            "CREATE TABLE tool_set(tool_set_id INTEGER PRIMARY KEY NOT NULL CHECK(tool_set_id>0), digest BLOB NOT NULL UNIQUE CHECK(length(digest)=32), member_count INTEGER NOT NULL CHECK(member_count BETWEEN 0 AND 1024), created_at INTEGER, updated_at INTEGER, detail TEXT CHECK(detail IS NULL OR length(CAST(detail AS BLOB)) BETWEEN 2 AND 69697)) STRICT"
        else
            comptime std.fmt.comptimePrint("{s}", .{plainTable(plainObjects(.sqlite), "tool_set")});
        try sqlite.exec(database, old);
        try sqlite.exec(database, "CREATE INDEX tool_set_created_at ON tool_set(created_at);CREATE INDEX tool_set_updated_at ON tool_set(updated_at)");
        try sqlite.exec(database, "INSERT INTO tool_set VALUES(1,zeroblob(32),0,3,4,'{}')");
        const before = try sqlite.pragmaInt(database, "PRAGMA schema_version");
        try applySqliteStep(database, step);
        if (form == .plain) try std.testing.expectEqual(before, try sqlite.pragmaInt(database, "PRAGMA schema_version"));
        try std.testing.expectEqual(@as(u32, 2), try sqlite.pragmaInt(database, "SELECT count(*) FROM pragma_index_list('tool_set') WHERE name IN ('tool_set_created_at','tool_set_updated_at')"));
        try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(database, "SELECT count(*) FROM tool_set WHERE tool_set_id=1 AND digest=zeroblob(32) AND member_count=0 AND created_at=3 AND updated_at=4 AND detail='{}'"));
        try sqlite.exec(database, "UPDATE tool_set SET member_count=2048,detail=json_object('mcp',printf('%070000d',1))");
        try std.testing.expectEqual(@as(u32, 2048), try sqlite.pragmaInt(database, "SELECT member_count FROM tool_set WHERE length(detail)>69697"));
    }
}

test "SH-182 the plain form drops every CHECK and FOREIGN KEY and keeps each table, column, key and index on both engines" {
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const strict = comptime objectsIn(dialect, .strict);
        const plain = comptime objectsIn(dialect, .plain);
        for (plain) |object| {
            try std.testing.expect(object.kind != .foreign_key);
            for ([_][]const u8{ "CHECK", "FOREIGN KEY", "REFERENCES" }) |word| {
                if (std.mem.indexOf(u8, object.sql, word) != null) std.debug.print("{s} holds {s}\n", .{ object.name, word });
                try std.testing.expect(std.mem.indexOf(u8, object.sql, word) == null);
            }
        }
        var kept: usize = 0;
        for (strict) |object| {
            if (object.kind == .foreign_key) continue;
            if (object.kind == .table) for ([_][]const u8{ "PRIMARY KEY", "UNIQUE" }) |word| {
                try std.testing.expectEqual(std.mem.count(u8, object.sql, word), std.mem.count(u8, plain[kept].sql, word));
            };
            try std.testing.expectEqualStrings(object.name, plain[kept].name);
            try std.testing.expectEqual(object.kind, plain[kept].kind);
            if (object.kind == .index) try std.testing.expectEqualStrings(object.sql, plain[kept].sql);
            kept += 1;
        }
        try std.testing.expectEqual(plain.len, kept);
        inline for (comptime onEngine(&tables, dialect)) |table| {
            const sql = comptime plainTable(plain, table.name);
            inline for (table.columns) |column| {
                if (std.mem.indexOf(u8, sql, " " ++ column.name ++ " ") == null) std.debug.print("{s} lacks {s}\n", .{ table.name, column.name });
                try std.testing.expect(std.mem.indexOf(u8, sql, " " ++ column.name ++ " ") != null);
            }
        }
    }
}

fn plainTable(comptime objects_of: []const Object, comptime name: []const u8) []const u8 {
    @setEvalBranchQuota(1_000_000);
    for (objects_of) |object| if (object.kind == .table and std.mem.eql(u8, object.name, name)) return object.sql;
    @compileError("schema: no plain table " ++ name);
}

test "SH-182 a plain SQLite Store takes the rows its strict form refuses, and the strict form equals the stored DDL" {
    try std.testing.expectEqualStrings(ddl(.sqlite), ddlIn(.sqlite, .strict));
    const row = "INSERT INTO tool_set(tool_set_id,digest,member_count) VALUES(0,zeroblob(32),1000000)";
    inline for (.{ Form.strict, Form.plain }) |form| {
        var raw: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(raw);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
        try sqlite.exec(raw.?, ddlIn(.sqlite, form));
        if (form == .strict) {
            try std.testing.expectError(error.SqliteExecFailed, sqlite.exec(raw.?, row));
        } else {
            try sqlite.exec(raw.?, row);
            try std.testing.expectEqual(@as(u32, 1), try sqlite.pragmaInt(raw.?, "SELECT count(*) FROM tool_set WHERE tool_set_id=0"));
        }
    }
}

test "the format 101 MySQL step drops the constraints of every table the strict MySQL form constrains" {
    const constrained = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        var result: []const []const u8 = &.{};
        for (objects(.mysql)) |object| {
            const name = switch (object.kind) {
                .index => continue,
                .foreign_key => object.name[0..std.mem.indexOfScalar(u8, object.name, '(').?],
                .table => if (std.mem.indexOf(u8, object.sql, "CHECK(") != null or std.mem.indexOf(u8, object.sql, "FOREIGN KEY") != null) object.name else continue,
            };
            var later = false;
            for (migrations[101 - migration_baseline + 1 ..]) |step| for (step.mysql) |statement| {
                later = later or std.mem.startsWith(u8, statement, "CREATE TABLE " ++ name ++ "(");
            };
            if (later) continue;
            var seen = false;
            for (result) |known| seen = seen or std.mem.eql(u8, known, name);
            if (!seen) result = result ++ .{name};
        }
        break :blk result;
    };
    const named = comptime blk: {
        var result: []const []const u8 = &.{};
        for (migrations[101 - migration_baseline].mysql) |statement| {
            const marker = "TABLE_NAME='";
            const start = std.mem.indexOf(u8, statement, marker) orelse continue;
            const rest = statement[start + marker.len ..];
            const name = rest[0..std.mem.indexOfScalar(u8, rest, '\'').?];
            var current: []const u8 = name;
            var dropped = false;
            for (migrations[101 - migration_baseline + 1 ..]) |step| for (step.mysql) |later| {
                if (std.mem.startsWith(u8, later, "DROP TABLE ")) {
                    var dropped_tables = std.mem.tokenizeAny(u8, later["DROP TABLE ".len..], ", ;\n");
                    while (dropped_tables.next()) |table| dropped = dropped or std.mem.eql(u8, table, current);
                } else if (std.mem.startsWith(u8, later, "RENAME TABLE ")) {
                    var words = std.mem.tokenizeAny(u8, later["RENAME TABLE ".len..], " ;\n");
                    const from = words.next() orelse continue;
                    const keyword = words.next() orelse continue;
                    const to = words.next() orelse continue;
                    if (!std.mem.eql(u8, keyword, "TO") or !std.mem.eql(u8, from, current)) continue;
                    current = to;
                }
            };
            if (!dropped) result = result ++ .{current};
        }
        break :blk result;
    };
    try std.testing.expectEqual(constrained.len, named.len);
    for (constrained) |name| {
        var found: usize = 0;
        for (named) |other| if (std.mem.eql(u8, name, other)) {
            found += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), found);
    }
}

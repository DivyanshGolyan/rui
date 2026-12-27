const std = @import("std");
const schema = @import("schema.zig");
const rsql = @import("rsql.zig");
const engine = @import("engine.zig");
const column_rules = @import("column_rules.zig");
const char_set = @import("rules/char_set.zig");
const rules = @import("rules/rule.zig");
const evaluator = @import("rules/eval.zig");
const Value = column_rules.Value;
const accepts = column_rules.accepts;
const admit = engine.admit;
const sqlite = @import("sqlite.zig");
const mysql_testing = @import("mysql_testing.zig");
const store_check = @import("store_check.zig");
const c = sqlite.c;

fn ruleSql(comptime table: []const u8, comptime column: schema.Column) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        return schema.columnRuleSql(.sqlite, table, column);
    }
}

fn sqliteType(comptime column: schema.Column) []const u8 {
    return switch (column.type) {
        .int, .flag => "INTEGER",
        .text, .tag => "TEXT",
        .bytes => "BLOB",
    };
}

fn candidates(comptime column: schema.Column, out: *std.ArrayList(Value), arena: std.mem.Allocator) !void {
    try out.append(arena, .null);
    switch (column.type) {
        .int, .flag => {
            const edges = [_]i64{ -1, 0, 1, 2, 3, 4, 5, 6, 7, 63, 64, 1024, 4294967295, 4294967296, 1073737728, 1073737729 };
            for (edges) |edge| try out.append(arena, .{ .int = edge });
            if (column.range) |range| {
                try out.append(arena, .{ .int = range.min - 1 });
                try out.append(arena, .{ .int = range.min });
                try out.append(arena, .{ .int = range.min + 1 });
                if (range.max) |max| {
                    try out.append(arena, .{ .int = max - 1 });
                    try out.append(arena, .{ .int = max });
                    try out.append(arena, .{ .int = max + 1 });
                }
            }
        },
        .text, .bytes => {
            const bounds: schema.Octets = switch (column.type) {
                .text, .bytes => |octets| octets orelse .{ .max = 8 },
                else => unreachable,
            };
            const good = if (column.charset) |set| set[0] else 'a';
            const first = if (column.initial) |set| set[0] else good;
            const lengths = [_]u32{ 0, 1, bounds.min -| 1, bounds.min, bounds.min + 1, bounds.max -| 1, bounds.max, bounds.max + 1 };
            for (lengths) |length| {
                const bytes = try arena.alloc(u8, length);
                @memset(bytes, good);
                if (length > 0) bytes[0] = first;
                try out.append(arena, .{ .octets = bytes });
                if (length > 0 and (column.charset != null or column.initial != null)) {
                    var byte: u8 = 32;
                    while (byte < 127) : (byte += 1) {
                        if (byte == '\'') continue;
                        const lead = try arena.dupe(u8, bytes);
                        lead[0] = byte;
                        try out.append(arena, .{ .octets = lead });
                        const tail = try arena.dupe(u8, bytes);
                        tail[length - 1] = byte;
                        try out.append(arena, .{ .octets = tail });
                    }
                    const accent = try arena.dupe(u8, "\xc3\xa9");
                    try out.append(arena, .{ .octets = accent });
                } else if (length > 0) {
                    const multibyte = try arena.alloc(u8, length);
                    for (multibyte, 0..) |*byte, at| byte.* = if (at + 1 == length and length % 2 == 1) 'a' else if (at % 2 == 0) 0xc3 else 0xa9;
                    try out.append(arena, .{ .octets = multibyte });
                }
            }
        },
        .tag => |values| {
            for (values) |value| try out.append(arena, .{ .octets = value });
            try out.append(arena, .{ .octets = "" });
            try out.append(arena, .{ .octets = "unlisted" });
            for (values) |value| {
                try out.append(arena, .{ .octets = try std.ascii.allocUpperString(arena, value) });
                try out.append(arena, .{ .octets = try std.fmt.allocPrint(arena, "{s} ", .{value}) });
                if (value.len > 1) try out.append(arena, .{ .octets = value[0 .. value.len - 1] });
            }
        },
    }
}

test "SH-178 a column's own rules are held by the Host as SQLite's CHECK holds them" {
    var database: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &database));
    defer _ = c.sqlite3_close(database);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checked: usize = 0;
    inline for (schema.tables) |table| {
        if (comptime !table.engines.on(.sqlite)) continue;
        inline for (table.columns) |each| {
            if (comptime !each.engines.on(.sqlite)) continue;
            const column = comptime blk: {
                var own = each;
                own.check = null;
                break :blk own;
            };
            if (comptime ruleSql(table.name, column)) |rule| {
                const create = comptime "CREATE TABLE probe(" ++ column.name ++ " " ++ sqliteType(column) ++ (if (column.nullable) "" else " NOT NULL") ++ " CHECK(" ++ rule ++ ")) STRICT";
                try sqlite.exec(database.?, "DROP TABLE IF EXISTS probe");
                try sqlite.exec(database.?, create);
                var values: std.ArrayList(Value) = .empty;
                try candidates(column, &values, arena);
                for (values.items) |value| {
                    const statement = try sqlite.prepare(database.?, "INSERT INTO probe(" ++ column.name ++ ") VALUES(?1)");
                    defer _ = c.sqlite3_finalize(statement);
                    switch (value) {
                        .null => _ = c.sqlite3_bind_null(statement, 1),
                        .int => |number| try sqlite.bindI64(statement, 1, number),
                        .octets => |bytes| if (column.type == .bytes) try sqlite.bindBlob(statement, 1, bytes) else try sqlite.bindText(statement, 1, bytes),
                    }
                    const stored = c.sqlite3_step(statement) == c.SQLITE_DONE;
                    try std.testing.expectEqual(stored, accepts(column, value));
                    checked += 1;
                }
            }
        }
    }
    try std.testing.expect(checked > 1000);
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn mentions(comptime text: []const u8, comptime name: []const u8) bool {
    comptime {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, name)) |found| : (at = found + 1) {
            const end = found + name.len;
            if ((found == 0 or !wordByte(text[found - 1])) and (end == text.len or !wordByte(text[end]))) return true;
        }
        return false;
    }
}

fn readBy(comptime table: schema.Table, comptime text: []const u8) []const schema.Column {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const schema.Column = &.{};
        for (table.columns) |column| if (mentions(text, column.name)) {
            out = out ++ &[_]schema.Column{column};
        };
        return out;
    }
}

fn smallDomain(comptime column: schema.Column, comptime text: []const u8) []const evaluator.Value {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const evaluator.Value = &.{.null};
        switch (column.type) {
            .int, .flag => out = out ++ &[_]evaluator.Value{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } },
            .text, .tag, .bytes => {
                out = out ++ &[_]evaluator.Value{ .{ .text = "" }, .{ .text = "x" }, .{ .text = "a" }, .{ .text = "-" } };
                var open: ?usize = null;
                for (text, 0..) |byte, at| if (byte == '\'') {
                    if (open) |start| {
                        out = out ++ &[_]evaluator.Value{.{ .text = text[start + 1 .. at] }};
                        open = null;
                    } else open = at;
                };
            },
        }
        return out;
    }
}

fn bindValue(statement: *c.sqlite3_stmt, index: c_int, column: schema.Column, value: evaluator.Value) !void {
    switch (value) {
        .null => _ = c.sqlite3_bind_null(statement, index),
        .int => |number| try sqlite.bindI64(statement, index, number),
        .text => |bytes| if (column.type == .bytes) try sqlite.bindBlob(statement, index, bytes) else try sqlite.bindText(statement, index, bytes),
    }
}

fn stated(value: evaluator.Value) Value {
    return switch (value) {
        .null => .null,
        .int => |number| .{ .int = number },
        .text => |bytes| .{ .octets = bytes },
    };
}

fn admission(comptime rule: rules.Expr, comptime text: []const u8, comptime names: []const []const u8, row: []const evaluator.Value, answer: evaluator.Value) !void {
    const refused = answer == .int and answer.int == 0;
    const reversed = comptime blk: {
        var out: [names.len][]const u8 = undefined;
        for (0..names.len) |at| out[at] = names[names.len - 1 - at];
        break :blk out;
    };
    var values: [names.len]?Value = undefined;
    for (row, 0..) |value, at| values[names.len - 1 - at] = stated(value);
    const as_table = .{ .checks = &[_]rules.Expr{rule}, .columns = &[_]struct { check: ?rules.Expr }{} };
    const as_column = .{ .checks = &[_]rules.Expr{}, .columns = &[_]struct { check: ?rules.Expr }{.{ .check = rule }} };
    std.testing.expectEqual(!refused, column_rules.acceptsRow(as_table, &reversed, &values)) catch |failure| {
        std.debug.print("Host disagrees with SQLite on {s} over {any}\n", .{ text, row });
        return failure;
    };
    try std.testing.expectEqual(!refused, column_rules.acceptsRow(as_column, &reversed, &values));
    if (names.len == 0) return;
    var unstated = values;
    unstated[0] = null;
    try std.testing.expect(column_rules.acceptsRow(as_table, &reversed, &unstated));
    try std.testing.expect(column_rules.acceptsRow(as_table, reversed[1..], values[1..]));
}

fn agreeWithSqlite(database: *c.sqlite3, comptime table: schema.Table, comptime rule: rules.Expr, checked: *usize) !void {
    const text = comptime rules.render(rule);
    const read = comptime readBy(table, text);
    const create = comptime blk: {
        var out: []const u8 = "CREATE TABLE probe(";
        for (table.columns, 0..) |column, at| out = out ++ (if (at == 0) "" else ",") ++ column.name ++ " " ++ sqliteType(column);
        break :blk out ++ ")";
    };
    const insert = comptime blk: {
        if (read.len == 0) break :blk "INSERT INTO probe DEFAULT VALUES";
        var names: []const u8 = "";
        var marks: []const u8 = "";
        for (read, 0..) |column, at| {
            names = names ++ (if (at == 0) "" else ",") ++ column.name;
            marks = marks ++ (if (at == 0) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{at + 1});
        }
        break :blk "INSERT INTO probe(" ++ names ++ ") VALUES(" ++ marks ++ ")";
    };
    const select = comptime "SELECT " ++ rsql.render(.sqlite, "(" ++ text ++ ")") ++ " FROM probe";
    const names = comptime blk: {
        var out: [read.len][]const u8 = undefined;
        for (read, 0..) |column, at| out[at] = column.name;
        break :blk out;
    };
    const domains = comptime blk: {
        var out: [read.len][]const evaluator.Value = undefined;
        for (read, 0..) |column, at| out[at] = smallDomain(column, text);
        break :blk out;
    };
    try sqlite.exec(database, "DROP TABLE IF EXISTS probe");
    try sqlite.exec(database, create);
    var index: [read.len]usize = @splat(0);
    while (true) {
        var row: [read.len]evaluator.Value = undefined;
        inline for (domains, 0..) |domain, at| row[at] = domain[index[at]];
        try sqlite.exec(database, "DELETE FROM probe");
        {
            const statement = try sqlite.prepare(database, insert);
            defer _ = c.sqlite3_finalize(statement);
            inline for (read, 0..) |column, at| try bindValue(statement, @intCast(at + 1), column, row[at]);
            try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(statement));
        }
        const statement = try sqlite.prepare(database, select);
        defer _ = c.sqlite3_finalize(statement);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
        const expected: evaluator.Value = if (c.sqlite3_column_type(statement, 0) == c.SQLITE_NULL) .null else .{ .int = @intFromBool(c.sqlite3_column_int64(statement, 0) != 0) };
        const got = try evaluator.eval(&rule, evaluator.Scope.ofRow(.{}, "", &names, &row));
        const normal: evaluator.Value = if (got == .int) .{ .int = @intFromBool(got.int != 0) } else got;
        std.testing.expectEqualDeep(expected, normal) catch |failure| {
            std.debug.print("rule {s} disagrees with SQLite on row {any}\n", .{ text, row });
            return failure;
        };
        try admission(rule, text, &names, &row, normal);
        checked.* += 1;
        var at: usize = read.len;
        while (at > 0) {
            at -= 1;
            index[at] += 1;
            if (index[at] < domains[at].len) break;
            index[at] = 0;
        } else break;
    }
}

test "SH-180 every CHECK rule value answers over a row as SQLite does, and never errors" {
    var database: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &database));
    defer _ = c.sqlite3_close(database);
    var checked: usize = 0;
    var rules_seen: usize = 0;
    inline for (schema.tables) |table| {
        if (comptime !table.engines.on(.sqlite)) continue;
        inline for (table.columns) |column| if (comptime column.check) |rule| {
            try agreeWithSqlite(database.?, table, rule, &checked);
            rules_seen += 1;
        };
        inline for (table.checks) |rule| {
            try agreeWithSqlite(database.?, table, rule, &checked);
            rules_seen += 1;
        }
    }
    try std.testing.expect(rules_seen > 60);
    try std.testing.expect(checked > 1000);
}

test "SH-180 a call with the wrong shape is an error whatever the row holds" {
    const n: evaluator.Value = .null;
    const bad_arity = comptime rules.Expr{ .call = .{ .name = .initial, .args = &.{rules.of("s", .{})} } };
    try std.testing.expectError(error.BadCall, evaluator.eval(&bad_arity, evaluator.Scope.ofRow(.{}, "", &.{"s"}, &.{n})));
    const not_a_set = comptime rules.of("@charset(s,s)", .{});
    try std.testing.expectError(error.BadCall, evaluator.eval(&not_a_set, evaluator.Scope.ofRow(.{}, "", &.{"s"}, &.{n})));
    const length_of_int = comptime rules.of("length(s)", .{});
    try std.testing.expectError(error.BadCall, evaluator.eval(&length_of_int, evaluator.Scope.ofRow(.{}, "", &.{"s"}, &.{.{ .int = 1 }})));
}

test "SH-179 an inserted row a cross-column rule of its table refuses fails before anything is sent, and a rule over a column the statement does not bind is left to the engine" {
    const Part = struct { content: u64, ordinal: u64, part: u64 };
    const Insert = rsql.Write(.{
        .sql = "INSERT INTO content_part(content_id,ordinal,part_content_id) VALUES(?1,?2,?3)",
        .Args = Part,
        .expect = .{ .at_most = 1 },
    });
    var part: Part = .{ .content = 1, .ordinal = 0, .part = 2 };
    try admit(Insert, &part);
    part.part = 1;
    try std.testing.expectError(error.ColumnRuleRefused, admit(Insert, &part));
    const Partial = rsql.Write(.{
        .sql = "INSERT INTO content_part(content_id,ordinal,part_content_id) VALUES(?1,?2,7)",
        .Args = struct { content: u64, ordinal: u64 },
        .expect = .{ .at_most = 1 },
    });
    var partial: Partial.Args = .{ .content = 7, .ordinal = 0 };
    try admit(Partial, &partial);
}

const key_fits: [128]u8 = @splat('k');
const key_long: [129]u8 = @splat('k');

test "SH-179 a statement binding a value to a column the column refuses fails before anything is sent" {
    const Command = struct { key: []const u8, kind: u64, target: []const u8 };
    const W = rsql.Write(.{
        .sql = "INSERT INTO command(command_key,kind,target) VALUES(?1,?2,?3)",
        .Args = Command,
        .expect = .{ .at_most = 1 },
    });
    try std.testing.expectEqual(@as(usize, 3), W.bound_columns.len);
    const head: rsql.SessionHead = undefined;
    var command: Command = .{ .key = &key_fits, .kind = 1, .target = "t" };
    try admit(W, &command);
    command.key = &key_long;
    try std.testing.expectError(error.ColumnRuleRefused, admit(W, &command));
    command.key = "k";
    for (0..256) |code| {
        command.kind = code;
        if (@import("command_replay.zig").kindOf(@intCast(code)) != null) {
            try admit(W, &command);
        } else {
            try std.testing.expectError(error.ColumnRuleRefused, admit(W, &command));
        }
    }
    const UpdateArgs = struct { label: ?[]const u8, session: rsql.SessionHead };
    const Update = rsql.Write(.{
        .sql = "UPDATE session SET label=?1 WHERE session_ref=@session(?2)",
        .Args = UpdateArgs,
        .expect = .{ .at_most = 1 },
    });
    var update: UpdateArgs = .{ .label = null, .session = head };
    try admit(Update, &update);
    update.label = "x";
    try admit(Update, &update);
    update.label = "";
    try std.testing.expectError(error.ColumnRuleRefused, admit(Update, &update));

    const Owe = rsql.Write(.{
        .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position) SELECT 1,child.session_ref,?1,'ending',1,?2 FROM session child " ++
            "WHERE child.parent_ref=?1 AND NOT EXISTS(SELECT 1 FROM session_inbox owed WHERE owed.kind='ending' AND owed.target_ref=child.session_ref)",
        .Args = struct { parent: []const u8, position: u64 },
        .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
    });
    try std.testing.expectEqual(@as(usize, 2), Owe.bound_columns.len);
    var owed: Owe.Args = .{ .parent = "abcdef", .position = 1 };
    try admit(Owe, &owed);
    owed.position = 0;
    try std.testing.expectError(error.ColumnRuleRefused, admit(Owe, &owed));
}

fn mysqlRuleSql(comptime table: []const u8, comptime column: schema.Column) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        return schema.columnRuleSql(.mysql, table, column);
    }
}

fn mysqlType(comptime column: schema.Column) []const u8 {
    return switch (column.type) {
        .int, .flag => "BIGINT",
        .text, .tag => "LONGTEXT COLLATE utf8mb4_0900_bin",
        .bytes => "LONGBLOB",
    };
}

fn mysqlLiteral(arena: std.mem.Allocator, comptime column: schema.Column, value: Value) ![]const u8 {
    return switch (value) {
        .null => "NULL",
        .int => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        .octets => |bytes| blk: {
            if (column.type == .bytes) break :blk try std.fmt.allocPrint(arena, "X'{x}'", .{bytes});
            break :blk try std.fmt.allocPrint(arena, "'{s}'", .{bytes});
        },
    };
}

test "SH-178 a column's own rules are held by the Host as MySQL's CHECK holds them" {
    if (!try mysql_testing.available()) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checked: usize = 0;
    inline for (schema.tables) |table| {
        if (comptime !table.engines.on(.mysql)) continue;
        inline for (table.columns) |each| {
            if (comptime !each.engines.on(.mysql)) continue;
            const column = comptime blk: {
                var own = each;
                own.check = null;
                break :blk own;
            };
            if (comptime mysqlRuleSql(table.name, column)) |rule| {
                const create = comptime "CREATE TABLE rui_column_probe(" ++ column.name ++ " " ++ mysqlType(column) ++ (if (column.nullable) "" else " NOT NULL") ++ ", CHECK(" ++ rule ++ "))";
                try std.testing.expect(try mysql_testing.takes("DROP TABLE IF EXISTS rui_column_probe"));
                try std.testing.expect(try mysql_testing.takes(create));
                var values: std.ArrayList(Value) = .empty;
                try candidates(column, &values, arena);
                for (values.items) |value| {
                    const insert = try std.fmt.allocPrint(arena, "INSERT INTO rui_column_probe(" ++ column.name ++ ") VALUES({s})", .{try mysqlLiteral(arena, column, value)});
                    const stored = try mysql_testing.takes(insert);
                    try std.testing.expectEqual(stored, accepts(column, value));
                    checked += 1;
                }
            }
        }
    }
    _ = try mysql_testing.takes("DROP TABLE IF EXISTS rui_column_probe");
    try std.testing.expect(checked > 1000);
}

test "SH-178 a set of ranges and literals holds the bytes it names, and its neighbours are outside it" {
    try std.testing.expect(char_set.inSet("a-z0-9_-", 'a') and char_set.inSet("a-z0-9_-", 'z') and char_set.inSet("a-z0-9_-", '0') and char_set.inSet("a-z0-9_-", '9'));
    try std.testing.expect(char_set.inSet("a-z0-9_-", '_') and char_set.inSet("a-z0-9_-", '-'));
    for ("`{A/:@[ ") |outside| try std.testing.expect(!char_set.inSet("a-z0-9_-", outside));
}

test "SH-178 a byte set holds its ranges and literals, a leading or trailing dash, and nothing for an empty set or subject" {
    try std.testing.expect(char_set.inSet("-a-c", '-'));
    try std.testing.expect(char_set.inSet("-a-c", 'b'));
    try std.testing.expect(!char_set.inSet("-a-c", 'd'));
    try std.testing.expect(char_set.inSet("a-c-", '-'));
    try std.testing.expect(char_set.inSet("0-9", '0') and char_set.inSet("0-9", '9') and !char_set.inSet("0-9", ':'));
    try std.testing.expect(!char_set.inSet("", 'a'));
}

const broken_part = "INSERT INTO content_part(content_id,ordinal,part_content_id) VALUES(5,-1,5)";

fn violatorsOf(name: []const u8, broken: bool) u32 {
    if (!broken) return 0;
    const hit = [_][]const u8{ "content_part.ordinal", "content_part#0", "content_part(content_id)->content", "content_part(part_content_id)->content" };
    for (hit) |each| if (std.mem.eql(u8, name, each)) return 1;
    return 0;
}

test "SH-184 store check counts the rows that break a column rule, a cross-column rule and a reference in a plain SQLite Store" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    try sqlite.exec(database, schema.ddlIn(.sqlite, .plain));
    const all = comptime store_check.checks(.sqlite);
    var seen: [3]bool = @splat(false);
    for (all) |check| {
        try std.testing.expectEqual(@as(u32, 0), try sqlite.pragmaInt(database, check.sql));
        seen[@backingInt(check.kind)] = true;
    }
    try std.testing.expectEqual([_]bool{ true, true, true }, seen);
    try sqlite.exec(database, broken_part);
    for (all) |check| try std.testing.expectEqual(violatorsOf(check.name, true), try sqlite.pragmaInt(database, check.sql));
}

test "SH-184 store check's statements run on MySQL and count the rows that break each kind of rule" {
    if (!try mysql_testing.available()) return;
    try std.testing.expect(try mysql_testing.takes("DROP DATABASE IF EXISTS rui_store_check_probe"));
    try std.testing.expect(try mysql_testing.takes("CREATE DATABASE rui_store_check_probe DEFAULT CHARSET utf8mb4 COLLATE utf8mb4_0900_bin"));
    defer _ = mysql_testing.takes("DROP DATABASE IF EXISTS rui_store_check_probe") catch false;
    try std.testing.expect(try mysql_testing.takes("USE rui_store_check_probe"));
    inline for (comptime schema.plainObjects(.mysql)) |object| try std.testing.expect(try mysql_testing.takes(object.sql));
    const all = comptime store_check.checks(.mysql);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |broken| {
        if (broken) try std.testing.expect(try mysql_testing.takes(broken_part));
        for (all) |check| {
            const asks = try std.fmt.allocPrint(arena, "SELECT IF(({s})={d},1,(SELECT 1 UNION SELECT 2))", .{ check.sql, violatorsOf(check.name, broken) });
            if (!try mysql_testing.takes(asks)) {
                std.debug.print("store check {s} did not count {d}\n", .{ check.name, violatorsOf(check.name, broken) });
                return error.WrongViolatorCount;
            }
        }
    }
    try std.testing.expect(try mysql_testing.takes("DELETE FROM content_part"));
    try std.testing.expect(try mysql_testing.takes("INSERT INTO content(content_id,digest,byte_length,private,head) VALUES(1,REPEAT('a',32),0,0,NULL),(2,REPEAT('b',32),3,0,'abc'),(3,REPEAT('c',32),131073,0,REPEAT('d',131072))"));
    try std.testing.expect(try mysql_testing.takes("INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(3,1,'d')"));
    for ([_]struct { []const u8, []const u8 }{
        .{ "UPDATE content SET head='ab' WHERE content_id=2", "content.head_length" },
        .{ "UPDATE content SET head=NULL WHERE content_id=2", "content.head_length" },
        .{ "DELETE FROM content_chunk", "content.chunk_count" },
        .{ "UPDATE content_chunk SET bytes='dd'", "content_chunk.length" },
        .{ "UPDATE content_chunk SET chunk_index=0", "content_chunk.length" },
        .{ "UPDATE content_chunk SET chunk_index=2", "content_chunk.length" },
        .{ "UPDATE content_chunk SET chunk_index=9223372036854775807", "content_chunk.length" },
        .{ "UPDATE content SET byte_length=9223372036854775807 WHERE content_id=3", "content.chunk_count" },
        .{ "UPDATE content SET byte_length=-9223372036854775808 WHERE content_id=3", "content_chunk.length" },
    }) |case| {
        const sql = for (all) |check| {
            if (std.mem.eql(u8, check.name, case[1])) break check.sql;
        } else return error.MissingCheck;
        for ([_]u8{ 0, 1 }) |count| {
            errdefer std.debug.print("{s}: {s} did not count {d}\n", .{ case[0], case[1], count });
            if (count == 1) try std.testing.expect(try mysql_testing.takes(case[0]));
            try std.testing.expect(try mysql_testing.takes(try std.fmt.allocPrint(arena, "SELECT IF(({s})={d},1,(SELECT 1 UNION SELECT 2))", .{ sql, count })));
            if (count == 0) try std.testing.expect(try mysql_testing.takes("BEGIN"));
        }
        for (all) |check| if (std.mem.startsWith(u8, check.name, "content")) {
            errdefer std.debug.print("{s} fails after {s}\n", .{ check.name, case[0] });
            try std.testing.expect(try mysql_testing.takes(check.sql));
        };
        try std.testing.expect(try mysql_testing.takes("ROLLBACK"));
    }
}

const Cell = evaluator.Value;

fn normalCell(column: schema.Column) Cell {
    return switch (column.type) {
        .int, .flag => .{ .int = 7 },
        .text, .tag => .{ .text = "k" },
        .bytes => .{ .text = "\x07" },
    };
}

fn otherCell(column: schema.Column) Cell {
    return switch (column.type) {
        .int, .flag => .{ .int = 8 },
        .text, .tag => .{ .text = "zz" },
        .bytes => .{ .text = "\x08" },
    };
}

fn cellSql(arena: std.mem.Allocator, column: schema.Column, cell: Cell) ![]const u8 {
    switch (cell) {
        .null => return "NULL",
        .int => |number| return std.fmt.allocPrint(arena, "{d}", .{number}),
        .text => |bytes| {
            const hex = try std.fmt.allocPrint(arena, "{x}", .{bytes});
            if (column.type == .bytes) return std.fmt.allocPrint(arena, "x'{s}'", .{hex});
            return std.fmt.allocPrint(arena, "CAST(x'{s}' AS TEXT)", .{hex});
        },
    }
}

const Override = struct { column: []const u8, cell: Cell };

fn insertCells(database: *c.sqlite3, arena: std.mem.Allocator, table: schema.Table, overrides: []const Override) !void {
    var names: std.ArrayList(u8) = .empty;
    var values: std.ArrayList(u8) = .empty;
    for (table.columns) |column| {
        if (!column.engines.on(.sqlite)) continue;
        var cell = normalCell(column);
        for (overrides) |each| if (std.mem.eql(u8, each.column, column.name)) {
            cell = each.cell;
        };
        if (names.items.len > 0) {
            try names.append(arena, ',');
            try values.append(arena, ',');
        }
        try names.appendSlice(arena, column.name);
        try values.appendSlice(arena, try cellSql(arena, column, cell));
    }
    const sql = try std.fmt.allocPrintSentinel(arena, "INSERT INTO {s}({s}) VALUES({s})", .{ table.name, names.items, values.items }, 0);
    try sqlite.exec(database, sql);
}

fn clearTable(database: *c.sqlite3, arena: std.mem.Allocator, name: []const u8) !void {
    try sqlite.exec(database, try std.fmt.allocPrintSentinel(arena, "DELETE FROM {s}", .{name}, 0));
}

fn countOf(database: *c.sqlite3, all: []const store_check.Check, name: []const u8) !u32 {
    for (all) |check| if (std.mem.eql(u8, check.name, name)) return sqlite.pragmaInt(database, check.sql);
    std.debug.print("store check has no statement named {s}\n", .{name});
    return error.MissingCheck;
}

fn plainDatabase(raw: *?*c.sqlite3) !*c.sqlite3 {
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", raw));
    try sqlite.exec(raw.*.?, schema.ddlIn(.sqlite, .plain));
    return raw.*.?;
}

fn columnNamed(table: schema.Table, name: []const u8) schema.Column {
    for (table.columns) |column| if (std.mem.eql(u8, column.name, name)) return column;
    unreachable;
}

fn tableNamed(name: []const u8) schema.Table {
    for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) return table;
    unreachable;
}

fn referenceName(arena: std.mem.Allocator, table: schema.Table, key: schema.ForeignKey) ![]const u8 {
    const joined = try std.mem.join(arena, ",", key.columns);
    return std.fmt.allocPrint(arena, "{s}({s})->{s}", .{ table.name, joined, key.references });
}

test "Store check counts missing Message payloads, payloads on retries, and retries of another Session or a live Turn" {
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    const db = try plainDatabase(&raw);
    const all = comptime store_check.checks(.sqlite);
    try sqlite.exec(db, "INSERT INTO admission(admission_id,session_ref,command_key,admitted_at,retry_turn_id) VALUES(1,'aaaaaa','message',1,NULL),(2,'aaaaaa','retry',2,1)");
    try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, "admission#0"));
    try sqlite.exec(db, "UPDATE admission SET source_kind=1 WHERE admission_id=1");
    try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, "admission#0"));
    try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, "admission#1"));
    try sqlite.exec(db, "UPDATE admission SET content_id=1 WHERE admission_id=1");
    try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, "admission#1"));
    try sqlite.exec(db, "UPDATE admission SET source_kind=1,content_id=1 WHERE admission_id=2");
    try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, "admission#0"));
    try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, "admission#1"));
    try sqlite.exec(db, "UPDATE admission SET source_kind=NULL,content_id=NULL WHERE admission_id=2");
    try sqlite.exec(db, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id) VALUES(1,'aaaaaa',1,1,1)");
    try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, "admission.failed_turn"));
    try sqlite.exec(db, "UPDATE turn SET outcome_code='provider_failure'");
    try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, "admission.failed_turn"));
    try sqlite.exec(db, "UPDATE turn SET session_ref='bbbbbb'");
    try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, "admission.failed_turn"));
}

fn insertRow(database: *c.sqlite3, arena: std.mem.Allocator, name: []const u8, cells: []const Override) !void {
    const table = tableNamed(name);
    var every: std.ArrayList(Override) = .empty;
    for (table.columns) |column| {
        if (column.engines.on(.sqlite) and column.nullable) try every.append(arena, .{ .column = column.name, .cell = .null });
    }
    for (cells) |cell| {
        for (every.items) |*each| {
            if (std.mem.eql(u8, each.column, cell.column)) each.cell = cell.cell;
        }
        if (!columnNamed(table, cell.column).nullable) try every.append(arena, cell);
    }
    try insertCells(database, arena, table, every.items);
}

fn int(comptime column: []const u8, number: i64) Override {
    return .{ .column = column, .cell = .{ .int = number } };
}

test "Store check counts each kind of damage to the facts a chat opens and continues from" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    const db = try plainDatabase(&raw);
    const all = comptime store_check.checks(.sqlite);
    const chat: Override = .{ .column = "session_ref", .cell = .{ .text = "aaaaaa" } };
    try insertRow(db, arena, "store", &.{int("slot", 1)});
    try insertRow(db, arena, "session", &.{ chat, int("revision", 1) });
    try insertRow(db, arena, "session_revision", &.{ chat, int("revision", 1) });
    try insertRow(db, arena, "session_state", &.{ chat, int("open_turn_id", 1), int("open_operation_id", 10), int("next_position", 3) });
    try insertRow(db, arena, "turn", &.{ chat, int("turn_id", 1), int("operation_id", 10), int("first_admission_id", 1) });
    try insertRow(db, arena, "turn", &.{ chat, int("turn_id", 2), int("operation_id", 11), int("first_admission_id", 1), int("outcome_at", 5) });
    try insertRow(db, arena, "model_call", &.{ chat, int("operation_id", 10), int("turn_id", 1) });
    try insertRow(db, arena, "model_call", &.{ chat, int("operation_id", 11), int("turn_id", 2), .{ .column = "resolution_code", .cell = .{ .text = "completed" } } });
    try insertRow(db, arena, "admission", &.{ chat, int("admission_id", 1), int("turn_id", 1), int("source_kind", 1), int("content_id", 1) });
    try insertRow(db, arena, "conversation_entry", &.{ chat, int("session_position", 1), int("entry_kind", 1), int("turn_id", 1), int("source_admission_id", 1), int("source_kind", 1), int("content_id", 1) });
    try insertRow(db, arena, "conversation_entry", &.{ chat, int("session_position", 2), int("entry_kind", 3), int("turn_id", 1), int("source_operation_id", 10), int("source_item_ordinal", 0) });
    try insertRow(db, arena, "model_output_item", &.{ chat, int("operation_id", 10), int("item_ordinal", 0), int("session_position", 2) });
    try insertRow(db, arena, "model_output_page", &.{ int("operation_id", 10), int("item_ordinal", 0) });
    try insertRow(db, arena, "tool_set", &.{ int("tool_set_id", 1), int("member_count", 1) });
    try insertRow(db, arena, "tool_set_member", &.{int("tool_set_id", 1)});
    try insertRow(db, arena, "command", &.{ chat, int("accepted", 1), int("kind", 3) });
    try insertRow(db, arena, "action_operation", &.{ chat, int("attempt_ordinal", 1), int("authorized", 1) });
    try insertRow(db, arena, "session_mail", &.{int("delivered", 1)});
    try insertRow(db, arena, "pending_child_result", &.{int("delivered", 1)});
    try insertRow(db, arena, "provider_model_fact", &.{int("context_window", 200000)});
    try sqlite.exec(db, "UPDATE admission SET turn_id=NULL; UPDATE model_call SET purpose=1 WHERE operation_id=10");
    try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, "turn.first_message"));
    try sqlite.exec(db, "UPDATE admission SET turn_id=1; UPDATE model_call SET purpose=0");
    for ([_]struct { [:0]const u8, []const u8 }{
        .{ "DELETE FROM store", "session.store_row" },
        .{ "DELETE FROM session_state", "session.state" },
        .{ "UPDATE session SET revision=2", "session.current_revision" },
        .{ "UPDATE session_state SET open_turn_id=NULL", "session_state.open_turn" },
        .{ "UPDATE session_state SET open_turn_id=2", "session_state.open_turn" },
        .{ "UPDATE session_state SET open_operation_id=NULL", "session_state.open_call" },
        .{ "UPDATE session_state SET open_operation_id=11", "session_state.open_call" },
        .{ "UPDATE session_state SET next_position=2", "session_state.history_end" },
        .{ "UPDATE turn SET operation_id=99 WHERE turn_id=2", "turn.call" },
        .{ "UPDATE turn SET first_admission_id=99 WHERE turn_id=2", "turn.first_message" },
        .{ "UPDATE admission SET turn_id=2", "turn.first_message" },
        .{ "UPDATE admission SET turn_id=NULL", "turn.first_message" },
        .{ "DELETE FROM turn WHERE turn_id=2", "model_call.turn" },
        .{ "UPDATE model_output_item SET session_position=9", "conversation_entry.item" },
        .{ "UPDATE admission SET content_id=9", "conversation_entry.message" },
        .{ "UPDATE admission SET source_kind=NULL,source_action_id=1", "admission.retry" },
        .{ "DELETE FROM model_output_item", "model_output_page.item" },
        .{ "DELETE FROM tool_set_member", "tool_set.members" },
        .{ "UPDATE command SET accepted=0", "command.stopper" },
        .{ "UPDATE command SET kind=6", "command.stopper" },
        .{ "UPDATE action_operation SET authorized=0", "action_operation.attempt" },
        .{ "UPDATE session_mail SET delivered=0", "session_mail.delivered_once" },
        .{ "UPDATE pending_child_result SET delivered=0", "pending_child_result.delivered_once" },
        .{ "UPDATE provider_model_fact SET context_window=-1", "provider_model_fact.context_window_bound" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(@as(u32, 0), try countOf(db, all, case[1]));
        try sqlite.exec(db, "BEGIN");
        try sqlite.exec(db, case[0]);
        try std.testing.expectEqual(@as(u32, 1), try countOf(db, all, case[1]));
        try sqlite.exec(db, "ROLLBACK");
    }
}

test "SH-184 store check holds exactly one statement per rule and reference the schema holds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ rsql.Dialect.sqlite, rsql.Dialect.mysql }) |dialect| {
        const all = comptime store_check.checks(dialect);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (all) |check| try std.testing.expect(!(try names.getOrPut(arena, check.name)).found_existing);
        var expected: usize = 0;
        inline for (schema.tables) |table| {
            if (comptime !table.engines.on(dialect)) continue;
            inline for (table.columns) |column| {
                if (comptime !column.engines.on(dialect)) continue;
                if (comptime schema.columnCheck(column) != null) {
                    expected += 1;
                    try std.testing.expect(names.contains(table.name ++ "." ++ column.name));
                }
            }
            inline for (0..table.checks.len) |position| {
                expected += 1;
                try std.testing.expect(names.contains(try std.fmt.allocPrint(arena, "{s}#{d}", .{ table.name, position })));
            }
            inline for (table.relation_checks) |check| {
                expected += 1;
                try std.testing.expect(names.contains(table.name ++ "." ++ check.name));
            }
            inline for (table.foreign_keys) |key| {
                expected += 1;
                try std.testing.expect(names.contains(try referenceName(arena, table, key)));
            }
        }
        if (dialect == .mysql) expected += store_check.mysql_content_checks.len;
        try std.testing.expectEqual(expected, all.len);
        for (all) |check| try std.testing.expect(std.mem.startsWith(u8, check.sql, "SELECT COUNT(*) FROM "));
    }
}

test "SH-184 a reference counts a missing parent, and not a present parent or a NULL part, for every reference in the schema" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    const database = try plainDatabase(&raw);
    const all = comptime store_check.checks(.sqlite);
    var composite: usize = 0;
    var nullable_parts: usize = 0;
    var cases: usize = 0;
    for (schema.tables) |table| {
        if (!table.engines.on(.sqlite)) continue;
        for (table.foreign_keys) |key| {
            const name = try referenceName(arena, table, key);
            const parent = tableNamed(key.references);
            const own = std.mem.eql(u8, table.name, key.references);
            var overlap = false;
            for (key.columns) |part| for (key.referenced) |target| {
                overlap = overlap or std.mem.eql(u8, part, target);
            };
            if (key.columns.len > 1) composite += 1;
            for (key.columns, 0..) |_, differing| {
                if (own and overlap) continue;
                try clearTable(database, arena, table.name);
                try clearTable(database, arena, parent.name);
                if (!own) try insertCells(database, arena, parent, &.{});
                var parts: std.ArrayList(Override) = .empty;
                try parts.append(arena, .{ .column = key.columns[differing], .cell = otherCell(columnNamed(table, key.columns[differing])) });
                try insertCells(database, arena, table, parts.items);
                try std.testing.expectEqual(@as(u32, 1), try countOf(database, all, name));
                cases += 1;
            }
            try clearTable(database, arena, table.name);
            try clearTable(database, arena, parent.name);
            if (!own) try insertCells(database, arena, parent, &.{});
            try insertCells(database, arena, table, &.{});
            try std.testing.expectEqual(@as(u32, 0), try countOf(database, all, name));
            for (key.columns) |part| {
                if (!columnNamed(table, part).nullable or (own and overlap)) continue;
                try clearTable(database, arena, table.name);
                try clearTable(database, arena, parent.name);
                if (!own) try insertCells(database, arena, parent, &.{});
                var parts: std.ArrayList(Override) = .empty;
                for (key.columns) |each| try parts.append(arena, .{ .column = each, .cell = otherCell(columnNamed(table, each)) });
                for (parts.items) |*each| if (std.mem.eql(u8, each.column, part)) {
                    each.cell = .null;
                };
                try insertCells(database, arena, table, parts.items);
                try std.testing.expectEqual(@as(u32, 0), try countOf(database, all, name));
                nullable_parts += 1;
            }
        }
    }
    try std.testing.expect(composite > 5);
    try std.testing.expect(nullable_parts > 5);
    try std.testing.expect(cases > 90);
}

test "SH-184 a column rule counts exactly the values the column refuses, for every column that holds only its own rules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    const database = try plainDatabase(&raw);
    const all = comptime store_check.checks(.sqlite);
    var cases: usize = 0;
    var refused: usize = 0;
    inline for (schema.tables) |table| {
        if (comptime !table.engines.on(.sqlite)) continue;
        inline for (table.columns) |column| {
            if (comptime !column.engines.on(.sqlite) or schema.columnCheck(column) == null or column.check != null) continue;
            var values: std.ArrayList(Value) = .empty;
            try candidates(column, &values, arena);
            const name = table.name ++ "." ++ column.name;
            for (values.items) |value| {
                if (value == .null and !column.nullable) continue;
                const cell: Cell = switch (value) {
                    .null => .null,
                    .int => |number| .{ .int = number },
                    .octets => |bytes| .{ .text = bytes },
                };
                try clearTable(database, arena, table.name);
                try insertCells(database, arena, table, &.{.{ .column = column.name, .cell = cell }});
                const want: u32 = if (accepts(column, value)) 0 else 1;
                try std.testing.expectEqual(want, try countOf(database, all, name));
                cases += 1;
                refused += want;
            }
        }
    }
    try std.testing.expect(cases > 1000);
    try std.testing.expect(refused > 200);
}

test "SH-184 a cross-column rule counts the rows the rule value answers false, and not those it answers true or unknown" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(raw);
    const database = try plainDatabase(&raw);
    const all = comptime store_check.checks(.sqlite);
    var false_rows: usize = 0;
    var true_rows: usize = 0;
    inline for (schema.tables) |table| {
        if (comptime !table.engines.on(.sqlite) or table.checks.len == 0) continue;
        var names: std.ArrayList([]const u8) = .empty;
        for (table.columns) |column| if (column.engines.on(.sqlite)) try names.append(arena, column.name);
        inline for (table.checks, 0..) |rule, position| {
            const name = try std.fmt.allocPrint(arena, "{s}#{d}", .{ table.name, position });
            var variants: std.ArrayList(Override) = .empty;
            try variants.append(arena, .{ .column = "", .cell = .null });
            for (table.columns) |column| {
                if (!column.engines.on(.sqlite)) continue;
                if (column.nullable) try variants.append(arena, .{ .column = column.name, .cell = .null });
                try variants.append(arena, .{ .column = column.name, .cell = otherCell(column) });
                if (column.type == .int) for ([_]i64{ 0, 1 }) |number| try variants.append(arena, .{ .column = column.name, .cell = .{ .int = number } });
            }
            for (variants.items) |variant| {
                var row: std.ArrayList(Cell) = .empty;
                for (table.columns) |column| {
                    if (!column.engines.on(.sqlite)) continue;
                    try row.append(arena, if (std.mem.eql(u8, column.name, variant.column)) variant.cell else normalCell(column));
                }
                const answer = evaluator.eval(&rule, evaluator.Scope.ofRow(.{}, "", names.items, row.items)) catch continue;
                const violating = answer == .int and answer.int == 0;
                try clearTable(database, arena, table.name);
                try insertCells(database, arena, table, &.{variant});
                try std.testing.expectEqual(@as(u32, @intFromBool(violating)), try countOf(database, all, name));
                if (violating) false_rows += 1 else if (answer != .null) true_rows += 1;
            }
        }
    }
    try std.testing.expect(false_rows > 10);
    try std.testing.expect(true_rows > 100);
}

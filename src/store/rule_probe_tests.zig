//! SH-180: one probe per node kind of the rule language. Each probe states its answer by hand, and the
//! evaluator, SQLite and MySQL must all give that answer. A comptime check fails the build when a node kind
//! has no probe that mentions it.
const std = @import("std");
const rsql = @import("rsql.zig");
const rules = @import("rules/rule.zig");
const evaluator = @import("rules/eval.zig");
const sqlite = @import("sqlite.zig");
const mysql_testing = @import("mysql_testing.zig");
const c = sqlite.c;

const Expr = rules.Expr;
const Value = evaluator.Value;
const Kind = std.meta.Tag(Expr);

const parent_columns = [_][]const u8{ "id", "score", "label" };
const child_columns = [_][]const u8{ "id", "parent_id", "score" };
const parent_rows = [_][]const Value{
    &[_]Value{ .{ .int = 1 }, .{ .int = 5 }, .{ .text = "a" } },
    &[_]Value{ .{ .int = 2 }, .null, .{ .text = "b" } },
    &[_]Value{ .{ .int = 3 }, .{ .int = 7 }, .null },
    &[_]Value{ .{ .int = 4 }, .{ .int = 0 }, .{ .text = "" } },
};
const child_rows = [_][]const Value{
    &[_]Value{ .{ .int = 10 }, .{ .int = 1 }, .{ .int = 5 } },
    &[_]Value{ .{ .int = 11 }, .{ .int = 1 }, .{ .int = 5 } },
    &[_]Value{ .{ .int = 12 }, .{ .int = 2 }, .{ .int = 9 } },
    &[_]Value{ .{ .int = 13 }, .{ .int = 3 }, .null },
    &[_]Value{ .{ .int = 14 }, .{ .int = 3 }, .{ .int = 7 } },
};
const tables = [_]evaluator.Table{
    .{ .name = "probe_parent", .columns = &parent_columns, .rows = &parent_rows },
    .{ .name = "probe_child", .columns = &child_columns, .rows = &child_rows },
};
const world: evaluator.World = .{ .tables = &tables };

const sqlite_world =
    "CREATE TABLE probe_parent(id INTEGER PRIMARY KEY, score INTEGER, label TEXT);" ++
    "CREATE TABLE probe_child(id INTEGER PRIMARY KEY, parent_id INTEGER NOT NULL, score INTEGER);" ++
    "INSERT INTO probe_parent VALUES (1,5,'a'),(2,NULL,'b'),(3,7,NULL),(4,0,'');" ++
    "INSERT INTO probe_child VALUES (10,1,5),(11,1,5),(12,2,9),(13,3,NULL),(14,3,7);";

const mysql_world = [_][]const u8{
    "CREATE TABLE probe_parent (id INT PRIMARY KEY, score INT, label VARCHAR(16))",
    "CREATE TABLE probe_child (id INT PRIMARY KEY, parent_id INT NOT NULL, score INT)",
    "INSERT INTO probe_parent VALUES (1,5,'a'),(2,NULL,'b'),(3,7,NULL),(4,0,'')",
    "INSERT INTO probe_child VALUES (10,1,5),(11,1,5),(12,2,9),(13,3,NULL),(14,3,7)",
};

/// One probe: `expr` is evaluated over the probe_parent row whose id is `row`, with `params` bound.
/// `sqlite` and `mysql` are false only where rsql cannot render the expression for that engine (see the
/// probe's comment).
const Probe = struct {
    expr: Expr,
    row: i64,
    answer: Value,
    params: []const Value = &.{},
    sqlite: bool = true,
    mysql: bool = true,
};

const label_column = rules.of("p.label", .{});

const probes = [_]Probe{
    // col and the leaves: int, text, null_value
    .{ .expr = rules.of("p.score", .{}), .row = 1, .answer = .{ .int = 5 } },
    .{ .expr = rules.of("p.score", .{}), .row = 2, .answer = .null },
    .{ .expr = rules.of("7", .{}), .row = 1, .answer = .{ .int = 7 } },
    .{ .expr = rules.of("'x'", .{}), .row = 1, .answer = .{ .text = "x" } },
    .{ .expr = rules.of("NULL", .{}), .row = 1, .answer = .null },

    // cmp: every operator, with `<>` and `!=` both
    .{ .expr = rules.of("p.score=5", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score<>5", .{}), .row = 3, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score!=5", .{}), .row = 1, .answer = .{ .int = 0 } },
    .{ .expr = rules.of("p.score<6", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score<=5", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score>6", .{}), .row = 3, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score>=7", .{}), .row = 3, .answer = .{ .int = 1 } },

    // is_null, is_not_null
    .{ .expr = rules.of("p.score IS NULL", .{}), .row = 2, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score IS NOT NULL", .{}), .row = 2, .answer = .{ .int = 0 } },

    // not: NOT of an unknown stays unknown
    .{ .expr = rules.of("NOT (p.score=5)", .{}), .row = 2, .answer = .null },

    // all and any: three-valued AND and OR
    .{ .expr = rules.of("p.score=5 AND p.label='b'", .{}), .row = 2, .answer = .null },
    .{ .expr = rules.of("p.score=5 OR p.label='b'", .{}), .row = 2, .answer = .{ .int = 1 } },

    // one_of: built directly, because its text does not round-trip through rules.of
    .{ .expr = .{ .one_of = .{ .value = &label_column, .set = &.{ "a", "b" } } }, .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = .{ .one_of = .{ .value = &label_column, .set = &.{ "a", "b" } } }, .row = 3, .answer = .null },

    // coalesce
    .{ .expr = rules.of("coalesce(p.score,-1)", .{}), .row = 2, .answer = .{ .int = -1 } },

    // case: an unknown WHEN falls through to ELSE
    .{ .expr = rules.of("CASE WHEN p.score=5 THEN 'x' ELSE 'y' END", .{}), .row = 2, .answer = .{ .text = "y" } },

    // exists, count
    .{ .expr = rules.of("EXISTS(SELECT 1 FROM probe_child c WHERE c.parent_id=p.id)", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("EXISTS(SELECT 1 FROM probe_child c WHERE c.parent_id=p.id)", .{}), .row = 4, .answer = .{ .int = 0 } },
    .{ .expr = rules.of("(SELECT count(*) FROM probe_child c WHERE c.parent_id=p.id)", .{}), .row = 1, .answer = .{ .int = 2 } },

    // scalar: the greatest child score (ties have equal values, so no ScalarRows), then the least
    .{ .expr = rules.of("(SELECT c.score FROM probe_child c WHERE c.parent_id=p.id ORDER BY c.score DESC LIMIT 1)", .{}), .row = 1, .answer = .{ .int = 5 } },
    .{ .expr = rules.of("(SELECT c.score FROM probe_child c WHERE c.parent_id=p.id ORDER BY c.score DESC LIMIT 1)", .{}), .row = 2, .answer = .{ .int = 9 } },
    .{ .expr = rules.of("(SELECT c.score FROM probe_child c WHERE c.parent_id=p.id ORDER BY c.score DESC LIMIT 1)", .{}), .row = 3, .answer = .{ .int = 7 } },
    .{ .expr = rules.of("(SELECT c.score FROM probe_child c WHERE c.parent_id=p.id ORDER BY c.score DESC LIMIT 1)", .{}), .row = 4, .answer = .null },
    .{ .expr = rules.of("(SELECT c.score FROM probe_child c WHERE c.parent_id=p.id ORDER BY c.score LIMIT 1)", .{}), .row = 3, .answer = .null },

    // between, in_list: unknown operands make the result unknown
    .{ .expr = rules.of("p.score BETWEEN 1 AND 6", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score BETWEEN 1 AND 6", .{}), .row = 2, .answer = .null },
    .{ .expr = rules.of("p.score IN (5,NULL)", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("p.score IN (5,NULL)", .{}), .row = 4, .answer = .null },

    // group: parentheses around a single expression
    .{ .expr = rules.of("(p.score=5)", .{}), .row = 1, .answer = .{ .int = 1 } },

    // call: the rsql-backed calls. `length` is not rsql-renderable (it is refused on a non-bytes column, and
    // rsql has no bytes-column list), so it is checked on the evaluator only.
    .{ .expr = rules.of("length(p.label)", .{}), .row = 1, .answer = .{ .int = 1 }, .sqlite = false, .mysql = false },
    .{ .expr = rules.of("@octets(p.label)", .{}), .row = 4, .answer = .{ .int = 0 } },
    .{ .expr = rules.of("@same(p.score,p.score)", .{}), .row = 2, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("@distinct(p.score,5)", .{}), .row = 2, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("@initial(p.label,'ab')", .{}), .row = 1, .answer = .{ .int = 1 } },
    .{ .expr = rules.of("@initial(p.label,'ab')", .{}), .row = 3, .answer = .null },
    .{ .expr = rules.of("@charset(p.label,'a-z')", .{}), .row = 4, .answer = .{ .int = 1 } },

    // param: rsql refuses ?N on MySQL, so MySQL is not checked; SQLite and the evaluator bind the value.
    .{ .expr = rules.of("coalesce(p.score,?1)", .{}), .row = 2, .answer = .{ .int = 42 }, .params = &.{.{ .int = 42 }}, .mysql = false },
};

fn mentions(expr: Expr, kind: Kind) bool {
    if (std.meta.activeTag(expr) == kind) return true;
    return switch (expr) {
        .col, .int, .text, .null_value, .param => false,
        .cmp => |cmp| mentions(cmp.left.*, kind) or mentions(cmp.right.*, kind),
        .is_null, .is_not_null, .not, .group => |inner| mentions(inner.*, kind),
        .all, .any, .coalesce => |list| anyMentions(list, kind),
        .one_of => |one| mentions(one.value.*, kind),
        .case => |case_expr| caseMentions(case_expr, kind),
        .exists, .count => |select| selectMentions(select.*, kind),
        .scalar => |scalar| mentions(scalar.value, kind) or selectMentions(scalar.query, kind),
        .between => |between| mentions(between.value.*, kind) or mentions(between.low.*, kind) or mentions(between.high.*, kind),
        .in_list => |in_list| mentions(in_list.value.*, kind) or anyMentions(in_list.items, kind),
        .call => |call| anyMentions(call.args, kind),
    };
}

fn anyMentions(list: []const Expr, kind: Kind) bool {
    for (list) |item| if (mentions(item, kind)) return true;
    return false;
}

fn caseMentions(case_expr: Expr.Case, kind: Kind) bool {
    for (case_expr.arms) |arm| {
        if (mentions(arm.when, kind) or mentions(arm.then, kind)) return true;
    }
    return if (case_expr.otherwise) |other| mentions(other.*, kind) else false;
}

fn selectMentions(select: rules.Select, kind: Kind) bool {
    if (mentions(select.where, kind)) return true;
    for (select.joins) |join| if (mentions(join.on, kind)) return true;
    return false;
}

comptime {
    @setEvalBranchQuota(1_000_000);
    for (@typeInfo(Kind).@"enum".field_names) |name| {
        const kind = @field(Kind, name);
        var covered = false;
        for (probes) |probe| covered = covered or mentions(probe.expr, kind);
        if (!covered) @compileError("rule probe: no probe for node kind " ++ name);
    }
}

fn parentRow(id: i64) []const Value {
    for (parent_rows) |row| if (row[0].int == id) return row;
    unreachable;
}

fn sqlLiteral(comptime value: Value) []const u8 {
    return switch (value) {
        .null => "NULL",
        .int => |number| std.fmt.comptimePrint("{d}", .{number}),
        .text => |text| "'" ++ text ++ "'",
    };
}

fn bindValue(statement: *c.sqlite3_stmt, index: c_int, value: Value) !void {
    switch (value) {
        .null => try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(statement, index)),
        .int => |number| try sqlite.bindI64(statement, index, number),
        .text => |text| try sqlite.bindText(statement, index, text),
    }
}

fn columnText(statement: *c.sqlite3_stmt, column: c_int) []const u8 {
    const bytes = c.sqlite3_column_text(statement, column);
    if (bytes == null) return "";
    const length: usize = @intCast(c.sqlite3_column_bytes(statement, column));
    return bytes[0..length];
}

test "SH-180 every rule node kind answers as stated on the evaluator, SQLite and MySQL" {
    @setEvalBranchQuota(10_000_000);

    var database: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &database));
    defer _ = c.sqlite3_close(database);
    try sqlite.exec(database.?, sqlite_world);

    inline for (probes) |probe| {
        const text = comptime rules.render(probe.expr);
        const expr = probe.expr;
        var scope = evaluator.Scope.ofRow(world, "p", &parent_columns, parentRow(probe.row));
        scope.params = probe.params;
        const got = evaluator.eval(&expr, scope) catch |failure| {
            std.debug.print("rule {s} failed on the evaluator with {s}\n", .{ text, @errorName(failure) });
            return failure;
        };
        std.testing.expectEqualDeep(probe.answer, got) catch |failure| {
            std.debug.print("rule {s} on row {d}: evaluator disagrees with the stated answer\n", .{ text, probe.row });
            return failure;
        };

        if (comptime probe.sqlite) {
            const select = comptime "SELECT (" ++ rsql.render(.sqlite, text) ++ ") FROM probe_parent AS p WHERE p.id = " ++
                std.fmt.comptimePrint("{d}", .{probe.row});
            const statement = try sqlite.prepare(database.?, select);
            defer _ = c.sqlite3_finalize(statement);
            for (probe.params, 1..) |param, index| try bindValue(statement, @intCast(index), param);
            try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
            const sqlite_got: Value = switch (c.sqlite3_column_type(statement, 0)) {
                c.SQLITE_NULL => .null,
                c.SQLITE_INTEGER => .{ .int = c.sqlite3_column_int64(statement, 0) },
                c.SQLITE_TEXT => .{ .text = columnText(statement, 0) },
                else => return error.UnexpectedSqliteType,
            };
            std.testing.expectEqualDeep(probe.answer, sqlite_got) catch |failure| {
                std.debug.print("rule {s} on row {d}: SQLite disagrees with the stated answer\n", .{ text, probe.row });
                return failure;
            };
        }
    }

    if (!try mysql_testing.available()) return;
    try std.testing.expect(try mysql_testing.takes("DROP DATABASE IF EXISTS rui_rule_probe"));
    try std.testing.expect(try mysql_testing.takes("CREATE DATABASE rui_rule_probe DEFAULT CHARSET utf8mb4 COLLATE utf8mb4_0900_bin"));
    defer _ = mysql_testing.takes("DROP DATABASE IF EXISTS rui_rule_probe") catch false;
    try std.testing.expect(try mysql_testing.takes("USE rui_rule_probe"));
    inline for (mysql_world) |statement| try std.testing.expect(try mysql_testing.takes(statement));

    inline for (probes) |probe| {
        if (comptime probe.mysql) {
            const asks = comptime std.fmt.comptimePrint(
                "SELECT IF(({s}) <=> {s}, 1, (SELECT 1 UNION SELECT 2)) FROM probe_parent AS p WHERE p.id = {d}",
                .{ rsql.render(.mysql, rules.render(probe.expr)), sqlLiteral(probe.answer), probe.row },
            );
            if (!try mysql_testing.takes(asks)) {
                std.debug.print("MySQL disagrees with the stated answer, or refused the statement: {s}\n", .{asks});
                return error.MysqlDisagrees;
            }
        }
    }
}

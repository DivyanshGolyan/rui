const std = @import("std");
const schema = @import("schema.zig");
const rsql = @import("rsql.zig");

pub const Kind = enum { column_rule, table_rule, reference };

pub const Check = struct {
    kind: Kind,
    table: []const u8,
    name: []const u8,
    sql: [:0]const u8,
};

pub fn checks(comptime dialect: rsql.Dialect) []const Check {
    return comptime blk: {
        @setEvalBranchQuota(100_000_000);
        var result: []const Check = &.{};
        for (schema.tables) |table| {
            if (!table.engines.on(dialect)) continue;
            for (table.columns) |column| {
                if (!column.engines.on(dialect)) continue;
                const rule = schema.columnRuleSql(dialect, table.name, column) orelse continue;
                result = result ++ .{violators(.column_rule, table.name, table.name ++ "." ++ column.name, "NOT (" ++ rule ++ ")")};
            }
            for (schema.tableRuleSql(dialect, table.name), 0..) |rule, position| {
                result = result ++ .{violators(.table_rule, table.name, std.fmt.comptimePrint("{s}#{d}", .{ table.name, position }), "NOT (" ++ rule ++ ")")};
            }
            for (table.relation_checks) |check| {
                result = result ++ .{violators(.table_rule, table.name, table.name ++ "." ++ check.name, "NOT (" ++ @import("rules/rule.zig").render(check.rule) ++ ")")};
            }
            for (table.foreign_keys) |key| {
                if (!parentOn(dialect, key.references)) continue;
                result = result ++ .{reference(table.name, key)};
            }
        }
        if (dialect == .mysql) result = result ++ mysql_content_checks;
        break :blk result;
    };
}

pub const mysql_content_checks = blk: {
    var result: []const Check = &.{};
    for (@import("engine/mysql_content.zig").damage) |rule| result = result ++ .{violators(.table_rule, rule.table, rule.name, rule.condition)};
    break :blk result;
};

fn violators(comptime kind: Kind, comptime table: []const u8, comptime name: []const u8, comptime condition: []const u8) Check {
    return .{ .kind = kind, .table = table, .name = name, .sql = "SELECT COUNT(*) FROM " ++ table ++ " WHERE " ++ condition };
}

fn parentOn(comptime dialect: rsql.Dialect, comptime name: []const u8) bool {
    for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) return table.engines.on(dialect);
    return false;
}

fn reference(comptime table: []const u8, comptime key: schema.ForeignKey) Check {
    var set: []const u8 = "";
    var same: []const u8 = "";
    var named: []const u8 = "";
    for (key.columns, key.referenced, 0..) |column, target, position| {
        const joiner = if (position == 0) "" else " AND ";
        set = set ++ joiner ++ "c." ++ column ++ " IS NOT NULL";
        same = same ++ joiner ++ "p." ++ target ++ "=c." ++ column;
        named = named ++ (if (position == 0) "" else ",") ++ column;
    }
    return .{
        .kind = .reference,
        .table = table,
        .name = table ++ "(" ++ named ++ ")->" ++ key.references,
        .sql = "SELECT COUNT(*) FROM " ++ table ++ " c WHERE " ++ set ++ " AND NOT EXISTS (SELECT 1 FROM " ++ key.references ++ " p WHERE " ++ same ++ ")",
    };
}

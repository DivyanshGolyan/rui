const std = @import("std");
const rules = @import("../rules/rule.zig");
const evaluator = @import("../rules/eval.zig");
const sqlite = @import("../sqlite.zig");
const c = sqlite.c;

pub const Answer = enum { yes, no, unknown };

pub const cell_domain = [_]?i64{ null, 1, 2 };

pub fn cellsOver(comptime domains: []const []const ?i64, index: usize) [domains.len]?i64 {
    var cells: [domains.len]?i64 = undefined;
    var rest = index;
    inline for (domains, 0..) |domain, at| {
        cells[at] = domain[rest % domain.len];
        rest /= domain.len;
    }
    return cells;
}

pub fn cellCount(comptime domains: []const []const ?i64) usize {
    comptime var count: usize = 1;
    inline for (domains) |domain| count *= domain.len;
    return count;
}

pub fn optionalCellsOver(comptime domains: []const []const ?i64, index: usize) ?[domains.len]?i64 {
    if (index == 0) return null;
    return cellsOver(domains, index - 1);
}

pub fn uniformDomains(comptime width: usize) [width][]const ?i64 {
    var domains: [width][]const ?i64 = undefined;
    for (&domains) |*domain| domain.* = &cell_domain;
    return domains;
}

pub fn uniformCells(comptime width: usize, index: usize) [width]?i64 {
    const domains = comptime uniformDomains(width);
    return cellsOver(&domains, index);
}

pub fn optionalUniformCells(comptime width: usize, index: usize) ?[width]?i64 {
    if (index == 0) return null;
    return uniformCells(width, index - 1);
}

fn joinedNames(comptime names: []const []const u8, comptime separator: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (names, 0..) |name, at| out = out ++ (if (at == 0) "" else separator) ++ name;
    return out;
}

fn placeholderList(comptime count: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..count) |at| out = out ++ (if (at == 0) "?" else ",?") ++ std.fmt.comptimePrint("{d}", .{at + 1});
    return out;
}

fn stopValue(cell: ?i64) evaluator.Value {
    return if (cell) |value| .{ .int = value } else .null;
}

pub fn Relation(comptime name: []const u8, comptime columns: []const []const u8, comptime capacity: usize) type {
    return WordRelation(name, columns, capacity, &@as([columns.len]?[]const []const u8, @splat(null)));
}

pub fn WordRelation(comptime name: []const u8, comptime columns: []const []const u8, comptime capacity: usize, comptime words: *const [columns.len]?[]const []const u8) type {
    return struct {
        const Self = @This();
        const width = columns.len;
        const none: [capacity]?[width]?i64 = @splat(null);
        const create_sql = std.fmt.comptimePrint("CREATE TABLE {s}({s})", .{ name, joinedNames(columns, ",") });
        const delete_sql = std.fmt.comptimePrint("DELETE FROM {s}", .{name});
        const insert_sql = std.fmt.comptimePrint("INSERT INTO {s}({s}) VALUES({s})", .{ name, joinedNames(columns, ","), placeholderList(width) });

        delete: *c.sqlite3_stmt,
        insert: *c.sqlite3_stmt,
        count: usize = 0,
        values: [capacity][width]evaluator.Value = undefined,
        table_rows: [capacity][]const evaluator.Value = undefined,

        pub fn open(database: *c.sqlite3) !Self {
            try sqlite.exec(database, create_sql);
            return .{ .delete = try sqlite.prepare(database, delete_sql), .insert = try sqlite.prepare(database, insert_sql) };
        }

        pub fn close(self: *Self) void {
            _ = c.sqlite3_finalize(self.delete);
            _ = c.sqlite3_finalize(self.insert);
        }

        pub fn set(self: *Self, rows: [capacity]?[width]?i64) !void {
            _ = c.sqlite3_reset(self.delete);
            try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.delete));
            self.count = 0;
            for (rows) |maybe_row| {
                const row = maybe_row orelse continue;
                _ = c.sqlite3_reset(self.insert);
                for (row, 0..) |cell, at| {
                    const index: c_int = @intCast(at + 1);
                    const word: ?[]const u8 = if (words[at]) |list| if (cell) |value| list[@intCast(value - 1)] else null else null;
                    if (word) |text| {
                        try sqlite.bindText(self.insert, index, text);
                    } else if (cell) |value| {
                        try sqlite.bindI64(self.insert, index, value);
                    } else {
                        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(self.insert, index));
                    }
                    self.values[self.count][at] = if (word) |text| .{ .text = text } else stopValue(cell);
                }
                try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.insert));
                self.table_rows[self.count] = &self.values[self.count];
                self.count += 1;
            }
        }

        pub fn clear(self: *Self) !void {
            try self.set(none);
        }

        pub fn table(self: *const Self) evaluator.Table {
            return .{ .name = name, .columns = columns, .rows = self.table_rows[0..self.count] };
        }

        pub fn dump(self: *const Self) void {
            std.debug.print("{s}={any} ", .{ name, self.table_rows[0..self.count] });
        }
    };
}

pub fn World(comptime spec: anytype) type {
    const names = std.meta.fieldNames(@TypeOf(spec));
    var types: [names.len]type = undefined;
    var attrs: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    inline for (names, 0..) |name, at| {
        types[at] = @field(spec, name);
        attrs[at] = .{};
    }
    const Relations = @Struct(.auto, null, names, &types, &attrs);
    return struct {
        const Self = @This();

        relations: Relations,

        pub fn open(database: *c.sqlite3) !Self {
            var self: Self = undefined;
            inline for (names) |name| @field(self.relations, name) = try @field(spec, name).open(database);
            return self;
        }

        pub fn close(self: *Self) void {
            inline for (names) |name| @field(self.relations, name).close();
        }

        pub fn clear(self: *Self) !void {
            inline for (names) |name| try @field(self.relations, name).clear();
        }

        pub fn tables(self: *const Self) [names.len]evaluator.Table {
            var out: [names.len]evaluator.Table = undefined;
            inline for (names, 0..) |name, at| out[at] = @field(self.relations, name).table();
            return out;
        }

        pub fn dump(self: *const Self) void {
            inline for (names) |name| @field(self.relations, name).dump();
            std.debug.print("\n", .{});
        }
    };
}

pub fn openDatabase() !*c.sqlite3 {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    return raw.?;
}

fn sqliteText(comptime rendered: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    comptime var rest: []const u8 = rendered;
    comptime while (std.mem.indexOf(u8, rest, " @index(")) |start| {
        const close = std.mem.indexOfScalarPos(u8, rest, start, ')') orelse @compileError("an @index hint with no closing parenthesis");
        out = out ++ rest[0..start];
        rest = rest[close + 1 ..];
    };
    return out ++ rest;
}

fn sqlOf(comptime expr: rules.Expr) [:0]const u8 {
    return comptime std.fmt.comptimePrint("SELECT {s}", .{sqliteText(rules.render(expr))});
}

fn countWhere(comptime from: []const u8, comptime rule: rules.Expr, comptime negate: bool) rules.Expr {
    const prefix = if (negate) "NOT " else "";
    return rules.of("(SELECT count(*) FROM " ++ from ++ " WHERE " ++ prefix ++ "{r})", .{ .r = rule });
}

fn countSqlite(statement: *c.sqlite3_stmt, end: ?i64, bind_end: bool) !i64 {
    _ = c.sqlite3_reset(statement);
    if (bind_end) {
        if (end) |value| {
            try sqlite.bindI64(statement, 1, value);
        } else {
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(statement, 1));
        }
    }
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
    return c.sqlite3_column_int64(statement, 0);
}

fn evalCount(expr: *const rules.Expr, world: evaluator.World, params: []const evaluator.Value) !i64 {
    const value = try evaluator.eval(expr, .{ .world = world, .params = params });
    return switch (value) {
        .int => |count| count,
        else => error.TestUnexpectedResult,
    };
}

fn answerOf(yes: i64, no: i64) !Answer {
    if (yes == 1 and no == 0) return .yes;
    if (yes == 0 and no == 1) return .no;
    if (yes == 0 and no == 0) return .unknown;
    return error.TestUnexpectedResult;
}

pub fn RuleProbe(comptime from: []const u8, comptime rule: rules.Expr) type {
    return struct {
        const Self = @This();
        const yes = countWhere(from, rule, false);
        const no = countWhere(from, rule, true);

        statements: [2]*c.sqlite3_stmt,

        pub fn open(database: *c.sqlite3) !Self {
            return .{ .statements = .{ try sqlite.prepare(database, sqlOf(yes)), try sqlite.prepare(database, sqlOf(no)) } };
        }

        pub fn close(self: *Self) void {
            for (self.statements) |statement| _ = c.sqlite3_finalize(statement);
        }

        pub fn answer(self: *const Self, fixture: anytype, end: ?i64, bind_end: bool) !Answer {
            const tables = fixture.tables();
            const world: evaluator.World = .{ .tables = &tables };
            const bound = [_]evaluator.Value{stopValue(end)};
            const params: []const evaluator.Value = if (bind_end) &bound else &.{};
            const sqlite_answer = try answerOf(try countSqlite(self.statements[0], end, bind_end), try countSqlite(self.statements[1], end, bind_end));
            const rule_answer = try answerOf(try evalCount(&yes, world, params), try evalCount(&no, world, params));
            if (sqlite_answer != rule_answer) {
                std.debug.print("SQLite answers {s} and the rule evaluator answers {s}; the parameter is {?d} (bound: {}); world:", .{ @tagName(sqlite_answer), @tagName(rule_answer), end, bind_end });
                fixture.dump();
                return error.TestUnexpectedResult;
            }
            return sqlite_answer;
        }
    };
}

pub fn expectSplit(family: [3]usize) !void {
    try std.testing.expect(family[@backingInt(Answer.yes)] > 0);
    try std.testing.expect(family[@backingInt(Answer.no)] > 0);
}

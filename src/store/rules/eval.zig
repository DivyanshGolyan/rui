const std = @import("std");
const rule = @import("rule.zig");
const char_set = @import("char_set.zig");

const Expr = rule.Expr;
const Select = rule.Select;

pub const Value = union(enum) {
    null,
    int: i64,
    text: []const u8,

    fn flag(on: bool) Value {
        return .{ .int = @intFromBool(on) };
    }

    pub fn isTrue(value: Value) bool {
        return value == .int and value.int != 0;
    }
};

pub const Table = struct {
    name: []const u8,
    columns: []const []const u8,
    rows: []const []const Value,
};

pub const World = struct { tables: []const Table = &.{} };

/// `TypeMismatch`: an integer compared with a text. SQLite and MySQL answer that differently (a number against a string coerces on MySQL),
/// so a rule that does it is refused rather than answered one engine's way. `ScalarRows`: a scalar subquery without an ORDER BY
/// matched two rows, and SQL would give either one's value.
pub const Error = error{ UnknownColumn, UnknownTable, ScopeTooDeep, MismatchedRow, BadCall, TypeMismatch, UnboundParameter, ScalarRows };

const max_frames = 16;

pub const Frame = struct {
    alias: []const u8,
    columns: []const []const u8,
    row: ?[]const Value,
    /// Whether a bare column name may read this frame: the checked row, or a FROM table written without an alias (which takes no
    /// joins). An aliased table answers only to its alias, so a bare name never picks between two joined tables.
    bare: bool = false,
};

pub const Scope = struct {
    world: World = .{},
    frames: [max_frames]Frame = undefined,
    len: usize = 0,
    /// The values of the statement's `?n` placeholders, in order; a rule that names one beyond them is an error, never NULL.
    params: []const Value = &.{},

    pub fn ofRow(world: World, alias: []const u8, columns: []const []const u8, row: []const Value) Scope {
        var scope: Scope = .{ .world = world };
        scope.frames[0] = .{ .alias = alias, .columns = columns, .row = row, .bare = alias.len == 0 };
        scope.len = 1;
        return scope;
    }

    fn with(scope: Scope, frame: Frame) Error!Scope {
        if (scope.len == max_frames) return error.ScopeTooDeep;
        var next = scope;
        next.frames[scope.len] = frame;
        next.len += 1;
        return next;
    }

    /// A qualified name reads its alias's frame; a bare name reads the innermost bare frame that has the column.
    fn lookup(scope: Scope, alias: []const u8, name: []const u8) Error!Value {
        var at = scope.len;
        while (at > 0) {
            at -= 1;
            const frame = scope.frames[at];
            const named = if (alias.len == 0) frame.bare else std.mem.eql(u8, frame.alias, alias);
            if (!named and alias.len != 0) continue;
            for (frame.columns, 0..) |column, index| {
                if (!std.mem.eql(u8, column, name)) continue;
                // SQL would bind a bare name to this nearer aliased table; refuse rather than reach past it.
                if (!named) return error.UnknownColumn;
                const row = frame.row orelse return .null;
                if (row.len != frame.columns.len) return error.MismatchedRow;
                return row[index];
            }
            if (alias.len != 0) return error.UnknownColumn;
        }
        return error.UnknownColumn;
    }
};

pub fn eval(expr: *const Expr, scope: Scope) Error!Value {
    switch (expr.*) {
        .col => |c| return scope.lookup(c.alias, c.name),
        .int => |value| return .{ .int = value },
        .text => |value| return .{ .text = value },
        .null_value => return .null,
        .param => |at| return if (at <= scope.params.len) scope.params[at - 1] else error.UnboundParameter,
        .cmp => |c| return try compare(c.op, try eval(c.left, scope), try eval(c.right, scope)),
        .is_null => |value| return Value.flag((try eval(value, scope)) == .null),
        .is_not_null => |value| return Value.flag((try eval(value, scope)) != .null),
        .not => |value| {
            const inner = try eval(value, scope);
            return if (inner == .null) .null else Value.flag(!inner.isTrue());
        },
        .all => |parts| {
            var answer = Value.flag(true);
            for (parts) |*part| {
                answer = conjunction(answer, try eval(part, scope));
                if (answer == .int and !answer.isTrue()) return answer;
            }
            return answer;
        },
        .any => |parts| {
            var unknown = false;
            for (parts) |*part| {
                const value = try eval(part, scope);
                if (value == .null) unknown = true else if (value.isTrue()) return Value.flag(true);
            }
            return if (unknown) .null else Value.flag(false);
        },
        .one_of => |s| {
            const subject = try eval(s.value, scope);
            if (subject == .null) return .null;
            if (subject != .text) return error.TypeMismatch;
            for (s.set) |member| if (std.mem.eql(u8, subject.text, member)) return Value.flag(true);
            return Value.flag(false);
        },
        .coalesce => |parts| {
            for (parts) |*part| {
                const value = try eval(part, scope);
                if (value != .null) return value;
            }
            return .null;
        },
        .case => |c| {
            for (c.arms) |*arm| {
                if ((try eval(&arm.when, scope)).isTrue()) return eval(&arm.then, scope);
            }
            if (c.otherwise) |otherwise| return eval(otherwise, scope);
            return .null;
        },
        .group => |inner| return eval(inner, scope),
        .between => |b| {
            const value = try eval(b.value, scope);
            const low = try compare(.ge, value, try eval(b.low, scope));
            const high = try compare(.le, value, try eval(b.high, scope));
            return conjunction(low, high);
        },
        .in_list => |l| {
            const subject = try eval(l.value, scope);
            var unknown = subject == .null;
            for (l.items) |*item| {
                const match = try compare(.eq, subject, try eval(item, scope));
                if (match == .null) unknown = true else if (match.isTrue()) return Value.flag(true);
            }
            return if (unknown) .null else Value.flag(false);
        },
        .call => |c| return callValue(c, scope),
        .exists => |query| {
            var sink: Sink = .{ .mode = .exists };
            try matches(query, scope, &sink);
            return Value.flag(sink.count > 0);
        },
        .count => |query| {
            var sink: Sink = .{ .mode = .count };
            try matches(query, scope, &sink);
            return .{ .int = @intCast(sink.count) };
        },
        .scalar => |s| {
            var sink: Sink = .{ .mode = .scalar, .order = s.order, .limit = s.limit, .value = &s.value };
            try matches(&s.query, scope, &sink);
            const best = sink.best orelse return .null;
            if (sink.tied) return error.ScalarRows;
            return eval(&s.value, best);
        },
    }
}

fn conjunction(a: Value, b: Value) Value {
    if ((a != .null and !a.isTrue()) or (b != .null and !b.isTrue())) return Value.flag(false);
    return if (a == .null or b == .null) .null else Value.flag(true);
}

fn callValue(c: Expr.Call, scope: Scope) Error!Value {
    if (c.args.len != c.name.arity()) return error.BadCall;
    switch (c.name) {
        .same, .distinct => {
            const a = try eval(&c.args[0], scope);
            const b = try eval(&c.args[1], scope);
            const same = if (a == .null or b == .null) a == .null and b == .null else (try compare(.eq, a, b)).isTrue();
            return Value.flag(same == (c.name == .same));
        },
        .length, .octets => {
            const subject = try eval(&c.args[0], scope);
            if (subject == .null) return .null;
            if (subject != .text) return error.BadCall;
            return .{ .int = @intCast(subject.text.len) };
        },
        .initial, .charset => {
            if (c.args[1] != .text) return error.BadCall;
            const subject = try eval(&c.args[0], scope);
            if (subject == .null) return .null;
            if (subject != .text) return error.BadCall;
            const set = c.args[1].text;
            if (c.name == .initial) return Value.flag(subject.text.len != 0 and char_set.inSet(set, subject.text[0]));
            for (subject.text) |byte| if (!char_set.inSet(set, byte)) return Value.flag(false);
            return Value.flag(true);
        },
    }
}

fn compare(op: Expr.Op, left: Value, right: Value) Error!Value {
    if (left == .null or right == .null) return .null;
    const order: std.math.Order = switch (left) {
        .int => |a| if (right == .int) std.math.order(a, right.int) else return error.TypeMismatch,
        .text => |a| if (right == .text) std.mem.order(u8, a, right.text) else return error.TypeMismatch,
        .null => unreachable,
    };
    return Value.flag(switch (op) {
        .eq => order == .eq,
        .ne, .bang_ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
    });
}

/// What a query does with each row its FROM and JOINs and WHERE let through.
const Sink = struct {
    mode: enum { exists, count, scalar },
    order: []const rule.Order = &.{},
    limit: bool = false,
    /// The scalar's value: tied rows that give the same value leave the answer defined.
    value: ?*const Expr = null,
    count: usize = 0,
    best: ?Scope = null,
    /// A row tied with `best` on the ORDER BY gave a different value; a better row later clears it.
    tied: bool = false,

    /// Takes one matched row; true when the query needs no more rows.
    fn take(sink: *Sink, scope: Scope) Error!bool {
        sink.count += 1;
        switch (sink.mode) {
            .exists => return true,
            .count => return false,
            .scalar => {
                const current = sink.best orelse {
                    sink.best = scope;
                    return false;
                };
                // A second matched row is refused unless LIMIT 1 and an ORDER BY pick one: MySQL errors on a multi-row scalar
                // subquery without LIMIT 1 where SQLite answers, and the row an unordered LIMIT 1 gives is unspecified. Rows tied
                // on the ORDER BY may come in either order, so the walk refuses only a winning tie whose rows give different values.
                if (!sink.limit or sink.order.len == 0) return error.ScalarRows;
                switch (try orderRows(sink.order, scope, current)) {
                    .lt => {
                        sink.best = scope;
                        sink.tied = false;
                    },
                    .eq => if (!sameValue(sink.value.?, scope, current)) {
                        sink.tied = true;
                    },
                    .gt => {},
                }
                return false;
            },
        }
    }
};

fn matches(query: *const Select, scope: Scope, sink: *Sink) Error!void {
    const table = try find(scope.world, query.table);
    for (table.rows) |row| {
        // A FROM table without an alias is named by the table itself, as SQL names it.
        const base = try scope.with(.{ .alias = if (query.alias.len == 0) query.table else query.alias, .columns = table.columns, .row = row, .bare = query.alias.len == 0 });
        if (try joined(query, base, 0, sink)) return;
    }
}

/// Feeds each row that survives the remaining JOINs and the WHERE to the sink; true once the sink needs no more rows.
fn joined(query: *const Select, scope: Scope, at: usize, sink: *Sink) Error!bool {
    if (at == query.joins.len) {
        if (!(try eval(&query.where, scope)).isTrue()) return false;
        return sink.take(scope);
    }
    const join = query.joins[at];
    const table = try find(scope.world, join.table);
    var any_match = false;
    for (table.rows) |row| {
        const next = try scope.with(.{ .alias = join.alias, .columns = table.columns, .row = row });
        if (!(try eval(&join.on, next)).isTrue()) continue;
        any_match = true;
        if (try joined(query, next, at + 1, sink)) return true;
    }
    if (!any_match and join.kind == .left) {
        const next = try scope.with(.{ .alias = join.alias, .columns = table.columns, .row = null });
        return joined(query, next, at + 1, sink);
    }
    return false;
}

/// Orders two matched rows by the ORDER BY terms in turn: `.lt` when `candidate` comes first. A DESC term reverses its own order.
/// Whether two tied rows give the same value. A tie may yet lose to a better row, so a value that fails to evaluate or
/// to compare only marks the tie; the winning row's value is evaluated again at the end.
fn sameValue(value: *const Expr, left: Scope, right: Scope) bool {
    const a = eval(value, left) catch return false;
    const b = eval(value, right) catch return false;
    return switch (a) {
        .null => b == .null,
        .int => |x| b == .int and b.int == x,
        .text => |x| b == .text and std.mem.eql(u8, x, b.text),
    };
}

fn orderRows(order: []const rule.Order, candidate: Scope, best: Scope) Error!std.math.Order {
    for (order) |term| {
        const ordering = try valueOrder(try candidate.lookup(term.column.alias, term.column.name), try best.lookup(term.column.alias, term.column.name));
        if (ordering == .eq) continue;
        if (!term.desc) return ordering;
        return if (ordering == .lt) .gt else .lt;
    }
    return .eq;
}

/// NULL sorts first, as it does on SQLite and MySQL ascending; an integer and a text do not order, so they are refused.
fn valueOrder(left: Value, right: Value) Error!std.math.Order {
    if (left == .null or right == .null) return std.math.order(@intFromBool(left != .null), @intFromBool(right != .null));
    return switch (left) {
        .int => |a| if (right == .int) std.math.order(a, right.int) else return error.TypeMismatch,
        .text => |a| if (right == .text) std.mem.order(u8, a, right.text) else return error.TypeMismatch,
        .null => unreachable,
    };
}

fn find(world: World, name: []const u8) Error!Table {
    for (world.tables) |table| if (std.mem.eql(u8, table.name, name)) return table;
    return error.UnknownTable;
}

const n: Value = .null;

fn i(value: i64) Value {
    return .{ .int = value };
}

fn checks(comptime expr: Expr, columns: []const []const u8, row: []const Value) !Value {
    return eval(&expr, Scope.ofRow(.{}, "t", columns, row));
}

test "SH-180 a comparison with NULL is unknown, and unknown joins AND and OR as SQL says" {
    const cols = [_][]const u8{ "a", "b" };
    const a_is_1 = comptime rule.of("t.a=1", .{});
    const b_is_2 = comptime rule.of("t.b=2", .{});
    const both = comptime rule.of("{a_is_1} AND {b_is_2}", .{ .a_is_1 = a_is_1, .b_is_2 = b_is_2 });
    const either = comptime rule.of("{a_is_1} OR {b_is_2}", .{ .a_is_1 = a_is_1, .b_is_2 = b_is_2 });
    try std.testing.expectEqual(n, try checks(both, &cols, &.{ i(1), n }));
    try std.testing.expectEqual(i(1), try checks(either, &cols, &.{ i(1), n }));
    try std.testing.expectEqual(i(0), try checks(both, &cols, &.{ i(0), n }));
    try std.testing.expectEqual(n, try checks(either, &cols, &.{ i(0), n }));
    try std.testing.expectEqual(n, try checks(comptime rule.Expr{ .not = &a_is_1 }, &cols, &.{ n, n }));
}

test "a boolean equality of two null tests is the both-or-neither rule" {
    const cols = [_][]const u8{ "outcome_code", "outcome_at" };
    const both_or_neither = comptime rule.of("(t.outcome_code IS NULL)=(t.outcome_at IS NULL)", .{});
    try std.testing.expect((try checks(both_or_neither, &cols, &.{ n, n })).isTrue());
    try std.testing.expect((try checks(both_or_neither, &cols, &.{ .{ .text = "x" }, i(5) })).isTrue());
    try std.testing.expect(!(try checks(both_or_neither, &cols, &.{ .{ .text = "x" }, n })).isTrue());
}

test "a set matches a text exactly and is unknown for NULL" {
    const cols = [_][]const u8{"code"};
    const in_set = comptime rule.of("t.code IN {set}", .{ .set = &[_][]const u8{ "a", "b", "c" } });
    try std.testing.expectEqual(i(1), try checks(in_set, &cols, &.{.{ .text = "b" }}));
    try std.testing.expectEqual(i(0), try checks(in_set, &cols, &.{.{ .text = "z" }}));
    try std.testing.expectEqual(n, try checks(in_set, &cols, &.{n}));
}

test "SH-180 exists, not exists and count read correlated rows, and a LEFT JOIN miss binds NULLs" {
    const parent_cols = [_][]const u8{"id"};
    const child_cols = [_][]const u8{ "parent", "done" };
    const world: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{ &.{i(1)}, &.{i(2)} } },
        .{ .name = "child", .columns = &child_cols, .rows = &.{ &.{ i(1), i(1) }, &.{ i(1), n }, &.{ i(2), i(1) } } },
    } };
    const children = comptime rule.Select{ .table = "child", .alias = "c", .where = rule.of("c.parent=p.id", .{}) };
    const open_child = comptime rule.Select{
        .table = "parent",
        .alias = "q",
        .joins = &.{.{ .table = "child", .alias = "c", .on = rule.of("c.parent=q.id", .{}) }},
        .where = rule.of("q.id=p.id AND c.done IS NULL", .{}),
    };
    const first = Scope.ofRow(world, "p", &parent_cols, &.{i(1)});
    const second = Scope.ofRow(world, "p", &parent_cols, &.{i(2)});
    try std.testing.expectEqual(i(2), try eval(&comptime rule.Expr{ .count = &children }, first));
    try std.testing.expectEqual(i(1), try eval(&comptime rule.Expr{ .count = &children }, second));
    try std.testing.expectEqual(i(1), try eval(&comptime rule.Expr{ .exists = &open_child }, first));
    try std.testing.expectEqual(i(0), try eval(&comptime rule.Expr{ .exists = &open_child }, second));
    try std.testing.expectEqual(i(1), try eval(&comptime rule.Expr{ .not = &rule.Expr{ .exists = &open_child } }, second));
}

test "an unknown column or table is an error, never a quiet false" {
    const cols = [_][]const u8{"a"};
    try std.testing.expectError(error.UnknownColumn, checks(comptime rule.of("t.zz=1", .{}), &cols, &.{i(1)}));
    const missing = comptime rule.Select{ .table = "nope", .alias = "x", .where = rule.of("1", .{}) };
    try std.testing.expectError(error.UnknownTable, checks(comptime rule.Expr{ .exists = &missing }, &cols, &.{i(1)}));
}

test "SH-180 between, in-list, length and the rsql macros follow SQL's answers for NULL" {
    const cols = [_][]const u8{ "n", "s" };
    const in_range = comptime rule.of("n BETWEEN 1 AND 3", .{});
    const listed = comptime rule.of("n IN (1,2,NULL)", .{});
    try std.testing.expectEqual(i(1), try evalRow(in_range, &cols, &.{ i(3), n }));
    try std.testing.expectEqual(i(0), try evalRow(in_range, &cols, &.{ i(4), n }));
    try std.testing.expectEqual(n, try evalRow(in_range, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(1), try evalRow(listed, &cols, &.{ i(2), n }));
    try std.testing.expectEqual(n, try evalRow(listed, &cols, &.{ i(5), n }));
    const same = comptime rule.of("@same(n,NULL)", .{});
    const distinct = comptime rule.of("@distinct(s,'x')", .{});
    try std.testing.expectEqual(i(1), try evalRow(same, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(0), try evalRow(same, &cols, &.{ i(1), n }));
    try std.testing.expectEqual(i(1), try evalRow(distinct, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(0), try evalRow(distinct, &cols, &.{ n, .{ .text = "x" } }));
    const octets = comptime rule.of("@octets(s)=2", .{});
    try std.testing.expectEqual(i(1), try evalRow(octets, &cols, &.{ n, .{ .text = "\xc3\xa9" } }));
    const shape = comptime rule.of("@initial(s,'a-z') AND @charset(s,'a-z0-9')", .{});
    try std.testing.expectEqual(i(1), try evalRow(shape, &cols, &.{ n, .{ .text = "ab1" } }));
    try std.testing.expectEqual(i(0), try evalRow(shape, &cols, &.{ n, .{ .text = "1ab" } }));
}

fn evalRow(comptime expr: Expr, columns: []const []const u8, row: []const Value) !Value {
    return eval(&expr, Scope.ofRow(.{}, "", columns, row));
}

test "SH-180 an integer against a text is refused, never answered one engine's way" {
    const cols = [_][]const u8{ "a", "s" };
    try std.testing.expectError(error.TypeMismatch, checks(comptime rule.of("t.a='x'", .{}), &cols, &.{ i(1), n }));
    try std.testing.expectError(error.TypeMismatch, checks(comptime rule.of("t.a IN {set}", .{ .set = &[_][]const u8{"x"} }), &cols, &.{ i(1), n }));
    try std.testing.expectEqual(n, try checks(comptime rule.of("t.a='x'", .{}), &cols, &.{ n, n }));
}

test "SH-180 an inner alias shadows an outer one, a later join reads an earlier miss, and a count sees every joined row" {
    const owner_cols = [_][]const u8{"id"};
    const part_cols = [_][]const u8{ "owner", "kind" };
    const world: World = .{ .tables = &.{
        .{ .name = "owner", .columns = &owner_cols, .rows = &.{ &.{i(1)}, &.{i(2)} } },
        .{ .name = "part", .columns = &part_cols, .rows = &.{ &.{ i(1), i(7) }, &.{ i(1), i(7) }, &.{ i(1), i(8) } } },
    } };
    const inner = comptime rule.Select{ .table = "owner", .alias = "o", .where = rule.of("o.id=2", .{}) };
    const outer_row = Scope.ofRow(world, "o", &owner_cols, &.{i(1)});
    try std.testing.expectEqual(i(1), try eval(&comptime rule.Expr{ .exists = &inner }, outer_row));
    const chain = comptime rule.Select{
        .table = "owner",
        .alias = "w",
        .joins = &.{
            .{ .table = "part", .alias = "p", .on = rule.of("p.owner=w.id", .{}) },
            .{ .table = "part", .alias = "q", .on = rule.of("q.owner=p.owner", .{}) },
        },
        .where = rule.of("w.id=2 AND p.kind IS NULL AND q.kind IS NULL", .{}),
    };
    try std.testing.expectEqual(i(1), try eval(&comptime rule.Expr{ .count = &chain }, outer_row));
    const fan = comptime rule.Select{
        .table = "owner",
        .alias = "w",
        .joins = &.{
            .{ .table = "part", .alias = "p", .on = rule.of("p.owner=w.id", .{}) },
            .{ .table = "part", .alias = "q", .on = rule.of("q.owner=p.owner", .{}) },
        },
        .where = rule.of("w.id=1", .{}),
    };
    try std.testing.expectEqual(i(9), try eval(&comptime rule.Expr{ .count = &fan }, outer_row));
}

test "SH-180 NOT, a set and coalesce answer unknown for NULL and nothing else" {
    const cols = [_][]const u8{ "a", "s" };
    const negated = comptime rule.of("NOT (t.a=1)", .{});
    const first = comptime rule.of("coalesce(t.a,9)", .{});
    try std.testing.expectEqual(n, try checks(negated, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(1), try checks(negated, &cols, &.{ i(2), n }));
    try std.testing.expectEqual(i(0), try checks(negated, &cols, &.{ i(1), n }));
    try std.testing.expectEqual(i(9), try checks(first, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(4), try checks(first, &cols, &.{ i(4), n }));
    try std.testing.expectEqual(n, try checks(comptime rule.of("t.s IN {set}", .{ .set = &[_][]const u8{ "x", "y", "z" } }), &cols, &.{ n, n }));
}

test "SH-180 a bound parameter answers its value, and one the statement did not bind is an error" {
    var cols = [_][]const u8{"n"};
    var row = [_]Value{i(2)};
    var scope = Scope.ofRow(.{}, "", &cols, &row);
    const within = comptime rule.of("n<=?1", .{});
    var params = [_]Value{i(2)};
    scope.params = &params;
    try std.testing.expectEqual(i(1), try eval(&within, scope));
    params[0] = .null;
    try std.testing.expectEqual(Value.null, try eval(&within, scope));
    scope.params = &.{};
    try std.testing.expectError(error.UnboundParameter, eval(&within, scope));
}

test "SH-181 an inner JOIN with no matching row answers false and 0, a LEFT JOIN keeps the base row NULL-extended, and a match answers the same" {
    const parent_cols = [_][]const u8{"id"};
    const child_cols = [_][]const u8{"parent"};
    const unmatched: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{&.{i(1)}} },
        .{ .name = "child", .columns = &child_cols, .rows = &.{} },
    } };
    const matched: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{&.{i(1)}} },
        .{ .name = "child", .columns = &child_cols, .rows = &.{&.{i(1)}} },
    } };
    const inner_exists = comptime rule.of("EXISTS(SELECT 1 FROM parent p JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    const left_exists = comptime rule.of("EXISTS(SELECT 1 FROM parent p LEFT JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    const inner_count = comptime rule.of("(SELECT count(*) FROM parent p JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    const left_count = comptime rule.of("(SELECT count(*) FROM parent p LEFT JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    try std.testing.expectEqual(i(0), try eval(&inner_exists, .{ .world = unmatched }));
    try std.testing.expectEqual(i(0), try eval(&inner_count, .{ .world = unmatched }));
    try std.testing.expectEqual(i(1), try eval(&left_exists, .{ .world = unmatched }));
    try std.testing.expectEqual(i(1), try eval(&left_count, .{ .world = unmatched }));
    try std.testing.expectEqual(i(1), try eval(&inner_exists, .{ .world = matched }));
    try std.testing.expectEqual(i(1), try eval(&inner_count, .{ .world = matched }));
    try std.testing.expectEqual(i(1), try eval(&left_exists, .{ .world = matched }));
    try std.testing.expectEqual(i(1), try eval(&left_count, .{ .world = matched }));
}

test "SH-181 an index hint is read by no rule: a hinted select answers as the unhinted one" {
    const parent_cols = [_][]const u8{"id"};
    const child_cols = [_][]const u8{"parent"};
    const unmatched: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{&.{i(1)}} },
        .{ .name = "child", .columns = &child_cols, .rows = &.{} },
    } };
    const matched: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{&.{i(1)}} },
        .{ .name = "child", .columns = &child_cols, .rows = &.{&.{i(1)}} },
    } };
    const hinted = comptime rule.of("(SELECT count(*) FROM parent p @index(parent_by_id) JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    const plain = comptime rule.of("(SELECT count(*) FROM parent p JOIN child c ON c.parent=p.id WHERE 1=1)", .{});
    try std.testing.expectEqual(i(0), try eval(&hinted, .{ .world = unmatched }));
    try std.testing.expectEqual(try eval(&plain, .{ .world = unmatched }), try eval(&hinted, .{ .world = unmatched }));
    try std.testing.expectEqual(i(1), try eval(&hinted, .{ .world = matched }));
    try std.testing.expectEqual(try eval(&plain, .{ .world = matched }), try eval(&hinted, .{ .world = matched }));
}

test "SH-180 CASE takes the first true arm, and unknown is not true" {
    const cols = [_][]const u8{ "a", "b" };
    const first_wins = comptime rule.of("CASE WHEN t.a=1 THEN 10 WHEN t.a=1 THEN 20 ELSE 30 END", .{});
    try std.testing.expectEqual(i(10), try checks(first_wins, &cols, &.{ i(1), n }));
    const unknown_falls_through = comptime rule.of("CASE WHEN t.a=1 THEN 10 WHEN t.b=2 THEN 20 ELSE 30 END", .{});
    try std.testing.expectEqual(i(20), try checks(unknown_falls_through, &cols, &.{ n, i(2) }));
    try std.testing.expectEqual(i(30), try checks(unknown_falls_through, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(30), try checks(unknown_falls_through, &cols, &.{ i(0), n }));
    const no_else = comptime rule.of("CASE WHEN t.a=1 THEN 10 END", .{});
    try std.testing.expectEqual(n, try checks(no_else, &cols, &.{ i(2), n }));
    try std.testing.expectEqual(n, try checks(no_else, &cols, &.{ n, n }));
    const else_taken = comptime rule.of("CASE WHEN t.a IS NULL THEN 0 WHEN t.a>2 THEN t.a ELSE -1 END", .{});
    try std.testing.expectEqual(i(0), try checks(else_taken, &cols, &.{ n, n }));
    try std.testing.expectEqual(i(5), try checks(else_taken, &cols, &.{ i(5), n }));
    try std.testing.expectEqual(i(-1), try checks(else_taken, &cols, &.{ i(2), n }));
    const as_predicate = comptime rule.of("CASE WHEN t.a=1 THEN t.b END=2", .{});
    try std.testing.expect((try checks(as_predicate, &cols, &.{ i(1), i(2) })).isTrue());
    try std.testing.expect(!(try checks(as_predicate, &cols, &.{ i(1), i(3) })).isTrue());
    try std.testing.expectEqual(n, try checks(as_predicate, &cols, &.{ i(1), n }));
}

test "SH-180 a scalar subquery takes its first ordered row, NULL for none, and refuses two unordered rows" {
    const parent_cols = [_][]const u8{"id"};
    const child_cols = [_][]const u8{ "parent", "score" };
    const world: World = .{ .tables = &.{
        .{ .name = "parent", .columns = &parent_cols, .rows = &.{ &.{i(1)}, &.{i(2)}, &.{i(3)}, &.{i(4)}, &.{i(5)} } },
        .{ .name = "child", .columns = &child_cols, .rows = &.{
            &.{ i(1), i(5) }, &.{ i(1), i(3) }, &.{ i(2), i(7) }, &.{ i(4), i(9) }, &.{ i(4), i(9) }, &.{ i(5), n }, &.{ i(5), i(2) },
        } },
    } };
    const lowest = comptime rule.of("(SELECT v.score FROM child v WHERE v.parent=p.id ORDER BY v.score LIMIT 1)", .{});
    const highest = comptime rule.of("(SELECT v.score FROM child v WHERE v.parent=p.id ORDER BY v.score DESC LIMIT 1)", .{});
    const bare = comptime rule.of("(SELECT score FROM child WHERE parent=p.id ORDER BY score LIMIT 1)", .{});
    const unordered = comptime rule.of("(SELECT v.score FROM child v WHERE v.parent=p.id)", .{});
    const unlimited = comptime rule.of("(SELECT v.score FROM child v WHERE v.parent=p.id ORDER BY v.score)", .{});
    const one = Scope.ofRow(world, "p", &parent_cols, &.{i(1)});
    const two = Scope.ofRow(world, "p", &parent_cols, &.{i(2)});
    const three = Scope.ofRow(world, "p", &parent_cols, &.{i(3)});
    const four = Scope.ofRow(world, "p", &parent_cols, &.{i(4)});
    const five = Scope.ofRow(world, "p", &parent_cols, &.{i(5)});
    try std.testing.expectEqual(i(3), try eval(&lowest, one));
    try std.testing.expectEqual(i(5), try eval(&highest, one));
    try std.testing.expectEqual(i(3), try eval(&bare, one));
    try std.testing.expectEqual(i(7), try eval(&lowest, two));
    try std.testing.expectEqual(i(7), try eval(&unordered, two));
    try std.testing.expectEqual(n, try eval(&lowest, three));
    try std.testing.expectEqual(i(9), try eval(&lowest, four));
    try std.testing.expectEqual(i(9), try eval(&highest, four));
    try std.testing.expectEqual(n, try eval(&lowest, five));
    try std.testing.expectEqual(i(2), try eval(&highest, five));
    try std.testing.expectError(error.ScalarRows, eval(&unordered, one));
    try std.testing.expectError(error.ScalarRows, eval(&unlimited, one));
}

test "SH-180 a scalar subquery answers a losing, winning or equal-valued tie the same in every row order" {
    const cols = [_][]const u8{ "parent", "score" };
    // The second projection gives a text for parent 1 and an integer otherwise, so a tie can mix types.
    const projections = comptime [_]rule.Expr{
        rule.of("(SELECT v.parent FROM child v WHERE v.score>=5 ORDER BY v.score DESC LIMIT 1)", .{}),
        rule.of("(SELECT CASE WHEN v.parent=1 THEN 'a' ELSE v.parent END FROM child v WHERE v.score>=5 ORDER BY v.score DESC LIMIT 1)", .{}),
    };
    const Case = struct { rows: [3][2]i64, answer: ?i64 };
    const cases = [_]Case{
        .{ .rows = .{ .{ 1, 5 }, .{ 2, 5 }, .{ 3, 9 } }, .answer = 3 }, // a losing tie
        .{ .rows = .{ .{ 1, 9 }, .{ 2, 9 }, .{ 3, 5 } }, .answer = null }, // a winning tie of different values
        .{ .rows = .{ .{ 4, 9 }, .{ 4, 9 }, .{ 3, 5 } }, .answer = 4 }, // a winning tie of equal values
    };
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (projections) |best| for (cases) |case| for (orders) |order| {
        var cells: [3][2]Value = undefined;
        var rows: [3][]const Value = undefined;
        for (order, 0..) |from, to| {
            cells[to] = .{ i(case.rows[from][0]), i(case.rows[from][1]) };
            rows[to] = &cells[to];
        }
        const world: World = .{ .tables = &.{.{ .name = "child", .columns = &cols, .rows = &rows }} };
        const scope = Scope.ofRow(world, "p", &.{}, &.{});
        if (case.answer) |answer| {
            try std.testing.expectEqual(i(answer), try eval(&best, scope));
        } else {
            try std.testing.expectError(error.ScalarRows, eval(&best, scope));
        }
    };
}

test "SH-180 a FROM table without an alias is named by its table, and shadows an outer frame of that name" {
    const cols = [_][]const u8{ "parent", "score" };
    const world: World = .{ .tables = &.{.{ .name = "child", .columns = &cols, .rows = &.{&.{ i(1), i(7) }} }} };
    const qualified = comptime rule.of("(SELECT child.score FROM child WHERE child.parent=1)", .{});
    const bare = comptime rule.of("(SELECT score FROM child WHERE parent=1)", .{});
    const plain = Scope.ofRow(world, "p", &.{}, &.{});
    try std.testing.expectEqual(i(7), try eval(&qualified, plain));
    try std.testing.expectEqual(i(7), try eval(&bare, plain));
    // An outer row also named child: the inner table is the nearer name, for qualified and bare columns alike.
    const outer = Scope.ofRow(world, "child", &cols, &.{ i(2), i(3) });
    try std.testing.expectEqual(i(7), try eval(&qualified, outer));
    try std.testing.expectEqual(i(7), try eval(&bare, outer));
}

test "SH-180 a bare column reads only an unaliased table, so it never picks between joined tables" {
    const cols = [_][]const u8{ "id", "score" };
    const world: World = .{ .tables = &.{
        .{ .name = "child", .columns = &cols, .rows = &.{&.{ i(1), i(5) }} },
        .{ .name = "other", .columns = &cols, .rows = &.{&.{ i(1), i(9) }} },
    } };
    const plain = Scope.ofRow(world, "p", &.{}, &.{});
    const ambiguous = comptime rule.of("(SELECT score FROM child c JOIN other o ON o.id=c.id WHERE c.id=1)", .{});
    try std.testing.expectError(error.UnknownColumn, eval(&ambiguous, plain));
    const qualified = comptime rule.of("(SELECT o.score FROM child c JOIN other o ON o.id=c.id WHERE c.id=1)", .{});
    try std.testing.expectEqual(i(9), try eval(&qualified, plain));
    // SQL binds a bare name to the nearest table that has it, so a bare name an aliased inner table
    // also has is refused, whether or not the inner and outer values agree.
    const checked_ids = [_][]const u8{ "id", "rank" };
    for ([_]i64{ 1, 2 }) |outer_id| {
        const checked = Scope.ofRow(world, "", &checked_ids, &.{ i(outer_id), i(1) });
        const shadowed = comptime rule.of("(SELECT c.score FROM child c WHERE c.id=id)", .{});
        try std.testing.expectError(error.UnknownColumn, eval(&shadowed, checked));
        // A column only the checked row has still reads the checked row.
        const outer_only = comptime rule.of("(SELECT c.score FROM child c WHERE c.id=rank)", .{});
        try std.testing.expectEqual(i(5), try eval(&outer_only, checked));
        // An unaliased inner table binds the bare name itself.
        const unaliased = comptime rule.of("(SELECT score FROM child WHERE id=1)", .{});
        try std.testing.expectEqual(i(5), try eval(&unaliased, checked));
    }
}

const std = @import("std");
const Kind = @import("../store_target.zig").Kind;
const literal = @import("mysql_literal.zig");
const schema = @import("schema.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;

pub const TableRows = struct { names: []const []const u8, rows: []const []const ?[]const u8 };

pub const Planner = union(Kind) {
    sqlite,
    mysql: struct { bound: literal.Bound, plan: *const fn (std.mem.Allocator, []const u8) anyerror!TableRows },
};

pub fn check(comptime S: type, planner: Planner, args: anytype) void {
    if (!@import("builtin").is_test) @compileError("test-only check");
    if (comptime !S.simple) return;
    switch (planner) {
        inline else => |_, kind| if (Seen(S, kind).done.swap(true, .acq_rel)) return,
    }
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const fault = switch (planner) {
        .sqlite => sqliteFault(S, arena.allocator()),
        .mysql => |mysql| if (@TypeOf(args.*) != S.Args) unreachable else mysqlFault(S, mysql.bound, mysql.plan, args, arena.allocator()),
    } catch |err| return std.log.err("loop plan: could not plan {s}: {s}", .{ S.text, @errorName(err) });
    const engine_name = @tagName(planner);
    const owed = S.plan_debt.owes(planner);
    if (fault) |found| {
        if (!owed) std.log.err("loop plan: {s} plans {s} on {s} ({s}: {s}); reach each table by a key or one index range, " ++
            "or mark it .plan_debt while the loop still needs it", .{ S.text, found.what, engine_name, found.table, found.detail });
    } else if (owed) std.log.err("loop plan: {s} now plans by key on {s}; drop {s} from its .plan_debt", .{ S.text, engine_name, engine_name });
}

fn Seen(comptime S: type, comptime kind: Kind) type {
    return struct {
        const statement = S;
        const engine_kind = kind;
        var done: std.atomic.Value(bool) = .init(false);
    };
}

pub const Fault = struct { what: []const u8, table: []const u8, detail: []const u8 };

var sqlite_planner: ?*c.sqlite3 = null;

fn sqliteFault(comptime S: type, arena: std.mem.Allocator) !?Fault {
    if (sqlite_planner == null) {
        var opened: ?*c.sqlite3 = null;
        if (c.sqlite3_open(":memory:", &opened) != c.SQLITE_OK) {
            _ = c.sqlite3_close(opened);
            return error.InvalidQueryPlan;
        }
        errdefer _ = c.sqlite3_close(opened);
        try sqlite.exec(opened.?, schema.ddl(.sqlite));
        sqlite_planner = opened;
    }
    const rsql = @import("rsql.zig");
    if (comptime rsql.sqliteOne(S)) |one| if (try sqliteSourceFault(one, arena)) |fault| return fault;
    return sqliteSourceFault(comptime rsql.sqlitePlanSource(S), arena);
}

fn sqliteSourceFault(comptime source: [:0]const u8, arena: std.mem.Allocator) !?Fault {
    const statement = try sqlite.prepare(sqlite_planner.?, "EXPLAIN QUERY PLAN " ++ source);
    defer _ = c.sqlite3_finalize(statement);
    while (true) switch (c.sqlite3_step(statement)) {
        c.SQLITE_ROW => {
            const detail = c.sqlite3_column_text(statement, 3) orelse return error.InvalidQueryPlan;
            const length = c.sqlite3_column_bytes(statement, 3);
            const text = detail[0..@intCast(length)];
            if (sqliteStepFault(text)) |what| return .{ .what = what, .table = "", .detail = try arena.dupe(u8, text) };
        },
        c.SQLITE_DONE => return null,
        else => return error.InvalidQueryPlan,
    };
}

pub fn sqliteStepFault(detail: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, detail, "USE TEMP B-TREE") != null) return "a temporary sort";
    if (std.mem.startsWith(u8, detail, "MULTI-INDEX OR")) return "an access other than a key or one index range";
    if (std.mem.startsWith(u8, detail, "SCAN CONSTANT ROW")) return null;
    if (std.mem.startsWith(u8, detail, "SCAN json_each VIRTUAL TABLE INDEX ")) return null;
    if (std.mem.startsWith(u8, detail, "SCAN ")) return "a scan";
    return null;
}

fn mysqlFault(comptime S: type, bound: literal.Bound, plan_rows: *const fn (std.mem.Allocator, []const u8) anyerror!TableRows, args: *const S.Args, arena: std.mem.Allocator) !?Fault {
    const head = "EXPLAIN ";
    var text: std.Io.Writer.Allocating = try .initCapacity(arena, head.len + try literal.length(S.mysql, S.Args, args, bound));
    try text.writer.writeAll(head);
    try literal.write(S.mysql, S.Args, args, bound, &text.writer);
    const plan = try plan_rows(arena, text.written());
    const at = struct {
        fn column(names: []const []const u8, name: []const u8) !usize {
            for (names, 0..) |one, i| if (std.ascii.eqlIgnoreCase(one, name)) return i;
            return error.InvalidQueryPlan;
        }
    }.column;
    const select_type = try at(plan.names, "select_type");
    const table = try at(plan.names, "table");
    const access = try at(plan.names, "type");
    const possible = try at(plan.names, "possible_keys");
    const extra = try at(plan.names, "Extra");
    for (plan.rows) |row| {
        const what = mysqlRowFault(row[select_type] orelse "", row[access], row[possible] != null, row[extra] orelse "") orelse continue;
        return .{ .what = what, .table = row[table] orelse "", .detail = row[extra] orelse "" };
    }
    return null;
}

/// MySQL: on tables of a few rows the optimizer may scan where a key serves, so a scan counts only when no key could serve it.
pub fn mysqlRowFault(select_type: []const u8, access: ?[]const u8, keyed: bool, extra: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, extra, "Using filesort") != null) return "a filesort";
    if (std.mem.startsWith(u8, extra, "Table function: json_table;")) return null;
    if (std.mem.indexOf(u8, extra, "Using temporary") != null) return "a temporary table";
    if (std.mem.eql(u8, select_type, "INSERT") or std.mem.eql(u8, select_type, "REPLACE")) return null;
    const kind = access orelse return null;
    for ([_][]const u8{ "system", "const", "eq_ref", "ref", "ref_or_null", "range" }) |reach| if (std.mem.eql(u8, kind, reach)) return null;
    if (std.mem.eql(u8, kind, "ALL") or std.mem.eql(u8, kind, "index")) return if (keyed) null else "a scan no key serves";
    return "an access other than a key or one index range";
}

test "a loop plan reaches each table by a key or one index range, and sorts nothing" {
    const mysql_cases = [_]struct { select_type: []const u8, access: ?[]const u8, keyed: bool = true, extra: []const u8, want: ?[]const u8 }{
        .{ .select_type = "SIMPLE", .access = "const", .extra = "", .want = null },
        .{ .select_type = "SIMPLE", .access = "eq_ref", .extra = "", .want = null },
        .{ .select_type = "SIMPLE", .access = "ref", .extra = "Using where", .want = null },
        .{ .select_type = "SIMPLE", .access = "range", .extra = "Using index condition; Backward index scan", .want = null },
        .{ .select_type = "UPDATE", .access = "range", .extra = "Using where", .want = null },
        .{ .select_type = "SIMPLE", .access = null, .keyed = false, .extra = "no matching row in const table", .want = null },
        .{ .select_type = "INSERT", .access = "ALL", .keyed = false, .extra = "", .want = null },
        .{ .select_type = "SIMPLE", .access = "ALL", .extra = "Using where", .want = null },
        .{ .select_type = "SIMPLE", .access = "index", .extra = "Using where; Using index", .want = null },
        .{ .select_type = "SIMPLE", .access = "ALL", .keyed = false, .extra = "Using where", .want = "a scan no key serves" },
        .{ .select_type = "UPDATE", .access = "ALL", .keyed = false, .extra = "Using where", .want = "a scan no key serves" },
        .{ .select_type = "SIMPLE", .access = "index", .keyed = false, .extra = "Using where; Using index", .want = "a scan no key serves" },
        .{ .select_type = "SIMPLE", .access = "ref", .extra = "Using where; Using filesort", .want = "a filesort" },
        .{ .select_type = "UPDATE", .access = "range", .extra = "Using where; Using temporary", .want = "a temporary table" },
        .{ .select_type = "SIMPLE", .access = "ALL", .keyed = false, .extra = "Table function: json_table; Using temporary", .want = null },
        .{ .select_type = "SIMPLE", .access = "ALL", .keyed = false, .extra = "Table function: json_table; Using temporary; Using filesort", .want = "a filesort" },
        .{ .select_type = "SIMPLE", .access = "index_merge", .extra = "Using union(a,b)", .want = "an access other than a key or one index range" },
    };
    for (mysql_cases) |case| {
        const got = mysqlRowFault(case.select_type, case.access, case.keyed, case.extra);
        if (case.want) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
    const sqlite_cases = [_]struct { detail: []const u8, want: ?[]const u8 }{
        .{ .detail = "SEARCH session USING INDEX sqlite_autoindex_session_1 (session_ref=?)", .want = null },
        .{ .detail = "SEARCH turn USING INTEGER PRIMARY KEY (rowid=?)", .want = null },
        .{ .detail = "SEARCH item USING COVERING INDEX item_session (session_ref=? AND position>?)", .want = null },
        .{ .detail = "SCAN CONSTANT ROW", .want = null },
        .{ .detail = "SCAN json_each VIRTUAL TABLE INDEX 1:", .want = null },
        .{ .detail = "SCAN session", .want = "a scan" },
        .{ .detail = "SCAN item USING COVERING INDEX item_session", .want = "a scan" },
        .{ .detail = "USE TEMP B-TREE FOR ORDER BY", .want = "a temporary sort" },
        .{ .detail = "MULTI-INDEX OR", .want = "an access other than a key or one index range" },
        .{ .detail = "INDEX 1", .want = null },
    };
    for (sqlite_cases) |case| {
        const got = sqliteStepFault(case.detail);
        if (case.want) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
}

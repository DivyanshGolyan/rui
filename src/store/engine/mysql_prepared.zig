const std = @import("std");
const rsql = @import("../rsql.zig");
const literal = @import("../mysql_literal.zig");
const schema = @import("../schema.zig");
const Connection = @import("../wire/mysql_connection.zig").Connection;

// MySQL: planning a statement costs about the tables it references, not its length (measured 12-14 on every
// plain read of a 100-agent run: reads of 4 or more tables ran 46-253 us faster prepared, single-table reads
// flat or slower, a 1.2 KB single-table read included).
const min_table_references = 4;

pub fn eligible(comptime S: type) bool {
    return S.kind == .read and tableReferences(S.mysql) >= min_table_references;
}

pub const Node = struct {
    generation: u64 = 0,
    next: ?*Node = null,
    statement: ?*const Statement = null,
};

pub const Buffered = struct {
    pub const capacity = 16;
    entries: [capacity]u8 = undefined,
    nodes: [capacity]*Node = undefined,
    len: u8 = 0,

    pub fn full(self: *const Buffered) bool {
        return self.len == capacity;
    }

    pub fn leads(self: *const Buffered, entry: u8) bool {
        return std.mem.findScalar(u8, self.entries[0..self.len], entry) != null;
    }

    fn holds(self: *const Buffered, node: *const Node) bool {
        for (self.nodes[0..self.len]) |held| if (held == node) return true;
        return false;
    }

    pub fn clear(self: *Buffered) void {
        self.len = 0;
    }

    pub fn dropFrom(self: *Buffered, entry: u8) void {
        while (self.len != 0 and self.entries[self.len - 1] >= entry) self.len -= 1;
    }

    pub fn sent(self: *Buffered, reading: *Buffered, generation: u64) void {
        for (self.nodes[0..self.len]) |node| node.generation = generation;
        reading.* = self.*;
        self.len = 0;
    }
};

pub const Statement = struct {
    name: []const u8,
    prepare: []const u8,
};

threadlocal var registry: ?*Node = null;
var generations: std.atomic.Value(u64) = .init(0);

pub fn newGeneration() u64 {
    return generations.fetchAdd(1, .monotonic) + 1;
}

pub fn For(comptime S: type) type {
    comptime std.debug.assert(eligible(S));
    return struct {
        const text = preparedText(S.mysql, S.Args);
        pub const name = nameOf(text);
        pub const prepare = "PREPARE " ++ name ++ " FROM '" ++ quoted(text) ++ "';";
        const statement: Statement = .{ .name = name, .prepare = prepare };
        threadlocal var node: Node = .{};

        pub fn preparing(generation: u64, building: *const Buffered) bool {
            return node.generation != generation and !building.holds(&node);
        }

        fn buffer(building: *Buffered, entry: u8) void {
            if (node.statement == null) {
                node.statement = &statement;
                node.next = registry;
                registry = &node;
            }
            building.entries[building.len] = entry;
            building.nodes[building.len] = &node;
            building.len += 1;
        }
    };
}

pub fn length(comptime S: type, args: *const S.Args, bound: literal.Bound, connection: *const Connection, preparing: bool) literal.Error!usize {
    const P = For(S);
    var total: usize = if (preparing) P.prepare.len else 0;
    var number = connection.nextAssignment();
    var execute: usize = "EXECUTE ".len + P.name.len + ";".len;
    inline for (S.mysql.slots, 0..) |slot, index| {
        const value = try literal.slotValueLength(S.Args, slot, args, bound);
        const assignment = variableLength(number) + "=".len + value;
        total += if (index == 0) connection.assignmentLength(assignment) else assignment + 1;
        execute += (if (index == 0) " USING ".len else ",".len) + variableLength(number);
        number += 1;
    }
    return total + execute;
}

pub fn write(comptime S: type, args: *const S.Args, bound: literal.Bound, connection: *Connection, preparing: bool, building: *Buffered, entry: u8) (std.Io.Writer.Error || literal.Error)!void {
    const P = For(S);
    var numbers: [S.mysql.slots.len]u16 = undefined;
    inline for (S.mysql.slots, 0..) |slot, index| {
        const value = try literal.slotValueLength(S.Args, slot, args, bound);
        const room = connection.assignment(variableLength(connection.nextAssignment()) + "=".len + value);
        var w: std.Io.Writer = .fixed(room.into);
        try w.print("@r{d}=", .{room.number});
        try literal.writeSlotValue(S.Args, slot, args, bound, &w);
        std.debug.assert(w.end == room.into.len);
        numbers[index] = room.number;
    }
    const w = connection.batch();
    if (preparing) {
        try w.writeAll(P.prepare);
        P.buffer(building, entry);
    }
    try w.writeAll("EXECUTE " ++ P.name);
    for (numbers, 0..) |number, index| try w.print("{s}@r{d}", .{ if (index == 0) " USING " else ",", number });
    try w.writeByte(';');
}

pub fn prepareTail(connection: *Connection, tail: []const u8, generation: u64) void {
    var at = registry;
    while (at) |node| : (at = node.next) {
        var executes: [64]u8 = undefined;
        const listed = node.statement.?;
        const needle = std.fmt.bufPrint(&executes, "EXECUTE {s}", .{listed.name}) catch unreachable;
        if (std.mem.indexOf(u8, tail, needle) == null) continue;
        @memcpy(connection.quietStatement(listed.prepare.len), listed.prepare);
        node.generation = generation;
    }
}

pub fn tailPrepareLength(tail: []const u8) usize {
    var total: usize = 0;
    var at = registry;
    while (at) |node| : (at = node.next) {
        var executes: [64]u8 = undefined;
        const listed = node.statement.?;
        const needle = std.fmt.bufPrint(&executes, "EXECUTE {s}", .{listed.name}) catch unreachable;
        if (std.mem.indexOf(u8, tail, needle) != null) total += listed.prepare.len;
    }
    return total;
}

fn variableLength(number: u16) usize {
    return "@r".len + std.fmt.count("{d}", .{number});
}

fn tableReferences(comptime template: rsql.Template) usize {
    @setEvalBranchQuota(10_000_000);
    var count: usize = 0;
    for (template.parts) |part| {
        var in_literal = false;
        for (part, 0..) |char, at| {
            if (char == '\'') in_literal = !in_literal;
            if (in_literal or (at != 0 and isWord(part[at - 1]))) continue;
            for ([_][]const u8{ "FROM ", "JOIN " }) |keyword| {
                const rest = part[at..];
                if (rest.len > keyword.len and std.ascii.startsWithIgnoreCase(rest, keyword) and isWord(rest[keyword.len])) count += 1;
            }
        }
    }
    return count;
}

fn isWord(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_';
}

fn nameOf(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return std.fmt.comptimePrint("s{x:0>16}", .{std.hash.Wyhash.hash(0, text)});
    }
}

fn preparedText(comptime template: rsql.Template, comptime Args: type) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var pieces: [2 * template.parts.len - 1][]const u8 = undefined;
        pieces[0] = template.parts[0];
        for (template.slots, template.parts[1..], 0..) |slot, part, index| {
            pieces[2 * index + 1] = literal.placeholder(Args, slot).sql();
            pieces[2 * index + 2] = part;
        }
        return join(&pieces);
    }
}

// MySQL: under NO_BACKSLASH_ESCAPES a quote is the only character a string literal escapes.
fn quoted(comptime text: []const u8) []const u8 {
    comptime {
        std.debug.assert(std.mem.indexOf(u8, schema.mysql_sql_mode, "NO_BACKSLASH_ESCAPES") != null);
        @setEvalBranchQuota(1_000_000);
        const quotes = std.mem.count(u8, text, "'");
        if (quotes == 0) return text;
        var out: [text.len + quotes]u8 = undefined;
        var at: usize = 0;
        for (text) |c| {
            out[at] = c;
            at += 1;
            if (c == '\'') {
                out[at] = '\'';
                at += 1;
            }
        }
        const final = out;
        return &final;
    }
}

fn join(comptime pieces: []const []const u8) []const u8 {
    comptime {
        return switch (pieces.len) {
            0 => "",
            1 => pieces[0],
            else => join(pieces[0 .. pieces.len / 2]) ++ join(pieces[pieces.len / 2 ..]),
        };
    }
}

test "a prepared read keeps each literal's meaning in its placeholder, quotes its text once, and counts as prepared only once its PREPARE is sent" {
    const filler = " JOIN u ON 1 JOIN v ON 1 JOIN w ON 1";
    const S = struct {
        pub const kind: rsql.StatementKind = .read;
        pub const Args = struct { name: []const u8, digest: [2]u8, id: u64, exact: []const u8 };
        pub const mysql: rsql.Template = .{
            .parts = &.{ "SELECT 'it''s' FROM t WHERE a=", " AND b=", " AND c=", " AND d=", " AND e>", filler },
            .slots = &.{ .{ .argument = 0 }, .{ .argument = 1 }, .{ .argument = 2 }, .{ .exact = 3 }, .now },
        };
    };
    const Small = struct {
        pub const kind: rsql.StatementKind = .read;
        pub const Args = struct {};
        pub const mysql: rsql.Template = .{ .parts = &.{"SELECT 1"}, .slots = &.{} };
    };
    const P = For(S);
    try std.testing.expect(!eligible(Small));
    try std.testing.expectEqualStrings(
        "PREPARE " ++ P.name ++ " FROM 'SELECT ''it''''s'' FROM t WHERE a=(? COLLATE utf8mb4_0900_bin) AND b=CAST(? AS BINARY)" ++
            " AND c=? AND d=CAST(? AS BINARY) AND e>?" ++ filler ++ "';",
        P.prepare,
    );
    try std.testing.expectEqual(17, P.name.len);
    var building: Buffered = .{};
    var reading: Buffered = .{};
    try std.testing.expect(P.preparing(1, &building));
    P.buffer(&building, 3);
    try std.testing.expect(!P.preparing(1, &building));
    building.dropFrom(3);
    try std.testing.expect(P.preparing(1, &building));
    P.buffer(&building, 2);
    building.clear();
    try std.testing.expect(P.preparing(1, &building));
    P.buffer(&building, 2);
    building.dropFrom(5);
    building.sent(&reading, 1);
    try std.testing.expect(!P.preparing(1, &building) and P.preparing(2, &building));
    try std.testing.expect(reading.leads(2) and !reading.leads(3) and building.len == 0);
    const tail_execute = "EXECUTE " ++ P.name ++ " USING @r3;";
    try std.testing.expectEqual(P.prepare.len, tailPrepareLength("DO 1;" ++ tail_execute));
    try std.testing.expectEqual(0, tailPrepareLength("DO 1;"));
}

test "a connection opened on one thread and reconnected on another never reuses its generation" {
    const opened = newGeneration();
    var reconnected: u64 = 0;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(into: *u64) void {
            into.* = newGeneration();
        }
    }.run, .{&reconnected});
    thread.join();
    try std.testing.expect(reconnected != opened and reconnected != 0);
}

test "a read is prepared once it references four tables, however long or short its text" {
    const Case = struct { sql: []const u8, tables: usize };
    const long_single = "SELECT /*" ++ &@as([4096]u8, @splat('x')) ++ "*/ a FROM t WHERE b=1";
    inline for ([_]Case{
        .{ .sql = "SELECT a FROM t JOIN u ON 1 LEFT JOIN v ON 1 JOIN w ON 1", .tables = 4 },
        .{ .sql = "select a from t join u on 1", .tables = 2 },
        .{ .sql = "SELECT (SELECT x FROM u) FROM t WHERE EXISTS(SELECT 1 FROM v)", .tables = 3 },
        .{ .sql = "SELECT a FROM (SELECT b FROM t) d JOIN JSON_TABLE(?k,'$[*]' COLUMNS(i INT PATH '$')) k ON 1", .tables = 2 },
        .{ .sql = "SELECT 'FROM t JOIN u' AS label, a.xFROM_t FROM t", .tables = 1 },
        .{ .sql = long_single, .tables = 1 },
    }) |case| {
        const template: rsql.Template = .{ .parts = &.{case.sql}, .slots = &.{} };
        try std.testing.expectEqual(case.tables, comptime tableReferences(template));
        const S = struct {
            pub const kind: rsql.StatementKind = .read;
            pub const mysql = template;
        };
        try std.testing.expectEqual(case.tables >= min_table_references, comptime eligible(S));
    }
}

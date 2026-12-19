const std = @import("std");
const rsql = @import("../rsql.zig");
const literal = @import("../mysql_literal.zig");
const schema = @import("../schema.zig");
const store_slice = @import("../../store_slice.zig");
const Connection = @import("../wire/mysql_connection.zig").Connection;

// MySQL: parsing and optimizing a statement costs about its text length, and a small read gains nothing
// from preparing (experiment 12-14: a 1.2 KB read ran flat, reads of 2 KB and up 35-55% faster).
const min_text_bytes = 2048;

pub fn eligible(comptime S: type) bool {
    return S.kind == .read and textLength(S.mysql) >= min_text_bytes;
}

pub const Node = struct {
    generations: [store_slice.max_count]u64 = @splat(0),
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

    pub fn sent(self: *Buffered, reading: *Buffered, lane: usize, generation: u64) void {
        for (self.nodes[0..self.len]) |node| node.generations[lane] = generation;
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

        pub fn preparing(lane: usize, generation: u64, building: *const Buffered) bool {
            return node.generations[lane] != generation and !building.holds(&node);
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

pub fn prepareTail(connection: *Connection, tail: []const u8, lane: usize, generation: u64) void {
    var at = registry;
    while (at) |node| : (at = node.next) {
        var executes: [64]u8 = undefined;
        const listed = node.statement.?;
        const needle = std.fmt.bufPrint(&executes, "EXECUTE {s}", .{listed.name}) catch unreachable;
        if (std.mem.indexOf(u8, tail, needle) == null) continue;
        @memcpy(connection.quietStatement(listed.prepare.len), listed.prepare);
        node.generations[lane] = generation;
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

fn textLength(comptime template: rsql.Template) usize {
    var total: usize = 0;
    for (template.parts) |part| total += part.len;
    return total;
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
    const filler = "/*" ++ &@as([min_text_bytes]u8, @splat('x')) ++ "*/";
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
    try std.testing.expect(P.preparing(0, 1, &building));
    P.buffer(&building, 3);
    try std.testing.expect(!P.preparing(0, 1, &building));
    building.dropFrom(3);
    try std.testing.expect(P.preparing(0, 1, &building));
    P.buffer(&building, 2);
    building.clear();
    try std.testing.expect(P.preparing(0, 1, &building));
    P.buffer(&building, 2);
    building.dropFrom(5);
    building.sent(&reading, 0, 1);
    try std.testing.expect(!P.preparing(0, 1, &building) and P.preparing(0, 2, &building));
    try std.testing.expect(reading.leads(2) and !reading.leads(3) and building.len == 0);
    const tail_execute = "EXECUTE " ++ P.name ++ " USING @r3;";
    try std.testing.expectEqual(P.prepare.len, tailPrepareLength("DO 1;" ++ tail_execute));
    try std.testing.expectEqual(0, tailPrepareLength("DO 1;"));
}

test "B7 a prepared statement keeps a generation per lane, so alternating lanes re-prepare only the lane whose generation changed" {
    const filler = "/*" ++ &@as([min_text_bytes]u8, @splat('x')) ++ "*/";
    const S = struct {
        pub const kind: rsql.StatementKind = .read;
        pub const Args = struct {};
        pub const mysql: rsql.Template = .{ .parts = &.{"SELECT 1 " ++ filler}, .slots = &.{} };
    };
    const P = For(S);
    var building: Buffered = .{};
    var reading: Buffered = .{};
    try std.testing.expect(P.preparing(0, 1, &building) and P.preparing(1, 2, &building));
    P.buffer(&building, 1);
    building.sent(&reading, 0, 1);
    try std.testing.expect(!P.preparing(0, 1, &building) and P.preparing(1, 2, &building));
    P.buffer(&building, 2);
    building.sent(&reading, 1, 2);
    try std.testing.expect(!P.preparing(0, 1, &building) and !P.preparing(1, 2, &building));
    try std.testing.expect(P.preparing(1, 3, &building) and !P.preparing(0, 1, &building));
    P.buffer(&building, 2);
    building.sent(&reading, 1, 3);
    try std.testing.expect(!P.preparing(1, 3, &building) and !P.preparing(0, 1, &building));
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

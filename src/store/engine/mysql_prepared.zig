//! Server-side prepared statements for the MySQL Store's large reads. A pass stays one multi-statement
//! message: its body runs `EXECUTE s<hash> USING @r1,...` where it ran the read's text, and the message head
//! carries the read's values (`SET @r1=...`) and, once per connection, its `PREPARE`. The head runs first and
//! the Connection swallows its OKs, so results, the fence and commit tails are read exactly as before.
const std = @import("std");
const rsql = @import("../rsql.zig");
const literal = @import("../mysql_literal.zig");
const Connection = @import("../wire/mysql_connection.zig").Connection;

// MySQL: parsing and optimizing a statement costs about its text length, and a small read gains nothing
// from preparing (experiment 12-14: a 1.2 KB read ran flat, reads of 2 KB and up 35-55% faster).
const min_text_bytes = 2048;

pub fn eligible(comptime S: type) bool {
    return S.kind == .read and textLength(S.mysql) >= min_text_bytes;
}

/// The connection generation a statement was last prepared on. A generation names one server connection's
/// prepared set: it changes on every open and reconnect, and when a message holding a PREPARE is discarded
/// unsent. A PREPARE that fails in the head loses the connection, so a matching generation means prepared.
pub const Node = struct {
    name: []const u8,
    prepare: []const u8,
    generation: u64 = 0,
    next: ?*Node = null,
    listed: bool = false,
};

threadlocal var registry: ?*Node = null;
threadlocal var generations: u64 = 0;

pub fn newGeneration() u64 {
    generations += 1;
    return generations;
}

pub fn For(comptime S: type) type {
    comptime std.debug.assert(eligible(S));
    return struct {
        const text = preparedText(S.mysql, S.Args);
        pub const name = nameOf(text);
        pub const prepare = "PREPARE " ++ name ++ " FROM '" ++ quoted(text) ++ "';";
        threadlocal var node: Node = .{ .name = name, .prepare = prepare };

        pub fn prepared(generation: u64) bool {
            return node.generation == generation;
        }

        pub fn markPrepared(generation: u64) void {
            if (!node.listed) {
                node.listed = true;
                node.next = registry;
                registry = &node;
            }
            node.generation = generation;
        }
    };
}

/// Bytes a prepared read adds to the batch: its PREPARE when `generation` lacks it, its assignments and
/// its EXECUTE.
pub fn length(comptime S: type, args: *const S.Args, bound: literal.Bound, connection: *const Connection, generation: u64) literal.Error!usize {
    const P = For(S);
    var total: usize = if (P.prepared(generation)) 0 else P.prepare.len;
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

/// Writes a prepared read into the message: a PREPARE in the head if `generation` lacks it, one assignment
/// per slot into the head's SET, and the EXECUTE as the body statement.
pub fn write(comptime S: type, args: *const S.Args, bound: literal.Bound, connection: *Connection, generation: u64) (std.Io.Writer.Error || literal.Error)!void {
    const P = For(S);
    if (!P.prepared(generation)) {
        @memcpy(connection.quietStatement(P.prepare.len), P.prepare);
        P.markPrepared(generation);
    }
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
    try w.writeAll("EXECUTE " ++ P.name);
    for (numbers, 0..) |number, index| try w.print("{s}@r{d}", .{ if (index == 0) " USING " else ",", number });
    try w.writeByte(';');
}

/// Adds to the head a PREPARE for every statement `tail` executes, for re-sending it on a new connection.
pub fn prepareTail(connection: *Connection, tail: []const u8, generation: u64) void {
    var at = registry;
    while (at) |node| : (at = node.next) {
        var executes: [64]u8 = undefined;
        const needle = std.fmt.bufPrint(&executes, "EXECUTE {s}", .{node.name}) catch unreachable;
        if (std.mem.indexOf(u8, tail, needle) == null) continue;
        @memcpy(connection.quietStatement(node.prepare.len), node.prepare);
        node.generation = generation;
    }
}

pub fn tailPrepareLength(tail: []const u8) usize {
    var total: usize = 0;
    var at = registry;
    while (at) |node| : (at = node.next) {
        var executes: [64]u8 = undefined;
        const needle = std.fmt.bufPrint(&executes, "EXECUTE {s}", .{node.name}) catch unreachable;
        if (std.mem.indexOf(u8, tail, needle) != null) total += node.prepare.len;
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

// MySQL: the Store's sql_mode has NO_BACKSLASH_ESCAPES, so a quote is the only character a string literal escapes.
fn quoted(comptime text: []const u8) []const u8 {
    comptime {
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

test "a prepared read keeps each literal's meaning in its placeholder and quotes its text once" {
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
    try std.testing.expect(!P.prepared(1));
    P.markPrepared(1);
    try std.testing.expect(P.prepared(1));
    try std.testing.expect(!P.prepared(2));
    const tail_execute = "EXECUTE " ++ P.name ++ " USING @r3;";
    try std.testing.expectEqual(P.prepare.len, tailPrepareLength("DO 1;" ++ tail_execute));
    try std.testing.expectEqual(0, tailPrepareLength("DO 1;"));
}

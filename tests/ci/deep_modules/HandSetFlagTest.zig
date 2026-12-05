const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("Diagnostic.zig");
const Fixture = @import("Fixture.zig");
const Setters = @import("Setters.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const TestCode = @import("TestCode.zig");

const testing = std.testing;

const main_text = "const q = @import(\"q.zig\");\nconst user = @import(\"user.zig\");\n";

fn checked(arena: Allocator, entries: []const Sources.Memory.Entry) ![]const Diagnostic.Diagnostic {
    const loaded = try Fixture.load(arena, entries, "src/main.zig");
    const all = try References.collect(arena, &loaded.sources, &loaded.items);
    const refs = try TestCode.production(arena, &loaded.sources, &loaded.items, all);
    return Setters.check(arena, &loaded.sources, &loaded.items, refs, null, .flag);
}

fn fixture(arena: Allocator, members: []const u8, stmt: []const u8, in_q: usize, in_user: usize, extra: []const u8) ![]const Sources.Memory.Entry {
    var q: std.ArrayList(u8) = .empty;
    try q.print(arena, "pub const Q = struct {{\n{s}}};\n", .{members});
    for (0..in_q) |i| try q.print(arena, "pub fn w{d}(x: *Q) void {{\n    {s}\n    _ = x;\n}}\n", .{ i, stmt });
    var user: std.ArrayList(u8) = .empty;
    try user.appendSlice(arena, "const std = @import(\"std\");\nconst q = @import(\"q.zig\");\n");
    for (0..in_user) |i| try user.print(arena, "pub fn u{d}(x: *q.Q) void {{\n    {s}\n    _ = x;\n}}\n", .{ i, stmt });
    try user.appendSlice(arena, extra);
    return arena.dupe(Sources.Memory.Entry, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/q.zig", .text = q.items },
        .{ .path = "src/user.zig", .text = user.items },
    });
}

const flag = "    dirty: bool = false,\n";
const bits = "    bits: u8 = 0,\n";

fn count(arena: Allocator, entries: []const Sources.Memory.Entry) !usize {
    return (try checked(arena, entries)).len;
}

test "one function that sets a flag is a decision, two are a braid, and the report names both" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flag, "x.dirty = true;", 0, 1, "")));
    const got = try checked(a, try fixture(a, flag, "x.dirty = true;", 0, 2, ""));
    try testing.expectEqual(@as(usize, 1), got.len);
    const d = got[0];
    try testing.expectEqual(Diagnostic.Lint.@"hand-set-flag", d.lint);
    try testing.expectEqualStrings("q.Q.dirty", d.key);
    try testing.expectEqualStrings("`Q.dirty` is set by hand in 2 functions", d.message);
    try testing.expectEqual(@as(usize, 2), d.notes.len);
    try testing.expectEqualStrings("src/user.zig:4:7: `user.u0` sets `dirty`", d.notes[0]);
    try testing.expectEqualStrings("src/user.zig:8:7: `user.u1` sets `dirty`", d.notes[1]);
    try testing.expectEqual(@as(usize, 2), d.picture.spread.modules[0].count);
}

test "setting true or oring bits counts, and every other assignment does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, bits, "x.bits |= 4;", 0, 2, "")));
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, flag, "if (!x.dirty) x.dirty = true;", 0, 2, "")));
    for ([_][]const u8{ "x.dirty = false;", "x.dirty = !x.dirty;", "x.dirty = x.dirty or true;" }) |stmt| {
        try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flag, stmt, 0, 3, "")));
    }
    for ([_][]const u8{ "x.bits = 1;", "x.bits += 1;", "x.bits &= 1;", "x.bits = x.bits | 1;" }) |stmt| {
        try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, bits, stmt, 0, 3, "")));
    }
}

test "an element of an array field is not the field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flags = "    flags: [2]bool = .{ false, false },\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flags, "x.flags[0] = true;", 0, 3, "")));
}

test "a function counts once however often it sets, and setters in every file count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flag, "x.dirty = true;\n    x.dirty = true;", 0, 1, "")));
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, flag, "x.dirty = true;", 1, 1, "")));
}

test "a function that only sets the flag is no writer: its callers are" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const members = flag ++ "    pub fn mark(self: *Q) void {\n        self.dirty = true;\n    }\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, members, "x.mark();", 0, 1, "")));
    const got = try checked(a, try fixture(a, members, "x.mark();", 0, 2, ""));
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("src/user.zig:4:7: `user.u0` sets `dirty`, through `Q.mark`", got[0].notes[0]);
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, members, "const f = q.Q.mark;", 0, 2, "")));
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, members, "q.Q.mark(x);", 0, 2, "")));
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, members, "x.mark();", 0, 1, "pub fn direct(x: *q.Q) void {\n    x.dirty = true;\n    _ = x;\n}\n")));
    const busy = flag ++ bits ++ "    pub fn mark(self: *Q) void {\n        self.dirty = true;\n        self.bits = 0;\n    }\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, busy, "x.mark();", 0, 2, "")));
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, busy, "x.mark();", 0, 1, "pub fn direct(x: *q.Q) void {\n    x.dirty = true;\n    _ = x;\n}\n")));
}

test "test code holds no setters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared = "test \"t\" {\n    var v: q.Q = .{};\n    v.dirty = true;\n}\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flag, "x.dirty = true;", 0, 1, declared)));
    const helper = "pub fn rig(x: *q.Q) !void {\n    try std.testing.expect(true);\n    x.dirty = true;\n}\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, flag, "x.dirty = true;", 0, 1, helper)));
}

test "a flag inside a field's own struct type is set by hand like the owner's own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nested = "    reading: struct {\n        opening: bool = true,\n    } = .{},\n    inner: struct { dirty: bool = false } = .{},\n";
    try testing.expectEqual(@as(usize, 0), try count(a, try fixture(a, nested, "x.reading.opening = true;", 0, 1, "")));
    const got = try checked(a, try fixture(a, nested, "x.reading.opening = true;", 0, 2, ""));
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("`Q.reading.opening` is set by hand in 2 functions", got[0].message);
    try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, nested, "x.inner.dirty = true;", 0, 3, "")));
}

test "a flag counts inside every shape of field-owned struct: optional, array, slice, pointer and nested" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shapes = [_]struct { members: []const u8, stmt: []const u8 }{
        .{ .members = "    held: ?struct { dirty: bool = false } = null,\n", .stmt = "x.held.?.dirty = true;" },
        .{ .members = "    rows: [2]struct { dirty: bool = false } = undefined,\n", .stmt = "x.rows[0].dirty = true;" },
        .{ .members = "    rows: []struct { dirty: bool = false } = &.{},\n", .stmt = "x.rows[0].dirty = true;" },
        .{ .members = "    one: *struct { dirty: bool = false } = undefined,\n", .stmt = "x.one.dirty = true;" },
        .{ .members = "    outer: struct { inner: ?struct { dirty: bool = false } = null } = .{},\n", .stmt = "x.outer.inner.?.dirty = true;" },
    };
    for (shapes) |shape| {
        errdefer std.debug.print("shape: {s}", .{shape.members});
        try testing.expectEqual(@as(usize, 1), try count(a, try fixture(a, shape.members, shape.stmt, 0, 2, "")));
    }
}

const Bodies = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Fixture = @import("Fixture.zig");
const Items = @import("Items.zig");
const Sources = @import("Sources.zig");
const ItemId = Items.ItemId;
const FileId = Sources.FileId;

const none = std.math.maxInt(u32);

nodes: []const []const Ast.Node.Index,
holders: []const []const u32,
functions: []const []const u32,
tests: []const []const Test,

pub const Test = struct { decl: Ast.Node.Index, scope: ItemId };

pub fn holder(self: *const Bodies, file: FileId, token: Ast.TokenIndex) ?ItemId {
    return toItem(self.holders[@backingInt(file)][token]);
}

pub fn function(self: *const Bodies, file: FileId, node: Ast.Node.Index) ?ItemId {
    return toItem(self.functions[@backingInt(file)][@backingInt(node)]);
}

fn toItem(id: u32) ?ItemId {
    return if (id == none) null else @fromBackingInt(id);
}

const Frame = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    decl: Ast.Node.Index,
    item: u32,
    test_decl: bool,
};

pub fn collect(arena: Allocator, sources: *const Sources, items: *const Items.Items) Allocator.Error!Bodies {
    const per_file = try arena.alloc(std.ArrayList(ItemId), sources.files.len);
    for (per_file) |*list| list.* = .empty;
    for (items.list, 0..) |item, i| try per_file[@backingInt(item.file)].append(arena, @fromBackingInt(@intCast(i)));

    const lists = try arena.alloc(std.ArrayList(Ast.Node.Index), items.list.len);
    for (lists) |*list| list.* = .empty;
    const holders = try arena.alloc([]const u32, sources.files.len);
    const functions = try arena.alloc([]const u32, sources.files.len);
    const tests = try arena.alloc([]const Test, sources.files.len);
    for (sources.files, 0..) |*file, i| {
        const swept = try sweep(arena, items, &file.ast, per_file[i].items, lists);
        holders[i] = swept.holders;
        functions[i] = swept.functions;
        tests[i] = swept.tests;
    }
    const nodes = try arena.alloc([]const Ast.Node.Index, items.list.len);
    for (lists, nodes) |*list, *slot| slot.* = list.items;
    return .{ .nodes = nodes, .holders = holders, .functions = functions, .tests = tests };
}

const Sweep = struct { holders: []const u32, functions: []const u32, tests: []const Test };

fn sweep(arena: Allocator, items: *const Items.Items, ast: *const Ast, file_items: []const ItemId, lists: []std.ArrayList(Ast.Node.Index)) Allocator.Error!Sweep {
    const token_count = ast.tokens.len;
    var frames: std.ArrayList(Frame) = .empty;
    var declared: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (file_items) |id| {
        const item = items.get(id);
        try declared.put(arena, item.decl, {});
        const is_file = item.parent == null;
        try frames.append(arena, .{
            .first = if (is_file) 0 else ast.firstToken(item.decl),
            .last = if (is_file) @intCast(token_count - 1) else ast.lastToken(item.decl),
            .decl = item.decl,
            .item = @backingInt(id),
            .test_decl = false,
        });
    }
    for (0..ast.nodes.len) |i| {
        const node = nodeAt(i);
        const tag = ast.nodeTag(node);
        if (tag != .fn_decl and tag != .test_decl) continue;
        if (declared.contains(node)) continue;
        try frames.append(arena, .{
            .first = ast.firstToken(node),
            .last = ast.lastToken(node),
            .decl = node,
            .item = none,
            .test_decl = tag == .test_decl,
        });
    }
    std.mem.sort(Frame, frames.items, {}, frameBefore);

    const owner = try arena.alloc(u32, token_count);
    @memset(owner, 0);
    const holds = try arena.alloc(u32, frames.items.len);
    var tests: std.ArrayList(Test) = .empty;
    for (frames.items, 0..) |frame, i| {
        const parent = owner[frame.first];
        holds[i] = if (frame.test_decl) none else if (frame.item != none) frame.item else holds[parent];
        if (frame.test_decl and holds[parent] != none) try tests.append(arena, .{ .decl = frame.decl, .scope = @fromBackingInt(holds[parent]) });
        @memset(owner[frame.first .. frame.last + 1], @as(u32, @intCast(i)));
    }

    const holders = try arena.alloc(u32, token_count);
    for (owner, holders) |frame_index, *slot| slot.* = holds[frame_index];

    const functions = try arena.alloc(u32, ast.nodes.len);
    for (0..ast.nodes.len) |i| {
        const node = nodeAt(i);
        const frame = frames.items[owner[ast.firstToken(node)]];
        const is_function = frame.item != none and items.list[frame.item].kind == .function and frame.decl != node;
        functions[i] = if (is_function) frame.item else none;
        if (is_function) try lists[frame.item].append(arena, node);
    }
    return .{ .holders = holders, .functions = functions, .tests = tests.items };
}

fn frameBefore(_: void, a: Frame, b: Frame) bool {
    if (a.first != b.first) return a.first < b.first;
    return a.last > b.last;
}

fn nodeAt(i: usize) Ast.Node.Index {
    return @fromBackingInt(@intCast(i));
}

const testing = std.testing;

const fixture =
    \\pub fn outer() u8 {
    \\    const v: u8 = 1;
    \\    const g = struct { fn nested() u8 { return 2; } }.nested;
    \\    return v + g();
    \\}
    \\test "t" {
    \\    _ = 3;
    \\}
    \\
;

fn tokenWith(ast: *const Ast, text: []const u8) Ast.TokenIndex {
    for (0..ast.tokens.len) |i| {
        if (std.mem.eql(u8, ast.tokenSlice(@intCast(i)), text)) return @intCast(i);
    }
    unreachable;
}

test "each token is held by its innermost item; tests hold nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = fixture }}, "src/main.zig");
    const bodies = try collect(a, &loaded.sources, &loaded.items);
    const file = loaded.file("src/main.zig");
    const ast = &loaded.sources.files[@backingInt(file)].ast;
    const outer = loaded.item("src/main.zig", "outer");

    try testing.expectEqual(outer, bodies.holder(file, tokenWith(ast, "1")).?);
    try testing.expectEqual(outer, bodies.holder(file, tokenWith(ast, "2")).?);
    try testing.expectEqual(@as(?ItemId, null), bodies.holder(file, tokenWith(ast, "3")));
}

test "a function's nodes exclude the nested function and include its locals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = fixture }}, "src/main.zig");
    const bodies = try collect(a, &loaded.sources, &loaded.items);
    const file = loaded.file("src/main.zig");
    const ast = &loaded.sources.files[@backingInt(file)].ast;
    const outer = loaded.item("src/main.zig", "outer");
    var locals: usize = 0;
    for (bodies.nodes[@backingInt(outer)]) |node| {
        try testing.expect(ast.nodeTag(node) != .fn_decl);
        switch (ast.nodeTag(node)) {
            .local_var_decl, .simple_var_decl, .aligned_var_decl => locals += 1,
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), locals);
}

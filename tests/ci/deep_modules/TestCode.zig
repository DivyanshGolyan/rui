const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Bodies = @import("Bodies.zig");
const Imports = @import("Imports.zig");
const Names = @import("Names.zig");
const syntax = @import("ItemSyntax.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");

pub fn production(arena: Allocator, marked: []const bool, refs: []const References.Reference) Allocator.Error![]const References.Reference {
    var kept: std.ArrayList(References.Reference) = .empty;
    for (refs) |reference| {
        if (!marked[@backingInt(reference.holder)]) try kept.append(arena, reference);
    }
    return kept.items;
}

pub fn reachedOnlyFromTests(arena: Allocator, sources: *const Sources, items: *const Items.Items, bodies: *const Bodies, named: []const bool, refs: []const References.Reference) Allocator.Error![]bool {
    const only = try arena.dupe(bool, named);
    const from_tests = try References.fromTests(arena, sources, items, bodies);
    for (from_tests) |reference| only[@backingInt(reference.item)] = true;
    var changed = true;
    while (changed) {
        changed = false;
        for (refs) |reference| {
            if (!only[@backingInt(reference.holder)] or only[@backingInt(reference.item)]) continue;
            only[@backingInt(reference.item)] = true;
            changed = true;
        }
    }
    for (items.list, only, named) |item, *flag, testing_named| {
        if (!testing_named and !holdsCode(item.kind)) flag.* = false;
    }
    const unresolved = try unresolvedMembers(arena, sources, bodies, refs, from_tests);
    changed = true;
    while (changed) {
        changed = false;
        for (refs) |reference| {
            const item = @backingInt(reference.item);
            if (!only[item] or named[item] or only[@backingInt(reference.holder)]) continue;
            only[item] = false;
            changed = true;
        }
        for (items.list, only, named) |item, *flag, testing_named| {
            if (!flag.* or testing_named) continue;
            const holders = unresolved.get(item.name) orelse continue;
            for (holders.items) |holder| {
                if (only[@backingInt(holder)]) continue;
                flag.* = false;
                changed = true;
                break;
            }
        }
    }
    return only;
}

fn unresolvedMembers(arena: Allocator, sources: *const Sources, bodies: *const Bodies, refs: []const References.Reference, from_tests: []const References.Reference) Allocator.Error!std.StringHashMapUnmanaged(std.ArrayList(Items.ItemId)) {
    var resolved: std.AutoHashMapUnmanaged(struct { Sources.FileId, std.zig.Ast.TokenIndex }, void) = .empty;
    for (refs) |reference| try resolved.put(arena, .{ reference.file, reference.token }, {});
    for (from_tests) |reference| try resolved.put(arena, .{ reference.file, reference.token }, {});
    var found: std.StringHashMapUnmanaged(std.ArrayList(Items.ItemId)) = .empty;
    for (sources.files, 0..) |*file, index| {
        const id: Sources.FileId = @fromBackingInt(@intCast(index));
        const ast = &file.ast;
        for (1..ast.tokens.len) |at| {
            const token: std.zig.Ast.TokenIndex = @intCast(at);
            if (ast.tokenTag(token) != .identifier or ast.tokenTag(token - 1) != .period) continue;
            if (token + 1 < ast.tokens.len and ast.tokenTag(token + 1) == .equal) continue;
            const holder = bodies.holder(id, token) orelse continue;
            if (resolved.contains(.{ id, token })) continue;
            const entry = try found.getOrPut(arena, ast.tokenSlice(token));
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(arena, holder);
        }
    }
    return found;
}

fn holdsCode(kind: Items.Kind) bool {
    return switch (kind) {
        .function, .constant, .alias => true,
        .type, .namespace, .field => false,
    };
}

pub fn direct(arena: Allocator, sources: *const Sources, items: *const Items.Items, bodies: *const Bodies) Allocator.Error![]const bool {
    const marked = try arena.alloc(bool, items.list.len);
    @memset(marked, false);
    for (sources.files, 0..) |*file, i| {
        const id: Sources.FileId = @fromBackingInt(@intCast(i));
        const ast = &file.ast;
        for (0..ast.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const token = syntax.calleeToken(ast, node) orelse continue;
            if (!std.mem.eql(u8, ast.tokenSlice(token), "testing")) continue;
            const holder = bodies.holder(id, token) orelse continue;
            if (marked[@backingInt(holder)] or items.get(holder).kind != .function) continue;
            const access = unalias(ast, items, bodies, id, node);
            if (ast.nodeTag(access) != .field_access) continue;
            const base, const field = ast.nodeData(access).node_and_token;
            if (!std.mem.eql(u8, ast.tokenSlice(field), "testing")) continue;
            const root = unalias(ast, items, bodies, id, base);
            if (!syntax.isBuiltinNamed(ast, root, "@import")) continue;
            const name = Imports.literalArgument(ast, root) orelse continue;
            marked[@backingInt(holder)] = std.mem.eql(u8, name, "std");
        }
    }
    return marked;
}

fn unalias(ast: *const Ast, items: *const Items.Items, bodies: *const Bodies, file: Sources.FileId, expression: Ast.Node.Index) Ast.Node.Index {
    const node = syntax.ungroup(ast, expression);
    if (ast.nodeTag(node) != .identifier) return node;
    const token = ast.nodeMainToken(node);
    const holder = bodies.holder(file, token) orelse return node;
    return Names.aliasValue(items, ast, holder, token) orelse node;
}

const testing = std.testing;
const FieldLeak = @import("FieldLeak.zig");
const Fixture = @import("Fixture.zig");
const Graph = @import("Graph.zig");
const Wrappers = @import("Wrappers.zig");

const q_text = "pub const Q = struct {\n    items: u8,\n    head: u8,\n    pub fn full(self: *Q) u8 {\n        self.head += 1;\n        return self.items;\n    }\n};\n";

fn leaks(arena: Allocator, user: []const u8) !usize {
    const loaded = try Fixture.load(arena, &.{
        .{ .path = "src/main.zig", .text = "const q = @import(\"q.zig\");\nconst user = @import(\"user.zig\");\n" },
        .{ .path = "src/q.zig", .text = q_text },
        .{ .path = "src/user.zig", .text = user },
    }, "src/main.zig");
    const kept = try loaded.production(arena);
    var wrappers = try Wrappers.find(arena, &loaded.items, &loaded.sources, kept);
    const graph = try Graph.build(arena, &loaded.items, kept, &wrappers);
    return (try FieldLeak.check(arena, &loaded.sources, &loaded.items, kept, &graph, null)).len;
}

const q_import = "const q = @import(\"q.zig\");\n";
const header = "const std = @import(\"std\");\n" ++ q_import;

test "a helper that names std.testing is test code, and what it calls is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), try leaks(a, header ++ "pub fn stage(x: *q.Q) !void {\n    try std.testing.expect(true);\n    x.items = 1;\n}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn stage(x: *q.Q) !void {\n    try std.testing.expect(true);\n    set(x);\n}\nfn set(x: *q.Q) void {\n    x.items = 1;\n}\n"));
}

test "a parameter, field or function named testing is not std.testing, an aliased one is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn run(testing: bool, x: *q.Q) void {\n    if (testing) x.items = 1;\n}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn run(x: *q.Q, o: anytype) void {\n    if (o.testing) x.items = 1;\n}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn run(x: *q.Q, o: anytype) void {\n    if (o.std.testing) x.items = 1;\n}\n"));
    try testing.expectEqual(@as(usize, 0), try leaks(a, header ++ "const testing = std.testing;\npub fn stage(x: *q.Q) !void {\n    try testing.expect(true);\n    x.items = 1;\n}\n"));
}

test "a parameter named std holds data, including inside a nested function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++ "pub fn run(x: *q.Q, std: anytype) void {\n    if (std.testing) x.items = 1;\n}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++
        \\pub fn run() void {
        \\    const Local = struct {
        \\        fn write(x: *q.Q, std: anytype) void {
        \\            if (std.testing) x.items = 1;
        \\        }
        \\    };
        \\    _ = Local;
        \\}
    ));
}

test "the testing alias follows the import through grouping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const writer = "pub fn run(x: *q.Q) void {\n    _ = testing;\n    x.items = 1;\n}\n";
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++ "const std = struct { const testing = true; };\nconst testing = std.testing;\n" ++ writer));
    try testing.expectEqual(@as(usize, 0), try leaks(a, header ++ "const testing = (std).testing;\n" ++ writer));
}

test "a member declaration does not use testing, but a field type or expression can" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = q_import ++ "const testing = @import(\"std\").testing;\npub fn run(x: *q.Q) !void {\n    const Stage = ";
    const finish = ";\n    _ = Stage;\n    x.items = 1;\n}\n";
    for ([_][]const u8{ "enum { testing, done }", "enum(u8) { testing = 1, done }", "union(enum) { testing, done: u8 }", "struct { testing: bool }" }) |decl| {
        try testing.expectEqual(@as(usize, 1), try leaks(a, try std.mem.concat(a, u8, &.{ start, decl, finish })));
    }
    try testing.expectEqual(@as(usize, 0), try leaks(a, start ++ "struct { testing, u8 }" ++ finish));
    try testing.expectEqual(@as(usize, 0), try leaks(a, start ++ "enum { testing, done };\n    try testing.expect(true)" ++ finish));
}

test "an import chain uses each alias's declaration scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const imported = q_import ++ "const lib = @import(\"std\");\n";
    const use = "try std.testing.expect(true); x.items = 1; }\n";
    try testing.expectEqual(@as(usize, 0), try leaks(a, imported ++ "const std = lib;\npub fn run(x: *q.Q, lib: anytype) !void { " ++ use));
    try testing.expectEqual(@as(usize, 0), try leaks(a, imported ++ "pub fn run(x: *q.Q) !void { const inner = lib; { const std = (inner); " ++ use ++ "}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, imported ++ "pub fn run(x: *q.Q, lib: anytype) !void { const std = lib; " ++ use));
}

test "cyclic aliases do not prove a testing import" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const writer = "pub fn run(x: *q.Q) void { _ = std.testing; x.items = 1; }\n";
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++ "const std = std;\n" ++ writer));
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++ "const std = lib;\nconst lib = std;\n" ++ writer));
}

test "an explicit type annotation preserves file and local testing imports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const imported = "const std: type = @import(\"std\");\n";
    const writer = "pub fn run(x: *q.Q) !void {\n";
    const use = "try std.testing.expect(true); x.items = 1; }\n";
    try testing.expectEqual(@as(usize, 0), try leaks(a, q_import ++ imported ++ writer ++ use));
    try testing.expectEqual(@as(usize, 0), try leaks(a, q_import ++ writer ++ imported ++ use));
    try testing.expectEqual(@as(usize, 0), try leaks(a, q_import ++ imported ++ "const lib: type = std; const testing: type = lib.testing;\n" ++ writer ++ "try testing.expect(true); x.items = 1; }\n"));
}

test "a data binding hides an outer testing import only in its scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = header ++ "pub fn run(x: *q.Q, data: Data) void {\n";
    const finish = "x.items = 1; }\n";
    try testing.expectEqual(@as(usize, 1), try leaks(a, start ++ "const std: Data = data; _ = std.testing; " ++ finish));
    try testing.expectEqual(@as(usize, 1), try leaks(a, start ++ "const Box = struct { fn inspect(std: anytype) bool { return std.testing; } }; _ = Box; " ++ finish));
    try testing.expectEqual(@as(usize, 0), try leaks(a, start ++ "{ const std: Data = data; _ = std; } _ = std.testing; " ++ finish));
}

test "a test declaration nested in a production function does not make it test code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn run(x: *q.Q) void {\n    const Local = struct {\n        test \"check\" {\n            try std.testing.expect(true);\n        }\n    };\n    _ = Local;\n    x.items = 1;\n}\n"));
}

test "a helper a test declaration calls, and a function nobody calls, stay production" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "fn set(x: *q.Q) void {\n    x.items = 1;\n}\ntest \"t\" {\n    var v: q.Q = undefined;\n    set(&v);\n}\n"));
    try testing.expectEqual(@as(usize, 1), try leaks(a, header ++ "pub fn orphan(x: *q.Q) void {\n    x.items = 1;\n}\n"));
}

test "a local container's testing aliases belong to its own declaration scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = q_import ++
        \\pub fn run(x: *q.Q) void {
        \\    const Local = struct {
        \\        fn check() !void { try std.testing.expect(true); }
        \\        const std = lib;
        \\        const lib =
    ;
    const finish = "; }; _ = Local; x.items = 1; }\n";
    try testing.expectEqual(@as(usize, 0), try leaks(a, start ++ " @import(\"std\")" ++ finish));
    try testing.expectEqual(@as(usize, 1), try leaks(a, start ++ " @import(\"other\")" ++ finish));
}

test "a mutable path keeps its production writes and cannot prove a testing import" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++
        \\const seed: q.Q = undefined;
        \\var value = seed;
        \\pub fn run() void { value.items = 1; }
    ));
    try testing.expectEqual(@as(usize, 1), try leaks(a, q_import ++
        \\var std = @import("std");
        \\pub fn run(x: *q.Q) void { _ = std.testing; x.items = 1; }
    ));
}

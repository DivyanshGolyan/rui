const std = @import("std");
const Allocator = std.mem.Allocator;
const Bodies = @import("Bodies.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");

pub fn production(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference) Allocator.Error![]const References.Reference {
    const bodies = try Bodies.collect(arena, sources, items);
    const marked = try mark(arena, sources, items, &bodies);
    var kept: std.ArrayList(References.Reference) = .empty;
    for (refs) |reference| {
        if (!marked[@backingInt(reference.holder)]) try kept.append(arena, reference);
    }
    return kept.items;
}

pub fn reachedOnlyFromTests(arena: Allocator, sources: *const Sources, items: *const Items.Items, refs: []const References.Reference) Allocator.Error![]bool {
    const bodies = try Bodies.collect(arena, sources, items);
    const named = try mark(arena, sources, items, &bodies);
    const only = try arena.dupe(bool, named);
    const from_tests = try References.fromTests(arena, sources, items);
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
    const unresolved = try unresolvedMembers(arena, sources, &bodies, refs, from_tests);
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

fn namesStdTesting(ast: *const std.zig.Ast, items: *const Items.Items, bodies: *const Bodies, function: Items.Item, id: Items.ItemId) bool {
    const aliased = fileAliasesTesting(ast, items, function);
    var token = ast.firstToken(function.decl);
    const last = ast.lastToken(function.decl);
    while (token <= last) : (token += 1) {
        if (ast.tokenTag(token) != .identifier or !std.mem.eql(u8, ast.tokenSlice(token), "testing")) continue;
        if (bodies.holder(function.file, token) != id) continue;
        if (token >= 2 and ast.tokenTag(token - 1) == .period) {
            if (ast.tokenTag(token - 2) == .identifier and std.mem.eql(u8, ast.tokenSlice(token - 2), "std")) return true;
            continue;
        }
        const declared = token + 1 <= last and ast.tokenTag(token + 1) == .colon;
        const named = token >= 1 and (ast.tokenTag(token - 1) == .keyword_fn or ast.tokenTag(token - 1) == .keyword_const or ast.tokenTag(token - 1) == .keyword_var);
        if (aliased and !declared and !named) return true;
    }
    return false;
}

fn fileAliasesTesting(ast: *const std.zig.Ast, items: *const Items.Items, function: Items.Item) bool {
    const file_item = items.files[@backingInt(function.file)];
    const found = Items.lookup(items, file_item, "testing") orelse return false;
    const alias = items.get(found);
    if (alias.kind != .alias) return false;
    return std.mem.eql(u8, ast.getNodeSource(alias.alias_of orelse return false), "std.testing");
}

fn mark(arena: Allocator, sources: *const Sources, items: *const Items.Items, bodies: *const Bodies) Allocator.Error![]bool {
    const marked = try arena.alloc(bool, items.list.len);
    for (items.list, marked, 0..) |item, *flag, index| {
        flag.* = false;
        if (item.kind != .function) continue;
        const ast = &sources.files[@backingInt(item.file)].ast;
        flag.* = namesStdTesting(ast, items, bodies, item, @fromBackingInt(@intCast(index)));
    }
    return marked;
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
    const refs = try References.collect(arena, &loaded.sources, &loaded.items);
    const kept = try production(arena, &loaded.sources, &loaded.items, refs);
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

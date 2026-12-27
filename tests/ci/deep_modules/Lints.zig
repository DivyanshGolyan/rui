const std = @import("std");
const Allocator = std.mem.Allocator;
const Bodies = @import("Bodies.zig");
const Sources = @import("Sources.zig");
const Items = @import("Items.zig");
const Diagnostic = @import("Diagnostic.zig");
const FieldLeak = @import("FieldLeak.zig");
const Graph = @import("Graph.zig");
const Setters = @import("Setters.zig");
const ModuleCycle = @import("ModuleCycle.zig");
const References = @import("References.zig");
const Roles = @import("Roles.zig");
const Shell = @import("Shell.zig");
const ShellDecision = @import("ShellDecision.zig");
const Shallow = @import("Shallow.zig");
const Tangle = @import("Tangle.zig");
const TestCode = @import("TestCode.zig");
const Wrappers = @import("Wrappers.zig");

pub fn run(arena: Allocator, sources: *const Sources, items: *const Items.Items, roles: *const Roles.Roles, scope: ?Sources.NodeId) Allocator.Error![]Diagnostic.Diagnostic {
    const bodies = try Bodies.collect(arena, sources, items);
    const direct = try TestCode.direct(arena, sources, items, &bodies);
    const all = try References.collect(arena, sources, items, &bodies);
    const refs = try TestCode.production(arena, direct, all);
    var wrappers = try Wrappers.find(arena, items, sources, refs);
    const graph = try Graph.build(arena, items, refs, &wrappers);
    var found: std.ArrayList(Diagnostic.Diagnostic) = .empty;
    try found.appendSlice(arena, try ModuleCycle.check(arena, sources, items, refs, scope));
    try found.appendSlice(arena, try Tangle.check(arena, sources, items, refs, &graph, scope));
    try found.appendSlice(arena, try FieldLeak.check(arena, sources, items, refs, &graph, scope));
    try found.appendSlice(arena, try Setters.check(arena, sources, items, refs, scope, .flag));
    try found.appendSlice(arena, try Setters.check(arena, sources, items, refs, scope, .state));
    try found.appendSlice(arena, try Shallow.check(arena, sources, items, refs, &graph, &wrappers, scope));
    try found.appendSlice(arena, try Shell.state(arena, sources, items, refs, roles, scope));
    try found.appendSlice(arena, try Shell.read(arena, sources, items, refs, roles, scope));
    const only = try TestCode.reachedOnlyFromTests(arena, sources, items, &bodies, direct, all);
    try found.appendSlice(arena, try ShellDecision.check(arena, sources, items, &bodies, refs, only, scope, ShellDecision.most_decisions));
    return sorted(arena, found.items);
}

pub fn sorted(arena: Allocator, found: []const Diagnostic.Diagnostic) Allocator.Error![]Diagnostic.Diagnostic {
    const copy = try arena.dupe(Diagnostic.Diagnostic, found);
    std.mem.sort(Diagnostic.Diagnostic, copy, {}, lessThan);
    return copy;
}

fn lessThan(_: void, a: Diagnostic.Diagnostic, b: Diagnostic.Diagnostic) bool {
    if (a.lint != b.lint) return @backingInt(a.lint) < @backingInt(b.lint);
    return std.mem.lessThan(u8, a.key, b.key);
}

const testing = std.testing;

fn diagnostic(lint: Diagnostic.Lint, key: []const u8) Diagnostic.Diagnostic {
    return .{ .lint = lint, .key = key, .message = "", .location = null, .notes = &.{}, .picture = .{ .lists = .{ .shown = 0, .hidden = 0, .lists = &.{} } } };
}

test "sorted orders by lint declaration order, then by key" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = [_]Diagnostic.Diagnostic{
        diagnostic(.@"shallow-module", "store/wire"),
        diagnostic(.tangle, "Overview"),
        diagnostic(.@"module-cycle", "store,session_host"),
        diagnostic(.@"module-cycle", "a,b"),
    };
    const got = try sorted(arena, &found);
    try testing.expectEqual(found.len, got.len);
    const want = [_]struct { lint: Diagnostic.Lint, key: []const u8 }{
        .{ .lint = .@"module-cycle", .key = "a,b" },
        .{ .lint = .@"module-cycle", .key = "store,session_host" },
        .{ .lint = .tangle, .key = "Overview" },
        .{ .lint = .@"shallow-module", .key = "store/wire" },
    };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |expected, actual| {
        try testing.expectEqual(expected.lint, actual.lint);
        try testing.expectEqualStrings(expected.key, actual.key);
    }
}

test "sorted of nothing is nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(@as(usize, 0), (try sorted(arena_state.allocator(), &.{})).len);
}

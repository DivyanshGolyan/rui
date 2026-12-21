const std = @import("std");
const Ast = std.zig.Ast;
const Fixture = @import("Fixture.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const ItemId = Items.ItemId;
const Access = References.Access;
const testing = std.testing;

const holder_source =
    \\const Holder = struct { f: u8, g: u8 };
    \\fn g(x: Holder, v: u8, i: usize, a: usize, b: usize, f: anytype) void {
    \\    {STMT}
    \\}
    \\
;

const Row = struct { stmt: []const u8, expect: Access };

const rows = [_]Row{
    .{ .stmt = "x.f = v;", .expect = .assign },
    .{ .stmt = "x.f += 1;", .expect = .assign },
    .{ .stmt = "x.f.g = v;", .expect = .assign },
    .{ .stmt = "x.f[i] = v;", .expect = .assign },
    .{ .stmt = "x.f[i] += 1;", .expect = .assign },
    .{ .stmt = "x.f.g[i] = v;", .expect = .assign },
    .{ .stmt = "_ = x.f[i];", .expect = .reach },
    .{ .stmt = "_ = x.f[a..b];", .expect = .reach },
    .{ .stmt = "_ = &x.f;", .expect = .borrow },
    .{ .stmt = "_ = &x.f.g;", .expect = .borrow },
    .{ .stmt = "x.f.m();", .expect = .call },
    .{ .stmt = "x.f.g.m();", .expect = .call },
    .{ .stmt = "_ = x.f;", .expect = .copy },
    .{ .stmt = "_ = x.f.g;", .expect = .copy },
    .{ .stmt = "f(x.f);", .expect = .copy },
    .{ .stmt = "x.f.* = v;", .expect = .assign },
};

fn accessIn(tree: *const Ast, field: Ast.Node.Index) Access {
    var found: Access = .copy;
    for (0..tree.nodes.len) |i| {
        const context: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const access = References.classify(tree, context, field);
        if (access != .copy) found = access;
    }
    return found;
}

fn fieldNode(tree: *const Ast) ?Ast.Node.Index {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .field_access) continue;
        const base, const name = tree.nodeData(node).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(name), "f")) continue;
        if (tree.nodeTag(base) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(base)), "x")) return node;
    }
    return null;
}

test "classify gives each place form its access, and copy when the place is only read" {
    for (rows) |row| {
        errdefer std.debug.print("statement: {s}\n", .{row.stmt});
        const replaced = try std.mem.replaceOwned(u8, testing.allocator, holder_source, "{STMT}", row.stmt);
        defer testing.allocator.free(replaced);
        const with_stmt = try std.fmt.allocPrintSentinel(testing.allocator, "{s}", .{replaced}, 0);
        defer testing.allocator.free(with_stmt);
        var tree = try Ast.parse(testing.allocator, with_stmt, .{});
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), tree.errors.len);
        const field = fieldNode(&tree) orelse return error.TestNoField;
        try testing.expectEqual(row.expect, accessIn(&tree, field));
    }
}

const main_source =
    \\const a = @import("a.zig");
    \\pub const Probe = struct { q: u8 };
    \\pub const Cell = struct {
    \\    n: u8,
    \\    list: [4]u8,
    \\    pub fn bump(self: *Cell) void { self.n += 1; }
    \\    pub fn read(self: *const Cell) u8 { return self.n; }
    \\};
    \\pub fn g(c: *Cell, t: a.Thing) void { c.bump(); _ = t; }
    \\pub fn h(v: anytype) void { _ = v.count; v.bump(); }
    \\pub fn idx(c: *Cell) void { c.list[0] = 1; }
    \\pub fn ptr(c: *Cell) *u8 { return &c.n; }
    \\pub fn lit() Cell { return .{ .n = 1, .list = undefined }; }
    \\pub fn decl() void { const c: Cell = .{ .n = 2, .list = undefined }; _ = c; }
    \\test "t" { var p: Probe = undefined; _ = p.q; }
    \\
;

const a_source = "pub const Thing = struct { n: u8 };\n";

fn load(arena: std.mem.Allocator) !Fixture.Loaded {
    return Fixture.load(arena, &.{
        .{ .path = "src/main.zig", .text = main_source },
        .{ .path = "src/a.zig", .text = a_source },
    }, "src/main.zig");
}

fn accessOf(refs: []const References.Reference, item: ItemId, holder: ItemId) ?Access {
    for (refs) |ref| {
        if (ref.item == item and ref.holder == holder) return ref.access;
    }
    return null;
}

test "collect finds decls across files, methods on typed params, field writes through self, and literal fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try load(a);
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const thing = loaded.item("src/a.zig", "Thing");
    const bump = loaded.item("src/main.zig", "Cell.bump");
    const n = loaded.item("src/main.zig", "Cell.n");
    const list = loaded.item("src/main.zig", "Cell.list");
    const cell = loaded.item("src/main.zig", "Cell");

    try testing.expectEqual(Access.copy, accessOf(refs, thing, loaded.item("src/main.zig", "g")).?);
    try testing.expectEqual(Access.copy, accessOf(refs, bump, loaded.item("src/main.zig", "g")).?);
    try testing.expectEqual(Access.assign, accessOf(refs, n, bump).?);
    try testing.expectEqual(Access.copy, accessOf(refs, n, loaded.item("src/main.zig", "Cell.read")).?);
    try testing.expectEqual(Access.assign, accessOf(refs, list, loaded.item("src/main.zig", "idx")).?);
    try testing.expectEqual(Access.borrow, accessOf(refs, n, loaded.item("src/main.zig", "ptr")).?);
    try testing.expectEqual(Access.copy, accessOf(refs, n, loaded.item("src/main.zig", "lit")).?);
    try testing.expectEqual(Access.copy, accessOf(refs, list, loaded.item("src/main.zig", "decl")).?);
    try testing.expectEqual(Access.copy, accessOf(refs, cell, loaded.item("src/main.zig", "decl")).?);
}

test "references in test blocks and receivers of unknown type record nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try load(a);
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const probe = loaded.item("src/main.zig", "Probe");
    const probe_q = loaded.item("src/main.zig", "Probe.q");
    for (refs) |ref| {
        try testing.expect(ref.item != probe);
        try testing.expect(ref.item != probe_q);
    }
    const h = loaded.item("src/main.zig", "h");
    for (refs) |ref| try testing.expect(ref.holder != h);
}

test "a reference is held by the innermost item and comes from its file's module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try load(a);
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const bump = loaded.item("src/main.zig", "Cell.bump");
    for (refs) |ref| {
        if (ref.item != loaded.item("src/main.zig", "Cell.n") or ref.holder != bump) continue;
        try testing.expectEqual(loaded.file("src/main.zig"), ref.file);
        try testing.expectEqual(loaded.sources.files[@backingInt(ref.file)].node, ref.from);
        return;
    }
    return error.TestNoReference;
}

const nested_source =
    \\pub const Cell = struct { n: u8, pub fn bump(self: *Cell) void { self.n += 1; } };
    \\pub fn outer(raw: *anyopaque) u8 {
    \\    _ = raw;
    \\    const Local = struct {
    \\        fn read(c: *Cell) u8 {
    \\            const alias = c;
    \\            return alias.n;
    \\        }
    \\    };
    \\    return Local.read(undefined);
    \\}
    \\
;

test "a function nested in a function body binds its params and locals in the holder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = nested_source }}, "src/main.zig");
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const n = loaded.item("src/main.zig", "Cell.n");
    try testing.expectEqual(Access.copy, accessOf(refs, n, loaded.item("src/main.zig", "outer")).?);
}

const anytype_source =
    \\pub const Cell = struct { n: u8 };
    \\pub fn show(v: anytype) u8 { return v.n; }
    \\pub fn a(c: *Cell) u8 { return show(c) + show(c); }
    \\pub fn other(v: anytype) u8 { return v.n; }
    \\pub fn c1(c: *Cell) u8 { return other(c); }
    \\pub fn c2(c: Cell) u8 { return other(c); }
    \\pub fn esc(v: anytype) u8 { return v.n; }
    \\pub fn c3(c: *Cell) u8 { return esc(c); }
    \\pub const cb = esc;
    \\
;

test "an anytype parameter takes the one type its production calls agree on, and stays unknown otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = anytype_source }}, "src/main.zig");
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const n = loaded.item("src/main.zig", "Cell.n");
    try testing.expectEqual(Access.copy, accessOf(refs, n, loaded.item("src/main.zig", "show")).?);
    for (refs) |ref| {
        try testing.expect(ref.holder != loaded.item("src/main.zig", "other"));
        try testing.expect(ref.holder != loaded.item("src/main.zig", "esc"));
    }
}

const member_source =
    \\pub fn begin() void {}
    \\pub const Thing = struct { n: u8 };
    \\pub const Step = enum { begin, commit };
    \\pub const Event = union(enum) { begin: u8, commit };
    \\pub const Wrap = struct { Thing };
    \\
;

fn hasRef(refs: []const References.Reference, item: ItemId) bool {
    for (refs) |ref| {
        if (ref.item == item) return true;
    }
    return false;
}

test "an enum member named like a function in the same file is not a use of that function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = member_source }}, "src/main.zig");
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const begin = loaded.item("src/main.zig", "begin");
    try testing.expect(!hasRef(refs, begin));
}

test "a tuple struct's field type is still a use" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = member_source }}, "src/main.zig");
    const refs = try References.collect(a, &loaded.sources, &loaded.items);

    const thing = loaded.item("src/main.zig", "Thing");
    try testing.expect(hasRef(refs, thing));
}

const alias_main_source =
    \\const ns = @import("other.zig");
    \\pub fn body(thing: ns.Thing, y: u8) void {
    \\    {STMT}
    \\}
    \\
;

const alias_other_source =
    \\pub const Thing = struct {
    \\    pub const Inner = struct {};
    \\    pub fn method() void {}
    \\    pub fn count() u8 { return 1; }
    \\};
    \\
;

const AliasRow = struct { stmt: []const u8, item: []const u8, hit: bool };

const alias_rows = [_]AliasRow{
    .{ .stmt = "const T = ns.Thing; _ = T;", .item = "Thing", .hit = true },
    .{ .stmt = "const T = ns.Thing; T.method();", .item = "Thing.method", .hit = true },
    .{ .stmt = "const T = ns.Thing; var v: T.Inner = undefined; _ = &v;", .item = "Thing.Inner", .hit = true },
    .{ .stmt = "const T = ns.Thing; const U = T; U.method();", .item = "Thing.method", .hit = true },
    .{ .stmt = "{ const T = ns.Thing; _ = T; } T.method();", .item = "Thing.method", .hit = false },
    .{ .stmt = "const m = @import(\"other.zig\").Thing; m.method();", .item = "Thing.method", .hit = true },
    .{ .stmt = "const n = thing.count(); _ = n.method;", .item = "Thing.method", .hit = false },
    .{ .stmt = "const x: u8 = ns.Thing; _ = x.method;", .item = "Thing.method", .hit = false },
};

test "a function-local alias refers to what its path names" {
    for (alias_rows) |row| {
        errdefer std.debug.print("statement: {s}\n", .{row.stmt});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.mem.replaceOwned(u8, a, alias_main_source, "{STMT}", row.stmt);
        const loaded = try Fixture.load(a, &.{
            .{ .path = "src/main.zig", .text = text },
            .{ .path = "src/other.zig", .text = alias_other_source },
        }, "src/main.zig");
        const refs = try References.collect(a, &loaded.sources, &loaded.items);
        const item = loaded.item("src/other.zig", row.item);
        const body = loaded.item("src/main.zig", "body");
        try testing.expectEqual(row.hit, accessOf(refs, item, body) != null);
    }
}

const receiver_source =
    \\pub const Input = struct { flag: bool };
    \\pub const Worker = struct {
    \\    n: u8,
    \\    pub fn consume(self: Worker, input: Input) void { _ = self; _ = input; }
    \\    pub fn make(input: Input) Worker { _ = input; return .{ .n = 0 }; }
    \\    pub fn feed(self: Worker, v: anytype) bool { _ = self; return v.flag; }
    \\};
    \\pub const default_worker: Worker = .{ .n = 1 };
    \\pub fn body(input: Input) void {
    \\    {STMT}
    \\}
    \\
;

const ReceiverRow = struct { stmt: []const u8, holder: []const u8 };

const receiver_rows = [_]ReceiverRow{
    .{ .stmt = "const w = default_worker; w.consume(.{ .flag = true });", .holder = "body" },
    .{ .stmt = "const T = Worker; _ = T.make(.{ .flag = true });", .holder = "body" },
    .{ .stmt = "default_worker.consume(.{ .flag = true });", .holder = "body" },
    .{ .stmt = "const w = default_worker; _ = w.feed(input);", .holder = "Worker.feed" },
};

test "a receiver is passed as self when it is a value, and not when it names a type or a namespace" {
    for (receiver_rows) |row| {
        errdefer std.debug.print("statement: {s}\n", .{row.stmt});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text: []const u8 = try std.mem.replaceOwned(u8, a, receiver_source, "{STMT}", row.stmt);
        const loaded: Fixture.Loaded = try Fixture.load(a, &.{.{ .path = "src/main.zig", .text = text }}, "src/main.zig");
        const refs: []const References.Reference = try References.collect(a, &loaded.sources, &loaded.items);
        const item: ItemId = loaded.item("src/main.zig", "Input.flag");
        const holder: ItemId = loaded.item("src/main.zig", row.holder);
        try testing.expect(accessOf(refs, item, holder) != null);
    }
}

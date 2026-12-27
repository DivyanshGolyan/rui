const std = @import("std");
const Fixture = @import("Fixture.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Sources = @import("Sources.zig");
const ItemId = Items.ItemId;
const Access = References.Access;
const testing = std.testing;

const holder_source =
    \\const Inner = struct {{ fn m(self: *Inner) void {{ _ = self; }} }};
    \\const State = enum {{ open, closed }};
    \\const Holder = struct {{ f: {s} }};
    \\fn g(x: *Holder, v: u8, i: usize, a: usize, b: usize, f: anytype) void {{
    \\    {s}
    \\}}
    \\
;

const Row = struct {
    stmt: []const u8,
    field_type: []const u8 = "u8",
    expect: Access,
    sets: References.Sets = .none,
    branches: bool = false,
};

const rows = [_]Row{
    .{ .stmt = "x.f = v;", .expect = .assign },
    .{ .stmt = "x.f += 1;", .expect = .assign },
    .{ .stmt = "x.f.g = v;", .field_type = "struct { g: u8 }", .expect = .assign },
    .{ .stmt = "x.f[i] = v;", .field_type = "[4]u8", .expect = .assign },
    .{ .stmt = "x.f[i] += 1;", .field_type = "[4]u8", .expect = .assign },
    .{ .stmt = "x.f.g[i] = v;", .field_type = "struct { g: [4]u8 }", .expect = .assign },
    .{ .stmt = "_ = x.f[i];", .field_type = "[4]u8", .expect = .reach },
    .{ .stmt = "_ = x.f[a..b];", .field_type = "[4]u8", .expect = .reach },
    .{ .stmt = "_ = &x.f;", .expect = .borrow },
    .{ .stmt = "_ = &x.f.g;", .field_type = "struct { g: u8 }", .expect = .borrow },
    .{ .stmt = "x.f.m();", .field_type = "Inner", .expect = .call },
    .{ .stmt = "(x.f.cb)(v);", .field_type = "struct { cb: *const fn (u8) void }", .expect = .copy },
    .{ .stmt = "x.f.g.m();", .field_type = "struct { g: Inner }", .expect = .call },
    .{ .stmt = "_ = x.f;", .expect = .copy },
    .{ .stmt = "_ = x.f.g;", .field_type = "struct { g: u8 }", .expect = .copy },
    .{ .stmt = "f(x.f);", .expect = .copy },
    .{ .stmt = "x.f.* = v;", .field_type = "*u8", .expect = .assign },
    .{ .stmt = "x.f, _ = .{ v, v };", .expect = .assign },
    .{ .stmt = "x.f.g = true;", .field_type = "struct { g: bool }", .expect = .assign },
    .{ .stmt = "x.f = ((true));", .field_type = "bool", .expect = .assign, .sets = .fixed },
    .{ .stmt = "x.f |= 4;", .expect = .assign, .sets = .fixed },
    .{ .stmt = "(x.f[i]) = true;", .field_type = "[4]bool", .expect = .assign },
    .{ .stmt = "(x.f.*) = true;", .field_type = "*bool", .expect = .assign },
    .{ .stmt = "(x.f.?) = true;", .field_type = "?bool", .expect = .assign },
    .{ .stmt = "x.f = ((.closed));", .field_type = "State", .expect = .assign, .sets = .state },
    .{ .stmt = "x.f = (.{ .sent = v });", .field_type = "union(enum) { sent: u8 }", .expect = .assign, .sets = .state },
    .{ .stmt = "_ = x.f != .closed;", .field_type = "State", .expect = .copy, .branches = true },
    .{ .stmt = "_ = .open == x.f;", .field_type = "State", .expect = .copy, .branches = true },
    .{ .stmt = "switch (x.f) { .open => {}, .closed => {} }", .field_type = "State", .expect = .copy, .branches = true },
    .{ .stmt = "_ = (x.f[i]) != .closed;", .field_type = "[4]State", .expect = .reach },
    .{ .stmt = "_ = (x.f.*) == .open;", .field_type = "*State", .expect = .copy },
};

test "collect reports each place through parentheses and marks only exact field assignments and branch subjects" {
    for ([_][]const u8{ "x.f", "((x.f))" }) |field| {
        for (rows) |row| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const stmt = try std.mem.replaceOwned(u8, a, row.stmt, "x.f", field);
            errdefer std.debug.print("statement: {s}\n", .{stmt});
            const text = try std.fmt.allocPrint(a, holder_source, .{ row.field_type, stmt });
            const path = "src/main.zig";
            const loaded = try Fixture.load(a, &.{.{ .path = path, .text = text }}, path);
            const refs = try References.collect(a, &loaded.sources, &loaded.items);
            const ref = referenceTo(refs, loaded.item(path, "Holder.f"), loaded.item(path, "g")) orelse return error.MissingFieldReference;
            try testing.expectEqual(row.expect, ref.access);
            if (row.expect == .call) try testing.expectEqual(loaded.item(path, "Inner.m"), ref.callee);
            try testing.expectEqual(row.sets, ref.sets);
            try testing.expectEqual(row.branches, ref.branches);
        }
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
    \\pub fn assign(c: *Cell) void { c.* = ((.{ .n = 1, .list = undefined })); }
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

fn referenceTo(refs: []const References.Reference, item: ItemId, holder: ItemId) ?References.Reference {
    for (refs) |ref| {
        if (ref.item == item and ref.holder == holder) return ref;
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

    try testing.expectEqual(Access.copy, referenceTo(refs, thing, loaded.item("src/main.zig", "g")).?.access);
    try testing.expectEqual(Access.copy, referenceTo(refs, bump, loaded.item("src/main.zig", "g")).?.access);
    try testing.expectEqual(Access.assign, referenceTo(refs, n, bump).?.access);
    try testing.expectEqual(Access.copy, referenceTo(refs, n, loaded.item("src/main.zig", "Cell.read")).?.access);
    try testing.expectEqual(Access.assign, referenceTo(refs, list, loaded.item("src/main.zig", "idx")).?.access);
    try testing.expectEqual(Access.borrow, referenceTo(refs, n, loaded.item("src/main.zig", "ptr")).?.access);
    try testing.expectEqual(Access.copy, referenceTo(refs, n, loaded.item("src/main.zig", "lit")).?.access);
    const assigned = referenceTo(refs, n, loaded.item("src/main.zig", "assign")) orelse return error.MissingFieldReference;
    try testing.expectEqual(Access.copy, assigned.access);
    try testing.expectEqual(Access.copy, referenceTo(refs, list, loaded.item("src/main.zig", "decl")).?.access);
    try testing.expectEqual(Access.copy, referenceTo(refs, cell, loaded.item("src/main.zig", "decl")).?.access);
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
    try testing.expectEqual(Access.copy, referenceTo(refs, n, loaded.item("src/main.zig", "outer")).?.access);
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
    try testing.expectEqual(Access.copy, referenceTo(refs, n, loaded.item("src/main.zig", "show")).?.access);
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
    .{ .stmt = "const T = ((ns).Thing); (T).method();", .item = "Thing.method", .hit = true },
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
        try testing.expectEqual(row.hit, referenceTo(refs, item, body) != null);
    }
}

const receiver_source =
    \\pub const Input = struct { flag: bool };
    \\pub const Other = struct { more: bool };
    \\pub const Worker = struct {
    \\    n: u8,
    \\    pub fn consume(self: Worker, x: Input, y: anytype) bool { _ = self; return x.flag and y.more; }
    \\    pub fn make(x: Input, y: anytype) Worker { return .{ .n = @intFromBool(x.flag and y.more) }; }
    \\};
    \\pub const Ops = struct {
    \\    pub fn check(x: Input, y: anytype) bool { return x.flag and y.more; }
    \\};
    \\pub const worker: Worker = .{ .n = 1 };
    \\pub const inferred = ((Worker){ .n = 1 });
    \\pub fn body(input: Other) void {
    \\    {STMT}
    \\}
    \\
;

const ReceiverRow = struct { stmt: []const u8, callee: []const u8 };

const receiver_rows = [_]ReceiverRow{
    .{ .stmt = "_ = worker.consume(.{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "_ = (inferred).consume(.{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "const w = worker; _ = w.consume(.{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "const w = worker; _ = ((w)).consume((.{ .flag = true }), (input));", .callee = "Worker.consume" },
    .{ .stmt = "_ = Worker.consume(worker, .{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "_ = (Worker).consume(worker, .{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "_ = (Worker.consume)(worker, .{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "const T = Worker; _ = T.make(.{ .flag = true }, input);", .callee = "Worker.make" },
    .{ .stmt = "const T = (Worker); _ = (T).consume(worker, .{ .flag = true }, input);", .callee = "Worker.consume" },
    .{ .stmt = "_ = Ops.check(.{ .flag = true }, input);", .callee = "Ops.check" },
    .{ .stmt = "_ = ((Ops).check)(.{ .flag = true }, input);", .callee = "Ops.check" },
};

test "typed and anytype arguments shift together only for an implicit value receiver" {
    for (receiver_rows) |row| {
        errdefer std.debug.print("statement: {s}\n", .{row.stmt});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.mem.replaceOwned(u8, a, receiver_source, "{STMT}", row.stmt);
        const path = "src/main.zig";
        const loaded = try Fixture.load(a, &.{.{ .path = path, .text = text }}, path);
        const refs = try References.collect(a, &loaded.sources, &loaded.items);
        const caller = loaded.item(path, "body");
        const callee = loaded.item(path, row.callee);
        try testing.expect(referenceTo(refs, callee, caller) != null);
        try testing.expect(referenceTo(refs, loaded.item(path, "Input.flag"), caller) != null);
        try testing.expect(referenceTo(refs, loaded.item(path, "Other.more"), callee) != null);
    }
}

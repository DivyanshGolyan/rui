const std = @import("std");
const Fixture = @import("Fixture.zig");
const Items = @import("Items.zig");
const References = @import("References.zig");
const Wrappers = @import("Wrappers.zig");
const ItemId = Items.ItemId;
const testing = std.testing;

const source =
    \\pub fn target(a: u8, b: u8) u8 { return a + b; }
    \\pub fn fwd(a: u8, b: u8) u8 { return target(a, b); }
    \\pub fn grouped(a: u8, b: u8) u8 { return ((target)((a), (b))); }
    \\pub fn zero() u8 { return 0; }
    \\pub fn noArgs() u8 { return zero(); }
    \\pub const default: Outer = undefined;
    \\pub fn Box(comptime T: type) type {
    \\    return (struct {
    \\        value: T,
    \\        pub fn read(box: *@This()) T { return box.value; }
    \\    });
    \\}
    \\pub fn viaType(item: *Inner, x: u8) void { return ((Inner).put)(item, x); }
    \\pub fn reordered(a: u8, b: u8) u8 { return target(b, a); }
    \\pub fn swapped(a: u8, b: u8) u8 { return target((b), (a)); }
    \\pub fn computed(a: u8, b: u8) u8 { return target(a + 1, b); }
    \\pub fn extra(a: u8, b: u8) u8 { _ = a; return target(a, b); }
    \\pub const Inner = struct {
    \\    v: u8,
    \\    pub fn put(self: *Inner, x: u8) void { self.v = x; }
    \\};
    \\pub const Outer = struct {
    \\    inner: Inner,
    \\    n: u8,
    \\    pub fn put(self: *Outer, x: u8) void { return self.inner.put(x); }
    \\    pub fn forward(queue: *Outer, x: u8) void { return (((queue).inner).put((x))); }
    \\    pub fn first(queue: (*Outer)) u8 { return ((queue).n); }
    \\    pub fn borrow(queue: *(@This())) *const u8 { return (&(queue.n)); }
    \\    pub fn write(queue: *Outer, x: u8) void { (queue.n) = (x); }
    \\    pub fn noSelf() u8 { return (default.n); }
    \\    pub fn foreign(other: *Inner) u8 { return (other.v); }
    \\    pub fn wrong(self: *Outer, x: u8) void { return self.inner.put(x + 1); }
    \\    pub fn increment(self: *Outer, x: u8) void { return (self.inner).put((x + 1)); }
    \\    pub fn get(self: *const Outer) u8 { return self.n; }
    \\    pub fn ref(self: *Outer) *u8 { return &self.n; }
    \\    pub fn peek(self: *const Outer) *const u8 { return &self.n; }
    \\    pub fn set(self: *Outer, x: u8) void { self.n = x; }
    \\    pub fn sum(self: *const Outer) u8 { return self.n + 1; }
    \\};
    \\
;

const Found = struct {
    loaded: Fixture.Loaded,
    wrappers: std.AutoHashMapUnmanaged(ItemId, Wrappers.Wrapper),

    fn at(self: *const Found, dotted: []const u8) ?Wrappers.Wrapper {
        return self.wrappers.get(self.loaded.item("src/main.zig", dotted));
    }
};

fn findAll(arena: std.mem.Allocator) !Found {
    const loaded = try Fixture.load(arena, &.{.{ .path = "src/main.zig", .text = source }}, "src/main.zig");
    const refs = try References.collect(arena, &loaded.sources, &loaded.items);
    const wrappers = try Wrappers.find(arena, &loaded.items, &loaded.sources, refs);
    return .{ .loaded = loaded, .wrappers = wrappers };
}

test "a forwarder is a call that passes the parameters in order, with the fields it goes through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const found = try findAll(arena.allocator());

    for ([_][]const u8{ "fwd", "grouped" }) |name| {
        const plain = (found.at(name) orelse return error.MissingForwarder).forwarder;
        try testing.expectEqual(found.loaded.item("src/main.zig", "target"), plain.target);
        try testing.expectEqual(@as(usize, 0), plain.fields.len);
    }
    try testing.expectEqual(found.loaded.item("src/main.zig", "zero"), found.at("noArgs").?.forwarder.target);

    const explicit = (found.at("viaType") orelse return error.MissingForwarder).forwarder;
    try testing.expectEqual(found.loaded.item("src/main.zig", "Inner.put"), explicit.target);
    try testing.expectEqual(@as(usize, 0), explicit.fields.len);

    for ([_][]const u8{ "Outer.put", "Outer.forward" }) |name| {
        const through = (found.at(name) orelse return error.MissingForwarder).forwarder;
        try testing.expectEqual(found.loaded.item("src/main.zig", "Inner.put"), through.target);
        try testing.expectEqualSlices(ItemId, &.{found.loaded.item("src/main.zig", "Outer.inner")}, through.fields);
    }
}

test "an accessor hands out or writes a field of self: a copy, a borrow, or a write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const found = try findAll(arena.allocator());
    const n = found.loaded.item("src/main.zig", "Outer.n");
    const v = found.loaded.item("src/main.zig", "Inner.v");

    for ([_][]const u8{ "Outer.get", "Outer.first" }) |name| {
        const copied = (found.at(name) orelse return error.MissingGetter).accessor;
        try testing.expectEqualSlices(ItemId, &.{n}, copied.copied);
        try testing.expectEqual(@as(usize, 0), copied.lent.len);
    }

    const borrowed = found.at("Outer.ref").?.accessor;
    try testing.expectEqualSlices(ItemId, &.{n}, borrowed.lent);
    try testing.expectEqual(false, borrowed.to_read);

    for ([_][]const u8{ "Outer.peek", "Outer.borrow" }) |name| {
        const read_only = (found.at(name) orelse return error.MissingBorrow).accessor;
        try testing.expectEqualSlices(ItemId, &.{n}, read_only.lent);
        try testing.expectEqual(true, read_only.to_read);
    }

    for ([_][]const u8{ "Outer.set", "Outer.write" }) |name| {
        const setter = (found.at(name) orelse return error.MissingSetter).accessor;
        try testing.expectEqualSlices(ItemId, &.{n}, setter.lent);
        try testing.expectEqual(false, setter.to_read);
    }

    const box = found.loaded.item("src/main.zig", "Box");
    const read = Items.lookup(&found.loaded.items, box, "read") orelse return error.MissingMethod;
    const getter = (found.wrappers.get(read) orelse return error.MissingGetter).accessor;
    try testing.expectEqualSlices(ItemId, &.{found.loaded.item("src/main.zig", "Box.value")}, getter.copied);

    const inner_setter = found.at("Inner.put").?.accessor;
    try testing.expectEqualSlices(ItemId, &.{v}, inner_setter.lent);
}

test "near misses are no wrapper: extra statement, reordered or computed arguments, computed getter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const found = try findAll(arena.allocator());

    for ([_][]const u8{ "reordered", "swapped", "computed", "extra", "Outer.wrong", "Outer.increment", "Outer.sum", "target", "Outer.noSelf", "Outer.foreign" }) |name| {
        errdefer std.debug.print("function: {s}\n", .{name});
        try testing.expectEqual(@as(?Wrappers.Wrapper, null), found.at(name));
    }
}

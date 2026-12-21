const std = @import("std");
const index_list = @import("index_list.zig");
const Reserved = @import("os").reserved.Reserved;

pub fn Table(comptime Slot: type, comptime Shelf: type, comptime shelfOf: fn (*const Slot) Shelf) type {
    comptime std.debug.assert(@backingInt(@as(std.meta.Tag(Slot), .free)) == 0);
    comptime std.debug.assert(@backingInt(@as(Shelf, .free)) == 0);
    return struct {
        const Self = @This();

        pub const Entry = struct {
            slot: Slot = .free,
            link: index_list.Link = .{},
        };

        fn linkOf(entry: *Entry) *index_list.Link {
            return &entry.link;
        }

        const Links = index_list.Of(Entry, linkOf);

        const List = struct { ends: index_list.Ends = .{}, count: usize = 0 };

        region: Reserved(Entry) = .empty,
        lists: std.EnumArray(Shelf, List) = .initFill(.{}),
        occupied: usize = 0,

        pub fn reserve(calls: usize) !Self {
            return .{ .region = try .reserve(calls) };
        }

        pub fn of(given: []Entry) Self {
            for (given) |*entry| std.debug.assert(entry.slot == .free);
            return .{ .region = .fixed(given) };
        }

        pub fn grow(self: *Self, to: usize) !void {
            try self.region.grow(to);
        }

        pub fn entries(self: *const Self) []Entry {
            return self.region.usable();
        }

        pub fn deinit(self: *Self) void {
            self.region.release();
            self.* = .{};
        }

        pub fn at(self: *Self, index: usize) *Slot {
            return &self.entries()[index].slot;
        }

        pub fn indexOf(self: *const Self, slot: *const Slot) usize {
            const entry: *const Entry = @alignCast(@fieldParentPtr("slot", slot));
            const all = self.entries();
            const index = (@intFromPtr(entry) - @intFromPtr(all.ptr)) / @sizeOf(Entry);
            std.debug.assert(index < all.len and &all[index] == entry);
            return index;
        }

        pub fn set(self: *Self, slot: *Slot, value: Slot) void {
            const index = self.indexOf(slot);
            const from = shelfOf(slot);
            const to = shelfOf(&value);
            slot.* = value;
            self.relink(index, from, to);
        }

        pub fn update(self: *Self, slot: *Slot, context: anytype, comptime apply: fn (@TypeOf(context), *Slot) void) void {
            const index = self.indexOf(slot);
            const from = shelfOf(slot);
            apply(context, slot);
            self.relink(index, from, shelfOf(slot));
        }

        pub fn requeue(self: *Self, slot: *Slot) void {
            const index = self.indexOf(slot);
            const shelf = shelfOf(slot);
            std.debug.assert(shelf != .free);
            self.unlink(index, shelf);
            self.link(index, shelf);
        }

        pub fn count(self: *const Self, shelf: Shelf) usize {
            return self.lists.get(shelf).count;
        }

        pub fn first(self: *Self, shelf: Shelf) ?*Slot {
            const head = self.lists.get(shelf).ends.first.index() orelse return null;
            const slot = &self.entries()[head].slot;
            std.debug.assert(shelfOf(slot) == shelf);
            return slot;
        }

        pub fn each(self: *Self, shelf: Shelf) Iterator {
            return .{ .table = self, .shelf = shelf, .next_place = self.lists.get(shelf).ends.first };
        }

        pub const Iterator = struct {
            table: *Self,
            shelf: Shelf,
            next_place: index_list.Place,

            pub fn next(self: *Iterator) ?*Slot {
                const entry = &self.table.entries()[self.next_place.index() orelse return null];
                if (shelfOf(&entry.slot) != self.shelf) {
                    self.next_place = .none;
                    return null;
                }
                self.next_place = entry.link.next;
                return &entry.slot;
            }
        };

        fn relink(self: *Self, index: usize, from: Shelf, to: Shelf) void {
            if (from == to) return;
            self.unlink(index, from);
            self.link(index, to);
        }

        fn link(self: *Self, index: usize, shelf: Shelf) void {
            if (shelf == .free) {
                self.occupied -= 1;
                return;
            }
            const list = self.lists.getPtr(shelf);
            Links.append(&list.ends, self.entries(), index);
            list.count += 1;
        }

        fn unlink(self: *Self, index: usize, shelf: Shelf) void {
            if (shelf == .free) {
                self.occupied += 1;
                return;
            }
            const list = self.lists.getPtr(shelf);
            Links.remove(&list.ends, self.entries(), index);
            list.count -= 1;
        }
    };
}

const TestSlot = union(enum) { free, red: struct { waiting: bool = false }, blue: u8 };

const TestShelf = enum { free, red, waiting, blue };

fn testShelf(slot: *const TestSlot) TestShelf {
    return switch (slot.*) {
        .free => .free,
        .red => |red| if (red.waiting) .waiting else .red,
        .blue => .blue,
    };
}

const TestTable = Table(TestSlot, TestShelf, testShelf);

fn setWaiting(waiting: bool, slot: *TestSlot) void {
    slot.red.waiting = waiting;
}

fn expectWalk(table: *TestTable, shelf: TestShelf, expected: []const usize) !void {
    var walk = table.each(shelf);
    for (expected) |index| try std.testing.expectEqual(table.at(index), walk.next().?);
    try std.testing.expect(walk.next() == null);
    try std.testing.expectEqual(expected.len, table.count(shelf));
}

test "each shelf's list holds exactly its slots, oldest first, through every change" {
    var entries: [5]TestTable.Entry = @splat(.{});
    var table: TestTable = .of(&entries);
    var prng: std.Random.DefaultPrng = .init(0x51075);
    const random = prng.random();
    var order: [5]u64 = @splat(0);
    var clock: u64 = 0;
    for (0..4_000) |_| {
        const index = random.uintLessThan(usize, entries.len);
        const slot = table.at(index);
        const before = testShelf(slot);
        if (slot.* == .red and random.boolean()) {
            table.update(slot, random.boolean(), setWaiting);
        } else table.set(slot, switch (random.uintLessThan(u8, 3)) {
            0 => .free,
            1 => .{ .red = .{ .waiting = random.boolean() } },
            else => .{ .blue = @intCast(index) },
        });
        if (testShelf(slot) != before) {
            clock += 1;
            order[index] = clock;
        }
        var occupied: usize = 0;
        inline for (.{ .red, .waiting, .blue }) |shelf| {
            var expected: [5]usize = undefined;
            var len: usize = 0;
            for (entries, 0..) |entry, i| if (testShelf(&entry.slot) == shelf) {
                expected[len] = i;
                len += 1;
            };
            std.mem.sort(usize, expected[0..len], &order, struct {
                fn lessThan(by: *const [5]u64, a: usize, b: usize) bool {
                    return by[a] < by[b];
                }
            }.lessThan);
            try expectWalk(&table, shelf, expected[0..len]);
            occupied += len;
        }
        try std.testing.expectEqual(occupied, table.occupied);
    }
}

test "a walk survives freeing the slot it visits and stops at a slot that changed shelf ahead of it" {
    var entries: [3]TestTable.Entry = @splat(.{});
    var table: TestTable = .of(&entries);
    for (0..3) |i| table.set(table.at(i), .{ .red = .{} });
    var walk = table.each(.red);
    const visited = walk.next().?;
    table.set(visited, .free);
    try std.testing.expectEqual(table.at(1), walk.next().?);
    table.update(table.at(2), true, setWaiting);
    try std.testing.expect(walk.next() == null);
    try expectWalk(&table, .red, &.{1});
    try expectWalk(&table, .waiting, &.{2});
}

test "a walk that updates the slot it visits reaches every other one" {
    var entries: [3]TestTable.Entry = @splat(.{});
    var table: TestTable = .of(&entries);
    for (0..3) |i| table.set(table.at(i), .{ .red = .{ .waiting = true } });
    var walk = table.each(.waiting);
    for (0..3) |i| {
        const visited = walk.next().?;
        try std.testing.expectEqual(table.at(i), visited);
        table.update(visited, false, setWaiting);
    }
    try std.testing.expect(walk.next() == null);
    try expectWalk(&table, .waiting, &.{});
    try expectWalk(&table, .red, &.{ 0, 1, 2 });
}

test "extending keeps every slot and list in place" {
    var table: TestTable = try .reserve(4);
    defer table.deinit();
    try table.grow(2);
    table.set(table.at(1), .{ .red = .{} });
    const second = table.at(1);
    try table.grow(4);
    try std.testing.expectEqual(second, table.at(1));
    table.set(table.at(3), .{ .red = .{} });
    try expectWalk(&table, .red, &.{ 1, 3 });
}

test "zeroed entries are free slots on no list" {
    var entries: [3]TestTable.Entry = undefined;
    @memset(std.mem.asBytes(&entries), 0);
    var table: TestTable = .of(&entries);
    try std.testing.expect(table.first(.red) == null and table.occupied == 0);
    table.set(table.at(2), .{ .red = .{} });
    try std.testing.expectEqual(table.at(2), table.first(.red).?);
}

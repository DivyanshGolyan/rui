const std = @import("std");
const index_list = @import("index_list.zig");

pub fn Table(comptime Slot: type) type {
    const Kind = std.meta.Tag(Slot);
    comptime std.debug.assert(@backingInt(@as(Kind, .free)) == 0);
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

        entries: []Entry,
        lists: std.EnumArray(Kind, List) = .initFill(.{}),
        occupied: usize = 0,

        pub fn init(entries: []Entry) Self {
            for (entries) |*entry| std.debug.assert(entry.slot == .free);
            return .{ .entries = entries };
        }

        pub fn at(self: *Self, index: usize) *Slot {
            return &self.entries[index].slot;
        }

        pub fn extend(self: *Self, entries: []Entry) void {
            std.debug.assert(entries.ptr == self.entries.ptr and entries.len >= self.entries.len);
            self.entries = entries;
        }

        pub fn indexOf(self: *const Self, slot: *const Slot) usize {
            const entry: *const Entry = @alignCast(@fieldParentPtr("slot", slot));
            const index = (@intFromPtr(entry) - @intFromPtr(self.entries.ptr)) / @sizeOf(Entry);
            std.debug.assert(index < self.entries.len and &self.entries[index] == entry);
            return index;
        }

        pub fn set(self: *Self, slot: *Slot, value: Slot) void {
            const index = self.indexOf(slot);
            const from = std.meta.activeTag(slot.*);
            const to = std.meta.activeTag(value);
            if (from != to) self.unlink(index, from);
            slot.* = value;
            if (from != to) self.link(index, to);
        }

        pub fn requeue(self: *Self, slot: *Slot) void {
            const index = self.indexOf(slot);
            const kind = std.meta.activeTag(slot.*);
            std.debug.assert(kind != .free);
            self.unlink(index, kind);
            self.link(index, kind);
        }

        pub fn count(self: *const Self, kind: Kind) usize {
            return self.lists.get(kind).count;
        }

        pub fn first(self: *Self, kind: Kind) ?*Slot {
            const head = self.lists.get(kind).ends.first.index() orelse return null;
            const slot = &self.entries[head].slot;
            std.debug.assert(std.meta.activeTag(slot.*) == kind);
            return slot;
        }

        pub fn each(self: *Self, kind: Kind) Iterator {
            return .{ .table = self, .kind = kind, .next_place = self.lists.get(kind).ends.first };
        }

        pub const Iterator = struct {
            table: *Self,
            kind: Kind,
            next_place: index_list.Place,

            pub fn next(self: *Iterator) ?*Slot {
                const entry = &self.table.entries[self.next_place.index() orelse return null];
                if (std.meta.activeTag(entry.slot) != self.kind) {
                    self.next_place = .none;
                    return null;
                }
                self.next_place = entry.link.next;
                return &entry.slot;
            }
        };

        fn link(self: *Self, index: usize, kind: Kind) void {
            if (kind == .free) {
                self.occupied -= 1;
                return;
            }
            const list = self.lists.getPtr(kind);
            Links.append(&list.ends, self.entries, index);
            list.count += 1;
        }

        fn unlink(self: *Self, index: usize, kind: Kind) void {
            if (kind == .free) {
                self.occupied += 1;
                return;
            }
            const list = self.lists.getPtr(kind);
            Links.remove(&list.ends, self.entries, index);
            list.count -= 1;
        }
    };
}

const TestSlot = union(enum) { free, red: u8, blue: u8 };

fn expectWalk(table: *Table(TestSlot), kind: std.meta.Tag(TestSlot), expected: []const usize) !void {
    var walk = table.each(kind);
    for (expected) |index| try std.testing.expectEqual(table.at(index), walk.next().?);
    try std.testing.expect(walk.next() == null);
    try std.testing.expectEqual(expected.len, table.count(kind));
}

test "each kind's list holds exactly its slots, oldest first, through every change" {
    var entries: [5]Table(TestSlot).Entry = @splat(.{});
    var table: Table(TestSlot) = .init(&entries);
    var prng: std.Random.DefaultPrng = .init(0x51075);
    const random = prng.random();
    var order: [5]u64 = @splat(0);
    var clock: u64 = 0;
    for (0..4_000) |_| {
        const index = random.uintLessThan(usize, entries.len);
        const value: TestSlot = switch (random.uintLessThan(u8, 3)) {
            0 => .free,
            1 => .{ .red = @intCast(index) },
            else => .{ .blue = @intCast(index) },
        };
        if (std.meta.activeTag(table.at(index).*) != std.meta.activeTag(value)) {
            clock += 1;
            order[index] = clock;
        }
        table.set(table.at(index), value);
        var occupied: usize = 0;
        inline for (.{ .red, .blue }) |kind| {
            var expected: [5]usize = undefined;
            var len: usize = 0;
            for (entries, 0..) |entry, i| if (std.meta.activeTag(entry.slot) == kind) {
                expected[len] = i;
                len += 1;
            };
            std.mem.sort(usize, expected[0..len], &order, struct {
                fn lessThan(by: *const [5]u64, a: usize, b: usize) bool {
                    return by[a] < by[b];
                }
            }.lessThan);
            try expectWalk(&table, kind, expected[0..len]);
            occupied += len;
        }
        try std.testing.expectEqual(occupied, table.occupied);
    }
}

test "a walk survives freeing the slot it visits and stops at a slot that changed kind ahead of it" {
    var entries: [3]Table(TestSlot).Entry = @splat(.{});
    var table: Table(TestSlot) = .init(&entries);
    for (0..3) |i| table.set(table.at(i), .{ .red = @intCast(i) });
    var walk = table.each(.red);
    const visited = walk.next().?;
    table.set(visited, .free);
    try std.testing.expectEqual(table.at(1), walk.next().?);
    table.set(table.at(2), .{ .blue = 2 });
    try std.testing.expect(walk.next() == null);
    try expectWalk(&table, .red, &.{1});
    try expectWalk(&table, .blue, &.{2});
}

test "extending keeps every slot and list in place" {
    var entries: [4]Table(TestSlot).Entry = @splat(.{});
    var table: Table(TestSlot) = .init(entries[0..2]);
    table.set(table.at(1), .{ .red = 1 });
    table.extend(&entries);
    table.set(table.at(3), .{ .red = 3 });
    try expectWalk(&table, .red, &.{ 1, 3 });
}

test "zeroed entries are free slots on no list" {
    var entries: [3]Table(TestSlot).Entry = undefined;
    @memset(std.mem.asBytes(&entries), 0);
    var table: Table(TestSlot) = .init(&entries);
    try std.testing.expect(table.first(.red) == null and table.occupied == 0);
    table.set(table.at(2), .{ .red = 2 });
    try std.testing.expectEqual(table.at(2), table.first(.red).?);
}

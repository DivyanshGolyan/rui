const std = @import("std");

pub const Reference = enum { keys, connections, mcp };

pub const Row = enum { model, effort, permissions, notifications, version, memory, profiling, keys, connections, mcp };

pub const State = struct {
    open: ?Reference = null,
    picked: usize = 0,
    button: ?usize = null,

    pub fn referenceOpen(self: State) bool {
        return self.open != null;
    }

    pub fn connectionsOpen(self: State) bool {
        return self.open == .connections;
    }

    pub fn pickedEntry(self: State) usize {
        return self.picked;
    }

    pub fn update(self: *State, event: Event) void {
        switch (event) {
            .opened => |reference| self.* = .{ .open = reference },
            .closed => self.* = .{},
            .picked => |entry| self.picked = entry,
            .tabbed => |tab| self.button = nextButton(self.button, tab),
        }
    }
};

fn nextButton(from: ?usize, tab: Tab) ?usize {
    const count = @min(tab.count, 8);
    var at = from;
    for (0..count + 1) |_| {
        at = if (tab.reverse)
            (if (at) |now| (if (now == 0) null else now - 1) else if (count == 0) null else count - 1)
        else if (at) |now| (if (now + 1 >= count) null else now + 1) else if (count == 0) null else 0;
        const button = at orelse return null;
        if (tab.live & (@as(u8, 1) << @intCast(button)) != 0) return button;
    }
    return null;
}

pub const Tab = struct { reverse: bool, count: usize, live: u8 };

pub const Event = union(enum) {
    opened: Reference,
    closed,
    picked: usize,
    tabbed: Tab,
};

test "the open reference and the entry picked in it follow the person's last open, close or pick" {
    const Case = struct { from: ?Reference, picked: usize = 0, event: Event, open: ?Reference, connections: bool, now_picked: usize = 0 };
    for ([_]Case{
        .{ .from = null, .event = .{ .opened = .keys }, .open = .keys, .connections = false },
        .{ .from = null, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .keys, .picked = 3, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .connections, .picked = 2, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .connections, .picked = 2, .event = .closed, .open = null, .connections = false },
        .{ .from = null, .event = .closed, .open = null, .connections = false },
        .{ .from = .connections, .event = .{ .picked = 4 }, .open = .connections, .connections = true, .now_picked = 4 },
        .{ .from = .keys, .picked = 4, .event = .{ .picked = 1 }, .open = .keys, .connections = false, .now_picked = 1 },
    }) |case| {
        var state: State = .{ .open = case.from, .picked = case.picked };
        state.update(case.event);
        try std.testing.expectEqual(case.open, state.open);
        try std.testing.expectEqual(case.open != null, state.referenceOpen());
        try std.testing.expectEqual(case.connections, state.connectionsOpen());
        try std.testing.expectEqual(case.now_picked, state.picked);
    }
}

test "Tab walks the live buttons in order and back to the list; Shift+Tab walks them the other way" {
    const Case = struct { from: ?usize, reverse: bool, count: usize = 4, live: u8 = 0b1111, to: ?usize };
    for ([_]Case{
        .{ .from = null, .reverse = false, .to = 0 },
        .{ .from = 0, .reverse = false, .to = 1 },
        .{ .from = 3, .reverse = false, .to = null },
        .{ .from = null, .reverse = true, .to = 3 },
        .{ .from = 0, .reverse = true, .to = null },
        .{ .from = null, .reverse = false, .live = 0b1010, .to = 1 },
        .{ .from = 1, .reverse = false, .live = 0b1010, .to = 3 },
        .{ .from = 3, .reverse = true, .live = 0b1010, .to = 1 },
        .{ .from = 1, .reverse = true, .live = 0b1010, .to = null },
        .{ .from = null, .reverse = false, .live = 0, .to = null },
        .{ .from = null, .reverse = true, .count = 0, .live = 0, .to = null },
        .{ .from = 1, .reverse = false, .live = 0b0001, .to = null },
        .{ .from = 2, .reverse = true, .live = 0b0001, .to = 0 },
    }) |case| {
        var state: State = .{ .open = .connections, .button = case.from };
        state.update(.{ .tabbed = .{ .reverse = case.reverse, .count = case.count, .live = case.live } });
        try std.testing.expectEqual(case.to, state.button);
    }
    var state: State = .{ .open = .connections, .button = 2 };
    state.update(.closed);
    try std.testing.expectEqual(@as(?usize, null), state.button);
}

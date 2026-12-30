const std = @import("std");
const providers = @import("provider_selection.zig");
const Values = @import("preference_document.zig").Values;
const protocol = @import("protocol.zig");
const connection = @import("connection.zig");

pub const Reference = enum { keys, connections, mcp };

pub const Row = enum { model, effort, permissions, notifications, version, memory, profiling, keys, connections, mcp };

pub const Selected = @FieldType(providers.Selection, "selected");

pub fn selection(values: *const Values, facts: providers.Facts) ?Selected {
    const resolved = providers.resolve(.{
        .facts = facts,
        .saved = .{
            .provider = values.provider.slice(),
            .model = values.model.slice(),
            .reasoning_effort = values.reasoning_effort,
        },
    }) catch return null;
    return if (resolved == .selected) resolved.selected else null;
}

pub const Model = union(enum) { open: connection.Name, sign_in_unavailable, models_unavailable };

pub fn openModel(selected: ?Selected, served: ?*const protocol.Connections, has_saved_provider: bool) Model {
    if (selected) |chosen| return .{ .open = chosen.provider };
    if (served) |host| if (host.slice().len != 0) return .{ .open = host.slice()[0].name };
    return if (has_saved_provider) .models_unavailable else .sign_in_unavailable;
}

pub fn currentModel(selected: ?Selected) []const u8 {
    return if (selected) |choice| choice.model orelse "" else "";
}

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

test "settings resolves saved defaults against current connections and offers a served fallback without carrying the old model" {
    const host = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .chatgpt = .unserved, .openai = .unserved });
    const changed = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .unserved, .openai = .endpoint });
    const empty: protocol.Connections = .{};
    var values: Values = .{};
    try values.provider.set("codex");
    try values.model.set("saved-model");
    const selected = selection(&values, .init(.{}, &host));
    try std.testing.expectEqualStrings("codex", openModel(selected, &host, true).open.slice());
    try std.testing.expectEqualStrings("saved-model", currentModel(selected));
    const unavailable = selection(&values, .init(.{}, &changed));
    try std.testing.expectEqualStrings("openai", openModel(unavailable, &changed, true).open.slice());
    try std.testing.expectEqualStrings("", currentModel(unavailable));
    try std.testing.expectEqual(.models_unavailable, openModel(null, &empty, true));
    try std.testing.expectEqual(.sign_in_unavailable, openModel(null, null, false));
}

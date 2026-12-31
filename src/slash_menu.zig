const std = @import("std");
const commands = @import("slash_commands.zig");
const Refusal = @import("keymap.zig").Refusal;

pub const Pick = commands.Shown.Pick;
pub const Source = union(enum) {
    none,
    draft: struct {
        bytes: []const u8,
        caret: usize,
        revision: u64,
        context: commands.Context = .{},
    },
    requests: struct { revision: u64, source: u64, list: commands.List },
};
pub const How = union(enum) { enter, pick: Pick };

pub const Accepted = struct { pick: Pick };

pub const Tab = struct {
    row: bool,
    typed: bool,
    asking: bool,

    pub fn takes(self: Tab) bool {
        return self.row and self.typed and !self.asking;
    }
};

pub const Row = union(enum) {
    accepted: Accepted,
    refused: Refusal,

    pub fn resolve(offered: ?Accepted, rejected: ?Refusal) ?Row {
        const value = offered orelse return null;
        return if (rejected) |why| .{ .refused = why } else .{ .accepted = value };
    }
};

pub const Menu = struct {
    shown: ?commands.Shown = null,
    closed_draft_revision: ?u64 = null,
    painted: ?Pick = null,

    pub fn drawnPick(self: *const Menu) ?Pick {
        return self.painted;
    }

    pub fn frame(self: *Menu, source: Source) ?*commands.Shown {
        self.shown = build(self.shown, source);
        self.keepClosed(source);
        if (self.shown) |*shown| return shown;
        self.painted = null;
        return null;
    }

    pub fn drew(self: *Menu, height: u16) void {
        const shown = if (self.shown) |*list| list else return;
        shown.drew(height != 0);
        self.painted = if (shown.seen == .drawn) shown.pick(shown.highlight) else null;
    }

    pub fn current(self: *Menu, source: Source) ?*commands.Shown {
        const next = build(self.shown, source) orelse return null;
        self.shown = next;
        self.keepClosed(source);
        return if (self.shown.?.seen == .drawn) &self.shown.? else null;
    }

    pub fn closeIfDrawn(self: *Menu, source: Source) bool {
        const drawn = if (self.drawnPick()) |pick| switch (source) {
            .draft => |draft| pick.revision == draft.revision,
            else => false,
        } else false;
        const current_list = self.current(source);
        const shown = current_list orelse if (drawn) (if (self.shown) |*list| list else null) else null;
        if (shown) |list| list.close() else return false;
        self.painted = null;
        if (source == .draft) self.closed_draft_revision = source.draft.revision;
        return true;
    }

    fn keepClosed(self: *Menu, source: Source) void {
        if (source == .draft and self.closed_draft_revision == source.draft.revision) {
            if (self.shown) |*shown| shown.close();
        }
    }

    pub fn accepting(self: *const Menu, source: Source, how: How) ?Accepted {
        const next = build(self.shown, source) orelse return null;
        if (next.seen != .drawn) return null;
        const pick = switch (how) {
            .enter => next.pick(next.highlight),
            .pick => |pressed| blk: {
                if (next.revision != pressed.revision or next.source != pressed.source) return null;
                if (pressed.index >= next.list.count) return null;
                break :blk pressed;
            },
        };
        return .{ .pick = pick };
    }

    pub fn accept(self: *Menu, source: Source, taken: Accepted) *commands.Shown {
        self.shown = build(self.shown, source).?;
        const shown = &self.shown.?;
        std.debug.assert(shown.seen == .drawn);
        std.debug.assert(shown.revision == taken.pick.revision and shown.source == taken.pick.source);
        std.debug.assert(taken.pick.index < shown.list.count);
        shown.highlight = taken.pick.index;
        return shown;
    }
};

fn build(previous: ?commands.Shown, source: Source) ?commands.Shown {
    return switch (source) {
        .none => null,
        .draft => |draft| commands.shownFor(draft.bytes, draft.caret, draft.revision, draft.context, previous),
        .requests => |requests| commands.Shown.nextOf(previous, requests.revision, requests.source, requests.list),
    };
}

const MenuTest = struct {
    const Start = enum { none, hidden, drawn, closed };
    menu: Menu = .{},
    source: Source = .none,
    first_pick: Pick = undefined,

    fn init(self: *MenuTest, start: Start) void {
        self.* = .{};
        self.source = self.draft("/re", "/re".len, 7);
        const shown = self.menu.frame(self.source).?;
        self.first_pick = shown.pick(0);
        switch (start) {
            .none => self.menu = .{},
            .hidden => self.menu.drew(0),
            .drawn => self.menu.drew(1),
            .closed => {
                self.menu.drew(1);
                std.debug.assert(self.menu.closeIfDrawn(self.source));
            },
        }
    }

    fn draft(_: *const MenuTest, bytes: []const u8, caret: usize, revision: u64) Source {
        return .{ .draft = .{ .bytes = bytes, .caret = caret, .revision = revision } };
    }

    fn draw(self: *MenuTest, visible: bool) void {
        if (self.menu.frame(self.source) != null) self.menu.drew(if (visible) 1 else 0);
    }

    fn requests(revision: u64, source: u64, reversed: bool) Source {
        var list: commands.List = .{ .typed = "", .count = 2 };
        const first: commands.Entry = .{ .word = "/result first", .shown = "/result first", .description = "09:00 · saved answer" };
        const second: commands.Entry = .{ .word = "/result second", .shown = "/result second", .description = "09:05 · saved answer" };
        list.entries[0] = if (reversed) second else first;
        list.entries[1] = if (reversed) first else second;
        return .{ .requests = .{ .revision = revision, .source = source, .list = list } };
    }
};

test "slash_menu sequence domain crosses every starting visibility with menu events" {
    const Event = enum {
        frame_fits,
        frame_hidden,
        edit,
        caret,
        model_source,
        requests_source,
        previous,
        next,
        wheel_up,
        wheel_down,
        close,
        enter,
        pick,
        outside_pick,
        older_revision,
        older_source,
        reset,
    };
    const Case = struct { event: Event, accepted: [4]?usize };
    const cases = [_]Case{
        .{ .event = .frame_fits, .accepted = .{ 0, 0, 0, null } },
        .{ .event = .frame_hidden, .accepted = .{ null, null, null, null } },
        .{ .event = .edit, .accepted = .{ null, null, 0, null } },
        .{ .event = .caret, .accepted = .{ null, null, 0, null } },
        .{ .event = .model_source, .accepted = .{ null, null, null, null } },
        .{ .event = .requests_source, .accepted = .{ null, null, null, null } },
        .{ .event = .previous, .accepted = .{ null, null, 0, null } },
        .{ .event = .next, .accepted = .{ null, null, 1, null } },
        .{ .event = .wheel_up, .accepted = .{ null, null, 0, null } },
        .{ .event = .wheel_down, .accepted = .{ null, null, 1, null } },
        .{ .event = .close, .accepted = .{ null, null, null, null } },
        .{ .event = .enter, .accepted = .{ null, null, 0, null } },
        .{ .event = .pick, .accepted = .{ null, null, 1, null } },
        .{ .event = .outside_pick, .accepted = .{ null, null, null, null } },
        .{ .event = .older_revision, .accepted = .{ null, null, null, null } },
        .{ .event = .older_source, .accepted = .{ null, null, null, null } },
        .{ .event = .reset, .accepted = .{ null, null, null, null } },
    };
    for (std.enums.values(MenuTest.Start), 0..) |start, column| {
        for (cases) |case| {
            errdefer std.debug.print("slash_menu start={s} event={s}\n", .{ @tagName(start), @tagName(case.event) });
            var held: MenuTest = undefined;
            held.init(start);
            var how: How = .enter;
            switch (case.event) {
                .frame_fits => held.draw(true),
                .frame_hidden => held.draw(false),
                .edit => held.source = held.draft("/ren", "/ren".len, 8),
                .caret => held.source.draft.caret = 1,
                .model_source => {
                    held.source = held.draft("/effort ", "/effort ".len, 7);
                    held.source.draft.context.model = "gpt-4o";
                },
                .requests_source => held.source = MenuTest.requests(7, 91, false),
                .previous, .next, .wheel_up, .wheel_down => {
                    if (held.menu.current(held.source)) |shown| shown.move(case.event == .next or case.event == .wheel_down);
                },
                .close => {
                    if (held.menu.current(held.source)) |shown| shown.close();
                },
                .enter => {},
                .pick, .outside_pick, .older_revision, .older_source => {
                    var pressed = held.first_pick;
                    switch (case.event) {
                        .pick => pressed.index = 1,
                        .outside_pick => pressed.index = commands.List.capacity,
                        .older_revision => pressed.revision -= 1,
                        .older_source => pressed.source ^= 1,
                        else => unreachable,
                    }
                    how = .{ .pick = pressed };
                },
                .reset => held.menu = .{},
            }
            const accepted = held.menu.accepting(held.source, how);
            try std.testing.expectEqual(case.accepted[column], if (accepted) |taken| taken.pick.index else null);
            if (accepted) |taken| {
                const shown = held.menu.accept(held.source, taken);
                try std.testing.expectEqual(case.accepted[column].?, shown.highlight);
                try std.testing.expectEqual(.drawn, shown.seen);
            }
            if (case.event == .reset) {
                try std.testing.expect(held.menu.shown == null);
                try std.testing.expect(held.menu.drawnPick() == null);
            }
        }
    }
}

test "slash_menu Enter follows edits and pending arrows while Tab keeps the last drawn index" {
    for ([_]bool{ false, true }) |wheel| {
        var held: MenuTest = undefined;
        held.init(.drawn);
        const drawn = held.menu.drawnPick().?;
        if (wheel) held.menu.shown.?.move(true) else held.menu.current(held.source).?.move(true);
        const enter = held.menu.accepting(held.source, .enter).?;
        const tab = held.menu.accepting(held.source, .{ .pick = drawn }).?;
        try std.testing.expectEqual(@as(usize, 1), enter.pick.index);
        try std.testing.expectEqual(@as(usize, 0), tab.pick.index);
        try std.testing.expectEqual(drawn, held.menu.drawnPick().?);
        const selected = held.menu.accept(held.source, enter);
        try std.testing.expectEqualStrings("/rename", selected.list.entries[selected.highlight].shown);
        held.source = held.draft("/ren", "/ren".len, 8);
        try std.testing.expect(held.menu.accepting(held.source, .{ .pick = drawn }) == null);
        const edited = held.menu.accepting(held.source, .enter).?;
        try std.testing.expectEqual(@as(usize, 0), edited.pick.index);
        const current = held.menu.accept(held.source, edited);
        try std.testing.expectEqualStrings("/rename", current.list.entries[0].shown);
        held.draw(true);
        try std.testing.expect(held.menu.accepting(held.source, .{ .pick = held.menu.drawnPick().? }) != null);
    }
}

test "slash_menu acceptance is pure and materializes an edited winner absent from the drawn list" {
    var held: MenuTest = undefined;
    held.init(.drawn);
    held.source = held.draft("/effort", "/effort".len, 8);
    held.draw(true);
    try std.testing.expectEqual(@as(usize, 1), held.menu.shown.?.list.count);
    try std.testing.expectEqualStrings("/effort", held.menu.shown.?.list.entries[0].shown);
    const before = held.menu.shown.?;
    const before_pick = held.menu.drawnPick();
    held.source = held.draft("/ren", "/ren".len, 9);
    var decision: ?Accepted = null;
    for (0..3) |_| {
        decision = held.menu.accepting(held.source, .enter);
        try std.testing.expectEqual(@as(usize, 0), decision.?.pick.index);
        try std.testing.expect(held.menu.accepting(held.source, .{ .pick = before_pick.? }) == null);
        try std.testing.expectEqualDeep(before_pick, held.menu.drawnPick());
        const after = held.menu.shown.?;
        try std.testing.expectEqual(before.revision, after.revision);
        try std.testing.expectEqual(before.source, after.source);
        try std.testing.expectEqual(before.highlight, after.highlight);
        try std.testing.expectEqual(before.seen, after.seen);
        try std.testing.expectEqual(before.list.count, after.list.count);
        try std.testing.expectEqualStrings(before.list.typed, after.list.typed);
        for (before.list.shown(), after.list.shown()) |old, current| try std.testing.expectEqualDeep(old, current);
    }
    const accepted = held.menu.accept(held.source, decision.?);
    const entry = accepted.list.entries[accepted.highlight];
    try std.testing.expectEqualStrings("/rename", entry.shown);
    try std.testing.expectEqualStrings("rename ", entry.word);
    const change = commands.enter(held.source.draft.bytes, accepted);
    try std.testing.expect(change == .edit);
    try std.testing.expectEqualStrings("rename ", change.edit.text);
    try std.testing.expectEqual(@as(usize, "/".len), change.edit.start);
    try std.testing.expectEqual(@as(usize, "/ren".len), change.edit.end);
}

test "slash_menu close persists until edit and reopens hidden before a frame draws it" {
    for (std.enums.values(MenuTest.Start)) |start| {
        var held: MenuTest = undefined;
        held.init(start);
        if (held.menu.current(held.source)) |shown| shown.close();
        if (start == .drawn or start == .closed) {
            held.draw(true);
            try std.testing.expectEqual(.closed, held.menu.shown.?.seen);
            try std.testing.expectEqual(@as(usize, 0), held.menu.shown.?.rows());
            try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
            held.source = held.draft("/ren", "/ren".len, 8);
            try std.testing.expect(held.menu.current(held.source) == null);
            try std.testing.expectEqual(.hidden, held.menu.shown.?.seen);
            try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
            held.draw(true);
            try std.testing.expect(held.menu.accepting(held.source, .enter) != null);
        }
        held.menu = .{};
        try std.testing.expect(held.menu.current(held.source) == null);
        try std.testing.expect(held.menu.accepting(held.source, .{ .pick = held.first_pick }) == null);
        held.draw(false);
        try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
        held.draw(true);
        try std.testing.expect(held.menu.accepting(held.source, .enter) != null);
    }
}

test "slash_menu never applies a drawn effort row after its choices change" {
    var held: MenuTest = undefined;
    held.init(.none);
    held.source = held.draft("/effort ", "/effort ".len, 7);
    held.source.draft.context = .{ .model = "gpt-6.3-astra", .effort = .high };
    held.draw(true);
    const drawn = held.menu.drawnPick().?;
    held.source.draft.context.effort = .persistent;
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    try std.testing.expect(held.menu.accepting(held.source, .{ .pick = drawn }) == null);
    held.draw(true);
    try std.testing.expect(held.menu.accepting(held.source, .enter) != null);
    try std.testing.expect(held.menu.accepting(held.source, .{ .pick = drawn }) == null);
}

test "slash_menu effort model changes are new hidden lists until drawn" {
    const models = [_][]const u8{ "unlisted-model", "gpt-5.5", "gpt-4o" };
    for (models) |before| for (models) |after| {
        var held: MenuTest = undefined;
        held.init(.none);
        held.source = held.draft("/effort ", "/effort ".len, 7);
        held.source.draft.context.model = before;
        held.draw(true);
        held.menu.shown.?.highlight = held.menu.shown.?.list.count - 1;
        held.draw(true);
        const drawn = held.menu.drawnPick().?;
        try std.testing.expectEqualStrings("default", held.menu.shown.?.list.entries[drawn.index].word);
        held.source.draft.context.model = after;
        const same = std.mem.eql(u8, before, after);
        try std.testing.expectEqual(same, held.menu.accepting(held.source, .enter) != null);
        try std.testing.expectEqual(same, held.menu.accepting(held.source, .{ .pick = drawn }) != null);
        _ = held.menu.current(held.source);
        held.draw(true);
        const fresh = held.menu.accepting(held.source, .enter).?;
        if (same) {
            try std.testing.expectEqual(drawn.index, fresh.pick.index);
        } else {
            try std.testing.expectEqual(@as(usize, 0), fresh.pick.index);
            try std.testing.expect(held.menu.accepting(held.source, .{ .pick = drawn }) == null);
        }
        const shown = held.menu.accept(held.source, fresh);
        if (std.mem.eql(u8, after, "gpt-4o")) {
            try std.testing.expectEqual(@as(usize, 1), shown.list.count);
            try std.testing.expectEqualStrings("default", shown.list.entries[0].word);
        }
        if (std.mem.eql(u8, after, "unlisted-model")) try std.testing.expectEqual(@as(usize, 7), shown.list.count);
    };
}

test "slash_menu empty draft requests preserve pending selection and reject replaced rows" {
    var held: MenuTest = undefined;
    held.init(.none);
    held.source = MenuTest.requests(7, 90, false);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    held.draw(true);
    const drawn = held.menu.drawnPick().?;
    held.menu.current(held.source).?.move(true);
    const taken = held.menu.accepting(held.source, .enter).?;
    try std.testing.expectEqual(@as(usize, 1), taken.pick.index);
    try std.testing.expectEqual(@as(usize, 0), held.menu.accepting(held.source, .{ .pick = drawn }).?.pick.index);
    const shown = held.menu.accept(held.source, taken);
    const change = commands.enter("", shown);
    try std.testing.expect(change == .run);
    try std.testing.expectEqualStrings("/result second", change.run.text);
    held.source = MenuTest.requests(7, 91, true);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    try std.testing.expect(held.menu.accepting(held.source, .{ .pick = drawn }) == null);
    held.draw(true);
    const fresh = held.menu.accepting(held.source, .enter).?;
    try std.testing.expectEqual(@as(usize, 0), fresh.pick.index);
    const changed = held.menu.accept(held.source, fresh);
    try std.testing.expectEqualStrings("/result second", changed.list.entries[0].word);
    changed.close();
    held.draw(true);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    held.source = MenuTest.requests(8, 91, true);
    try std.testing.expect(held.menu.current(held.source) == null);
    held.draw(true);
    try std.testing.expect(held.menu.accepting(held.source, .enter) != null);
    held.menu = .{};
    try std.testing.expect(held.menu.shown == null);
    try std.testing.expect(held.menu.drawnPick() == null);
}

test "slash_menu current no match retains lifecycle until frame replaces or clears it" {
    var held: MenuTest = undefined;
    held.init(.drawn);
    held.menu.current(held.source).?.move(true);
    const kept_revision = held.menu.shown.?.revision;
    held.source = held.draft("ordinary message", "ordinary message".len, 8);
    try std.testing.expect(held.menu.current(held.source) == null);
    try std.testing.expectEqual(kept_revision, held.menu.shown.?.revision);
    try std.testing.expectEqual(@as(usize, 1), held.menu.shown.?.highlight);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    try std.testing.expect(held.menu.frame(held.source) == null);
    try std.testing.expect(held.menu.shown == null);
    held.source = held.draft("/re", "/re".len, 9);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
    held.draw(true);
    try std.testing.expectEqual(@as(usize, 0), held.menu.accepting(held.source, .enter).?.pick.index);
    try std.testing.expect(held.menu.frame(.none) == null);
    try std.testing.expect(held.menu.accepting(held.source, .enter) == null);
}

test "Tab takes a drawn row only when the menu takes it, the draft holds something and no card asks" {
    const flags = [_]bool{ false, true };
    for (flags) |row| for (flags) |typed| for (flags) |asking| {
        errdefer std.debug.print("row={} typed={} asking={}\n", .{ row, typed, asking });
        try std.testing.expectEqual(row and typed and !asking, (Tab{ .row = row, .typed = typed, .asking = asking }).takes());
    };
}

test "only a current row can take the draft or report its refusal" {
    var held: MenuTest = undefined;
    held.init(.drawn);
    const pick = held.menu.drawnPick().?;
    for ([_]How{ .enter, .{ .pick = pick } }) |how| {
        const offer = held.menu.accepting(held.source, how);
        try std.testing.expectEqual(pick, Row.resolve(offer, null).?.accepted.pick);
        try std.testing.expectEqual(.invalid, Row.resolve(offer, .invalid).?.refused);
    }
    held.source = held.draft("/ren", "/ren".len, 8);
    const stale = held.menu.accepting(held.source, .{ .pick = pick });
    try std.testing.expectEqual(null, Row.resolve(stale, null));
    try std.testing.expectEqual(null, Row.resolve(stale, .invalid));
}

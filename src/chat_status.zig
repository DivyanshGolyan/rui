//! The chat's status page: whether a read of it is owed, and which of two pages is on show while a
//! read writes the other. Pure: no allocator, no I/O. The shell reports asks, sends and reads, and
//! runs the reads this owes.

const std = @import("std");
const status_page = @import("status_page.zig");

pub const Status = struct {
    owed: bool = false,
    pages: [2]status_page.Session = undefined,
    shown: ?u1 = null,

    pub const Event = union(enum) {
        /// Chat info or a footer choice asks for the page.
        ask,
        /// A read that was owed the page answered.
        served,
        /// A command started. `panel_open` says chat info is open; `awaited` says a save waits
        /// for the page.
        command_started: struct { panel_open: bool, awaited: bool },
        /// A message was sent; `awaited` says a save waits for the page.
        message_sent: struct { awaited: bool },
        /// A read stored a page into the one `taking` names.
        stored,
    };

    pub const Effect = enum { none, poll_now };

    pub fn update(self: *Status, event: Event) Effect {
        switch (event) {
            .ask => {
                self.owed = true;
                return .poll_now;
            },
            .served => self.owed = false,
            // Starting work drops an ask nothing still waits for; during a command an open panel waits too.
            .command_started => |started| if (!started.panel_open and !started.awaited) {
                self.owed = false;
            },
            .message_sent => |sent| if (!sent.awaited) {
                self.owed = false;
            },
            .stored => self.shown = self.taking().index,
        }
        return .none;
    }

    /// What a read takes from the page: whether a read is owed, the page on show, and the slot it
    /// may write.
    pub const Read = struct { owed: bool, shown: ?*const status_page.Session, slot: u1, taking: *status_page.Session };

    pub fn read(self: *Status) Read {
        const taken = self.taking();
        return .{ .owed = self.owed, .shown = self.page(), .slot = taken.index, .taking = taken.page };
    }

    /// The page on show, if a read has stored one.
    pub fn page(self: *const Status) ?*const status_page.Session {
        const index = self.shown orelse return null;
        return &self.pages[index];
    }

    /// The page a read may write: never the one on show.
    pub fn taking(self: *Status) struct { index: u1, page: *status_page.Session } {
        const index: u1 = if (self.shown) |shown| ~shown else 0;
        return .{ .index = index, .page = &self.pages[index] };
    }
};

test "whether the chat owes a status read, across asks, answers, commands and messages" {
    const Step = Status.Event;
    const Case = struct { name: []const u8, steps: []const Step, owed: bool };
    const cases = [_]Case{
        .{ .name = "an ask owes a read", .steps = &.{.ask}, .owed = true },
        .{ .name = "an answer pays it", .steps = &.{ .ask, .served }, .owed = false },
        .{ .name = "a command drops an ask nothing waits for", .steps = &.{ .ask, .{ .command_started = .{ .panel_open = false, .awaited = false } } }, .owed = false },
        .{ .name = "a command keeps an ask an open panel waits for", .steps = &.{ .ask, .{ .command_started = .{ .panel_open = true, .awaited = false } } }, .owed = true },
        .{ .name = "a command keeps an ask a save waits for", .steps = &.{ .ask, .{ .command_started = .{ .panel_open = false, .awaited = true } } }, .owed = true },
        .{ .name = "a message drops an ask nothing waits for, even with the panel open", .steps = &.{ .ask, .{ .message_sent = .{ .awaited = false } } }, .owed = false },
        .{ .name = "a message keeps an ask a save waits for", .steps = &.{ .ask, .{ .message_sent = .{ .awaited = true } } }, .owed = true },
        .{ .name = "a command keeps an ask both an open panel and a save wait for", .steps = &.{ .ask, .{ .command_started = .{ .panel_open = true, .awaited = true } } }, .owed = true },
        .{ .name = "a stored page leaves the ask owed", .steps = &.{ .ask, .stored }, .owed = true },
        .{ .name = "nothing owed stays unowed", .steps = &.{ .{ .command_started = .{ .panel_open = true, .awaited = true } }, .{ .message_sent = .{ .awaited = true } } }, .owed = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var status: Status = .{};
        for (case.steps) |step| {
            const effect = status.update(step);
            try std.testing.expectEqual(if (step == .ask) Status.Effect.poll_now else .none, effect);
        }
        try std.testing.expectEqual(case.owed, status.owed);
    }
}

test "a read writes the page not on show, and the page it stored then shows" {
    var status: Status = .{};
    try std.testing.expect(status.page() == null);
    for (0..4) |round| {
        const before = status.page();
        const taken = status.taking();
        if (before) |shown| try std.testing.expect(shown != taken.page);
        status_page.sample(taken.page);
        try taken.page.label.set(if (round % 2 == 0) "even" else "odd");
        _ = status.update(.stored);
        try std.testing.expectEqual(taken.page, @constCast(status.page().?));
        try std.testing.expectEqualStrings(if (round % 2 == 0) "even" else "odd", status.page().?.label.slice());
    }
}

test "a read writes the page not on show and reports whether it is owed" {
    const Case = struct { steps: []const Status.Event, owed: bool, shown: ?u1, slot: u1 };
    const cases = [_]Case{
        .{ .steps = &.{}, .owed = false, .shown = null, .slot = 0 },
        .{ .steps = &.{.ask}, .owed = true, .shown = null, .slot = 0 },
        .{ .steps = &.{ .ask, .stored }, .owed = true, .shown = 0, .slot = 1 },
        .{ .steps = &.{ .ask, .stored, .served, .stored }, .owed = false, .shown = 1, .slot = 0 },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var status: Status = .{};
        for (case.steps) |step| _ = status.update(step);
        const read = status.read();
        try std.testing.expectEqual(case.owed, read.owed);
        try std.testing.expectEqual(case.slot, read.slot);
        try std.testing.expect(read.taking == &status.pages[case.slot]);
        if (case.shown) |index| try std.testing.expect(read.shown.? == &status.pages[index]) else try std.testing.expect(read.shown == null);
    }
}

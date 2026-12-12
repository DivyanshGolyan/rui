const std = @import("std");
const chat_status = @import("chat_status.zig");
const info_save = @import("chat_info_save.zig");

pub const Panel = struct {
    open: bool = false,
    save: info_save.Effect = .idle,
    footer: enum { ordinary, picker, sent } = .ordinary,
    status: chat_status.Status = .{},

    pub const Event = union(enum) {
        open,
        close,
        save: info_save.Event,
        ask,
        served,
        command_started,
        message_sent,
        stored,
    };

    pub const Effect = chat_status.Status.Effect;

    pub fn update(self: *Panel, event: Event) Effect {
        const awaited = info_save.awaitingCurrent(self.save);
        const transition: ?info_save.Event = switch (event) {
            .save => |step| step,
            .served => .status_refreshed,
            else => null,
        };
        if (transition) |step| {
            self.save = info_save.step(self.save, step);
            if (step == .started) self.footer = if (step.started == .footer_edit) .picker else .ordinary;
            if (!info_save.saving(self.save)) self.footer = .ordinary;
        }
        return switch (event) {
            .open => {
                self.open = true;
                return self.status.update(.ask);
            },
            .close => {
                self.open = false;
                return .none;
            },
            .save => |step| {
                return switch (step) {
                    .edit_done => if (info_save.awaitingCurrent(self.save)) self.status.update(.ask) else .none,
                    .receipt_observed => self.status.update(.ask),
                    else => .none,
                };
            },
            .ask => self.status.update(.ask),
            .served => {
                return self.status.update(.served);
            },
            .command_started => self.status.update(.{ .command_started = .{ .panel_open = self.open, .awaited = awaited } }),
            .message_sent => {
                if (self.footer == .picker) self.footer = .sent;
                return self.status.update(.{ .message_sent = .{ .awaited = awaited } });
            },
            .stored => self.status.update(.stored),
        };
    }

    pub fn shown(self: *const Panel) bool {
        return self.open;
    }

    pub fn statusRead(self: *Panel) chat_status.Status.Read {
        return self.status.read();
    }

    pub fn statusPage(self: *const Panel) ?*const @import("status_page.zig").Session {
        return self.status.page();
    }

    pub fn footerEdit(self: *const Panel) bool {
        return self.footer != .ordinary;
    }

    pub fn currentUnknown(self: *const Panel) bool {
        return info_save.currentUnknown(self.save, self.footer == .picker);
    }

    pub fn saveEffect(self: *const Panel) info_save.Effect {
        return self.save;
    }

    pub fn covers(self: *const Panel, choice_shown: bool) bool {
        return self.open or choice_shown;
    }

    pub fn watched(self: *const Panel, footer_choice: bool) bool {
        return self.open or footer_choice or info_save.awaitingCurrent(self.save);
    }
};

test "the panel owes a status read for opens and asks, edits and receipts that wait for the page, and keeps it while the panel or a save waits" {
    const Step = Panel.Event;
    const Case = struct { name: []const u8, steps: []const Step, owed: bool, save: info_save.Effect = .idle };
    const cases = [_]Case{
        .{ .name = "opening the panel asks", .steps = &.{.open}, .owed = true },
        .{ .name = "a footer ask", .steps = &.{.ask}, .owed = true },
        .{ .name = "a command keeps the open panel's ask", .steps = &.{ .open, .command_started }, .owed = true },
        .{ .name = "a command drops a closed panel's ask", .steps = &.{ .open, .close, .command_started }, .owed = false },
        .{ .name = "a message drops the open panel's ask", .steps = &.{ .open, .message_sent }, .owed = false },
        .{ .name = "a saved edit owes a read and keeps it through a message", .steps = &.{ .{ .save = .{ .started = .edit } }, .{ .save = .{ .edit_done = .saved } }, .message_sent }, .owed = true, .save = .refreshing },
        .{ .name = "an unconfirmed edit owes a read", .steps = &.{ .{ .save = .{ .started = .edit } }, .{ .save = .{ .edit_done = .unconfirmed } } }, .owed = true, .save = .refreshing_unconfirmed },
        .{ .name = "a failed edit owes nothing", .steps = &.{ .{ .save = .{ .started = .edit } }, .{ .save = .{ .edit_done = .failed } } }, .owed = false, .save = .failed },
        .{ .name = "a receipt owes a read even during a copy", .steps = &.{ .{ .save = .{ .started = .copy } }, .{ .save = .receipt_observed } }, .owed = true, .save = .copy },
        .{ .name = "the answer refreshes a waiting save", .steps = &.{ .{ .save = .{ .started = .edit } }, .{ .save = .{ .edit_done = .saved } }, .served }, .owed = false, .save = .saved },
        .{ .name = "the answer leaves an unconfirmed save unconfirmed", .steps = &.{ .{ .save = .{ .started = .edit } }, .{ .save = .{ .edit_done = .unconfirmed } }, .served }, .owed = false, .save = .unconfirmed },
        .{ .name = "a stored page leaves the ask owed", .steps = &.{ .ask, .stored }, .owed = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var panel: Panel = .{};
        var polled = false;
        for (case.steps) |step| polled = panel.update(step) == .poll_now or polled;
        try std.testing.expectEqual(case.owed, panel.status.owed);
        try std.testing.expectEqual(case.save, panel.save);
        if (case.owed) try std.testing.expect(polled);
    }
}

test "a read watches the page while the panel is open, a footer choice shows it, or a save waits for it" {
    var panel: Panel = .{};
    try std.testing.expect(!panel.watched(false));
    try std.testing.expect(panel.watched(true));
    _ = panel.update(.open);
    try std.testing.expect(panel.watched(false));
    _ = panel.update(.close);
    _ = panel.update(.{ .save = .{ .started = .edit } });
    try std.testing.expect(!panel.watched(false));
    _ = panel.update(.{ .save = .{ .edit_done = .saved } });
    try std.testing.expect(panel.watched(false));
}

test "every panel event, from every save with the panel open or closed, owes, polls and steps the save as its rule says" {
    const events = [_]Panel.Event{
        .open,                                       .close,
        .ask,                                        .served,
        .command_started,                            .message_sent,
        .stored,                                     .{ .save = .{ .started = .edit } },
        .{ .save = .{ .edit_done = .saved } },       .{ .save = .{ .edit_done = .failed } },
        .{ .save = .{ .edit_done = .unconfirmed } }, .{ .save = .receipt_observed },
        .{ .save = .copy_failed },                   .{ .save = .{ .archive_answered = .requested } },
    };
    for ([_]bool{ false, true }) |open| for (std.enums.values(info_save.Effect)) |save| for ([_]bool{ false, true }) |owed| for (events) |event| {
        errdefer std.debug.print("open={} save={s} owed={} event={s}\n", .{ open, @tagName(save), owed, @tagName(event) });
        var panel: Panel = .{ .open = open, .save = save };
        panel.status.owed = owed;
        const waiting = info_save.awaitingCurrent(save);
        const effect = panel.update(event);
        const want_save: info_save.Effect = switch (event) {
            .save => |step| info_save.step(save, step),
            .served => info_save.step(save, .status_refreshed),
            else => save,
        };
        const asks = switch (event) {
            .open, .ask => true,
            .save => |step| switch (step) {
                .edit_done => info_save.awaitingCurrent(want_save),
                .receipt_observed => true,
                else => false,
            },
            else => false,
        };
        const want_owed = asks or switch (event) {
            .served => false,
            .command_started => owed and (open or waiting),
            .message_sent => owed and waiting,
            else => owed,
        };
        try std.testing.expectEqual(want_save, panel.save);
        try std.testing.expectEqual(want_owed, panel.status.owed);
        try std.testing.expectEqual(if (asks) Panel.Effect.poll_now else .none, effect);
        try std.testing.expectEqual(switch (event) {
            .open => true,
            .close => false,
            else => open,
        }, panel.open);
    };
}

test "chat info covers the chat while the panel is open or a footer choice shows on its own" {
    const cases = [_]struct { open: bool, choice_shown: bool, covers: bool }{
        .{ .open = false, .choice_shown = false, .covers = false },
        .{ .open = false, .choice_shown = true, .covers = true },
        .{ .open = true, .choice_shown = false, .covers = true },
        .{ .open = true, .choice_shown = true, .covers = true },
    };
    for (cases) |case| {
        var panel: Panel = .{};
        if (case.open) _ = panel.update(.open);
        try std.testing.expectEqual(case.covers, panel.covers(case.choice_shown));
    }
}

test "chat footer save origin follows the edit through refresh and clears on settlement" {
    for ([_]info_save.Kind{ .edit, .footer_edit }) |kind| for (std.enums.values(info_save.EditResult)) |result| {
        var panel: Panel = .{};
        _ = panel.update(.{ .save = .{ .started = kind } });
        _ = panel.update(.close);
        try std.testing.expectEqual(kind == .footer_edit, panel.footerEdit());
        _ = panel.update(.{ .save = .{ .edit_done = result } });
        try std.testing.expectEqual(kind == .footer_edit and result != .failed, panel.footerEdit());
        _ = panel.update(.served);
        try std.testing.expect(!panel.footerEdit());
        _ = panel.update(.{ .save = .receipt_observed });
        try std.testing.expect(!panel.footerEdit());
    };
}

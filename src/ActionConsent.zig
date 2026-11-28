const std = @import("std");
const policy = @import("session_consent.zig");
const Self = @This();

request: ?u64 = null,
drawn: ?u64 = null,
highlight: policy.Choice = .allow_once,
pressed: ?policy.Decision = null,
row: policy.Row = .selector,

pub const Input = union(enum) {
    left,
    right,
    enter,
    press: ?policy.Choice,
    release: ?policy.Choice,
    cancel,
    other,
};

/// `reset` is a new request or a withdrawal: the row returns to the selector whatever it held.
pub const RowKey = enum { printable, paste, escape, enter, arrows, screen, other, reset };
pub const Route = enum { selector, draft, screen, blocked };
pub const RowStep = struct { row: policy.Row, route: Route };

pub fn rowStep(row: policy.Row, key: RowKey) RowStep {
    if (key == .reset) return .{ .row = .selector, .route = .selector };
    if (row == .draft) return switch (key) {
        .escape => .{ .row = .selector, .route = .blocked },
        .enter => .{ .row = .draft, .route = .blocked },
        else => .{ .row = .draft, .route = .draft },
    };
    return switch (key) {
        .printable, .paste => .{ .row = .draft, .route = .draft },
        .escape, .screen => .{ .row = .selector, .route = .screen },
        .enter, .arrows, .other => .{ .row = .selector, .route = .selector },
        .reset => unreachable,
    };
}

/// The one writer of the row: it applies `rowStep` and drops a press the move leaves behind.
pub fn route(self: *Self, key: RowKey) Route {
    const step = rowStep(self.row, key);
    if (step.row != self.row or key == .reset) self.pressed = null;
    self.row = step.row;
    return step.route;
}

pub const Event = union(enum) { adopt: u64, withdraw };

/// The one decision table for the request: a new request or a withdrawal clears the card's draw, highlight, press and row together.
pub fn apply(self: *Self, event: Event) void {
    switch (event) {
        .adopt => |action| {
            if (self.request == action) return;
            self.request = action;
        },
        .withdraw => self.request = null,
    }
    self.drawn = null;
    self.highlight = .allow_once;
    _ = self.route(.reset);
}

pub fn adopt(self: *Self, action: u64) void {
    self.apply(.{ .adopt = action });
}

pub fn withdraw(self: *Self) void {
    self.apply(.withdraw);
}

pub fn draw(self: *Self) bool {
    const changed = self.drawn != self.request;
    self.drawn = self.request;
    return changed and self.drawn != null;
}

pub fn handle(self: *Self, input: Input, pasting: bool) ?policy.Decision {
    const pressed = self.pressed;
    self.pressed = null;
    if (pasting or self.row != .selector) return null;
    const request = self.request orelse return null;
    if (self.drawn != request) return null;
    const choice: policy.Choice = switch (input) {
        .press => |choice| {
            if (choice) |value| self.pressed = .{ .action = request, .choice = value };
            return null;
        },
        .release => |choice| release: {
            const held = pressed orelse return null;
            if (held.action != request or choice != held.choice) return null;
            break :release held.choice;
        },
        .left => {
            self.highlight = .allow_once;
            return null;
        },
        .right => {
            self.highlight = .deny;
            return null;
        },
        .enter => self.highlight,
        .other, .cancel => return null,
    };
    const decision: policy.Decision = .{ .action = self.drawn.?, .choice = choice };
    self.withdraw();
    return decision;
}

test "Action consent decides only the request the card drew" {
    var consent: Self = .{};
    consent.adopt(41);
    try std.testing.expectEqual(null, consent.handle(.enter, false));
    try std.testing.expect(consent.draw());
    try std.testing.expect(!consent.draw());
    consent.adopt(52);
    try std.testing.expectEqual(null, consent.handle(.enter, false));
    try std.testing.expectEqual(null, consent.handle(.{ .press = .deny }, false));
    try std.testing.expectEqual(null, consent.handle(.{ .release = .deny }, false));
    try std.testing.expect(consent.draw());
    try std.testing.expectEqual(policy.Decision{ .action = 52, .choice = .allow_once }, consent.handle(.enter, false).?);
    try std.testing.expectEqual(null, consent.handle(.enter, false));
}

test "Action consent ignores typing and defaults each request to Allow once" {
    var consent: Self = .{};
    consent.adopt(17);
    _ = consent.draw();
    try std.testing.expectEqual(null, consent.handle(.right, false));
    consent.adopt(17);
    try std.testing.expectEqual(null, consent.handle(.other, false));
    try std.testing.expectEqual(policy.Decision{ .action = 17, .choice = .deny }, consent.handle(.enter, false).?);
    consent.adopt(29);
    _ = consent.draw();
    _ = consent.handle(.right, false);
    _ = consent.handle(.left, false);
    try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?);
    consent.adopt(31);
    _ = consent.draw();
    try std.testing.expectEqual(policy.Choice.allow_once, consent.highlight);
    try std.testing.expectEqual(null, consent.handle(.{ .press = .deny }, false));
    try std.testing.expectEqual(policy.Decision{ .action = 31, .choice = .deny }, consent.handle(.{ .release = .deny }, false).?);
}

test "Action consent marked paste never chooses even across request replacement" {
    var consent: Self = .{};
    consent.adopt(17);
    _ = consent.draw();
    consent.withdraw();
    consent.adopt(29);
    _ = consent.draw();
    for ([_]Input{ .left, .right, .enter, .{ .press = .deny }, .{ .release = .deny }, .other }) |input|
        try std.testing.expectEqual(null, consent.handle(input, true));
    try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?);
}

test "SUI-202 the consent row moves by one table over every key, kept draft and reset" {
    const Case = struct { key: RowKey, choice: RowStep, draft: RowStep };
    const cases = [_]Case{
        .{ .key = .printable, .choice = .{ .row = .draft, .route = .draft }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .paste, .choice = .{ .row = .draft, .route = .draft }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .escape, .choice = .{ .row = .selector, .route = .screen }, .draft = .{ .row = .selector, .route = .blocked } },
        .{ .key = .enter, .choice = .{ .row = .selector, .route = .selector }, .draft = .{ .row = .draft, .route = .blocked } },
        .{ .key = .arrows, .choice = .{ .row = .selector, .route = .selector }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .screen, .choice = .{ .row = .selector, .route = .screen }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .other, .choice = .{ .row = .selector, .route = .selector }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .reset, .choice = .{ .row = .selector, .route = .selector }, .draft = .{ .row = .selector, .route = .selector } },
    };
    for ([_][]const u8{ "", "kept draft", "first line\nsecond line" }) |draft| {
        for ([_]policy.Row{ .selector, .draft }) |row| for (cases) |case| {
            errdefer std.debug.print("row={s}, key={s}, kept draft={s}\n", .{ @tagName(row), @tagName(case.key), draft });
            var consent: Self = .{};
            consent.adopt(17);
            consent.row = row;
            const expected = if (row == .selector) case.choice else case.draft;
            const step = rowStep(row, case.key);
            try std.testing.expectEqual(expected.row, step.row);
            try std.testing.expectEqual(expected.route, step.route);
            try std.testing.expectEqual(expected.route, consent.route(case.key));
            try std.testing.expectEqual(expected.row, consent.row);
            consent.adopt(29);
            try std.testing.expectEqual(policy.Row.selector, consent.row);
        };
    }
}

test "SUI-202 adopt and withdraw reset the card through one table" {
    const Start = enum { plain, pressed, moved_right, draft };
    const Step = enum { adopt_new, adopt_same, withdraw };
    for ([_]Start{ .plain, .pressed, .moved_right, .draft }) |start| {
        for ([_]Step{ .adopt_new, .adopt_same, .withdraw }) |step| {
            errdefer std.debug.print("start={s}, step={s}\n", .{ @tagName(start), @tagName(step) });
            var consent: Self = .{};
            consent.adopt(17);
            _ = consent.draw();
            switch (start) {
                .plain => {},
                .pressed => _ = consent.handle(.{ .press = .deny }, false),
                .moved_right => _ = consent.handle(.right, false),
                .draft => _ = consent.route(.printable),
            }
            switch (step) {
                .adopt_new => consent.adopt(29),
                .adopt_same => consent.adopt(17),
                .withdraw => consent.withdraw(),
            }
            if (step == .adopt_same) {
                // Same request: nothing resets, so the start state holds.
                try std.testing.expectEqual(@as(?u64, 17), consent.request);
                try std.testing.expectEqual(@as(?u64, 17), consent.drawn);
                try std.testing.expectEqual(if (start == .moved_right) policy.Choice.deny else policy.Choice.allow_once, consent.highlight);
                try std.testing.expectEqual(start == .pressed, consent.pressed != null);
                try std.testing.expectEqual(if (start == .draft) policy.Row.draft else policy.Row.selector, consent.row);
                continue;
            }
            // A new request or a withdrawal clears the draw, highlight, press and row.
            try std.testing.expectEqual(if (step == .adopt_new) @as(?u64, 29) else null, consent.request);
            try std.testing.expectEqual(@as(?u64, null), consent.drawn);
            try std.testing.expectEqual(policy.Choice.allow_once, consent.highlight);
            try std.testing.expectEqual(@as(?policy.Decision, null), consent.pressed);
            try std.testing.expectEqual(policy.Row.selector, consent.row);
            if (step == .adopt_new) {
                // The reset card decides only the new request, from its default choice.
                try std.testing.expect(consent.draw());
                try std.testing.expectEqual(null, consent.handle(.{ .release = .deny }, false));
                try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?);
            } else {
                try std.testing.expect(!consent.draw());
                try std.testing.expectEqual(null, consent.handle(.enter, false));
            }
        }
    }
}

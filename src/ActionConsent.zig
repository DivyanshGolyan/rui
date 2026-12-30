const std = @import("std");
const policy = @import("session_consent.zig");
const Self = @This();

prepared: ?u64 = null,
request: ?Request = null,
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

pub const RowKey = enum { printable, paste_open, paste_finish, escape, enter, arrows, screen, other, reset };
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
        .printable, .paste_finish => .{ .row = .draft, .route = .draft },
        .paste_open => .{ .row = .selector, .route = .draft },
        .escape, .screen => .{ .row = .selector, .route = .screen },
        .enter, .arrows, .other => .{ .row = .selector, .route = .selector },
        .reset => unreachable,
    };
}

pub fn route(self: *Self, key: RowKey) Route {
    const step = rowStep(self.row, key);
    if (step.row != self.row or key == .reset) self.pressed = null;
    self.row = step.row;
    return step.route;
}

pub const Request = struct { action: u64, complete: bool };
pub const Event = union(enum) { prepared: ?u64, held, adopt: Request, withdraw };

pub fn apply(self: *Self, event: Event) void {
    switch (event) {
        .prepared => |action| {
            self.prepared = action;
            return;
        },
        .held => {
            self.prepared = null;
            return;
        },
        .adopt => |request| {
            self.prepared = null;
            if (self.request) |current| if (std.meta.eql(current, request)) return;
            self.request = request;
        },
        .withdraw => self.request = null,
    }
    self.drawn = null;
    self.highlight = .allow_once;
    _ = self.route(.reset);
}

pub const Observed = struct { held: bool, awaited: ?u64 };

pub fn observe(self: *Self, facts: Observed) bool {
    if (facts.held) self.apply(.held);
    const request = self.request orelse return false;
    if (!facts.held and facts.awaited == request.action) return false;
    self.apply(.withdraw);
    return true;
}

pub fn focus(self: *const Self) policy.Row {
    return self.row;
}

pub const Offers = struct {
    pending: ?u64 = null,
    current: ?Request = null,
};

pub fn offers(self: *const Self) Offers {
    return .{ .pending = self.prepared, .current = self.request };
}

pub fn actionId(self: *const Self) ?u64 {
    return if (self.request) |request| request.action else null;
}

pub fn asking(self: *const Self) bool {
    return self.request != null;
}

pub fn previewLimited(self: *const Self) bool {
    const request = self.request orelse return false;
    return !request.complete;
}

pub fn ready(self: *const Self) ?u64 {
    return self.prepared;
}

pub fn draw(self: *Self) bool {
    const action = self.actionId();
    const changed = self.drawn != action;
    self.drawn = action;
    return changed and self.drawn != null;
}

fn displayed(self: *const Self) ?Request {
    const request = self.request orelse return null;
    return if (self.drawn == request.action) request else null;
}

pub fn handle(self: *Self, input: Input, pasting: bool) ?policy.Outcome {
    const pressed = self.pressed;
    self.pressed = null;
    if (pasting or self.row != .selector) return null;
    const request = self.displayed() orelse return null;
    const choice: policy.Choice = switch (input) {
        .press => |choice| {
            if (choice) |value| self.pressed = .{ .action = request.action, .choice = value };
            return null;
        },
        .release => |choice| release: {
            const held = pressed orelse return null;
            if (held.action != request.action or choice != held.choice) return null;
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
    return self.choose(.{ .action = request.action, .choice = choice });
}

pub fn choose(self: *Self, decision: policy.Decision) ?policy.Outcome {
    const request = self.displayed() orelse return null;
    if (request.action != decision.action) return null;
    if (decision.choice == .allow_once and self.previewLimited()) return .preview_limit;
    self.apply(.withdraw);
    return .{ .decision = decision };
}

test "Action consent decides only the request the card drew" {
    var consent: Self = .{};
    consent.apply(.{ .adopt = .{ .action = 41, .complete = true } });
    try std.testing.expectEqual(null, consent.handle(.enter, false));
    try std.testing.expect(consent.draw());
    try std.testing.expect(!consent.draw());
    consent.apply(.{ .adopt = .{ .action = 52, .complete = true } });
    try std.testing.expectEqual(null, consent.handle(.enter, false));
    try std.testing.expectEqual(null, consent.handle(.{ .press = .deny }, false));
    try std.testing.expectEqual(null, consent.handle(.{ .release = .deny }, false));
    try std.testing.expect(consent.draw());
    try std.testing.expectEqual(policy.Decision{ .action = 52, .choice = .allow_once }, consent.handle(.enter, false).?.decision);
    try std.testing.expectEqual(null, consent.handle(.enter, false));
}

test "Action consent ignores typing and defaults each request to Allow once" {
    var consent: Self = .{};
    consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
    _ = consent.draw();
    try std.testing.expectEqual(null, consent.handle(.right, false));
    consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
    try std.testing.expectEqual(null, consent.handle(.other, false));
    try std.testing.expectEqual(policy.Decision{ .action = 17, .choice = .deny }, consent.handle(.enter, false).?.decision);
    consent.apply(.{ .adopt = .{ .action = 29, .complete = true } });
    _ = consent.draw();
    _ = consent.handle(.right, false);
    _ = consent.handle(.left, false);
    try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?.decision);
    consent.apply(.{ .adopt = .{ .action = 31, .complete = true } });
    _ = consent.draw();
    try std.testing.expectEqual(policy.Choice.allow_once, consent.highlight);
    try std.testing.expectEqual(null, consent.handle(.{ .press = .deny }, false));
    try std.testing.expectEqual(policy.Decision{ .action = 31, .choice = .deny }, consent.handle(.{ .release = .deny }, false).?.decision);
}

test "Action consent marked paste never chooses even across request replacement" {
    var consent: Self = .{};
    consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
    _ = consent.draw();
    consent.apply(.withdraw);
    consent.apply(.{ .adopt = .{ .action = 29, .complete = true } });
    _ = consent.draw();
    for ([_]Input{ .left, .right, .enter, .{ .press = .deny }, .{ .release = .deny }, .other }) |input|
        try std.testing.expectEqual(null, consent.handle(input, true));
    try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?.decision);
}

test "SUI-202 the consent row moves by one table over every key, kept draft and reset" {
    const Case = struct { key: RowKey, choice: RowStep, draft: RowStep };
    const cases = [_]Case{
        .{ .key = .printable, .choice = .{ .row = .draft, .route = .draft }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .paste_open, .choice = .{ .row = .selector, .route = .draft }, .draft = .{ .row = .draft, .route = .draft } },
        .{ .key = .paste_finish, .choice = .{ .row = .draft, .route = .draft }, .draft = .{ .row = .draft, .route = .draft } },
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
            consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
            consent.row = row;
            const expected = if (row == .selector) case.choice else case.draft;
            const step = rowStep(row, case.key);
            try std.testing.expectEqual(expected.row, step.row);
            try std.testing.expectEqual(expected.route, step.route);
            try std.testing.expectEqual(expected.route, consent.route(case.key));
            try std.testing.expectEqual(expected.row, consent.row);
            consent.apply(.{ .adopt = .{ .action = 29, .complete = true } });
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
            consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
            _ = consent.draw();
            switch (start) {
                .plain => {},
                .pressed => _ = consent.handle(.{ .press = .deny }, false),
                .moved_right => _ = consent.handle(.right, false),
                .draft => _ = consent.route(.printable),
            }
            switch (step) {
                .adopt_new => consent.apply(.{ .adopt = .{ .action = 29, .complete = true } }),
                .adopt_same => consent.apply(.{ .adopt = .{ .action = 17, .complete = true } }),
                .withdraw => consent.apply(.withdraw),
            }
            if (step == .adopt_same) {
                try std.testing.expectEqual(@as(?u64, 17), consent.actionId());
                try std.testing.expectEqual(@as(?u64, 17), consent.drawn);
                try std.testing.expectEqual(if (start == .moved_right) policy.Choice.deny else policy.Choice.allow_once, consent.highlight);
                try std.testing.expectEqual(start == .pressed, consent.pressed != null);
                try std.testing.expectEqual(if (start == .draft) policy.Row.draft else policy.Row.selector, consent.row);
                continue;
            }
            try std.testing.expectEqual(if (step == .adopt_new) @as(?u64, 29) else null, consent.actionId());
            try std.testing.expectEqual(@as(?u64, null), consent.drawn);
            try std.testing.expectEqual(policy.Choice.allow_once, consent.highlight);
            try std.testing.expectEqual(@as(?policy.Decision, null), consent.pressed);
            try std.testing.expectEqual(policy.Row.selector, consent.row);
            if (step == .adopt_new) {
                try std.testing.expect(consent.draw());
                try std.testing.expectEqual(null, consent.handle(.{ .release = .deny }, false));
                try std.testing.expectEqual(policy.Decision{ .action = 29, .choice = .allow_once }, consent.handle(.enter, false).?.decision);
            } else {
                try std.testing.expect(!consent.draw());
                try std.testing.expectEqual(null, consent.handle(.enter, false));
            }
        }
    }
}

test "a prepared action waits for the card, a hold drops it, and showing it leaves the card as it was" {
    const Step = enum { prepared, prepared_none, held, adopt_it, adopt_other, withdraw };
    const Case = struct { steps: []const Step, ready: ?u64, request: ?u64, highlight: policy.Choice = .allow_once };
    const cases = [_]Case{
        .{ .steps = &.{}, .ready = null, .request = 17, .highlight = .deny },
        .{ .steps = &.{.prepared}, .ready = 29, .request = 17, .highlight = .deny },
        .{ .steps = &.{ .prepared, .prepared_none }, .ready = null, .request = 17, .highlight = .deny },
        .{ .steps = &.{ .prepared, .held }, .ready = null, .request = 17, .highlight = .deny },
        .{ .steps = &.{ .prepared, .withdraw }, .ready = 29, .request = null },
        .{ .steps = &.{ .prepared, .adopt_it }, .ready = null, .request = 29 },
        .{ .steps = &.{ .prepared, .adopt_other }, .ready = null, .request = 41 },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var consent: Self = .{};
        consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
        _ = consent.draw();
        _ = consent.handle(.right, false);
        for (case.steps) |step| consent.apply(switch (step) {
            .prepared => .{ .prepared = 29 },
            .prepared_none => .{ .prepared = null },
            .held => .held,
            .adopt_it => .{ .adopt = .{ .action = 29, .complete = true } },
            .adopt_other => .{ .adopt = .{ .action = 41, .complete = true } },
            .withdraw => .withdraw,
        });
        try std.testing.expectEqual(case.ready, consent.ready());
        try std.testing.expectEqual(case.request, consent.actionId());
        try std.testing.expectEqual(case.request != null, consent.asking());
        try std.testing.expectEqual(case.highlight, consent.highlight);
    }
}

test "a read withdraws the card while the chat is held or once the Session no longer awaits its action" {
    const Case = struct { request: ?u64, held: bool, awaited: ?u64, withdrew: bool, ready: ?u64 };
    const cases = [_]Case{
        .{ .request = null, .held = false, .awaited = null, .withdrew = false, .ready = 29 },
        .{ .request = null, .held = true, .awaited = null, .withdrew = false, .ready = null },
        .{ .request = 17, .held = false, .awaited = 17, .withdrew = false, .ready = 29 },
        .{ .request = 17, .held = false, .awaited = 41, .withdrew = true, .ready = 29 },
        .{ .request = 17, .held = false, .awaited = null, .withdrew = true, .ready = 29 },
        .{ .request = 17, .held = true, .awaited = 17, .withdrew = true, .ready = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var consent: Self = .{};
        if (case.request) |action| consent.apply(.{ .adopt = .{ .action = action, .complete = true } });
        consent.apply(.{ .prepared = 29 });
        try std.testing.expectEqual(case.withdrew, consent.observe(.{ .held = case.held, .awaited = case.awaited }));
        try std.testing.expectEqual(if (case.withdrew) null else case.request, consent.actionId());
        try std.testing.expectEqual(case.ready, consent.ready());
    }
}

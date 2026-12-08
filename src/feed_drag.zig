//! A press over the chat feed that the person holds and drags: whether it copies or quotes, where
//! it began and where it reached, the link it may click, its phase and its edge scrolling. The feed
//! view finds spots and runs the copy; every rule for the held press is here.

const std = @import("std");
const copy_gesture = @import("copy_gesture.zig");
const interruption = @import("interruption.zig");
const text_drag = @import("text_drag.zig");

/// `Spot` is a place in the feed's text, `Quote` what a quote inserts into, `Link` the link-click
/// machine, `View` the feed position the drag was last drawn from and `Size` the feed's size.
pub fn Selection(comptime Spot: type, comptime Quote: type, comptime Link: type, comptime View: type, comptime Size: type) type {
    return struct {
        const Self = @This();

        pub const Purpose = union(enum) { copy, quote: Quote };
        /// What a cancel did: dropped the press, held it as cancelled until release, or left it alone.
        pub const Cancel = enum { dropped, cancelled, kept };
        /// What a pointer event does to a cancelled copy: swallow it, end the press, or pass it on.
        pub const Stale = enum { pass, consume, consume_and_end, end };
        /// What a drag does: nothing, swallow it, or move the head (first move starts the drag).
        pub const Drag = enum { ignore, consume, start, update };
        /// What a release finishes: nothing, a click at the press, or a copy of the dragged range.
        pub const Release = enum { none, click, copy };

        purpose: Purpose = .copy,
        plain: bool = false,
        link: Link = .{},
        press: text_drag.Cell,
        size: Size = .{},
        anchor: Spot,
        head: Spot,
        phase: copy_gesture.Phase = .pressed,
        edge_scroll: text_drag.EdgeScroll = .{},
        view: ?View = null,
        row: u32 = 0,

        pub fn begin(purpose: Purpose, plain: bool, at: text_drag.Cell, size: Size, spot: Spot) Self {
            return .{ .purpose = purpose, .plain = plain, .press = at, .size = size, .anchor = spot, .head = spot, .phase = copy_gesture.step(.idle, .press).phase };
        }

        pub fn held(self: *const Self) interruption.Held {
            return switch (self.purpose) {
                .copy => .feed_copy,
                .quote => .feed_quote,
            };
        }

        pub fn isQuote(self: *const Self) bool {
            return self.purpose == .quote;
        }

        /// What a quote inserts into; null for a copy.
        pub fn quoted(self: *const Self) ?Quote {
            return switch (self.purpose) {
                .copy => null,
                .quote => |quote| quote,
            };
        }

        pub fn dragging(self: *const Self) bool {
            return self.phase == .dragging;
        }

        /// Pressed or dragging: the person still holds the button.
        pub fn holding(self: *const Self) bool {
            return self.phase == .pressed or self.phase == .dragging;
        }

        pub fn cancelled(self: *const Self) bool {
            return self.phase == .cancelled;
        }

        /// A quote is dropped outright; a copy waits, cancelled, for its release.
        pub fn cancel(self: *Self) Cancel {
            if (self.purpose != .copy) return .dropped;
            const transition = copy_gesture.step(self.phase, .cancel);
            if (transition.effect != .cancel) return .kept;
            self.phase = transition.phase;
            _ = self.link.step(.cancel);
            self.edge_scroll = .{};
            return .cancelled;
        }

        /// A pointer event while a copy is cancelled: drags and the release are swallowed until the press ends.
        pub fn stale(self: *Self, input: copy_gesture.Input) Stale {
            if (self.purpose != .copy or self.phase != .cancelled) return .pass;
            const transition = copy_gesture.step(self.phase, input);
            self.phase = transition.phase;
            return switch (transition.effect) {
                .consume_drag => .consume,
                .consume_release => .consume_and_end,
                .restart, .retire => .end,
                else => .pass,
            };
        }

        /// Whether bare motion shows the button is up, so a copy's press is over.
        pub fn retiredByMotion(self: *const Self) bool {
            if (self.purpose != .copy) return false;
            return copy_gesture.step(self.phase, .motion).effect == .retire;
        }

        /// Whether a new press replaces this one.
        pub fn replacedByPress(self: *const Self) bool {
            if (self.purpose == .quote) return true;
            return copy_gesture.step(self.phase, .press).effect == .restart;
        }

        /// Whether a copy drawn at another size, or a quote whose frame went stale, ends.
        pub fn outdated(self: *const Self, size: Size, current: bool) bool {
            return (self.purpose == .copy and self.size.width != 0 and !std.meta.eql(self.size, size)) or !current;
        }

        pub fn drag(self: *Self, at: text_drag.Cell) Drag {
            const transition = copy_gesture.step(self.phase, .{ .drag = !std.meta.eql(at, self.press) });
            self.phase = transition.phase;
            return switch (transition.effect) {
                .start_drag => blk: {
                    _ = self.link.step(.drag);
                    break :blk .start;
                },
                .update_drag => .update,
                .consume_drag => .consume,
                else => .ignore,
            };
        }

        /// The head reached `head`, drawn from `view` at `row`; `edge_row` is the pointer's row in a feed `height` tall.
        pub fn reached(self: *Self, head: Spot, view: ?View, row: u32, edge_row: i32, height: u16, now_ms: u64) void {
            self.head = head;
            self.view = view;
            self.row = row;
            self.edge_scroll.held(edge_row, height, now_ms);
        }

        /// Ends the press. A quote finishes only when it was dragged and released with the left button
        /// (or none); `left` says which button let go.
        pub fn release(self: *Self, at: text_drag.Cell, left: bool) Release {
            const was_dragging = self.phase == .dragging;
            const transition = copy_gesture.step(self.phase, .{ .release = std.meta.eql(at, self.press) });
            self.phase = transition.phase;
            const finished: Release = switch (transition.effect) {
                .finish_click => .click,
                .finish_copy => .copy,
                else => return .none,
            };
            if (self.purpose == .quote and (!was_dragging or !left)) return .none;
            return finished;
        }
    };
}

const TestLink = struct {
    armed: bool = false,
    fn step(self: *TestLink, input: enum { drag, cancel }) ?void {
        _ = input;
        self.armed = false;
        return null;
    }
};
const TestSize = struct { width: u16 = 0, height: u16 = 0 };
const Held = Selection(u32, u8, TestLink, u32, TestSize);

test "feed drag: a held press copies, clicks, or quotes, and a cancelled copy swallows its pointer" {
    const Step = union(enum) { drag: text_drag.Cell, cancel, release: struct { at: text_drag.Cell, left: bool = true } };
    const Want = union(enum) { drag: Held.Drag, cancel: Held.Cancel, release: Held.Release };
    const press: text_drag.Cell = .{ .row = 2, .col = 3 };
    const away: text_drag.Cell = .{ .row = 4, .col = 1 };
    const cases = [_]struct { name: []const u8, purpose: Held.Purpose, steps: []const Step, want: []const Want }{
        .{ .name = "click: release at the press", .purpose = .copy, .steps = &.{.{ .release = .{ .at = press } }}, .want = &.{.{ .release = .click }} },
        .{ .name = "copy without a drag: release elsewhere", .purpose = .copy, .steps = &.{.{ .release = .{ .at = away } }}, .want = &.{.{ .release = .copy }} },
        .{ .name = "drag on the press cell waits", .purpose = .copy, .steps = &.{.{ .drag = press }}, .want = &.{.{ .drag = .ignore }} },
        .{ .name = "drag starts, updates, then copies", .purpose = .copy, .steps = &.{ .{ .drag = away }, .{ .drag = press }, .{ .release = .{ .at = press } } }, .want = &.{ .{ .drag = .start }, .{ .drag = .update }, .{ .release = .copy } } },
        .{ .name = "cancelled copy swallows drags and release", .purpose = .copy, .steps = &.{ .{ .drag = away }, .cancel, .{ .drag = press }, .{ .release = .{ .at = press } } }, .want = &.{ .{ .drag = .start }, .{ .cancel = .cancelled }, .{ .drag = .consume }, .{ .release = .none } } },
        .{ .name = "second cancel keeps the cancelled copy", .purpose = .copy, .steps = &.{ .cancel, .cancel }, .want = &.{ .{ .cancel = .cancelled }, .{ .cancel = .kept } } },
        .{ .name = "quote is dropped on cancel", .purpose = .{ .quote = 7 }, .steps = &.{.cancel}, .want = &.{.{ .cancel = .dropped }} },
        .{ .name = "quote click inserts nothing", .purpose = .{ .quote = 7 }, .steps = &.{.{ .release = .{ .at = press } }}, .want = &.{.{ .release = .none }} },
        .{ .name = "dragged quote inserts on a left release", .purpose = .{ .quote = 7 }, .steps = &.{ .{ .drag = away }, .{ .release = .{ .at = away } } }, .want = &.{ .{ .drag = .start }, .{ .release = .copy } } },
        .{ .name = "dragged quote released by another button inserts nothing", .purpose = .{ .quote = 7 }, .steps = &.{ .{ .drag = away }, .{ .release = .{ .at = away, .left = false } } }, .want = &.{ .{ .drag = .start }, .{ .release = .none } } },
    };
    for (cases) |case| {
        var held: Held = .begin(case.purpose, true, press, .{ .width = 80, .height = 24 }, 1);
        try std.testing.expect(held.holding());
        for (case.steps, case.want) |step, want| switch (step) {
            .drag => |at| try std.testing.expectEqual(want.drag, held.drag(at)),
            .cancel => try std.testing.expectEqual(want.cancel, held.cancel()),
            .release => |release| try std.testing.expectEqual(want.release, held.release(release.at, release.left)),
        };
    }
}

test "feed drag: what ends a held press" {
    const size: TestSize = .{ .width = 80, .height = 24 };
    var copy: Held = .begin(.copy, true, .{ .row = 0, .col = 0 }, size, 1);
    try std.testing.expect(copy.retiredByMotion() and copy.replacedByPress() and !copy.outdated(size, true));
    try std.testing.expect(copy.outdated(.{ .width = 40, .height = 24 }, true) and copy.outdated(size, false));
    try std.testing.expectEqual(interruption.Held.feed_copy, copy.held());
    try std.testing.expectEqual(Held.Cancel.cancelled, copy.cancel());
    try std.testing.expect(copy.cancelled() and !copy.holding());
    try std.testing.expectEqual(Held.Stale.end, copy.stale(.motion));
    var pressed: Held = .begin(.copy, true, .{ .row = 0, .col = 0 }, size, 1);
    try std.testing.expectEqual(Held.Stale.pass, pressed.stale(.motion));
    _ = pressed.cancel();
    try std.testing.expectEqual(Held.Stale.end, pressed.stale(.press));
    var released: Held = .begin(.copy, true, .{ .row = 0, .col = 0 }, size, 1);
    _ = released.cancel();
    try std.testing.expectEqual(Held.Stale.consume_and_end, released.stale(.{ .release = false }));

    var quote: Held = .begin(.{ .quote = 3 }, true, .{ .row = 0, .col = 0 }, size, 1);
    try std.testing.expect(!quote.retiredByMotion() and quote.replacedByPress() and quote.isQuote() and quote.quoted().? == 3 and copy.quoted() == null);
    try std.testing.expect(!quote.outdated(.{ .width = 40, .height = 24 }, true) and quote.outdated(size, false));
    try std.testing.expectEqual(interruption.Held.feed_quote, quote.held());
    try std.testing.expectEqual(Held.Stale.pass, quote.stale(.motion));
}

test "feed drag: the head follows the pointer and the edge it is held at" {
    var held: Held = .begin(.copy, true, .{ .row = 1, .col = 1 }, .{ .width = 10, .height = 5 }, 1);
    try std.testing.expectEqual(Held.Drag.start, held.drag(.{ .row = 9, .col = 1 }));
    held.reached(4, 12, 3, 9, 5, 1000);
    try std.testing.expect(held.dragging() and held.head == 4 and held.view.? == 12 and held.row == 3);
    try std.testing.expectEqual(text_drag.Edge.down, held.edge_scroll.edge);
    try std.testing.expectEqual(Held.Cancel.cancelled, held.cancel());
    try std.testing.expectEqual(text_drag.Edge.none, held.edge_scroll.edge);
}

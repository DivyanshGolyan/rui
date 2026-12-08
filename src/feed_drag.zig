//! A press over the chat feed that the person holds and drags: whether it copies or quotes, where
//! it began and where it reached, the link it may click, its phase and its edge scrolling. The feed
//! view finds spots and runs the copy; every rule for the held press is here.

const std = @import("std");
const copy_gesture = @import("copy_gesture.zig");
const interruption = @import("interruption.zig");
const text_drag = @import("text_drag.zig");

/// A mouse button let go or pressed: `left` for the left button (or none, which some terminals send
/// on release), `modified` when alt, ctrl or shift is held.
pub const Button = struct {
    left: bool,
    modified: bool = false,

    /// A plain left click: what links, reveals and opens answer to.
    pub fn plain(self: Button) bool {
        return self.left and !self.modified;
    }
};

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
        pub const LinkHit = Link.Hit;
        pub const LinkTarget = @FieldType(Link.Hit, "target");
        /// What a release finishes: nothing, a copy of the dragged range, a pressed link (opened when it
        /// is still under the pointer), or a click at the press (`plain` when both press and release were).
        pub const Release = union(enum) { none, copy, link: ?LinkTarget, click: struct { plain: bool } };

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

        /// A left press at `at`; `button.plain` when no modifier is held, `fresh` when the drawn frame is current,
        /// `hit` the link under the pointer.
        pub fn begin(purpose: Purpose, button: Button, fresh: bool, at: text_drag.Cell, size: Size, spot: Spot, hit: ?LinkHit) Self {
            const plain = button.plain();
            var self: Self = .{ .purpose = purpose, .plain = plain and fresh, .press = at, .size = size, .anchor = spot, .head = spot, .phase = copy_gesture.step(.idle, .press).phase };
            _ = self.link.step(.{ .press = .{ .plain = plain, .cell = at, .hit = if (plain) hit else null } });
            return self;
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

        /// The feed was drawn from `view` at `row`. While dragging, a moved view means the head follows
        /// the edge the pointer is held at: the returned edge names which one; the caller finds its spot.
        pub fn redrawn(self: *Self, view: ?View, row: u32) text_drag.Edge {
            const moved = !std.meta.eql(self.view, view) or self.row != row;
            self.view = view;
            self.row = row;
            return if (moved) self.edge_scroll.edge else .none;
        }

        pub fn follow(self: *Self, head: Spot) void {
            self.head = head;
        }

        /// The head reached `head`, drawn from `view` at `row`; `edge_row` is the pointer's row in a feed `height` tall.
        pub fn reached(self: *Self, head: Spot, view: ?View, row: u32, edge_row: i32, height: u16, now_ms: u64) void {
            self.head = head;
            self.view = view;
            self.row = row;
            self.edge_scroll.held(edge_row, height, now_ms);
        }

        /// Ends the press with `button` let go at `at`, over the link `hit`. A quote finishes only when it
        /// was dragged and let go by the left button (or none).
        pub fn release(self: *Self, at: text_drag.Cell, button: Button, hit: ?LinkHit) Release {
            const was_dragging = self.phase == .dragging;
            const transition = copy_gesture.step(self.phase, .{ .release = std.meta.eql(at, self.press) });
            self.phase = transition.phase;
            switch (transition.effect) {
                .finish_click, .finish_copy => {},
                else => return .none,
            }
            if (self.purpose == .quote and (!was_dragging or !button.left)) return .none;
            if (transition.effect == .finish_copy) return .copy;
            const plain = button.plain();
            if (self.link.pending()) return .{ .link = self.link.step(.{ .release = .{ .plain = plain, .cell = at, .hit = if (plain) hit else null } }) };
            return .{ .click = .{ .plain = self.plain and plain } };
        }
    };
}

const TestLink = @import("answer_link_click.zig").Click(u32, text_drag.Cell, u8);
const TestSize = struct { width: u16 = 0, height: u16 = 0 };
const Held = Selection(u32, u8, TestLink, u32, TestSize);

test "feed drag: a held press copies, clicks, or quotes, and a cancelled copy swallows its pointer" {
    const Step = union(enum) { drag: text_drag.Cell, cancel, release: struct { at: text_drag.Cell, left: bool = true } };
    const Want = union(enum) { drag: Held.Drag, cancel: Held.Cancel, release: Held.Release };
    const press: text_drag.Cell = .{ .row = 2, .col = 3 };
    const away: text_drag.Cell = .{ .row = 4, .col = 1 };
    const cases = [_]struct { name: []const u8, purpose: Held.Purpose, steps: []const Step, want: []const Want }{
        .{ .name = "click: release at the press", .purpose = .copy, .steps = &.{.{ .release = .{ .at = press } }}, .want = &.{.{ .release = .{ .click = .{ .plain = true } } }} },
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
        var held: Held = .begin(case.purpose, .{ .left = true }, true, press, .{ .width = 80, .height = 24 }, 1, null);
        try std.testing.expect(held.holding());
        for (case.steps, case.want) |step, want| switch (step) {
            .drag => |at| try std.testing.expectEqual(want.drag, held.drag(at)),
            .cancel => try std.testing.expectEqual(want.cancel, held.cancel()),
            .release => |release| try std.testing.expectEqual(want.release, held.release(release.at, .{ .left = release.left }, null)),
        };
    }
}

test "feed drag: what ends a held press" {
    const size: TestSize = .{ .width = 80, .height = 24 };
    var copy: Held = .begin(.copy, .{ .left = true }, true, .{ .row = 0, .col = 0 }, size, 1, null);
    try std.testing.expect(copy.retiredByMotion() and copy.replacedByPress() and !copy.outdated(size, true));
    try std.testing.expect(copy.outdated(.{ .width = 40, .height = 24 }, true) and copy.outdated(size, false));
    try std.testing.expectEqual(interruption.Held.feed_copy, copy.held());
    try std.testing.expectEqual(Held.Cancel.cancelled, copy.cancel());
    try std.testing.expect(copy.cancelled() and !copy.holding());
    try std.testing.expectEqual(Held.Stale.end, copy.stale(.motion));
    var pressed: Held = .begin(.copy, .{ .left = true }, true, .{ .row = 0, .col = 0 }, size, 1, null);
    try std.testing.expectEqual(Held.Stale.pass, pressed.stale(.motion));
    _ = pressed.cancel();
    try std.testing.expectEqual(Held.Stale.end, pressed.stale(.press));
    var released: Held = .begin(.copy, .{ .left = true }, true, .{ .row = 0, .col = 0 }, size, 1, null);
    _ = released.cancel();
    try std.testing.expectEqual(Held.Stale.consume_and_end, released.stale(.{ .release = false }));

    var quote: Held = .begin(.{ .quote = 3 }, .{ .left = true }, true, .{ .row = 0, .col = 0 }, size, 1, null);
    try std.testing.expect(!quote.retiredByMotion() and quote.replacedByPress() and quote.isQuote() and quote.quoted().? == 3 and copy.quoted() == null);
    try std.testing.expect(!quote.outdated(.{ .width = 40, .height = 24 }, true) and quote.outdated(size, false));
    try std.testing.expectEqual(interruption.Held.feed_quote, quote.held());
    try std.testing.expectEqual(Held.Stale.pass, quote.stale(.motion));
}

test "feed drag: the head follows the pointer and the edge it is held at" {
    var held: Held = .begin(.copy, .{ .left = true }, true, .{ .row = 1, .col = 1 }, .{ .width = 10, .height = 5 }, 1, null);
    try std.testing.expectEqual(Held.Drag.start, held.drag(.{ .row = 9, .col = 1 }));
    held.reached(4, 12, 3, 9, 5, 1000);
    try std.testing.expect(held.dragging() and held.head == 4 and held.view.? == 12 and held.row == 3);
    try std.testing.expectEqual(text_drag.Edge.down, held.edge_scroll.edge);
    try std.testing.expectEqual(Held.Cancel.cancelled, held.cancel());
    try std.testing.expectEqual(text_drag.Edge.none, held.edge_scroll.edge);
}

test "feed drag: a click at the press opens the pressed link or counts as plain only when both ends were" {
    const press: text_drag.Cell = .{ .row = 1, .col = 2 };
    const link: Held.LinkHit = .{ .target = 9, .freshness = 1 };
    const stale: Held.LinkHit = .{ .target = 9, .freshness = 2 };
    const cases = [_]struct { name: []const u8, down: Button, down_hit: ?Held.LinkHit, up: Button, up_hit: ?Held.LinkHit, want: Held.Release }{
        .{ .name = "plain click", .down = .{ .left = true }, .down_hit = null, .up = .{ .left = true }, .up_hit = null, .want = .{ .click = .{ .plain = true } } },
        .{ .name = "modified press", .down = .{ .left = true, .modified = true }, .down_hit = null, .up = .{ .left = true }, .up_hit = null, .want = .{ .click = .{ .plain = false } } },
        .{ .name = "modified release", .down = .{ .left = true }, .down_hit = null, .up = .{ .left = true, .modified = true }, .up_hit = null, .want = .{ .click = .{ .plain = false } } },
        .{ .name = "other button lets go", .down = .{ .left = true }, .down_hit = null, .up = .{ .left = false }, .up_hit = null, .want = .{ .click = .{ .plain = false } } },
        .{ .name = "link opens", .down = .{ .left = true }, .down_hit = link, .up = .{ .left = true }, .up_hit = link, .want = .{ .link = 9 } },
        .{ .name = "link changed under the pointer", .down = .{ .left = true }, .down_hit = link, .up = .{ .left = true }, .up_hit = stale, .want = .{ .link = null } },
        .{ .name = "link let go off it", .down = .{ .left = true }, .down_hit = link, .up = .{ .left = true }, .up_hit = null, .want = .{ .link = null } },
        .{ .name = "link let go modified", .down = .{ .left = true }, .down_hit = link, .up = .{ .left = true, .modified = true }, .up_hit = link, .want = .{ .link = null } },
        .{ .name = "modified press over a link is a click", .down = .{ .left = true, .modified = true }, .down_hit = link, .up = .{ .left = true }, .up_hit = link, .want = .{ .click = .{ .plain = false } } },
    };
    for (cases) |case| {
        var held: Held = .begin(.copy, case.down, true, press, .{ .width = 80, .height = 24 }, 1, case.down_hit);
        try std.testing.expectEqual(case.want, held.release(press, case.up, case.up_hit));
    }
    var stale_frame: Held = .begin(.copy, .{ .left = true }, false, press, .{ .width = 80, .height = 24 }, 1, null);
    try std.testing.expectEqual(Held.Release{ .click = .{ .plain = false } }, stale_frame.release(press, .{ .left = true }, null));
}

test "feed drag: a redraw from a moved view sends the head to the held edge" {
    var held: Held = .begin(.copy, .{ .left = true }, true, .{ .row = 1, .col = 1 }, .{ .width = 10, .height = 5 }, 1, null);
    _ = held.drag(.{ .row = 9, .col = 1 });
    held.reached(4, 12, 3, 9, 5, 1000);
    try std.testing.expectEqual(text_drag.Edge.none, held.redrawn(12, 3));
    try std.testing.expectEqual(text_drag.Edge.down, held.redrawn(13, 3));
    try std.testing.expectEqual(text_drag.Edge.none, held.redrawn(13, 3));
    try std.testing.expectEqual(text_drag.Edge.down, held.redrawn(13, 4));
    held.follow(6);
    try std.testing.expect(held.head == 6 and held.view.? == 13 and held.row == 4);
}

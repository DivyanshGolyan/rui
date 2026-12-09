//! What the sign-in screen last drew (page, attempt, focused control, copyable code, clickable spans) and how far
//! its panel is scrolled. Host-only layout the screen measures while drawing, not a person's choice.
const std = @import("std");
const core = @import("sign_in.zig");

/// A clickable span on a drawn row.
pub const Hit = struct { row: u16, start: u16, end: u16, action: core.Action };
/// One row the screen is about to draw.
pub const Row = struct { label: []const u8, value: []const u8 = "", control: ?core.Control = null, action: ?core.Action = null, caret: ?u16 = null };
pub const Drawn = struct {
    attempt: u64 = 0,
    page: std.meta.Tag(core.Page) = .account,
    focused: ?struct { control: core.Control, action: core.Action } = null,
    copy: ?core.Code = null,
    hits: []const Hit = &.{},

    /// What this draw showed, for sign_in to judge which control a key acts on.
    pub fn shown(self: Drawn) core.Shown {
        return .{ .attempt = self.attempt, .page = self.page, .focused = if (self.focused) |focused| .{ .control = focused.control, .action = focused.action } else null };
    }
};

drawn: Drawn = .{},
scroll: usize = 0,

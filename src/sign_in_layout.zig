const std = @import("std");
const core = @import("sign_in.zig");

pub const Hit = struct { row: u16, start: u16, end: u16, control: ?core.Control = null, action: core.Action };
pub const Row = struct { label: []const u8, value: []const u8 = "", control: ?core.Control = null, action: ?core.Action = null, caret: ?u16 = null };
pub const Drawn = struct {
    attempt: u64 = 0,
    page: std.meta.Tag(core.Page) = .account,
    focused: ?struct { control: core.Control, action: core.Action } = null,
    copy: ?core.Code = null,
    hits: []const Hit = &.{},

    pub fn keyboardAction(self: Drawn, state: core.State) ?core.Action {
        const frame = self.shown();
        if (self.page != .account) return frame.focusedAction(state);
        if (!frame.current(state)) return null;
        const focus = state.focused() orelse return null;
        for (self.hits) |hit| {
            if (hit.control == focus and hit.action == .choose) return hit.action;
        }
        return null;
    }

    pub fn shown(self: Drawn) core.Shown {
        return .{ .attempt = self.attempt, .page = self.page, .focused = if (self.focused) |focused| .{ .control = focused.control, .action = focused.action } else null };
    }
};

drawn: Drawn = .{},
scroll: usize = 0,

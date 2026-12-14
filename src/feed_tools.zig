const std = @import("std");
const tool_fold = @import("tool_fold.zig");

pub const Shown = struct {
    open: bool = false,
    parts: tool_fold.Parts = .{},

    pub fn toggle(self: Shown, part: ?tool_fold.Side) Shown {
        if (part) |side| return .{ .open = true, .parts = self.parts.with(side, !self.parts.of(side)) };
        return .{ .open = !self.open, .parts = self.parts };
    }
};

test "expansion preferences survive closing a row for every input and output combination" {
    for ([_]bool{ false, true }) |input| {
        for ([_]bool{ false, true }) |output| {
            const shown: Shown = .{ .open = true, .parts = .{ .input = input, .output = output } };
            const hidden = shown.toggle(null);
            try std.testing.expect(!hidden.open);
            try std.testing.expectEqual(shown, hidden.toggle(null));
            try std.testing.expectEqual(Shown{ .open = true, .parts = .{ .input = !input, .output = output } }, shown.toggle(.input));
            try std.testing.expectEqual(Shown{ .open = true, .parts = .{ .input = input, .output = !output } }, shown.toggle(.output));
        }
    }
}

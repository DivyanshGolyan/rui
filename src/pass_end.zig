pub const Reason = enum { cap, idle, ending, redo };

pub const Group = struct {
    pub const limit = 16;
    used: u8 = 0,

    pub fn remaining(self: Group) u8 {
        return limit - self.used;
    }

    pub fn settledResponse(self: *Group) void {
        @import("std").debug.assert(self.remaining() != 0);
        self.used += 1;
    }

    pub fn close(self: *Group, context: anytype, reason: Reason) bool {
        self.* = .{};
        return context.closePass(reason);
    }
};

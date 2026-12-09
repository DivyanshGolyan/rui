const status = @import("status_page.zig");

session: status.Session = undefined,
ready: bool = false,
read_failed: bool = false,
capture_failed: bool = false,

const Self = @This();

pub fn refresh(self: *Self, context: *anyopaque, read: *const fn (*anyopaque, *status.Session) anyerror!void) void {
    read(context, &self.session) catch {
        self.read_failed = true;
        return;
    };
    self.read_failed = false;
    self.ready = true;
}

pub fn failed(self: *const Self) bool {
    return self.read_failed or self.capture_failed;
}

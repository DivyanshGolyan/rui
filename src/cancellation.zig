const std = @import("std");

stopped: std.atomic.Value(bool) = .init(false),

pub fn requestStop(self: *@This()) void {
    self.stopped.store(true, .release);
}

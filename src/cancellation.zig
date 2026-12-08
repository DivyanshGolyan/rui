//! A task's stop request, which the task polls while it runs. A handle to running work, not state
//! a client decides from.
const std = @import("std");

stopped: std.atomic.Value(bool) = .init(false),

pub fn requestStop(self: *@This()) void {
    self.stopped.store(true, .release);
}

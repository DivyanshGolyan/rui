const std = @import("std");

pub const options: std.Options = .{
    // glibc: zeroes static TLS for every thread.
    .signal_stack_size = null,
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .err }},
};

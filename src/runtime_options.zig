const std = @import("std");

pub const options: std.Options = .{
    // glibc: zeroes static TLS for every thread, so signal_stack.zig maps the
    // alternate stack on demand instead of 256 KiB of static TLS.
    .signal_stack_size = null,
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .err }},
};

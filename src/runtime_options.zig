const std = @import("std");

pub const options: std.Options = .{
    // signal_stack.zig maps the alternate stack on demand so glibc does not
    // zero 256 KiB of static TLS for every thread.
    .signal_stack_size = null,
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .err }},
};

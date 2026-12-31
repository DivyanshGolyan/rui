pub const bundled = @import("bundled.zig");
pub const std_options = @import("host_serve_object.zig").std_options;

comptime {
    _ = @import("host_serve_object.zig");
}

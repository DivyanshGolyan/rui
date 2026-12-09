const preferences = @import("preferences.zig");

pub const Stored = struct {
    values: preferences.Values = .{},
    failed: bool = false,
};

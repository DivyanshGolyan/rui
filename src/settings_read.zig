const preferences = @import("preferences.zig");

pub const Stored = struct {
    values: preferences.Values = .{},
    local: preferences.Readinesses,
    failed: bool = false,
};

//! The preferences the Settings dialog last read from the backend, kept beside the widget as
//! fetched data, with whether that read failed. The person's edits go to the backend, never here.
const preferences = @import("preferences.zig");

pub const Stored = struct {
    values: preferences.Values = .{},
    failed: bool = false,
};

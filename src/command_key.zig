const std = @import("std");
const capture = @import("process_capture.zig");
const api_key = @import("api_key.zig");

pub fn load(init: std.process.Init, command: []const u8, buffer: []u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) ![]const u8 {
    return loadWithClock(init, command, buffer, deadline, cancel, capture.RealHelperClock{});
}

pub fn loadWithClock(init: std.process.Init, command: []const u8, buffer: []u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), clock: anytype) ![]const u8 {
    var env: std.process.Environ.Map = .init(init.gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    if (init.environ_map.get("HOME")) |home| {
        if (home.len > std.Io.Dir.max_path_bytes) return error.HomeUnavailable;
        try env.put("HOME", home);
    }
    const count = capture.helperWithClock(init.io, &env, &.{ "/bin/bash", "-c", command }, buffer, deadline, cancel, clock, .{ .cwd = .{ .path = "/" }, .discard_stderr = true }) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        error.Timeout => return error.CommandKeyTimeout,
        error.HelperOutputTooLong => return error.InvalidApiKey,
        else => return error.CommandKeyFailed,
    };
    const key = api_key.trimNewline(buffer[0..count]);
    if (!api_key.valid(key)) return error.InvalidApiKey;
    return key;
}

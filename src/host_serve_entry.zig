//! Same-target invocation and outcomes shared by the Linux PR CLI and Host objects.
const std = @import("std");
const caller_exit = @import("caller_exit.zig");
const host_settings = @import("host_settings.zig");
const start_report = @import("start_report.zig");

pub const Request = struct {
    directory: []const u8,
    prepared: host_settings.Prepared,
    tuning: @import("server_host.zig").Tuning,
};

pub const Refusal = struct { failure: start_report.Failure, status: caller_exit.Status };

pub const Invocation = struct {
    // The Host owns its I/O and allocations. It borrows process data and the
    // already admitted settings for the duration of the synchronous call.
    process: std.process.Init.Minimal,
    environment: *std.process.Environ.Map,
    request: Request,
    own_executable: [:0]const u8,
};

pub const Outcome = union(enum) {
    done,
    refusal: Refusal,
    failure: caller_exit.FinalFailure,
};

extern fn rui_host_serve_linked(*const anyopaque, *anyopaque) void;

pub fn invoke(input: Invocation) Outcome {
    var result: Outcome = undefined;
    rui_host_serve_linked(&input, &result);
    return result;
}

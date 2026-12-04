//! Shared invocation and outcomes for the local static Host object experiment.
const std = @import("std");
const caller_error = @import("caller_error.zig");
const caller_exit = @import("caller_exit.zig");
const host_settings = @import("host_settings.zig");
const start_report = @import("start_report.zig");

pub const Invocation = struct {
    init: std.process.Init,
    directory: []const u8,
    prepared: host_settings.Prepared,
    tuning: @import("server_host.zig").Tuning,
    own_executable: [:0]const u8,
};

pub const Outcome = union(enum) {
    done,
    refusal: struct { failure: start_report.Failure, status: caller_exit.Status },
    failure: struct { code: caller_error.Code, status: caller_exit.Status, report: bool },
};

extern fn rui_host_serve_linked(*const anyopaque, *anyopaque) void;

pub fn invoke(input: Invocation) Outcome {
    var result: Outcome = undefined;
    rui_host_serve_linked(&input, &result);
    return result;
}

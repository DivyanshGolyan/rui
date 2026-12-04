//! Same-target invocation and outcomes shared by the Linux PR CLI and Host objects.
const std = @import("std");
const caller_exit = @import("caller_exit.zig");
const runtime = @import("host_serve_runtime.zig");

pub const Invocation = struct {
    // The Host owns its I/O and allocations. It borrows process data and the
    // already admitted settings for the duration of the synchronous call.
    process: std.process.Init.Minimal,
    environment: *std.process.Environ.Map,
    request: runtime.Request,
    own_executable: [:0]const u8,
};

pub const Outcome = union(enum) {
    done,
    refusal: runtime.Refusal,
    failure: caller_exit.FinalFailure,
};

extern fn rui_host_serve_linked(*const anyopaque, *anyopaque) void;

pub fn invoke(input: Invocation) Outcome {
    var result: Outcome = undefined;
    rui_host_serve_linked(&input, &result);
    return result;
}

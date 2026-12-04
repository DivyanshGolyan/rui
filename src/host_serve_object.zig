//! Linked Host entry. Always create I/O in the object that owns the Host.
const std = @import("std");
const caller_exit = @import("caller_exit.zig");
const entry = @import("host_serve_entry.zig");
const runtime = @import("host_serve_runtime.zig");
const self_executable = @import("self_executable.zig");

pub const std_options = @import("runtime_options.zig").options;

export fn rui_host_serve_linked(raw_input: *const anyopaque, raw_output: *anyopaque) void {
    const input: *const entry.Invocation = @ptrCast(@alignCast(raw_input));
    const output: *entry.Outcome = @ptrCast(@alignCast(raw_output));
    self_executable.adoptPinned(input.own_executable);

    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var io = std.Io.Threaded.init(std.heap.c_allocator, .{
        .argv0 = .init(input.process.args),
        .environ = input.process.environ,
    });
    defer io.deinit();

    output.* = runtime.run(.{
        .minimal = input.process,
        .arena = &arena,
        .gpa = std.heap.c_allocator,
        .io = io.io(),
        .environ_map = input.environment,
        .preopens = .empty,
    }, input.request, settle);
}

fn settle(_: std.Io, outcome: runtime.Outcome) entry.Outcome {
    return switch (outcome) {
        .done => .done,
        .refusal => |refusal| .{ .refusal = refusal },
        .failure => |err| .{ .failure = caller_exit.FinalFailure.of(err) },
    };
}

//! Local linked-product prototype. Host startup, signals and serve state all
//! belong to this object. The caller still owns the user's exit/reporting path.
const std = @import("std");
const caller_error = @import("caller_error.zig");
const caller_exit = @import("caller_exit.zig");
const host_settings = @import("host_settings.zig");
const host_start = @import("host_start.zig");
const providers = @import("providers.zig");
const server = @import("server.zig");
const start_report = @import("start_report.zig");
const self_executable = @import("self_executable.zig");

const entry = @import("host_serve_entry.zig");
const Invocation = entry.Invocation;
const Outcome = entry.Outcome;

export fn rui_host_serve_linked(raw_input: *const anyopaque, raw_output: *anyopaque) void {
    const incoming: *const Invocation = @ptrCast(@alignCast(raw_input));
    const output: *Outcome = @ptrCast(@alignCast(raw_output));
    self_executable.adoptPinned(incoming.own_executable);
    var input = incoming.*;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var io = std.Io.Threaded.init(std.heap.c_allocator, .{
        .argv0 = .init(input.init.minimal.args),
        .environ = input.init.minimal.environ,
    });
    defer io.deinit();
    input.init.arena = &arena;
    input.init.gpa = std.heap.c_allocator;
    input.init.io = io.io();
    output.* = run(&input);
}

fn run(input: *const Invocation) Outcome {
    const settings = input.prepared.get();
    const io = input.init.io;
    const lifetime = host_start.shutdownPolicy(settings);
    const store = host_start.storeKind(settings);
    var startup: server.StartupLifetime = undefined;
    startup.start(lifetime) catch |err| return genericFailure(err);
    defer startup.deinit();
    var connected: providers.Connected = .{};
    defer connected.wipe();
    var preparation_failure: start_report.Failure = undefined;
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    host_start.resolveConnections(input.init, settings, &connected, &preparation_failure, .{
        .serving = .{ .deadline = deadline, .cancel = startup.cancellation() },
    }) catch |err| {
        if (err == error.Cancelled) return finish(lifetime, store, null, error.EffectAwareShutdown);
        return finish(lifetime, store, preparation_failure, err);
    };
    var failure: ?start_report.Failure = null;
    const outcome = server.serve(io, std.heap.c_allocator, input.directory, input.prepared, &connected, input.tuning, &failure, &startup);
    return finish(lifetime, store, failure, outcome);
}

fn finish(lifetime: host_start.ShutdownPolicy, store: start_report.Store, failure: ?start_report.Failure, result: anyerror!void) Outcome {
    if (failure) |value| return .{ .refusal = .{ .failure = value, .status = .unclassified } };
    result catch |err| {
        if (err == error.EffectAwareShutdown and lifetime == .stdin) return .done;
        if (start_report.classify(store, err)) |value|
            return .{ .refusal = .{ .failure = value, .status = caller_exit.knownError(err) } };
        return genericFailure(err);
    };
    return .done;
}

fn genericFailure(err: anyerror) Outcome {
    std.debug.print("Host object diagnostic: {s} ({d})\n", .{ @errorName(err), @intFromError(err) });
    const code = caller_error.of(err);
    return .{ .failure = .{
        .code = code,
        .status = if (err == error.HostRestartUnconfirmed) .unconfirmed else if (err == error.InvalidInvocation)
            .invalid
        else
            caller_exit.forCode(.not_sent, code),
        .report = switch (err) {
            error.HostRestartUnconfirmed, error.Reported, error.CallerFailure, error.InvalidInvocation, error.InvalidModel, error.InvalidLabel, error.HostStopped, error.InteractiveTerminalRequired => false,
            else => true,
        },
    } };
}

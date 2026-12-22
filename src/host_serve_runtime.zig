const std = @import("std");
const caller_exit = @import("caller_exit.zig");
const entry = @import("host_serve_entry.zig");
const host_start = @import("host_start.zig");
const providers = @import("providers.zig");
const server = @import("server.zig");
const start_report = @import("start_report.zig");

pub const Outcome = union(enum) {
    done,
    refusal: entry.Refusal,
    failure: anyerror,
};

pub fn run(init: std.process.Init, request: entry.Request, comptime settle: anytype) @typeInfo(@TypeOf(settle)).@"fn".return_type.? {
    const settings = request.prepared.get();
    const io = init.io;
    const lifetime = host_start.shutdownPolicy(settings);
    const store = host_start.storeKind(settings);
    var startup: server.StartupLifetime = undefined;
    startup.start(lifetime) catch |err| return settle(io, .{ .failure = err });
    defer startup.deinit();

    var connected: providers.Connected = .{ .allocator = init.gpa };
    defer connected.wipe();
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    const refusal = host_start.resolveConnections(init, settings, &connected, .{
        .serving = .{ .deadline = deadline, .cancel = startup.cancellation() },
    }) catch |err| {
        if (err == error.Cancelled) return settle(io, finish(lifetime, store, null, error.EffectAwareShutdown));
        return settle(io, finish(lifetime, store, null, err));
    };
    if (refusal) |rejected| return settle(io, finish(lifetime, store, rejected, error.SettingsInvalid));

    var tuning = request.tuning;
    var sign_ins: [std.Io.Dir.max_path_bytes]u8 = undefined;
    tuning.mcp_process = init;
    tuning.mcp_sign_ins = host_start.mcpSignIns(init.environ_map, &sign_ins);
    var failure: ?start_report.Failure = null;
    const result = server.serve(io, std.heap.c_allocator, request.directory, request.prepared, &connected, tuning, &failure, &startup);
    return settle(io, finish(lifetime, store, failure, result));
}

pub fn finish(lifetime: host_start.ShutdownPolicy, store: start_report.Store, failure: ?start_report.Failure, result: anyerror!void) Outcome {
    if (failure) |value| return .{ .refusal = .{ .failure = value, .status = .unclassified } };
    result catch |err| {
        if (err == error.EffectAwareShutdown and lifetime == .stdin) return .done;
        if (start_report.classify(store, err)) |value|
            return .{ .refusal = .{ .failure = value, .status = caller_exit.knownError(err) } };
        return .{ .failure = err };
    };
    return .done;
}

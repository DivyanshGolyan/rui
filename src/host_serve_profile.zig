// Compile-only proof that the Host runtime can be analyzed without terminal UI.
// The profile entry is never linked into the application or executed.
const std = @import("std");
const host_settings = @import("host_settings.zig");
const host_start = @import("host_start.zig");
const providers = @import("providers.zig");
const server = @import("server.zig");
const start_report = @import("start_report.zig");

const Input = struct {
    init: std.process.Init,
    directory: []const u8,
    prepared: host_settings.Prepared,
    tuning: server.Tuning,
};

export fn rui_host_serve_profile(input: *const anyopaque) ?[*:0]const u8 {
    const request: *const Input = @ptrCast(@alignCast(input));
    run(request) catch |err| return @errorName(err).ptr;
    return null;
}

fn run(input: *const Input) !void {
    const settings = input.prepared.get();
    const io = input.init.io;
    var startup: server.StartupLifetime = undefined;
    try startup.start(host_start.shutdownPolicy(settings));
    defer startup.deinit();
    var connected: providers.Connected = .{};
    defer connected.wipe();
    var preparation_failure: start_report.Failure = undefined;
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    try host_start.resolveConnections(input.init, settings, &connected, &preparation_failure, .{ .serving = .{ .deadline = deadline, .cancel = startup.cancellation() } });
    var failure: ?start_report.Failure = null;
    try server.serve(io, std.heap.c_allocator, input.directory, input.prepared, &connected, input.tuning, &failure, &startup);
}

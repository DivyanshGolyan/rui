const std = @import("std");
const capture = @import("process_capture.zig");
const transfer = @import("host_launch_transfer.zig");
const secrets = @import("secret_value.zig");
const frame = @import("connection_check_frame.zig");
const argument = @import("cli_invocation.zig").host_check_connection_argument;

const probe_timeout: std.Io.Duration = .fromSeconds(20);
const worker_timeout: std.Io.Duration = .fromSeconds(23);

pub const Candidate = frame.Candidate;
pub const Outcome = frame.Outcome;

fn keepOpen(writer: std.posix.fd_t) !std.posix.fd_t {
    const fd = std.c.fcntl(writer, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (fd < 0) return error.SystemResources;
    return fd;
}

pub fn launch(init: std.process.Init, candidate: Candidate, cancel: capture.Cancel) !Outcome {
    const io = init.io;
    const gpa = init.gpa;
    const request_bytes = candidate.requestBytes() orelse return .invalid;
    if (cancel.load(.acquire)) return error.Cancelled;
    const input = try gpa.alloc(u8, request_bytes);
    defer secrets.wipeAndFree(gpa, input, .of(u8), @returnAddress());
    const request = candidate.encode(input);

    const exe = try @import("self_executable.zig").path(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, argument },
        .cwd = .{ .path = "/" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const reader = child.stdout.?.handle;
    const writer = child.stdin.?.handle;
    try transfer.nonblocking(reader);
    try transfer.nonblocking(writer);
    const cancel_line = try keepOpen(writer);
    var delivery: transfer.Transfer = .{ .input = writer, .bytes = request };
    child.stdin = null;
    defer {
        delivery.deinit();
        _ = std.c.close(cancel_line);
        if (child.id != null) awaitExit(&child, io, until(io, .fromMilliseconds(500))) catch {};
    }

    const deadline = until(io, worker_timeout);
    var output: [frame.max_reply_bytes + 1]u8 = undefined;
    var used: usize = 0;
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        const step = try delivery.step(.{}, .{
            .{ .fd = reader, .buffer = output[used..] },
            .{ .fd = -1, .buffer = &.{} },
        });
        used += step.counts[0];
        if (used > frame.max_reply_bytes or delivery.closed_early) return error.InvalidConnectionCheckReply;
        if (step.closed[0]) break;
        if (!step.progressed) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    if (delivery.offset != request.len) return error.InvalidConnectionCheckReply;
    const answer = try frame.decodeReply(output[0..used]);
    try awaitExit(&child, io, deadline);
    if (cancel.load(.acquire)) return error.Cancelled;
    return answer;
}

fn until(io: std.Io, duration: std.Io.Duration) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = duration, .clock = .awake });
}

fn awaitExit(child: *std.process.Child, io: std.Io, deadline: std.Io.Clock.Timestamp) !void {
    while (true) {
        var status: c_int = undefined;
        const waited = std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG);
        if (waited > 0) {
            closeReaped(child, io);
            const bits: u32 = @bitCast(status);
            if (!std.posix.W.IFEXITED(bits) or std.posix.W.EXITSTATUS(bits) != 0) return error.ConnectionCheckWorkerFailed;
            return;
        }
        if (waited < 0) switch (std.posix.errno(waited)) {
            .INTR => continue,
            .CHILD => {
                closeReaped(child, io);
                return error.ConnectionCheckWorkerFailed;
            },
            else => return error.ConnectionCheckWorkerFailed,
        };
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
}

fn closeReaped(child: *std.process.Child, io: std.Io) void {
    if (child.stdout) |file| file.close(io);
    child.stdout = null;
    child.id = null;
}

pub fn run(init: std.process.Init, probe: *const fn (std.process.Init, Candidate, capture.Deadline, capture.Cancel) Outcome) !void {
    const io = init.io;
    const stdin = std.Io.File.stdin();
    var prefix: [frame.prefix_bytes]u8 = undefined;
    var reader = stdin.readerStreaming(io, &.{});
    reader.interface.readSliceAll(&prefix) catch return report(io, .invalid);
    const lengths = frame.Lengths.of(&prefix) orelse return report(io, .invalid);
    const input = try init.gpa.alloc(u8, lengths.body());
    defer secrets.wipeAndFree(init.gpa, input, .of(u8), @returnAddress());
    reader.interface.readSliceAll(input) catch return report(io, .invalid);

    var lifetime: @import("startup_lifetime.zig").StartupLifetime = undefined;
    try lifetime.start(.stdin);
    defer lifetime.deinit();
    const cancel = lifetime.cancellation();
    if (cancel.load(.acquire)) return;
    const outcome = probe(init, lengths.candidate(input), until(io, probe_timeout), cancel);
    if (!cancel.load(.acquire)) try report(io, outcome);
}

fn report(io: std.Io, outcome: Outcome) !void {
    var buffer: [frame.max_reply_bytes]u8 = undefined;
    return std.Io.File.stdout().writeStreamingAll(io, frame.encodeReply(outcome, &buffer));
}

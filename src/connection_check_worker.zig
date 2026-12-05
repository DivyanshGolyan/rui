const std = @import("std");
const capture = @import("process_capture.zig");
const transfer = @import("host_launch_transfer.zig");
const secrets = @import("secret_value.zig");
const settings = @import("host_settings.zig");
const Result = @import("connection_check.zig").Result;
const argument = @import("cli_invocation.zig").host_check_connection_argument;

pub const max_document_bytes = settings.max_document_bytes;
const magic = "RuiCheck1";
const prefix_bytes = magic.len + 4 + 2;
const worker_timeout: std.Io.Duration = .fromSeconds(10);

pub const Candidate = struct {
    document: []const u8,
    pasted_key: []const u8 = "",
};

pub const Outcome = union(enum) {
    observed: Result,
    invalid,
    credential_unavailable,
};

const Report = enum(u8) {
    invalid = 1,
    credential_unavailable,
    available,
    empty,
    unlisted,
    no_answer,
    unauthorized,
    not_found,
    refused,
    unreadable,

    fn of(answer: Outcome) Report {
        return switch (answer) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .observed => |result| switch (result) {
                .available => .available,
                .empty => .empty,
                .unlisted => .unlisted,
                .failed => |cause| switch (cause) {
                    .none, .unreadable => .unreadable,
                    .no_answer => .no_answer,
                    .unauthorized => .unauthorized,
                    .not_found => .not_found,
                    .refused => .refused,
                },
            },
        };
    }

    fn outcome(self: Report) Outcome {
        return switch (self) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .available => .{ .observed = .available },
            .empty => .{ .observed = .empty },
            .unlisted => .{ .observed = .unlisted },
            .no_answer => .{ .observed = .{ .failed = .no_answer } },
            .unauthorized => .{ .observed = .{ .failed = .unauthorized } },
            .not_found => .{ .observed = .{ .failed = .not_found } },
            .refused => .{ .observed = .{ .failed = .refused } },
            .unreadable => .{ .observed = .{ .failed = .unreadable } },
        };
    }
};

pub fn launch(init: std.process.Init, candidate: Candidate, cancel: capture.Cancel) !Outcome {
    const io = init.io;
    const gpa = init.gpa;
    if (candidate.document.len > max_document_bytes or candidate.pasted_key.len > secrets.max_key_bytes) return .invalid;
    if (cancel.load(.acquire)) return error.Cancelled;
    const input = try gpa.alloc(u8, prefix_bytes + candidate.document.len + candidate.pasted_key.len);
    defer secrets.wipeAndFree(gpa, input, .of(u8), @returnAddress());
    @memcpy(input[0..magic.len], magic);
    std.mem.writeInt(u32, input[magic.len..][0..4], @intCast(candidate.document.len), .little);
    std.mem.writeInt(u16, input[magic.len + 4 ..][0..2], @intCast(candidate.pasted_key.len), .little);
    @memcpy(input[prefix_bytes..][0..candidate.document.len], candidate.document);
    @memcpy(input[prefix_bytes + candidate.document.len ..], candidate.pasted_key);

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
    // Retain the writer after delivering the frame. Closing it cancels work in the child.
    const control = std.c.fcntl(writer, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (control < 0) return error.SystemResources;
    var delivery: transfer.Transfer = .{ .input = writer, .bytes = input };
    child.stdin = null;
    defer {
        delivery.deinit();
        _ = std.c.close(control);
        if (child.id != null) awaitExit(&child, io, until(io, .fromMilliseconds(500))) catch {};
    }

    const deadline = until(io, worker_timeout);
    var output: [2]u8 = undefined;
    var used: usize = 0;
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        const step = try delivery.step(.{}, .{
            .{ .fd = reader, .buffer = output[used..] },
            .{ .fd = -1, .buffer = &.{} },
        });
        used += step.counts[0];
        if (used > 1 or delivery.closed_early) return error.InvalidConnectionCheckReply;
        if (step.closed[0]) break;
        if (!step.progressed) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    if (delivery.offset != input.len or used != 1) return error.InvalidConnectionCheckReply;
    try awaitExit(&child, io, deadline);
    if (cancel.load(.acquire)) return error.Cancelled;
    return (std.enums.fromInt(Report, output[0]) orelse return error.InvalidConnectionCheckReply).outcome();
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
    var prefix: [prefix_bytes]u8 = undefined;
    var reader = stdin.readerStreaming(io, &.{});
    reader.interface.readSliceAll(&prefix) catch return report(io, .invalid);
    if (!std.mem.eql(u8, prefix[0..magic.len], magic)) return report(io, .invalid);
    const document_len = std.mem.readInt(u32, prefix[magic.len..][0..4], .little);
    const key_len = std.mem.readInt(u16, prefix[magic.len + 4 ..][0..2], .little);
    if (document_len > max_document_bytes or key_len > secrets.max_key_bytes) return report(io, .invalid);
    const input = try init.gpa.alloc(u8, @as(usize, document_len) + key_len);
    defer secrets.wipeAndFree(init.gpa, input, .of(u8), @returnAddress());
    reader.interface.readSliceAll(input) catch return report(io, .invalid);

    var lifetime: @import("startup_lifetime.zig").StartupLifetime = undefined;
    try lifetime.start(.stdin);
    defer lifetime.deinit();
    const cancel = lifetime.cancellation();
    if (cancel.load(.acquire)) return;
    const outcome = probe(init, .{ .document = input[0..document_len], .pasted_key = input[document_len..] }, until(io, .fromSeconds(8)), cancel);
    if (!cancel.load(.acquire)) try report(io, outcome);
}

fn report(io: std.Io, outcome: Outcome) !void {
    return std.Io.File.stdout().writeStreamingAll(io, &.{@backingInt(Report.of(outcome))});
}

test "Draft connection worker reply is bounded and preserves every evidence class" {
    for (std.enums.values(Report)) |wire| try std.testing.expectEqual(wire, Report.of(wire.outcome()));
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 0));
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 255));
}

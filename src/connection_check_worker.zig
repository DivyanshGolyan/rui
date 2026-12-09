const std = @import("std");
const capture = @import("process_capture.zig");
const transfer = @import("host_launch_transfer.zig");
const secrets = @import("secret_value.zig");
const settings = @import("host_settings.zig");
const check = @import("connection_check.zig");
const failure_report = @import("failure_report.zig");
const max_report_bytes = @import("outcome_code.zig").max_report_bytes;
const Result = check.Result;
const argument = @import("cli_invocation.zig").host_check_connection_argument;

pub const max_document_bytes = settings.max_document_bytes;
const magic = "RuiCheck2";
const prefix_bytes = magic.len + 4 + 2;
/// The worker's own deadline for listing and test request together, inside the parent's wait for its reply.
const probe_timeout: std.Io.Duration = .fromSeconds(20);
const worker_timeout: std.Io.Duration = .fromSeconds(23);
/// Listing verdict, request verdict, the refused request's status and its report's length, then the report.
const reply_head_bytes = 1 + 1 + 2 + 2;
const max_reply_bytes = reply_head_bytes + max_report_bytes;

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
            .observed => |result| switch (result.listing) {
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

    fn outcome(self: Report, request: check.Request) Outcome {
        return switch (self) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .available => .{ .observed = .{ .listing = .available, .request = request } },
            .empty => .{ .observed = .{ .listing = .empty, .request = request } },
            .unlisted => .{ .observed = .{ .listing = .unlisted, .request = request } },
            .no_answer => .{ .observed = .{ .listing = .{ .failed = .no_answer }, .request = request } },
            .unauthorized => .{ .observed = .{ .listing = .{ .failed = .unauthorized }, .request = request } },
            .not_found => .{ .observed = .{ .listing = .{ .failed = .not_found }, .request = request } },
            .refused => .{ .observed = .{ .listing = .{ .failed = .refused }, .request = request } },
            .unreadable => .{ .observed = .{ .listing = .{ .failed = .unreadable }, .request = request } },
        };
    }
};

const RequestReport = enum(u8) {
    untried = 1,
    accepted,
    no_answer,
    rejected,
};

/// The reply's bytes: fixed for every outcome but a refused test request, which carries its report line.
fn encodeReply(answer: Outcome, out: *[max_reply_bytes]u8) []const u8 {
    const request: check.Request = switch (answer) {
        .observed => |result| result.request,
        .invalid, .credential_unavailable => .untried,
    };
    out[0] = @backingInt(Report.of(answer));
    out[1] = @backingInt(@as(RequestReport, switch (request) {
        .untried => .untried,
        .accepted => .accepted,
        .no_answer => .no_answer,
        .rejected => .rejected,
    }));
    var line: []const u8 = "";
    var status: u16 = 0;
    if (request == .rejected) {
        status = request.rejected.status;
        line = request.rejected.report.joined(out[reply_head_bytes..][0..max_report_bytes]);
    }
    std.mem.writeInt(u16, out[2..4], status, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(line.len), .little);
    return out[0 .. reply_head_bytes + line.len];
}

fn decodeReply(bytes: []const u8) error{InvalidConnectionCheckReply}!Outcome {
    if (bytes.len < reply_head_bytes) return error.InvalidConnectionCheckReply;
    const listing = std.enums.fromInt(Report, bytes[0]) orelse return error.InvalidConnectionCheckReply;
    const kind = std.enums.fromInt(RequestReport, bytes[1]) orelse return error.InvalidConnectionCheckReply;
    const status = std.mem.readInt(u16, bytes[2..4], .little);
    const length = std.mem.readInt(u16, bytes[4..6], .little);
    if (bytes.len != reply_head_bytes + @as(usize, length)) return error.InvalidConnectionCheckReply;
    const line = bytes[reply_head_bytes..];
    if (kind != .rejected and (status != 0 or length != 0)) return error.InvalidConnectionCheckReply;
    if ((listing == .invalid or listing == .credential_unavailable) and kind != .untried) return error.InvalidConnectionCheckReply;
    const request: check.Request = switch (kind) {
        .untried => .untried,
        .accepted => .accepted,
        .no_answer => .no_answer,
        .rejected => rejected: {
            if (status < 100 or status / 100 == 2 or status > 599) return error.InvalidConnectionCheckReply;
            const said = failure_report.Report.restore(null, false, if (line.len == 0) null else line, false) catch return error.InvalidConnectionCheckReply;
            break :rejected .{ .rejected = .{ .status = status, .report = said } };
        },
    };
    return listing.outcome(request);
}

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
    // One byte past the longest reply, so an overlong one is seen rather than cut.
    var output: [max_reply_bytes + 1]u8 = undefined;
    var used: usize = 0;
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        const step = try delivery.step(.{}, .{
            .{ .fd = reader, .buffer = output[used..] },
            .{ .fd = -1, .buffer = &.{} },
        });
        used += step.counts[0];
        if (used > max_reply_bytes or delivery.closed_early) return error.InvalidConnectionCheckReply;
        if (step.closed[0]) break;
        if (!step.progressed) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    if (delivery.offset != input.len) return error.InvalidConnectionCheckReply;
    const answer = try decodeReply(output[0..used]);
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
    const outcome = probe(init, .{ .document = input[0..document_len], .pasted_key = input[document_len..] }, until(io, probe_timeout), cancel);
    if (!cancel.load(.acquire)) try report(io, outcome);
}

fn report(io: std.Io, outcome: Outcome) !void {
    var buffer: [max_reply_bytes]u8 = undefined;
    return std.Io.File.stdout().writeStreamingAll(io, encodeReply(outcome, &buffer));
}

fn expectSameOutcome(expected: Outcome, actual: Outcome) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    if (expected != .observed) return;
    try std.testing.expectEqual(expected.observed.listing, actual.observed.listing);
    const sent = expected.observed.request;
    const got = actual.observed.request;
    try std.testing.expectEqual(std.meta.activeTag(sent), std.meta.activeTag(got));
    if (sent != .rejected) return;
    try std.testing.expectEqual(sent.rejected.status, got.rejected.status);
    var want: [max_report_bytes]u8 = undefined;
    var have: [max_report_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(sent.rejected.report.joined(&want), got.rejected.report.joined(&have));
}

test "Draft connection worker reply is bounded and preserves every evidence class" {
    const long: [300]u8 = @splat('m');
    var cut: failure_report.Report = .{};
    _ = cut.code.append("invalid_request_error");
    _ = cut.message.append(&long);
    const requests = [_]check.Request{
        .untried,
        .accepted,
        .no_answer,
        .{ .rejected = .{ .status = 400, .report = failure_report.Report.ofMessage("`input[3]` did not match any supported type") } },
        .{ .rejected = .{ .status = 401, .report = .{} } },
        .{ .rejected = .{ .status = 400, .report = cut } },
    };
    var buffer: [max_reply_bytes]u8 = undefined;
    for (std.enums.values(Report)) |wire| for (requests) |request| {
        if ((wire == .invalid or wire == .credential_unavailable) and request != .untried) continue;
        const answer = wire.outcome(request);
        try expectSameOutcome(answer, try decodeReply(encodeReply(answer, &buffer)));
    };
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 0));
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 255));
    const head = encodeReply(Report.available.outcome(.accepted), &buffer);
    try std.testing.expectEqual(@as(usize, reply_head_bytes), head.len);
    for ([_][]const u8{
        "",
        head[0..1],
        &.{ 0, 1, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), 0, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.accepted), 1, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 200, 0, 0, 0 },
        &.{ @backingInt(Report.invalid), @backingInt(RequestReport.accepted), 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 144, 1, 2, 0, 'o' },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 144, 1, 1, 0, '\n' },
    }) |bytes| try std.testing.expectError(error.InvalidConnectionCheckReply, decodeReply(bytes));
}

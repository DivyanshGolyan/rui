const std = @import("std");
const store = @import("store.zig");
const arguments = @import("read_image_arguments.zig");
const source_file = @import("os/read_image_file.zig");
const action_attempt = @import("action_attempt.zig");
const result_fault = @import("result_fault.zig");
const tool_result = @import("tool_result.zig");
const image_intake = @import("image_intake.zig");
const FileSource = @import("image_file_source.zig").FileSource;

pub const timeout_ms = 300_000;
pub const labels: action_attempt.Labels = .{
    .admission = "image read admission",
    .custody = "image read custody",
    .stop = "image read stop",
    .result = "image read result publication",
    .failure = "image read failure publication",
};

pub const Active = struct {
    failure_text: [256]u8 = undefined,
    attempt: action_attempt.Attempt = undefined,
    source: ?std.Io.File = null,
    result: ?*tool_result.Result = null,
    deadline: std.Io.Clock.Timestamp = undefined,
    file_source: FileSource = undefined,

    pub fn destroy(self: *Active, results: tool_result.Results) void {
        const closing = self.attempt.close();
        if (self.result) |result| result.destroy();
        if (self.source) |source| source.close(results.io);
        results.allocator.destroy(self);
        closing.finish();
    }
};

const Resolution = action_attempt.Resolution;
pub const stopped: Resolution = .{ .text = .{ .code = .cancelled, .text = "Stopped before this image read completed." } };

pub fn step(active: *Active, results: tool_result.Results) ?Resolution {
    if (std.Io.Clock.Timestamp.now(results.io, .awake).raw.nanoseconds >= active.deadline.raw.nanoseconds)
        return .{ .text = .{ .code = .timed_out, .text = "Image read timed out before its result was saved." } };
    const result = active.result.?;
    switch (result.stepImage()) {
        .pending => return null,
        .failed => |fault| return failureResolution(active, fault, .fences_host),
        .kept => {},
        .rejected => |rejection| switch (rejection) {
            .failure => |fault| return failureResolution(active, fault, .fences_host),
            .reason => unreachable,
        },
    }
    return switch (result.finish()) {
        .value => |value| .{ .result = .{ .code = .succeeded, .value = value, .retained = result } },
        .failed => |failure| if (failure.seal) .{ .fence = .{ .phase = "image snapshot sealing", .fault = failure.failure } } else failureResolution(active, failure.failure, .fences_host),
    };
}

fn failedText(buffer: *[256]u8, err: anyerror) []const u8 {
    return std.fmt.bufPrint(buffer, "Image read failed: {s}.", .{@import("input_media.zig").failureReason(err)}) catch unreachable;
}

fn failureResolution(active: *Active, fault: result_fault.Failure, unproven: result_fault.Unproven) ?Resolution {
    return switch (result_fault.settlement(active.attempt.parts.store.isFenced(), fault, unproven)) {
        .fence => .{ .fence = .{ .phase = "image read canonical input", .fault = fault } },
        .uncertain => .{ .fence = .{ .phase = "image snapshot capture", .fault = fault } },
        .unsettled => null,
        .stopped => stopped,
        .storage_full => .storage_full,
        .failed => |err| .{ .text = .{ .code = .failed, .text = failedText(&active.failure_text, err) } },
    };
}

fn preparationFailure(active: *Active, fault: result_fault.Failure) !?Resolution {
    return failureResolution(active, fault, .fails_call) orelse switch (fault) {
        inline else => |err| return err,
    };
}

pub fn startLocal(results: tool_result.Results, active: *Active, admitted_timeout_ms: u64, bytes: []const u8, ticket: store.Ticket) !?Resolution {
    var path: arguments.Path = .{};
    var source: @import("core_tools.zig").SliceSource = .{ .bytes = bytes };
    if (!try arguments.parse(&source, &path)) return preparationFailure(active, .{ .source = error.InvalidImageArguments });
    const now = std.Io.Clock.Timestamp.now(results.io, .awake);
    active.deadline = now.addDuration(.{ .raw = .fromMilliseconds(@intCast(admitted_timeout_ms)), .clock = .awake });
    const launch = active.attempt.launchDurable(.effect, now, ticket, {}, struct {
        fn begin(_: void) !void {}
    }.begin);
    switch (launch) {
        .started => {},
        .authority, .handoff => |err| return if (action_attempt.launchDeferred(err)) err else preparationFailure(active, .{ .store = err }),
    }
    std.debug.assert(active.attempt.stage == .began);
    std.debug.assert(std.fs.path.isAbsolute(path.slice()));
    active.source = source_file.open(results.io, "", path.slice()) catch |err| return preparationFailure(active, .{ .source = err });
    const length = (active.source.?.stat(results.io) catch |err| return preparationFailure(active, .{ .source = err })).size;
    _ = image_intake.preflight(length, null, .{}) catch |err| return preparationFailure(active, .{ .source = err });
    active.file_source = .{ .io = results.io, .file = active.source.?, .length = length };
    const profile = @import("tool_record.zig").Runner.read_image.resultProfile(false);
    active.result = results.create(active.attempt.binding.action_id, profile) catch |err| return failureResolution(active, .{ .capture = err }, .fences_host) orelse return err;
    return switch (active.result.?.beginImage(active.file_source.source(), true)) {
        .pending => null,
        .failed => |fault| preparationFailure(active, fault),
        .rejected => |rejection| switch (rejection) {
            .failure => |fault| preparationFailure(active, fault),
            .reason => unreachable,
        },
        .kept => unreachable,
    };
}

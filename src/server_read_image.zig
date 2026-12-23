const std = @import("std");
const hosted_calls = @import("hosted_calls.zig");
const execution_owner = @import("execution_owner.zig");
const execution = @import("execution.zig");
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const store = @import("store.zig");
const InputCapture = @import("InputCapture.zig");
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

const PreparationFailure = union(enum) { ordinary: result_fault.Failure, result_creation: result_fault.Failure };

pub const Active = struct {
    failure_text: [256]u8 = undefined,
    attempt: action_attempt.Attempt = undefined,
    store: *store.Store = undefined,
    profile: @import("tool_record.zig").Profile = undefined,
    preparation_failure: ?PreparationFailure = null,
    source: ?std.Io.File = null,
    result: ?*tool_result.Result = null,
    input: store.ActionExecutionInput = undefined,
    path: arguments.Path = .{},
    length: u64 = 0,
    deadline: std.Io.Clock.Timestamp = undefined,
    file_source: FileSource = undefined,

    fn recordFailure(self: *Active, failure: result_fault.Failure) anyerror {
        self.preparation_failure = .{ .ordinary = failure };
        return switch (failure) {
            inline else => |err| err,
        };
    }

    fn recordResultCreationFailure(self: *Active, err: anyerror) anyerror {
        self.preparation_failure = .{ .result_creation = .{ .capture = err } };
        return err;
    }

    pub fn destroy(self: *Active, results: tool_result.Results) void {
        const closing = self.attempt.close();
        if (self.result) |result| result.destroy();
        if (self.source) |source| source.close(results.io);
        results.allocator.destroy(self);
        closing.finish();
    }
};

pub const Calls = struct {
    tracked: hosted_calls.Table(Active, .custody) = .{},

    pub fn any(self: *const Calls) bool {
        return self.tracked.any();
    }

    pub fn contains(self: *const Calls, action: u64) bool {
        return self.tracked.contains(action);
    }

    pub noinline fn admit(self: *Calls, parts: action_attempt.Parts, results: tool_result.Results, call: store.ReadyAction) @import("execution_turn.zig").Admission {
        self.tracked.reserveOne(results.allocator) catch return .retry_later;
        const active = results.allocator.create(Active) catch return .retry_later;
        active.* = .{ .store = parts.store };
        active.attempt = switch (action_attempt.admit(parts, call, timeout_ms, labels)) {
            .attempt => |attempt| attempt,
            .declined => |declined| {
                results.allocator.destroy(active);
                return declined.answer(.hosted_call);
            },
        };
        prepare(results, active) catch |err| {
            if (preparationFailure(active, err)) |resolution| _ = active.attempt.settle(resolution);
            active.destroy(results);
            return .admitted;
        };
        self.tracked.install(active);
        return .admitted;
    }

    pub fn service(self: *Calls, results: tool_result.Results) bool {
        return self.tracked.service(results.allocator, results, advance);
    }

    fn advance(active: *Active, results: tool_result.Results) hosted_calls.Step {
        const resolution = switch (active.attempt.stopped()) {
            .fenced => return .halt,
            .stopped => stopped,
            .running => step(active, results) orelse return .progressed,
        };
        _ = active.attempt.settle(resolution);
        active.destroy(results);
        return .retired;
    }

    pub fn shutdown(self: *Calls, results: tool_result.Results) void {
        for (self.tracked.entries.items) |entry| entry.active.destroy(results);
        self.tracked.deinit(results.allocator);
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
    return finish(active);
}

fn finish(active: *Active) ?Resolution {
    const result = active.result.?;
    return switch (result.finish()) {
        .value => |value| .{ .result = .{ .code = .succeeded, .value = value, .retained = result } },
        .failed => |failure| if (failure.seal) .{ .fence = .{ .phase = "image snapshot sealing", .fault = failure.failure } } else failureResolution(active, failure.failure, .fences_host),
    };
}

fn preparationFailure(active: *Active, err: anyerror) ?Resolution {
    return switch (active.preparation_failure orelse PreparationFailure{ .ordinary = .{ .source = err } }) {
        .ordinary => |fault| failureResolution(active, fault, .fails_call),
        .result_creation => |fault| failureResolution(active, fault, .fences_host),
    };
}

fn failedText(buffer: *[256]u8, err: anyerror) []const u8 {
    return std.fmt.bufPrint(buffer, "Image read failed: {s}.", .{@import("input_media.zig").failureReason(err)}) catch unreachable;
}

fn failureResolution(active: *Active, fault: result_fault.Failure, unproven: result_fault.Unproven) ?Resolution {
    return switch (result_fault.settlement(active.store.isFenced(), fault, unproven)) {
        .fence => .{ .fence = .{ .phase = "image read canonical input", .fault = fault } },
        .uncertain => .{ .fence = .{ .phase = "image snapshot capture", .fault = fault } },
        .unsettled => null,
        .stopped => stopped,
        .storage_full => .storage_full,
        .failed => |err| .{ .text = .{ .code = .failed, .text = failedText(&active.failure_text, err) } },
    };
}

const Source = struct {
    reader: *store.ContentReader,
    length: u64,
    at: u64 = 0,
    used: usize = 0,
    cursor: usize = 0,
    bytes: [2048]u8 = undefined,

    pub fn peek(self: *Source) !?u8 {
        if (self.cursor == self.used) {
            if (self.at == self.length) return null;
            self.used = try self.reader.read(self.at, &self.bytes);
            if (self.used == 0) return error.ShortCanonicalRead;
            self.at += self.used;
            self.cursor = 0;
        }
        return self.bytes[self.cursor];
    }
    pub fn take(self: *Source) !u8 {
        const byte = (try self.peek()) orelse return error.ShortCanonicalRead;
        self.cursor += 1;
        return byte;
    }
};

fn openSource(context: anytype) !void {
    if (context.local) std.debug.assert(context.active.attempt.stage == .began);
    context.active.source = source_file.open(context.io, context.active.input.runner.read_image.workspace.slice(), context.active.path.slice()) catch |err| return context.active.recordFailure(.{ .source = err });
}

noinline fn prepare(results: tool_result.Results, active: *Active) !void {
    active.store.readActionExecutionInput(.read_image, active.attempt.binding, &active.input) catch |err| return active.recordFailure(.{ .store = err });
    active.profile = @import("tool_record.zig").Runner.read_image.resultProfile(false);
    var reader: store.ContentReader = undefined;
    reader.open(active.store.openContent(active.store.bindToRef(active.input.session.slice()), active.input.arguments) catch |err| return active.recordFailure(.{ .store = err }));
    defer reader.close();
    var source: Source = .{ .reader = &reader, .length = active.input.arguments.length };
    if (!(arguments.parse(&source, &active.path) catch |err| return active.recordFailure(.{ .store = err }))) return active.recordFailure(.{ .source = error.InvalidImageArguments });
    try start(results, active, null);
}

pub fn startLocal(results: tool_result.Results, active: *Active, input: *const store.ActionExecutionInput, bytes: []const u8, ticket: store.Ticket) !?Resolution {
    active.input = input.*;
    active.profile = @import("tool_record.zig").Runner.read_image.resultProfile(false);
    var source: @import("core_tools.zig").SliceSource = .{ .bytes = bytes };
    if (!try arguments.parse(&source, &active.path)) return preparationFailure(active, error.InvalidImageArguments);
    start(results, active, ticket) catch |err| return if (action_attempt.launchDeferred(err)) err else preparationFailure(active, err) orelse return err;
    return null;
}

fn start(results: tool_result.Results, active: *Active, ticket: ?store.Ticket) !void {
    const now = std.Io.Clock.Timestamp.now(results.io, .awake);
    active.deadline = now.addDuration(.{ .raw = .fromMilliseconds(@intCast(active.input.timeout_ms)), .clock = .awake });
    const context = .{ .io = results.io, .active = active, .local = ticket != null };
    const launch = active.attempt.launchDurable(.effect, now, ticket, context, struct {
        fn begin(c: @TypeOf(context)) !void {
            if (!c.local) try openSource(c);
        }
    }.begin);
    switch (launch) {
        .started => {},
        .authority, .handoff => |err| return if (action_attempt.launchDeferred(err) or active.preparation_failure != null) err else active.recordFailure(.{ .store = err }),
    }
    if (context.local) try openSource(context);
    active.length = (active.source.?.stat(results.io) catch |err| return active.recordFailure(.{ .source = err })).size;
    _ = image_intake.preflight(active.length, null, .{}) catch |err| return active.recordFailure(.{ .source = err });
    active.file_source = .{ .io = results.io, .file = active.source.?, .length = active.length };
    active.result = results.create(active.attempt.binding.action_id, active.profile) catch |err| return active.recordResultCreationFailure(err);
    switch (active.result.?.beginImage(active.file_source.source(), true)) {
        .pending => {},
        .failed => |fault| return active.recordFailure(fault),
        .rejected => |rejection| switch (rejection) {
            .failure => |fault| return active.recordFailure(fault),
            .reason => unreachable,
        },
        .kept => unreachable,
    }
}

const TestCase = enum { snapshot, gif, webp, animated, missing, invalid, oversized, stop, stop_between_ticks, background, source_io, result_allocation, empty_allocation, oversized_allocation, capture, seal, publication, shutdown, payload_capacity, index_capacity };

fn unreachableOpen(_: anytype) !void {
    @panic("launch authority was already spent");
}

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;

test "still image formats from read_image survive Store publication and animation is explained" {
    try testReadImage(&.{ .gif, .webp, .animated });
}

test "read_image custody owns snapshot publication stop background and recovery" {
    try testReadImage(&.{ .snapshot, .missing, .invalid, .oversized, .stop, .background, .source_io, .capture, .seal, .publication, .shutdown });
}

test "read_image preflight precedes result allocation and OOM fences" {
    try testReadImage(&.{ .empty_allocation, .oversized_allocation, .result_allocation });
}

test "read_image stop between bounded file reads releases custody" {
    try testReadImage(&.{.stop_between_ticks});
}

test "read_image payload growth exhaustion settles failure and releases custody" {
    try testReadImage(&.{.payload_capacity});
}

test "read_image index creation exhaustion settles failure and releases custody" {
    try testReadImage(&.{.index_capacity});
}

fn testReadImage(cases: []const TestCase) !void {
    if (!source_file.available) return error.SkipZigTest;
    const testing = store.testing;
    const protocol = @import("protocol.zig");
    const retention = @import("output_retention.zig");
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const multi_png = @embedFile("codecs/fixtures/image-input/pixel-multi-window.png");
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var storage: store.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
        var storage_open = true;
        defer if (storage_open) storage.close() catch unreachable;
        var configure = try testing.completeConfiguration("image-config", "", root, "model-a");
        configure.configuration.tools = try .of(&.{"read_image"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        const session = (try storage.configure(&configure, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, "image-input", "image-message", session.slice(), "Read an image.");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&storage, &tmp, model, "image-call", &.{.{
            .item_id = "image-item",
            .name = "read_image",
            .encoded_call_id = "image-call",
            .decoded_call_id = "image-call",
            .encoded_arguments = "{\\\"path\\\":\\\"image.png\\\"}",
            .decoded_arguments = "{\"path\":\"image.png\"}",
        }});
        const media = @import("input_media.zig");
        const bytes: []const u8 = switch (case) {
            .gif => media.gif_fixture,
            .webp => media.webp_fixture,
            .animated => media.animated_webp,
            .invalid => "not an image",
            .empty_allocation => "",
            .payload_capacity, .stop_between_ticks => multi_png,
            else => png,
        };
        if (case != .missing) {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = bytes });
            if (case == .oversized or case == .oversized_allocation) {
                const file = try tmp.dir.openFile(std.testing.io, "image.png", .{ .mode = .read_write });
                defer file.close(std.testing.io);
                try file.setLength(std.testing.io, (@as(@import("input_media.zig").Limits, .{})).max_bytes + 1);
            }
        }
        const selected = (try storage.nextAction(.read_image, .{ .free_credit = .one, .mcp_open = false })).?;
        const baseline: u64 = if (case == .payload_capacity or case == .index_capacity) 17 else 0;
        var used: std.atomic.Value(u64) = .init(baseline);
        var retained: [2]retention.Entry = @splat(.{});
        const limit: u64 = baseline + switch (case) {
            .payload_capacity => InputCapture.window_bytes + 1,
            .index_capacity => png.len + @import("input_parts.zig").Record.byte_length - 1,
            else => 1024 * 1024,
        };
        var queue = retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = limit }, &retained);
        defer queue.cleanupAll();
        var records: [1]execution.CustodyRecord = @splat(.{});
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 2 });
        var host: Fixture = .{ .io = std.testing.io, .allocator = if (case == .result_allocation or case == .empty_allocation or case == .oversized_allocation) failing.allocator() else std.testing.allocator, .lease = undefined, .store = &storage, .retention = &queue };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        const results: tool_result.Results = .{ .io = std.testing.io, .allocator = host.allocator, .retention = &queue };
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const parts: action_attempt.Parts = execution_state.attempts(&storage, host.probes, 30_000);
        var capture_vtable = std.testing.io.vtable.*;
        var calls: Calls = .{};
        defer calls.shutdown(results);
        try std.testing.expectEqual(@import("execution_turn.zig").Admission.admitted, calls.admit(parts, results, selected));
        if (case == .missing or case == .oversized or case == .result_allocation or case == .empty_allocation or case == .oversized_allocation) {
            try std.testing.expect(!calls.any());
        } else {
            const active = calls.tracked.entries.items[0].active;
            try std.testing.expectEqual(@as(usize, 1), parts.custody.occupied());
            try std.testing.expect(calls.contains(selected.action_id));
            switch (active.attempt.launch(.effect, .now(std.testing.io, .awake), {}, unreachableOpen)) {
                .authority => |err| try std.testing.expectEqual(error.DispatchPermitConsumed, err),
                else => return error.TestUnexpectedResult,
            }
            if (case == .payload_capacity or case == .stop_between_ticks) {
                try std.testing.expect(calls.service(results));
                try std.testing.expect(calls.any());
                try std.testing.expectEqual(@as(u64, InputCapture.window_bytes), active.file_source.offset);
                try std.testing.expectEqual(baseline + InputCapture.window_bytes, used.load(.acquire));
            }
            if (case == .capture) {
                capture_vtable.fileWritePositional = struct {
                    fn write(_: ?*anyopaque, _: std.Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) std.Io.File.WritePositionalError!usize {
                        return error.InputOutput;
                    }
                }.write;
                active.result.?.capture.?.io.vtable = &capture_vtable;
            }
            if (case == .snapshot) {
                try tmp.dir.rename("image.png", tmp.dir, "original.png", std.testing.io);
                try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.png", .data = "replacement" });
            }
            if (case == .stop or case == .stop_between_ticks) {
                var stop = try store.testingCompleteSessionStop("image-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            }
            if (case == .background) try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = selected.session, .action_id = selected.action_id } }, .{}) == .accepted);
            if (case == .publication) parts.probes.arm(.result_before_commit);
            if (case == .source_io) {
                var source_io = std.testing.io;
                var source_vtable = source_io.vtable.*;
                source_vtable.fileReadPositional = struct {
                    fn read(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
                        return error.InputOutput;
                    }
                }.read;
                source_io.vtable = &source_vtable;
                active.file_source.io = source_io;
                const outcome = active.result.?.stepImage();
                try std.testing.expect(outcome == .failed);
                try std.testing.expect(outcome.failed == .source);
                _ = active.attempt.settle(failureResolution(active, outcome.failed, .fences_host).?);
                calls.shutdown(results);
                try std.testing.expect(parts.lifecycle.launchAllowed());
            } else if (case == .seal) {
                const complete = active.result.?.stepImage();
                try std.testing.expect(complete == .kept);
                try active.result.?.capture.?.resources.?.index.setLength(std.testing.io, 0);
                _ = active.attempt.settle(finish(active).?);
                calls.shutdown(results);
            } else if (case == .shutdown) {
                _ = parts.lifecycle.advance(.stopping);
                calls.shutdown(results);
            } else try std.testing.expect(calls.service(results));
        }
        try std.testing.expect(!calls.any());
        try std.testing.expectEqual(@as(usize, 0), parts.custody.occupied());
        try std.testing.expectEqual(baseline, used.load(.acquire));
        if (case == .result_allocation or case == .capture or case == .seal or case == .publication or case == .shutdown) {
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{selected.action_id}));
            if (case != .shutdown) try std.testing.expect(!parts.lifecycle.launchAllowed());
            if (case == .publication) try std.testing.expect(storage.isFenced());
            try tmp.dir.deleteFile(std.testing.io, "image.png");
            try storage.close();
            storage_open = false;
            try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
            storage_open = true;
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
        }
        if (case == .empty_allocation or case == .oversized_allocation) {
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expect(parts.lifecycle.launchAllowed());
        }
        const failure_text: ?[]const u8 = switch (case) {
            .empty_allocation => "Image read failed: TruncatedImage.",
            .oversized_allocation => "Image read failed: ImageResourceLimit.",
            .animated => "Image read failed: animated images are not supported.",
            else => null,
        };
        if (failure_text) |text| {
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.form=0 AND c.byte_length=?2 AND c.digest=?3", .{ selected.action_id, text.len, testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
        }
        if (case == .result_allocation) try std.testing.expect(failing.has_induced_failure);
        if (case == .payload_capacity or case == .index_capacity) {
            try std.testing.expect(parts.lifecycle.launchAllowed());
            try std.testing.expect(!storage.isFenced());
            const text = result_fault.storage_failed_text;
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='storage_failed' AND c.form=0 AND c.byte_length=?2 AND c.digest=?3", .{ selected.action_id, text.len, testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
            try std.testing.expect(!(try storage.recoverOneUncertainAction(.empty())));
        }
        const code = switch (case) {
            .snapshot, .background, .gif, .webp => "succeeded",
            .stop, .stop_between_ticks => "cancelled",
            .payload_capacity, .index_capacity => "storage_failed",
            .result_allocation, .capture, .seal, .publication, .shutdown => "indeterminate",
            else => "failed",
        };
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2 AND attempt_ordinal=1", .{ selected.action_id, code }));
        if (std.mem.eql(u8, code, "succeeded")) {
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2", .{ testing.Blob{ .bytes = &protocol.contentDigest(bytes) }, bytes.len }));
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation action JOIN content result ON result.content_id=action.resolution_content_id WHERE action.action_id=?1 AND result.form=1", .{selected.action_id}));
        }
        try std.testing.expect(try storage.nextAction(.read_image, .{ .free_credit = .one, .mcp_open = true }) == null);
    }
}

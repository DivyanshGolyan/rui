const std = @import("std");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");
const result_fault = @import("result_fault.zig");
const result_text = @import("mcp/result_text.zig");

const ImageDecoder = struct {
    encoded: []const u8 = "",
    decoder: @import("mcp/result_parts.zig").Decoder = undefined,

    pub fn source(self: *ImageDecoder, image: @import("mcp/result_parts.zig").Image) error{ UnsupportedMimeType, InvalidBase64 }!@import("image_intake.zig").Source {
        var text: @import("codecs/json.zig").Text = .{ .length = 0 };
        @import("codecs/json.zig").decode(image.mime, &text);
        const mime = text.slice() orelse return error.UnsupportedMimeType;
        const format = @import("input_media.zig").Format.fromMime(mime) orelse return error.UnsupportedMimeType;
        self.encoded = image.data;
        self.decoder = @import("mcp/result_parts.zig").Decoder.init(image.data);
        var window: [2048]u8 = undefined;
        var length: u64 = 0;
        while (true) {
            const bytes = try self.decoder.next(&window);
            if (bytes.len == 0) break;
            length += bytes.len;
        }
        self.decoder = @import("mcp/result_parts.zig").Decoder.init(image.data);
        return .{ .length = length, .format = format, .context = self, .next = next, .rewind = rewind };
    }

    fn next(context: *anyopaque, window: []u8) anyerror!usize {
        const self: *ImageDecoder = @ptrCast(@alignCast(context));
        return (try self.decoder.next(window)).len;
    }

    fn rewind(context: *anyopaque) anyerror!void {
        const self: *ImageDecoder = @ptrCast(@alignCast(context));
        self.decoder = @import("mcp/result_parts.zig").Decoder.init(self.encoded);
    }
};

pub const Rendered = union(enum) { code: result_text.Code, failed: @import("result_fault.zig").Failure };

pub fn renderResult(result: *@import("tool_result.zig").Result, ended: result_text.Ended) Rendered {
    var sink: ResultSink = .{ .out = result.text(), .result = result };
    const code = result_text.render(&sink, ended) catch |err| return .{ .failed = sink.failure orelse .{ .capture = err } };
    return .{ .code = code };
}

const ResultSink = struct {
    out: *std.Io.Writer,
    result: *@import("tool_result.zig").Result,
    failure: ?@import("result_fault.zig").Failure = null,

    fn diagnostic(self: *ResultSink, reason: []const u8) !void {
        try @import("image_intake.zig").writeInPlace(self.out, reason);
    }

    pub fn badImage(self: *ResultSink, reason: []const u8, _: []const u8) !void {
        try self.diagnostic(reason);
    }

    pub fn image(self: *ResultSink, image_block: @import("mcp/result_parts.zig").Image, _: []const u8, last: bool) !void {
        var decoder: ImageDecoder = .{};
        const source = decoder.source(image_block) catch |err| return self.diagnostic(switch (err) {
            error.UnsupportedMimeType => "unsupported MIME type",
            error.InvalidBase64 => "invalid base64",
        });
        var progress = self.result.beginImage(source, last);
        while (true) switch (progress) {
            .pending => progress = self.result.stepImage(),
            .kept => return,
            .rejected => |rejection| return self.diagnostic(switch (rejection) {
                .reason => |reason| reason,
                .failure => |failure| switch (failure) {
                    inline else => |err| @import("input_media.zig").failureReason(err),
                },
            }),
            .failed => |failure| {
                self.failure = failure;
                return error.ResultFailure;
            },
        };
    }
};

fn outcomeEvidence(ending: result_text.Ending, code: result_text.Code) @import("diagnostic.zig").Evidence {
    const partial: ?@import("mcp/reply.zig").Answer = switch (ending) {
        .not_sent => return .{ .primary = .{ .cause = .{ .tool = .disconnected }, .effect = .excluded } },
        .lost => return .{ .primary = .{ .cause = .{ .tool = .disconnected }, .effect = .possible } },
        .timed_out => |timeout| return .{ .primary = .{ .cause = .{ .transport = .timeout }, .effect = if (timeout.sent) .possible else .excluded } },
        .truncated, .oversized => |answer| answer,
        .outcome => |outcome| if (outcome != .task_lost) null else switch (outcome.task_lost) {
            .refused, .oversized => |answer| if (answer.extent == .cut) answer else null,
            .rpc_error, .unreadable => null,
        },
    };
    var evidence: @import("diagnostic.zig").Evidence = .{
        .primary = .{ .cause = if (code == .cancelled) .interrupted else .unknown, .effect = if (code == .indeterminate) .possible else .answered },
    };
    if (partial) |answer| {
        evidence.capture = .partial;
        if (answer.interruption) |cause| evidence.primary.cause = .{ .transport = if (cause == error.Timeout) .timeout else .connection };
    }
    return evidence;
}

test "Action diagnostics distinguish unsent MCP calls from lost replies" {
    const partial = outcomeEvidence(.{ .truncated = .{ .bytes = "", .id = 7, .status = 403, .extent = .cut, .interruption = error.Timeout } }, .failed);
    try std.testing.expectEqual(.answered, partial.primary.effect);
    try std.testing.expectEqual(.timeout, partial.primary.cause.transport);
    try std.testing.expectEqual(.partial, partial.capture);
    const refused: result_text.Ending = .{ .outcome = @import("mcp/reply.zig").readTaskAnswer(.{ .bytes = "", .id = 7, .status = 403, .extent = .cut, .interruption = error.Timeout }, "t") };
    const poll = outcomeEvidence(refused, result_text.classify(refused));
    try std.testing.expectEqual(.possible, poll.primary.effect);
    try std.testing.expectEqual(.timeout, poll.primary.cause.transport);
    try std.testing.expectEqual(.partial, poll.capture);
    const before = outcomeEvidence(.{ .not_sent = error.ConnectFailed }, .spawn_failed);
    try std.testing.expectEqual(.excluded, before.primary.effect);
    const after = outcomeEvidence(.{ .lost = error.ConnectionResetByPeer }, .indeterminate);
    try std.testing.expectEqual(.disconnected, after.primary.cause.tool);
    try std.testing.expectEqual(.possible, after.primary.effect);
    for ([_]bool{ false, true }) |sent| {
        const timeout = outcomeEvidence(.{ .timed_out = .{ .sent = sent, .after_ms = 100 } }, if (sent) .indeterminate else .spawn_failed);
        try std.testing.expectEqual(if (sent) after.primary.effect else before.primary.effect, timeout.primary.effect);
        try std.testing.expectEqual(.timeout, timeout.primary.cause.transport);
    }
}

pub noinline fn complete(results: tool_result.Results, settler: anytype, profile: @import("tool_record.zig").Profile, ended: result_text.Ended) void {
    const result = results.create(settler.binding.action_id, profile) catch |err| {
        _ = settler.settle(.{ .fence = .{ .phase = "MCP result creation", .fault = .{ .capture = err } } });
        return;
    };
    defer result.destroy();
    materialize(settler, result, ended);
}

pub fn materialize(settler: anytype, result: *tool_result.Result, ended: result_text.Ended) void {
    const rendered = renderResult(result, ended);
    const code = switch (rendered) {
        .failed => |failure| {
            settleFailure(settler, failure, false, outcomeEvidence(ended.ended, result_text.classify(ended.ended)));
            return;
        },
        .code => |code| code,
    };
    const resolution: store.ActionResolutionCode = switch (code) {
        .succeeded => .succeeded,
        .failed => .failed,
        .spawn_failed => .spawn_failed,
        .indeterminate => .indeterminate,
        .cancelled => .cancelled,
    };
    const evidence = outcomeEvidence(ended.ended, code);
    const finished = result.finish();
    switch (finished) {
        .failed => |failed| settleFailure(settler, failed.failure, failed.seal, evidence),
        .value => |value| _ = settler.settle(.{ .result = .{ .code = resolution, .value = value, .retained = result, .evidence = evidence } }),
    }
}

fn settleFailure(settler: anytype, failure: result_fault.Failure, seal: bool, evidence: @import("diagnostic.zig").Evidence) void {
    if (seal) {
        _ = settler.settle(.{ .fence = .{ .phase = "MCP image sealing", .fault = failure } });
    } else if (result_fault.classify(failure) == .storage_full) {
        _ = settler.settle(@import("action_attempt.zig").Resolution.storageFull(evidence.primary.effect));
    } else {
        _ = settler.settle(.{ .fence = .{ .phase = "MCP result capture", .fault = failure } });
    }
}

test "MCP capture exhaustion preserves the observed execution effect" {
    const Resolution = @import("action_attempt.zig").Resolution;
    const Sink = struct {
        resolution: Resolution = undefined,

        fn settle(self: *@This(), resolution: Resolution) void {
            self.resolution = resolution;
        }
    };
    const Case = struct { ending: result_text.Ending, effect: @import("diagnostic.zig").Effect };
    for ([_]Case{
        .{ .ending = .{ .not_sent = error.ConnectFailed }, .effect = .excluded },
        .{ .ending = .{ .lost = error.ConnectionResetByPeer }, .effect = .possible },
        .{ .ending = .{ .timed_out = .{ .sent = false, .after_ms = 10 } }, .effect = .excluded },
        .{ .ending = .{ .timed_out = .{ .sent = true, .after_ms = 10 } }, .effect = .possible },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 503, .body = "" } } }, .effect = .possible },
        .{ .ending = .{ .outcome = .{ .result = .{ .content = "[]", .structured = null, .is_error = false } } }, .effect = .answered },
    }) |case| {
        var sink: Sink = .{};
        settleFailure(&sink, .{ .capture = error.ScratchCapacityExceeded }, false, outcomeEvidence(case.ending, result_text.classify(case.ending)));
        try std.testing.expectEqual(.storage_failed, sink.resolution.text.code);
        const evidence = sink.resolution.text.evidence.?;
        try std.testing.expectEqual(case.effect, evidence.primary.effect);
        try std.testing.expectEqual(.capacity, evidence.primary.cause.storage);
        try std.testing.expectEqual(.failed, evidence.capture);
    }
}

test "still image formats compare decoded MCP MIME without case and explain rejected bytes in place" {
    const media = @import("input_media.zig");
    const retention = @import("output_retention.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var entries: [1]retention.Entry = @splat(.{});
    var queue = retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = 1_000_000 }, &entries);
    defer queue.cleanupAll();
    const results: tool_result.Results = .{ .io = std.testing.io, .allocator = std.testing.allocator, .retention = &queue };
    const Row = struct { mime: []const u8, data: []const u8, reason: []const u8 };
    for ([_]Row{
        .{ .mime = "image/JPEG", .data = media.fixtureBase64(media.gif_fixture), .reason = "ImageMimeMismatch" },
        .{ .mime = "IMAGE/WEBP", .data = media.fixtureBase64(media.animated_webp), .reason = "animated images are not supported" },
        .{ .mime = "Image\\/g\\u0049f", .data = media.fixtureBase64(media.animated_gif), .reason = "animated images are not supported" },
        .{ .mime = "image/bmp", .data = media.fixtureBase64(media.gif_fixture), .reason = "unsupported MIME type" },
    }) |row| {
        const result = try results.create(1, .{ .excerpt_bytes = 10_000, .retain = false });
        defer result.destroy();
        const content = try std.fmt.allocPrint(std.testing.allocator, "[{{\"type\":\"image\",\"mimeType\":\"{s}\",\"data\":\"{s}\"}}]", .{ row.mime, row.data });
        defer std.testing.allocator.free(content);
        const rendered = renderResult(result, .{ .server_name = "test", .ended = .{ .outcome = .{ .result = .{ .content = content, .structured = null, .is_error = false } } } });
        try std.testing.expect(rendered == .code and rendered.code == .succeeded);
        var buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, "[Image unavailable: {s}]", .{row.reason});
        try std.testing.expectEqualStrings(expected, result.finish().value.text);
    }
}

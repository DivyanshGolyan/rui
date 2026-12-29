const std = @import("std");
const codec = @import("codec_abi.zig");

pub const Reason = blk: {
    @setEvalBranchQuota(100_000);
    const extra = [_][]const u8{
        "EmptySseData",               "IncompleteSseEvent",   "MissingAssistantAnswer",      "MissingCompactionItem",
        "MissingProviderOutputItems", "MultipleFinalAnswers", "UnsupportedNormalizedLayout", "UnsupportedOutputSchema",
        "InvalidProviderEnvelope",
    };
    var all: [std.meta.tags(codec.Reason).len + extra.len][]const u8 = undefined;
    var n = 0;
    for (std.meta.tags(codec.Reason)) |reason| switch (reason) {
        .context_overflow, .provider_connection_closed, .temporary_provider_failure, .continuation_unavailable, .reasoning_deadline_exceeded, .provider_output_limit => {},
        else => {
            all[n] = codec.reasonName(reason);
            n += 1;
        },
    };
    const names = all[0..n].* ++ extra;
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    break :blk @Enum(u8, .exhaustive, &names, &values);
};

pub const Failure = struct { code: []const u8, cause: @import("diagnostic.zig").Cause };

pub fn failure(comptime output: @import("failure_class.zig").Output) Failure {
    return .{
        .code = @tagName(output),
        .cause = switch (comptime output.class()) {
            .malformed_output => .{ .provider = .malformed_output },
            .unsupported_output => .{ .provider = .unsupported_output },
            else => unreachable,
        },
    };
}

pub fn classify(reason: Reason) Failure {
    return switch (reason) {
        .UnsupportedProviderOutput,
        .UnsupportedItemStatus,
        .UnsupportedAsyncCall,
        .UnsupportedCallControl,
        .UnsupportedCaller,
        .UnsupportedMetadataAuthority,
        .UnsupportedReasoningText,
        .UnsupportedReasoningBlock,
        .UnsupportedAnnotation,
        .UnsupportedItemType,
        .UnsupportedMessageRole,
        .UnsupportedMessagePhase,
        .UnsupportedContentBlock,
        .UnsupportedResponseStatus,
        .UnsupportedEventType,
        => failure(.unsupported_provider_output),
        .UnsupportedOutputSchema => failure(.unsupported_output_schema),
        else => failure(.malformed_provider_output),
    };
}

pub fn matches(reason: Reason, fact: @import("diagnostic.zig").Fact) bool {
    return fact.effect == .answered and fact.status == 200 and fact.cause == .provider and fact.cause.provider == classify(reason).cause.provider;
}

pub const Location = struct {
    stage: codec.Stage = .stream,
    byte_offset: u64 = 0,
    output_index: ?u64 = null,

    pub fn format(self: Location, err: anyerror, buffer: *[512]u8) []const u8 {
        return self.formatName(@errorName(err), buffer);
    }

    fn formatName(self: Location, name: []const u8, buffer: *[512]u8) []const u8 {
        return std.fmt.bufPrint(
            buffer,
            "{{\"reason\":\"{s}\",\"stage\":\"{s}\",\"byte_offset\":\"{d}\",\"output_index\":{?d}}}",
            .{ name, @tagName(self.stage), self.byte_offset, self.output_index },
        ) catch unreachable;
    }
};

pub fn parseReason(bytes: []const u8) ?Reason {
    const Saved = struct {
        reason: Reason,
        stage: codec.Stage,
        byte_offset: []const u8,
        output_index: ?u64,
    };
    var scratch: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const saved = std.json.parseFromSliceLeaky(Saved, fixed.allocator(), bytes, .{}) catch return null;
    const location: Location = .{
        .stage = saved.stage,
        .byte_offset = std.fmt.parseInt(u64, saved.byte_offset, 10) catch return null,
        .output_index = saved.output_index,
    };
    const canonical = location.formatName(@tagName(saved.reason), &scratch);
    return if (std.mem.eql(u8, bytes, canonical)) saved.reason else null;
}

test "saved rejections expose only known decoder names in complete diagnostics" {
    var buffer: [512]u8 = undefined;
    const location: Location = .{ .byte_offset = 42 };
    try std.testing.expectEqual(Reason.IncompleteSseEvent, parseReason(location.format(error.IncompleteSseEvent, &buffer)).?);
    const known = location.format(error.ExpectedJsonString, &buffer);
    try std.testing.expectEqual(Reason.ExpectedJsonString, parseReason(known).?);
    try std.testing.expect(parseReason(known[0 .. known.len - 1]) == null);
    try std.testing.expect(parseReason(location.format(error.Secret, &buffer)) == null);
    try std.testing.expect(parseReason("{\"reason\":\"ExpectedJsonString\",\"stage\":\"stream\",\"byte_offset\":\"42\",\"output_index\":null,\"message\":\"SECRET\"}") == null);
}

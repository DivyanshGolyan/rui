const std = @import("std");
const message = @import("message.zig");
const reply = @import("reply.zig");

pub const Kind = enum { discover, list, subscribe_tools, call, task };

pub const unsupported_version_code = -32022;

pub const Refusal = union(enum) { unsupported_version, rejected: i64, malformed };

pub const Answer = union(enum) { ready, refused: Refusal, invalid, keep };

pub fn of(kind: Kind, id: u64, content: reply.Message) Answer {
    switch (kind) {
        .discover => return switch (content) {
            .result => |result| switch (reply.discovery(result, message.protocol_version) catch return .{ .refused = .malformed }) {
                .supported => .ready,
                .unsupported => .{ .refused = .unsupported_version },
            },
            .rpc_error => |failure| .{ .refused = if (failure.code == unsupported_version_code) .unsupported_version else .{ .rejected = failure.code } },
            .notification, .progress => unreachable,
        },
        .subscribe_tools => if (content == .result and !reply.subscriptionEnded(content.result, id)) return .invalid,
        .list, .call, .task => {},
    }
    return .keep;
}

test "a stdio response readies or refuses the probe, ends a subscription only by naming it, and is otherwise kept" {
    const supported = "{\"resultType\":\"complete\",\"supportedVersions\":[\"" ++ message.protocol_version ++ "\"],\"capabilities\":{}}";
    const older = "{\"supportedVersions\":[\"2025-11-25\"],\"capabilities\":{}}";
    const no_versions = "{\"capabilities\":{}}";
    const ended = "{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":3}}";
    const other_subscription = "{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":4}}";
    const unnamed = "{\"resultType\":\"complete\"}";
    const unsupported: reply.Message = .{ .rpc_error = .{ .code = unsupported_version_code, .message = "Unsupported version", .data = null } };
    const unknown_method: reply.Message = .{ .rpc_error = .{ .code = -32601, .message = "Unknown method", .data = null } };
    const Row = struct { kind: Kind, content: reply.Message, want: Answer };
    for ([_]Row{
        .{ .kind = .discover, .content = .{ .result = supported }, .want = .ready },
        .{ .kind = .discover, .content = .{ .result = older }, .want = .{ .refused = .unsupported_version } },
        .{ .kind = .discover, .content = unsupported, .want = .{ .refused = .unsupported_version } },
        .{ .kind = .discover, .content = unknown_method, .want = .{ .refused = .{ .rejected = -32601 } } },
        .{ .kind = .discover, .content = .{ .result = no_versions }, .want = .{ .refused = .malformed } },
        .{ .kind = .discover, .content = .{ .result = "{\"resultType\":\"task\",\"supportedVersions\":[\"" ++ message.protocol_version ++ "\"],\"capabilities\":{}}" }, .want = .{ .refused = .malformed } },
        .{ .kind = .subscribe_tools, .content = .{ .result = ended }, .want = .keep },
        .{ .kind = .subscribe_tools, .content = .{ .result = other_subscription }, .want = .invalid },
        .{ .kind = .subscribe_tools, .content = .{ .result = unnamed }, .want = .invalid },
        .{ .kind = .subscribe_tools, .content = .{ .result = "{\"resultType\":\"task\"}" }, .want = .invalid },
        .{ .kind = .subscribe_tools, .content = unknown_method, .want = .keep },
        .{ .kind = .list, .content = .{ .result = "{\"tools\":[]}" }, .want = .keep },
        .{ .kind = .list, .content = unknown_method, .want = .keep },
        .{ .kind = .call, .content = .{ .result = supported }, .want = .keep },
        .{ .kind = .call, .content = unsupported, .want = .keep },
        .{ .kind = .task, .content = .{ .result = ended }, .want = .keep },
        .{ .kind = .task, .content = unknown_method, .want = .keep },
    }) |row| try std.testing.expectEqualDeep(row.want, of(row.kind, 3, row.content));
}

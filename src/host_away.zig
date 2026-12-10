const std = @import("std");
const protocol = @import("protocol.zig");
const ReadFailure = @import("mutation_answer.zig").ReadFailure;

const capacity_codes = [_][]const u8{
    "connection_capacity_exhausted",
    "classification_capacity_exhausted",
    "ordinary_capacity_exhausted",
    "discovery_capacity_exhausted",
};

pub const Unavailable = enum { busy, fenced };

pub fn unavailable(status: u16, body: []const u8) ?Unavailable {
    if (status != 503 or body.len > protocol.max_control_error_response_bytes) return null;
    var parse_storage: [protocol.max_control_error_response_bytes * 2]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&parse_storage);
    const reply = std.json.parseFromSliceLeaky(struct {
        version: []const u8,
        type: []const u8,
        code: []const u8,
    }, arena.allocator(), body, .{ .ignore_unknown_fields = false, .allocate = .alloc_if_needed }) catch return null;
    if (!std.mem.eql(u8, reply.version, protocol.wire_version)) return null;
    var failure: ReadFailure = .{ .status = status, .diagnostic = .{ .type = .{}, .code = .{} } };
    failure.diagnostic.code.set(reply.code) catch return null;
    if (std.mem.eql(u8, reply.type, "host_unavailable")) return if (failure.fenced()) .fenced else null;
    if (!std.mem.eql(u8, reply.type, "busy")) return null;
    for (capacity_codes) |code| if (std.mem.eql(u8, reply.code, code)) return .busy;
    return null;
}

pub fn away(failure: ReadFailure, body: []const u8) bool {
    return unavailable(failure.status, body) != null or failure.instanceChanged();
}

fn errorBody(comptime kind: []const u8, comptime code: []const u8) []const u8 {
    return "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"" ++ kind ++ "\",\"code\":\"" ++ code ++ "\"}";
}

test "a 503 reads as the Host away only for a complete busy-capacity or fenced error on this wire" {
    const oversized: [protocol.max_control_error_response_bytes + 1]u8 = @splat(' ');
    const Row = struct { status: u16, body: []const u8, want: ?Unavailable };
    for ([_]Row{
        .{ .status = 503, .body = errorBody("busy", "connection_capacity_exhausted"), .want = .busy },
        .{ .status = 503, .body = errorBody("busy", "classification_capacity_exhausted"), .want = .busy },
        .{ .status = 503, .body = errorBody("busy", "ordinary_capacity_exhausted"), .want = .busy },
        .{ .status = 503, .body = errorBody("busy", "discovery_capacity_exhausted"), .want = .busy },
        .{ .status = 503, .body = errorBody("host_unavailable", "dispatch_fenced"), .want = .fenced },
        .{ .status = 500, .body = errorBody("host_unavailable", "dispatch_fenced"), .want = null },
        .{ .status = 409, .body = errorBody("busy", "ordinary_capacity_exhausted"), .want = null },
        .{ .status = 503, .body = "", .want = null },
        .{ .status = 503, .body = "{}", .want = null },
        .{ .status = 503, .body = protocol.host_stop_ack, .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.other_wire_version ++ "\",\"type\":\"busy\",\"code\":\"ordinary_capacity_exhausted\"}", .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.other_wire_version ++ "\",\"type\":\"busy\",\"code\":\"discovery_capacity_exhausted\"}", .want = null },
        .{ .status = 503, .body = errorBody("busy", "dispatch_fenced"), .want = null },
        .{ .status = 503, .body = errorBody("busy", "busy"), .want = null },
        .{ .status = 503, .body = errorBody("host_unavailable", "unknown"), .want = null },
        .{ .status = 503, .body = errorBody("host_unavailable", "discovery_capacity_exhausted"), .want = null },
        .{ .status = 503, .body = errorBody("invocation_error", "dispatch_fenced"), .want = null },
        .{ .status = 503, .body = errorBody("busy", "discovery_capacity_exhausted_other"), .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"ordinary_capacity_exhausted\",\"code\":\"ordinary_capacity_exhausted\"}", .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"discovery_capacity_exhausted\",\"code\":\"discovery_capacity_exhausted\"}", .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"nested\":{\"code\":\"discovery_capacity_exhausted\"}}", .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"ordinary_capacity_exhausted\",\"extra\":1}", .want = null },
        .{ .status = 503, .body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"busy\",\"code\":\"discovery_capacity_exhausted\"", .want = null },
        .{ .status = 503, .body = &oversized, .want = null },
    }) |row| try std.testing.expectEqual(row.want, unavailable(row.status, row.body));
}

test "the Host is away for a valid unavailable 503 or a 409 instance change" {
    const fenced_body = errorBody("host_unavailable", "dispatch_fenced");
    const Row = struct { status: u16, code: []const u8, body: []const u8, want: bool };
    for ([_]Row{
        .{ .status = 503, .code = "dispatch_fenced", .body = fenced_body, .want = true },
        .{ .status = 503, .code = "dispatch_fenced", .body = "", .want = false },
        .{ .status = 503, .code = "ordinary_capacity_exhausted", .body = errorBody("busy", "ordinary_capacity_exhausted"), .want = true },
        .{ .status = 409, .code = "host_instance_changed", .body = "", .want = true },
        .{ .status = 409, .code = "host_instance_changed", .body = fenced_body, .want = true },
        .{ .status = 409, .code = "wrong_store_identity", .body = fenced_body, .want = false },
        .{ .status = 400, .code = "host_instance_changed", .body = fenced_body, .want = false },
        .{ .status = 500, .code = "canonical_store_failure", .body = fenced_body, .want = false },
    }) |row| {
        var failure: ReadFailure = .{ .status = row.status, .diagnostic = .{ .type = .{}, .code = .{} } };
        try failure.diagnostic.code.set(row.code);
        try std.testing.expectEqual(row.want, away(failure, row.body));
    }
}

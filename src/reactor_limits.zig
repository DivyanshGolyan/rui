const std = @import("std");
const ns_per_s: u64 = 1_000_000_000;

pub const Refusal = error{ InvalidTransportTimeout, InvalidProviderCaFile, TransportCapacityTooLarge };

pub const Limits = struct { inactivity_ns: u64, stream_capacity: u32 };

pub const Asked = struct {
    inactivity_seconds: i64,
    ca_file: ?[]const u8,
    capacity: usize,
    listing_urls: []const ?[]const u8,
};

pub fn of(asked: Asked) Refusal!Limits {
    if (asked.inactivity_seconds <= 0) return error.InvalidTransportTimeout;
    const inactivity_ns = std.math.mul(u64, @intCast(asked.inactivity_seconds), ns_per_s) catch
        return error.InvalidTransportTimeout;
    if (asked.ca_file) |path| if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidProviderCaFile;
    var streams = asked.capacity;
    for (asked.listing_urls) |url| {
        streams = std.math.add(usize, streams, @intFromBool(url != null)) catch return error.TransportCapacityTooLarge;
    }
    return .{
        .inactivity_ns = inactivity_ns,
        .stream_capacity = std.math.cast(u32, streams) orelse return error.TransportCapacityTooLarge,
    };
}

test "a reactor accepts a positive inactivity that fits in nanoseconds, a usable CA path and streams that fit the client" {
    const max_seconds: i64 = @intCast(std.math.maxInt(u64) / ns_per_s);
    const listed: []const ?[]const u8 = &.{ "https://a.example/models", null, "https://b.example/models" };
    const Row = struct { asked: Asked, limits: Refusal!Limits };
    for ([_]Row{
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = null, .capacity = 4, .listing_urls = &.{} }, .limits = .{ .inactivity_ns = 30 * ns_per_s, .stream_capacity = 4 } },
        .{ .asked = .{ .inactivity_seconds = 1, .ca_file = "/etc/ca.pem", .capacity = 4, .listing_urls = listed }, .limits = .{ .inactivity_ns = ns_per_s, .stream_capacity = 6 } },
        .{ .asked = .{ .inactivity_seconds = max_seconds, .ca_file = null, .capacity = 0, .listing_urls = &.{null} }, .limits = .{ .inactivity_ns = @as(u64, @intCast(max_seconds)) * ns_per_s, .stream_capacity = 0 } },
        .{ .asked = .{ .inactivity_seconds = 0, .ca_file = null, .capacity = 4, .listing_urls = &.{} }, .limits = error.InvalidTransportTimeout },
        .{ .asked = .{ .inactivity_seconds = -1, .ca_file = "", .capacity = 4, .listing_urls = &.{} }, .limits = error.InvalidTransportTimeout },
        .{ .asked = .{ .inactivity_seconds = max_seconds + 1, .ca_file = null, .capacity = 4, .listing_urls = &.{} }, .limits = error.InvalidTransportTimeout },
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = "", .capacity = 4, .listing_urls = &.{} }, .limits = error.InvalidProviderCaFile },
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = "/etc/ca\x00.pem", .capacity = std.math.maxInt(usize), .listing_urls = listed }, .limits = error.InvalidProviderCaFile },
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = null, .capacity = std.math.maxInt(u32), .listing_urls = &.{null} }, .limits = .{ .inactivity_ns = 30 * ns_per_s, .stream_capacity = std.math.maxInt(u32) } },
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = null, .capacity = std.math.maxInt(u32), .listing_urls = listed[0..1] }, .limits = error.TransportCapacityTooLarge },
        .{ .asked = .{ .inactivity_seconds = 30, .ca_file = null, .capacity = std.math.maxInt(usize), .listing_urls = listed }, .limits = error.TransportCapacityTooLarge },
    }) |row| try std.testing.expectEqualDeep(row.limits, of(row.asked));
}

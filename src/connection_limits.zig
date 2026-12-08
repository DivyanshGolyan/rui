const std = @import("std");
const connection_names = @import("connection_names.zig");
const protocol = @import("protocol.zig");

pub fn limited(reading: ?protocol.UsageReading, now: u64) bool {
    const seen = reading orelse return false;
    inline for (.{ seen.primary, seen.secondary }) |maybe| if (maybe) |window| {
        if (window.used_percent >= 100 and (window.reset_at orelse std.math.maxInt(u64)) > now) return true;
    };
    return false;
}

pub fn limitedNames(facts: []const protocol.ConnectionFact, now: u64) connection_names.NameSet {
    var names: connection_names.NameSet = .{};
    for (facts) |fact| if (limited(fact.usage, now)) names.insert(fact.name) catch unreachable;
    return names;
}

/// The connections the Host serves: every one whose route is not `unserved`.
pub fn servedNames(facts: []const protocol.ConnectionFact) connection_names.NameSet {
    var names: connection_names.NameSet = .{};
    for (facts) |fact| if (fact.route != .unserved) names.insert(fact.name) catch break;
    return names;
}

fn full(reset_at: ?u64) protocol.UsageWindow {
    return .{ .used_percent = 100, .minutes = 300, .reset_at = reset_at };
}

test "SUI-186 a connection is limited only while a window at its limit has not reset" {
    const now: u64 = 1_800_000_000;
    const open: protocol.UsageWindow = .{ .used_percent = 99.9, .minutes = 10080, .reset_at = now + 100 };
    try std.testing.expect(!limited(null, now));
    try std.testing.expect(!limited(.{ .observed_at = now, .primary = open, .secondary = null }, now));
    try std.testing.expect(limited(.{ .observed_at = now, .primary = full(now + 1), .secondary = null }, now));
    try std.testing.expect(limited(.{ .observed_at = now, .primary = open, .secondary = full(now + 60) }, now));
    try std.testing.expect(limited(.{ .observed_at = now, .primary = full(null), .secondary = null }, now));
    try std.testing.expect(!limited(.{ .observed_at = now - 9, .primary = full(now), .secondary = null }, now));
    try std.testing.expect(!limited(.{ .observed_at = now - 9, .primary = full(now - 1), .secondary = open }, now));
}

test "the served names are the connections whose route is not unserved" {
    const name = @import("connection.zig").Name.parse;
    const facts = [_]protocol.ConnectionFact{
        .{ .name = name("alpha").?, .label = .{}, .route = .unserved },
        .{ .name = name("beta").?, .label = .{}, .route = .chatgpt_plan },
    };
    const served = servedNames(&facts);
    try std.testing.expectEqual(@as(usize, 1), served.slice().len);
    try std.testing.expectEqualStrings("beta", served.slice()[0].slice());
}

const std = @import("std");

pub const Unit = struct { seconds: u64, suffix: u8 };

const units = [_]Unit{
    .{ .seconds = 86_400, .suffix = 'd' },
    .{ .seconds = 3600, .suffix = 'h' },
    .{ .seconds = 60, .suffix = 'm' },
    .{ .seconds = 1, .suffix = 's' },
};

pub const max_count = 999;
const max_seconds = max_count * 86_400 + 86_399;

pub const max_one_bytes = std.fmt.count("{d}d", .{max_count});
pub const max_two_bytes = std.fmt.count("{d}d {d}h", .{ max_count, 23 });
pub const max_exact_bytes = std.fmt.count("{d}ms", .{std.math.maxInt(u64)});

pub fn largest(seconds: u64) Unit {
    for (units) |unit| if (seconds >= unit.seconds) return unit;
    return units[units.len - 1];
}

pub fn one(buffer: *[max_one_bytes]u8, seconds: u64) []const u8 {
    const unit = largest(seconds);
    return std.fmt.bufPrint(buffer, "{d}{c}", .{ @min(seconds / unit.seconds, max_count), unit.suffix }) catch unreachable;
}

const ms_per_s = 1000;

fn smaller(unit: Unit) Unit {
    for (units, 0..) |candidate, index| {
        if (candidate.suffix == unit.suffix) return units[@min(index + 1, units.len - 1)];
    }
    unreachable;
}

pub const Precision = enum {
    single,
    pair,

    fn step(self: Precision, seconds: u64) u64 {
        const unit = largest(seconds);
        return switch (self) {
            .single => unit.seconds,
            .pair => smaller(unit).seconds,
        };
    }
};

pub fn nextElapsedMs(since: u64, seconds: u64, precision: Precision) ?u64 {
    const step = precision.step(seconds);
    if (seconds / step >= max_seconds / step) return null;
    const next = (seconds / step + 1) * step;
    return std.math.mul(u64, since +| next, ms_per_s) catch null;
}

pub fn nextCountdownMs(due_at_ms: u64, seconds: u64, precision: Precision) u64 {
    const shown = @min(seconds, max_seconds);
    const step = precision.step(shown);
    const below = shown / step * step - 1;
    return due_at_ms - below * ms_per_s;
}

pub fn two(buffer: *[max_two_bytes]u8, total: u64) []const u8 {
    const seconds = @min(total, max_seconds);
    const unit = largest(seconds);
    if (unit.suffix == 's') return one(buffer[0..max_one_bytes], seconds);
    const next = smaller(unit);
    const rest = seconds % unit.seconds / next.seconds;
    if (rest == 0) return one(buffer[0..max_one_bytes], seconds);
    return std.fmt.bufPrint(buffer, "{d}{c} {d}{c}", .{ seconds / unit.seconds, unit.suffix, rest, next.suffix }) catch unreachable;
}

pub fn exactMs(buffer: *[max_exact_bytes]u8, milliseconds: u64) []const u8 {
    if (milliseconds != 0 and milliseconds % 60_000 == 0) return std.fmt.bufPrint(buffer, "{d}m", .{milliseconds / 60_000}) catch unreachable;
    if (milliseconds != 0 and milliseconds % 1000 == 0) return std.fmt.bufPrint(buffer, "{d}s", .{milliseconds / 1000}) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d}ms", .{milliseconds}) catch unreachable;
}

test "a duration in one unit is its largest whole unit, capped at 999 days" {
    var buffer: [max_one_bytes]u8 = undefined;
    for ([_]struct { u64, []const u8 }{ .{ 0, "0s" }, .{ 59, "59s" }, .{ 60, "1m" }, .{ 3599, "59m" }, .{ 3600, "1h" }, .{ 86_399, "23h" }, .{ 86_400, "1d" }, .{ 999 * 86_400, "999d" }, .{ std.math.maxInt(u64), "999d" } }) |case| {
        try std.testing.expectEqualStrings(case[1], one(&buffer, case[0]));
    }
}

test "a duration in two units is its largest unit and the next one down unless that is zero, with no space between a number and its unit" {
    var buffer: [max_two_bytes]u8 = undefined;
    for ([_]struct { u64, []const u8 }{ .{ 0, "0s" }, .{ 59, "59s" }, .{ 60, "1m" }, .{ 61, "1m 1s" }, .{ 125, "2m 5s" }, .{ 3599, "59m 59s" }, .{ 3600, "1h" }, .{ 3600 + 59, "1h" }, .{ 2 * 86_400, "2d" }, .{ 4 * 3600 + 22 * 60 + 59, "4h 22m" }, .{ 86_400 * 3 + 4 * 3600 + 61, "3d 4h" }, .{ max_seconds, "999d 23h" }, .{ std.math.maxInt(u64), "999d 23h" } }) |case| {
        try std.testing.expectEqualStrings(case[1], two(&buffer, case[0]));
    }
}

test "an exact time limit shows in its largest whole unit, never rounded" {
    var buffer: [max_exact_bytes]u8 = undefined;
    for ([_]struct { u64, []const u8 }{ .{ 600_000, "10m" }, .{ 60_000, "1m" }, .{ 90_000, "90s" }, .{ 1000, "1s" }, .{ 1500, "1500ms" }, .{ 1, "1ms" }, .{ 0, "0ms" }, .{ std.math.maxInt(u64), "18446744073709551615ms" } }) |case| {
        try std.testing.expectEqualStrings(case[1], exactMs(&buffer, case[0]));
    }
}

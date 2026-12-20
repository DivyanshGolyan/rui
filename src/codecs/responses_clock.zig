const std = @import("std");

pub const name = "curr_time";
pub const namespace = "clock";
pub const description = "Read current UTC time in Unix seconds.";
pub const input_schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}";

pub const reserved_names = [_][]const u8{ namespace, name };

pub fn reserved(candidate: []const u8) bool {
    for (reserved_names) |word| if (std.mem.eql(u8, candidate, word)) return true;
    return false;
}

pub fn guidance(start: u64, buffer: []u8) error{CodecDeclined}![]const u8 {
    const end = std.math.add(u64, start, 86400) catch return error.CodecDeclined;
    return std.fmt.bufPrint(buffer, "Turn began at UTC Unix second {d}. Reasoning deadline is UTC Unix second {d}. Use clock.curr_time for current UTC time.", .{ start, end }) catch error.CodecDeclined;
}

pub fn answer(now: i64, buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "UTC Unix seconds {d}", .{now}) catch unreachable;
}

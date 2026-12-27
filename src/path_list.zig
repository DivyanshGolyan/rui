const std = @import("std");

pub fn append(buffer: []u8, length: usize, segment: []const u8) ?usize {
    if (segment.len == 0 or contains(buffer[0..length], segment)) return length;
    const separator: usize = @intFromBool(length != 0);
    if (separator + segment.len > buffer.len - length) return null;
    if (separator != 0) buffer[length] = ':';
    @memcpy(buffer[length + separator ..][0..segment.len], segment);
    return length + separator + segment.len;
}

fn contains(list: []const u8, segment: []const u8) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, list, start, segment)) |at| : (start = at + 1) {
        const end = at + segment.len;
        if ((at == 0 or list[at - 1] == ':') and (end == list.len or list[end] == ':')) return true;
    }
    return false;
}

pub fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    const left = nameKey(a);
    const right = nameKey(b);
    const order = std.mem.order(u8, left.position, right.position).differ() orelse
        std.math.order(left.value, right.value).differ() orelse
        std.mem.order(u8, left.rest, right.rest).differ() orelse
        std.mem.order(u8, a, b);
    return order == .lt;
}

const NameKey = struct {
    position: []const u8,
    value: i64 = 0,
    rest: []const u8 = "",
};

fn nameKey(name: []const u8) NameKey {
    var index: usize = 0;
    while (index < name.len and std.ascii.isWhitespace(name[index])) index += 1;
    var negative = false;
    if (index < name.len and (name[index] == '+' or name[index] == '-')) {
        negative = name[index] == '-';
        index += 1;
    }
    const digits = index;
    var value: i64 = 0;
    while (index < name.len and std.ascii.isDigit(name[index])) : (index += 1) {
        const digit: i64 = name[index] - '0';
        value = value *| 10 +| (if (negative) -digit else digit);
    }
    if (index == digits) return .{ .position = name };
    return .{
        .position = if (value < 0) "-1" else "0",
        .value = value,
        .rest = name[index..],
    };
}

test "append keeps order, skips empty and present entries, and refuses overflow" {
    var buffer: [128]u8 = undefined;
    var length: usize = 0;
    for ([_][]const u8{ "/usr/local/bin", "/usr/bin", "", "/bin", "/usr/bin", " /opt/homebrew/bin", "/usr", "/usr/local/bin" }) |segment|
        length = append(&buffer, length, segment).?;
    try std.testing.expectEqualStrings("/usr/local/bin:/usr/bin:/bin: /opt/homebrew/bin:/usr", buffer[0..length]);
    try std.testing.expectEqual(length, append(&buffer, length, "/usr/bin:/bin").?);
    try std.testing.expectEqual(length, append(&buffer, length, "/usr/local/bin:/usr/bin").?);
    var exact: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), append(&exact, 0, "/a").?);
    try std.testing.expectEqual(@as(usize, 5), append(&exact, 2, "/b").?);
    try std.testing.expectEqual(null, append(&exact, 2, "/bc"));
    try std.testing.expectEqual(@as(usize, 5), append(&exact, 5, "/a").?);
    try std.testing.expectEqual(null, append(&exact, 5, "/c"));
    try std.testing.expectEqual(null, append(&exact, 0, "/abcde"));
}

fn expectNameOrder(names: []const []const u8) !void {
    for (names, 0..) |a, i| {
        for (names, 0..) |b, j| try std.testing.expectEqual(i < j, nameLessThan({}, a, b));
    }
}

test "paths.d numbers sort among bytewise names as plain signed decimals" {
    try expectNameOrder(&.{
        "",    " +", "+",   "-",  "--2",     "-10",                  "-1x", "-x",       ".hidden", "2", "2-a", "2-early",
        " 3y", "9",  "+10", "10", "10-late", "99999999999999999999", "Zed", "homebrew", "x10",
    });
}

test "paths.d numbers break ties by suffix then original spelling" {
    try expectNameOrder(&.{
        "+0", "-0", "0", "00", "0x10", "1", "2", "02a", "2a", "+02z", "\t\n\x0b\x0c\r +3", "4",
    });
}

test "paths.d prefixes saturate at each signed limit and consume all digits before the suffix" {
    const nines = @as([4096]u8, @splat('9'));
    try expectNameOrder(&.{
        "-9223372036854775808-a",
        "-9223372036854775809-b",
        "-92233720368547758080-c",
        "-" ++ nines ++ "-d",
        "-9223372036854775808-z",
        "-9223372036854775807",
        "-1",
        "0",
        "2",
        "9223372036854775806-z",
        "9223372036854775807-a",
        "9223372036854775808-b",
        "92233720368547758070-c",
        nines ++ "-d",
        "9223372036854775807-z",
    });
}
